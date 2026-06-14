const std = @import("std");
pub const c = @import("sqlite_c");
const sql = @import("../common/db.zig");
const model = @import("model.zig");

pub fn ensureSchema(db: *c.sqlite3) !void {
    const schema: [:0]const u8 =
        \\CREATE TABLE IF NOT EXISTS app_state (
        \\    key   TEXT PRIMARY KEY CHECK (length(key) > 0),
        \\    value TEXT NOT NULL
        \\);
        \\
        \\CREATE TABLE IF NOT EXISTS host_state (
        \\    host                TEXT PRIMARY KEY CHECK (length(host) > 0),
        \\    active_session_name TEXT NOT NULL
        \\);
        \\
        \\CREATE TABLE IF NOT EXISTS host_status (
        \\    host        TEXT PRIMARY KEY CHECK (length(host) > 0),
        \\    online      INTEGER NOT NULL CHECK (online IN (0, 1)),
        \\    updated_at  INTEGER NOT NULL
        \\);
        \\
        \\CREATE TABLE IF NOT EXISTS attach_state (
        \\    terminal_id          TEXT PRIMARY KEY CHECK (length(terminal_id) > 0),
        \\    host                 TEXT NOT NULL CHECK (length(host) > 0),
        \\    session_name         TEXT NOT NULL CHECK (length(session_name) > 0),
        \\    attach_pid           INTEGER NOT NULL CHECK (attach_pid > 0),
        \\    updated_at           INTEGER NOT NULL
        \\);
        \\
        \\CREATE INDEX IF NOT EXISTS attach_state_host_idx ON attach_state(host);
        \\
        \\CREATE TABLE IF NOT EXISTS runtime_detach_sequence (
        \\    host_id TEXT NOT NULL,
        \\    session_id TEXT NOT NULL,
        \\    prefix_key TEXT NOT NULL,
        \\    detach_key TEXT NOT NULL,
        \\    sequence_bytes BLOB NOT NULL,
        \\    updated_at_ms INTEGER NOT NULL,
        \\    PRIMARY KEY (host_id, session_id)
        \\);
        \\
        \\CREATE TABLE IF NOT EXISTS sessions (
        \\    host                TEXT NOT NULL DEFAULT 'local' CHECK (length(host) > 0),
        \\    session_name        TEXT NOT NULL CHECK (length(session_name) > 0),
        \\    active_window_index INTEGER NOT NULL CHECK (active_window_index >= 0),
        \\    PRIMARY KEY (host, session_name)
        \\);
        \\
        \\CREATE TABLE IF NOT EXISTS windows (
        \\    host                TEXT NOT NULL DEFAULT 'local',
        \\    session_name        TEXT NOT NULL,
        \\    window_index        INTEGER NOT NULL CHECK (window_index >= 0),
        \\    window_name         TEXT NOT NULL,
        \\    window_layout       TEXT NOT NULL,
        \\    window_zoomed_flag  INTEGER NOT NULL CHECK (window_zoomed_flag IN (0, 1)),
        \\    active_pane_index   INTEGER NOT NULL CHECK (active_pane_index >= 0),
        \\    PRIMARY KEY (host, session_name, window_index),
        \\    FOREIGN KEY (host, session_name) REFERENCES sessions(host, session_name) ON DELETE CASCADE
        \\);
        \\
        \\CREATE TABLE IF NOT EXISTS panes (
        \\    host          TEXT NOT NULL DEFAULT 'local',
        \\    session_name  TEXT NOT NULL,
        \\    window_index  INTEGER NOT NULL CHECK (window_index >= 0),
        \\    pane_index    INTEGER NOT NULL CHECK (pane_index >= 0),
        \\    pane_cwd      TEXT NOT NULL,
        \\    PRIMARY KEY (host, session_name, window_index, pane_index),
        \\    FOREIGN KEY (host, session_name, window_index)
        \\        REFERENCES windows(host, session_name, window_index) ON DELETE CASCADE
        \\);
    ;
    try sql.exec(db, schema);
    try dropObsoleteAttachDetachColumn(db);
}

