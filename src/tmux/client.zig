const std = @import("std");
const model = @import("model.zig");
const proc = @import("../common/proc.zig");
const log = std.log;
const Transport = @import("transport.zig").Transport;

// Set at creation so even a snapshot of the very first pane skips an incomplete restore.
const restore_marker = "RECALL_RESTORING";
const restoring = "#{==:#{" ++ restore_marker ++ "},1}";

/// Bare tmux targets can also match a unique prefix.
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

    fn initOrNull(alloc: std.mem.Allocator, io: std.Io, transport: *const Transport) !?TmuxData {
        // tmux reuses session IDs when a new server takes over the socket.
        const fmt_pane = "#{pid}:#{start_time}:#{session_id}\t#{session_name}\t#{prefix}\t" ++
            "#{session_path}\t#{session_activity}\t" ++
            "#{window_index}\t#{window_name}\t#{automatic-rename}\t#{?window_active,1,0}\t" ++
            "#{?window_zoomed_flag,1,0}\t#{window_layout}\t#{pane_index}\t" ++
            "#{?pane_active,1,0}\t#{pane_current_path}";
        const fmt_client = "#{client_tty}\t#{client_session}";

        var cmd_pane = try transport.build(alloc, &.{
            "list-panes", "-a", "-F", fmt_pane, "-f", "#{?" ++ restoring ++ ",0,1}",
        }, false);
        defer cmd_pane.deinit(alloc);

        const pane_res = try proc.capture(alloc, io, cmd_pane.argv);
        defer alloc.free(pane_res.stderr);
        if (pane_res.exit_code != 0) {
            alloc.free(pane_res.stdout);
            const message = std.mem.trimEnd(u8, pane_res.stderr, "\r\n");
            // An empty server has no current target for list-panes, even with -a.
            if (std.mem.eql(u8, message, "no current target")) return .{ .clients = &.{}, .pane = &.{} };
            const err = sessionQueryError(message);
            if (err == error.NoTmuxServer) return null;
            log.warn("cannot list panes on {s}: {s}", .{ transport.alias, message });
            return err;
        }
        const pane_out = pane_res.stdout;
        errdefer alloc.free(pane_out);

        var cmd_clients = try transport.build(alloc, &.{ "list-clients", "-F", fmt_client }, false);
        defer cmd_clients.deinit(alloc);
        const clients_out = try runQuery(alloc, io, cmd_clients.argv);

        return .{ .clients = clients_out, .pane = pane_out };
    }
};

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
        if (tty.len == 0 or session.len == 0) continue;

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

pub const LiveSessions = std.StringHashMap(struct { name: []u8, prefix: []u8 });

pub fn freeLiveSessions(live: *LiveSessions) void {
    var it = live.iterator();
    while (it.next()) |entry| {
        live.allocator.free(entry.key_ptr.*);
        live.allocator.free(entry.value_ptr.name);
        live.allocator.free(entry.value_ptr.prefix);
    }
    live.deinit();
}

pub const TmuxSnapshot = struct {
    live: LiveSessions,
    state: model.TmuxState,
    clients: []ClientSession,

    fn freeClients(self: *TmuxSnapshot, alloc: std.mem.Allocator) void {
        for (self.clients) |*item| item.deinit(alloc);
        alloc.free(self.clients);
    }

    pub fn deinit(self: *TmuxSnapshot, alloc: std.mem.Allocator) void {
        self.freeClients(alloc);
        freeLiveSessions(&self.live);
        self.state.deinit(alloc);
        self.* = undefined;
    }
};

// Only a control prefix (C-x) followed by one printable key is supported.
pub const DetachSequence = struct {
    prefix_key: [3]u8,
    detach_key: [1]u8,
    sequence_bytes: [2]u8,
};

