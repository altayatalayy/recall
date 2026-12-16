const std = @import("std");
const model = @import("model.zig");
const proc = @import("../common/proc.zig");
const log = std.log;
const Transport = @import("transport.zig").Transport;
const shellQuote = @import("transport.zig").shellQuote;

/// Hidden session the daemon control stream attaches to. Filtered out of every
/// listing here, never shown to the user or persisted.
pub const monitor_session_name = "recall-monitor";

/// Force tmux to resolve a session name exactly. Bare tmux targets also match a
/// unique name prefix, so an absent user session named `recall` would otherwise
/// resolve to the daemon's `recall-monitor` session.
fn exactSessionTarget(alloc: std.mem.Allocator, session: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "={s}", .{session});
}

/// Exact session component for commands whose `-t` accepts a window/pane target.
/// The trailing colon makes tmux parse `=name` as the session component (a bare
/// `=` is also the special mouse target in the window/pane grammar).
fn exactCurrentWindowTarget(alloc: std.mem.Allocator, session: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "={s}:", .{session});
}

fn exactWindowTarget(alloc: std.mem.Allocator, session: []const u8, window: u32) ![]u8 {
    return std.fmt.allocPrint(alloc, "={s}:{d}", .{ session, window });
}

fn exactPaneTarget(alloc: std.mem.Allocator, session: []const u8, window: u32, pane: u32) ![]u8 {
    return std.fmt.allocPrint(alloc, "={s}:{d}.{d}", .{ session, window, pane });
}

pub fn runTmuxServerCmd(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    var res = try proc.runStatus(alloc, io, argv);
    defer res.deinit(alloc);

    if (res.exit_code != 0) {
        log.warn("tmux command failed (term={any}): {s}", .{ res.term, std.mem.trimEnd(u8, res.stderr, "\r\n") });
        return error.CommandFailed;
    }
}

pub fn detachSessionClientsQuiet(
    alloc: std.mem.Allocator,
    io: std.Io,
    transport: *const Transport,
    session: []const u8,
) void {
    const target = exactSessionTarget(alloc, session) catch return;
    defer alloc.free(target);
    var cmd = transport.build(alloc, &.{ "detach-client", "-s", target }, false) catch return;
    defer cmd.deinit(alloc);
    var res = proc.runStatus(alloc, io, cmd.argv) catch return;
    res.deinit(alloc);
}

fn runQuery(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8) ![]u8 {
    const res = try proc.capture(alloc, io, argv);
    errdefer alloc.free(res.stdout);
    defer alloc.free(res.stderr);

    if (res.exit_code != 0) {
        log.warn("tmux query failed (term={any}): {s}", .{ res.term, std.mem.trimEnd(u8, res.stderr, "\r\n") });
        return error.CommandFailed;
    }
    return res.stdout;
}

fn runQueryOrEmpty(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8) ![]u8 {
    const res = try proc.capture(alloc, io, argv);
    defer alloc.free(res.stderr);
    if (res.exit_code != 0) {
        defer alloc.free(res.stdout);
        return try alloc.dupe(u8, "");
    }
    return res.stdout;
}

fn parseBool01(raw: []const u8) !bool {
    if (std.mem.eql(u8, raw, "1")) return true;
    if (std.mem.eql(u8, raw, "0")) return false;
    return error.BadTmuxBool;
}

const TmuxData = struct {
    clients: []u8,
    pane: []u8,

    fn deinit(self: *TmuxData, alloc: std.mem.Allocator) void {
        alloc.free(self.clients);
        alloc.free(self.pane);
        self.* = undefined;
    }

    fn init(alloc: std.mem.Allocator, io: std.Io, transport: *const Transport) !TmuxData {
        const fmt_pane =
            "#{session_id}\t#{session_name}\t#{window_index}\t#{window_name}\t#{?window_active,1,0}\t#{?window_zoomed_flag,1,0}\t#{window_layout}\t#{pane_index}\t#{?pane_active,1,0}\t#{pane_current_path}";
        const fmt_client = "#{client_session}";

        var cmd_pane = try transport.build(alloc, &.{ "list-panes", "-a", "-F", fmt_pane }, false);
        defer cmd_pane.deinit(alloc);
        var cmd_clients = try transport.build(alloc, &.{ "list-clients", "-F", fmt_client }, false);
        defer cmd_clients.deinit(alloc);

        const pane_out = try runQuery(alloc, io, cmd_pane.argv);
        errdefer alloc.free(pane_out);
        const clients_out = try runQueryOrEmpty(alloc, io, cmd_clients.argv);

        return .{ .clients = clients_out, .pane = pane_out };
    }

    fn initOrNull(alloc: std.mem.Allocator, io: std.Io, transport: *const Transport) !?TmuxData {
        const fmt_pane =
            "#{session_id}\t#{session_name}\t#{window_index}\t#{window_name}\t#{?window_active,1,0}\t#{?window_zoomed_flag,1,0}\t#{window_layout}\t#{pane_index}\t#{?pane_active,1,0}\t#{pane_current_path}";
        const fmt_client = "#{client_session}";

        var cmd_pane = try transport.build(alloc, &.{ "list-panes", "-a", "-F", fmt_pane }, false);
        defer cmd_pane.deinit(alloc);

        const pane_res = try proc.capture(alloc, io, cmd_pane.argv);
        defer alloc.free(pane_res.stderr);
        if (pane_res.exit_code != 0) {
            alloc.free(pane_res.stdout);
            return null;
        }
        const pane_out = pane_res.stdout;
        errdefer alloc.free(pane_out);

        var cmd_clients = try transport.build(alloc, &.{ "list-clients", "-F", fmt_client }, false);
        defer cmd_clients.deinit(alloc);
        const clients_out = try runQueryOrEmpty(alloc, io, cmd_clients.argv);

        return .{ .clients = clients_out, .pane = pane_out };
    }
};

