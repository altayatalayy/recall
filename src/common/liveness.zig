//! Process liveness for pids we did not spawn (so `waitpid` is unavailable).
//! Uses `pidfd_open` (Linux >= 5.3): a pidfd resolves while the process exists
//! and becomes readable when it exits, which is exactly what `recall-hotkey`
//! needs to wait on a foreign attach process without busy-looping.
const std = @import("std");
const linux = std.os.linux;

/// Open a pidfd for `pid`, or null if the process does not exist (or pidfd is
/// unsupported). Caller closes the returned fd.
fn pidfd(pid: i64) ?i32 {
    if (pid <= 0) return null;
    const rc = linux.pidfd_open(@intCast(pid), 0);
    const sret: isize = @bitCast(rc);
    if (sret < 0) return null; // ESRCH / unsupported → treat as gone
    return @intCast(sret);
}

pub fn alive(pid: i64) bool {
    const fd = pidfd(pid) orelse return false;
    _ = linux.close(fd);
    return true;
}

/// Block until `pid` exits. Returns immediately if it is already gone.
pub fn waitExit(io: std.Io, pid: i64) void {
    const fd = pidfd(pid) orelse return;
    defer _ = linux.close(fd);

    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    while (true) {
        // A pidfd reports POLLIN once the process has terminated.
        if (std.posix.poll(&fds, -1)) |_| {
            if (fds[0].revents != 0) return;
        } else |_| {
            // Degrade to polling liveness if poll is interrupted/unavailable.
            while (alive(pid)) std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
            return;
        }
    }
}

test "alive tracks a spawned child across its exit" {
    const io = std.testing.io;

    var child = try std.process.spawn(io, .{ .argv = &.{ "sleep", "10" } });
    const pid: i64 = @intCast(child.id.?);
    try std.testing.expect(alive(pid));

    child.kill(io); // sends SIGTERM and reaps, freeing the pid
    try std.testing.expect(!alive(pid));
    try std.testing.expect(!alive(1 << 30)); // a pid that never existed
}

test "waitExit returns once the process is gone" {
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{ .argv = &.{ "true", "" } });
    const pid: i64 = @intCast(child.id.?);
    _ = try child.wait(io);
    waitExit(io, pid); // already exited+reaped → must return immediately
}
