const std = @import("std");
const tui = @import("tui");

pub const breakpoints: tui.layout.Breakpoints = .{};

const prefix_cols: usize = 3;
// Column separator width. Must match view.zig (host_session_gap / session_task_gap).
const gap_cols: usize = 3;

// Per-mode column bounds; larger layouts get larger ceilings. Content sizes
// each column within these bounds and overflow is trimmed with "…".
fn columnsFor(mode: tui.layout.Mode) []const tui.table.Column {
    return switch (mode) {
        .wide => &.{
            .{ .header = "HOST", .max = 28 },
            .{ .header = "SESSION", .min = 14, .max = 44 },
            .{ .header = "TASK", .min = 16, .max = 52 },
        },
        else => &.{
            .{ .header = "HOST", .max = 24 },
            .{ .header = "SESSION", .min = 12, .max = 36 },
        },
    };
}

pub const Layout = struct {
    size: tui.tty.Size,
    mode: tui.layout.Mode,
    body_rows: usize,
    content_cols: usize,
    host_width: usize,
    session_width: usize,
    task_width: usize,
    show_header: bool,
    show_help: bool,
    show_task: bool,
};

pub fn compute(
    size: tui.tty.Size,
    raw_host_width: usize,
    raw_session_width: usize,
    raw_task_width: usize,
) Layout {
    const mode = breakpoints.mode(size);
    if (mode == .too_small) {
        return .{
            .size = size,
            .mode = mode,
            .body_rows = 0,
            .content_cols = 0,
            .host_width = 0,
            .session_width = 0,
            .task_width = 0,
            .show_header = false,
            .show_help = false,
            .show_task = false,
        };
    }

    const show_chrome = mode != .compact;
    const content_cols = size.cols -| prefix_cols;
    const body_rows = size.rows -| fixedRows(show_chrome);

    if (mode == .compact) {
        return .{
            .size = size,
            .mode = mode,
            .body_rows = body_rows,
            .content_cols = content_cols,
            .host_width = 0,
            .session_width = content_cols,
            .task_width = 0,
            .show_header = false,
            .show_help = false,
            .show_task = false,
        };
    }

    const columns = columnsFor(mode);
    const content = [_]usize{ raw_host_width, raw_session_width, raw_task_width };
    var widths = [_]usize{ 0, 0, 0 };
    tui.table.fitWidths(columns, content[0..columns.len], gap_cols, content_cols, widths[0..columns.len]);

    return .{
        .size = size,
        .mode = mode,
        .body_rows = body_rows,
        .content_cols = content_cols,
        .host_width = widths[0],
        .session_width = widths[1],
        .task_width = widths[2],
        .show_header = show_chrome,
        .show_help = show_chrome,
        .show_task = mode == .wide,
    };
}

fn fixedRows(show_chrome: bool) usize {
    // Search row, rule, and status row; header and help add two rows each.
    return if (show_chrome) 7 else 3;
}

test "below minimum returns too_small" {
    try std.testing.expectEqual(tui.layout.Mode.too_small, compute(.{ .cols = 47, .rows = 10 }, 8, 12, 8).mode);
    try std.testing.expectEqual(tui.layout.Mode.too_small, compute(.{ .cols = 48, .rows = 9 }, 8, 12, 8).mode);
}

test "body rows never underflow" {
    try std.testing.expectEqual(@as(usize, 0), compute(.{ .cols = 10, .rows = 2 }, 8, 12, 8).body_rows);
    try std.testing.expectEqual(@as(usize, 7), compute(.{ .cols = 48, .rows = 10 }, 8, 12, 8).body_rows);
    try std.testing.expectEqual(@as(usize, 3), compute(.{ .cols = 70, .rows = 10 }, 8, 12, 8).body_rows);
}

test "visibility flags match mode" {
    const compact = compute(.{ .cols = 48, .rows = 10 }, 8, 12, 8);
    try std.testing.expect(!compact.show_header);
    try std.testing.expect(!compact.show_help);
    try std.testing.expect(!compact.show_task);

    const regular = compute(.{ .cols = 80, .rows = 24 }, 8, 12, 8);
    try std.testing.expect(regular.show_header);
    try std.testing.expect(regular.show_help);
    try std.testing.expect(!regular.show_task);

    const wide = compute(.{ .cols = 120, .rows = 24 }, 8, 12, 8);
    try std.testing.expect(wide.show_header);
    try std.testing.expect(wide.show_help);
    try std.testing.expect(wide.show_task);
}

test "host width is capped" {
    try std.testing.expectEqual(@as(usize, 24), compute(.{ .cols = 80, .rows = 24 }, 80, 12, 8).host_width);
    try std.testing.expectEqual(@as(usize, 28), compute(.{ .cols = 120, .rows = 24 }, 80, 12, 8).host_width);
}

test "session is sized to content so task does not hug the right margin" {
    const narrow = compute(.{ .cols = 120, .rows = 24 }, 8, 16, 10);
    // Short session content keeps SESSION narrow and leaves blank space on the right.
    try std.testing.expectEqual(@as(usize, 16), narrow.session_width);
    const used = prefix_cols + narrow.host_width + gap_cols +
        narrow.session_width + gap_cols + narrow.task_width;
    try std.testing.expect(used < narrow.size.cols);

    // Wider session content expands toward its max instead of hugging margins.
    const wide = compute(.{ .cols = 120, .rows = 24 }, 8, 200, 10);
    try std.testing.expect(wide.session_width > narrow.session_width);
}

test "columns are capped at their per-mode maximums" {
    const l = compute(.{ .cols = 200, .rows = 24 }, 300, 300, 300);
    try std.testing.expectEqual(@as(usize, 28), l.host_width); // wide host_max
    try std.testing.expectEqual(@as(usize, 44), l.session_width); // wide session_max
    try std.testing.expectEqual(@as(usize, 52), l.task_width); // wide task_max
}

test "long columns fit at every layout transition" {
    for (48..201) |cols| {
        const l = compute(.{ .cols = @intCast(cols), .rows = 24 }, 300, 300, 300);
        const gaps: usize = switch (l.mode) {
            .too_small => return error.UnexpectedLayout,
            .compact => 0,
            .wide => 2,
            else => 1,
        };
        const used = prefix_cols + l.host_width + l.session_width + l.task_width + gaps * gap_cols;
        try std.testing.expect(used <= cols);
    }
}
