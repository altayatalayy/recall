//! `recall-hotkey` — spawned detached by a terminal keybinding (see README). It
//! runs locally whatever the terminal shows, finds the focused terminal's pty
//! master (focus.zig), and injects keystrokes into it: detach + reselect for a
//! recall-managed attach, or `recall select` at a local shell.
const std = @import("std");
const linux = std.os.linux;
const sqlite = @import("sqlite");
const recall = @import("recall_shared");
const active = recall.active;
const state_db = recall.common_db;
const liveness = recall.liveness;
const tmux_db = recall.tmux_db;
const log = std.log;
const focus = @import("focus.zig");
const shellQuote = recall.shellQuote;

const no_target_msg = "hotkey: current terminal is not a recall-managed attach or local shell";
const cap_hint = "hotkey: cannot read the focused terminal; is `setcap cap_sys_ptrace+ep` set on this binary?";

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;
    const env = init.environ_map;

    redirectStderrToLog(alloc, io, env);

    const pid = focus.focusedPid(alloc, io) catch |err| {
        log.err("hotkey: check the Recall Focus GNOME extension: {}", .{err});
        return err;
    };
    log.debug("hotkey: focused pid={d}", .{pid});

    const master = focus.masterFdFor(io, pid) catch |err| {
        const hint: []const u8 = switch (err) {
            error.NeedPtraceCap => cap_hint,
            error.PidfdUnsupported => "hotkey: pidfd_getfd requires Linux 5.6+. Use recall select.",
            error.NoPtyMaster => "hotkey: the focused window is not a terminal",
            else => "hotkey: could not reach the focused terminal",
        };
        log.err("{s} ({})", .{ hint, err });
        return err;
    };
    defer _ = linux.close(master);

    const pts = try focus.ptsOf(alloc, master);
    defer alloc.free(pts);
    log.debug("hotkey: pts={s}", .{pts});

    const db_path = state_db.defaultPath(alloc, io, env) catch |err| {
        log.err("hotkey: cannot resolve the Recall data directory: {}", .{err});
        return err;
    };
    defer alloc.free(db_path);
    var database = state_db.openState(db_path) catch |err| {
        log.err("hotkey: cannot open {s}: {}", .{ db_path, err });
        return err;
    };
    defer database.deinit();
    if (try active.read(alloc, &database, pts)) |record| {
        var owned = record;
        defer owned.deinit();
        const attach_pid = owned.record.attach_pid;
        const process = liveness.open(attach_pid) catch |err| {
            log.err("hotkey: cannot inspect attach process {d}: {}", .{ attach_pid, err });
            return err;
        };
        if (process) |fd| {
            defer _ = linux.close(fd);
            log.info("hotkey: switching from {s}:{s}", .{ owned.record.host, owned.record.session });
            return managed(alloc, fd, &database, master, owned.record);
        }
        active.remove(&database, pts) catch |err|
            log.warn("hotkey: could not remove stale attach state: {}", .{err});
    }

    // At-shell case: the terminal's foreground process is a login shell.
    if (try foregroundIsShell(alloc, master)) {
        log.info("hotkey: local shell; recall select", .{});
        const cmd = try pickerCommand(alloc, null, false);
        defer alloc.free(cmd);
        try injectFd(master, cmd);
        return;
    }

    log.err(no_target_msg, .{});
}

/// Spawned detached, so stderr usually goes nowhere. When it is not a terminal,
/// point it at a log file (best-effort) so `log` output is captured — redirecting
/// rather than teaching the logger about files.
fn redirectStderrToLog(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) void {
    if (std.Io.File.stderr().isTty(io) catch false) return;
    const file = openHotkeyLog(alloc, env) catch return;
    defer file.close(io);
    _ = linux.dup2(file.handle, std.posix.STDERR_FILENO);
}

fn openHotkeyLog(alloc: std.mem.Allocator, env: *const std.process.Environ.Map) !std.Io.File {
    if (env.get("XDG_RUNTIME_DIR")) |base| {
        if (base.len != 0) {
            return openHotkeyLogAt(alloc, base) catch |first_err| {
                if (std.mem.eql(u8, base, "/tmp")) return first_err;
                return openHotkeyLogAt(alloc, "/tmp") catch return first_err;
            };
        }
    }
    return openHotkeyLogAt(alloc, "/tmp");
}

