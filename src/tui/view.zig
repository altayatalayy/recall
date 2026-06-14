const std = @import("std");
const tui = @import("tui");
const ado = @import("../ado/ado.zig");
const candidates = @import("candidates.zig");
const filter = @import("filter.zig");
const fzy = @import("fzy.zig");
const layout_mod = @import("layout.zig");
const state_mod = @import("state.zig");
const theme = @import("theme.zig");

const style = tui.style;
const text = tui.text;

const colors = theme.rose_pine;
const cursor_marker = "\xe2\x96\xb8";
const match_face: style.Face = .{ .fg = colors.match, .bold = true };

// Column separators; widths must match layout.zig's gap_cols.
const host_session_gap = "   ";
const session_task_gap = "   ";

pub fn render(
    w: *std.Io.Writer,
    st: *const state_mod.State,
    layout: layout_mod.Layout,
) !void {
    try w.writeAll("\x1b[?25l\x1b[H\x1b[J");
    if (layout.mode == .too_small) {
        try renderTooSmall(w, layout);
        return;
    }

    // The prompt " > " occupies 3 columns; the window keeps the cursor inside.
    const win = st.query.window(layout.size.cols -| 3);

    try renderTop(w, win.text, layout);
    if (layout.mode == .compact) {
        try renderCompactRows(w, st, layout);
    } else {
        try renderTableRows(w, st, layout);
    }
    if (layout.show_help) try renderHelp(w, layout);

    // Park the terminal cursor on the search line (row 2, 0-based).
    try tui.tty.moveCursor(w, @min(3 + win.cursor, layout.size.cols -| 1), 2);
    try w.writeAll("\x1b[?25h");
}

pub fn writeSessionLine(
    w: *std.Io.Writer,
    color: bool,
    show_host: bool,
    cand: candidates.Candidate,
) !void {
    try w.writeAll("  ");

    if (show_host) {
        if (color) {
            try style.apply(w, .{ .fg = colors.host });
            try w.print("[{s}]", .{cand.host_alias});
            try style.reset(w);
            try w.writeByte(' ');
        } else {
            try w.print("[{s}] ", .{cand.host_alias});
        }
    }

    const name = cand.name orelse {
        if (color) {
            try style.write(w, .{ .fg = colors.warning }, candidates.placeholder_name);
        } else {
            try w.writeAll(candidates.placeholder_name);
        }
        return;
    };

    try w.writeAll(name);

    const task = cand.task orelse return;
    if (color) {
        try w.writeByte(' ');
        try style.write(w, taskFace(task), task.title);
    } else {
        try w.print(" {s}", .{task.title});
    }
}

fn renderTooSmall(w: *std.Io.Writer, layout: layout_mod.Layout) !void {
    try w.writeByte(' ');
    try style.write(w, .{ .fg = colors.warning, .bold = true }, "terminal too small");
    try w.print(
        ": {d}x{d}; minimum {d}x{d}\x1b[K\x1b[?25h",
        .{ layout.size.cols, layout.size.rows, layout_mod.breakpoints.min_cols, layout_mod.breakpoints.min_rows },
    );
}

fn renderTop(
    w: *std.Io.Writer,
    visible_query: []const u8,
    layout: layout_mod.Layout,
) !void {
    try w.writeByte(' ');
    try style.write(w, .{ .fg = colors.title, .bold = true }, "recall select");
    try w.writeAll("\x1b[K\r\n ");
    try writeRule(w, layout.size.cols);
    try writeSearch(w, visible_query);

    if (!layout.show_header) return;
    try w.writeAll("   ");
    try text.writeCell(w, "HOST", layout.host_width, .{ .fg = colors.heading, .bold = true });
    try w.writeAll(host_session_gap);
    try text.writeCell(w, "SESSION", layout.session_width, .{ .fg = colors.heading, .bold = true });
    if (layout.show_task) {
        try w.writeAll(session_task_gap);
        try text.writeCell(w, "TASK", layout.task_width, .{ .fg = colors.heading, .bold = true });
    }
    try w.writeAll("\x1b[K\r\n ");
    try writeRule(w, layout.size.cols);
}

