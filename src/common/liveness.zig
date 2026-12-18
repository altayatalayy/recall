//! Keep one pidfd through detach so PID reuse cannot redirect the wait.
const std = @import("std");
const linux = std.os.linux;

/// Caller closes the descriptor. Only a missing process indicates stale state.
pub fn open(pid: i64) !?i32 {
    if (pid <= 0 or pid > std.math.maxInt(linux.pid_t)) return error.InvalidPid;
    const result = linux.pidfd_open(@intCast(pid), 0);
    return switch (linux.errno(result)) {
        .SUCCESS => @intCast(result),
        .SRCH => null,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOSYS => error.PidfdUnsupported,
        .PERM, .ACCES => error.AccessDenied,
        .NOMEM => error.SystemResources,
        else => |err| std.posix.unexpectedErrno(err),
    };
}

pub fn waitExit(fd: i32) !void {
    var fds = [_]std.posix.pollfd{.{
        .fd = fd,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    _ = try std.posix.poll(&fds, -1);
    if (fds[0].revents & std.posix.POLL.IN == 0) return error.ProcessWaitFailed;
}

test "distinguish invalid PIDs from a process that has exited" {
    try std.testing.expectError(error.InvalidPid, open(0));
    try std.testing.expectError(error.InvalidPid, open(1 << 32));
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{ .argv = &.{ "sleep", "10" } });
    errdefer if (child.id != null) child.kill(io);
    const pid = child.id.?;
    const fd = try open(pid) orelse return error.TestUnexpectedResult;
    defer _ = linux.close(fd);
    child.kill(io);
    try waitExit(fd);
    try std.testing.expect(try open(pid) == null);
}
