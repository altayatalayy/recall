const std = @import("std");
const sqlite = @import("sqlite");

const recall = @import("recall_shared");
const active = recall.active;
const client = recall.client;
const db = recall.tmux_db;
const log = std.log;
const model = recall.model;
const StateDb = @import("state_db.zig").StateDb;
const Transport = recall.Transport;

pub const Reconciler = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    db: *sqlite.Db,
    transport: *const Transport,
    known: client.LiveSessions,
    state_db: ?*StateDb = null,

    pub fn init(
        alloc: std.mem.Allocator,
        io: std.Io,
        database: *sqlite.Db,
        transport: *const Transport,
    ) Reconciler {
        return .{
            .alloc = alloc,
            .io = io,
            .db = database,
            .transport = transport,
            .known = client.LiveSessions.init(alloc),
        };
    }

    pub fn initOwned(
        alloc: std.mem.Allocator,
        io: std.Io,
        state: *StateDb,
        transport: *const Transport,
    ) Reconciler {
        var self = init(alloc, io, &state.db, transport);
        self.state_db = state;
        return self;
    }

    pub fn deinit(self: *Reconciler) void {
        client.freeLiveSessions(&self.known);
    }

    pub fn recoverDb(self: *Reconciler) void {
        const state = self.state_db orelse return;
        state.recover(self.transport.id);
    }

    pub fn reconcile(self: *Reconciler) !void {
        self.recoverDb();

        var snapshot = (try client.getSessionSnapshot(
            self.alloc,
            self.io,
            self.transport,
        )) orelse return;
        defer snapshot.deinit(self.alloc);

        var sessions = snapshot.live.iterator();
        while (sessions.next()) |session| {
            const previous = self.known.get(session.key_ptr.*) orelse continue;
            if (std.mem.eql(u8, previous, session.value_ptr.*)) continue;

            try db.deleteSession(self.db, self.transport.id, previous);
            try db.deleteRuntimeDetachSequence(self.db, self.transport.id, previous);
        }

        std.mem.swap(client.LiveSessions, &self.known, &snapshot.live);
        if (self.known.count() == 0) return;

        var detach_key_err: ?anyerror = null;
        const detach_key: ?[]u8 = client.discoverDetachKey(self.alloc, self.io, self.transport) catch |err| blk: {
            detach_key_err = err;
            break :blk null;
        };
        defer if (detach_key) |key| self.alloc.free(key);

        var it = snapshot.state.sessions.iterator();
        while (it.next()) |entry| {
            try db.upsertSession(self.db, self.transport.id, entry.key_ptr.*, entry.value_ptr);
            if (detach_key) |key| {
                self.refreshDetachSequenceWithKey(entry.key_ptr.*, key) catch |err| self.forgetBadDetachSequence(entry.key_ptr.*, err);
            } else {
                self.forgetBadDetachSequence(entry.key_ptr.*, detach_key_err orelse error.NoDetachClientBinding);
            }
        }

        if (snapshot.state.active_session_name.len == 0) return;

        const now = std.Io.Timestamp.now(self.io, .real).toSeconds();
        try db.setActiveSession(self.db, self.transport.id, snapshot.state.active_session_name);
        switch (self.transport.kind()) {
            .local => try self.updateLocalAttachState(now),
            .ssh, .docker, .layered => try active.updateHostSession(
                self.db,
                self.transport.id,
                snapshot.state.active_session_name,
                now,
            ),
        }
    }

    pub fn refreshDetachSequence(self: *Reconciler, session: []const u8) !void {
        self.recoverDb();
        var seq = try client.discoverDetachSequence(self.alloc, self.io, self.transport, session);
        defer seq.deinit(self.alloc);
        try db.upsertRuntimeDetachSequence(
            self.db,
            self.transport.id,
            session,
            seq.prefix_key,
            seq.detach_key,
            seq.sequence_bytes,
            std.Io.Timestamp.now(self.io, .real).toMilliseconds(),
        );
        log.debug("daemon[{s}]: detach sequence {s}:{s} for session '{s}'", .{ self.transport.id, seq.prefix_key, seq.detach_key, session });
    }

    fn refreshDetachSequenceWithKey(self: *Reconciler, session: []const u8, detach_key: []const u8) !void {
        self.recoverDb();
        var seq = try client.discoverDetachSequenceWithKey(self.alloc, self.io, self.transport, session, detach_key);
        defer seq.deinit(self.alloc);
        try db.upsertRuntimeDetachSequence(
            self.db,
            self.transport.id,
            session,
            seq.prefix_key,
            seq.detach_key,
            seq.sequence_bytes,
            std.Io.Timestamp.now(self.io, .real).toMilliseconds(),
        );
        log.debug("daemon[{s}]: detach sequence {s}:{s} for session '{s}'", .{ self.transport.id, seq.prefix_key, seq.detach_key, session });
    }

    pub fn refreshActiveDetachSequence(self: *Reconciler) void {
        self.recoverDb();
        const session = db.getActiveSession(self.alloc, self.db, self.transport.id) catch |err| {
            log.warn("daemon[{s}]: active session lookup failed before detach refresh: {}", .{ self.transport.id, err });
            return;
        } orelse return;
        defer self.alloc.free(session);
        self.refreshDetachSequence(session) catch |err| self.forgetBadDetachSequence(session, err);
    }

    pub fn refreshKnownDetachSequences(self: *Reconciler) void {
        self.recoverDb();
        if (self.known.count() == 0) return;

        const detach_key = client.discoverDetachKey(self.alloc, self.io, self.transport) catch |err| {
            var forget_it = self.known.iterator();
            while (forget_it.next()) |entry| {
                self.forgetBadDetachSequence(entry.value_ptr.*, err);
            }
            return;
        };
        defer self.alloc.free(detach_key);

        var it = self.known.iterator();
        while (it.next()) |entry| {
            self.refreshDetachSequenceWithKey(entry.value_ptr.*, detach_key) catch |err| self.forgetBadDetachSequence(entry.value_ptr.*, err);
        }
    }

    fn forgetBadDetachSequence(self: *Reconciler, session: []const u8, err: anyerror) void {
        log.warn("daemon[{s}]: detach sequence discovery failed for session '{s}': {}; clearing runtime row", .{ self.transport.id, session, err });
        db.deleteRuntimeDetachSequence(self.db, self.transport.id, session) catch |delete_err|
            log.warn("daemon[{s}]: could not clear runtime detach row for session '{s}': {}", .{ self.transport.id, session, delete_err });
    }

    fn updateLocalAttachState(self: *Reconciler, now: i64) !void {
        const clients = try client.listClientSessions(self.alloc, self.io, self.transport);
        defer {
            for (clients) |*client_session| client_session.deinit(self.alloc);
            self.alloc.free(clients);
        }

        for (clients) |client_session| {
            try active.updateTerminalSession(
                self.db,
                self.transport.id,
                client_session.terminal_id,
                client_session.session,
                now,
            );
        }
    }
};