fn openHotkeyLogAt(alloc: std.mem.Allocator, base: []const u8) !std.Io.File {
    const path = try std.fmt.allocPrintSentinel(alloc, "{s}/recall-hotkey.log", .{base}, 0);
    defer alloc.free(path);

    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true };
    const rc = linux.open(path.ptr, flags, 0o644);
    const fd: isize = @bitCast(rc);
    if (fd < 0) return error.OpenLogFailed;
    return .{ .handle = @intCast(fd), .flags = .{ .nonblocking = false } };
}

fn managed(
    alloc: std.mem.Allocator,
    pidfd: i32,
    database: *sqlite.Db,
    master: i32,
    rec: active.Record,
) !void {
    var seq = (try tmux_db.loadRuntimeDetachSequence(alloc, database, rec.host, rec.session)) orelse {
        log.warn("hotkey: no runtime detach sequence for {s}:{s}; skipping managed detach", .{ rec.host, rec.session });
        return;
    };
    defer seq.deinit(alloc);

    try injectFd(master, seq.sequence_bytes);
    try liveness.waitExit(pidfd);

    const fallback = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ rec.host, rec.session });
    defer alloc.free(fallback);
    const cmd = try pickerCommand(alloc, fallback, true);
    defer alloc.free(cmd);
    try injectFd(master, cmd);
}

fn pickerCommand(alloc: std.mem.Allocator, fallback: ?[]const u8, clear_detach_notice: bool) ![]u8 {
    const clear_env = if (clear_detach_notice) "RECALL_HOTKEY_CLEAR_DETACH=1 " else "";
    if (fallback) |fb| {
        const quoted = try shellQuote(alloc, fb);
        defer alloc.free(quoted);
        return try std.fmt.allocPrint(
            alloc,
            "RECALL_HOTKEY=1 {s}recall select --fallback {s}\n",
            .{ clear_env, quoted },
        );
    }
    return try std.fmt.allocPrint(alloc, "RECALL_HOTKEY=1 {s}recall select\n", .{clear_env});
}

const TIOCGPGRP: u32 = 0x540F;
const TIOCGSID: u32 = 0x5429;

/// True when the terminal behind `master` sits at a login shell (see classifyShell).
fn foregroundIsShell(alloc: std.mem.Allocator, master: i32) !bool {
    const fg = if (ttyPid(master, TIOCGPGRP)) |p| try commOf(alloc, p) else null;
    defer if (fg) |comm| alloc.free(comm);
    const sid = if (ttyPid(master, TIOCGSID)) |p| try commOf(alloc, p) else null;
    defer if (sid) |comm| alloc.free(comm);
    return classifyShell(fg, sid);
}

/// Whether the terminal sits at a login shell, from its foreground-process-group
/// and session-leader `comm`s (null when unreadable). The foreground is
/// authoritative (the detached helper isn't in the pts group, so it's the shell —
/// or vim, which must not match). The exception: when the helper itself is the
/// foreground (run by hand), defer to the session leader, the login shell.
fn classifyShell(fg_comm: ?[]const u8, sid_comm: ?[]const u8) bool {
    if (fg_comm) |fg| {
        if (isShellComm(fg)) return true;
        if (!std.mem.eql(u8, fg, "recall-hotkey")) return false;
    }
    return if (sid_comm) |s| isShellComm(s) else false;
}

/// A pid read off the terminal `master` via ioctl `req` (TIOCGPGRP / TIOCGSID),
/// or null on failure.
fn ttyPid(master: i32, req: u32) ?i32 {
    var pid: i32 = -1;
    const rc = linux.ioctl(master, req, @intFromPtr(&pid));
    const sret: isize = @bitCast(rc);
    if (sret < 0 or pid <= 0) return null;
    return pid;
}