pub fn discoverDetachSequence(
    alloc: std.mem.Allocator,
    io: std.Io,
    transport: *const Transport,
    session: []const u8,
) !DetachSequence {
    const detach_key = try discoverDetachKey(alloc, io, transport);
    defer alloc.free(detach_key);
    const target = try exactCurrentWindowTarget(alloc, session);
    defer alloc.free(target);
    var cmd = try transport.build(alloc, &.{ "show-options", "-Aqv", "-t", target, "prefix" }, false);
    defer cmd.deinit(alloc);
    const raw = try runQuery(alloc, io, cmd.argv);
    defer alloc.free(raw);
    return detachSequence(std.mem.trim(u8, raw, "\r\n "), detach_key);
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

pub fn detachSequence(prefix: []const u8, detach: []const u8) !DetachSequence {
    const first = try encodeControlPrefix(prefix);
    const second = try encodePrintableDetachKey(detach);
    return .{
        .prefix_key = prefix[0..3].*,
        .detach_key = .{second},
        .sequence_bytes = .{ first, second },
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

fn encodeControlPrefix(key: []const u8) !u8 {
    const ctrl = if (std.mem.startsWith(u8, key, "C-"))
        key[2..]
    else
        return error.UnsupportedPrefixKey;
    if (ctrl.len != 1) return error.UnsupportedPrefixKey;
    const ch = std.ascii.toUpper(ctrl[0]);
    if (ch >= '@' and ch <= '_') return ch & 0x1f;
    return error.UnsupportedPrefixKey;
}

fn encodePrintableDetachKey(key: []const u8) !u8 {
    if (key.len != 1) return error.UnsupportedDetachKey;
    const ch = key[0];
    if (ch >= 0x20 and ch <= 0x7e) return ch;
    return error.UnsupportedDetachKey;
}

fn getOrCreateSession(
    alloc: std.mem.Allocator,
    state: *model.TmuxState,
    session_name: []const u8,
    directory: []const u8,
    last_used: i64,
) !*model.Session {
    if (state.sessions.getPtr(session_name)) |session| return session;

    const owned_name = try alloc.dupe(u8, session_name);
    errdefer alloc.free(owned_name);
    const owned_directory = try alloc.dupe(u8, directory);
    errdefer alloc.free(owned_directory);
    try state.sessions.put(owned_name, .{
        .windows = .init(alloc),
        .active_window_index = 0,
        .directory = owned_directory,
        .last_used = last_used,
    });
    return state.sessions.getPtr(owned_name).?;
}

fn getOrCreateWindow(
    alloc: std.mem.Allocator,
    session: *model.Session,
    window_index: u32,
    window_name: []const u8,
    automatic_rename: bool,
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
        .automatic_rename = automatic_rename,
        .layout = owned_layout,
        .active_pane_index = 0,
        .is_zoomed = window_zoomed,
        .panes = .init(alloc),
    });
    return session.windows.getPtr(window_index).?;
}

fn tmuxSnapshotFromData(alloc: std.mem.Allocator, data: *const TmuxData) !TmuxSnapshot {
    var state = model.TmuxState.init(alloc);
    errdefer state.deinit(alloc);
    const clients = try parseClientSessions(alloc, data.clients);
    errdefer {
        for (clients) |*item| item.deinit(alloc);
        alloc.free(clients);
    }
    if (clients.len != 0) {
        state.active_session_name = try alloc.dupe(u8, clients[clients.len - 1].session);
    }

    var live = LiveSessions.init(alloc);
    errdefer freeLiveSessions(&live);

    var pane_lines = std.mem.splitScalar(u8, data.pane, '\n');
    while (pane_lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0) continue;
        var it = std.mem.splitScalar(u8, line, '\t');

        const session_id = it.next() orelse return error.BadTmuxOutput;
        const session_name = it.next() orelse return error.BadTmuxOutput;
        if (session_id.len == 0 or session_name.len == 0) continue;
        const prefix = it.next() orelse return error.BadTmuxOutput;
        const directory = it.next() orelse return error.BadTmuxOutput;
        const activity = it.next() orelse return error.BadTmuxOutput;
        const last_used = try std.fmt.parseInt(i64, activity, 10);
        const window_index = try std.fmt.parseUnsigned(u32, it.next() orelse return error.BadTmuxOutput, 10);
        const window_name = it.next() orelse return error.BadTmuxOutput;
        const automatic_rename = try parseBool01(it.next() orelse return error.BadTmuxOutput);
        const window_active = try parseBool01(it.next() orelse return error.BadTmuxOutput);
        const window_zoomed = try parseBool01(it.next() orelse return error.BadTmuxOutput);
        const window_layout = it.next() orelse return error.BadTmuxOutput;
        const pane_index = try std.fmt.parseUnsigned(u32, it.next() orelse return error.BadTmuxOutput, 10);
        const pane_active = try parseBool01(it.next() orelse return error.BadTmuxOutput);
        const pane_path = it.next() orelse return error.BadTmuxOutput;
        if (it.next() != null) return error.BadTmuxOutput;

        if (!live.contains(session_id)) {
            const id = try alloc.dupe(u8, session_id);
            errdefer alloc.free(id);
            const name = try alloc.dupe(u8, session_name);
            errdefer alloc.free(name);
            const owned_prefix = try alloc.dupe(u8, prefix);
            errdefer alloc.free(owned_prefix);
            try live.put(id, .{ .name = name, .prefix = owned_prefix });
        }

        const session = try getOrCreateSession(
            alloc,
            &state,
            session_name,
            directory,
            last_used,
        );
        if (window_active) session.active_window_index = window_index;

        const window = try getOrCreateWindow(
            alloc,
            session,
            window_index,
            window_name,
            automatic_rename,
            window_layout,
            window_zoomed,
        );
        if (window.panes.getPtr(pane_index) != null) return error.BadTmuxOutput;
        const pane_cwd = try alloc.dupe(u8, pane_path);
        errdefer alloc.free(pane_cwd);
        try window.panes.put(pane_index, .{ .cwd = pane_cwd });
        if (pane_active) window.active_pane_index = pane_index;
    }

    return .{
        .clients = clients,
        .live = live,
        .state = state,
    };
}