fn renderCompactRows(
    w: *std.Io.Writer,
    st: *const state_mod.State,
    layout: layout_mod.Layout,
) !void {
    const range = st.nav.visibleRange(layout.body_rows);
    for (range.start..range.end) |row| {
        const cand = st.cands[st.shown[row]];
        try writePrefix(w, row == st.nav.cursor);

        const name = cand.name orelse candidates.placeholder_name;
        const line = if (cand.task) |task|
            try std.fmt.allocPrint(st.alloc, "{s} / {s} {s}", .{ cand.host_alias, name, task.title })
        else
            try std.fmt.allocPrint(st.alloc, "{s} / {s}", .{ cand.host_alias, name });
        defer st.alloc.free(line);

        const face: style.Face = if (cand.name == null) .{ .fg = colors.warning } else .{};
        try text.writeTruncated(w, line, layout.content_cols, face);
        try w.writeAll("\x1b[K\r\n");
    }
}

fn renderTableRows(
    w: *std.Io.Writer,
    st: *const state_mod.State,
    layout: layout_mod.Layout,
) !void {
    const range = st.nav.visibleRange(layout.body_rows);
    for (range.start..range.end) |row| {
        const cand = st.cands[st.shown[row]];
        const selected = row == st.nav.cursor;
        var positions_buf: [fzy.max_len]usize = undefined;
        const positions = (try filter.matchPositions(
            cand,
            st.query.text(),
            &positions_buf,
        )) orelse &.{};

        try writePrefix(w, selected);
        try text.writeHighlightedCell(
            w,
            cand.host_alias,
            0,
            positions,
            layout.host_width,
            .{ .fg = colors.subtle },
            match_face,
        );
        try w.writeAll(host_session_gap);

        if (cand.name) |name| {
            const base: style.Face = if (selected) .{ .fg = colors.text, .bold = true } else .{};
            try text.writeHighlightedCell(
                w,
                name,
                cand.host_alias.len + 1,
                positions,
                layout.session_width,
                base,
                match_face,
            );
        } else {
            try text.writeTruncated(w, candidates.placeholder_name, layout.session_width, .{ .fg = colors.warning });
        }

        if (layout.show_task) {
            try w.writeAll(session_task_gap);
            if (cand.task) |task| {
                try text.writeHighlightedCell(
                    w,
                    task.title,
                    filter.taskOffset(cand),
                    positions,
                    layout.task_width,
                    taskFace(task),
                    match_face,
                );
            } else {
                try text.writeCell(w, "", layout.task_width, .{});
            }
        }
        try w.writeAll("\x1b[K\r\n");
    }
}

fn renderHelp(w: *std.Io.Writer, layout: layout_mod.Layout) !void {
    try w.writeByte(' ');
    try writeRule(w, layout.size.cols);
    try w.writeByte(' ');
    try style.write(w, .{ .fg = colors.muted }, "Enter attach | Up/Down/^K^J move | Esc quit");
    try w.writeAll("\x1b[K");
}

fn writeRule(w: *std.Io.Writer, cols: usize) !void {
    try style.apply(w, .{ .fg = colors.rule });
    try text.writeRepeated(w, "\xe2\x94\x80", cols -| 1);
    try style.reset(w);
    try w.writeAll("\x1b[K\r\n");
}

fn writeSearch(w: *std.Io.Writer, visible_query: []const u8) !void {
    try w.writeByte(' ');
    try style.write(w, .{ .fg = colors.prompt, .bold = true }, ">");
    try w.writeByte(' ');
    try style.write(w, .{ .fg = colors.text }, visible_query);
    try w.writeAll("\x1b[K\r\n\n");
}

fn writePrefix(w: *std.Io.Writer, selected: bool) !void {
    if (selected) {
        try w.writeByte(' ');
        try style.write(w, .{ .fg = colors.cursor, .bold = true }, cursor_marker);
        try w.writeByte(' ');
    } else {
        try w.writeAll("   ");
    }
}

fn taskFace(task: ado.model.Task) style.Face {
    return .{ .fg = switch (task.state) {
        .closed => colors.task_closed,
        .underverification => colors.task_verification,
        else => colors.task_other,
    } };
}

fn staticCand(host: []const u8, name: ?[]const u8) candidates.Candidate {
    return .{
        .host_id = @constCast(host),
        .host_alias = @constCast(host),
        .name = if (name) |n| @constCast(n) else null,
        .task = null,
    };
}

