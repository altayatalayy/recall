const std = @import("std");

const reload_poll = std.Io.Duration.fromMilliseconds(250);
const reload_debounce = std.Io.Duration.fromMilliseconds(150);

const ConfigSig = struct {
    inode: ?std.Io.File.INode = null,
    mtime: i128 = 0,
    size: u64 = 0,

    pub fn of(io: std.Io, path: []const u8) !ConfigSig {
        const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        return .{ .inode = st.inode, .mtime = st.mtime.nanoseconds, .size = st.size };
    }

    pub fn eql(a: ConfigSig, b: ConfigSig) bool {
        return a.inode == b.inode and a.mtime == b.mtime and a.size == b.size;
    }
};

pub const ConfigWatcher = struct {
    io: std.Io,
    path: []const u8,
    last: ConfigSig,

    /// The path is borrowed for the watcher's lifetime.
    pub fn init(io: std.Io, path: []const u8) !ConfigWatcher {
        return .{ .io = io, .path = path, .last = try ConfigSig.of(io, path) };
    }

    fn changed(self: *ConfigWatcher) !bool {
        const now = try ConfigSig.of(self.io, self.path);
        if (ConfigSig.eql(self.last, now)) return false;

        try std.Io.sleep(self.io, reload_debounce, .awake);
        const settled = try ConfigSig.of(self.io, self.path);
        if (ConfigSig.eql(self.last, settled)) return false;
        self.last = settled;
        return true;
    }

    pub fn waitReload(self: *ConfigWatcher) !void {
        while (true) {
            try std.Io.sleep(self.io, reload_poll, .awake);
            const reload = self.changed() catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => {
                    std.log.warn("daemon: cannot inspect {s}: {}, retrying", .{ self.path, err });
                    try std.Io.sleep(self.io, .fromSeconds(5), .awake);
                    continue;
                },
            };
            if (reload) return;
        }
    }
};

test "watch only the configured file through creation, edits, replacement and deletion" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(std.testing.allocator, &.{
        ".zig-cache/tmp", &tmp.sub_path, "hosts.json",
    });
    defer std.testing.allocator.free(path);
    var watcher = try ConfigWatcher.init(io, path);
    try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = "[]" });
    try std.testing.expect(!try watcher.changed());

    try tmp.dir.writeFile(io, .{ .sub_path = "hosts.json", .data = "[]" });
    try std.testing.expect(try watcher.changed());
    try tmp.dir.writeFile(io, .{ .sub_path = "hosts.json", .data = "[{}]" });
    try std.testing.expect(try watcher.changed());
    try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = "[{}]" });
    try std.testing.expect(!try watcher.changed());
    try tmp.dir.rename("other", tmp.dir, "hosts.json", io);
    try std.testing.expect(try watcher.changed());
    try tmp.dir.deleteFile(io, "hosts.json");
    try std.testing.expect(try watcher.changed());
    try std.testing.expect(!try watcher.changed());
}

test "inspection errors are distinct from missing configuration" {
    try std.testing.expectError(error.NotDir, ConfigWatcher.init(std.testing.io, "/dev/null/hosts"));
}
