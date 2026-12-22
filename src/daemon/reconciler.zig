const std = @import("std");
const sqlite = @import("sqlite");

const recall = @import("recall_shared");
const active = recall.active;
const client = recall.client;
const db = recall.tmux_db;
const log = std.log;
const model = recall.model;
const Transport = recall.Transport;

pub const Reconciler = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    db: *sqlite.Db,
    transport: *const Transport,
    known: client.LiveSessions,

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

    pub fn deinit(self: *Reconciler) void {
        client.freeLiveSessions(&self.known);
    }

    pub fn reconcile(self: *Reconciler) !void {
        const host = self.transport.id;

        var snapshot = try client.getSessionSnapshot(self.alloc, self.io, self.transport) orelse blk: {
            try client.startServer(self.alloc, self.io, self.transport);
            break :blk try client.getSessionSnapshot(self.alloc, self.io, self.transport) orelse
                return error.NoTmuxServer;
        };
        defer snapshot.deinit(self.alloc);

        // Finish all transport calls before taking SQLite's write lock.
        const key = if (snapshot.live.count() == 0) null else client.discoverDetachKey(
            self.alloc,
            self.io,
            self.transport,
        ) catch |err| blk: {
            if (err == error.Canceled) return error.Canceled;
            log.warn("daemon[{s}]: cannot discover detach key: {}", .{ host, err });
            break :blk null;
        };
        defer if (key) |k| self.alloc.free(k);

        try self.saveSnapshot(&snapshot, key);
        std.mem.swap(client.LiveSessions, &self.known, &snapshot.live);
    }

    fn saveSnapshot(self: *Reconciler, snapshot: *const client.TmuxSnapshot, key: ?[]const u8) !void {
        const host = self.transport.id;
        const now = std.Io.Timestamp.now(self.io, .real);
        try self.db.exec("BEGIN IMMEDIATE", .{}, .{});
        errdefer self.db.exec("ROLLBACK", .{}, .{}) catch |err|
            log.err("daemon[{s}]: snapshot rollback failed: {}", .{ host, err });

        // Sessions missing from the snapshot are archives. The upserts below mark the rest live.
        try db.archiveHostSessions(self.db, host);

        // Only a known ID changing name is a rename.
        var sessions = snapshot.live.iterator();
        while (sessions.next()) |entry| {
            const previous = self.known.get(entry.key_ptr.*) orelse continue;
            if (std.mem.eql(u8, previous.name, entry.value_ptr.name)) continue;
            try db.deleteSession(self.db, host, previous.name);
            try db.deleteRuntimeDetachSequence(self.db, host, previous.name);
        }

        var live = snapshot.live.valueIterator();
        while (live.next()) |item| {
            const name = item.name;
            try db.upsertSession(self.db, host, name, snapshot.state.sessions.getPtr(name).?);
            const detach = key orelse {
                try db.deleteRuntimeDetachSequence(self.db, host, name);
                continue;
            };
            const seq = client.detachSequence(item.prefix, detach) catch |err| {
                log.warn("daemon[{s}]: cannot encode detach for {s}: {}", .{ host, name, err });
                try db.deleteRuntimeDetachSequence(self.db, host, name);
                continue;
            };
            try db.upsertRuntimeDetachSequence(
                self.db,
                host,
                name,
                &seq.prefix_key,
                &seq.detach_key,
                &seq.sequence_bytes,
                now.toMilliseconds(),
            );
        }

        const current = snapshot.state.active_session_name;
        if (snapshot.state.sessions.contains(current)) {
            try db.setActiveSession(self.db, host, current);
            switch (self.transport.kind()) {
                .local => for (snapshot.clients) |item| {
                    try active.updateTerminalSession(
                        self.db,
                        host,
                        item.terminal_id,
                        item.session,
                        now.toSeconds(),
                    );
                },
                .ssh, .docker, .layered => try active.updateHostSession(
                    self.db,
                    host,
                    current,
                    now.toSeconds(),
                ),
            }
        }
        try db.setHostOnline(self.db, host, true, now.toSeconds());
        try self.db.exec("COMMIT", .{}, .{});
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

test "reconcile starts an empty standalone server and keeps archived sessions" {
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
    server.init(alloc, io);
    try rec.reconcile();
    var empty = try client.getSessions(alloc, io, &server.transport);
    defer empty.deinit(alloc);
    try std.testing.expectEqual(0, empty.sessions.count());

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

    const names = try db.listSessions(alloc, database, "test");
    defer db.freeSummaries(alloc, names);
    try std.testing.expectEqual(2, names.len);
    try std.testing.expectEqualStrings("config", names[0].name);
    try std.testing.expect(!names[0].live);
    try std.testing.expectEqualStrings("replacement", names[1].name);
    try std.testing.expect(names[1].live);
}

test "failed host snapshot rolls back and retries a session rename" {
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

    // Fail the last write. Neither the rename nor a new session may be committed.
    try server.run(&.{ "new-session", "-d", "-s", "new" });
    try database.exec("ALTER TABLE host_status RENAME TO unavailable", .{}, .{});
    try std.testing.expectError(error.SQLiteError, rec.reconcile());
    const saved = try db.listSessions(alloc, database, "test");
    defer db.freeSummaries(alloc, saved);
    try std.testing.expectEqual(1, saved.len);
    try std.testing.expectEqualStrings("before", saved[0].name);

    try database.exec("ALTER TABLE unavailable RENAME TO host_status", .{}, .{});
    try server.run(&.{ "kill-session", "-t", "new" });
    try rec.reconcile();

    try std.testing.expect((try db.loadSession(alloc, database, "test", "before")) == null);
    var after = (try db.loadSession(alloc, database, "test", "after")) orelse return error.TestUnexpectedResult;
    defer after.deinit(alloc);

    const names = try db.listSessions(alloc, database, "test");
    defer db.freeSummaries(alloc, names);
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("after", names[0].name);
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
    try std.testing.expect(try client.sessionStatus(alloc, io, &server.transport, "proj") == .missing);

    var loaded = (try db.loadSession(alloc, database, "test", "proj")) orelse return error.TestUnexpectedResult;
    defer loaded.deinit(alloc);
    try client.restoreSession(alloc, io, &server.transport, "proj", &loaded);

    var now = try client.getSessions(alloc, io, &server.transport);
    defer now.deinit(alloc);
    const after = now.sessions.getPtr("proj") orelse return error.TestUnexpectedResult;
    try std.testing.expect(model.Session.eql(before, after));
}

test "an interrupted restore cannot replace the archive or block other sessions" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var database = try openState(":memory:");
    defer database.deinit();
    var server: testutil.Server = undefined;
    server.init(alloc, io);
    defer server.stop();
    try server.start();
    try server.run(&.{ "new-session", "-d", "-s", "work" });
    try server.run(&.{ "new-window", "-t", "work" });
    var rec = Reconciler.init(alloc, io, &database, &server.transport);
    defer rec.deinit();
    try rec.reconcile();

    try server.run(&.{ "kill-session", "-t", "work" });
    try server.run(&.{ "new-session", "-d", "-s", "work", "-e", "RECALL_RESTORING=1" });
    try server.run(&.{ "new-session", "-d", "-s", "other" });
    try server.run(&.{ "set-option", "-t", "other", "prefix", "C-a" });
    try rec.reconcile();
    try std.testing.expect(try client.sessionStatus(alloc, io, &server.transport, "work") == .incomplete);
    var seq = (try db.loadRuntimeDetachSequence(alloc, &database, "test", "other")).?;
    defer seq.deinit(alloc);
    try std.testing.expectEqualStrings("C-a", seq.prefix_key);

    try server.run(&.{ "kill-session", "-t", "work" });
    try rec.reconcile();
    var archived = (try db.loadSession(alloc, &database, "test", "work")).?;
    defer archived.deinit(alloc);
    try std.testing.expectEqual(2, archived.windows.count());
    try client.restoreSession(alloc, io, &server.transport, "work", &archived);
    try std.testing.expect(try client.sessionStatus(alloc, io, &server.transport, "work") == .live);
    try server.run(&.{ "new-window", "-t", "work" });
    try rec.reconcile();
    var saved = (try db.loadSession(alloc, &database, "test", "work")).?;
    defer saved.deinit(alloc);
    try std.testing.expectEqual(3, saved.windows.count());
}
