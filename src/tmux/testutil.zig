//! Shared helpers for tests that drive a real tmux server on an isolated socket.
const std = @import("std");
const client = @import("client.zig");
const proc = @import("../common/proc.zig");
const Transport = @import("transport.zig").Transport;

// Dedicated config-less socket so tests never touch the user's real tmux server.
pub const server_opts = [_][]const u8{ "-f", "/dev/null", "-L", "recall-test" };

/// Local transport bound to the isolated test socket. Tests pass `&transport`
/// everywhere production passes `&Transport.local`.
pub const transport: Transport = .{ .id = "test", .alias = "test", .conn = .{ .local = .{ .server_opts = &server_opts } } };

pub const opts_a = [_][]const u8{ "-f", "/dev/null", "-L", "recall-test-cc-a" };
pub const opts_b = [_][]const u8{ "-f", "/dev/null", "-L", "recall-test-cc-b" };
pub const opts_c = [_][]const u8{ "-f", "/dev/null", "-L", "recall-test-cc-c" };
pub const opts_d = [_][]const u8{ "-f", "/dev/null", "-L", "recall-test-cc-d" };
pub const opts_e = [_][]const u8{ "-f", "/dev/null", "-L", "recall-test-cc-e" };
pub const opts_f = [_][]const u8{ "-f", "/dev/null", "-L", "recall-test-cc-f" };
pub const opts_g = [_][]const u8{ "-f", "/dev/null", "-L", "recall-test-cc-g" };
pub const opts_h = [_][]const u8{ "-f", "/dev/null", "-L", "recall-test-cc-h" };
pub const opts_i = [_][]const u8{ "-f", "/dev/null", "-L", "recall-test-cc-i" };

pub fn localTransport(id: []const u8, alias: []const u8, opts: []const []const u8) Transport {
    return .{ .id = id, .alias = alias, .conn = .{ .local = .{ .server_opts = opts } } };
}

pub fn runOn(alloc: std.mem.Allocator, io: std.Io, t: *const Transport, tail: []const []const u8) !void {
    var cmd = try t.build(alloc, tail, false);
    defer cmd.deinit(alloc);
    try client.runTmuxServerCmd(alloc, io, cmd.argv);
}

pub fn killServerOn(alloc: std.mem.Allocator, io: std.Io, t: *const Transport) void {
    var cmd = t.build(alloc, &.{"kill-server"}, false) catch return;
    defer cmd.deinit(alloc);
    var res = proc.runStatus(alloc, io, cmd.argv) catch return;
    res.deinit(alloc);
}

/// Run one tmux control command (e.g. `&.{ "kill-session", "-t", "x" }`) on the
/// test server.
pub fn run(alloc: std.mem.Allocator, io: std.Io, tail: []const []const u8) !void {
    try runOn(alloc, io, &transport, tail);
}

pub fn start(alloc: std.mem.Allocator, io: std.Io) !void {
    killServer(alloc, io); // start from a clean slate even if a prior test leaked
    try run(alloc, io, &.{ "start-server", ";", "set-option", "-s", "exit-empty", "off", ";", "set-option", "-s", "exit-unattached", "off" });
}

/// Best-effort teardown; silent when no server is running (does not go through
/// runTmuxServerCmd, which would log the expected "no server" failure).
pub fn killServer(alloc: std.mem.Allocator, io: std.Io) void {
    killServerOn(alloc, io, &transport);
}