fn dropObsoleteAttachDetachColumn(db: *c.sqlite3) !void {
    const stmt = try sql.prepare(db, "PRAGMA table_info(attach_state);");
    defer _ = c.sqlite3_finalize(stmt);
    while (try sql.stepRowOrDone(stmt) == .row) {
        const p = c.sqlite3_column_text(stmt, 1) orelse return error.BadDbData;
        const n = c.sqlite3_column_bytes(stmt, 1);
        const name: []const u8 = @as([*]const u8, @ptrCast(p))[0..@as(usize, @intCast(n))];
        if (std.mem.eql(u8, name, "detach_char_sequence")) {
            try sql.exec(db, "ALTER TABLE attach_state DROP COLUMN detach_char_sequence;");
            return;
        }
    }
}

pub const RuntimeDetachSequence = struct {
    prefix_key: []u8,
    detach_key: []u8,
    sequence_bytes: []u8,

    pub fn deinit(self: *RuntimeDetachSequence, alloc: std.mem.Allocator) void {
        alloc.free(self.prefix_key);
        alloc.free(self.detach_key);
        alloc.free(self.sequence_bytes);
        self.* = undefined;
    }
};

pub fn clearRuntimeDetachSequences(db: *c.sqlite3) !void {
    try sql.exec(db, "DELETE FROM runtime_detach_sequence;");
}

pub fn deleteRuntimeDetachSequence(db: *c.sqlite3, host: []const u8, session: []const u8) !void {
    const stmt = try sql.prepare(db, "DELETE FROM runtime_detach_sequence WHERE host_id = ?1 AND session_id = ?2;");
    defer _ = c.sqlite3_finalize(stmt);
    try sql.bindText(stmt, 1, host);
    try sql.bindText(stmt, 2, session);
    try sql.stepDone(stmt);
}

pub fn upsertRuntimeDetachSequence(
    db: *c.sqlite3,
    host: []const u8,
    session: []const u8,
    prefix_key: []const u8,
    detach_key: []const u8,
    sequence_bytes: []const u8,
    updated_at_ms: i64,
) !void {
    if (sequence_bytes.len == 0) return error.BadRuntimeDetachSequence;
    const stmt = try sql.prepare(db,
        \\INSERT INTO runtime_detach_sequence(host_id, session_id, prefix_key, detach_key, sequence_bytes, updated_at_ms)
        \\VALUES(?1, ?2, ?3, ?4, ?5, ?6)
        \\ON CONFLICT(host_id, session_id) DO UPDATE SET
        \\    prefix_key = excluded.prefix_key,
        \\    detach_key = excluded.detach_key,
        \\    sequence_bytes = excluded.sequence_bytes,
        \\    updated_at_ms = excluded.updated_at_ms;
    );
    defer _ = c.sqlite3_finalize(stmt);
    try sql.bindText(stmt, 1, host);
    try sql.bindText(stmt, 2, session);
    try sql.bindText(stmt, 3, prefix_key);
    try sql.bindText(stmt, 4, detach_key);
    try sql.bindBlob(stmt, 5, sequence_bytes);
    try sql.bindI64(stmt, 6, updated_at_ms);
    try sql.stepDone(stmt);
}

pub fn loadRuntimeDetachSequence(
    alloc: std.mem.Allocator,
    db: *c.sqlite3,
    host: []const u8,
    session: []const u8,
) !?RuntimeDetachSequence {
    const stmt = try sql.prepare(db, "SELECT prefix_key, detach_key, sequence_bytes FROM runtime_detach_sequence WHERE host_id = ?1 AND session_id = ?2;");
    defer _ = c.sqlite3_finalize(stmt);
    try sql.bindText(stmt, 1, host);
    try sql.bindText(stmt, 2, session);
    switch (try sql.stepRowOrDone(stmt)) {
        .done => return null,
        .row => {},
    }
    const prefix_key = try sql.colTextDup(alloc, stmt, 0);
    errdefer alloc.free(prefix_key);
    const detach_key = try sql.colTextDup(alloc, stmt, 1);
    errdefer alloc.free(detach_key);
    const sequence_bytes = try sql.colBlobDup(alloc, stmt, 2);
    errdefer alloc.free(sequence_bytes);
    return .{ .prefix_key = prefix_key, .detach_key = detach_key, .sequence_bytes = sequence_bytes };
}

