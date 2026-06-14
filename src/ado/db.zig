const std = @import("std");
const c = @import("sqlite_c");
const sql = @import("../common/db.zig");
const model = @import("model.zig");

pub fn ensureTasksSchema(db: *c.sqlite3) !void {
    const schema: [:0]const u8 =
        \\CREATE TABLE IF NOT EXISTS tasks (
        \\    id               INTEGER PRIMARY KEY,
        \\    title            TEXT NOT NULL,
        \\    state            TEXT NOT NULL,
        \\    iteration_path   TEXT NOT NULL,
        \\    project          TEXT NOT NULL,
        \\    url              TEXT NOT NULL,
        \\    azure_updated_at TEXT NOT NULL,
        \\    local_updated_at INTEGER NOT NULL
        \\);
    ;
    try sql.exec(db, schema);
}

pub fn upsertTask(db: *c.sqlite3, task: *const model.Task) !void {
    const stmt = try sql.prepare(db,
        \\INSERT INTO tasks (id, title, state, iteration_path, project, url, azure_updated_at, local_updated_at)
        \\VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
        \\ON CONFLICT(id) DO UPDATE SET
        \\  title=excluded.title,
        \\  state=excluded.state,
        \\  iteration_path=excluded.iteration_path,
        \\  project=excluded.project,
        \\  url=excluded.url,
        \\  azure_updated_at=excluded.azure_updated_at,
        \\  local_updated_at=excluded.local_updated_at
        \\;
    );
    defer _ = c.sqlite3_finalize(stmt);

    try sql.bindI64(stmt, 1, @intCast(task.id));
    try sql.bindText(stmt, 2, task.title);
    try sql.bindText(stmt, 3, task.state.dbString());
    try sql.bindText(stmt, 4, task.iteration_path);
    try sql.bindText(stmt, 5, task.project);
    try sql.bindText(stmt, 6, task.url);
    try sql.bindText(stmt, 7, task.azure_updated_at);
    try sql.bindI64(stmt, 8, task.local_updated_at);
    try sql.stepDone(stmt);
}

pub fn loadTaskFromDb(alloc: std.mem.Allocator, db: *c.sqlite3, id: i64) !?model.Task {
    const stmt = try sql.prepare(db,
        \\SELECT id, title, state, iteration_path, project, url, azure_updated_at, local_updated_at
        \\FROM tasks
        \\WHERE id = ?1;
    );
    defer _ = c.sqlite3_finalize(stmt);

    try sql.bindI64(stmt, 1, id);

    switch (try sql.stepRowOrDone(stmt)) {
        .done => return null,
        .row => {},
    }

    const state_raw = try sql.colTextDup(alloc, stmt, 2);
    defer alloc.free(state_raw);

    const title = try sql.colTextDup(alloc, stmt, 1);
    errdefer alloc.free(title);
    const iteration_path = try sql.colTextDup(alloc, stmt, 3);
    errdefer alloc.free(iteration_path);
    const project = try sql.colTextDup(alloc, stmt, 4);
    errdefer alloc.free(project);
    const url = try sql.colTextDup(alloc, stmt, 5);
    errdefer alloc.free(url);
    const azure_updated_at = try sql.colTextDup(alloc, stmt, 6);
    errdefer alloc.free(azure_updated_at);

    const stored_id = c.sqlite3_column_int64(stmt, 0);
    if (stored_id < 0) return error.BadDbData;

    return .{
        .id = @intCast(stored_id),
        .title = title,
        .state = model.TaskState.fromDbString(state_raw),
        .iteration_path = iteration_path,
        .project = project,
        .url = url,
        .azure_updated_at = azure_updated_at,
        .local_updated_at = c.sqlite3_column_int64(stmt, 7),
    };
}

/// Ids of open (non-closed) tasks whose cached copy is older than the TTL.
/// Caller owns the returned slice.
pub fn selectStaleOpenTaskIds(
    alloc: std.mem.Allocator,
    db: *c.sqlite3,
    now: i64,
    ttl_seconds: i64,
) ![]i64 {
    var ids: std.ArrayList(i64) = .empty;
    errdefer ids.deinit(alloc);

    const stmt = try sql.prepare(db,
        \\SELECT id FROM tasks
        \\WHERE state != 'closed' AND local_updated_at <= (?1 - ?2)
        \\ORDER BY id;
    );
    defer _ = c.sqlite3_finalize(stmt);

    try sql.bindI64(stmt, 1, now);
    try sql.bindI64(stmt, 2, ttl_seconds);

    while (try sql.stepRowOrDone(stmt) == .row) {
        try ids.append(alloc, c.sqlite3_column_int64(stmt, 0));
    }
    return ids.toOwnedSlice(alloc);
}

