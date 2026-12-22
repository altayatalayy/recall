const std = @import("std");
const sqlite = @import("sqlite");
const sql = @import("../common/db.zig");
const model = @import("model.zig");

pub fn ensureSchema(db: *sqlite.Db) !void {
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
    try db.execMulti(schema, .{});

    if (try hasAddedColumns(db)) return;

    try db.exec("BEGIN IMMEDIATE", .{}, .{});
    errdefer db.exec("ROLLBACK", .{}, .{}) catch |err|
        std.log.err("schema rollback failed: {}", .{err});
    // Another connection may have migrated while we waited for the write lock.
    inline for (added_columns) |column| if (!try hasColumn(db, column)) {
        try db.exec(
            "ALTER TABLE " ++ column.table ++ " ADD COLUMN " ++ column.name ++ " " ++ column.definition,
            .{},
            .{},
        );
    };
    try db.exec("COMMIT", .{}, .{});
}

const Column = struct {
    table: []const u8,
    name: []const u8,
    definition: []const u8,
};

/// Columns missing from databases that older versions created.
const added_columns = [_]Column{
    // Older snapshots cannot distinguish custom names. Preserve them all.
    .{
        .table = "windows",
        .name = "automatic_rename",
        .definition = "INTEGER NOT NULL DEFAULT 0 CHECK (automatic_rename IN (0, 1))",
    },
    .{ .table = "sessions", .name = "directory", .definition = "TEXT" },
    .{ .table = "sessions", .name = "last_used", .definition = "INTEGER" },
    .{
        .table = "sessions",
        .name = "live",
        .definition = "INTEGER NOT NULL DEFAULT 0 CHECK (live IN (0, 1))",
    },
};

fn hasColumn(db: *sqlite.Db, comptime column: Column) !bool {
    const query = "SELECT 1 FROM pragma_table_info('" ++ column.table ++ "') WHERE name = '" ++
        column.name ++ "'";
    return try db.one(u32, query, .{}, .{}) != null;
}