fn activeSessionFromClients(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    var chosen: []const u8 = "";
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, raw, "\r\n"), '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0 or std.mem.eql(u8, line, monitor_session_name)) continue;
        chosen = line;
    }
    return try alloc.dupe(u8, chosen);
}

pub const ClientSession = struct {
    terminal_id: []u8,
    session: []u8,

    pub fn deinit(self: *ClientSession, alloc: std.mem.Allocator) void {
        alloc.free(self.terminal_id);
        alloc.free(self.session);
        self.* = undefined;
    }
};

fn parseClientSessions(alloc: std.mem.Allocator, raw: []const u8) ![]ClientSession {
    var out: std.ArrayList(ClientSession) = .empty;
    errdefer {
        for (out.items) |*client_session| client_session.deinit(alloc);
        out.deinit(alloc);
    }

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, raw, "\r\n"), '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0) continue;

        var fields = std.mem.splitScalar(u8, line, '\t');
        const tty = fields.next() orelse return error.BadTmuxOutput;
        const session = fields.next() orelse return error.BadTmuxOutput;
        if (fields.next() != null) return error.BadTmuxOutput;
        if (tty.len == 0 or session.len == 0 or std.mem.eql(u8, session, monitor_session_name)) continue;

        var item = try makeClientSession(alloc, tty, session);
        errdefer item.deinit(alloc);
        try out.append(alloc, item);
    }

    return try out.toOwnedSlice(alloc);
}

fn makeClientSession(alloc: std.mem.Allocator, tty: []const u8, session: []const u8) !ClientSession {
    const terminal_id = try alloc.dupe(u8, tty);
    errdefer alloc.free(terminal_id);
    const session_name = try alloc.dupe(u8, session);
    errdefer alloc.free(session_name);
    return .{ .terminal_id = terminal_id, .session = session_name };
}

pub fn listClientSessions(alloc: std.mem.Allocator, io: std.Io, transport: *const Transport) ![]ClientSession {
    var cmd = try transport.build(alloc, &.{ "list-clients", "-F", "#{client_tty}\t#{client_session}" }, false);
    defer cmd.deinit(alloc);

    const raw = try runQueryOrEmpty(alloc, io, cmd.argv);
    defer alloc.free(raw);
    return parseClientSessions(alloc, raw);
}

pub const LiveSession = struct {
    id: []u8,
    name: []u8,

    pub fn deinit(self: *LiveSession, alloc: std.mem.Allocator) void {
        alloc.free(self.id);
        alloc.free(self.name);
        self.* = undefined;
    }
};

fn parseLiveSessions(alloc: std.mem.Allocator, raw: []const u8) ![]LiveSession {
    var out: std.ArrayList(LiveSession) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(alloc);
        out.deinit(alloc);
    }

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, raw, "\r\n"), '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0) continue;

        var fields = std.mem.splitScalar(u8, line, '\t');
        const id = fields.next() orelse return error.BadTmuxOutput;
        const name = fields.next() orelse return error.BadTmuxOutput;
        if (fields.next() != null) return error.BadTmuxOutput;
        if (id.len == 0 or name.len == 0 or std.mem.eql(u8, name, monitor_session_name)) continue;

        var item = try makeLiveSession(alloc, id, name);
        errdefer item.deinit(alloc);
        try out.append(alloc, item);
    }

    return try out.toOwnedSlice(alloc);
}

