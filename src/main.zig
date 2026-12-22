const std = @import("std");
const sqlite = @import("sqlite");

const tui = @import("tui/tui.zig");
const commands = @import("commands.zig");
const tmux = @import("tmux/tmux.zig");
const ado = @import("ado/ado.zig");
const hosts_cfg = @import("config/hosts.zig");
const paths = @import("common/paths.zig");
const state_db = @import("common/db.zig");
const log = std.log;
const active = @import("common/active.zig");
const linux = std.os.linux;
const posix = std.posix;

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;
    const args = try std.process.Args.toSlice(init.minimal.args, alloc);
    defer alloc.free(args);

    var out_buf: [4096]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buf);
    const out = &out_file.interface;
    run(init, args, out) catch |err| {
        if (out_file.err) |cause| return cause;
        return err;
    };
    out.flush() catch |err| return out_file.err orelse err;
}

fn run(init: std.process.Init, args: []const [:0]const u8, out: *std.Io.Writer) !void {
    const alloc = init.gpa;
    const io = init.io;
    const env = init.environ_map;
    if (args.len < 2) return out.writeAll(commands.usage);
    if (commands.helpText(args[1..])) |text| return out.writeAll(text);

    var offending: ?[]const u8 = null;
    const command = commands.parse(args[1..], &offending) catch |err| {
        log.err("invalid command line: {} at '{s}'", .{ err, offending orelse "" });
        std.debug.print("{s}", .{commands.usage});
        return err;
    };

    if (command == .version) return out.writeAll("recall 0.1.0\n");

    const db_path = try state_db.defaultPath(alloc, io, env);
    defer alloc.free(db_path);

    var connection = try state_db.openState(db_path);
    defer connection.deinit();
    const db = &connection;

    const ado_cfg_path = try ado.config.defaultPath(alloc, env);
    defer alloc.free(ado_cfg_path);
    if (command == .tickets) return refreshTickets(alloc, io, db, ado_cfg_path);

    // Terminals sharing an archive can have different XDG_RUNTIME_DIR settings.
    const archive_dir = std.fs.path.dirname(db_path).?;
    const inside_tmux = env.get("TMUX") != null;
    const local = tmux.Transport.local;
    const term_id = if (command == .select) blk: {
        if (env.get("RECALL_HOTKEY") != null)
            clearHotkeyCommandLine(env.get("RECALL_HOTKEY_CLEAR_DETACH") != null);
        break :blk readTerminalId(alloc) catch |err| {
            if (err == error.NotATerminal) log.err("select: must run in a terminal", .{});
            return err;
        };
    } else null;
    defer if (term_id) |id| alloc.free(id);
    if (command == .select) {
        if (command.select.name) |name|
            return jumpTo(alloc, io, db, archive_dir, &local, name, inside_tmux, term_id.?);
    }

    const mux_dir = try paths.runtimeMuxDir(alloc, io, env);
    defer if (mux_dir) |d| alloc.free(d);
    const cfg_path = try paths.hostsConfigPath(alloc, env);
    defer alloc.free(cfg_path);
    var hosts = hosts_cfg.load(alloc, io, cfg_path, mux_dir) catch |err| {
        log.err("check hosts configuration {s}: {}", .{ cfg_path, err });
        return err;
    };
    defer hosts.deinit();
    const host_list = try hosts.toBorrowedSlice(alloc);
    defer alloc.free(host_list);
    const cands = try tui.candidates.buildCandidates(alloc, db, inside_tmux, host_list);
    defer tui.candidates.freeCandidates(alloc, cands);

    if (command == .list) {
        const color = !command.list.no_color and env.get("NO_COLOR") == null and
            (std.Io.File.stdout().isTty(io) catch false);
        for (cands) |cand| {
            try tui.view.writeSessionLine(out, color, host_list.len > 1, cand);
            try out.writeByte('\n');
        }
        return;
    }

    const fallback = command.select.fallback;
    const view = if (fallback) |fb|
        tui.candidates.excludeSession(cands, fb.host, fb.session)
    else
        cands;
    const target: commands.HostSession = if (try tui.run(alloc, view)) |picked|
        .{ .host = picked.host_id, .session = picked.name.? }
    else
        fallback orelse return;
    const host = hosts.get(target.host) orelse &local;
    try jumpTo(alloc, io, db, archive_dir, host, target.session, inside_tmux, term_id.?);
}