/// Replace one session's full structure. Other sessions are untouched, so
/// archived (non-live) sessions survive a live-session sync.
pub fn upsertSession(
    db: *c.sqlite3,
    host: []const u8,
    name: []const u8,
    session: *const model.Session,
) !void {
    try sql.exec(db, "BEGIN IMMEDIATE;");
    errdefer sql.exec(db, "ROLLBACK;") catch {};

    // Deleting the session row cascades its windows and panes away.
    const stmt_del = try sql.prepare(db, "DELETE FROM sessions WHERE host = ?1 AND session_name = ?2;");
    defer _ = c.sqlite3_finalize(stmt_del);
    try sql.bindText(stmt_del, 1, host);
    try sql.bindText(stmt_del, 2, name);
    try sql.stepDone(stmt_del);

    const stmt_ses = try sql.prepare(db, "INSERT INTO sessions(host, session_name, active_window_index) VALUES(?1, ?2, ?3);");
    defer _ = c.sqlite3_finalize(stmt_ses);
    try sql.bindText(stmt_ses, 1, host);
    try sql.bindText(stmt_ses, 2, name);
    try sql.bindI64(stmt_ses, 3, @intCast(session.active_window_index));
    try sql.stepDone(stmt_ses);

    const stmt_win = try sql.prepare(
        db,
        "INSERT INTO windows(host, session_name, window_index, window_name, window_layout, window_zoomed_flag, active_pane_index) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7);",
    );
    defer _ = c.sqlite3_finalize(stmt_win);

    const stmt_pane = try sql.prepare(db, "INSERT INTO panes(host, session_name, window_index, pane_index, pane_cwd) VALUES(?1, ?2, ?3, ?4, ?5);");
    defer _ = c.sqlite3_finalize(stmt_pane);

    var wit = session.windows.iterator();
    while (wit.next()) |we| {
        const wi = we.key_ptr.*;
        const window = we.value_ptr;

        sql.resetClear(stmt_win);
        try sql.bindText(stmt_win, 1, host);
        try sql.bindText(stmt_win, 2, name);
        try sql.bindI64(stmt_win, 3, @intCast(wi));
        try sql.bindText(stmt_win, 4, window.name);
        try sql.bindText(stmt_win, 5, window.layout);
        try sql.bindBoolInt(stmt_win, 6, window.is_zoomed);
        try sql.bindI64(stmt_win, 7, @intCast(window.active_pane_index));
        try sql.stepDone(stmt_win);

        var pit = window.panes.iterator();
        while (pit.next()) |pe| {
            sql.resetClear(stmt_pane);
            try sql.bindText(stmt_pane, 1, host);
            try sql.bindText(stmt_pane, 2, name);
            try sql.bindI64(stmt_pane, 3, @intCast(wi));
            try sql.bindI64(stmt_pane, 4, @intCast(pe.key_ptr.*));
            try sql.bindText(stmt_pane, 5, pe.value_ptr.cwd);
            try sql.stepDone(stmt_pane);
        }
    }

    try sql.exec(db, "COMMIT;");
}

pub fn deleteSession(db: *c.sqlite3, host: []const u8, name: []const u8) !void {
    const stmt = try sql.prepare(db, "DELETE FROM sessions WHERE host = ?1 AND session_name = ?2;");
    defer _ = c.sqlite3_finalize(stmt);
    try sql.bindText(stmt, 1, host);
    try sql.bindText(stmt, 2, name);
    try sql.stepDone(stmt);
}

pub fn deleteHost(db: *c.sqlite3, host: []const u8) !void {
    try sql.exec(db, "BEGIN IMMEDIATE;");
    errdefer sql.exec(db, "ROLLBACK;") catch {};

    inline for (.{
        "DELETE FROM attach_state WHERE host = ?1;",
        "DELETE FROM host_state WHERE host = ?1;",
        "DELETE FROM host_status WHERE host = ?1;",
        "DELETE FROM runtime_detach_sequence WHERE host_id = ?1;",
        "DELETE FROM sessions WHERE host = ?1;",
    }) |query| {
        const stmt = try sql.prepare(db, query);
        defer _ = c.sqlite3_finalize(stmt);
        try sql.bindText(stmt, 1, host);
        try sql.stepDone(stmt);
    }

    try sql.exec(db, "COMMIT;");
}

