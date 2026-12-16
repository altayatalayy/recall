const std = @import("std");

const recall = @import("recall_shared");
const client = recall.client;
const db = recall.tmux_db;
const hosts_cfg = recall.hosts_cfg;
const log = std.log;
const openState = recall.openState;
const ConfigWatcher = @import("config_watcher.zig").ConfigWatcher;
const host_worker = @import("host_worker.zig");
const shutdown = @import("shutdown.zig");
const Transport = recall.Transport;

pub const HostEntry = struct {
    transport: Transport,
    worker: host_worker.WorkerHandle = .{},

    fn start(self: *HostEntry, owner: *HostSupervisor) void {
        self.worker.start(owner.alloc, owner.io, owner.db_path, &self.transport);
    }

    fn stopAndWait(self: *HostEntry, alloc: std.mem.Allocator, io: std.Io) void {
        self.worker.stopAndWait(io);
        client.detachSessionClientsQuiet(alloc, io, &self.transport, client.monitor_session_name);
    }
};

pub const HostSupervisor = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    db_path: [:0]const u8,
    hosts: std.StringHashMap(*HostEntry),

    pub fn init(alloc: std.mem.Allocator, io: std.Io, db_path: [:0]const u8) HostSupervisor {
        return .{
            .alloc = alloc,
            .io = io,
            .db_path = db_path,
            .hosts = .init(alloc),
        };
    }

    pub fn deinit(self: *HostSupervisor) void {
        var it = self.hosts.valueIterator();
        while (it.next()) |entry_ptr| {
            const entry = entry_ptr.*;
            entry.stopAndWait(self.alloc, self.io);
            entry.transport.deinit(self.alloc);
            self.alloc.destroy(entry);
        }
        self.hosts.deinit();
        self.* = undefined;
    }

    pub fn apply(self: *HostSupervisor, parsed: *hosts_cfg.Hosts) !void {
        var current_ids: std.ArrayList([]u8) = .empty;
        defer {
            for (current_ids.items) |id| self.alloc.free(id);
            current_ids.deinit(self.alloc);
        }

        var current_it = self.hosts.keyIterator();
        while (current_it.next()) |id| try current_ids.append(self.alloc, try self.alloc.dupe(u8, id.*));

        for (current_ids.items) |id| {
            const entry = self.hosts.get(id) orelse continue;
            const new_transport = parsed.map.getPtr(id) orelse {
                self.removeHost(id);
                continue;
            };
            if (!entry.transport.eqlRuntime(new_transport)) {
                try self.replaceHostTransport(id, try takeParsed(parsed, id));
            }
        }

        var added_ids: std.ArrayList([]u8) = .empty;
        defer {
            for (added_ids.items) |id| self.alloc.free(id);
            added_ids.deinit(self.alloc);
        }

        var parsed_it = parsed.map.keyIterator();
        while (parsed_it.next()) |id| {
            if (!self.hosts.contains(id.*)) try added_ids.append(self.alloc, try self.alloc.dupe(u8, id.*));
        }

        for (added_ids.items) |id| try self.addHost(try takeParsed(parsed, id));
    }

    pub fn addHost(self: *HostSupervisor, transport: Transport) !void {
        var next = transport;
        errdefer next.deinit(self.alloc);

        const entry = try self.alloc.create(HostEntry);
        errdefer self.alloc.destroy(entry);
        entry.* = .{ .transport = next };

        try self.hosts.put(entry.transport.id, entry);
        entry.start(self);
    }

    pub fn removeHost(self: *HostSupervisor, id: []const u8) void {
        const kv = self.hosts.fetchRemove(id) orelse return;
        const entry = kv.value;
        entry.stopAndWait(self.alloc, self.io);
        deleteHostRows(self.db_path, entry.transport.id);
        entry.transport.deinit(self.alloc);
        self.alloc.destroy(entry);
    }

    pub fn replaceHostTransport(self: *HostSupervisor, id: []const u8, transport: Transport) !void {
        var next = transport;
        errdefer next.deinit(self.alloc);

        try self.hosts.ensureUnusedCapacity(1);

        const kv = self.hosts.fetchRemove(id) orelse return error.UnknownHost;
        const entry = kv.value;

        entry.stopAndWait(self.alloc, self.io);
        entry.transport.deinit(self.alloc);
        entry.transport = next;
        self.hosts.putAssumeCapacity(entry.transport.id, entry);
        entry.start(self);
    }
};

fn takeParsed(parsed: *hosts_cfg.Hosts, id: []const u8) !Transport {
    const kv = parsed.map.fetchRemove(id) orelse return error.UnknownHost;
    return kv.value;
}

fn deleteHostRows(db_path: [:0]const u8, host: []const u8) void {
    var connection = openState(db_path) catch |err| {
        log.warn("daemon[{s}]: cleanup open db failed: {}", .{ host, err });
        return;
    };
    defer connection.deinit();
    const database = &connection;
    db.deleteHost(database, host) catch |err|
        log.warn("daemon[{s}]: cleanup failed: {}", .{ host, err });
}

pub fn run(
    alloc: std.mem.Allocator,
    io: std.Io,
    db_path: [:0]const u8,
    cfg_path: []const u8,
    mux_dir: ?[]const u8,
) !void {
    shutdown.installSignalHandlers();

    {
        var initial_db = try openState(db_path);
        defer initial_db.deinit();
        try db.clearRuntimeDetachSequences(&initial_db);
    }

    var watcher = try ConfigWatcher.init(alloc, io, cfg_path);
    defer watcher.deinit();

    var supervisor = HostSupervisor.init(alloc, io, db_path);
    defer supervisor.deinit();

    while (true) {
        var hosts = hosts_cfg.load(alloc, io, cfg_path, mux_dir) catch |err| {
            log.err("daemon: load hosts failed: {}; keeping current hosts", .{err});
            watcher.waitReload() catch return;
            continue;
        };
        defer hosts.deinit();

        log.info("daemon: applying hosts config ({d} host(s))", .{hosts.count()});
        try supervisor.apply(&hosts);
        break;
    }

    while (true) {
        watcher.waitReload() catch return;

        var hosts = hosts_cfg.load(alloc, io, cfg_path, mux_dir) catch |err| {
            log.err("daemon: reload hosts failed: {}; keeping current hosts", .{err});
            continue;
        };
        defer hosts.deinit();

        log.info("daemon: hosts config changed, applying ({d} host(s))", .{hosts.count()});
        try supervisor.apply(&hosts);
    }
}