pub fn getSessions(alloc: std.mem.Allocator, io: std.Io, transport: *const Transport) !model.TmuxState {
    var snapshot = try getSessionSnapshot(alloc, io, transport) orelse return error.TmuxUnavailable;
    snapshot.freeClients(alloc);
    freeLiveSessions(&snapshot.live);
    return snapshot.state;
}

pub fn getSessionSnapshot(alloc: std.mem.Allocator, io: std.Io, transport: *const Transport) !?TmuxSnapshot {
    var data = (try TmuxData.initOrNull(alloc, io, transport)) orelse return null;
    defer data.deinit(alloc);
    return try tmuxSnapshotFromData(alloc, &data);
}

/// Standalone hosts have no systemd socket to start the server on demand.
pub fn startServer(alloc: std.mem.Allocator, io: std.Io, transport: *const Transport) !void {
    try runTail(alloc, io, transport, &.{ "start-server", ";", "set-option", "-s", "exit-empty", "off" });
}

pub const SessionStatus = union(enum) {
    missing,
    live,
    incomplete: u32,
};

fn parseSessionId(raw: []const u8) !u32 {
    if (raw.len < 2 or raw[0] != '$') return error.BadTmuxOutput;
    return std.fmt.parseUnsigned(u32, raw[1..], 10);
}

pub fn sessionStatus(
    alloc: std.mem.Allocator,
    io: std.Io,
    transport: *const Transport,
    name: []const u8,
) !SessionStatus {
    // has-session returns 1 for both a missing session and a broken connection.
    var cmd = try transport.build(alloc, &.{
        "list-sessions", "-F", "#{?" ++ restoring ++ ",#{session_id},-} #{session_name}",
    }, false);
    defer cmd.deinit(alloc);

    var res = proc.capture(alloc, io, cmd.argv) catch |err| {
        if (err == error.FileNotFound) {
            log.warn("cannot find '{s}' for {s}. Check the installation", .{ cmd.argv[0], transport.alias });
        }
        return err;
    };
    defer res.deinit(alloc);
    if (res.exit_code != 0) {
        const message = std.mem.trimEnd(u8, res.stderr, "\r\n");
        const err = sessionQueryError(message);
        if (err != error.NoTmuxServer) {
            log.warn("cannot list sessions on {s} ({any}): {s}", .{ transport.alias, res.term, message });
        }
        if (err == error.TmuxConnectionFailed) logClientVersion(alloc, io, transport);
        return err;
    }

    var names = std.mem.tokenizeScalar(u8, res.stdout, '\n');
    while (names.next()) |session| {
        var fields = std.mem.splitScalar(u8, session, ' ');
        const id = fields.first();
        if (!std.mem.eql(u8, fields.rest(), name)) continue;
        if (std.mem.eql(u8, id, "-")) return .live;
        return .{ .incomplete = try parseSessionId(id) };
    }
    return .missing;
}

