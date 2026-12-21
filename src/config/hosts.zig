//! Loads the host set from `~/.config/recall/hosts.json`. When the file is
//! absent we fall back to a single local host, so a single-machine setup needs
//! no config.
//!
//! Example:
//!   [
//!     { "id": "local",  "kind": "local" },
//!     { "id": "devbox", "alias": "work", "kind": "ssh", "target": "me@devbox", "ssh_opts": ["-p", "2222"] },
//!     { "id": "build",  "kind": "docker", "target": "build-ctr" },
//!     { "id": "ctr-on-devbox", "layers": [
//!       { "kind": "ssh", "target": "me@devbox" },
//!       { "kind": "docker", "target": "build-ctr" }
//!     ] }
//!   ]
//! `server_opts` (array of strings, tmux server flags such as `-L sock`) is
//! optional for every kind; `ssh_opts` is optional and only used for `ssh`.
//! `tmux` (absolute path on the host) is optional for every kind; without it the
//! host runs `tmux` from PATH.
//! `ssh` hosts may also set `password` to authenticate via `sshpass` (which must
//! be on PATH) instead of keys.
const std = @import("std");
const transport = @import("../tmux/transport.zig");
const Transport = transport.Transport;

/// Owns the parsed transports; their strings are duped from the config and freed
/// in `deinit`.
pub const Hosts = struct {
    alloc: std.mem.Allocator,
    map: std.StringHashMap(Transport),

    pub fn deinit(self: *Hosts) void {
        var it = self.map.valueIterator();
        while (it.next()) |t| t.deinit(self.alloc);
        self.map.deinit();
        self.* = undefined;
    }

    pub fn count(self: *const Hosts) usize {
        return self.map.count();
    }

    pub fn get(self: *const Hosts, id: []const u8) ?*const Transport {
        return self.map.getPtr(id);
    }

    pub fn toBorrowedSlice(self: *const Hosts, alloc: std.mem.Allocator) ![]Transport {
        var out = try alloc.alloc(Transport, self.map.count());
        var i: usize = 0;
        var it = self.map.valueIterator();
        while (it.next()) |t| {
            out[i] = t.*;
            i += 1;
        }
        return out;
    }
};

/// The JSON shape of one host entry.
const Spec = struct {
    id: ?[]const u8 = null,
    alias: ?[]const u8 = null,
    kind: ?[]const u8 = null,
    target: []const u8 = "",
    tmux: ?[]const u8 = null,
    server_opts: []const []const u8 = &.{},
    ssh_opts: []const []const u8 = &.{},
    password: ?[]const u8 = null,
    layers: ?[]const LayerSpec = null,
};

const LayerSpec = struct {
    kind: []const u8,
    target: []const u8 = "",
    ssh_opts: []const []const u8 = &.{},
    password: ?[]const u8 = null,
};

pub const LoadError = error{
    UnknownHostKind,
    MissingId,
    MissingAlias,
    DuplicateId,
    MissingTransport,
    MixedTransportConfig,
    RelativeTmuxPath,
} ||
    std.json.ParseError(std.json.Scanner) ||
    std.Io.Dir.ReadFileAllocError ||
    std.mem.Allocator.Error;

/// Load the host set from `config_path`. Absent file → one local host; a present
/// but invalid file is an error rather than a silent wrong host set. `mux_dir` (the
/// existing ssh-control-socket directory, or null) is stamped onto every ssh host.
pub fn load(alloc: std.mem.Allocator, io: std.Io, config_path: []const u8, mux_dir: ?[]const u8) LoadError!Hosts {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, config_path, alloc, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return singleLocal(alloc, mux_dir),
        else => return err,
    };
    defer alloc.free(bytes);
    return parse(alloc, bytes, mux_dir);
}

/// Parse the JSON document into transports owned by `alloc`. The transient parse
/// arena is freed here; only the duped transports outlive it.
fn parse(alloc: std.mem.Allocator, bytes: []const u8, mux_dir: ?[]const u8) LoadError!Hosts {
    const parsed = try std.json.parseFromSlice([]Spec, alloc, bytes, .{});
    defer parsed.deinit();
    const specs = parsed.value;

    var map = std.StringHashMap(Transport).init(alloc);
    errdefer {
        var it = map.valueIterator();
        while (it.next()) |t| t.deinit(alloc);
        map.deinit();
    }
    for (specs) |spec| {
        var t = try transportFromSpec(alloc, spec, mux_dir);
        const gop = map.getOrPut(t.id) catch |err| {
            t.deinit(alloc);
            return err;
        };
        if (gop.found_existing) {
            t.deinit(alloc);
            return error.DuplicateId;
        }
        gop.value_ptr.* = t;
    }
    return .{ .alloc = alloc, .map = map };
}