fn hasAddedColumns(db: *sqlite.Db) !bool {
    inline for (added_columns) |column| if (!try hasColumn(db, column)) return false;
    return true;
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

pub fn clearRuntimeDetachSequences(db: *sqlite.Db) !void {
    try db.exec("DELETE FROM runtime_detach_sequence", .{}, .{});
}

pub fn deleteRuntimeDetachSequence(db: *sqlite.Db, host: []const u8, session: []const u8) !void {
    try db.exec(
        "DELETE FROM runtime_detach_sequence WHERE host_id = ? AND session_id = ?",
        .{},
        .{ host, session },
    );
}

pub fn upsertRuntimeDetachSequence(
    db: *sqlite.Db,
    host: []const u8,
    session: []const u8,
    prefix_key: []const u8,
    detach_key: []const u8,
    sequence_bytes: []const u8,
    updated_at_ms: i64,
) !void {
    if (sequence_bytes.len == 0) return error.BadRuntimeDetachSequence;

    try db.exec(
        \\INSERT INTO runtime_detach_sequence(host_id, session_id, prefix_key, detach_key,
        \\    sequence_bytes, updated_at_ms)
        \\VALUES(?, ?, ?, ?, ?, ?)
        \\ON CONFLICT(host_id, session_id) DO UPDATE SET
        \\    prefix_key = excluded.prefix_key,
        \\    detach_key = excluded.detach_key,
        \\    sequence_bytes = excluded.sequence_bytes,
        \\    updated_at_ms = excluded.updated_at_ms;
    , .{}, .{
        host,
        session,
        prefix_key,
        detach_key,
        sqlite.Blob{ .data = sequence_bytes },
        updated_at_ms,
    });
}

pub fn loadRuntimeDetachSequence(
    alloc: std.mem.Allocator,
    db: *sqlite.Db,
    host: []const u8,
    session: []const u8,
) !?RuntimeDetachSequence {
    return db.oneAlloc(RuntimeDetachSequence, alloc,
        \\SELECT prefix_key, detach_key, sequence_bytes FROM runtime_detach_sequence
        \\WHERE host_id = ? AND session_id = ?
    , .{}, .{ host, session });
}

/// Replace a live session within the caller's host transaction.
pub fn upsertSession(
    db: *sqlite.Db,
    host: []const u8,
    name: []const u8,
    session: *const model.Session,
) !void {
    // Deleting the session cascades to its windows and panes.
    try deleteSession(db, host, name);
    try db.exec(
        \\INSERT INTO sessions(host, session_name, active_window_index, directory, last_used, live)
        \\VALUES(?, ?, ?, ?, ?, 1)
    , .{}, .{
        host,
        name,
        session.active_window_index,
        @as(?[]const u8, session.directory),
        session.last_used,
    });

    var insert_window = try db.prepare(
        \\INSERT INTO windows(host, session_name, window_index, window_name, window_layout,
        \\                    window_zoomed_flag, active_pane_index, automatic_rename)
        \\VALUES(?, ?, ?, ?, ?, ?, ?, ?)
    );
    defer insert_window.deinit();

    var insert_pane = try db.prepare(
        \\INSERT INTO panes(host, session_name, window_index, pane_index, pane_cwd)
        \\VALUES(?, ?, ?, ?, ?)
    );
    defer insert_pane.deinit();

    var windows = session.windows.iterator();
    while (windows.next()) |entry| {
        const index = entry.key_ptr.*;
        const window = entry.value_ptr;
        defer insert_window.reset();
        try insert_window.exec(.{}, .{
            host,
            name,
            index,
            window.name,
            window.layout,
            window.is_zoomed,
            window.active_pane_index,
            window.automatic_rename,
        });

        var panes = window.panes.iterator();
        while (panes.next()) |pane| {
            defer insert_pane.reset();
            try insert_pane.exec(.{}, .{ host, name, index, pane.key_ptr.*, pane.value_ptr.cwd });
        }
    }
}

pub fn deleteSession(db: *sqlite.Db, host: []const u8, name: []const u8) !void {
    try db.exec("DELETE FROM sessions WHERE host = ? AND session_name = ?", .{}, .{ host, name });
}

/// Record a host's sessions as archived until a snapshot sees them again.
pub fn archiveHostSessions(db: *sqlite.Db, host: []const u8) !void {
    try db.exec("UPDATE sessions SET live = 0 WHERE host = ?", .{}, .{host});
}

/// Record an attach without waiting for the daemon's next snapshot.
pub fn touchSession(db: *sqlite.Db, host: []const u8, name: []const u8, now: i64) !void {
    try db.exec(
        "UPDATE sessions SET live = 1, last_used = ? WHERE host = ? AND session_name = ?",
        .{},
        .{ now, host, name },
    );
}

pub fn deleteHost(db: *sqlite.Db, host: []const u8) !void {
    try db.exec("BEGIN IMMEDIATE", .{}, .{});
    errdefer db.exec("ROLLBACK", .{}, .{}) catch |err|
        std.log.err("host rollback failed: {}", .{err});

    inline for (.{
        "DELETE FROM attach_state WHERE host = ?;",
        "DELETE FROM host_state WHERE host = ?;",
        "DELETE FROM host_status WHERE host = ?;",
        "DELETE FROM runtime_detach_sequence WHERE host_id = ?;",
        "DELETE FROM sessions WHERE host = ?;",
    }) |query| {
        try db.exec(query, .{}, .{host});
    }

    try db.exec("COMMIT", .{}, .{});
}

pub fn loadSession(
    alloc: std.mem.Allocator,
    db: *sqlite.Db,
    host: []const u8,
    name: []const u8,
) !?model.Session {
    const row = try db.oneAlloc(struct {
        active_window_index: u32,
        directory: ?[]u8,
    }, alloc,
        \\SELECT active_window_index, directory
        \\FROM sessions WHERE host = ? AND session_name = ?
    , .{}, .{ host, name }) orelse return null;
    var session = model.Session{
        .windows = .init(alloc),
        .active_window_index = row.active_window_index,
        .directory = row.directory,
    };
    errdefer session.deinit(alloc);

    var windows = try db.prepare(
        \\SELECT window_index, window_name, window_layout, window_zoomed_flag, active_pane_index,
        \\       automatic_rename
        \\FROM windows WHERE host = ? AND session_name = ?
    );
    defer windows.deinit();

    var window_rows = try windows.iterator(struct {
        index: u32,
        name: []u8,
        layout: []u8,
        zoomed: bool,
        active_pane: u32,
        automatic_rename: bool,
    }, .{ host, name });
    while (try window_rows.nextAlloc(alloc, .{})) |window| {
        errdefer alloc.free(window.name);
        errdefer alloc.free(window.layout);
        try session.windows.put(window.index, .{
            .name = window.name,
            .automatic_rename = window.automatic_rename,
            .layout = window.layout,
            .is_zoomed = window.zoomed,
            .active_pane_index = window.active_pane,
            .panes = .init(alloc),
        });
    }

    var panes = try db.prepare(
        \\SELECT window_index, pane_index, pane_cwd
        \\FROM panes WHERE host = ? AND session_name = ?
    );
    defer panes.deinit();

    var pane_rows = try panes.iterator(struct {
        window: u32,
        index: u32,
        cwd: []u8,
    }, .{ host, name });
    while (try pane_rows.nextAlloc(alloc, .{})) |pane| {
        errdefer alloc.free(pane.cwd);
        const window = session.windows.getPtr(pane.window) orelse return error.BadDbData;
        try window.panes.put(pane.index, .{ .cwd = pane.cwd });
    }

    return session;
}

/// Session names across all hosts, without duplicates. The caller owns the names and the slice.
pub fn listAllNames(alloc: std.mem.Allocator, db: *sqlite.Db) ![][]u8 {
    var stmt = try db.prepare("SELECT DISTINCT session_name FROM sessions ORDER BY session_name");
    defer stmt.deinit();
    return stmt.all([]u8, alloc, .{}, .{});
}

pub const SessionSummary = struct {
    name: []u8,
    last_used: ?i64,
    live: bool,

    pub fn deinit(self: SessionSummary, alloc: std.mem.Allocator) void {
        alloc.free(self.name);
    }
};

pub fn freeSummaries(alloc: std.mem.Allocator, summaries: []SessionSummary) void {
    for (summaries) |summary| summary.deinit(alloc);
    alloc.free(summaries);
}

pub fn listSessions(alloc: std.mem.Allocator, db: *sqlite.Db, host: []const u8) ![]SessionSummary {
    var stmt = try db.prepare(
        \\SELECT session_name, last_used, live FROM sessions WHERE host = ? ORDER BY session_name
    );
    defer stmt.deinit();

    return stmt.all(SessionSummary, alloc, .{}, .{host});
}

pub fn setActiveSession(db: *sqlite.Db, host: []const u8, name: []const u8) !void {
    try db.exec(
        "INSERT OR REPLACE INTO host_state(host, active_session_name) VALUES(?, ?)",
        .{},
        .{ host, name },
    );
}

pub fn getActiveSession(alloc: std.mem.Allocator, db: *sqlite.Db, host: []const u8) !?[]u8 {
    return db.oneAlloc(
        []u8,
        alloc,
        "SELECT active_session_name FROM host_state WHERE host = ?",
        .{},
        .{host},
    );
}

/// Record whether the daemon currently has a live connection to `host`. The
/// display reads this to mark unreachable hosts without doing its own probe.
pub fn setHostOnline(db: *sqlite.Db, host: []const u8, online: bool, now: i64) !void {
    try db.exec(
        "INSERT OR REPLACE INTO host_status(host, online, updated_at) VALUES(?, ?, ?)",
        .{},
        .{ host, online, now },
    );
}

/// Null means the daemon has not probed this host yet.
pub fn getHostOnline(db: *sqlite.Db, host: []const u8) !?bool {
    return db.one(bool, "SELECT online FROM host_status WHERE host = ?", .{}, .{host});
}

fn oneWindowSession(alloc: std.mem.Allocator) !model.Session {
    var session: model.Session = .{ .windows = .init(alloc), .active_window_index = 0 };
    var window: model.Window = .{
        .name = try alloc.dupe(u8, "edit"),
        .layout = try alloc.dupe(u8, "layout0"),
        .active_pane_index = 1,
        .is_zoomed = true,
        .automatic_rename = true,
        .panes = .init(alloc),
    };
    try window.panes.put(0, .{ .cwd = try alloc.dupe(u8, "/tmp") });
    try window.panes.put(1, .{ .cwd = try alloc.dupe(u8, "/var") });
    try session.windows.put(0, window);
    return session;
}

test "upsertSession roundtrips via loadSession" {
    const alloc = std.testing.allocator;
    var connection = try sql.openState(":memory:");
    defer connection.deinit();
    const db = &connection;

    var session = try oneWindowSession(alloc);
    defer session.deinit(alloc);
    session.directory = try alloc.dupe(u8, "/srv");
    try upsertSession(db, "local", "s1", &session);

    var loaded = (try loadSession(alloc, db, "local", "s1")) orelse return error.TestUnexpectedResult;
    defer loaded.deinit(alloc);
    try std.testing.expect(model.Session.eql(&session, &loaded));
}

test "schema upgrade preserves old snapshots" {
    const alloc = std.testing.allocator;
    var db = try sql.openState(":memory:");
    defer db.deinit();
    var session = try oneWindowSession(alloc);
    defer session.deinit(alloc);
    try upsertSession(&db, "local", "work", &session);
    try db.exec("ALTER TABLE windows DROP COLUMN automatic_rename", .{}, .{});
    try db.exec("ALTER TABLE sessions DROP COLUMN directory", .{}, .{});

    try ensureSchema(&db);
    try ensureSchema(&db);
    var loaded = (try loadSession(alloc, &db, "local", "work")).?;
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(null, loaded.directory);
    const window = loaded.windows.get(0).?;
    try std.testing.expect(!window.automatic_rename);
    try std.testing.expectEqualStrings("edit", window.name);
}

test "listSessions reports live state and last use" {
    const alloc = std.testing.allocator;
    var db = try sql.openState(":memory:");
    defer db.deinit();
    var session = try oneWindowSession(alloc);
    defer session.deinit(alloc);
    try upsertSession(&db, "local", "closed", &session);
    session.last_used = 50;
    try upsertSession(&db, "local", "opened", &session);
    try archiveHostSessions(&db, "local");
    try touchSession(&db, "local", "opened", 60);

    const list = try listSessions(alloc, &db, "local");
    defer freeSummaries(alloc, list);
    try std.testing.expectEqual(2, list.len);
    try std.testing.expect(!list[0].live);
    try std.testing.expectEqual(null, list[0].last_used);
    try std.testing.expect(list[1].live);
    try std.testing.expectEqual(60, list[1].last_used);
}

test "upsertSession of one session preserves the others (archived survive)" {
    const alloc = std.testing.allocator;
    var connection = try sql.openState(":memory:");
    defer connection.deinit();
    const db = &connection;

    var session = try oneWindowSession(alloc);
    defer session.deinit(alloc);

    try upsertSession(db, "local", "archived", &session);
    try upsertSession(db, "local", "live", &session);
    try upsertSession(db, "local", "live", &session); // re-upserting "live" must not drop "archived"

    const names = try listSessions(alloc, db, "local");
    defer freeSummaries(alloc, names);
    try std.testing.expectEqual(@as(usize, 2), names.len);

    var archived = (try loadSession(alloc, db, "local", "archived")) orelse return error.TestUnexpectedResult;
    archived.deinit(alloc);
}

test "deleteSession removes the session and is a no-op when absent" {
    const alloc = std.testing.allocator;
    var connection = try sql.openState(":memory:");
    defer connection.deinit();
    const db = &connection;

    var session = try oneWindowSession(alloc);
    defer session.deinit(alloc);

    try upsertSession(db, "local", "gone", &session);
    try deleteSession(db, "local", "gone");
    try deleteSession(db, "local", "never-existed");
    try std.testing.expect((try loadSession(alloc, db, "local", "gone")) == null);
}

test "deleteHost removes all host-scoped tmux rows and cascades children" {
    const alloc = std.testing.allocator;
    var connection = try sql.openState(":memory:");
    defer connection.deinit();
    const db = &connection;

    var session = try oneWindowSession(alloc);
    defer session.deinit(alloc);

    try upsertSession(db, "gone", "work", &session);
    try upsertSession(db, "keep", "work", &session);
    try setActiveSession(db, "gone", "work");
    try setHostOnline(db, "gone", true, 100);

    try deleteHost(db, "gone");

    inline for (.{ "windows", "panes" }) |table| {
        const count = try db.one(
            usize,
            "SELECT count(*) FROM " ++ table ++ " WHERE host = ?",
            .{},
            .{"gone"},
        );
        try std.testing.expectEqual(@as(?usize, 0), count);
    }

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
    var connection = try sql.openState(":memory:");
    defer connection.deinit();
    const db = &connection;

    var session = try oneWindowSession(alloc);
    defer session.deinit(alloc);

    try upsertSession(db, "local", "work", &session);
    try upsertSession(db, "devbox", "work", &session);

    // Same name, two hosts → two distinct rows; each host lists exactly one.
    const local_names = try listSessions(alloc, db, "local");
    defer freeSummaries(alloc, local_names);
    try std.testing.expectEqual(@as(usize, 1), local_names.len);

    // Deleting "work" on local leaves devbox's "work" intact.
    try deleteSession(db, "local", "work");
    try std.testing.expect((try loadSession(alloc, db, "local", "work")) == null);
    var dev = (try loadSession(alloc, db, "devbox", "work")) orelse return error.TestUnexpectedResult;
    dev.deinit(alloc);
}

test "host online status is unknown until set, then read back per host" {
    var connection = try sql.openState(":memory:");
    defer connection.deinit();
    const db = &connection;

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
    var connection = try sql.openState(":memory:");
    defer connection.deinit();
    const database = &connection;

    try upsertRuntimeDetachSequence(database, "local", "work", "C-b", "d", "\x02d", 1000);
    var got = (try loadRuntimeDetachSequence(alloc, database, "local", "work")) orelse return error.TestUnexpectedResult;
    defer got.deinit(alloc);
    try std.testing.expectEqualStrings("C-b", got.prefix_key);
    try std.testing.expectEqualStrings("d", got.detach_key);
    try std.testing.expectEqualStrings("\x02d", got.sequence_bytes);

    try upsertRuntimeDetachSequence(database, "local", "work", "C-a", "d", "\x00d", 2000);
    var updated = (try loadRuntimeDetachSequence(alloc, database, "local", "work")) orelse return error.TestUnexpectedResult;
    defer updated.deinit(alloc);
    try std.testing.expectEqualStrings("C-a", updated.prefix_key);
    try std.testing.expectEqualStrings("\x00d", updated.sequence_bytes);

    try deleteRuntimeDetachSequence(database, "local", "work");
    try std.testing.expect((try loadRuntimeDetachSequence(alloc, database, "local", "work")) == null);

    try upsertRuntimeDetachSequence(database, "local", "work", "C-a", "d", "\x01d", 3000);
    try clearRuntimeDetachSequences(database);
    try std.testing.expect((try loadRuntimeDetachSequence(alloc, database, "local", "work")) == null);
}

test "runtime detach sequence rejects empty bytes" {
    var connection = try sql.openState(":memory:");
    defer connection.deinit();
    const database = &connection;
    try std.testing.expectError(error.BadRuntimeDetachSequence, upsertRuntimeDetachSequence(database, "local", "work", "C-b", "d", "", 1000));
}

test "active session is stored per host, overwritten, and read back" {
    const alloc = std.testing.allocator;
    var connection = try sql.openState(":memory:");
    defer connection.deinit();
    const db = &connection;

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