/// A client cannot talk to a server of another tmux version. Name the client so the
/// user can compare it with the running server.
fn logClientVersion(alloc: std.mem.Allocator, io: std.Io, transport: *const Transport) void {
    const tmux = transport.tmux orelse "tmux";
    var cmd = transport.build(alloc, &.{"-V"}, false) catch return;
    defer cmd.deinit(alloc);
    var res = proc.capture(alloc, io, cmd.argv) catch return;
    defer res.deinit(alloc);
    const version = if (res.exit_code == 0) std.mem.trimEnd(u8, res.stdout, "\r\n") else "unknown version";
    log.err(
        "{s} ({s}) cannot connect to the tmux server on {s}. Run the server's tmux version " ++
            "or set \"tmux\" for this host in hosts.json",
        .{ tmux, version, transport.alias },
    );
}

fn sessionQueryError(message: []const u8) error{ NoTmuxServer, TmuxConnectionFailed, CommandFailed } {
    if (std.mem.startsWith(u8, message, "no server running on ") or
        (std.mem.startsWith(u8, message, "error connecting to ") and
            std.mem.endsWith(u8, message, "(No such file or directory)")))
        return error.NoTmuxServer;

    if (std.mem.startsWith(u8, message, "protocol version mismatch") or
        std.mem.eql(u8, message, "server exited unexpectedly"))
        return error.TmuxConnectionFailed;

    return error.CommandFailed;
}

