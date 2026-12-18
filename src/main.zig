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
    const env = init.environ_map;
    const args = try std.process.Args.toSlice(init.minimal.args, alloc);
    defer alloc.free(args);

    const from_hotkey = env.get("RECALL_HOTKEY") != null;
    const clear_detach_notice = env.get("RECALL_HOTKEY_CLEAR_DETACH") != null;

    const db_path = try state_db.defaultPath(alloc, io, env);
    defer alloc.free(db_path);

    var connection = try state_db.openState(db_path);
    defer connection.deinit();
    const db = &connection;

    var out_buf: [4096]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buf);
    const out = &out_file.interface;
    defer out.flush() catch {};

    const color = env.get("NO_COLOR") == null and (std.Io.File.stdout().isTty(io) catch false);
    const inside_tmux = env.get("TMUX") != null;

    const mux_dir = try paths.runtimeMuxDir(alloc, io, env);
    defer if (mux_dir) |d| alloc.free(d);

    const cfg_path = try paths.hostsConfigPath(alloc, env);
    defer alloc.free(cfg_path);

    const ado_cfg_path = try ado.config.defaultPath(alloc, env);
    defer alloc.free(ado_cfg_path);

    var hosts = try hosts_cfg.load(alloc, io, cfg_path, mux_dir);
    defer hosts.deinit();
    // Default target for `select <name>` (the picker carries its own host id).
    const local = tmux.Transport.local;

    // `recall` with no command, or `recall [command] --help`, prints help.
    if (args.len < 2) {
        try out.writeAll(commands.usage);
        return;
    }
    if (commands.helpText(args[1..])) |text| {
        try out.writeAll(text);
        return;
    }

    var offending: ?[]const u8 = null;
    const command = commands.parse(args[1..], &offending) catch |err| {
        log.err("invalid command line: {} at '{s}'", .{ err, offending orelse "" });
        try out.writeAll(commands.usage);
        return err;
    };

    switch (command) {
        .version => try out.writeAll("recall 0.1.0\n"),

        .list => |cmd| {
            const host_list = try hosts.toBorrowedSlice(alloc);
            defer alloc.free(host_list);
            const show_host = host_list.len > 1;
            var ado_cfg = loadAdoConfigForDisplay(alloc, io, ado_cfg_path);
            defer if (ado_cfg) |*ac| ac.deinit(alloc);
            const cands = try tui.candidates.buildCandidates(alloc, io, db, ado_cfg, inside_tmux, host_list);
            defer tui.candidates.freeCandidates(alloc, cands);
            const use_color = color and !cmd.no_color;
            for (cands) |cand| {
                try tui.view.writeSessionLine(out, use_color, show_host, cand);
                try out.writeByte('\n');
            }
        },

        .select => |cmd| {
            if (from_hotkey) clearHotkeyCommandLine(clear_detach_notice);

            const term_id = readTerminalId(alloc) catch {
                log.err("select: must run in a terminal", .{});
                return error.TerminalRequired;
            };
            defer alloc.free(term_id);

            // Resolve which host + name we act on. An explicit name targets the
            // local host; the picker carries the host id of the chosen session.
            var picked: ?tui.candidates.Candidate = null;
            defer if (picked) |*p| p.deinit(alloc);
            var target_host: *const tmux.Transport = &local;
            const target: []const u8 = if (cmd.name) |n| n else blk: {
                var ado_cfg = loadAdoConfigForDisplay(alloc, io, ado_cfg_path);
                defer if (ado_cfg) |*ac| ac.deinit(alloc);
                const host_list = try hosts.toBorrowedSlice(alloc);
                defer alloc.free(host_list);
                const cands = try tui.candidates.buildCandidates(alloc, io, db, ado_cfg, inside_tmux, host_list);
                const view = if (cmd.fallback) |fb| blk2: {
                    const hs = try commands.splitHostSession(fb);
                    break :blk2 tui.candidates.dropSession(alloc, cands, hs.host, hs.session);
                } else cands;
                // Free the full backing array, deiniting only the kept prefix —
                // `dropSession` already deinited the removed entry and leaves stale
                // duplicates in the tail.
                defer {
                    for (view) |*cand| cand.deinit(alloc);
                    alloc.free(cands);
                }
                picked = (try tui.run(alloc, view)) orelse {
                    if (cmd.fallback) |fb| {
                        const hs = try commands.splitHostSession(fb);
                        const fb_host = hosts.get(hs.host) orelse &local;
                        try jumpTo(alloc, io, db, fb_host, hs.session, inside_tmux, term_id);
                    }
                    return;
                };
                target_host = hosts.get(picked.?.host_id) orelse &local;
                break :blk picked.?.name.?; // the picker never returns a placeholder

            };

            try jumpTo(alloc, io, db, target_host, target, inside_tmux, term_id);
        },

        .tickets => {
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
            const ids = try ado.db.selectStaleOpenTaskIds(alloc, db, now, cfg.ticket_ttl_s);
            defer alloc.free(ids);

            // Fetch every stale ticket concurrently; HTTP latency dominates and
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
        },
    }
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

fn loadAdoConfigForDisplay(alloc: std.mem.Allocator, io: std.Io, path: []const u8) ?ado.Config {
    return ado.config.load(alloc, io, path) catch |err| {
        log.warn("ado: could not load {s}: {}", .{ path, err });
        return null;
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

/// Jump to `name` on `host`: attach if live, restore-then-attach if archived,
/// else report it is missing. Live sessions are never clobbered. When already
/// inside the local tmux this `switch-client`s; otherwise it attaches a fresh
/// foreground client and blocks until the user detaches.
fn jumpTo(
    alloc: std.mem.Allocator,
    io: std.Io,
    db: *sqlite.Db,
    host: *const tmux.Transport,
    name: []const u8,
    inside_tmux: bool,
    term_id: []const u8,
) !void {
    // `switch-client` only works within the local server; for a remote host we
    // always attach a fresh client instead.
    const here = inside_tmux and host.kind() == .local;

    if (std.mem.eql(u8, name, tmux.client.monitor_session_name)) {
        log.err("select: no such session: {s}", .{name});
        return error.SessionNotFound;
    }

    const live = tmux.client.hasSession(alloc, io, host, name) catch |err| {
        switch (err) {
            error.NoTmuxServer => log.err("no tmux server on {s}. Check recall-daemon", .{host.alias}),
            error.TmuxConnectionFailed => log.err("check that the tmux client and server versions match on {s}", .{host.alias}),
            else => {},
        }
        return err;
    };
    if (live) {
        log.info("select: '{s}' on {s} is live, attaching", .{ name, host.alias });
        try managedAttach(alloc, io, db, host, name, here, term_id);
    } else if (try tmux.db.loadSession(alloc, db, host.id, name)) |loaded| {
        var session = loaded;
        defer session.deinit(alloc);
        log.info("select: restoring archived '{s}' on {s}", .{ name, host.alias });
        try tmux.client.restoreSession(alloc, io, host, name, &session);
        try managedAttach(alloc, io, db, host, name, here, term_id);
    } else {
        log.err("select: no such session: {s}", .{name});
        return error.SessionNotFound;
    }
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
    if (here) return tmux.client.switchClient(alloc, io, host, name);

    var child = try tmux.client.spawnAttach(alloc, io, host, name);
    active.write(db, .{
        .terminal_id = term_id,
        .host = host.id,
        .session = name,
        .attach_pid = @intCast(child.id.?),
    }, std.Io.Timestamp.now(io, .real).toSeconds()) catch |err| {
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