fn makeLiveSession(alloc: std.mem.Allocator, id: []const u8, name: []const u8) !LiveSession {
    const owned_id = try alloc.dupe(u8, id);
    errdefer alloc.free(owned_id);
    const owned_name = try alloc.dupe(u8, name);
    errdefer alloc.free(owned_name);
    return .{ .id = owned_id, .name = owned_name };
}

pub const TmuxSnapshot = struct {
    live: []LiveSession,
    state: model.TmuxState,

    pub fn deinit(self: *TmuxSnapshot, alloc: std.mem.Allocator) void {
        for (self.live) |*session| session.deinit(alloc);
        alloc.free(self.live);
        self.state.deinit(alloc);
        self.* = undefined;
    }
};

/// Live session ids and names, or null when no server is reachable. An empty
/// slice means the server is up but has no user sessions. Caller owns the
/// result.
pub fn liveSessions(alloc: std.mem.Allocator, io: std.Io, transport: *const Transport) !?[]LiveSession {
    var cmd = try transport.build(alloc, &.{ "list-sessions", "-F", "#{session_id}\t#{session_name}" }, false);
    defer cmd.deinit(alloc);

    var res = try proc.capture(alloc, io, cmd.argv);
    defer res.deinit(alloc);
    if (res.exit_code != 0) return null;
    return try parseLiveSessions(alloc, res.stdout);
}

pub const DetachSequence = struct {
    prefix_key: []u8,
    detach_key: []u8,
    sequence_bytes: []u8,

    pub fn deinit(self: *DetachSequence, alloc: std.mem.Allocator) void {
        alloc.free(self.prefix_key);
        alloc.free(self.detach_key);
        alloc.free(self.sequence_bytes);
        self.* = undefined;
    }
};

pub fn discoverDetachSequence(
    alloc: std.mem.Allocator,
    io: std.Io,
    transport: *const Transport,
    session: []const u8,
) !DetachSequence {
    const detach_key = try discoverDetachKey(alloc, io, transport);
    defer alloc.free(detach_key);
    return discoverDetachSequenceWithKey(alloc, io, transport, session, detach_key);
}

pub fn discoverDetachKey(
    alloc: std.mem.Allocator,
    io: std.Io,
    transport: *const Transport,
) ![]u8 {
    var keys_cmd = try transport.build(alloc, &.{ "list-keys", "-T", "prefix" }, false);
    defer keys_cmd.deinit(alloc);
    const keys_raw = try runQuery(alloc, io, keys_cmd.argv);
    defer alloc.free(keys_raw);
    const detach = try findDetachKey(keys_raw);
    return try alloc.dupe(u8, detach);
}

pub fn discoverDetachSequenceWithKey(
    alloc: std.mem.Allocator,
    io: std.Io,
    transport: *const Transport,
    session: []const u8,
    detach: []const u8,
) !DetachSequence {
    const target = try exactCurrentWindowTarget(alloc, session);
    defer alloc.free(target);
    var prefix_cmd = try transport.build(alloc, &.{ "show-options", "-Aqv", "-t", target, "prefix" }, false);
    defer prefix_cmd.deinit(alloc);
    const prefix_raw = try runQuery(alloc, io, prefix_cmd.argv);
    defer alloc.free(prefix_raw);
    const prefix = std.mem.trim(u8, prefix_raw, "\r\n ");
    if (prefix.len == 0) return error.NoTmuxPrefix;

    const prefix_byte = try encodeControlPrefix(prefix);
    const detach_byte = try encodePrintableDetachKey(detach);
    const sequence = try alloc.alloc(u8, 2);
    errdefer alloc.free(sequence);
    sequence[0] = prefix_byte;
    sequence[1] = detach_byte;
    const prefix_key = try alloc.dupe(u8, prefix);
    errdefer alloc.free(prefix_key);
    const detach_key = try alloc.dupe(u8, detach);
    errdefer alloc.free(detach_key);

    return .{
        .prefix_key = prefix_key,
        .detach_key = detach_key,
        .sequence_bytes = sequence,
    };
}

fn findDetachKey(raw: []const u8) ![]const u8 {
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, raw, "\r\n"), '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0) continue;
        const key = try parseDetachKeyLine(line) orelse continue;
        return key;
    }
    return error.NoDetachClientBinding;
}

