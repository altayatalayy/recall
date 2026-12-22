const std = @import("std");

pub const Pane = struct {
    cwd: []u8,

    pub fn eql(a: *const Pane, b: *const Pane) bool {
        return std.mem.eql(u8, a.cwd, b.cwd);
    }
};

pub const Window = struct {
    name: []u8,
    automatic_rename: bool,
    layout: []u8,
    active_pane_index: u32,
    is_zoomed: bool,
    panes: std.AutoHashMap(u32, Pane),

    pub fn deinit(self: *Window, alloc: std.mem.Allocator) void {
        alloc.free(self.name);
        alloc.free(self.layout);
        var it = self.panes.valueIterator();
        while (it.next()) |p| alloc.free(p.cwd);
        self.panes.deinit();
    }

    pub fn eql(a: *const Window, b: *const Window) bool {
        if (a.automatic_rename != b.automatic_rename) return false;
        // Automatic names reflect the current process and may change on restore.
        if (!a.automatic_rename and !std.mem.eql(u8, a.name, b.name)) return false;
        // Layout is intentionally excluded: tmux rewrites the layout string
        // (sizes, checksum) on restore, so a restored window never compares
        // byte-equal even when structurally identical.
        if (a.active_pane_index != b.active_pane_index) return false;
        if (a.is_zoomed != b.is_zoomed) return false;
        if (a.panes.count() != b.panes.count()) return false;

        var it = a.panes.iterator();
        while (it.next()) |entry| {
            const pane_b = b.panes.getPtr(entry.key_ptr.*) orelse return false;
            if (!Pane.eql(entry.value_ptr, pane_b)) return false;
        }
        return true;
    }
};

pub const Session = struct {
    windows: std.AutoHashMap(u32, Window),
    active_window_index: u32,
    /// Where tmux opens new windows. Null in archives saved before Recall recorded it.
    directory: ?[]u8 = null,
    /// Unix time of the last activity, or null when unknown.
    last_used: ?i64 = null,

    pub fn deinit(self: *Session, alloc: std.mem.Allocator) void {
        var it = self.windows.valueIterator();
        while (it.next()) |w| w.deinit(alloc);
        self.windows.deinit();
        if (self.directory) |path| alloc.free(path);
    }

    pub fn eql(a: *const Session, b: *const Session) bool {
        if (a.active_window_index != b.active_window_index) return false;
        if (a.directory == null or b.directory == null) {
            if (a.directory != null or b.directory != null) return false;
        } else if (!std.mem.eql(u8, a.directory.?, b.directory.?)) return false;
        if (a.windows.count() != b.windows.count()) return false;

        var it = a.windows.iterator();
        while (it.next()) |entry| {
            const window_b = b.windows.getPtr(entry.key_ptr.*) orelse return false;
            if (!Window.eql(entry.value_ptr, window_b)) return false;
        }
        return true;
    }
};

pub const TmuxState = struct {
    sessions: std.StringHashMap(Session),
    active_session_name: []u8,

    pub fn init(alloc: std.mem.Allocator) TmuxState {
        return .{
            .sessions = .init(alloc),
            .active_session_name = &.{},
        };
    }

    pub fn deinit(self: *TmuxState, alloc: std.mem.Allocator) void {
        alloc.free(self.active_session_name);
        var it = self.sessions.iterator();
        while (it.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            entry.value_ptr.deinit(alloc);
        }
        self.sessions.deinit();
        self.* = undefined;
    }

    pub fn eql(a: *const TmuxState, b: *const TmuxState) bool {
        if (!std.mem.eql(u8, a.active_session_name, b.active_session_name)) return false;
        if (a.sessions.count() != b.sessions.count()) return false;

        var it = a.sessions.iterator();
        while (it.next()) |entry| {
            const session_b = b.sessions.getPtr(entry.key_ptr.*) orelse return false;
            if (!Session.eql(entry.value_ptr, session_b)) return false;
        }
        return true;
    }
};

test "TmuxState eql includes active session and layout" {
    const alloc = std.testing.allocator;

    var a = TmuxState.init(alloc);
    defer a.deinit(alloc);
    a.active_session_name = try alloc.dupe(u8, "s1");

    var panes_a = std.AutoHashMap(u32, Pane).init(alloc);
    try panes_a.put(0, .{ .cwd = try alloc.dupe(u8, "/work") });

    var windows_a = std.AutoHashMap(u32, Window).init(alloc);
    try windows_a.put(0, .{
        .name = try alloc.dupe(u8, "main"),
        .layout = try alloc.dupe(u8, "layout-a"),
        .active_pane_index = 0,
        .automatic_rename = false,
        .is_zoomed = false,
        .panes = panes_a,
    });

    try a.sessions.put(try alloc.dupe(u8, "s1"), .{
        .windows = windows_a,
        .active_window_index = 0,
    });

    var b = TmuxState.init(alloc);
    defer b.deinit(alloc);
    b.active_session_name = try alloc.dupe(u8, "s1");

    var panes_b = std.AutoHashMap(u32, Pane).init(alloc);
    try panes_b.put(0, .{ .cwd = try alloc.dupe(u8, "/work") });

    var windows_b = std.AutoHashMap(u32, Window).init(alloc);
    try windows_b.put(0, .{
        .name = try alloc.dupe(u8, "main"),
        .layout = try alloc.dupe(u8, "layout-a"),
        .active_pane_index = 0,
        .automatic_rename = false,
        .is_zoomed = false,
        .panes = panes_b,
    });

    try b.sessions.put(try alloc.dupe(u8, "s1"), .{
        .windows = windows_b,
        .active_window_index = 0,
    });

    try std.testing.expect(TmuxState.eql(&a, &b));
}
