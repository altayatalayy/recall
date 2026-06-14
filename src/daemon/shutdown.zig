const std = @import("std");

const max_control_children = 64;

var control_children: [max_control_children]c_int = [_]c_int{0} ** max_control_children;

pub fn installSignalHandlers() void {
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = handleShutdownSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.TERM, &act, null);
    std.posix.sigaction(.INT, &act, null);
}

pub fn trackControlChild(pid: std.posix.pid_t) void {
    const raw: c_int = @intCast(pid);
    for (&control_children) |*slot| {
        const item: *volatile c_int = slot;
        if (item.* == raw) return;
        if (item.* == 0) {
            item.* = raw;
            return;
        }
    }
}

pub fn untrackControlChild(pid: std.posix.pid_t) void {
    const raw: c_int = @intCast(pid);
    for (&control_children) |*slot| {
        const item: *volatile c_int = slot;
        if (item.* == raw) item.* = 0;
    }
}

fn handleShutdownSignal(_: std.posix.SIG) callconv(.c) void {
    for (&control_children) |*slot| {
        const item: *volatile c_int = slot;
        const pid = item.*;
        if (pid > 0) _ = std.os.linux.kill(pid, .TERM);
    }
    std.os.linux.exit_group(0);
}