fn singleLocal(alloc: std.mem.Allocator, mux_dir: ?[]const u8) LoadError!Hosts {
    var map = std.StringHashMap(Transport).init(alloc);
    errdefer map.deinit();
    var t = try transportFromSpec(alloc, .{ .id = "local", .kind = "local" }, mux_dir);
    errdefer t.deinit(alloc);
    try map.put(t.id, t);
    return .{ .alloc = alloc, .map = map };
}

fn transportFromSpec(alloc: std.mem.Allocator, spec: Spec, mux_dir: ?[]const u8) LoadError!Transport {
    const id_src = spec.id orelse return error.MissingId;
    if (id_src.len == 0) return error.MissingId;
    const alias_src = spec.alias orelse id_src;
    if (alias_src.len == 0) return error.MissingAlias;

    const id = try alloc.dupe(u8, id_src);
    errdefer alloc.free(id);
    const alias = try alloc.dupe(u8, alias_src);
    errdefer alloc.free(alias);

    // A remote shell receives the path quoted, so `~` would not expand, and a relative
    // path would depend on the working directory.
    const tmux = if (spec.tmux) |path| blk: {
        if (!std.fs.path.isAbsolutePosix(path)) return error.RelativeTmuxPath;
        break :blk try alloc.dupe(u8, path);
    } else null;
    errdefer if (tmux) |path| alloc.free(path);

    const server_opts = try dupeOpts(alloc, spec.server_opts);
    errdefer freeOpts(alloc, server_opts);

    if (spec.layers) |layers| {
        if (spec.kind != null) return error.MixedTransportConfig;
        if (layers.len == 0) return error.MissingTransport;
        const parsed_layers = try layersFromSpec(alloc, layers, mux_dir);
        errdefer {
            for (parsed_layers) |layer| layer.deinit(alloc);
            alloc.free(parsed_layers);
        }
        return .{ .id = id, .alias = alias, .tmux = tmux, .conn = .{ .layered = .{ .layers = parsed_layers, .server_opts = server_opts } } };
    }

    const kind = spec.kind orelse return error.MissingTransport;
    if (std.mem.eql(u8, kind, "local")) {
        return .{ .id = id, .alias = alias, .tmux = tmux, .conn = .{ .local = .{ .server_opts = server_opts } } };
    } else if (std.mem.eql(u8, kind, "ssh")) {
        var ssh = try sshFromSpec(alloc, .{
            .kind = "ssh",
            .target = spec.target,
            .ssh_opts = spec.ssh_opts,
            .password = spec.password,
        }, mux_dir);
        errdefer ssh.deinit(alloc);
        ssh.server_opts = server_opts;
        return .{ .id = id, .alias = alias, .tmux = tmux, .conn = .{ .ssh = ssh } };
    } else if (std.mem.eql(u8, kind, "docker")) {
        const target = try alloc.dupe(u8, spec.target);
        errdefer alloc.free(target);
        return .{ .id = id, .alias = alias, .tmux = tmux, .conn = .{ .docker = .{ .target = target, .server_opts = server_opts } } };
    }
    return error.UnknownHostKind;
}

fn layersFromSpec(alloc: std.mem.Allocator, specs: []const LayerSpec, mux_dir: ?[]const u8) LoadError![]const transport.Layer {
    const layers = try alloc.alloc(transport.Layer, specs.len);
    var n: usize = 0;
    errdefer {
        for (layers[0..n]) |layer| layer.deinit(alloc);
        alloc.free(layers);
    }

    for (specs, 0..) |spec, i| {
        const layer_mux_dir = if (i == 0 and std.mem.eql(u8, spec.kind, "ssh")) mux_dir else null;
        layers[n] = try layerFromSpec(alloc, spec, layer_mux_dir);
        n += 1;
    }
    return layers;
}

fn layerFromSpec(alloc: std.mem.Allocator, spec: LayerSpec, mux_dir: ?[]const u8) LoadError!transport.Layer {
    if (std.mem.eql(u8, spec.kind, "ssh")) {
        return .{ .ssh = try sshFromSpec(alloc, spec, mux_dir) };
    }
    if (std.mem.eql(u8, spec.kind, "docker")) {
        const target = try alloc.dupe(u8, spec.target);
        errdefer alloc.free(target);
        return .{ .docker = .{ .target = target } };
    }
    return error.UnknownHostKind;
}