/// `/proc/<pid>/comm` (newline trimmed), or null if unreadable. Owned. Uses raw
/// open/read because `/proc` reports a stat size of 0 and `readFileAlloc` would
/// trust it and return empty, silently breaking shell detection.
fn commOf(alloc: std.mem.Allocator, pid: i32) !?[]u8 {
    var pbuf: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pbuf, "/proc/{d}/comm", .{pid}, 0) catch return null;
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    const fd: isize = @bitCast(rc);
    if (fd < 0) return null;
    defer _ = linux.close(@intCast(fd));

    var buf: [256]u8 = undefined;
    const n = linux.read(@intCast(fd), &buf, buf.len);
    const sn: isize = @bitCast(n);
    if (sn <= 0) return null;
    return try alloc.dupe(u8, std.mem.trimEnd(u8, buf[0..@intCast(sn)], "\r\n"));
}

pub fn isShellComm(comm: []const u8) bool {
    const shells = [_][]const u8{ "zsh", "bash", "fish", "sh", "dash" };
    for (shells) |s| if (std.mem.eql(u8, comm, s)) return true;
    return false;
}

/// Push `bytes` into the terminal by writing to its pty master; the kernel
/// delivers them as input to the slave (i.e. as keystrokes).
fn injectFd(fd: i32, bytes: []const u8) !void {
    writeAllFd(fd, bytes) catch |err| {
        log.err("hotkey: failed writing to the focused terminal", .{});
        return err;
    };
}

fn writeAllFd(fd: i32, bytes: []const u8) !void {
    var i: usize = 0;
    while (i < bytes.len) {
        const rc = linux.write(fd, bytes[i..].ptr, bytes.len - i);
        const n: isize = @bitCast(rc);
        if (n <= 0) return error.WriteFailed;
        i += @intCast(n);
    }
}

test "classifyShell: foreground shell wins" {
    // Normal keybinding case: helper is detached, shell is the foreground.
    try std.testing.expect(classifyShell("zsh", null));
    try std.testing.expect(classifyShell("bash", "zsh"));
    // A non-shell foreground (e.g. vim) must NOT be treated as a shell, even
    // though the session leader is one — we must not inject into the running app.
    try std.testing.expect(!classifyShell("nvim", "zsh"));
}

// Regression: a hand-run helper is its own foreground; defer to the session leader.
test "classifyShell: self in foreground falls back to the session leader" {
    try std.testing.expect(classifyShell("recall-hotkey", "zsh"));
    try std.testing.expect(!classifyShell("recall-hotkey", "nvim"));
    try std.testing.expect(!classifyShell("recall-hotkey", null));
    // Unreadable foreground also defers to the session leader.
    try std.testing.expect(classifyShell(null, "fish"));
    try std.testing.expect(!classifyShell(null, null));
}

// Regression: /proc reports size 0, so the raw read (not readFileAlloc) must
// still return our own non-empty comm.
test "commOf reads a non-empty comm despite /proc reporting size 0" {
    const alloc = std.testing.allocator;
    const me: i32 = @intCast(std.os.linux.getpid());
    const comm = (try commOf(alloc, me)) orelse return error.TestUnexpectedResult;
    defer alloc.free(comm);
    try std.testing.expect(comm.len > 0);
}

test "isShellComm recognizes login shells only" {
    try std.testing.expect(isShellComm("zsh"));
    try std.testing.expect(isShellComm("bash"));
    try std.testing.expect(isShellComm("fish"));
    try std.testing.expect(!isShellComm("nvim"));
    try std.testing.expect(!isShellComm("ssh"));
    try std.testing.expect(!isShellComm("tmux: client"));
}

test "pickerCommand marks hotkey-injected command input" {
    const alloc = std.testing.allocator;

    const plain = try pickerCommand(alloc, null, false);
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("RECALL_HOTKEY=1 recall select\n", plain);

    const fallback = try pickerCommand(alloc, "devbox:rop", true);
    defer alloc.free(fallback);
    try std.testing.expectEqualStrings(
        "RECALL_HOTKEY=1 RECALL_HOTKEY_CLEAR_DETACH=1 recall select --fallback 'devbox:rop'\n",
        fallback,
    );
}

test {
    _ = @import("focus.zig");
}
