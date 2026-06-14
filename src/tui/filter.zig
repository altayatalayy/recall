const std = @import("std");
const ado = @import("../ado/ado.zig");
const candidates = @import("candidates.zig");
const fzy = @import("fzy.zig");

const Scored = struct {
    idx: usize,
    score: f64,
};

fn betterFirst(_: void, a: Scored, b: Scored) bool {
    if (a.score != b.score) return a.score > b.score;
    return a.idx < b.idx;
}

pub fn filter(
    alloc: std.mem.Allocator,
    cands: []const candidates.Candidate,
    query: []const u8,
) ![]usize {
    if (query.len == 0) {
        const out = try alloc.alloc(usize, cands.len);
        for (out, 0..) |*idx, i| idx.* = i;
        return out;
    }
    var needle_buf: [fzy.max_len:0]u8 = undefined;
    const needle = lowerQuery(query, &needle_buf) orelse return alloc.alloc(usize, 0);

    var scored: std.ArrayList(Scored) = .empty;
    defer scored.deinit(alloc);

    for (cands, 0..) |cand, i| {
        var hay_buf: [fzy.max_len:0]u8 = undefined;
        const hay = candidateTextLower(cand, &hay_buf) orelse continue;

        switch (try fzy.score(needle, hay)) {
            .matched => |score| try scored.append(alloc, .{ .idx = i, .score = score }),
            .no_match => {},
        }
    }

    std.mem.sort(Scored, scored.items, {}, betterFirst);
    const out = try alloc.alloc(usize, scored.items.len);
    for (scored.items, 0..) |sc, j| out[j] = sc.idx;
    return out;
}

pub fn matchPositions(
    cand: candidates.Candidate,
    query: []const u8,
    buf: *[fzy.max_len]usize,
) !?[]const usize {
    var needle_buf: [fzy.max_len:0]u8 = undefined;
    const needle = lowerQuery(query, &needle_buf) orelse return null;

    var hay_buf: [fzy.max_len:0]u8 = undefined;
    const hay = candidateTextLower(cand, &hay_buf) orelse return null;

    return switch (try fzy.scorePositions(needle, hay, buf[0..query.len])) {
        .matched => buf[0..query.len],
        .no_match => null,
    };
}

fn lowerQuery(bytes: []const u8, buf: *[fzy.max_len:0]u8) ?[:0]u8 {
    if (bytes.len == 0 or bytes.len > fzy.max_len) return null;
    @memcpy(buf[0..bytes.len], bytes);
    buf[bytes.len] = 0;
    for (buf[0..bytes.len]) |*ch| ch.* = std.ascii.toLower(ch.*);
    return buf[0..bytes.len :0];
}

fn candidateTextLower(
    cand: candidates.Candidate,
    buf: *[fzy.max_len:0]u8,
) ?[:0]u8 {
    const name = cand.name orelse "";
    // ADO ticket titles are searchable too, appended after the session name.
    const title = if (cand.task) |t| t.title else "";
    const title_len = if (title.len > 0) 1 + title.len else 0;
    const len = cand.host_alias.len + 1 + name.len + title_len;
    if (len > fzy.max_len) return null;

    var i: usize = 0;
    @memcpy(buf[i .. i + cand.host_alias.len], cand.host_alias);
    i += cand.host_alias.len;
    buf[i] = ' ';
    i += 1;
    @memcpy(buf[i .. i + name.len], name);
    i += name.len;
    if (title.len > 0) {
        buf[i] = ' ';
        i += 1;
        @memcpy(buf[i .. i + title.len], title);
        i += title.len;
    }
    buf[len] = 0;

    for (buf[0..len]) |*ch| ch.* = std.ascii.toLower(ch.*);
    return buf[0..len :0];
}

pub fn taskOffset(cand: candidates.Candidate) usize {
    const name_len = if (cand.name) |n| n.len else 0;
    return cand.host_alias.len + 1 + name_len + 1;
}

