const std = @import("std");
const sqlite = @import("sqlite");

const recall = @import("recall_shared");
const db = recall.tmux_db;
const log = std.log;
const Reconciler = @import("reconciler.zig").Reconciler;
const StateDb = @import("state_db.zig").StateDb;
const Transport = recall.Transport;

const host_retry_interval = std.Io.Duration.fromSeconds(5);
const snapshot_interval = std.Io.Duration.fromSeconds(30);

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

fn hostLoop(
    alloc: std.mem.Allocator,
    io: std.Io,
    db_path: [:0]const u8,
    transport: *const Transport,
) error{Canceled}!void {
    var state = while (true) {
        break StateDb.open(io, db_path) catch |err| {
            log.err("daemon[{s}]: open db failed ({}), retrying after backoff", .{ transport.id, err });
            try std.Io.sleep(io, host_retry_interval, .awake);
            continue;
        };
    };
    defer state.deinit();

    var rec = Reconciler.init(alloc, io, &state.db, transport);
    defer rec.deinit();

    while (true) {
        state.recover(transport.id);
        rec.reconcile() catch |err| {
            if (err == error.Canceled) return error.Canceled;
            markOffline(rec.db, transport.id, io);
            log.warn("daemon[{s}]: host pass failed ({}), retrying after backoff", .{ transport.id, err });
            try std.Io.sleep(io, host_retry_interval, .awake);
            continue;
        };
        try std.Io.sleep(io, snapshot_interval, .awake);
    }
}

fn markOffline(database: *sqlite.Db, host: []const u8, io: std.Io) void {
    db.setHostOnline(database, host, false, std.Io.Timestamp.now(io, .real).toSeconds()) catch |err|
        log.warn("daemon[{s}]: cannot mark host offline: {}", .{ host, err });
}