pub fn switchClient(
    alloc: std.mem.Allocator,
    io: std.Io,
    transport: *const Transport,
    name: []const u8,
) !void {
    const target = try exactSessionTarget(alloc, name);
    defer alloc.free(target);
    var cmd = try transport.build(alloc, &.{ "switch-client", "-t", target }, false);
    defer cmd.deinit(alloc);
    try runTmuxServerCmd(alloc, io, cmd.argv);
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

/// Only discard a detached, still-marked session. The nested command needs
/// its own explicit target because it does not inherit if-shell's target.
pub fn discardIncomplete(
    alloc: std.mem.Allocator,
    io: std.Io,
    transport: *const Transport,
    id: u32,
) !void {
    var target_buf: [16]u8 = undefined;
    const target = try std.fmt.bufPrint(&target_buf, "${d}:", .{id});
    var command_buf: [40]u8 = undefined;
    const command = try std.fmt.bufPrint(&command_buf, "kill-session -t '${d}'", .{id});
    var cmd = try transport.build(alloc, &.{
        "if-shell",
        "-F",
        "-t",
        target,
        "#{&&:" ++ restoring ++ ",#{==:#{session_attached},0}}",
        command,
        "display-message -p busy",
    }, false);
    defer cmd.deinit(alloc);
    const result = try runQuery(alloc, io, cmd.argv);
    defer alloc.free(result);
    if (result.len != 0) return error.SessionInUse;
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

// Snapshot maps are unordered. tmux creates the lowest pane index first.
fn firstIndex(map: anytype) !u32 {
    var keys = map.keyIterator();
    var first = (keys.next() orelse return error.EmptySnapshot).*;
    while (keys.next()) |key| first = @min(first, key.*);
    return first;
}

/// tmux expands names and -c directories as format strings, which can also run commands.
fn literal(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    return std.mem.replaceOwned(u8, alloc, text, "#", "##");
}

fn startDirectory(alloc: std.mem.Allocator, window: *const model.Window, index: u32) ![]u8 {
    const pane = window.panes.getPtr(index) orelse return error.MissingPane;
    return literal(alloc, pane.cwd);
}

/// Recreate a session (base directory, windows, panes, layout, zoom, and each pane's cwd).
/// The caller must ensure the session does not already exist.
pub fn restoreSession(
    alloc: std.mem.Allocator,
    io: std.Io,
    transport: *const Transport,
    name: []const u8,
    session: *const model.Session,
) !void {
    const first = try firstIndex(&session.windows);
    const initial = session.windows.getPtr(first).?;
    const cwd = try startDirectory(alloc, initial, try firstIndex(&initial.panes));
    defer alloc.free(cwd);
    const base_directory = if (session.directory) |path| try literal(alloc, path) else null;
    defer if (base_directory) |path| alloc.free(path);
    const session_name = try literal(alloc, name);
    defer alloc.free(session_name);
    var cmd = try transport.build(alloc, &.{
        "new-session",
        "-d",
        "-s",
        session_name,
        "-c",
        base_directory orelse cwd,
        "-e",
        restore_marker ++ "=1",
        "-P",
        "-F",
        "#{session_id} #{window_index}",
    }, false);
    defer cmd.deinit(alloc);
    const output = try runQuery(alloc, io, cmd.argv);
    defer alloc.free(output);
    var fields = std.mem.tokenizeAny(u8, output, " \r\n");
    const id = try parseSessionId(fields.next() orelse return error.BadTmuxOutput);
    errdefer discardIncomplete(alloc, io, transport, id) catch |err|
        log.warn("cannot clean up unfinished restore of '{s}': {}", .{ name, err });

    // The original first window may have been closed without renumbering.
    const index = fields.next() orelse return error.BadTmuxOutput;
    const created = try std.fmt.parseUnsigned(u32, index, 10);
    if (created != first) {
        const source = try exactWindowTarget(alloc, name, created);
        defer alloc.free(source);
        const target = try exactWindowTarget(alloc, name, first);
        defer alloc.free(target);
        try runTail(alloc, io, transport, &.{ "move-window", "-s", source, "-t", target });
    }

    // new-session starts the first pane in the session's base directory.
    if (base_directory) |path| if (!std.mem.eql(u8, path, cwd)) {
        const target = try exactWindowTarget(alloc, name, first);
        defer alloc.free(target);
        try runTail(alloc, io, transport, &.{ "respawn-pane", "-k", "-t", target, "-c", cwd });
    };

    var win_it = session.windows.iterator();
    while (win_it.next()) |entry| {
        const wi = entry.key_ptr.*;
        const window = entry.value_ptr;

        const window_target = try exactWindowTarget(alloc, name, wi);
        defer alloc.free(window_target);

        const base = try firstIndex(&window.panes);
        if (wi != first) {
            const dir = try startDirectory(alloc, window, base);
            defer alloc.free(dir);
            try runTail(alloc, io, transport, &.{
                "new-window", "-d", "-t", window_target, "-c", dir,
            });
        }
        // rename-window disables automatic naming for the window.
        if (!window.automatic_rename) {
            const window_name = try literal(alloc, window.name);
            defer alloc.free(window_name);
            try runTail(alloc, io, transport, &.{
                "rename-window", "-t", window_target, window_name,
            });
        }

        // Each split makes the new pane active, so subsequent splits append in index order.
        for (1..window.panes.count()) |offset| {
            const dir = try startDirectory(alloc, window, base + @as(u32, @intCast(offset)));
            defer alloc.free(dir);
            try runTail(alloc, io, transport, &.{ "split-window", "-t", window_target, "-c", dir });
            try runTail(alloc, io, transport, &.{ "select-layout", "-t", window_target, "tiled" });
        }

        try runTail(alloc, io, transport, &.{ "select-layout", "-t", window_target, window.layout });

        const active_pane_target = try exactPaneTarget(alloc, name, wi, window.active_pane_index);
        defer alloc.free(active_pane_target);
        try runTail(alloc, io, transport, &.{ "select-pane", "-t", active_pane_target });

        if (window.is_zoomed) {
            try runTail(alloc, io, transport, &.{ "resize-pane", "-Z", "-t", active_pane_target });
        }
    }

    const active_window_target = try exactWindowTarget(alloc, name, session.active_window_index);
    defer alloc.free(active_window_target);
    try runTail(alloc, io, transport, &.{ "select-window", "-t", active_window_target });

    const target = try exactSessionTarget(alloc, name);
    defer alloc.free(target);
    try runTail(alloc, io, transport, &.{ "set-environment", "-u", "-t", target, restore_marker });
}

const testutil = @import("testutil.zig");

test "getSessions reflects a freshly created session" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var server: testutil.Server = undefined;
    server.init(alloc, io);
    defer server.stop();
    try server.start();
    try server.run(&.{ "new-session", "-d", "-s", "main" });

    var state = try getSessions(alloc, io, &server.transport);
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
    var server: testutil.Server = undefined;
    server.init(alloc, io);
    defer server.stop();
    try server.start();
    try server.run(&.{ "new-session", "-d", "-s", "main" });
    try server.run(&.{ "split-window", "-t", "main:0" });

    var snapshot = (try getSessionSnapshot(alloc, io, &server.transport)) orelse return error.TestUnexpectedResult;
    defer snapshot.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), snapshot.live.count());
    var names = snapshot.live.valueIterator();
    try std.testing.expectEqualStrings("main", names.next().?.name);
    const session = snapshot.state.sessions.getPtr("main") orelse return error.TestUnexpectedResult;
    const window = session.windows.getPtr(0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), window.panes.count());
}

