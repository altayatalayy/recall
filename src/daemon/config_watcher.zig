const std = @import("std");

const reload_poll = std.Io.Duration.fromMilliseconds(250);
const reload_debounce = std.Io.Duration.fromMilliseconds(150);

pub const ConfigSig = struct {
    present: bool = false,
    mtime: i128 = 0,
    size: u64 = 0,

    pub fn of(io: std.Io, path: []const u8) ConfigSig {
        const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return .{};
        return .{ .present = true, .mtime = st.mtime.nanoseconds, .size = st.size };
    }

    pub fn eql(a: ConfigSig, b: ConfigSig) bool {
        return a.present == b.present and a.mtime == b.mtime and a.size == b.size;
    }
};

pub const ConfigWatcher = struct {
    io: std.Io,
    path: []const u8,
    last: ConfigSig,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, path: []const u8) !ConfigWatcher {
        _ = alloc;

        return .{
            .io = io,
            .path = path,
            .last = ConfigSig.of(io, path),
        };
    }

    pub fn deinit(self: *ConfigWatcher) void {
        self.* = undefined;
    }

    pub fn waitReload(self: *ConfigWatcher) !void {
        while (true) {
            try std.Io.sleep(self.io, reload_poll, .awake);
            const now = ConfigSig.of(self.io, self.path);
            if (ConfigSig.eql(self.last, now)) continue;

            try std.Io.sleep(self.io, reload_debounce, .awake);
            const settled = ConfigSig.of(self.io, self.path);
            if (ConfigSig.eql(self.last, settled)) continue;

            self.last = settled;
            return;
        }
    }
};

fn writeFile(io: std.Io, path: []const u8, data: []const u8) !void {
    var f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer f.close(io);
    try f.writeStreamingAll(io, data);
}

fn removeFile(io: std.Io, path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

fn tmpPath(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fs.path.join(alloc, &.{ ".zig-cache/tmp", &tmp.sub_path, name });
}

fn expectReloadAfter(
    alloc: std.mem.Allocator,
    io: std.Io,
    name: []const u8,
    op: *const fn (std.Io, []const u8) anyerror!void,
) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const full = try tmpPath(alloc, &tmp, name);
    defer alloc.free(full);

    var watcher = try ConfigWatcher.init(alloc, io, full);
    defer watcher.deinit();

    try op(io, full);
    try watcher.waitReload();
}

test "detects in-place write" {
    const alloc = std.testing.allocator;
    try expectReloadAfter(alloc, std.testing.io, "hosts.json", struct {
        fn op(io: std.Io, path: []const u8) !void {
            try writeFile(io, path, "{}\n");
        }
    }.op);
}

test "detects rename-replace save" {
    const alloc = std.testing.allocator;
    try expectReloadAfter(alloc, std.testing.io, "hosts.json", struct {
        fn op(io: std.Io, path: []const u8) !void {
            const tmp = try std.fmt.allocPrint(std.testing.allocator, "{s}.tmp", .{path});
            defer std.testing.allocator.free(tmp);
            removeFile(io, tmp);
            try writeFile(io, tmp, "{}\n");
            try std.Io.Dir.rename(std.Io.Dir.cwd(), tmp, std.Io.Dir.cwd(), path, io);
        }
    }.op);
}

test "detects delete" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(alloc, &tmp, "hosts.json");
    defer alloc.free(path);

    try writeFile(io, path, "{}\n");
    var watcher = try ConfigWatcher.init(alloc, io, path);
    defer watcher.deinit();
    try std.Io.Dir.cwd().deleteFile(io, path);
    try watcher.waitReload();
}

test "detects create-after-missing" {
    const alloc = std.testing.allocator;
    try expectReloadAfter(alloc, std.testing.io, "hosts.json", struct {
        fn op(io: std.Io, path: []const u8) !void {
            try writeFile(io, path, "{}\n");
        }
    }.op);
}

test "ignores unrelated files in same directory" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const hosts = try tmpPath(alloc, &tmp, "hosts.json");
    defer alloc.free(hosts);
    const other = try tmpPath(alloc, &tmp, "other.json");
    defer alloc.free(other);

    var watcher = try ConfigWatcher.init(alloc, io, hosts);
    defer watcher.deinit();
    try writeFile(io, other, "{}\n");

    const before = watcher.last;
    try writeFile(io, hosts, "{}\n");
    try watcher.waitReload();
    try std.testing.expect(!ConfigSig.eql(before, watcher.last));
}
