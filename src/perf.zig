const std = @import("std");
const sqlite = @import("sqlite");
const c = sqlite.c;

const common_db = @import("common/db.zig");
const candidates = @import("tui/candidates.zig");
const client = @import("tmux/client.zig");
const model = @import("tmux/model.zig");
const tmux_testutil = @import("tmux/testutil.zig");
const tmux_db = @import("tmux/db.zig");
const transport = @import("tmux/transport.zig");

const Transport = transport.Transport;
const Layer = transport.Layer;

const ns_per_ms = std.time.ns_per_ms;

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;

    var buf: [4096]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &buf);
    const out = &out_file.interface;

    try out.writeAll(
        "case,iters,total_ms,ns_per_op,allocs_per_op,bytes_per_op," ++
            "peak_bytes,live_bytes,sqlite_stmt_per_op,result\n",
    );

    try runTransportBuild(alloc, io, out);
    try runTmuxSnapshot(alloc, io, out);
    try runCandidateBuild(alloc, io, out);
    try out.flush();
}

const AllocStats = struct {
    alloc_calls: usize = 0,
    alloc_bytes: usize = 0,
    live_bytes: usize = 0,
    peak_bytes: usize = 0,
};

const CountingAllocator = struct {
    backing: std.mem.Allocator,
    stats: AllocStats = .{},

    fn init(backing: std.mem.Allocator) CountingAllocator {
        return .{ .backing = backing };
    }

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.stats.alloc_calls += 1;
        self.stats.alloc_bytes += len;
        self.stats.live_bytes += len;
        self.stats.peak_bytes = @max(self.stats.peak_bytes, self.stats.live_bytes);
        return ptr;
    }

    fn resize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.recordResize(memory.len, new_len);
        return true;
    }

    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.recordResize(memory.len, new_len);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
        self.stats.live_bytes -|= memory.len;
    }

    fn recordResize(self: *CountingAllocator, old_len: usize, new_len: usize) void {
        if (new_len > old_len) self.stats.alloc_bytes += new_len - old_len;
        self.stats.live_bytes = self.stats.live_bytes - old_len + new_len;
        self.stats.peak_bytes = @max(self.stats.peak_bytes, self.stats.live_bytes);
    }
};

const Row = struct {
    name: []const u8,
    iterations: usize,
    elapsed_ns: u64,
    stats: AllocStats,
    sqlite_statements: usize = 0,
    result: usize,
};

fn writeRow(out: *std.Io.Writer, row: Row) !void {
    try out.print(
        "{s},{d},{d},{d},{d},{d},{d},{d},{d},{d}\n",
        .{
            row.name,
            row.iterations,
            row.elapsed_ns / ns_per_ms,
            row.elapsed_ns / row.iterations,
            row.stats.alloc_calls / row.iterations,
            row.stats.alloc_bytes / row.iterations,
            row.stats.peak_bytes,
            row.stats.live_bytes,
            row.sqlite_statements / row.iterations,
            row.result,
        },
    );
}

fn runTransportBuild(backing: std.mem.Allocator, io: std.Io, out: *std.Io.Writer) !void {
    const iterations = 50_000;
    var counter = CountingAllocator.init(backing);
    const alloc = counter.allocator();

    const start = std.Io.Timestamp.now(io, .awake);
    const result = try benchTransportBuild(alloc, iterations);
    const elapsed_ns: u64 = @intCast(start.untilNow(io, .awake).toNanoseconds());

    try writeRow(out, .{
        .name = "transport-build-layered",
        .iterations = iterations,
        .elapsed_ns = elapsed_ns,
        .stats = counter.stats,
        .result = result,
    });
}

fn benchTransportBuild(alloc: std.mem.Allocator, iterations: usize) !usize {
    const layers = [_]Layer{
        .{ .ssh = .{ .target = "jump" } },
        .{ .docker = .{ .target = "build-ctr" } },
        .{ .ssh = .{ .target = "inside" } },
    };
    const host: Transport = .{
        .id = "nested",
        .alias = "nested",
        .conn = .{ .layered = .{ .layers = &layers, .server_opts = &.{ "-L", "recall" } } },
    };
    const tail = [_][]const u8{
        "send-keys", "-t", "work:0.0", " cd '/tmp/has quote'\\''s'; clear", "C-m",
    };

    var checksum: usize = 0;
    for (0..iterations) |_| {
        var cmd = try host.build(alloc, &tail, true);
        checksum += cmd.argv.len;
        checksum += cmd.argv[cmd.argv.len - 2].len;
        cmd.deinit(alloc);
    }
    return checksum;
}

fn runTmuxSnapshot(backing: std.mem.Allocator, io: std.Io, out: *std.Io.Writer) !void {
    try tmux_testutil.start(backing, io);
    defer tmux_testutil.killServer(backing, io);
    try seedTmuxSnapshot(backing, io);

    const iterations = 25;
    var counter = CountingAllocator.init(backing);
    const alloc = counter.allocator();

    const start = std.Io.Timestamp.now(io, .awake);
    const result = try benchTmuxSnapshot(alloc, io, iterations);
    const elapsed_ns: u64 = @intCast(start.untilNow(io, .awake).toNanoseconds());

    try writeRow(out, .{
        .name = "tmux-snapshot",
        .iterations = iterations,
        .elapsed_ns = elapsed_ns,
        .stats = counter.stats,
        .result = result,
    });
}