fn parseDetachKeyLine(line: []const u8) !?[]const u8 {
    var cursor: usize = 0;
    const head = nextTmuxCommandToken(line, &cursor) orelse return null;
    if (!std.mem.eql(u8, head, "bind-key") and !std.mem.eql(u8, head, "bind")) return null;

    var key: ?[]const u8 = null;

    while (nextTmuxCommandToken(line, &cursor)) |token| {
        if (key == null) {
            if (std.mem.eql(u8, token, "-T") or std.mem.eql(u8, token, "-N")) {
                _ = nextTmuxCommandToken(line, &cursor) orelse return error.BadTmuxOutput;
                continue;
            }
            if (token.len != 0 and token[0] == '-') {
                continue;
            }
            key = token;
            continue;
        }

        if (std.mem.eql(u8, token, "detach-client")) {
            return key.?;
        }

        key = null;
        break;
    }

    return null;
}

fn nextTmuxCommandToken(line: []const u8, cursor: *usize) ?[]const u8 {
    while (cursor.* < line.len and std.ascii.isWhitespace(line[cursor.*])) cursor.* += 1;
    if (cursor.* >= line.len) return null;

    if (line[cursor.*] == '\'' or line[cursor.*] == '"') {
        const quote = line[cursor.*];
        cursor.* += 1;
        const start = cursor.*;
        while (cursor.* < line.len and line[cursor.*] != quote) cursor.* += 1;
        if (cursor.* >= line.len) return line[start..];
        const token = line[start..cursor.*];
        cursor.* += 1;
        return token;
    }

    const start = cursor.*;
    while (cursor.* < line.len and !std.ascii.isWhitespace(line[cursor.*])) cursor.* += 1;
    return line[start..cursor.*];
}

pub fn encodeControlPrefix(key: []const u8) !u8 {
    const ctrl = if (std.mem.startsWith(u8, key, "C-"))
        key[2..]
    else
        return error.UnsupportedPrefixKey;
    if (ctrl.len != 1) return error.UnsupportedPrefixKey;
    const ch = std.ascii.toUpper(ctrl[0]);
    if (ch >= '@' and ch <= '_') return ch & 0x1f;
    return error.UnsupportedPrefixKey;
}

pub fn encodePrintableDetachKey(key: []const u8) !u8 {
    if (key.len != 1) return error.UnsupportedDetachKey;
    const ch = key[0];
    if (ch >= 0x20 and ch <= 0x7e) return ch;
    return error.UnsupportedDetachKey;
}

fn getOrCreateSession(
    alloc: std.mem.Allocator,
    state: *model.TmuxState,
    session_name: []const u8,
) !*model.Session {
    if (state.sessions.getPtr(session_name)) |session| return session;

    const owned_name = try alloc.dupe(u8, session_name);
    errdefer alloc.free(owned_name);
    try state.sessions.put(owned_name, .{ .windows = .init(alloc), .active_window_index = 0 });
    return state.sessions.getPtr(owned_name).?;
}

fn getOrCreateWindow(
    alloc: std.mem.Allocator,
    session: *model.Session,
    window_index: u32,
    window_name: []const u8,
    window_layout: []const u8,
    window_zoomed: bool,
) !*model.Window {
    if (session.windows.getPtr(window_index)) |window| return window;

    const owned_name = try alloc.dupe(u8, window_name);
    errdefer alloc.free(owned_name);
    const owned_layout = try alloc.dupe(u8, window_layout);
    errdefer alloc.free(owned_layout);

    try session.windows.put(window_index, .{
        .name = owned_name,
        .layout = owned_layout,
        .active_pane_index = 0,
        .is_zoomed = window_zoomed,
        .panes = .init(alloc),
    });
    return session.windows.getPtr(window_index).?;
}

fn appendLiveSessionOnce(
    alloc: std.mem.Allocator,
    live: *std.ArrayList(LiveSession),
    seen: *std.StringHashMap(void),
    id: []const u8,
    name: []const u8,
) !void {
    if (seen.contains(id)) return;
    try seen.put(id, {});

    var item = try makeLiveSession(alloc, id, name);
    errdefer item.deinit(alloc);
    try live.append(alloc, item);
}