const testutil = recall.tmux_testutil;
const openState = recall.openState;

test "reconcile keeps missing live sessions as restorable snapshots" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var connection = try openState(":memory:");
    defer connection.deinit();
    const database = &connection;

    var server: testutil.Server = undefined;
    server.init(alloc, io);
    defer server.stop();
    try server.start();
    try server.run(&.{ "new-session", "-d", "-s", "keep" });
    try server.run(&.{ "new-session", "-d", "-s", "drop" });

    var rec = Reconciler.init(alloc, io, database, &server.transport);
    defer rec.deinit();

    try rec.reconcile();
    try std.testing.expectEqual(@as(usize, 2), rec.known.count());

    try server.run(&.{ "kill-session", "-t", "drop" });
    try rec.reconcile();

    var drop = (try db.loadSession(alloc, database, "test", "drop")) orelse return error.TestUnexpectedResult;
    drop.deinit(alloc);
    var keep = (try db.loadSession(alloc, database, "test", "keep")) orelse return error.TestUnexpectedResult;
    keep.deinit(alloc);
}

test "reconcile is a no-op when the server is gone" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var connection = try openState(":memory:");
    defer connection.deinit();
    const database = &connection;

    var server: testutil.Server = undefined;
    server.init(alloc, io);
    defer server.stop();
    try server.start();
    try server.run(&.{ "new-session", "-d", "-s", "work" });

    var rec = Reconciler.init(alloc, io, database, &server.transport);
    defer rec.deinit();
    try rec.reconcile();

    server.stop();
    try rec.reconcile();

    var work = (try db.loadSession(alloc, database, "test", "work")) orelse return error.TestUnexpectedResult;
    work.deinit(alloc);
}