fn seedTmuxSnapshot(alloc: std.mem.Allocator, io: std.Io) !void {
    try tmux_testutil.run(alloc, io, &.{ "new-session", "-d", "-s", "alpha", "-c", "/tmp" });
    try tmux_testutil.run(alloc, io, &.{
        "new-window", "-d", "-t", "alpha", "-n", "edit", "-c", "/tmp",
    });
    try tmux_testutil.run(alloc, io, &.{ "split-window", "-t", "alpha:0", "-c", "/tmp" });
    try tmux_testutil.run(alloc, io, &.{ "new-session", "-d", "-s", "beta", "-c", "/tmp" });
}

fn benchTmuxSnapshot(alloc: std.mem.Allocator, io: std.Io, iterations: usize) !usize {
    var checksum: usize = 0;
    for (0..iterations) |_| {
        var snapshot = try client.getSessionSnapshot(
            alloc,
            io,
            &tmux_testutil.transport,
        ) orelse return error.TmuxUnavailable;
        defer snapshot.deinit(alloc);
        checksum += snapshot.live.count();
        checksum += snapshot.state.sessions.count();
        checksum += snapshot.state.active_session_name.len;
    }
    return checksum;
}

const SqlTrace = struct {
    statements: usize = 0,
};

fn enableTrace(db: *sqlite.Db, trace: *SqlTrace) !void {
    const rc = c.sqlite3_trace_v2(db.db, c.SQLITE_TRACE_STMT, traceCallback, trace);
    if (rc != c.SQLITE_OK) return error.SqliteTraceFailed;
}

fn disableTrace(db: *sqlite.Db) void {
    _ = c.sqlite3_trace_v2(db.db, 0, null, null);
}

fn traceCallback(
    mask: c_uint,
    ctx: ?*anyopaque,
    _: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) c_int {
    if ((mask & @as(c_uint, @intCast(c.SQLITE_TRACE_STMT))) != 0) {
        const trace: *SqlTrace = @ptrCast(@alignCast(ctx.?));
        trace.statements += 1;
    }
    return 0;
}

fn runCandidateBuild(backing: std.mem.Allocator, io: std.Io, out: *std.Io.Writer) !void {
    var connection = try common_db.openState(":memory:");
    defer connection.deinit();
    const db = &connection;
    try seedCandidateDb(backing, db);

    var trace: SqlTrace = .{};
    try enableTrace(db, &trace);
    defer disableTrace(db);

    const hosts = [_]Transport{
        .{ .id = "local-a", .alias = "local-a", .conn = .{ .local = .{} } },
        .{ .id = "local-b", .alias = "local-b", .conn = .{ .local = .{} } },
        .{ .id = "ssh-a", .alias = "ssh-a", .conn = .{ .ssh = .{ .target = "devbox" } } },
        .{ .id = "docker-a", .alias = "docker-a", .conn = .{ .docker = .{ .target = "build" } } },
        .{ .id = "offline", .alias = "offline", .conn = .{ .local = .{} } },
    };

    const iterations = 250;
    var counter = CountingAllocator.init(backing);
    const alloc = counter.allocator();

    const start = std.Io.Timestamp.now(io, .awake);
    const result = try benchCandidateBuild(alloc, io, db, &hosts, iterations);
    const elapsed_ns: u64 = @intCast(start.untilNow(io, .awake).toNanoseconds());

    try writeRow(out, .{
        .name = "candidate-build-sqlite",
        .iterations = iterations,
        .elapsed_ns = elapsed_ns,
        .stats = counter.stats,
        .sqlite_statements = trace.statements,
        .result = result,
    });
}

fn benchCandidateBuild(
    alloc: std.mem.Allocator,
    io: std.Io,
    db: *sqlite.Db,
    hosts: []const Transport,
    iterations: usize,
) !usize {
    var total: usize = 0;
    for (0..iterations) |_| {
        const cands = try candidates.buildCandidates(alloc, io, db, null, false, hosts);
        total += cands.len;
        candidates.freeCandidates(alloc, cands);
    }
    return total;
}

fn seedCandidateDb(alloc: std.mem.Allocator, db: *sqlite.Db) !void {
    var session = model.Session{
        .windows = .init(alloc),
        .active_window_index = 0,
    };
    defer session.deinit(alloc);

    const online_hosts = [_][]const u8{ "local-a", "local-b", "ssh-a", "docker-a" };
    for (online_hosts) |host| {
        try tmux_db.setHostOnline(db, host, true, 1);
        for (0..30) |i| {
            const name = try std.fmt.allocPrint(alloc, "{s}-{d}", .{ host, i });
            defer alloc.free(name);
            try tmux_db.upsertSession(db, host, name, &session);
        }
    }
    try tmux_db.setHostOnline(db, "offline", false, 1);
}