fn tmuxSnapshotFromData(alloc: std.mem.Allocator, data: *const TmuxData) !TmuxSnapshot {
    var state = model.TmuxState.init(alloc);
    errdefer state.deinit(alloc);
    state.active_session_name = try activeSessionFromClients(alloc, data.clients);

    var live: std.ArrayList(LiveSession) = .empty;
    errdefer {
        for (live.items) |*session| session.deinit(alloc);
        live.deinit(alloc);
    }
    var seen_live = std.StringHashMap(void).init(alloc);
    defer seen_live.deinit();

    var pane_lines = std.mem.splitScalar(u8, data.pane, '\n');
    while (pane_lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0) continue;
        var it = std.mem.splitScalar(u8, line, '\t');

        const session_id = it.next() orelse return error.BadTmuxOutput;
        const session_name = it.next() orelse return error.BadTmuxOutput;
        if (session_id.len == 0 or session_name.len == 0) continue;
        if (std.mem.eql(u8, session_name, monitor_session_name)) continue;
        const window_index = try std.fmt.parseUnsigned(u32, it.next() orelse return error.BadTmuxOutput, 10);
        const window_name = it.next() orelse return error.BadTmuxOutput;
        const window_active = try parseBool01(it.next() orelse return error.BadTmuxOutput);
        const window_zoomed = try parseBool01(it.next() orelse return error.BadTmuxOutput);
        const window_layout = it.next() orelse return error.BadTmuxOutput;
        const pane_index = try std.fmt.parseUnsigned(u32, it.next() orelse return error.BadTmuxOutput, 10);
        const pane_active = try parseBool01(it.next() orelse return error.BadTmuxOutput);
        const pane_path = it.next() orelse return error.BadTmuxOutput;
        if (it.next() != null) return error.BadTmuxOutput;

        try appendLiveSessionOnce(alloc, &live, &seen_live, session_id, session_name);

        const session = try getOrCreateSession(alloc, &state, session_name);
        if (window_active) session.active_window_index = window_index;

        const window = try getOrCreateWindow(alloc, session, window_index, window_name, window_layout, window_zoomed);
        if (window.panes.getPtr(pane_index) != null) return error.BadTmuxOutput;
        const pane_cwd = try alloc.dupe(u8, pane_path);
        errdefer alloc.free(pane_cwd);
        try window.panes.put(pane_index, .{ .cwd = pane_cwd });
        if (pane_active) window.active_pane_index = pane_index;
    }

    const live_sessions = try live.toOwnedSlice(alloc);
    return .{ .live = live_sessions, .state = state };
}

pub fn getSessions(alloc: std.mem.Allocator, io: std.Io, transport: *const Transport) !model.TmuxState {
    var data = try TmuxData.init(alloc, io, transport);
    defer data.deinit(alloc);
    var snapshot = try tmuxSnapshotFromData(alloc, &data);
    errdefer snapshot.deinit(alloc);

    for (snapshot.live) |*session| session.deinit(alloc);
    alloc.free(snapshot.live);
    return snapshot.state;
}

pub fn getSessionSnapshot(alloc: std.mem.Allocator, io: std.Io, transport: *const Transport) !?TmuxSnapshot {
    var data = (try TmuxData.initOrNull(alloc, io, transport)) orelse return null;
    defer data.deinit(alloc);
    return try tmuxSnapshotFromData(alloc, &data);
}

pub fn hasSession(
    alloc: std.mem.Allocator,
    io: std.Io,
    transport: *const Transport,
    name: []const u8,
) !bool {
    const target = try exactSessionTarget(alloc, name);
    defer alloc.free(target);
    var cmd = try transport.build(alloc, &.{ "has-session", "-t", target }, false);
    defer cmd.deinit(alloc);

    var res = try proc.capture(alloc, io, cmd.argv);
    defer res.deinit(alloc);
    return switch (res.exit_code orelse return error.CommandFailed) {
        0 => true,
        1 => false,
        else => error.CommandFailed,
    };
}

/// Bring `name` to the foreground: switch the client when already inside tmux,
/// otherwise attach (and block until the user detaches).
pub fn attach(
    alloc: std.mem.Allocator,
    io: std.Io,
    transport: *const Transport,
    name: []const u8,
    inside_tmux: bool,
) !void {
    if (inside_tmux) {
        const target = try exactSessionTarget(alloc, name);
        defer alloc.free(target);
        var cmd = try transport.build(alloc, &.{ "switch-client", "-t", target }, false);
        defer cmd.deinit(alloc);
        return runTmuxServerCmd(alloc, io, cmd.argv);
    }

    var child = try spawnAttach(alloc, io, transport, name);
    _ = try child.wait(io);
}

/// Spawn a foreground `attach-session` and return the child without waiting.
/// This is the only path that needs a remote tty (ssh -tt / docker exec -it);
/// queries must stay tty-less (see transport.zig).
pub fn spawnAttach(
    alloc: std.mem.Allocator,
    io: std.Io,
    transport: *const Transport,
    name: []const u8,
) !std.process.Child {
    const target = try exactSessionTarget(alloc, name);
    defer alloc.free(target);
    var cmd = try transport.build(alloc, &.{ "attach-session", "-t", target }, true);
    defer cmd.deinit(alloc);
    return std.process.spawn(io, .{ .argv = cmd.argv });
}