fn refreshTickets(
    alloc: std.mem.Allocator,
    io: std.Io,
    db: *sqlite.Db,
    ado_cfg_path: []const u8,
) !void {
    var ado_cfg = ado.config.load(alloc, io, ado_cfg_path) catch |err| {
        log.err("tickets: invalid ADO config {s}: {}", .{ ado_cfg_path, err });
        return err;
    };
    defer if (ado_cfg) |*ac| ac.deinit(alloc);
    const cfg = ado_cfg orelse {
        log.err("tickets: missing ADO config: {s}", .{ado_cfg_path});
        return error.MissingTicketConfig;
    };

    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    const ids = try ticketsToFetch(alloc, db, now, cfg.ticket_ttl_s);
    defer alloc.free(ids);

    // Fetch every ticket concurrently; HTTP latency dominates and
    // the requests are independent. Results land in per-id slots so the
    // upserts can run serially afterward — `db` is one SQLite handle.
    const results = try alloc.alloc(?ado.model.Task, ids.len);
    defer alloc.free(results);
    @memset(results, null);

    var group: std.Io.Group = .init;
    for (ids, results) |id, *slot|
        group.async(io, fetchTaskInto, .{ alloc, io, cfg, @as(u64, @intCast(id)), slot });
    group.await(io) catch |err| log.warn("tickets: fetch group failed: {}", .{err});

    for (results) |*slot| {
        if (slot.*) |*task| {
            defer task.deinit(alloc);
            ado.db.upsertTask(db, task) catch |err| log.warn("tickets: upsert failed for {d}: {}", .{ task.id, err });
        }
    }
}

/// Stale open tickets and tickets that only a session name mentions. The caller owns the slice.
fn ticketsToFetch(
    alloc: std.mem.Allocator,
    db: *sqlite.Db,
    now: i64,
    ttl_seconds: i64,
) ![]i64 {
    const stale = try ado.db.selectStaleOpenTaskIds(alloc, db, now, ttl_seconds);
    var ids: std.ArrayList(i64) = .fromOwnedSlice(stale);
    errdefer ids.deinit(alloc);

    const names = try tmux.db.listAllNames(alloc, db);
    defer {
        for (names) |name| alloc.free(name);
        alloc.free(names);
    }
    for (names) |name| {
        const id: i64 = @intCast(ado.model.parseTicketId(name) orelse continue);
        if (try ado.db.hasTask(db, id)) continue;
        // Names that differ only in leading zeros refer to the same ticket.
        if (std.mem.indexOfScalar(i64, ids.items, id) == null) try ids.append(alloc, id);
    }
    return ids.toOwnedSlice(alloc);
}

/// One group task: fetch a ticket into its slot, leaving it null (and logging) on
/// failure so a single bad fetch never sinks the batch.
fn fetchTaskInto(
    alloc: std.mem.Allocator,
    io: std.Io,
    cfg: ado.Config,
    id: u64,
    slot: *?ado.model.Task,
) void {
    slot.* = ado.client.fetchTask(alloc, io, cfg, id) catch |err| {
        log.warn("tickets: fetch {d} failed: {}", .{ id, err });
        return;
    };
}

fn clearHotkeyCommandLine(clear_detach_notice: bool) void {
    const tty = posix.openat(posix.AT.FDCWD, "/dev/tty", .{ .ACCMODE = .WRONLY }, 0) catch return;
    defer _ = linux.close(tty);
    writeAllRaw(tty, hotkeyCommandEraseSequence(clear_detach_notice)) catch {};
}

fn hotkeyCommandEraseSequence(clear_detach_notice: bool) []const u8 {
    return if (clear_detach_notice)
        "\r\x1b[1A\x1b[2K\x1b[1A\x1b[2K"
    else
        "\r\x1b[1A\x1b[2K";
}

