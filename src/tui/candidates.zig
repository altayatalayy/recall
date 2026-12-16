const std = @import("std");
const sqlite = @import("sqlite");
const tmux = @import("../tmux/tmux.zig");
const ado = @import("../ado/ado.zig");
const openState = @import("../common/db.zig").openState;

const AdoConfig = ado.Config;
const Transport = tmux.Transport;
const log = std.log;

// Shown in the SESSION column for a host that is offline / has no known sessions.
pub const placeholder_name = "<unreachable>";

pub const Candidate = struct {
    host_id: []u8,
    host_alias: []u8,
    name: ?[]u8,
    task: ?ado.model.Task,

    pub fn deinit(self: *Candidate, alloc: std.mem.Allocator) void {
        alloc.free(self.host_id);
        alloc.free(self.host_alias);
        if (self.name) |n| alloc.free(n);
        if (self.task) |*t| t.deinit(alloc);
        self.* = undefined;
    }
};

pub fn freeCandidates(alloc: std.mem.Allocator, cands: []Candidate) void {
    for (cands) |*cand| cand.deinit(alloc);
    alloc.free(cands);
}

pub fn dropSession(
    alloc: std.mem.Allocator,
    cands: []Candidate,
    host: []const u8,
    session: []const u8,
) []Candidate {
    var w: usize = 0;
    for (cands) |cand| {
        const matches = cand.name != null and
            std.mem.eql(u8, cand.host_id, host) and std.mem.eql(u8, cand.name.?, session);
        if (matches) {
            var dropped = cand;
            dropped.deinit(alloc);
        } else {
            cands[w] = cand;
            w += 1;
        }
    }
    return cands[0..w];
}

pub fn buildCandidates(
    alloc: std.mem.Allocator,
    io: std.Io,
    db: *sqlite.Db,
    cfg: ?AdoConfig,
    inside_tmux: bool,
    hosts: []const Transport,
) ![]Candidate {
    var cands: std.ArrayList(Candidate) = .empty;
    errdefer {
        for (cands.items) |*cand| cand.deinit(alloc);
        cands.deinit(alloc);
    }

    for (hosts) |*host| try appendHost(alloc, io, db, cfg, inside_tmux, host, &cands);

    const items = try cands.toOwnedSlice(alloc);
    std.mem.sort(Candidate, items, {}, lessThan);
    return items;
}

fn appendHost(
    alloc: std.mem.Allocator,
    io: std.Io,
    db: *sqlite.Db,
    cfg: ?AdoConfig,
    inside_tmux: bool,
    host: *const Transport,
    cands: *std.ArrayList(Candidate),
) !void {
    const reachable = (try tmux.db.getHostOnline(db, host.id)) orelse false;
    if (!reachable) {
        var cand = try makeCandidate(alloc, host.id, host.alias, null, null);
        errdefer cand.deinit(alloc);
        try cands.append(alloc, cand);
        return;
    }

    const exclude: ?[]u8 = if (inside_tmux and host.kind() == .local)
        try tmux.db.getActiveSession(alloc, db, host.id)
    else
        null;
    defer if (exclude) |e| alloc.free(e);

    const names = try tmux.db.listSessionNames(alloc, db, host.id);
    defer {
        for (names) |n| alloc.free(n);
        alloc.free(names);
    }

    try cands.ensureUnusedCapacity(alloc, names.len);
    for (names) |name| {
        if (exclude) |e| if (std.mem.eql(u8, e, name)) continue;

        var cand = try makeCandidate(
            alloc,
            host.id,
            host.alias,
            name,
            ticketFor(alloc, io, db, cfg, name),
        );
        errdefer cand.deinit(alloc);
        try cands.append(alloc, cand);
    }
}

fn makeCandidate(
    alloc: std.mem.Allocator,
    host_id: []const u8,
    host_alias: []const u8,
    name: ?[]const u8,
    task: ?ado.model.Task,
) !Candidate {
    const owned_host_id = try alloc.dupe(u8, host_id);
    errdefer alloc.free(owned_host_id);
    const owned_host_alias = try alloc.dupe(u8, host_alias);
    errdefer alloc.free(owned_host_alias);
    const owned_name = if (name) |n| try alloc.dupe(u8, n) else null;
    errdefer if (owned_name) |n| alloc.free(n);
    var owned_task = task;
    errdefer if (owned_task) |*t| t.deinit(alloc);
    return .{ .host_id = owned_host_id, .host_alias = owned_host_alias, .name = owned_name, .task = owned_task };
}