test "session lookup distinguishes an absent server from a failed connection" {
    try std.testing.expectEqual(error.NoTmuxServer, sessionQueryError("no server running on /tmp/socket"));
    try std.testing.expectEqual(error.NoTmuxServer, sessionQueryError(
        "error connecting to /tmp/socket (No such file or directory)",
    ));
    try std.testing.expectEqual(error.TmuxConnectionFailed, sessionQueryError("server exited unexpectedly"));
    try std.testing.expectEqual(error.TmuxConnectionFailed, sessionQueryError(
        "protocol version mismatch (client 8, server 7)",
    ));
    try std.testing.expectEqual(error.CommandFailed, sessionQueryError("error connecting to /tmp/socket (Permission denied)"));
}

test "sessionStatus requires an exact session name" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var server: testutil.Server = undefined;
    server.init(alloc, io);
    defer server.stop();
    try server.start();
    try server.run(&.{ "new-session", "-d", "-s", "recall-long" });

    try std.testing.expect(try sessionStatus(alloc, io, &server.transport, "recall-long") == .live);
    try std.testing.expect(try sessionStatus(alloc, io, &server.transport, "recall") == .missing);

    try server.run(&.{ "new-session", "-d", "-s", "recall" });
    try std.testing.expect(try sessionStatus(alloc, io, &server.transport, "recall") == .live);
}

test "cleanup rechecks the marker before removing a session" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var server: testutil.Server = undefined;
    server.init(alloc, io);
    defer server.stop();
    try server.start();
    try server.run(&.{ "new-session", "-d", "-s", "my work", "-e", "RECALL_RESTORING=1" });
    const status = try sessionStatus(alloc, io, &server.transport, "my work");
    try server.run(&.{ "set-environment", "-u", "-t", "=my work", restore_marker });
    try std.testing.expectError(
        error.SessionInUse,
        discardIncomplete(alloc, io, &server.transport, status.incomplete),
    );
    try std.testing.expect(try sessionStatus(alloc, io, &server.transport, "my work") == .live);
}

test "parseClientSessions returns user clients only" {
    const alloc = std.testing.allocator;

    const clients = try parseClientSessions(alloc, "\n/dev/pts/2\talpha\r\n/dev/pts/3\tbeta\n");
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
    var server: testutil.Server = undefined;
    server.init(alloc, io);
    defer server.stop();
    try server.start();

    try server.run(&.{ "new-session", "-d", "-s", "work" });
    try server.run(&.{ "set-option", "-g", "prefix", "C-a" });
    try server.run(&.{ "unbind-key", "-T", "prefix", "d" });
    try server.run(&.{ "bind-key", "-T", "prefix", "x", "detach-client" });

    const seq = try discoverDetachSequence(alloc, io, &server.transport, "work");

    try std.testing.expectEqualStrings("C-a", &seq.prefix_key);
    try std.testing.expectEqualStrings("x", &seq.detach_key);
    try std.testing.expectEqual(@as(usize, 2), seq.sequence_bytes.len);
    try std.testing.expectEqual(@as(u8, 0x01), seq.sequence_bytes[0]);
    try std.testing.expectEqual(@as(u8, 'x'), seq.sequence_bytes[1]);
}

test "restoreSession starts each pane in its saved directory without shell input" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "it's #{session_name}");
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    const dir = try std.fs.path.join(alloc, &.{ root, "it's ##{session_name}" });
    defer alloc.free(dir);

    var server: testutil.Server = undefined;
    server.init(alloc, io);
    defer server.stop();
    try server.start();
    // A non-interactive process cannot execute a typed cd.
    try server.run(&.{ "set-option", "-g", "default-command", "sleep 60" });
    try server.run(&.{ "set-option", "-g", "base-index", "1" });
    try server.run(&.{ "set-window-option", "-g", "pane-base-index", "1" });
    try server.run(&.{ "new-session", "-d", "-s", "work", "-c", "/" });
    try server.run(&.{ "move-window", "-s", "work:1", "-t", "work:2" });
    try server.run(&.{ "new-window", "-t", "work:4", "-c", "/tmp" });
    try server.run(&.{ "split-window", "-t", "work:4", "-c", dir });

    var snapshot = try getSessions(alloc, io, &server.transport);
    defer snapshot.deinit(alloc);

    const session = snapshot.sessions.getPtr("work").?;
    try server.run(&.{ "kill-session", "-t", "work" });
    try std.testing.expect(try sessionStatus(alloc, io, &server.transport, "work") == .missing);

    try restoreSession(alloc, io, &server.transport, "work", session);

    var now = try getSessions(alloc, io, &server.transport);
    defer now.deinit(alloc);
    try std.testing.expect(model.TmuxState.eql(&snapshot, &now));
}