test "reconcile preserves sessions across a server restart" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var connection = try openState(":memory:");
    defer connection.deinit();
    const database = &connection;

    var server: testutil.Server = undefined;
    server.init(alloc, io);
    defer server.stop();
    try server.start();
    try server.run(&.{ "new-session", "-d", "-s", "config" });

    var rec = Reconciler.init(alloc, io, database, &server.transport);
    defer rec.deinit();
    try rec.reconcile();

    server.stop();
    try server.start();
    try server.run(&.{ "new-session", "-d", "-s", "replacement" });
    try rec.reconcile();

    const names = try db.listSessionNames(alloc, database, "test");
    defer {
        for (names) |name| alloc.free(name);
        alloc.free(names);
    }
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "config", "replacement" }),
        names,
    );
}

test "reconcile removes the old DB row when a live session is renamed" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var connection = try openState(":memory:");
    defer connection.deinit();
    const database = &connection;

    var server: testutil.Server = undefined;
    server.init(alloc, io);
    defer server.stop();
    try server.start();
    try server.run(&.{ "new-session", "-d", "-s", "before" });

    var rec = Reconciler.init(alloc, io, database, &server.transport);
    defer rec.deinit();
    try rec.reconcile();

    try server.run(&.{ "rename-session", "-t", "before", "after" });
    try rec.reconcile();

    try std.testing.expect((try db.loadSession(alloc, database, "test", "before")) == null);
    var after = (try db.loadSession(alloc, database, "test", "after")) orelse return error.TestUnexpectedResult;
    defer after.deinit(alloc);

    const names = try db.listSessionNames(alloc, database, "test");
    defer {
        for (names) |name| alloc.free(name);
        alloc.free(names);
    }
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("after", names[0]);
}

test "integration: a session survives reconcile -> DB -> restore" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var connection = try openState(":memory:");
    defer connection.deinit();
    const database = &connection;

    var server: testutil.Server = undefined;
    server.init(alloc, io);
    defer server.stop();
    try server.start();

    try server.run(&.{ "new-session", "-d", "-s", "proj" });
    try server.run(&.{ "new-window", "-t", "proj" });

    var original = try client.getSessions(alloc, io, &server.transport);
    defer original.deinit(alloc);
    const before = original.sessions.getPtr("proj") orelse return error.TestUnexpectedResult;

    var rec = Reconciler.init(alloc, io, database, &server.transport);
    defer rec.deinit();
    try rec.reconcile();

    try server.run(&.{ "kill-session", "-t", "proj" });
    try std.testing.expect(!try client.hasSession(alloc, io, &server.transport, "proj"));

    var loaded = (try db.loadSession(alloc, database, "test", "proj")) orelse return error.TestUnexpectedResult;
    defer loaded.deinit(alloc);
    try client.restoreSession(alloc, io, &server.transport, "proj", &loaded);

    var now = try client.getSessions(alloc, io, &server.transport);
    defer now.deinit(alloc);
    const after = now.sessions.getPtr("proj") orelse return error.TestUnexpectedResult;
    try std.testing.expect(model.Session.eql(before, after));
}