fn renderAlloc(
    alloc: std.mem.Allocator,
    cands: []const candidates.Candidate,
    size: tui.tty.Size,
) ![]u8 {
    var st = try state_mod.State.init(alloc, cands, size);
    defer st.deinit();
    const l = layout_mod.compute(size, st.host_width, st.session_width, st.task_width);
    st.nav.keepCursorVisible(l.body_rows);

    var aw = std.Io.Writer.Allocating.init(alloc);
    errdefer aw.deinit();
    try render(&aw.writer, &st, l);
    return try aw.toOwnedSlice();
}

test "writeSessionLine renders host tag name and colored title" {
    const alloc = std.testing.allocator;
    const task: ado.model.Task = .{
        .id = 1,
        .title = try alloc.dupe(u8, "Do it"),
        .state = .closed,
        .iteration_path = &.{},
        .project = &.{},
        .url = &.{},
        .azure_updated_at = &.{},
        .local_updated_at = 0,
    };
    defer alloc.free(task.title);

    var buf: [128]u8 = undefined;

    var w = std.Io.Writer.fixed(&buf);
    try writeSessionLine(&w, false, false, .{ .host_id = @constCast("local-id"), .host_alias = @constCast("local"), .name = @constCast("A123456"), .task = task });
    try std.testing.expectEqualStrings("  A123456 Do it", w.buffered());

    w = std.Io.Writer.fixed(&buf);
    try writeSessionLine(&w, false, true, .{ .host_id = @constCast("devbox-id"), .host_alias = @constCast("devbox"), .name = @constCast("plain"), .task = null });
    try std.testing.expectEqualStrings("  [devbox] plain", w.buffered());

    w = std.Io.Writer.fixed(&buf);
    try writeSessionLine(&w, false, true, .{ .host_id = @constCast("staging-id"), .host_alias = @constCast("staging"), .name = null, .task = null });
    try std.testing.expectEqualStrings("  [staging] <unreachable>", w.buffered());
}

test "too-small layout contains the minimum-size warning" {
    const alloc = std.testing.allocator;
    const cands = [_]candidates.Candidate{staticCand("local", "alpha")};
    const out = try renderAlloc(alloc, &cands, .{ .cols = 30, .rows = 8 });
    defer alloc.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "terminal too small") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "minimum 48x10") != null);
}

test "compact layout does not render table headers" {
    const alloc = std.testing.allocator;
    const cands = [_]candidates.Candidate{staticCand("local", "alpha")};
    const out = try renderAlloc(alloc, &cands, .{ .cols = 48, .rows = 10 });
    defer alloc.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "HOST") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "SESSION") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "local / alpha") != null);
}

test "compact layout shows the task title" {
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
    };
    const out = try renderAlloc(alloc, &cands, .{ .cols = 60, .rows = 10 });
    defer alloc.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "local / A123456 Fix flaky picker") != null);
}

test "regular layout renders headers" {
    const alloc = std.testing.allocator;
    const cands = [_]candidates.Candidate{staticCand("local", "alpha")};
    const out = try renderAlloc(alloc, &cands, .{ .cols = 80, .rows = 24 });
    defer alloc.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "HOST") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "SESSION") != null);
}

test "wide layout can include task title" {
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
    };
    const out = try renderAlloc(alloc, &cands, .{ .cols = 120, .rows = 24 });
    defer alloc.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "TASK") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Fix flaky picker") != null);
}

test "long host and session text are truncated" {
    const alloc = std.testing.allocator;
    const cands = [_]candidates.Candidate{
        staticCand("very-long-host-name-that-should-not-fit", "very-long-session-name-that-should-not-fit"),
    };
    const out = try renderAlloc(alloc, &cands, .{ .cols = 80, .rows = 24 });
    defer alloc.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "very-long-host-name-that-should-not-fit") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, text.ellipsis) != null);
}

test "only visible rows are rendered" {
    const alloc = std.testing.allocator;
    const cands = [_]candidates.Candidate{
        staticCand("local", "s0"),
        staticCand("local", "s1"),
        staticCand("local", "s2"),
        staticCand("local", "s3"),
    };
    const out = try renderAlloc(alloc, &cands, .{ .cols = 80, .rows = 10 });
    defer alloc.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "s0") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "s2") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "s3") == null);
}

test "selected row contains cursor marker and unreachable row renders placeholder" {
    const alloc = std.testing.allocator;
    const cands = [_]candidates.Candidate{
        staticCand("offline", null),
        staticCand("local", "alpha"),
    };
    const out = try renderAlloc(alloc, &cands, .{ .cols = 80, .rows = 24 });
    defer alloc.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, cursor_marker) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<unreachable>") != null);
}