test "empty query returns all candidates in input order" {
    const alloc = std.testing.allocator;
    const cands = [_]candidates.Candidate{
        .{ .host_id = @constCast("dev-id"), .host_alias = @constCast("dev"), .name = @constCast("one"), .task = null },
        .{ .host_id = @constCast("local-id"), .host_alias = @constCast("local"), .name = @constCast("two"), .task = null },
    };

    const got = try filter(alloc, &cands, "");
    defer alloc.free(got);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, got);
}

test "fuzzy filter matches host and session case-insensitively" {
    const alloc = std.testing.allocator;
    const cands = [_]candidates.Candidate{
        .{ .host_id = @constCast("devbox-a"), .host_alias = @constCast("DevBox"), .name = @constCast("rop"), .task = null },
        .{ .host_id = @constCast("devbox-b"), .host_alias = @constCast("devbox"), .name = @constCast("rop-debug"), .task = null },
        .{ .host_id = @constCast("local-id"), .host_alias = @constCast("local"), .name = @constCast("recall"), .task = null },
        .{ .host_id = @constCast("staging-id"), .host_alias = @constCast("staging"), .name = null, .task = null },
    };

    const dev = try filter(alloc, &cands, "DEV");
    defer alloc.free(dev);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, dev);

    const rop = try filter(alloc, &cands, "rop");
    defer alloc.free(rop);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, rop);

    const stg = try filter(alloc, &cands, "stag");
    defer alloc.free(stg);
    try std.testing.expectEqualSlices(usize, &.{3}, stg);

    const none = try filter(alloc, &cands, "zzz");
    defer alloc.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    const fuzzy = try filter(alloc, &cands, "dvbx");
    defer alloc.free(fuzzy);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, fuzzy);

    const cross = try filter(alloc, &cands, "dbxdbg");
    defer alloc.free(cross);
    try std.testing.expectEqualSlices(usize, &.{1}, cross);
}

test "fuzzy filter matches against the ado task title" {
    const alloc = std.testing.allocator;
    const task: ado.model.Task = .{
        .id = 1,
        .title = @constCast("Fix flaky picker"),
        .state = .inprogress,
        .iteration_path = &.{},
        .project = &.{},
        .url = &.{},
        .azure_updated_at = &.{},
        .local_updated_at = 0,
    };
    const cands = [_]candidates.Candidate{
        .{ .host_id = @constCast("local-id"), .host_alias = @constCast("local"), .name = @constCast("A123456"), .task = task },
        .{ .host_id = @constCast("local-id"), .host_alias = @constCast("local"), .name = @constCast("other"), .task = null },
    };

    const by_title = try filter(alloc, &cands, "flaky");
    defer alloc.free(by_title);
    try std.testing.expectEqualSlices(usize, &.{0}, by_title);

    var buf: [fzy.max_len]usize = undefined;
    const positions = (try matchPositions(cands[0], "flaky", &buf)) orelse return error.NoMatch;
    // "flaky" sits inside the title, past "local A123456 ".
    try std.testing.expect(positions[0] >= taskOffset(cands[0]));
}

test "fuzzy filter uses host alias instead of stable id" {
    const alloc = std.testing.allocator;
    const cands = [_]candidates.Candidate{
        .{ .host_id = @constCast("prod-use1"), .host_alias = @constCast("work"), .name = @constCast("shell"), .task = null },
    };

    const by_alias = try filter(alloc, &cands, "work");
    defer alloc.free(by_alias);
    try std.testing.expectEqualSlices(usize, &.{0}, by_alias);

    const by_id = try filter(alloc, &cands, "prod");
    defer alloc.free(by_id);
    try std.testing.expectEqual(@as(usize, 0), by_id.len);
}

test "match positions are mapped across host and session" {
    const cand = candidates.Candidate{
        .host_id = @constCast("devbox-prod"),
        .host_alias = @constCast("devbox"),
        .name = @constCast("rop-debug"),
        .task = null,
    };
    var buf: [fzy.max_len]usize = undefined;

    const positions = (try matchPositions(cand, "dbxdbg", &buf)) orelse
        return error.NoMatch;

    try std.testing.expectEqualSlices(usize, &.{ 0, 3, 5, 11, 13, 15 }, positions);
}