fn writeAllRaw(fd: posix.fd_t, bytes: []const u8) !void {
    var i: usize = 0;
    while (i < bytes.len) {
        const rc = linux.write(fd, bytes[i..].ptr, bytes.len - i);
        const n: isize = @bitCast(rc);
        if (n <= 0) return error.WriteFailed;
        i += @intCast(n);
    }
}

/// This process's controlling terminal as `/dev/pts/N`.
fn readTerminalId(alloc: std.mem.Allocator) ![]u8 {
    var buf: [256]u8 = undefined;
    const rc = std.os.linux.readlinkat(std.os.linux.AT.FDCWD, "/proc/self/fd/0", &buf, buf.len);
    const n: isize = @bitCast(rc);
    if (n <= 0) return error.NotATerminal;
    const path = buf[0..@intCast(n)];
    if (!std.mem.startsWith(u8, path, "/dev/pts/")) return error.NotATerminal;
    return alloc.dupe(u8, path);
}

fn jumpTo(
    alloc: std.mem.Allocator,
    io: std.Io,
    db: *sqlite.Db,
    archive_dir: []const u8,
    host: *const tmux.Transport,
    name: []const u8,
    inside_tmux: bool,
    term_id: []const u8,
) !void {
    // `switch-client` only works within the local server; for a remote host we
    // always attach a fresh client instead.
    const here = inside_tmux and host.kind() == .local;

    ensureSession(alloc, io, db, archive_dir, host, name) catch |err| {
        switch (err) {
            error.RestoreInProgress => log.err("another restore is running. Retry shortly", .{}),
            error.SessionInUse => log.err("session '{s}' is in use. Inspect it in tmux", .{name}),
            error.SessionNotFound => log.err("no such session: {s}", .{name}),
            error.NoTmuxServer => log.err("no tmux server on {s}. Check recall-daemon", .{host.alias}),
            else => {},
        }
        return err;
    };
    try managedAttach(alloc, io, db, host, name, here, term_id);
}

fn ensureSession(
    alloc: std.mem.Allocator,
    io: std.Io,
    db: *sqlite.Db,
    archive_dir: []const u8,
    host: *const tmux.Transport,
    name: []const u8,
) !void {
    if (try tmux.client.sessionStatus(alloc, io, host, name) == .live) return;

    // Keep the inode stable. Closing the descriptor releases flock, even after a crash.
    const path = try std.fs.path.join(alloc, &.{ archive_dir, "restore.lock" });
    defer alloc.free(path);
    const lock = std.Io.Dir.cwd().createFile(io, path, .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    }) catch |err| switch (err) {
        error.WouldBlock => return error.RestoreInProgress,
        else => return err,
    };
    defer lock.close(io);

    // Another process may have finished between the first lookup and flock.
    const status = try tmux.client.sessionStatus(alloc, io, host, name);
    if (status == .live) return;
    var archive = try tmux.db.loadSession(alloc, db, host.id, name) orelse
        return error.SessionNotFound;
    defer archive.deinit(alloc);
    if (status == .incomplete) {
        try tmux.client.discardIncomplete(alloc, io, host, status.incomplete);
    }
    log.info("select: restoring archived '{s}' on {s}", .{ name, host.alias });
    try tmux.client.restoreSession(alloc, io, host, name, &archive);
}

fn cacheDetachSequence(
    alloc: std.mem.Allocator,
    io: std.Io,
    db: *sqlite.Db,
    host: *const tmux.Transport,
    name: []const u8,
) !void {
    const seq = try tmux.client.discoverDetachSequence(alloc, io, host, name);
    try tmux.db.upsertRuntimeDetachSequence(
        db,
        host.id,
        name,
        &seq.prefix_key,
        &seq.detach_key,
        &seq.sequence_bytes,
        std.Io.Timestamp.now(io, .real).toMilliseconds(),
    );
}

