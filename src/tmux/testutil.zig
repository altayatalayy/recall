//! Shared helpers for tests that drive a real tmux server on an isolated socket.
const std = @import("std");
const client = @import("client.zig");
const proc = @import("../common/proc.zig");
const Transport = @import("transport.zig").Transport;

/// Keep the fixture in place while its transport borrows the socket name and options.
pub const Server = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    socket: [32]u8,
    options: [4][]const u8,
    transport: Transport,

    pub fn init(self: *Server, alloc: std.mem.Allocator, io: std.Io) void {
        self.alloc = alloc;
        self.io = io;
        var random: [16]u8 = undefined;
        io.random(&random);
        self.socket = std.fmt.bytesToHex(random, .lower);
        self.options = .{ "-f", "/dev/null", "-L", &self.socket };
        self.transport = .{
            .id = "test",
            .alias = "test",
            .conn = .{ .local = .{ .server_opts = &self.options } },
        };
    }

    pub fn run(self: *const Server, tail: []const []const u8) !void {
        var cmd = try self.transport.build(self.alloc, tail, false);
        defer cmd.deinit(self.alloc);
        try client.runTmuxServerCmd(self.alloc, self.io, cmd.argv);
    }

    pub fn start(self: *const Server) !void {
        try self.run(&.{
            "start-server", ";",
            "set-option",   "-s",
            "exit-empty",   "off",
            ";",            "set-option",
            "-s",           "exit-unattached",
            "off",
        });
    }

    /// tmux acknowledges kill-server before it exits, and a dying server rejects new clients.
    pub fn stop(self: *const Server) void {
        var cmd = self.transport.build(self.alloc, &.{"kill-server"}, false) catch return;
        defer cmd.deinit(self.alloc);
        for (0..1000) |_| {
            var res = proc.runStatus(self.alloc, self.io, cmd.argv) catch return;
            defer res.deinit(self.alloc);
            const gone = [_][]const u8{ "no server running", "error connecting" };
            for (gone) |message| {
                if (std.mem.startsWith(u8, res.stderr, message)) return;
            }
            std.Io.sleep(self.io, .fromMilliseconds(5), .awake) catch return;
        }
    }
};