fn lessThan(_: void, a: Candidate, b: Candidate) bool {
    switch (std.mem.order(u8, a.host_alias, b.host_alias)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    switch (std.mem.order(u8, a.host_id, b.host_id)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    return std.mem.lessThan(u8, a.name orelse "", b.name orelse "");
}

fn ticketFor(
    alloc: std.mem.Allocator,
    io: std.Io,
    db: *sqlite.Db,
    cfg: ?AdoConfig,
    name: []const u8,
) ?ado.model.Task {
    const ado_cfg = cfg orelse return null;
    const id = ado.model.parseTicketId(name) orelse return null;
    var cached = ado.db.loadTaskFromDb(alloc, db, @intCast(id)) catch |err| blk: {
        log.warn("ado: cached ticket {d} unavailable: {}", .{ id, err });
        break :blk null;
    };

    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    const stale = if (cached) |t| t.shouldRefetch(now, ado_cfg.ticket_ttl_s) else true;
    if (!stale) return cached;

    const fresh = ado.client.fetchTask(alloc, io, ado_cfg, id) catch |err| {
        log.warn("ado: fetch ticket {d} failed: {}", .{ id, err });
        return cached;
    };
    ado.db.upsertTask(db, &fresh) catch |err| log.warn("ado: cache ticket {d} failed: {}", .{ id, err });
    if (cached) |*t| t.deinit(alloc);
    return fresh;
}

fn testCand(alloc: std.mem.Allocator, host: []const u8, name: []const u8) !Candidate {
    return makeCandidate(alloc, host, host, name, null);
}

test "buildCandidates lists a reachable host's sessions" {
    const alloc = std.testing.allocator;
    var connection = try openState(":memory:");
    defer connection.deinit();
    const db = &connection;

    var session = tmux.model.Session{ .windows = .init(alloc), .active_window_index = 0 };
    defer session.deinit(alloc);
    try session.windows.put(0, .{
        .name = try alloc.dupe(u8, "shell"),
        .layout = try alloc.dupe(u8, "layout"),
        .active_pane_index = 0,
        .is_zoomed = false,
        .panes = .init(alloc),
    });

    const host: Transport = .{ .id = "ssh-prod", .alias = "ssh", .conn = .{ .ssh = .{ .target = "me@devbox" } } };
    try tmux.db.upsertSession(db, host.id, "ssh-work", &session);
    try tmux.db.setHostOnline(db, host.id, true, 100);

    const cands = try buildCandidates(alloc, std.testing.io, db, null, false, &.{host});
    defer freeCandidates(alloc, cands);

    try std.testing.expectEqual(@as(usize, 1), cands.len);
    try std.testing.expectEqualStrings("ssh-prod", cands[0].host_id);
    try std.testing.expectEqualStrings("ssh", cands[0].host_alias);
    try std.testing.expectEqualStrings("ssh-work", cands[0].name.?);
}

test "buildCandidates collapses an unreachable host to one null-name placeholder" {
    const alloc = std.testing.allocator;
    var connection = try openState(":memory:");
    defer connection.deinit();
    const db = &connection;

    var session = tmux.model.Session{ .windows = .init(alloc), .active_window_index = 0 };
    defer session.deinit(alloc);
    try session.windows.put(0, .{
        .name = try alloc.dupe(u8, "shell"),
        .layout = try alloc.dupe(u8, "layout"),
        .active_pane_index = 0,
        .is_zoomed = false,
        .panes = .init(alloc),
    });

    const host: Transport = .{ .id = "ssh-prod", .alias = "ssh", .conn = .{ .ssh = .{ .target = "me@devbox" } } };
    try tmux.db.upsertSession(db, host.id, "ssh-work", &session);
    try tmux.db.upsertSession(db, host.id, "shared", &session);
    try tmux.db.setHostOnline(db, host.id, false, 100);

    const cands = try buildCandidates(alloc, std.testing.io, db, null, false, &.{host});
    defer freeCandidates(alloc, cands);

    try std.testing.expectEqual(@as(usize, 1), cands.len);
    try std.testing.expectEqualStrings("ssh-prod", cands[0].host_id);
    try std.testing.expectEqualStrings("ssh", cands[0].host_alias);
    try std.testing.expect(cands[0].name == null);
}

test "buildCandidates excludes active local session when inside tmux" {
    const alloc = std.testing.allocator;
    var connection = try openState(":memory:");
    defer connection.deinit();
    const db = &connection;

    var session = tmux.model.Session{ .windows = .init(alloc), .active_window_index = 0 };
    defer session.deinit(alloc);
    try session.windows.put(0, .{
        .name = try alloc.dupe(u8, "shell"),
        .layout = try alloc.dupe(u8, "layout"),
        .active_pane_index = 0,
        .is_zoomed = false,
        .panes = .init(alloc),
    });

    const host: Transport = .{ .id = "local", .alias = "local", .conn = .{ .local = .{} } };
    try tmux.db.upsertSession(db, host.id, "active", &session);
    try tmux.db.upsertSession(db, host.id, "other", &session);
    try tmux.db.setActiveSession(db, host.id, "active");
    try tmux.db.setHostOnline(db, host.id, true, 100);

    const cands = try buildCandidates(alloc, std.testing.io, db, null, true, &.{host});
    defer freeCandidates(alloc, cands);

    try std.testing.expectEqual(@as(usize, 1), cands.len);
    try std.testing.expectEqualStrings("other", cands[0].name.?);
}

test "dropSession removes the matching host+session and frees it" {
    const alloc = std.testing.allocator;
    const cands = try alloc.alloc(Candidate, 3);
    cands[0] = try testCand(alloc, "local", "a");
    cands[1] = try testCand(alloc, "devbox", "b");
    cands[2] = try testCand(alloc, "local", "c");

    const view = dropSession(alloc, cands, "devbox", "b");
    defer {
        for (view) |*cand| cand.deinit(alloc);
        alloc.free(cands);
    }

    try std.testing.expectEqual(@as(usize, 2), view.len);
    try std.testing.expectEqualStrings("a", view[0].name.?);
    try std.testing.expectEqualStrings("c", view[1].name.?);
}

test "dropSession keeps a same-name session on a different host" {
    const alloc = std.testing.allocator;
    const cands = try alloc.alloc(Candidate, 2);
    cands[0] = try testCand(alloc, "local", "rop");
    cands[1] = try testCand(alloc, "devbox", "rop");

    const view = dropSession(alloc, cands, "devbox", "rop");
    defer {
        for (view) |*cand| cand.deinit(alloc);
        alloc.free(cands);
    }

    try std.testing.expectEqual(@as(usize, 1), view.len);
    try std.testing.expectEqualStrings("local", view[0].host_id);
    try std.testing.expectEqualStrings("local", view[0].host_alias);
}

test "dropSession matches stable host id, not alias" {
    const alloc = std.testing.allocator;
    const cands = try alloc.alloc(Candidate, 1);
    cands[0] = try makeCandidate(alloc, "prod-use1", "work", "shell", null);

    var view = dropSession(alloc, cands, "work", "shell");
    try std.testing.expectEqual(@as(usize, 1), view.len);

    view = dropSession(alloc, view, "prod-use1", "shell");
    defer alloc.free(cands);
    try std.testing.expectEqual(@as(usize, 0), view.len);
}

test "dropSession with no match keeps every candidate" {
    const alloc = std.testing.allocator;
    const cands = try alloc.alloc(Candidate, 2);
    cands[0] = try testCand(alloc, "local", "a");
    cands[1] = try testCand(alloc, "local", "b");

    const view = dropSession(alloc, cands, "local", "missing");
    defer {
        for (view) |*cand| cand.deinit(alloc);
        alloc.free(cands);
    }

    try std.testing.expectEqual(@as(usize, 2), view.len);
}
