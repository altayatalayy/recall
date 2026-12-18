const std = @import("std");
const sqlite = @import("sqlite");
const builtin = @import("builtin");

const recall = @import("recall_shared");
const log = std.log;
const openState = recall.openState;

pub const StateDb = struct {
    io: std.Io,
    path: [:0]const u8,
    db: sqlite.Db,
    inode: ?std.Io.File.INode,

    pub fn open(io: std.Io, path: [:0]const u8) !StateDb {
        return .{
            .io = io,
            .path = path,
            .db = try openState(path),
            .inode = inodeOf(io, path),
        };
    }

    pub fn deinit(self: *StateDb) void {
        self.db.deinit();
    }

    pub fn recover(self: *StateDb, host: []const u8) void {
        if (inodeOf(self.io, self.path)) |ino| {
            if (self.inode != null and self.inode.? == ino) return;
        }

        const fresh = openState(self.path) catch |err| {
            log.err("daemon[{s}]: reopen state db failed: {}", .{ host, err });
            return;
        };
        self.db.deinit();
        self.db = fresh;
        self.inode = inodeOf(self.io, self.path);
        if (!builtin.is_test) {
            log.warn("daemon[{s}]: state db was deleted, recreated", .{host});
        }
    }
};

pub fn inodeOf(io: std.Io, path: []const u8) ?std.Io.File.INode {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return st.inode;
}

test "recreates the state db after it is deleted" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try std.fmt.allocPrintSentinel(alloc, ".zig-cache/tmp/{s}/state.db", .{
        &tmp.sub_path,
    }, 0);
    defer alloc.free(db_path);

    var state = try StateDb.open(io, db_path);
    defer state.deinit();
    const first = inodeOf(io, db_path) orelse return error.TestUnexpectedResult;

    try tmp.dir.deleteFile(io, "state.db");
    try std.testing.expect(inodeOf(io, db_path) == null);

    state.recover("test");

    const after = inodeOf(io, db_path) orelse return error.TestUnexpectedResult;
    try std.testing.expect(after != first);
    const missing = try recall.tmux_db.loadSession(alloc, &state.db, "test", "absent");
    try std.testing.expect(missing == null);
}