test "restoreSession treats session and window names as literal text" {
    const alloc = std.testing.allocator;
    var server: testutil.Server = undefined;
    server.init(alloc, std.testing.io);
    defer server.stop();
    try server.start();
    try server.run(&.{ "new-session", "-d", "-s", "build-##{pid}" });
    try server.run(&.{ "rename-window", "-t", "=build-#{pid}:0", "log-##{pid}" });

    const name = "build-#{pid}";
    var snapshot = try getSessions(alloc, std.testing.io, &server.transport);
    defer snapshot.deinit(alloc);
    const session = snapshot.sessions.getPtr(name) orelse return error.MissingSession;
    try server.run(&.{ "kill-session", "-t", "=build-#{pid}" });
    try restoreSession(alloc, std.testing.io, &server.transport, name, session);
    var restored = try getSessions(alloc, std.testing.io, &server.transport);
    defer restored.deinit(alloc);
    const window = restored.sessions.getPtr(name).?.windows.getPtr(0).?;
    try std.testing.expectEqualStrings("log-#{pid}", window.name);
}

test "restoreSession keeps a base directory that differs from the first pane" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var server: testutil.Server = undefined;
    server.init(alloc, io);
    defer server.stop();
    try server.start();
    try server.run(&.{ "new-session", "-d", "-s", "work", "-c", "/usr" });
    try server.run(&.{ "respawn-pane", "-k", "-t", "=work:0", "-c", "/tmp" });

    var snapshot = try getSessions(alloc, io, &server.transport);
    defer snapshot.deinit(alloc);
    const session = snapshot.sessions.getPtr("work").?;
    try std.testing.expectEqualStrings("/usr", session.directory.?);
    try std.testing.expectEqualStrings("/tmp", session.windows.get(0).?.panes.get(0).?.cwd);

    try server.run(&.{ "kill-session", "-t", "=work" });
    try restoreSession(alloc, io, &server.transport, "work", session);
    var restored = try getSessions(alloc, io, &server.transport);
    defer restored.deinit(alloc);
    try std.testing.expect(model.TmuxState.eql(&snapshot, &restored));
}

test "restoreSession preserves manual names and leaves automatic windows dynamic" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var server: testutil.Server = undefined;
    server.init(alloc, io);
    defer server.stop();
    try server.start();
    try server.run(&.{ "new-session", "-d", "-s", "work" });
    try server.run(&.{ "new-window", "-t", "work:1" });
    try server.run(&.{ "rename-window", "-t", "work:1", "backend" });

    var snapshot = try getSessions(alloc, io, &server.transport);
    defer snapshot.deinit(alloc);
    const session = snapshot.sessions.getPtr("work").?;
    try std.testing.expect(session.windows.get(0).?.automatic_rename);
    try std.testing.expect(!session.windows.get(1).?.automatic_rename);
    try server.run(&.{ "kill-session", "-t", "work" });
    try restoreSession(alloc, io, &server.transport, "work", session);

    var restored = try getSessions(alloc, io, &server.transport);
    defer restored.deinit(alloc);
    const windows = restored.sessions.get("work").?.windows;
    try std.testing.expect(windows.get(0).?.automatic_rename);
    try std.testing.expect(!windows.get(1).?.automatic_rename);
    try std.testing.expectEqualStrings("backend", windows.get(1).?.name);
}

test "restoreSession with no server creates only the named session" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    // Snapshot a real session first so we restore from a valid layout string.
    var server: testutil.Server = undefined;
    server.init(alloc, io);
    defer server.stop();
    try server.start();
    try server.run(&.{ "new-session", "-d", "-s", "src" });
    var snapshot = try getSessions(alloc, io, &server.transport);
    defer snapshot.deinit(alloc);

    server.stop();
    server.init(alloc, io); // Use a fresh socket while the previous server exits.
    try std.testing.expect((try getSessionSnapshot(alloc, io, &server.transport)) == null);

    try restoreSession(alloc, io, &server.transport, "src", snapshot.sessions.getPtr("src").?);

    var restored = try getSessions(alloc, io, &server.transport);
    defer restored.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), restored.sessions.count());
    try std.testing.expect(restored.sessions.contains("src"));
}
