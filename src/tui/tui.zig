const std = @import("std");
const tui = @import("tui");
const layout_mod = @import("layout.zig");
const state_mod = @import("state.zig");

pub const candidates = @import("candidates.zig");
pub const view = @import("view.zig");

pub fn run(
    alloc: std.mem.Allocator,
    cands: []const candidates.Candidate,
) !?candidates.Candidate {
    if (cands.len == 0) return null;

    const fd = try tui.tty.open();
    defer tui.tty.close(fd);

    var raw = try tui.tty.RawMode.init(fd);
    defer raw.deinit();

    var alt = try tui.tty.AltScreen.init(fd);
    defer alt.deinit();

    // Bar-shaped cursor for the search line; restored before leaving the
    // alternate screen (defers run innermost-first).
    try tui.tty.writeAll(fd, "\x1b[6 q");
    defer tui.tty.writeAll(fd, "\x1b[0 q") catch {};

    var resize = try tui.signals.Resize.init();
    defer resize.deinit();

    var st = try state_mod.State.init(alloc, cands, try tui.tty.size(fd));
    defer st.deinit();

    var l = layout_mod.compute(st.size, st.host_width, st.session_width, st.task_width);
    st.nav.keepCursorVisible(l.body_rows);
    try redraw(alloc, fd, &st, l);

    while (true) {
        const ev = (try tui.events.read(fd, &resize)) orelse return null;
        switch (ev) {
            .resize => {
                st.size = try tui.tty.size(fd);
            },
            .key => |key| {
                switch (try handleKey(&st, key)) {
                    .none => {},
                    .cancel => return null,
                    .pick => |picked| {
                        const name = picked.name.?;
                        return try duplicateSelection(alloc, picked.host_id, picked.host_alias, name);
                    },
                }
            },
        }
        l = layout_mod.compute(st.size, st.host_width, st.session_width, st.task_width);
        st.nav.keepCursorVisible(l.body_rows);
        try redraw(alloc, fd, &st, l);
    }
}

const Action = union(enum) {
    none,
    cancel,
    pick: candidates.Candidate,
};

fn duplicateSelection(
    alloc: std.mem.Allocator,
    host_id: []const u8,
    host_alias: []const u8,
    name: []const u8,
) !candidates.Candidate {
    const owned_host_id = try alloc.dupe(u8, host_id);
    errdefer alloc.free(owned_host_id);
    const owned_host_alias = try alloc.dupe(u8, host_alias);
    errdefer alloc.free(owned_host_alias);
    const owned_name = try alloc.dupe(u8, name);
    errdefer alloc.free(owned_name);
    return .{ .host_id = owned_host_id, .host_alias = owned_host_alias, .name = owned_name, .task = null };
}

fn handleKey(st: *state_mod.State, key: tui.input.Key) !Action {
    switch (key) {
        .cancel => return .cancel,
        .up => st.nav.move(-1),
        .down => st.nav.move(1),
        .enter => return if (st.selected()) |picked| .{ .pick = picked } else .none,
        .char, .backspace, .left, .right => {
            if (try st.query.handleKey(st.alloc, key) == .changed) try st.refilter();
        },
    }
    return .none;
}

fn redraw(
    alloc: std.mem.Allocator,
    fd: std.posix.fd_t,
    st: *const state_mod.State,
    l: layout_mod.Layout,
) !void {
    var aw = std.Io.Writer.Allocating.init(alloc);
    defer aw.deinit();
    try view.render(&aw.writer, st, l);
    try tui.tty.writeAll(fd, aw.writer.buffered());
}

test {
    _ = @import("candidates.zig");
    _ = @import("filter.zig");
    _ = @import("fzy.zig");
    _ = @import("layout.zig");
    _ = @import("state.zig");
    _ = @import("view.zig");
}
