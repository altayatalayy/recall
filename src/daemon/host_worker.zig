const std = @import("std");
const sqlite = @import("sqlite");

const recall = @import("recall_shared");
const client = recall.client;
const db = recall.tmux_db;
const log = std.log;
const stream = @import("control_stream.zig");
const Reconciler = @import("reconciler.zig").Reconciler;
const StateDb = @import("state_db.zig").StateDb;
const Transport = recall.Transport;

const host_retry_interval = std.Io.Duration.fromSeconds(5);
const reattach_delay = std.Io.Duration.fromMilliseconds(500);

pub const WorkerHandle = struct {
    future: ?std.Io.Future(error{Canceled}!void) = null,

    pub fn start(
        self: *WorkerHandle,
        alloc: std.mem.Allocator,
        io: std.Io,
        db_path: [:0]const u8,
        transport: *const Transport,
    ) void {
        std.debug.assert(self.future == null);
        self.future = std.Io.async(io, hostLoop, .{ alloc, io, db_path, transport });
    }

    pub fn stopAndWait(self: *WorkerHandle, io: std.Io) void {
        if (self.future) |*future| {
            future.cancel(io) catch {};
            self.future = null;
        }
    }
};

pub fn ensureServer(
    alloc: std.mem.Allocator,
    io: std.Io,
    transport: *const Transport,
) !void {
    if (!try client.hasSession(alloc, io, transport, client.monitor_session_name)) {
        var create = try transport.build(
            alloc,
            &.{ "new-session", "-d", "-s", client.monitor_session_name },
            false,
        );
        defer create.deinit(alloc);
        try client.runTmuxServerCmd(alloc, io, create.argv);
    }

    var opt = try transport.build(alloc, &.{ "set-option", "-s", "exit-empty", "off" }, false);
    defer opt.deinit(alloc);
    try client.runTmuxServerCmd(alloc, io, opt.argv);
}

pub fn runHostOnce(
    alloc: std.mem.Allocator,
    io: std.Io,
    rec: *Reconciler,
    transport: *const Transport,
) !void {
    rec.recoverDb();
    try ensureServer(alloc, io, transport);
    db.setHostOnline(rec.db, transport.id, true, std.Io.Timestamp.now(io, .real).toSeconds()) catch |err|
        log.warn("daemon[{s}]: status update failed: {}", .{ transport.id, err });
    rec.reconcile() catch |err| log.warn("daemon: reconcile failed: {}", .{err});

    log.info("daemon: streaming control client", .{});
    client.detachSessionClientsQuiet(alloc, io, transport, client.monitor_session_name);
    try stream.streamUntilExit(alloc, io, rec, transport, client.monitor_session_name);
    log.info("daemon: control client ended, reattaching", .{});

    try std.Io.sleep(io, reattach_delay, .awake);
}

pub fn hostLoop(
    alloc: std.mem.Allocator,
    io: std.Io,
    db_path: [:0]const u8,
    transport: *const Transport,
) error{Canceled}!void {
    var state = while (true) {
        break StateDb.open(io, db_path) catch |err| {
            log.err("daemon[{s}]: open db failed ({}), retrying after backoff", .{ transport.id, err });
            std.Io.sleep(io, host_retry_interval, .awake) catch return error.Canceled;
            continue;
        };
    };
    defer state.deinit();

    var rec = Reconciler.initOwned(alloc, io, &state, transport);
    defer rec.deinit();

    while (true) {
        runHostOnce(alloc, io, &rec, transport) catch |err| {
            markOffline(rec.db, transport.id, io);
            if (err == error.Canceled) return error.Canceled;
            log.err("daemon[{s}]: host pass failed ({}), retrying after backoff", .{ transport.id, err });
            std.Io.sleep(io, host_retry_interval, .awake) catch {
                markOffline(rec.db, transport.id, io);
                return error.Canceled;
            };
        };
    }
}

pub fn markOffline(database: *sqlite.Db, host: []const u8, io: std.Io) void {
    db.setHostOnline(database, host, false, std.Io.Timestamp.now(io, .real).toSeconds()) catch {};
}

const testutil = recall.tmux_testutil;
const openState = recall.openState;

test "control session is created, hidden from listings, and never persisted" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var connection = try openState(":memory:");
    defer connection.deinit();
    const database = &connection;

    try testutil.start(alloc, io);
    defer testutil.killServer(alloc, io);
    try ensureServer(alloc, io, &testutil.transport);
    try testutil.run(alloc, io, &.{ "new-session", "-d", "-s", "work" });

    try std.testing.expect(try client.hasSession(alloc, io, &testutil.transport, client.monitor_session_name));

    var state = try client.getSessions(alloc, io, &testutil.transport);
    defer state.deinit(alloc);
    try std.testing.expect(state.sessions.getPtr("work") != null);
    try std.testing.expect(state.sessions.getPtr(client.monitor_session_name) == null);

    const names = (try client.liveSessionNames(
        alloc,
        io,
        &testutil.transport,
    )) orelse return error.TestUnexpectedResult;
    defer {
        for (names) |n| alloc.free(n);
        alloc.free(names);
    }
    try std.testing.expect(contains(names, "work"));
    try std.testing.expect(!contains(names, client.monitor_session_name));

    var rec = Reconciler.init(alloc, io, database, &testutil.transport);
    defer rec.deinit();
    try rec.reconcile();
    var work = (try db.loadSession(alloc, database, "test", "work")) orelse return error.TestUnexpectedResult;
    work.deinit(alloc);
    try std.testing.expect((try db.loadSession(alloc, database, "test", client.monitor_session_name)) == null);
}

fn contains(names: []const []u8, needle: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, needle)) return true;
    return false;
}