pub fn loadSession(
    alloc: std.mem.Allocator,
    db: *c.sqlite3,
    host: []const u8,
    name: []const u8,
) !?model.Session {
    var session: model.Session = .{ .windows = .init(alloc), .active_window_index = 0 };
    errdefer session.deinit(alloc);

    {
        const stmt = try sql.prepare(db, "SELECT active_window_index FROM sessions WHERE host = ?1 AND session_name = ?2;");
        defer _ = c.sqlite3_finalize(stmt);
        try sql.bindText(stmt, 1, host);
        try sql.bindText(stmt, 2, name);
        switch (try sql.stepRowOrDone(stmt)) {
            .done => return null,
            .row => session.active_window_index = @intCast(c.sqlite3_column_int64(stmt, 0)),
        }
    }

    {
        const stmt = try sql.prepare(
            db,
            "SELECT window_index, window_name, window_layout, window_zoomed_flag, active_pane_index FROM windows WHERE host = ?1 AND session_name = ?2;",
        );
        defer _ = c.sqlite3_finalize(stmt);
        try sql.bindText(stmt, 1, host);
        try sql.bindText(stmt, 2, name);
        while (try sql.stepRowOrDone(stmt) == .row) {
            const wi: u32 = @intCast(c.sqlite3_column_int64(stmt, 0));
            const name_dup = try sql.colTextDup(alloc, stmt, 1);
            errdefer alloc.free(name_dup);
            const layout_dup = try sql.colTextDup(alloc, stmt, 2);
            errdefer alloc.free(layout_dup);
            try session.windows.put(wi, .{
                .name = name_dup,
                .layout = layout_dup,
                .is_zoomed = c.sqlite3_column_int(stmt, 3) != 0,
                .active_pane_index = @intCast(c.sqlite3_column_int64(stmt, 4)),
                .panes = .init(alloc),
            });
        }
    }

    {
        const stmt = try sql.prepare(db, "SELECT window_index, pane_index, pane_cwd FROM panes WHERE host = ?1 AND session_name = ?2;");
        defer _ = c.sqlite3_finalize(stmt);
        try sql.bindText(stmt, 1, host);
        try sql.bindText(stmt, 2, name);
        while (try sql.stepRowOrDone(stmt) == .row) {
            const wi: u32 = @intCast(c.sqlite3_column_int64(stmt, 0));
            const pi: u32 = @intCast(c.sqlite3_column_int64(stmt, 1));
            const window = session.windows.getPtr(wi) orelse return error.BadDbData;
            const cwd = try sql.colTextDup(alloc, stmt, 2);
            errdefer alloc.free(cwd);
            try window.panes.put(pi, .{ .cwd = cwd });
        }
    }

    return session;
}

pub fn listSessionNames(alloc: std.mem.Allocator, db: *c.sqlite3, host: []const u8) ![][]u8 {
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| alloc.free(n);
        names.deinit(alloc);
    }

    const stmt = try sql.prepare(db, "SELECT session_name FROM sessions WHERE host = ?1 ORDER BY session_name;");
    defer _ = c.sqlite3_finalize(stmt);
    try sql.bindText(stmt, 1, host);
    while (try sql.stepRowOrDone(stmt) == .row) {
        try names.append(alloc, try sql.colTextDup(alloc, stmt, 0));
    }
    return names.toOwnedSlice(alloc);
}

pub fn setActiveSession(db: *c.sqlite3, host: []const u8, name: []const u8) !void {
    const stmt = try sql.prepare(db, "INSERT OR REPLACE INTO host_state(host, active_session_name) VALUES(?1, ?2);");
    defer _ = c.sqlite3_finalize(stmt);
    try sql.bindText(stmt, 1, host);
    try sql.bindText(stmt, 2, name);
    try sql.stepDone(stmt);
}

pub fn getActiveSession(alloc: std.mem.Allocator, db: *c.sqlite3, host: []const u8) !?[]u8 {
    const stmt = try sql.prepare(db, "SELECT active_session_name FROM host_state WHERE host = ?1;");
    defer _ = c.sqlite3_finalize(stmt);
    try sql.bindText(stmt, 1, host);
    return switch (try sql.stepRowOrDone(stmt)) {
        .done => null,
        .row => try sql.colTextDup(alloc, stmt, 0),
    };
}

/// Record whether the daemon currently has a live connection to `host`. The
/// display reads this to mark unreachable hosts without doing its own probe.
pub fn setHostOnline(db: *c.sqlite3, host: []const u8, online: bool, now: i64) !void {
    const stmt = try sql.prepare(db, "INSERT OR REPLACE INTO host_status(host, online, updated_at) VALUES(?1, ?2, ?3);");
    defer _ = c.sqlite3_finalize(stmt);
    try sql.bindText(stmt, 1, host);
    try sql.bindBoolInt(stmt, 2, online);
    try sql.bindI64(stmt, 3, now);
    try sql.stepDone(stmt);
}

