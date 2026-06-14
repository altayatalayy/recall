const std = @import("std");

const recall = @import("recall_shared");
const pty = recall.pty;
const log = std.log;
const shutdown = @import("shutdown.zig");
const Transport = recall.Transport;
const Reconciler = @import("reconciler.zig").Reconciler;

pub const Event = enum { reconcile, refresh_active_detach, refresh_all_detach, exit, ignore };

pub fn parseNotification(line: []const u8) Event {
    if (line.len == 0 or line[0] != '%') return .ignore;
    const tok = std.mem.sliceTo(line, ' ');

    if (std.mem.eql(u8, tok, "%exit")) return .exit;
    if (std.mem.eql(u8, tok, "%output")) return .ignore;
    if (std.mem.eql(u8, tok, "%config-error")) return .refresh_all_detach;
    if (std.mem.eql(u8, tok, "%subscription-changed")) {
        var fields = std.mem.splitScalar(u8, line, ' ');
        _ = fields.next();
        const name = fields.next() orelse return .ignore;
        return if (std.mem.eql(u8, name, "recall-prefix")) .refresh_active_detach else .ignore;
    }
    if (std.mem.eql(u8, tok, "%session-changed") or std.mem.eql(u8, tok, "%client-session-changed")) return .refresh_active_detach;

    const triggers = [_][]const u8{
        "%sessions-changed",      "%session-renamed",
        "%window-add",            "%window-close",
        "%window-renamed",        "%window-pane-changed",
        "%layout-change",         "%unlinked-window-add",
        "%unlinked-window-close", "%client-attached",
        "%client-detached",
    };
    for (triggers) |t| {
        if (std.mem.eql(u8, tok, t)) return .reconcile;
    }
    return .ignore;
}

pub const BurstAction = struct {
    reconcile: bool = false,
    refresh_active_detach: bool = false,
    refresh_all_detach: bool = false,
    exit: bool = false,

    fn isIdle(self: BurstAction) bool {
        return !self.reconcile and !self.refresh_active_detach and !self.refresh_all_detach and !self.exit;
    }
};

fn applyLine(acc: BurstAction, line: []const u8) BurstAction {
    var next = acc;
    switch (parseNotification(line)) {
        .exit => next.exit = true,
        .reconcile => next.reconcile = true,
        .refresh_active_detach => next.refresh_active_detach = true,
        .refresh_all_detach => next.refresh_all_detach = true,
        .ignore => {},
    }
    return next;
}

pub fn classifyBurst(lines: []const []const u8) BurstAction {
    var acc: BurstAction = .{};
    for (lines) |l| acc = applyLine(acc, l);
    return acc;
}

const BurstReader = struct {
    chunk: [8 * 1024]u8 = undefined,
    line: [16 * 1024]u8 = undefined,
    line_len: usize = 0,

    fn next(self: *BurstReader, io: std.Io, file: std.Io.File) !?BurstAction {
        const n = try file.readStreaming(io, &.{&self.chunk});
        if (n == 0) return null;
        var acc: BurstAction = .{};
        for (self.chunk[0..n]) |b| {
            if (b == '\n') {
                acc = applyLine(acc, self.line[0..self.line_len]);
                self.line_len = 0;
            } else if (self.line_len < self.line.len) {
                self.line[self.line_len] = b;
                self.line_len += 1;
            }
        }
        return acc;
    }
};

pub fn streamUntilExit(
    alloc: std.mem.Allocator,
    io: std.Io,
    rec: *Reconciler,
    transport: *const Transport,
    target: []const u8,
) !void {
    var cmd = try transport.build(alloc, &.{ "-C", "attach-session", "-t", target }, false);
    defer cmd.deinit(alloc);

    var term = try pty.Pty.open();
    var child = std.process.spawn(io, .{
        .argv = cmd.argv,
        .stdin = .{ .file = term.slave },
        .stdout = .{ .file = term.slave },
        .stderr = .ignore,
    }) catch |err| {
        term.slave.close(io);
        term.master.close(io);
        return err;
    };
    shutdown.trackControlChild(child.id.?);
    term.slave.close(io);
    defer closeControlClient(io, term, &child);

    term.writeMaster("refresh-client -f no-output\n");
    term.writeMaster("refresh-client -B recall-prefix::#{prefix}\n");

    var reader: BurstReader = .{};
    while (try reader.next(io, term.master)) |burst| {
        if (burst.exit) return;
        if (burst.reconcile) rec.reconcile() catch |err| log.warn("daemon: reconcile failed: {}", .{err});
        if (burst.refresh_all_detach) rec.refreshKnownDetachSequences();
        if (burst.refresh_active_detach) rec.refreshActiveDetachSequence();
        if (burst.isIdle()) {}
    }
}

fn closeControlClient(io: std.Io, term: pty.Pty, child: *std.process.Child) void {
    const pid = child.id;
    term.writeMaster("detach-client\n");
    child.kill(io);
    if (pid) |p| shutdown.untrackControlChild(p);
    term.master.close(io);
}

test "parseNotification categorises control lines" {
    try std.testing.expectEqual(Event.exit, parseNotification("%exit"));
    try std.testing.expectEqual(Event.exit, parseNotification("%exit server exited"));
    try std.testing.expectEqual(Event.reconcile, parseNotification("%sessions-changed"));
    try std.testing.expectEqual(Event.refresh_active_detach, parseNotification("%session-changed $1 newname"));
    try std.testing.expectEqual(Event.refresh_active_detach, parseNotification("%client-session-changed /dev/pts/1 $1"));
    try std.testing.expectEqual(Event.refresh_active_detach, parseNotification("%subscription-changed recall-prefix 1 C-a"));
    try std.testing.expectEqual(Event.refresh_all_detach, parseNotification("%config-error /tmp/tmux.conf:1 bad"));
    try std.testing.expectEqual(Event.reconcile, parseNotification("%session-renamed $1 newname"));
    try std.testing.expectEqual(Event.reconcile, parseNotification("%window-close @3"));
    try std.testing.expectEqual(Event.reconcile, parseNotification("%layout-change @1 bd5b,80x24,0,0,0"));
    try std.testing.expectEqual(Event.ignore, parseNotification("%output %2 hello world"));
    try std.testing.expectEqual(Event.ignore, parseNotification("%begin 1 0"));
    try std.testing.expectEqual(Event.ignore, parseNotification("%pane-mode-changed %0"));
    try std.testing.expectEqual(Event.ignore, parseNotification("not a notification"));
    try std.testing.expectEqual(Event.ignore, parseNotification(""));
}

test "classifyBurst lets %exit veto a kill-server teardown reconcile" {
    const kill_server = [_][]const u8{
        "%session-changed $0 monitor",
        "%output %0 prompt redraw",
        "%sessions-changed",
        "%sessions-changed",
        "%exit",
    };
    try std.testing.expect((classifyBurst(&kill_server)).exit);
    try std.testing.expect((classifyBurst(&.{ "%exit", "%sessions-changed" })).exit);

    const kill_session = [_][]const u8{
        "%session-changed $0 monitor",
        "%output %0 prompt redraw",
        "%sessions-changed",
        "%unlinked-window-close @1",
    };
    try std.testing.expect((classifyBurst(&kill_session)).reconcile);
    try std.testing.expect((classifyBurst(&kill_session)).refresh_active_detach);
    try std.testing.expect((classifyBurst(&.{"%session-renamed $1 newname"})).reconcile);
    try std.testing.expect((classifyBurst(&.{ "%begin 1 0", "%output %0 hi", "%end 1 0" })).isIdle());
    try std.testing.expect((classifyBurst(&.{})).isIdle());
}
