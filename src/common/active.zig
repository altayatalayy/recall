//! Per-terminal foreground attach rows.
const std = @import("std");
const sqlite = @import("sqlite");
const sql = @import("db.zig");

pub const Record = struct {
    terminal_id: []const u8,
    host: []const u8,
    session: []const u8,
    attach_pid: i64,
};

pub const Owned = struct {
    alloc: std.mem.Allocator,
    record: Record,

    pub fn deinit(self: *Owned) void {
        self.alloc.free(self.record.terminal_id);
        self.alloc.free(self.record.host);
        self.alloc.free(self.record.session);
        self.* = undefined;
    }
};

pub fn write(db: *sqlite.Db, rec: Record, updated_at: i64) !void {
    try db.exec(
        \\INSERT INTO attach_state(terminal_id, host, session_name, attach_pid, updated_at)
        \\VALUES(?, ?, ?, ?, ?)
        \\ON CONFLICT(terminal_id) DO UPDATE SET
        \\    host = excluded.host,
        \\    session_name = excluded.session_name,
        \\    attach_pid = excluded.attach_pid,
        \\    updated_at = excluded.updated_at;
    , .{}, .{ rec.terminal_id, rec.host, rec.session, rec.attach_pid, updated_at });
}

pub fn remove(db: *sqlite.Db, terminal_id: []const u8) !void {
    try db.exec("DELETE FROM attach_state WHERE terminal_id = ?", .{}, .{terminal_id});
}

pub fn read(alloc: std.mem.Allocator, db: *sqlite.Db, terminal_id: []const u8) !?Owned {
    const record = try db.oneAlloc(Record, alloc,
        \\SELECT terminal_id, host, session_name, attach_pid
        \\FROM attach_state WHERE terminal_id = ?
    , .{}, .{terminal_id}) orelse return null;

    return .{
        .alloc = alloc,
        .record = record,
    };
}

pub fn updateTerminalSession(
    db: *sqlite.Db,
    host: []const u8,
    terminal_id: []const u8,
    session: []const u8,
    updated_at: i64,
) !void {
    try db.exec(
        \\UPDATE attach_state SET session_name = ?, updated_at = ?
        \\WHERE host = ? AND terminal_id = ?
    , .{}, .{ session, updated_at, host, terminal_id });
}

pub fn updateHostSession(
    db: *sqlite.Db,
    host: []const u8,
    session: []const u8,
    updated_at: i64,
) !void {
    try db.exec(
        "UPDATE attach_state SET session_name = ?, updated_at = ? WHERE host = ?",
        .{},
        .{ session, updated_at, host },
    );
}

test "write, read, update and remove a record" {
    const alloc = std.testing.allocator;
    var connection = try sql.openState(":memory:");
    defer connection.deinit();
    const db = &connection;

    try write(db, .{
        .terminal_id = "/dev/pts/7",
        .host = "devbox",
        .session = "rop",
        .attach_pid = 18422,
    }, 10);

    var got = (try read(alloc, db, "/dev/pts/7")) orelse return error.TestUnexpectedResult;
    defer got.deinit();
    try std.testing.expectEqualStrings("devbox", got.record.host);
    try std.testing.expectEqualStrings("rop", got.record.session);
    try std.testing.expectEqual(@as(i64, 18422), got.record.attach_pid);

    try updateTerminalSession(db, "devbox", "/dev/pts/7", "next", 11);
    var updated = (try read(alloc, db, "/dev/pts/7")) orelse return error.TestUnexpectedResult;
    defer updated.deinit();
    try std.testing.expectEqualStrings("next", updated.record.session);

    try updateHostSession(db, "devbox", "remote-next", 12);
    var host_updated = (try read(alloc, db, "/dev/pts/7")) orelse return error.TestUnexpectedResult;
    defer host_updated.deinit();
    try std.testing.expectEqualStrings("remote-next", host_updated.record.session);

    try remove(db, "/dev/pts/7");
    try std.testing.expect((try read(alloc, db, "/dev/pts/7")) == null);
}
