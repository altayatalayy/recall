const std = @import("std");
const tui = @import("tui");
const candidates = @import("candidates.zig");
const filter = @import("filter.zig");

pub const State = struct {
    alloc: std.mem.Allocator,
    cands: []const candidates.Candidate,
    query: tui.text_input.TextInput = .{},
    /// Indices into `cands`, filtered and ranked by the current query.
    shown: []usize = &.{},
    nav: tui.list.Nav = .{},
    size: tui.tty.Size,
    host_width: usize,
    session_width: usize,
    task_width: usize,

    pub fn init(
        alloc: std.mem.Allocator,
        cands: []const candidates.Candidate,
        size: tui.tty.Size,
    ) !State {
        var self = State{
            .alloc = alloc,
            .cands = cands,
            .size = size,
            .host_width = measureHostWidth(cands),
            .session_width = measureSessionWidth(cands),
            .task_width = measureTaskWidth(cands),
        };
        try self.refilter();
        return self;
    }

    pub fn deinit(self: *State) void {
        self.query.deinit(self.alloc);
        self.alloc.free(self.shown);
        self.* = undefined;
    }

    pub fn refilter(self: *State) !void {
        const shown = try filter.filter(self.alloc, self.cands, self.query.text());
        self.alloc.free(self.shown);
        self.shown = shown;
        self.nav.reset(self.shown.len);
    }

    pub fn selected(self: *const State) ?candidates.Candidate {
        if (self.nav.cursor >= self.shown.len) return null;
        const cand = self.cands[self.shown[self.nav.cursor]];
        if (cand.name == null) return null;
        return cand;
    }
};

fn measureHostWidth(cands: []const candidates.Candidate) usize {
    var width: usize = "HOST".len;
    for (cands) |cand| width = @max(width, cand.host_alias.len);
    return width;
}

fn measureSessionWidth(cands: []const candidates.Candidate) usize {
    var width: usize = "SESSION".len;
    for (cands) |cand| {
        const len = if (cand.name) |name| name.len else candidates.placeholder_name.len;
        width = @max(width, len);
    }
    return width;
}

fn measureTaskWidth(cands: []const candidates.Candidate) usize {
    var width: usize = "TASK".len;
    for (cands) |cand| if (cand.task) |task| {
        width = @max(width, task.title.len);
    };
    return width;
}

fn staticCand(host: []const u8, name: ?[]const u8) candidates.Candidate {
    return .{
        .host_id = @constCast(host),
        .host_alias = @constCast(host),
        .name = if (name) |n| @constCast(n) else null,
        .task = null,
    };
}

test "refilter resets cursor and scroll" {
    const cands = [_]candidates.Candidate{
        staticCand("local", "alpha"),
        staticCand("local", "beta"),
    };
    var st = try State.init(std.testing.allocator, &cands, .{ .cols = 80, .rows = 24 });
    defer st.deinit();

    st.nav.cursor = 1;
    st.nav.scroll = 1;
    _ = try st.query.handleKey(st.alloc, .{ .char = 'b' });
    try st.refilter();

    try std.testing.expectEqual(@as(usize, 0), st.nav.cursor);
    try std.testing.expectEqual(@as(usize, 0), st.nav.scroll);
    try std.testing.expectEqual(@as(usize, 1), st.shown.len);
}

test "placeholder null-session row cannot be selected" {
    const cands = [_]candidates.Candidate{staticCand("offline", null)};
    var st = try State.init(std.testing.allocator, &cands, .{ .cols = 80, .rows = 24 });
    defer st.deinit();

    try std.testing.expect(st.selected() == null);
}

test "column widths are measured from the candidates" {
    const cands = [_]candidates.Candidate{
        staticCand("a-very-long-host", "s"),
        staticCand("b", null),
    };
    var st = try State.init(std.testing.allocator, &cands, .{ .cols = 80, .rows = 24 });
    defer st.deinit();

    try std.testing.expectEqual("a-very-long-host".len, st.host_width);
    try std.testing.expectEqual(candidates.placeholder_name.len, st.session_width);
    try std.testing.expectEqual("TASK".len, st.task_width);
}

test "failed refilter preserves the previous selection" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    const cands = [_]candidates.Candidate{staticCand("local", "alpha")};
    var state = try State.init(failing.allocator(), &cands, .{ .cols = 80, .rows = 24 });
    defer state.deinit();

    try std.testing.expectError(error.OutOfMemory, state.refilter());
    try std.testing.expectEqualStrings("alpha", state.selected().?.name.?);
}
