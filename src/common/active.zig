//! Per-terminal foreground attach rows.
const std = @import("std");
const c = @import("sqlite_c");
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

pub fn write(db: *c.sqlite3, rec: Record, updated_at: i64) !void {
    const stmt = try sql.prepare(db,
        \\INSERT INTO attach_state(terminal_id, host, session_name, attach_pid, updated_at)
        \\VALUES(?1, ?2, ?3, ?4, ?5)
        \\ON CONFLICT(terminal_id) DO UPDATE SET
        \\    host = excluded.host,
        \\    session_name = excluded.session_name,
        \\    attach_pid = excluded.attach_pid,
        \\    updated_at = excluded.updated_at;
    );
    defer _ = c.sqlite3_finalize(stmt);
    try sql.bindText(stmt, 1, rec.terminal_id);
    try sql.bindText(stmt, 2, rec.host);
    try sql.bindText(stmt, 3, rec.session);
    try sql.bindI64(stmt, 4, rec.attach_pid);
    try sql.bindI64(stmt, 5, updated_at);
    try sql.stepDone(stmt);
}

pub fn remove(db: *c.sqlite3, terminal_id: []const u8) !void {
    const stmt = try sql.prepare(db, "DELETE FROM attach_state WHERE terminal_id = ?1;");
    defer _ = c.sqlite3_finalize(stmt);
    try sql.bindText(stmt, 1, terminal_id);
    try sql.stepDone(stmt);
}

pub fn read(alloc: std.mem.Allocator, db: *c.sqlite3, terminal_id: []const u8) !?Owned {
    const stmt = try sql.prepare(
        db,
        "SELECT terminal_id, host, session_name, attach_pid FROM attach_state WHERE terminal_id = ?1;",
    );
    defer _ = c.sqlite3_finalize(stmt);
    try sql.bindText(stmt, 1, terminal_id);

    switch (try sql.stepRowOrDone(stmt)) {
        .done => return null,
        .row => {},
    }

    const owned_terminal_id = try sql.colTextDup(alloc, stmt, 0);
    errdefer alloc.free(owned_terminal_id);
    const host = try sql.colTextDup(alloc, stmt, 1);
    errdefer alloc.free(host);
    const session = try sql.colTextDup(alloc, stmt, 2);
    errdefer alloc.free(session);

    return .{
        .alloc = alloc,
        .record = .{
            .terminal_id = owned_terminal_id,
            .host = host,
            .session = session,
            .attach_pid = c.sqlite3_column_int64(stmt, 3),
        },
    };
}

pub fn updateTerminalSession(
    db: *c.sqlite3,
    host: []const u8,
    terminal_id: []const u8,
    session: []const u8,
    updated_at: i64,
) !void {
    const stmt = try sql.prepare(db, "UPDATE attach_state SET session_name = ?3, updated_at = ?4 WHERE host = ?1 AND terminal_id = ?2;");
    defer _ = c.sqlite3_finalize(stmt);
    try sql.bindText(stmt, 1, host);
    try sql.bindText(stmt, 2, terminal_id);
    try sql.bindText(stmt, 3, session);
    try sql.bindI64(stmt, 4, updated_at);
    try sql.stepDone(stmt);
}

pub fn updateHostSession(
    db: *c.sqlite3,
    host: []const u8,
    session: []const u8,
    updated_at: i64,
) !void {
    const stmt = try sql.prepare(db, "UPDATE attach_state SET session_name = ?2, updated_at = ?3 WHERE host = ?1;");
    defer _ = c.sqlite3_finalize(stmt);
    try sql.bindText(stmt, 1, host);
    try sql.bindText(stmt, 2, session);
    try sql.bindI64(stmt, 3, updated_at);
    try sql.stepDone(stmt);
}

test "write, read, update and remove a record" {
    const alloc = std.testing.allocator;
    const db = try sql.openState(":memory:");
    defer _ = c.sqlite3_close(db);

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