/// Live session names, or null when no server is reachable (an empty slice
/// means the server is up but has no sessions). Caller owns the result.
pub fn liveSessionNames(alloc: std.mem.Allocator, io: std.Io, transport: *const Transport) !?[][]u8 {
    const sessions = (try liveSessions(alloc, io, transport)) orelse return null;
    defer {
        for (sessions) |*session| session.deinit(alloc);
        alloc.free(sessions);
    }

    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| alloc.free(n);
        names.deinit(alloc);
    }
    for (sessions) |session| {
        try names.append(alloc, try alloc.dupe(u8, session.name));
    }
    return try names.toOwnedSlice(alloc);
}

/// The running server's PID as a string, or null when no server is reachable. A
/// server-identity token: tmux assigns a fresh PID on every (re)start, so a
/// change means a restart rather than individual sessions being killed. The
/// reconciler uses it to avoid deleting saved sessions across a restart. Caller
/// owns the result.
pub fn serverPid(alloc: std.mem.Allocator, io: std.Io, transport: *const Transport) !?[]u8 {
    var cmd = try transport.build(alloc, &.{ "display-message", "-p", "#{pid}" }, false);
    defer cmd.deinit(alloc);

    var res = try proc.capture(alloc, io, cmd.argv);
    defer res.deinit(alloc);
    if (res.exit_code != 0) return null;

    const trimmed = std.mem.trimEnd(u8, res.stdout, "\r\n");
    if (trimmed.len == 0) return null;
    return try alloc.dupe(u8, trimmed);
}

/// Best-effort `kill-session`; swallows all errors. Used to clean up a session
/// we created but could not finish building.
fn killSessionQuiet(
    alloc: std.mem.Allocator,
    io: std.Io,
    transport: *const Transport,
    name: []const u8,
) void {
    const target = exactSessionTarget(alloc, name) catch return;
    defer alloc.free(target);
    var cmd = transport.build(alloc, &.{ "kill-session", "-t", target }, false) catch return;
    defer cmd.deinit(alloc);
    var res = proc.runStatus(alloc, io, cmd.argv) catch return;
    res.deinit(alloc);
}

/// Run one tmux subcommand (`tail`) on `transport`. Restore builds each command
/// freshly rather than slot-patching a reusable argv: it is not a hot path (every
/// remote command is a round-trip anyway), and building per command is what lets
/// ssh — which shell-quotes every element — share this code with local/docker.
fn runTail(
    alloc: std.mem.Allocator,
    io: std.Io,
    transport: *const Transport,
    tail: []const []const u8,
) !void {
    var cmd = try transport.build(alloc, tail, false);
    defer cmd.deinit(alloc);
    try runTmuxServerCmd(alloc, io, cmd.argv);
}

/// Recreate a session (windows, panes, layout, zoom, and each pane's cwd).
/// The caller must ensure the session does not already exist.
pub fn restoreSession(
    alloc: std.mem.Allocator,
    io: std.Io,
    transport: *const Transport,
    name: []const u8,
    session: *const model.Session,
) !void {
    try runTail(alloc, io, transport, &.{ "new-session", "-d", "-s", name });
    // From here on the session exists; if any step fails, don't leave a
    // half-built session behind for the next `select`/`list` to trip over.
    errdefer {
        log.warn("restore: '{s}' failed mid-build, removing partial session", .{name});
        killSessionQuiet(alloc, io, transport, name);
    }

    const win_count = session.windows.count();
    const new_window_target = try exactCurrentWindowTarget(alloc, name);
    defer alloc.free(new_window_target);
    if (win_count > 1) {
        for (0..win_count - 1) |_| try runTail(alloc, io, transport, &.{ "new-window", "-d", "-t", new_window_target });
    }

    const active_window_target = try exactWindowTarget(alloc, name, session.active_window_index);
    defer alloc.free(active_window_target);
    try runTail(alloc, io, transport, &.{ "select-window", "-t", active_window_target });

    var win_it = session.windows.iterator();
    while (win_it.next()) |entry| {
        const wi = entry.key_ptr.*;
        const window = entry.value_ptr;

        const window_target = try exactWindowTarget(alloc, name, wi);
        defer alloc.free(window_target);

        try runTail(alloc, io, transport, &.{ "rename-window", "-t", window_target, window.name });

        const pane_count = window.panes.count();
        if (pane_count > 1) {
            for (0..pane_count - 1) |_| {
                try runTail(alloc, io, transport, &.{ "split-window", "-t", window_target });
                try runTail(alloc, io, transport, &.{ "select-layout", "-t", window_target, "tiled" });
            }
        }

        try runTail(alloc, io, transport, &.{ "select-layout", "-t", window_target, window.layout });

        const active_pane_target = try exactPaneTarget(alloc, name, wi, window.active_pane_index);
        defer alloc.free(active_pane_target);
        try runTail(alloc, io, transport, &.{ "select-pane", "-t", active_pane_target });

        if (window.is_zoomed) {
            try runTail(alloc, io, transport, &.{ "resize-pane", "-Z", "-t", active_pane_target });
        }

        var pane_it = window.panes.iterator();
        while (pane_it.next()) |pe| {
            const pane_target = try exactPaneTarget(alloc, name, wi, pe.key_ptr.*);
            defer alloc.free(pane_target);
            // Inner single-quoting for the *pane's* shell; ssh adds a second layer
            // for the remote login shell inside transport.build (see transport.zig).
            const quoted_cwd = try shellQuote(alloc, pe.value_ptr.cwd);
            defer alloc.free(quoted_cwd);
            const cd_cmd = try std.fmt.allocPrint(alloc, " cd {s}; clear", .{quoted_cwd});
            defer alloc.free(cd_cmd);
            try runTail(alloc, io, transport, &.{ "send-keys", "-t", pane_target, cd_cmd, "C-m" });
        }
    }
}

