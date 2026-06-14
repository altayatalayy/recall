const std = @import("std");

pub const Config = struct {
    org: []const u8,
    ticket_ttl_s: i64,
    pat_command: []const []const u8,

    pub fn deinit(self: *Config, alloc: std.mem.Allocator) void {
        alloc.free(self.org);
        for (self.pat_command) |arg| alloc.free(arg);
        alloc.free(self.pat_command);
        self.* = undefined;
    }
};

const Spec = struct {
    org: []const u8,
    ticket_ttl_s: i64,
    pat_command: []const []const u8,
};

pub fn defaultPath(alloc: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    if (env.get("XDG_CONFIG_HOME")) |x| if (x.len > 0)
        return std.fmt.allocPrint(alloc, "{s}/recall/ado.json", .{x});
    const home = env.get("HOME") orelse return error.NoHomeDir;
    return std.fmt.allocPrint(alloc, "{s}/.config/recall/ado.json", .{home});
}

pub fn load(alloc: std.mem.Allocator, io: std.Io, path: []const u8) !?Config {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer alloc.free(bytes);
    return try parse(alloc, bytes);
}

fn parse(alloc: std.mem.Allocator, bytes: []const u8) !Config {
    const parsed = try std.json.parseFromSlice(Spec, alloc, bytes, .{});
    defer parsed.deinit();
    return fromSpec(alloc, parsed.value);
}

fn fromSpec(alloc: std.mem.Allocator, spec: Spec) !Config {
    if (spec.org.len == 0 or spec.ticket_ttl_s <= 0 or spec.pat_command.len == 0) {
        return error.BadAdoConfig;
    }

    const org = try alloc.dupe(u8, spec.org);
    errdefer alloc.free(org);

    const command = try alloc.alloc([]const u8, spec.pat_command.len);
    var n: usize = 0;
    errdefer {
        for (command[0..n]) |arg| alloc.free(arg);
        alloc.free(command);
    }
    for (spec.pat_command) |arg| {
        if (arg.len == 0) return error.BadAdoConfig;
        command[n] = try alloc.dupe(u8, arg);
        n += 1;
    }

    return .{ .org = org, .ticket_ttl_s = spec.ticket_ttl_s, .pat_command = command };
}

test "parse reads ado config" {
    const alloc = std.testing.allocator;
    var cfg = try parse(alloc,
        \\{
        \\  "org": "fodevops",
        \\  "ticket_ttl_s": 900,
        \\  "pat_command": ["token-tool", "fetch", "ado"]
        \\}
    );
    defer cfg.deinit(alloc);

    try std.testing.expectEqualStrings("fodevops", cfg.org);
    try std.testing.expectEqual(@as(i64, 900), cfg.ticket_ttl_s);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "token-tool", "fetch", "ado" }), cfg.pat_command);
}

test "parse rejects an empty pat command" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.BadAdoConfig, parse(alloc,
        \\{ "org": "fodevops", "ticket_ttl_s": 900, "pat_command": [] }
    ));
}

test "load returns null when ado config is absent" {
    const alloc = std.testing.allocator;
    const cfg = try load(alloc, std.testing.io, "/nonexistent/recall/ado.json");
    try std.testing.expect(cfg == null);
}
