//! State database helpers.
const std = @import("std");
const c = @import("sqlite_c");
const tmux_db = @import("../tmux/db.zig");
const ado_db = @import("../ado/db.zig");
const log = std.log;

pub fn defaultPath(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) ![:0]u8 {
    var base_owned: ?[]u8 = null;
    defer if (base_owned) |b| alloc.free(b);

    const base: []const u8 = blk: {
        if (env.get("XDG_DATA_HOME")) |x| if (x.len > 0) break :blk x;
        const home = env.get("HOME") orelse return error.NoHomeDir;
        base_owned = try std.fmt.allocPrint(alloc, "{s}/.local/share", .{home});
        break :blk base_owned.?;
    };

    const dir = try std.fmt.allocPrint(alloc, "{s}/recall", .{base});
    defer alloc.free(dir);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    return try std.fmt.allocPrintSentinel(alloc, "{s}/recall.db", .{dir}, 0);
}

pub fn openState(path: [*:0]const u8) !*c.sqlite3 {
    var db_opt: ?*c.sqlite3 = null;
    if (c.sqlite3_open(path, &db_opt) != c.SQLITE_OK) {
        if (db_opt) |db| {
            log.err("sqlite open failed: {s}", .{std.mem.span(c.sqlite3_errmsg(db))});
            _ = c.sqlite3_close(db);
        }
        return error.SqliteOpenFailed;
    }
    const db = db_opt orelse return error.SqliteOpenFailed;
    errdefer _ = c.sqlite3_close(db);

    try exec(db, "PRAGMA foreign_keys = ON;");
    // The daemon opens one connection per host.
    try exec(db, "PRAGMA busy_timeout = 5000;");
    try exec(db, "PRAGMA journal_mode = WAL;");
    try tmux_db.ensureSchema(db);
    try ado_db.ensureTasksSchema(db);
    return db;
}

pub fn exec(db: *c.sqlite3, sql: [*:0]const u8) !void {
    var err_ptr: ?[*c]u8 = null;
    const rc = c.sqlite3_exec(db, sql, null, null, @ptrCast(&err_ptr));
    if (rc != c.SQLITE_OK) {
        if (err_ptr) |p| {
            const msg: [*:0]const u8 = @ptrCast(p);
            log.err("sqlite exec failed: {s}", .{std.mem.span(msg)});
            c.sqlite3_free(p);
        } else {
            log.err("sqlite exec failed rc={d}: {s}", .{ rc, std.mem.span(c.sqlite3_errmsg(db)) });
        }
        return error.SqliteError;
    }
}

pub fn prepare(db: *c.sqlite3, sql: [*:0]const u8) !*c.sqlite3_stmt {
    var stmt: ?*c.sqlite3_stmt = null;
    const rc = c.sqlite3_prepare_v2(db, sql, -1, &stmt, null);
    if (rc != c.SQLITE_OK) {
        log.err(
            "sqlite prepare failed rc={d}: {s}; sql={s}",
            .{ rc, std.mem.span(c.sqlite3_errmsg(db)), std.mem.span(sql) },
        );
        return error.SqlitePrepareFailed;
    }
    return stmt.?;
}

pub fn bindText(stmt: *c.sqlite3_stmt, idx: c_int, s: []const u8) !void {
    // An empty slice has an undefined .ptr; pass a valid pointer so sqlite binds
    // an empty string rather than treating a null pointer as SQL NULL.
    const ptr: [*c]const u8 = if (s.len == 0)
        @ptrCast("")
    else
        @as([*c]const u8, @ptrCast(s.ptr));

    const rc = c.sqlite3_bind_text(stmt, idx, ptr, @intCast(s.len), null);
    if (rc != c.SQLITE_OK) return error.SqliteBindFailed;
}

pub fn bindBlob(stmt: *c.sqlite3_stmt, idx: c_int, bytes: []const u8) !void {
    const ptr: ?*const anyopaque = if (bytes.len == 0) null else bytes.ptr;
    const rc = c.sqlite3_bind_blob(stmt, idx, ptr, @intCast(bytes.len), null);
    if (rc != c.SQLITE_OK) return error.SqliteBindFailed;
}

pub fn bindI64(stmt: *c.sqlite3_stmt, idx: c_int, v: i64) !void {
    if (c.sqlite3_bind_int64(stmt, idx, v) != c.SQLITE_OK) {
        return error.SqliteBindFailed;
    }
}

pub fn bindBoolInt(stmt: *c.sqlite3_stmt, idx: c_int, v: bool) !void {
    if (c.sqlite3_bind_int(stmt, idx, if (v) 1 else 0) != c.SQLITE_OK) {
        return error.SqliteBindFailed;
    }
}

pub fn stepDone(stmt: *c.sqlite3_stmt) !void {
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) {
        return error.SqliteStepFailed;
    }
}

pub fn stepRowOrDone(stmt: *c.sqlite3_stmt) !enum { row, done } {
    return switch (c.sqlite3_step(stmt)) {
        c.SQLITE_ROW => .row,
        c.SQLITE_DONE => .done,
        else => error.SqliteStepFailed,
    };
}

pub fn resetClear(stmt: *c.sqlite3_stmt) void {
    _ = c.sqlite3_reset(stmt);
    _ = c.sqlite3_clear_bindings(stmt);
}

pub fn colTextDup(alloc: std.mem.Allocator, stmt: *c.sqlite3_stmt, col: c_int) ![]u8 {
    const p = c.sqlite3_column_text(stmt, col);
    const n = c.sqlite3_column_bytes(stmt, col);
    if (p == null) return error.BadDbData;

    const s: []const u8 = @as([*]const u8, @ptrCast(p))[0..@as(usize, @intCast(n))];
    return try alloc.dupe(u8, s);
}

pub fn colBlobDup(alloc: std.mem.Allocator, stmt: *c.sqlite3_stmt, col: c_int) ![]u8 {
    const n = c.sqlite3_column_bytes(stmt, col);
    if (n == 0) return try alloc.dupe(u8, "");
    const p = c.sqlite3_column_blob(stmt, col) orelse return error.BadDbData;
    const s: []const u8 = @as([*]const u8, @ptrCast(p))[0..@as(usize, @intCast(n))];
    return try alloc.dupe(u8, s);
}
