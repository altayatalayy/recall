//! State database helpers.
const std = @import("std");
const sqlite = @import("sqlite");
const tmux_db = @import("../tmux/db.zig");
const ado_db = @import("../ado/db.zig");

pub fn defaultPath(
    alloc: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
) ![:0]u8 {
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

pub fn openState(path: [:0]const u8) !sqlite.Db {
    var db = try sqlite.Db.init(.{
        .mode = .{ .File = path },
        .open_flags = .{
            .write = true,
            .create = true,
        },
    });
    errdefer db.deinit();

    _ = try db.pragma(void, .{}, "foreign_keys", "ON");
    // The daemon opens one connection per host.
    _ = try db.pragma(i64, .{}, "busy_timeout", "5000");
    _ = try db.pragma(void, .{}, "journal_mode", "WAL");

    try tmux_db.ensureSchema(&db);
    try ado_db.ensureTasksSchema(&db);
    return db;
}
