const std = @import("std");
const sqlite = @import("sqlite");
const sql = @import("../common/db.zig");
const model = @import("model.zig");

pub fn ensureTasksSchema(db: *sqlite.Db) !void {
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
    try db.execMulti(schema, .{});
}

pub fn upsertTask(db: *sqlite.Db, task: *const model.Task) !void {
    try db.exec(
        \\INSERT INTO tasks (id, title, state, iteration_path, project, url,
        \\    azure_updated_at, local_updated_at)
        \\VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        \\ON CONFLICT(id) DO UPDATE SET
        \\  title=excluded.title,
        \\  state=excluded.state,
        \\  iteration_path=excluded.iteration_path,
        \\  project=excluded.project,
        \\  url=excluded.url,
        \\  azure_updated_at=excluded.azure_updated_at,
        \\  local_updated_at=excluded.local_updated_at
        \\;
    , .{}, .{
        task.id,
        task.title,
        task.state.dbString(),
        task.iteration_path,
        task.project,
        task.url,
        task.azure_updated_at,
        task.local_updated_at,
    });
}

pub fn loadTaskFromDb(alloc: std.mem.Allocator, db: *sqlite.Db, id: i64) !?model.Task {
    if (id < 0) return error.BadDbData;

    const Row = struct {
        title: []u8,
        state: []u8,
        iteration_path: []u8,
        project: []u8,
        url: []u8,
        azure_updated_at: []u8,
        local_updated_at: i64,
    };
    const row = try db.oneAlloc(Row, alloc,
        \\SELECT title, state, iteration_path, project, url, azure_updated_at, local_updated_at
        \\FROM tasks WHERE id = ?
    , .{}, .{id}) orelse return null;
    defer alloc.free(row.state);

    return .{
        .id = @intCast(id),
        .title = row.title,
        .state = model.TaskState.fromDbString(row.state),
        .iteration_path = row.iteration_path,
        .project = row.project,
        .url = row.url,
        .azure_updated_at = row.azure_updated_at,
        .local_updated_at = row.local_updated_at,
    };
}

pub fn hasTask(db: *sqlite.Db, id: i64) !bool {
    return try db.one(u32, "SELECT 1 FROM tasks WHERE id = ?", .{}, .{id}) != null;
}

/// Ids of open (non-closed) tasks whose cached copy is older than the TTL.
/// Caller owns the returned slice.
pub fn selectStaleOpenTaskIds(
    alloc: std.mem.Allocator,
    db: *sqlite.Db,
    now: i64,
    ttl_seconds: i64,
) ![]i64 {
    var stmt = try db.prepare(
        \\SELECT id FROM tasks
        \\WHERE state != 'closed' AND local_updated_at <= (? - ?)
        \\ORDER BY id
    );
    defer stmt.deinit();

    return stmt.all(i64, alloc, .{}, .{ now, ttl_seconds });
}

test "sqlite tasks upsert load roundtrip" {
    const alloc = std.testing.allocator;

    var connection = try sql.openState(":memory:");
    defer connection.deinit();
    const db = &connection;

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

    var connection = try sql.openState(":memory:");
    defer connection.deinit();
    const db = &connection;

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

    var connection = try sql.openState(":memory:");
    defer connection.deinit();
    const db = &connection;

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