fn sshFromSpec(alloc: std.mem.Allocator, spec: LayerSpec, mux_dir: ?[]const u8) !transport.Ssh {
    const target = try alloc.dupe(u8, spec.target);
    errdefer alloc.free(target);
    const ssh_opts = try dupeOpts(alloc, spec.ssh_opts);
    errdefer freeOpts(alloc, ssh_opts);
    const mux = if (mux_dir) |d| try alloc.dupe(u8, d) else null;
    errdefer if (mux) |m| alloc.free(m);
    const password = if (spec.password) |p| try alloc.dupe(u8, p) else null;
    errdefer if (password) |p| alloc.free(p);
    return .{ .target = target, .ssh_opts = ssh_opts, .mux_dir = mux, .password = password };
}

fn dupeOpts(alloc: std.mem.Allocator, opts: []const []const u8) ![]const []const u8 {
    const out = try alloc.alloc([]const u8, opts.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |o| alloc.free(o);
        alloc.free(out);
    }
    for (opts) |o| {
        out[n] = try alloc.dupe(u8, o);
        n += 1;
    }
    return out;
}

fn freeOpts(alloc: std.mem.Allocator, opts: []const []const u8) void {
    for (opts) |o| alloc.free(o);
    alloc.free(opts);
}

test "empty config yields zero hosts" {
    const alloc = std.testing.allocator;
    var hosts: Hosts = try parse(alloc, "[]", null);
    defer hosts.deinit();
    try std.testing.expectEqual(@as(usize, 0), hosts.count());
}

test "parses local, ssh and docker hosts" {
    const alloc = std.testing.allocator;
    const json =
        \\[
        \\  { "id": "local",  "kind": "local", "server_opts": ["-L", "work"] },
        \\  { "id": "devbox", "alias": "work box", "kind": "ssh", "target": "me@devbox" },
        \\  { "id": "build",  "kind": "docker", "target": "build-ctr", "server_opts": ["-L", "ci"] }
        \\]
    ;
    var hosts = try parse(alloc, json, null);
    defer hosts.deinit();
    try std.testing.expectEqual(@as(usize, 3), hosts.count());

    const local = hosts.get("local") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(.local, local.kind());
    try std.testing.expectEqualStrings("local", local.id);
    try std.testing.expectEqualStrings("local", local.alias);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "-L", "work" }), local.conn.local.server_opts);

    const devbox = hosts.get("devbox") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(.ssh, devbox.kind());
    try std.testing.expectEqualStrings("devbox", devbox.id);
    try std.testing.expectEqualStrings("work box", devbox.alias);
    try std.testing.expectEqualStrings("me@devbox", devbox.conn.ssh.target);

    const build = hosts.get("build") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(.docker, build.kind());
    try std.testing.expectEqualStrings("build-ctr", build.conn.docker.target);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "-L", "ci" }), build.conn.docker.server_opts);
}

test "parses layered docker over ssh host" {
    const alloc = std.testing.allocator;
    var hosts = try parse(alloc,
        \\[
        \\  {
        \\    "id": "ctr-on-devbox",
        \\    "alias": "build",
        \\    "layers": [
        \\      { "kind": "ssh", "target": "me@devbox", "ssh_opts": ["-p", "2222"] },
        \\      { "kind": "docker", "target": "build-ctr" }
        \\    ],
        \\    "server_opts": ["-L", "recall"]
        \\  }
        \\]
    , "/run/user/1000/recall");
    defer hosts.deinit();

    const host = hosts.get("ctr-on-devbox") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(.layered, host.kind());
    try std.testing.expectEqualStrings("build", host.alias);

    var cmd = try host.build(alloc, &.{"list-sessions"}, false);
    defer cmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "ssh", "-p", "2222", "-o", "ControlMaster=auto", "-o", "ControlPersist=10m", "-o", "ControlPath=/run/user/1000/recall/ssh-%C", "me@devbox", "LC_ALL=C.UTF-8", "'docker'", "'exec'", "'-i'", "'-e'", "'LC_ALL=C.UTF-8'", "'build-ctr'", "'tmux'", "'-L'", "'recall'", "'list-sessions'" }),
        cmd.argv,
    );
}