/// The daemon's last-recorded reachability for `host`: true/false, or null when
/// no daemon has reported on it yet (treat as unknown → not reachable).
pub fn getHostOnline(db: *c.sqlite3, host: []const u8) !?bool {
    const stmt = try sql.prepare(db, "SELECT online FROM host_status WHERE host = ?1;");
    defer _ = c.sqlite3_finalize(stmt);
    try sql.bindText(stmt, 1, host);
    return switch (try sql.stepRowOrDone(stmt)) {
        .done => null,
        .row => c.sqlite3_column_int(stmt, 0) != 0,
    };
}

fn oneWindowSession(alloc: std.mem.Allocator) !model.Session {
    var session: model.Session = .{ .windows = .init(alloc), .active_window_index = 0 };
    var window: model.Window = .{
        .name = try alloc.dupe(u8, "edit"),
        .layout = try alloc.dupe(u8, "layout0"),
        .active_pane_index = 1,
        .is_zoomed = true,
        .panes = .init(alloc),
    };
    try window.panes.put(0, .{ .cwd = try alloc.dupe(u8, "/tmp") });
    try window.panes.put(1, .{ .cwd = try alloc.dupe(u8, "/var") });
    try session.windows.put(0, window);
    return session;
}

test "upsertSession roundtrips via loadSession" {
    const alloc = std.testing.allocator;
    const db = try sql.openState(":memory:");
    defer _ = c.sqlite3_close(db);

    var session = try oneWindowSession(alloc);
    defer session.deinit(alloc);
    try upsertSession(db, "local", "s1", &session);

    var loaded = (try loadSession(alloc, db, "local", "s1")) orelse return error.TestUnexpectedResult;
    defer loaded.deinit(alloc);
    try std.testing.expect(model.Session.eql(&session, &loaded));
}

test "upsertSession of one session preserves the others (archived survive)" {
    const alloc = std.testing.allocator;
    const db = try sql.openState(":memory:");
    defer _ = c.sqlite3_close(db);

    var session = try oneWindowSession(alloc);
    defer session.deinit(alloc);

    try upsertSession(db, "local", "archived", &session);
    try upsertSession(db, "local", "live", &session);
    try upsertSession(db, "local", "live", &session); // re-upserting "live" must not drop "archived"

    const names = try listSessionNames(alloc, db, "local");
    defer {
        for (names) |n| alloc.free(n);
        alloc.free(names);
    }
    try std.testing.expectEqual(@as(usize, 2), names.len);

    var archived = (try loadSession(alloc, db, "local", "archived")) orelse return error.TestUnexpectedResult;
    archived.deinit(alloc);
}

test "deleteSession removes the session and is a no-op when absent" {
    const alloc = std.testing.allocator;
    const db = try sql.openState(":memory:");
    defer _ = c.sqlite3_close(db);

    var session = try oneWindowSession(alloc);
    defer session.deinit(alloc);

    try upsertSession(db, "local", "gone", &session);
    try deleteSession(db, "local", "gone");
    try deleteSession(db, "local", "never-existed");
    try std.testing.expect((try loadSession(alloc, db, "local", "gone")) == null);
}

test "deleteHost removes all host-scoped tmux rows and cascades children" {
    const alloc = std.testing.allocator;
    const db = try sql.openState(":memory:");
    defer _ = c.sqlite3_close(db);

    var session = try oneWindowSession(alloc);
    defer session.deinit(alloc);

    try upsertSession(db, "gone", "work", &session);
    try upsertSession(db, "keep", "work", &session);
    try setActiveSession(db, "gone", "work");
    try setHostOnline(db, "gone", true, 100);

    try deleteHost(db, "gone");

    try std.testing.expect((try loadSession(alloc, db, "gone", "work")) == null);
    try std.testing.expect((try getActiveSession(alloc, db, "gone")) == null);
    try std.testing.expect((try getHostOnline(db, "gone")) == null);

    var kept = (try loadSession(alloc, db, "keep", "work")) orelse return error.TestUnexpectedResult;
    kept.deinit(alloc);
}

