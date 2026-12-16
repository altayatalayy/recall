const std = @import("std");

/// Result of running a child process to completion with its output captured.
pub const Output = struct {
    stdout: []u8,
    stderr: []u8,
    exit_code: ?u8, // null when the process did not exit normally
    term: std.process.Child.Term,

    pub fn deinit(self: *Output, alloc: std.mem.Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
        self.* = undefined;
    }
};

/// Result of running a child process when stdout is intentionally ignored.
pub const Status = struct {
    stderr: []u8,
    exit_code: ?u8, // null when the process did not exit normally
    term: std.process.Child.Term,

    pub fn deinit(self: *Status, alloc: std.mem.Allocator) void {
        if (self.stderr.len != 0) alloc.free(self.stderr);
        self.* = undefined;
    }
};

fn exitCode(term: std.process.Child.Term) ?u8 {
    return switch (term) {
        .exited => |code| @intCast(code),
        else => null,
    };
}

pub fn capture(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8) !Output {
    const result = try std.process.run(alloc, io, .{ .argv = argv });
    return .{
        .stdout = result.stdout,
        .stderr = result.stderr,
        .exit_code = exitCode(result.term),
        .term = result.term,
    };
}

pub fn runStatus(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8) !Status {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
        .create_no_window = true,
    });
    defer child.kill(io);

    var stderr_buf: [4096]u8 = undefined;
    var stderr_reader = child.stderr.?.reader(io, &stderr_buf);
    const stderr = try readStderr(alloc, &stderr_reader.interface);
    errdefer if (stderr.len != 0) alloc.free(stderr);

    const term = try child.wait(io);
    return .{
        .stderr = stderr,
        .exit_code = exitCode(term),
        .term = term,
    };
}

fn readStderr(alloc: std.mem.Allocator, reader: *std.Io.Reader) ![]u8 {
    const first = reader.takeByte() catch |err| switch (err) {
        error.EndOfStream => return &.{},
        else => |e| return e,
    };

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, first);
    try reader.appendRemaining(alloc, &out, .unlimited);
    return out.toOwnedSlice(alloc);
}

test "runStatus ignores stdout and captures stderr" {
    const argv = [_][]const u8{ "sh", "-c", "printf out; printf err >&2" };

    var res = try runStatus(std.testing.allocator, std.testing.io, &argv);
    defer res.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(?u8, 0), res.exit_code);
    try std.testing.expectEqualStrings("err", res.stderr);
}

test "runStatus returns empty stderr for a silent command" {
    var res = try runStatus(std.testing.allocator, std.testing.io, &.{"true"});
    defer res.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(?u8, 0), res.exit_code);
    try std.testing.expectEqual(@as(usize, 0), res.stderr.len);
}