test "parses layered ssh over docker without local ssh mux for inner ssh" {
    const alloc = std.testing.allocator;
    var hosts = try parse(alloc,
        \\[
        \\  {
        \\    "id": "devbox-from-ctr",
        \\    "layers": [
        \\      { "kind": "docker", "target": "jump-ctr" },
        \\      { "kind": "ssh", "target": "me@devbox" }
        \\    ]
        \\  }
        \\]
    , "/run/user/1000/recall");
    defer hosts.deinit();

    const host = hosts.get("devbox-from-ctr") orelse return error.TestUnexpectedResult;
    var cmd = try host.build(alloc, &.{"kill-server"}, false);
    defer cmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "docker", "exec", "-i", "-e", "LC_ALL=C.UTF-8", "jump-ctr", "ssh", "me@devbox", "LC_ALL=C.UTF-8", "'tmux'", "'kill-server'" }),
        cmd.argv,
    );
}

test "layered hosts must not mix flat kind and layers" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.MixedTransportConfig, parse(alloc,
        \\[ { "id": "bad", "kind": "ssh", "target": "h", "layers": [{ "kind": "docker", "target": "ctr" }] } ]
    , null));
    try std.testing.expectError(error.MissingTransport, parse(alloc,
        \\[ { "id": "bad", "layers": [] } ]
    , null));
}

test "a host can name its tmux executable by absolute path" {
    const alloc = std.testing.allocator;
    var hosts = try parse(alloc,
        \\[ { "id": "devbox", "kind": "ssh", "target": "me@devbox", "tmux": "/opt/tmux/bin/tmux" } ]
    , null);
    defer hosts.deinit();
    const devbox = hosts.get("devbox") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("/opt/tmux/bin/tmux", devbox.tmux.?);

    for ([_][]const u8{ "tmux", "~/bin/tmux", "" }) |path| {
        const json = try std.fmt.allocPrint(alloc,
            \\[ {{ "id": "local", "kind": "local", "tmux": "{s}" }} ]
        , .{path});
        defer alloc.free(json);
        try std.testing.expectError(error.RelativeTmuxPath, parse(alloc, json, null));
    }
}

test "host entries reject unknown fields and require an ID" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.UnknownField, parse(alloc,
        \\[ { "unknown": "box", "kind": "local" } ]
    , null));
    try std.testing.expectError(error.MissingId, parse(alloc,
        \\[ { "alias": "friendly", "kind": "local" } ]
    , null));
}

test "duplicate ids are rejected" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.DuplicateId, parse(alloc,
        \\[
        \\  { "id": "box", "kind": "local" },
        \\  { "id": "box", "alias": "other", "kind": "local" }
        \\]
    , null));
}

// The loader threads the resolved mux dir down to each ssh host, so a configured
// ssh transport builds with the baked ControlPath.
test "parses ssh_opts and stamps the mux dir on an ssh host" {
    const alloc = std.testing.allocator;
    var hosts = try parse(alloc,
        \\[ { "id": "box", "kind": "ssh", "target": "root@127.0.0.1",
        \\    "ssh_opts": ["-p", "2222", "-i", "/k/id"] } ]
    , "/run/user/1000/recall");
    defer hosts.deinit();
    try std.testing.expectEqual(@as(usize, 1), hosts.count());
    const box = hosts.get("box") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(.ssh, box.kind());

    var cmd = try box.build(alloc, &.{"kill-server"}, false);
    defer cmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "ssh", "-p", "2222", "-i", "/k/id", "-o", "ControlMaster=auto", "-o", "ControlPersist=10m", "-o", "ControlPath=/run/user/1000/recall/ssh-%C", "root@127.0.0.1", "LC_ALL=C.UTF-8", "'tmux'", "'kill-server'" }),
        cmd.argv,
    );
}

test "an ssh host with a password authenticates via sshpass" {
    const alloc = std.testing.allocator;
    var hosts = try parse(alloc,
        \\[ { "id": "box", "kind": "ssh", "target": "me@box", "password": "pw" } ]
    , null);
    defer hosts.deinit();
    const box = hosts.get("box") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("pw", box.conn.ssh.password.?);

    var cmd = try box.build(alloc, &.{"kill-server"}, false);
    defer cmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "sshpass", "-p", "pw", "ssh", "me@box", "LC_ALL=C.UTF-8", "'tmux'", "'kill-server'" }),
        cmd.argv,
    );
}

test "load with an absent config yields one local host" {
    const alloc = std.testing.allocator;
    var hosts = try load(alloc, std.testing.io, "/nonexistent/recall/does-not-exist.json", null);
    defer hosts.deinit();
    try std.testing.expectEqual(@as(usize, 1), hosts.count());
    const local = hosts.get("local") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("local", local.id);
    try std.testing.expectEqualStrings("local", local.alias);
}

test "unknown kind is rejected" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.UnknownHostKind, parse(alloc,
        \\[ { "id": "x", "kind": "telepathy" } ]
    , null));
}