const testutil = @import("testutil.zig");

test "getSessions reflects a freshly created session" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try testutil.start(alloc, io);
    defer testutil.killServer(alloc, io);
    try testutil.run(alloc, io, &.{ "new-session", "-d", "-s", "main" });

    var state = try getSessions(alloc, io, &testutil.transport);
    defer state.deinit(alloc);

    try std.testing.expectEqualStrings("", state.active_session_name);
    const session = state.sessions.getPtr("main") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), session.windows.count());
    const window = session.windows.getPtr(0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), window.panes.count());
}

test "getSessionSnapshot deduplicates live sessions from pane output" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try testutil.start(alloc, io);
    defer testutil.killServer(alloc, io);
    try testutil.run(alloc, io, &.{ "new-session", "-d", "-s", "main" });
    try testutil.run(alloc, io, &.{ "split-window", "-t", "main:0" });

    var snapshot = (try getSessionSnapshot(alloc, io, &testutil.transport)) orelse return error.TestUnexpectedResult;
    defer snapshot.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), snapshot.live.len);
    try std.testing.expectEqualStrings("main", snapshot.live[0].name);
    const session = snapshot.state.sessions.getPtr("main") orelse return error.TestUnexpectedResult;
    const window = session.windows.getPtr(0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), window.panes.count());
}

test "hasSession does not prefix-match the monitor session" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try testutil.start(alloc, io);
    defer testutil.killServer(alloc, io);
    try testutil.run(alloc, io, &.{ "new-session", "-d", "-s", monitor_session_name });

    try std.testing.expect(try hasSession(alloc, io, &testutil.transport, monitor_session_name));
    try std.testing.expect(!try hasSession(alloc, io, &testutil.transport, "recall"));

    try testutil.run(alloc, io, &.{ "new-session", "-d", "-s", "recall" });
    try std.testing.expect(try hasSession(alloc, io, &testutil.transport, "recall"));
}

test "activeSessionFromClients skips monitor clients" {
    const alloc = std.testing.allocator;

    const active = try activeSessionFromClients(alloc, "recall-monitor\nalpha\r\ngamma\n");
    defer alloc.free(active);
    try std.testing.expectEqualStrings("gamma", active);

    const empty = try activeSessionFromClients(alloc, "recall-monitor\n");
    defer alloc.free(empty);
    try std.testing.expectEqualStrings("", empty);
}

test "parseClientSessions returns user clients only" {
    const alloc = std.testing.allocator;

    const clients = try parseClientSessions(alloc, "/dev/pts/1\trecall-monitor\n/dev/pts/2\talpha\r\n/dev/pts/3\tbeta\n");
    defer {
        for (clients) |*client_session| client_session.deinit(alloc);
        alloc.free(clients);
    }

    try std.testing.expectEqual(@as(usize, 2), clients.len);
    try std.testing.expectEqualStrings("/dev/pts/2", clients[0].terminal_id);
    try std.testing.expectEqualStrings("alpha", clients[0].session);
    try std.testing.expectEqualStrings("/dev/pts/3", clients[1].terminal_id);
    try std.testing.expectEqualStrings("beta", clients[1].session);
}