test "sqlite tasks upsert load roundtrip" {
    const alloc = std.testing.allocator;

    const db = try sql.openState(":memory:");
    defer _ = c.sqlite3_close(db);

    var task = model.Task{
        .id = 123,
        .title = try alloc.dupe(u8, "Title"),
        .state = .inprogress,
        .iteration_path = try alloc.dupe(u8, "Proj\\Sprint 1"),
        .project = try alloc.dupe(u8, "Proj"),
        .url = try alloc.dupe(u8, "https://example"),
        .azure_updated_at = try alloc.dupe(u8, "2026-01-23T00:00:00Z"),
        .local_updated_at = 1_700_000_000,
    };
    defer task.deinit(alloc);

    try upsertTask(db, &task);

    var loaded = (try loadTaskFromDb(alloc, db, 123)) orelse return error.TestUnexpectedResult;
    defer loaded.deinit(alloc);

    try std.testing.expect(model.Task.eql(&task, &loaded));
}

test "sqlite tasks upsert updates fields" {
    const alloc = std.testing.allocator;

    const db = try sql.openState(":memory:");
    defer _ = c.sqlite3_close(db);

    var t1 = model.Task{
        .id = 1,
        .title = try alloc.dupe(u8, "A"),
        .state = .inprogress,
        .iteration_path = try alloc.dupe(u8, "I1"),
        .project = try alloc.dupe(u8, "P"),
        .url = try alloc.dupe(u8, "U"),
        .azure_updated_at = try alloc.dupe(u8, "Z1"),
        .local_updated_at = 10,
    };
    defer t1.deinit(alloc);
    try upsertTask(db, &t1);

    var t2 = model.Task{
        .id = 1,
        .title = try alloc.dupe(u8, "B"),
        .state = .closed,
        .iteration_path = try alloc.dupe(u8, "I2"),
        .project = try alloc.dupe(u8, "P2"),
        .url = try alloc.dupe(u8, "U2"),
        .azure_updated_at = try alloc.dupe(u8, "Z2"),
        .local_updated_at = 20,
    };
    defer t2.deinit(alloc);
    try upsertTask(db, &t2);

    var loaded = (try loadTaskFromDb(alloc, db, 1)) orelse return error.TestUnexpectedResult;
    defer loaded.deinit(alloc);

    try std.testing.expect(model.Task.eql(&t2, &loaded));
}

test "sqlite tasks select stale open ids" {
    const alloc = std.testing.allocator;

    const db = try sql.openState(":memory:");
    defer _ = c.sqlite3_close(db);

    var t1 = model.Task{
        .id = 10,
        .title = try alloc.dupe(u8, "Open Stale"),
        .state = .inprogress,
        .iteration_path = try alloc.dupe(u8, "I1"),
        .project = try alloc.dupe(u8, "P"),
        .url = try alloc.dupe(u8, "U1"),
        .azure_updated_at = try alloc.dupe(u8, "Z1"),
        .local_updated_at = 100,
    };
    defer t1.deinit(alloc);

    var t2 = model.Task{
        .id = 11,
        .title = try alloc.dupe(u8, "Open Fresh"),
        .state = .inprogress,
        .iteration_path = try alloc.dupe(u8, "I2"),
        .project = try alloc.dupe(u8, "P"),
        .url = try alloc.dupe(u8, "U2"),
        .azure_updated_at = try alloc.dupe(u8, "Z2"),
        .local_updated_at = 195,
    };
    defer t2.deinit(alloc);

    var t3 = model.Task{
        .id = 12,
        .title = try alloc.dupe(u8, "Closed Stale"),
        .state = .closed,
        .iteration_path = try alloc.dupe(u8, "I3"),
        .project = try alloc.dupe(u8, "P"),
        .url = try alloc.dupe(u8, "U3"),
        .azure_updated_at = try alloc.dupe(u8, "Z3"),
        .local_updated_at = 50,
    };
    defer t3.deinit(alloc);

    try upsertTask(db, &t1);
    try upsertTask(db, &t2);
    try upsertTask(db, &t3);

    const ids = try selectStaleOpenTaskIds(alloc, db, 200, 20);
    defer alloc.free(ids);

    try std.testing.expectEqual(@as(usize, 1), ids.len);
    try std.testing.expectEqual(@as(i64, 10), ids[0]);
}
