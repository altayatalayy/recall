//! Shared helpers for tests that drive a real tmux server on an isolated socket.
const std = @import("std");
const client = @import("client.zig");
const proc = @import("../common/proc.zig");
const Transport = @import("transport.zig").Transport;

pub const transport = Transport{
    .id = "test",
    .alias = "test",
    .conn = .{
        .local = .{ .server_opts = &.{ "-f", "/dev/null", "-L", "recall-test" } },
    },
};

pub fn run(alloc: std.mem.Allocator, io: std.Io, tail: []const []const u8) !void {
    var cmd = try transport.build(alloc, tail, false);
    defer cmd.deinit(alloc);
    try client.runTmuxServerCmd(alloc, io, cmd.argv);
}

pub fn start(alloc: std.mem.Allocator, io: std.Io) !void {
    killServer(alloc, io); // start from a clean slate even if a prior test leaked
    try run(alloc, io, &.{ "start-server", ";", "set-option", "-s", "exit-empty", "off", ";", "set-option", "-s", "exit-unattached", "off" });
}

/// Best-effort teardown; silent when no server is running (does not go through
/// runTmuxServerCmd, which would log the expected "no server" failure).
pub fn killServer(alloc: std.mem.Allocator, io: std.Io) void {
    var cmd = transport.build(alloc, &.{"kill-server"}, false) catch return;
    defer cmd.deinit(alloc);
    var res = proc.runStatus(alloc, io, cmd.argv) catch return;
    res.deinit(alloc);
}