test "detach sequence key conversion is deliberately narrow" {
    try std.testing.expectEqual(@as(u8, 0x01), try encodeControlPrefix("C-a"));
    try std.testing.expectEqual(@as(u8, 0x02), try encodeControlPrefix("C-b"));
    try std.testing.expectEqual(@as(u8, 0x18), try encodeControlPrefix("C-x"));
    try std.testing.expectEqual(@as(u8, 'd'), try encodePrintableDetachKey("d"));

    try std.testing.expectError(error.UnsupportedPrefixKey, encodeControlPrefix("F1"));
    try std.testing.expectError(error.UnsupportedPrefixKey, encodeControlPrefix("M-a"));
    try std.testing.expectError(error.UnsupportedDetachKey, encodePrintableDetachKey("F12"));
    try std.testing.expectError(error.UnsupportedDetachKey, encodePrintableDetachKey("M-d"));
}

test "findDetachKey parses list-keys output and accepts detach-client only" {
    const simple = try findDetachKey(
        \\bind-key -T prefix x new-window
        \\bind-key -T prefix d detach-client
        \\
    );
    try std.testing.expectEqualStrings("d", simple);

    const with_args = try findDetachKey(
        \\bind-key -T prefix D detach-client -P
        \\
    );
    try std.testing.expectEqualStrings("D", with_args);

    const quoted = try findDetachKey(
        \\bind-key -T prefix Space detach-client
        \\bind-key -N "Detach current client" -T prefix '"' detach-client
        \\
    );
    try std.testing.expectEqualStrings("Space", quoted);

    try std.testing.expectError(error.NoDetachClientBinding, findDetachKey(
        \\bind-key -T prefix c new-window
        \\
    ));
}

test "discoverDetachSequence queries detach binding from tmux" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try testutil.start(alloc, io);
    defer testutil.killServer(alloc, io);

    try testutil.run(alloc, io, &.{ "new-session", "-d", "-s", "work" });
    try testutil.run(alloc, io, &.{ "set-option", "-g", "prefix", "C-a" });
    try testutil.run(alloc, io, &.{ "unbind-key", "-T", "prefix", "d" });
    try testutil.run(alloc, io, &.{ "bind-key", "-T", "prefix", "x", "detach-client" });

    var seq = try discoverDetachSequence(alloc, io, &testutil.transport, "work");
    defer seq.deinit(alloc);

    try std.testing.expectEqualStrings("C-a", seq.prefix_key);
    try std.testing.expectEqualStrings("x", seq.detach_key);
    try std.testing.expectEqual(@as(usize, 2), seq.sequence_bytes.len);
    try std.testing.expectEqual(@as(u8, 0x01), seq.sequence_bytes[0]);
    try std.testing.expectEqual(@as(u8, 'x'), seq.sequence_bytes[1]);
}

test "restoreSession recreates a killed session" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try testutil.start(alloc, io);
    defer testutil.killServer(alloc, io);
    try testutil.run(alloc, io, &.{ "new-session", "-d", "-s", "work" });

    var snapshot = try getSessions(alloc, io, &testutil.transport);
    defer snapshot.deinit(alloc);

    try testutil.run(alloc, io, &.{ "kill-session", "-t", "work" });
    try std.testing.expect(!try hasSession(alloc, io, &testutil.transport, "work"));

    try restoreSession(alloc, io, &testutil.transport, "work", snapshot.sessions.getPtr("work").?);

    var now = try getSessions(alloc, io, &testutil.transport);
    defer now.deinit(alloc);
    try std.testing.expect(model.TmuxState.eql(&snapshot, &now));
}

// (shell-quoting is now `transport.shellQuote`, covered by transport.zig tests.)

// Regression: restoring with no tmux server running must create exactly the
// named session — never a stray default session like "0".
test "restoreSession with no server creates only the named session" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    // Snapshot a real session first so we restore from a valid layout string.
    try testutil.start(alloc, io);
    defer testutil.killServer(alloc, io); // also reaps the server restoreSession recreates
    try testutil.run(alloc, io, &.{ "new-session", "-d", "-s", "src" });
    var snapshot = try getSessions(alloc, io, &testutil.transport);
    defer snapshot.deinit(alloc);

    testutil.killServer(alloc, io); // tear the whole server down to simulate "no server"
    try std.testing.expect((try liveSessionNames(alloc, io, &testutil.transport)) == null); // truly gone

    try restoreSession(alloc, io, &testutil.transport, "src", snapshot.sessions.getPtr("src").?);

    const names = (try liveSessionNames(alloc, io, &testutil.transport)) orelse return error.TestUnexpectedResult;
    defer {
        for (names) |n| alloc.free(n);
        alloc.free(names);
    }
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("src", names[0]);
}

// The partial-restore cleanup path (`errdefer killSessionQuiet` in
// restoreSession) is intentionally not integration-tested: forcing a tmux
// command to fail while a server is live makes Zig's `--listen=-` runner print a
// spurious "failed command" line (the build still passes). It runs in production
// via `recall select`.