/// Bring `name` to the foreground and track the spawned attach while it lives.
fn managedAttach(
    alloc: std.mem.Allocator,
    io: std.Io,
    db: *sqlite.Db,
    host: *const tmux.Transport,
    name: []const u8,
    here: bool,
    term_id: []const u8,
) !void {
    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    tmux.db.touchSession(db, host.id, name, now) catch |err|
        log.warn("cannot record the use of {s}: {}", .{ name, err });

    // Restored and newly created sessions may not have been sampled yet.
    cacheDetachSequence(alloc, io, db, host, name) catch |err| {
        log.warn("cannot refresh detach binding for {s}: {}", .{ name, err });
        try tmux.db.deleteRuntimeDetachSequence(db, host.id, name);
    };
    if (here) return tmux.client.switchClient(alloc, io, host, name);

    var child = try tmux.client.spawnAttach(alloc, io, host, name);
    active.write(db, .{
        .terminal_id = term_id,
        .host = host.id,
        .session = name,
        .attach_pid = @intCast(child.id.?),
    }, now) catch |err| {
        log.warn("select: could not write attach state: {}", .{err});
    };
    defer active.remove(db, term_id) catch |err| log.warn("select: could not remove attach state: {}", .{err});
    const result = try child.wait(io);
    if (result != .exited or result.exited != 0) {
        log.err("attach to {s} failed ({any})", .{ name, result });
        return error.AttachFailed;
    }
}

test {
    _ = @import("common/proc.zig");
    _ = @import("common/db.zig");
    _ = @import("common/paths.zig");
    _ = @import("common/active.zig");
    _ = @import("common/liveness.zig");
    _ = @import("tmux/tmux.zig");
    _ = @import("ado/ado.zig");
    _ = @import("commands.zig");
    _ = @import("config/hosts.zig");
    _ = @import("config/ado.zig");
    _ = @import("tui/tui.zig");
}

test "hotkey command erase sequence clears the submitted shell line" {
    try std.testing.expectEqualStrings("\r\x1b[1A\x1b[2K", hotkeyCommandEraseSequence(false));
    try std.testing.expectEqualStrings(
        "\r\x1b[1A\x1b[2K\x1b[1A\x1b[2K",
        hotkeyCommandEraseSequence(true),
    );
}

test "a busy restore lock blocks recovery but never blocks live sessions" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);
    var db = try state_db.openState(":memory:");
    defer db.deinit();
    var server: @import("tmux/testutil.zig").Server = undefined;
    server.init(alloc, io);
    defer server.stop();
    try server.start();
    const host = &server.transport;
    try server.run(&.{ "new-session", "-d", "-s", "work", "-e", "RECALL_RESTORING=1" });
    try server.run(&.{ "new-session", "-d", "-s", "other" });
    {
        const lock = try tmp.dir.createFile(io, "restore.lock", .{ .lock = .exclusive });
        defer lock.close(io);
        try std.testing.expectError(
            error.RestoreInProgress,
            ensureSession(alloc, io, &db, dir, host, "work"),
        );
        try ensureSession(alloc, io, &db, dir, host, "other");
    }

    // A marker without a matching archive isn't enough to discard a session.
    try std.testing.expectError(
        error.SessionNotFound,
        ensureSession(alloc, io, &db, dir, host, "work"),
    );
    try std.testing.expect(try tmux.client.sessionStatus(alloc, io, host, "work") == .incomplete);
}

test "ticketsToFetch covers stale tickets and sessions without a saved ticket" {
    const alloc = std.testing.allocator;
    var db = try state_db.openState(":memory:");
    defer db.deinit();
    var session = tmux.model.Session{ .windows = .init(alloc), .active_window_index = 0 };
    defer session.deinit(alloc);
    for ([_][]const u8{ "A100001", "A100002", "A100003", "A0100003", "notes" }) |name| {
        try tmux.db.upsertSession(&db, "local", name, &session);
    }
    try tmux.db.upsertSession(&db, "devbox", "A100003", &session);
    for ([_]struct { u64, i64 }{ .{ 100001, 10 }, .{ 100002, 195 } }) |saved| {
        try ado.db.upsertTask(&db, &.{
            .id = saved[0],
            .title = &.{},
            .state = .inprogress,
            .iteration_path = &.{},
            .project = &.{},
            .url = &.{},
            .azure_updated_at = &.{},
            .local_updated_at = saved[1],
        });
    }

    const ids = try ticketsToFetch(alloc, &db, 200, 20);
    defer alloc.free(ids);
    try std.testing.expectEqualSlices(i64, &.{ 100001, 100003 }, ids);
}
