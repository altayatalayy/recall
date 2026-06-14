const std = @import("std");
const c = @import("sqlite_c");
const builtin = @import("builtin");

const recall = @import("recall_shared");
const log = std.log;
const openState = recall.openState;

pub const StateDb = struct {
    io: std.Io,
    path: [:0]const u8,
    db: *c.sqlite3,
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
        _ = c.sqlite3_close(self.db);
    }

    pub fn recover(self: *StateDb, host: []const u8) void {
        if (inodeOf(self.io, self.path)) |ino| {
            if (self.inode != null and self.inode.? == ino) return;
        }

        const fresh = openState(self.path) catch |err| {
            log.err("daemon[{s}]: reopen state db failed: {}", .{ host, err });
            return;
        };
        _ = c.sqlite3_close(self.db);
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

fn cleanupDb(io: std.Io, alloc: std.mem.Allocator, path: []const u8) void {
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    for ([_][]const u8{ "-wal", "-shm" }) |suffix| {
        const p = std.fmt.allocPrint(alloc, "{s}{s}", .{ path, suffix }) catch continue;
        defer alloc.free(p);
        std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    }
}

test "recreates the state db after it is deleted" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const db_path = "/tmp/recall-db-recreate-test.db";
    cleanupDb(io, alloc, db_path);
    defer cleanupDb(io, alloc, db_path);

    var state = try StateDb.open(io, db_path);
    defer state.deinit();
    const first = inodeOf(io, db_path) orelse return error.TestUnexpectedResult;

    cleanupDb(io, alloc, db_path);
    try std.testing.expect(inodeOf(io, db_path) == null);

    state.recover("test");

    const after = inodeOf(io, db_path) orelse return error.TestUnexpectedResult;
    try std.testing.expect(after != first);
    try std.testing.expect((try recall.tmux_db.loadSession(alloc, state.db, "test", "absent")) == null);
}
