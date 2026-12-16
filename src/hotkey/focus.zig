//! Focus discovery + pty-master acquisition for the detached `recall-hotkey`.
//!
//! A detached helper has no controlling terminal, so to act on "the terminal the
//! user is looking at" it must (1) learn the focused window's pid and (2) reach
//! that process's pty. On Wayland there is no focus CLI, so a tiny GNOME Shell
//! extension exposes `global.display.get_focus_window().get_pid()` over D-Bus and
//! we query it with `gdbus`. To deliver keystrokes we duplicate the focused
//! process's pty *master* fd with `pidfd_getfd(2)` (writing to a master delivers
//! input to its slave); reopening `/proc/<pid>/fd/N` instead would clone a *new*
//! pty via `/dev/ptmx` and reach nothing.
const std = @import("std");
const linux = std.os.linux;
const proc = @import("recall_shared").proc;

extern "c" fn ptsname_r(fd: c_int, buf: [*]u8, buflen: usize) c_int;

/// Ask the GNOME extension for the focused window's pid. Returns the pid, or an
/// error when the extension is unavailable / nothing is focused.
pub fn focusedPid(alloc: std.mem.Allocator, io: std.Io) !i64 {
    const argv = [_][]const u8{
        "gdbus",                       "call",
        "--session",                   "--dest",
        "org.recall.Focus",            "--object-path",
        "/org/recall/Focus",           "--method",
        "org.recall.Focus.GetFocused",
    };
    var res = try proc.capture(alloc, io, &argv);
    defer res.deinit(alloc);
    if (res.exit_code != 0) return error.FocusUnavailable;
    return parsePid(res.stdout);
}

/// Pull the pid out of a gdbus tuple reply like `(uint32 12345, 'Alacritty')`.
fn parsePid(reply: []const u8) !i64 {
    const marker = "uint32 ";
    const at = std.mem.indexOf(u8, reply, marker) orelse return error.BadFocusReply;
    var i = at + marker.len;
    const start = i;
    while (i < reply.len and reply[i] >= '0' and reply[i] <= '9') : (i += 1) {}
    if (i == start) return error.BadFocusReply;
    const pid = try std.fmt.parseInt(i64, reply[start..i], 10);
    if (pid <= 0) return error.BadFocusReply;
    return pid;
}

/// Duplicate `pid`'s pty *master* fd into this process. Scans `/proc/<pid>/fd`
/// for the descriptor that points at `/dev/ptmx` and clones it with
/// `pidfd_getfd`. Caller closes the returned fd.
pub fn masterFdFor(io: std.Io, pid: i64) !i32 {
    var buf: [64]u8 = undefined;
    const fd_dir = try std.fmt.bufPrint(&buf, "/proc/{d}/fd", .{pid});

    var d = std.Io.Dir.cwd().openDir(io, fd_dir, .{ .iterate = true }) catch return error.FocusProcGone;
    defer d.close(io);

    var target: ?i32 = null;
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        var link_buf: [96]u8 = undefined;
        const link_path = try std.fmt.bufPrintSentinel(
            &link_buf,
            "/proc/{d}/fd/{s}",
            .{ pid, entry.name },
            0,
        );
        var dst_buf: [64]u8 = undefined;
        const n = linux.readlinkat(linux.AT.FDCWD, link_path.ptr, &dst_buf, dst_buf.len);
        const sn: isize = @bitCast(n);
        if (sn <= 0) continue;
        if (!std.mem.eql(u8, dst_buf[0..@intCast(sn)], "/dev/ptmx")) continue;
        target = std.fmt.parseInt(i32, entry.name, 10) catch continue;
        break;
    }
    const target_fd = target orelse return error.NoPtyMaster;

    const pidfd = linux.pidfd_open(@intCast(pid), 0);
    const pret: isize = @bitCast(pidfd);
    if (pret < 0) return error.FocusProcGone;
    const pfd: i32 = @intCast(pret);
    defer _ = linux.close(pfd);

    return pidfdGetfd(pfd, target_fd);
}

/// `pidfd_getfd(2)` (syscall 438): duplicate the descriptor `targetfd` that is
/// open in the process referred to by `pfd`. Under `ptrace_scope=1` this needs
/// `CAP_SYS_PTRACE` on the calling binary (`setcap cap_sys_ptrace+ep`).
fn pidfdGetfd(pfd: i32, targetfd: i32) !i32 {
    const rc = linux.syscall3(.pidfd_getfd, @intCast(pfd), @intCast(targetfd), 0);
    const sret: isize = @bitCast(rc);
    if (sret < 0) {
        return switch (@as(linux.E, @fromBackingInt(@intCast(@as(usize, @intCast(-sret)))))) {
            .PERM, .ACCES => error.NeedPtraceCap,
            else => error.PidfdGetfdFailed,
        };
    }
    return @intCast(sret);
}

/// The pts path (e.g. `/dev/pts/4`) backing the master fd. Caller owns the slice.
pub fn ptsOf(alloc: std.mem.Allocator, master: i32) ![]u8 {
    var buf: [128]u8 = undefined;
    if (ptsname_r(master, &buf, buf.len) != 0) return error.PtsnameFailed;
    const len = std.mem.indexOfScalar(u8, &buf, 0) orelse buf.len;
    return alloc.dupe(u8, buf[0..len]);
}

test "parsePid reads the pid out of a gdbus tuple reply" {
    try std.testing.expectEqual(@as(i64, 12345), try parsePid("(uint32 12345, 'Alacritty')\n"));
    try std.testing.expectEqual(@as(i64, 7), try parsePid("(uint32 7, '')\n"));
    try std.testing.expectError(error.BadFocusReply, parsePid("()\n"));
    try std.testing.expectError(error.BadFocusReply, parsePid("(uint32 , 'x')"));
}