// The (host, session_name) key keeps same-named sessions on different hosts
// separate: deleting/listing one host must not touch the other.
test "sessions on different hosts are independent rows" {
    const alloc = std.testing.allocator;
    const db = try sql.openState(":memory:");
    defer _ = c.sqlite3_close(db);

    var session = try oneWindowSession(alloc);
    defer session.deinit(alloc);

    try upsertSession(db, "local", "work", &session);
    try upsertSession(db, "devbox", "work", &session);

    // Same name, two hosts → two distinct rows; each host lists exactly one.
    const local_names = try listSessionNames(alloc, db, "local");
    defer {
        for (local_names) |n| alloc.free(n);
        alloc.free(local_names);
    }
    try std.testing.expectEqual(@as(usize, 1), local_names.len);

    // Deleting "work" on local leaves devbox's "work" intact.
    try deleteSession(db, "local", "work");
    try std.testing.expect((try loadSession(alloc, db, "local", "work")) == null);
    var dev = (try loadSession(alloc, db, "devbox", "work")) orelse return error.TestUnexpectedResult;
    dev.deinit(alloc);
}

test "host online status is unknown until set, then read back per host" {
    const db = try sql.openState(":memory:");
    defer _ = c.sqlite3_close(db);

    // No row yet → unknown (null), distinct from a recorded false.
    try std.testing.expect((try getHostOnline(db, "devbox")) == null);

    try setHostOnline(db, "devbox", true, 100);
    try std.testing.expectEqual(@as(?bool, true), try getHostOnline(db, "devbox"));

    // Overwrite in place; a second host is independent.
    try setHostOnline(db, "devbox", false, 200);
    try std.testing.expectEqual(@as(?bool, false), try getHostOnline(db, "devbox"));
    try std.testing.expect((try getHostOnline(db, "local")) == null);
}

test "runtime detach sequence is upserted, loaded and cleared" {
    const alloc = std.testing.allocator;
    const database = try sql.openState(":memory:");
    defer _ = c.sqlite3_close(database);

    try upsertRuntimeDetachSequence(database, "local", "work", "C-b", "d", "\x02d", 1000);
    var got = (try loadRuntimeDetachSequence(alloc, database, "local", "work")) orelse return error.TestUnexpectedResult;
    defer got.deinit(alloc);
    try std.testing.expectEqualStrings("C-b", got.prefix_key);
    try std.testing.expectEqualStrings("d", got.detach_key);
    try std.testing.expectEqualStrings("\x02d", got.sequence_bytes);

    try upsertRuntimeDetachSequence(database, "local", "work", "C-a", "d", "\x01d", 2000);
    var updated = (try loadRuntimeDetachSequence(alloc, database, "local", "work")) orelse return error.TestUnexpectedResult;
    defer updated.deinit(alloc);
    try std.testing.expectEqualStrings("C-a", updated.prefix_key);
    try std.testing.expectEqualStrings("\x01d", updated.sequence_bytes);

    try deleteRuntimeDetachSequence(database, "local", "work");
    try std.testing.expect((try loadRuntimeDetachSequence(alloc, database, "local", "work")) == null);

    try upsertRuntimeDetachSequence(database, "local", "work", "C-a", "d", "\x01d", 3000);
    try clearRuntimeDetachSequences(database);
    try std.testing.expect((try loadRuntimeDetachSequence(alloc, database, "local", "work")) == null);
}

test "runtime detach sequence rejects empty bytes" {
    const database = try sql.openState(":memory:");
    defer _ = c.sqlite3_close(database);
    try std.testing.expectError(error.BadRuntimeDetachSequence, upsertRuntimeDetachSequence(database, "local", "work", "C-b", "d", "", 1000));
}

test "active session is stored per host, overwritten, and read back" {
    const alloc = std.testing.allocator;
    const db = try sql.openState(":memory:");
    defer _ = c.sqlite3_close(db);

    try std.testing.expect((try getActiveSession(alloc, db, "local")) == null);

    try setActiveSession(db, "local", "work");
    const first = (try getActiveSession(alloc, db, "local")) orelse return error.TestUnexpectedResult;
    defer alloc.free(first);
    try std.testing.expectEqualStrings("work", first);

    try setActiveSession(db, "local", "other");
    const second = (try getActiveSession(alloc, db, "local")) orelse return error.TestUnexpectedResult;
    defer alloc.free(second);
    try std.testing.expectEqualStrings("other", second);

    // A different host keeps its own active session independently.
    try std.testing.expect((try getActiveSession(alloc, db, "devbox")) == null);
    try setActiveSession(db, "devbox", "remote");
    const dev = (try getActiveSession(alloc, db, "devbox")) orelse return error.TestUnexpectedResult;
    defer alloc.free(dev);
    try std.testing.expectEqualStrings("remote", dev);
}
