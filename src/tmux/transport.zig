//! Routes a tmux subcommand to its host. `build`'s `tty` flag is for the foreground
//! `attach` only (ssh `-tt` / docker `-it`); queries pass `false`, since a remote pty
//! cooks `\n`→`\r\n` and corrupts `-F` output. Remote hosts force `LC_ALL=C.UTF-8` so
//! tmux keeps literal tabs in `-F` output (a C/POSIX locale rewrites them to `_`).
const std = @import("std");

const utf8 = "LC_ALL=C.UTF-8";
const attach_term = "TERM=xterm-256color";

/// A ready-to-spawn argv. Every element and the outer slice are owned.
pub const Cmd = struct {
    argv: []const []const u8,

    pub fn deinit(self: *Cmd, alloc: std.mem.Allocator) void {
        for (self.argv) |e| alloc.free(e);
        alloc.free(self.argv);
        self.* = undefined;
    }
};

pub const Transport = struct {
    /// Stable DB/config key.
    id: []const u8 = "local",
    /// User-facing label in list/picker output.
    alias: []const u8 = "local",
    /// Absolute path of the tmux executable on the host, or null to run `tmux` from PATH.
    tmux: ?[]const u8 = null,
    conn: Conn = .{ .local = .{} },

    pub const Conn = union(enum) {
        local: Local,
        ssh: Ssh,
        docker: Docker,
        layered: Layered,
    };

    pub const local: Transport = .{ .id = "local", .alias = "local" };

    pub const Kind = enum { local, ssh, docker, layered };

    pub fn kind(self: *const Transport) Kind {
        return switch (self.conn) {
            .local => .local,
            .ssh => .ssh,
            .docker => .docker,
            .layered => .layered,
        };
    }

    pub fn deinit(self: *Transport, alloc: std.mem.Allocator) void {
        alloc.free(self.id);
        alloc.free(self.alias);
        if (self.tmux) |path| alloc.free(path);
        switch (self.conn) {
            .local => |l| freeOpts(alloc, l.server_opts),
            .ssh => |s| {
                alloc.free(s.target);
                freeOpts(alloc, s.ssh_opts);
                freeOpts(alloc, s.server_opts);
                if (s.mux_dir) |d| alloc.free(d);
                if (s.password) |p| alloc.free(p);
            },
            .docker => |d| {
                alloc.free(d.target);
                freeOpts(alloc, d.server_opts);
            },
            .layered => |l| {
                for (l.layers) |layer| layer.deinit(alloc);
                alloc.free(l.layers);
                freeOpts(alloc, l.server_opts);
            },
        }
        self.* = undefined;
    }

    pub fn eqlRuntime(a: *const Transport, b: *const Transport) bool {
        if (!std.mem.eql(u8, a.id, b.id)) return false;
        if (!optStringEql(a.tmux, b.tmux)) return false;
        if (a.kind() != b.kind()) return false;
        return switch (a.conn) {
            .local => |al| optsEql(al.server_opts, b.conn.local.server_opts),
            .ssh => |as| std.mem.eql(u8, as.target, b.conn.ssh.target) and
                optsEql(as.ssh_opts, b.conn.ssh.ssh_opts) and
                optsEql(as.server_opts, b.conn.ssh.server_opts) and
                optStringEql(as.mux_dir, b.conn.ssh.mux_dir) and
                optStringEql(as.password, b.conn.ssh.password),
            .docker => |ad| std.mem.eql(u8, ad.target, b.conn.docker.target) and
                optsEql(ad.server_opts, b.conn.docker.server_opts),
            .layered => |al| layeredEql(al, b.conn.layered),
        };
    }

    /// argv for `tmux <tail>` on this host. `tty` requests a remote tty (attach only).
    /// Caller deinits.
    pub fn build(
        self: *const Transport,
        alloc: std.mem.Allocator,
        tail: []const []const u8,
        tty: bool,
    ) !Cmd {
        var argv = try buildTmux(alloc, self.tmux orelse "tmux", connServerOpts(self.conn), tail);
        errdefer freeArgv(alloc, argv);

        switch (self.conn) {
            .local => {},
            .ssh => |s| try wrapSshInPlace(alloc, s, &argv, tty),
            .docker => |d| try wrapDockerInPlace(alloc, d, &argv, tty),
            .layered => |l| {
                var i = l.layers.len;
                while (i > 0) {
                    i -= 1;
                    switch (l.layers[i]) {
                        .ssh => |s| try wrapSshInPlace(alloc, s, &argv, tty),
                        .docker => |d| try wrapDockerInPlace(alloc, d, &argv, tty),
                    }
                }
            },
        }
        return .{ .argv = argv };
    }
};

pub const Layer = union(enum) {
    ssh: Ssh,
    docker: Docker,

    pub fn deinit(self: Layer, alloc: std.mem.Allocator) void {
        switch (self) {
            .ssh => |s| {
                alloc.free(s.target);
                freeOpts(alloc, s.ssh_opts);
                if (s.mux_dir) |d| alloc.free(d);
                if (s.password) |p| alloc.free(p);
            },
            .docker => |d| alloc.free(d.target),
        }
    }
};

pub const Layered = struct {
    /// Ordered from the local machine toward the tmux server.
    layers: []const Layer,
    server_opts: []const []const u8 = &.{},
};

fn freeOpts(alloc: std.mem.Allocator, opts: []const []const u8) void {
    for (opts) |o| alloc.free(o);
    alloc.free(opts);
}

fn optsEql(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |av, bv| if (!std.mem.eql(u8, av, bv)) return false;
    return true;
}

fn optStringEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn layeredEql(a: Layered, b: Layered) bool {
    if (!optsEql(a.server_opts, b.server_opts)) return false;
    if (a.layers.len != b.layers.len) return false;
    for (a.layers, b.layers) |al, bl| {
        if (!layerEql(al, bl)) return false;
    }
    return true;
}

fn layerEql(a: Layer, b: Layer) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .ssh => |as| std.mem.eql(u8, as.target, b.ssh.target) and
            optsEql(as.ssh_opts, b.ssh.ssh_opts) and
            optsEql(as.server_opts, b.ssh.server_opts) and
            optStringEql(as.mux_dir, b.ssh.mux_dir) and
            optStringEql(as.password, b.ssh.password),
        .docker => |ad| std.mem.eql(u8, ad.target, b.docker.target) and
            optsEql(ad.server_opts, b.docker.server_opts),
    };
}

fn connServerOpts(conn: Transport.Conn) []const []const u8 {
    return switch (conn) {
        .local => |l| l.server_opts,
        .ssh => |s| s.server_opts,
        .docker => |d| d.server_opts,
        .layered => |l| l.server_opts,
    };
}

fn buildTmux(
    alloc: std.mem.Allocator,
    tmux: []const u8,
    server_opts: []const []const u8,
    tail: []const []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer freeArgList(alloc, &out);
    try out.ensureTotalCapacity(alloc, 1 + server_opts.len + tail.len);
    try appendDupe(alloc, &out, tmux);
    for (server_opts) |opt| try appendDupe(alloc, &out, opt);
    for (tail) |arg| try appendDupe(alloc, &out, arg);
    return out.toOwnedSlice(alloc);
}

fn wrapDockerInPlace(alloc: std.mem.Allocator, docker: Docker, argv: *[]const []const u8, tty: bool) !void {
    const next = try wrapDocker(alloc, docker, argv.*, tty);
    freeArgv(alloc, argv.*);
    argv.* = next;
}

fn wrapSshInPlace(alloc: std.mem.Allocator, ssh: Ssh, argv: *[]const []const u8, tty: bool) !void {
    const next = try wrapSsh(alloc, ssh, argv.*, tty);
    freeArgv(alloc, argv.*);
    argv.* = next;
}

fn wrapDocker(alloc: std.mem.Allocator, docker: Docker, inner: []const []const u8, tty: bool) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer freeArgList(alloc, &out);
    try out.ensureTotalCapacity(alloc, 6 + inner.len + if (tty) @as(usize, 2) else 0);

    try appendDupe(alloc, &out, "docker");
    try appendDupe(alloc, &out, "exec");
    try appendDupe(alloc, &out, if (tty) "-it" else "-i");
    try appendDupe(alloc, &out, "-e");
    try appendDupe(alloc, &out, utf8);
    if (tty) {
        try appendDupe(alloc, &out, "-e");
        try appendDupe(alloc, &out, attach_term);
    }
    try appendDupe(alloc, &out, docker.target);
    for (inner) |arg| try appendDupe(alloc, &out, arg);
    return out.toOwnedSlice(alloc);
}

fn wrapSsh(alloc: std.mem.Allocator, ssh: Ssh, inner: []const []const u8, tty: bool) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer freeArgList(alloc, &out);
    var capacity: usize = 1 + ssh.ssh_opts.len + 1 + 1 + inner.len;
    if (ssh.password != null) capacity += 3;
    if (ssh.mux_dir != null) capacity += 6;
    if (tty) capacity += 2;
    try out.ensureTotalCapacity(alloc, capacity);

    if (ssh.password) |pw| {
        try appendDupe(alloc, &out, "sshpass");
        try appendDupe(alloc, &out, "-p");
        try appendDupe(alloc, &out, pw);
    }
    try appendDupe(alloc, &out, "ssh");
    for (ssh.ssh_opts) |opt| try appendDupe(alloc, &out, opt);
    if (ssh.mux_dir) |dir| {
        try appendDupe(alloc, &out, "-o");
        try appendDupe(alloc, &out, "ControlMaster=auto");
        try appendDupe(alloc, &out, "-o");
        try appendDupe(alloc, &out, "ControlPersist=10m");
        try appendDupe(alloc, &out, "-o");
        const control_path = try std.fmt.allocPrint(alloc, "ControlPath={s}/ssh-%C", .{dir});
        errdefer alloc.free(control_path);
        try out.append(alloc, control_path);
    }
    if (tty) try appendDupe(alloc, &out, "-tt");
    try appendDupe(alloc, &out, ssh.target);
    try appendDupe(alloc, &out, utf8);
    if (tty) try appendDupe(alloc, &out, attach_term);
    for (inner) |arg| {
        const quoted = try shellQuote(alloc, arg);
        errdefer alloc.free(quoted);
        try out.append(alloc, quoted);
    }
    return out.toOwnedSlice(alloc);
}

fn appendDupe(alloc: std.mem.Allocator, out: *std.ArrayList([]const u8), value: []const u8) !void {
    const duped = try alloc.dupe(u8, value);
    errdefer alloc.free(duped);
    try out.append(alloc, duped);
}

fn freeArgv(alloc: std.mem.Allocator, argv: []const []const u8) void {
    for (argv) |arg| alloc.free(arg);
    alloc.free(argv);
}

fn freeArgList(alloc: std.mem.Allocator, list: *std.ArrayList([]const u8)) void {
    for (list.items) |arg| alloc.free(arg);
    list.deinit(alloc);
}

/// `tmux <server_opts…> <tail>`; argv kept verbatim.
pub const Local = struct {
    server_opts: []const []const u8 = &.{},
};

/// `docker exec -i|-it -e LC_ALL=C.UTF-8 [-e TERM=xterm-256color] <ctr> tmux
/// <server_opts…> <tail>`; argv kept verbatim. Foreground attaches use a portable
/// TERM so tmux does not depend on host-specific terminfo (e.g. `alacritty`) being
/// installed remotely.
pub const Docker = struct {
    target: []const u8,
    server_opts: []const []const u8 = &.{},

    fn deinit(self: Docker, alloc: std.mem.Allocator) void {
        alloc.free(self.target);
        freeOpts(alloc, self.server_opts);
    }
};

/// `ssh <ssh_opts…> [mux_opts…] [-tt] <dest> LC_ALL=C.UTF-8
/// [TERM=xterm-256color] <quoted tmux+server_opts+tail…>`. ssh client args + env
/// assignments are duped unquoted; tmux, server opts, and tail are shell-quoted so
/// the remote shell re-splits them at the same boundaries. When `mux_dir` is set we
/// emit ControlMaster opts with a `<mux_dir>/ssh-%C` socket, so the daemon's long
/// control connection becomes the reusable OpenSSH master for later attaches. The
/// path is baked literally (ssh expands only `%C`), and the caller passes `mux_dir`
/// only when that directory exists — ssh aborts (not falls back) when it can neither
/// reuse nor bind the master socket.
///
/// `password`, when set, prepends `sshpass -p <password>` so ssh can authenticate
/// non-interactively (requires `sshpass` on PATH). The password is visible to
/// other local users via the process list, so prefer key auth where possible.
pub const Ssh = struct {
    target: []const u8,
    ssh_opts: []const []const u8 = &.{},
    server_opts: []const []const u8 = &.{},
    mux_dir: ?[]const u8 = null,
    password: ?[]const u8 = null,

    fn deinit(self: Ssh, alloc: std.mem.Allocator) void {
        alloc.free(self.target);
        freeOpts(alloc, self.ssh_opts);
        freeOpts(alloc, self.server_opts);
        if (self.mux_dir) |d| alloc.free(d);
        if (self.password) |p| alloc.free(p);
    }
};

/// POSIX single-quote `s` for safe re-parsing by a shell (the `'\''` idiom for
/// embedded quotes). Caller frees.
pub fn shellQuote(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var len: usize = 2;
    for (s) |ch| {
        len += if (ch == '\'') @as(usize, 4) else 1;
    }

    const out = try alloc.alloc(u8, len);
    var i: usize = 0;
    out[i] = '\'';
    i += 1;
    for (s) |ch| {
        if (ch == '\'') {
            @memcpy(out[i..][0..4], "'\\''");
            i += 4;
        } else {
            out[i] = ch;
            i += 1;
        }
    }
    out[i] = '\'';
    return out;
}

test "local wraps tmux with server opts" {
    const alloc = std.testing.allocator;
    const t: Transport = .{ .conn = .{ .local = .{ .server_opts = &.{ "-L", "recall-test" } } } };
    var cmd = try t.build(alloc, &.{ "list-sessions", "-F", "#{session_name}" }, false);
    defer cmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "tmux", "-L", "recall-test", "list-sessions", "-F", "#{session_name}" }),
        cmd.argv,
    );
}

test "eqlRuntime ignores alias but compares runtime fields" {
    const opts_a = [_][]const u8{ "-L", "a" };
    const opts_b = [_][]const u8{ "-L", "b" };
    const a: Transport = .{ .id = "host", .alias = "one", .conn = .{ .local = .{ .server_opts = &opts_a } } };
    const alias_changed: Transport = .{ .id = "host", .alias = "two", .conn = .{ .local = .{ .server_opts = &opts_a } } };
    const runtime_changed: Transport = .{ .id = "host", .alias = "one", .conn = .{ .local = .{ .server_opts = &opts_b } } };
    const tmux_changed: Transport = .{
        .id = "host",
        .alias = "one",
        .tmux = "/opt/tmux/bin/tmux",
        .conn = .{ .local = .{ .server_opts = &opts_a } },
    };

    try std.testing.expect(a.eqlRuntime(&alias_changed));
    try std.testing.expect(!a.eqlRuntime(&runtime_changed));
    try std.testing.expect(!a.eqlRuntime(&tmux_changed));
}

test "a configured tmux path replaces tmux for local and remote hosts" {
    const alloc = std.testing.allocator;
    const local: Transport = .{ .tmux = "/opt/tmux/bin/tmux", .conn = .{ .local = .{} } };
    var local_cmd = try local.build(alloc, &.{"list-sessions"}, false);
    defer local_cmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "/opt/tmux/bin/tmux", "list-sessions" }),
        local_cmd.argv,
    );

    const ssh: Transport = .{ .tmux = "/opt/tmux/bin/tmux", .conn = .{ .ssh = .{ .target = "h" } } };
    var ssh_cmd = try ssh.build(alloc, &.{"list-sessions"}, false);
    defer ssh_cmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "ssh", "h", "LC_ALL=C.UTF-8", "'/opt/tmux/bin/tmux'", "'list-sessions'" }),
        ssh_cmd.argv,
    );
}

test "eqlRuntime compares layered transport order and targets" {
    const ssh_a = Layer{ .ssh = .{ .target = "h" } };
    const docker_a = Layer{ .docker = .{ .target = "ctr" } };
    const docker_b = Layer{ .docker = .{ .target = "other" } };

    const layers = [_]Layer{ ssh_a, docker_a };
    const alias_changed_layers = [_]Layer{ ssh_a, docker_a };
    const target_changed_layers = [_]Layer{ ssh_a, docker_b };
    const order_changed_layers = [_]Layer{ docker_a, ssh_a };

    const a: Transport = .{ .id = "host", .alias = "one", .conn = .{ .layered = .{ .layers = &layers } } };
    const alias_changed: Transport = .{ .id = "host", .alias = "two", .conn = .{ .layered = .{ .layers = &alias_changed_layers } } };
    const target_changed: Transport = .{ .id = "host", .alias = "one", .conn = .{ .layered = .{ .layers = &target_changed_layers } } };
    const order_changed: Transport = .{ .id = "host", .alias = "one", .conn = .{ .layered = .{ .layers = &order_changed_layers } } };

    try std.testing.expect(a.eqlRuntime(&alias_changed));
    try std.testing.expect(!a.eqlRuntime(&target_changed));
    try std.testing.expect(!a.eqlRuntime(&order_changed));
}

test "docker wraps tmux in docker exec with a UTF-8 locale" {
    const alloc = std.testing.allocator;
    const t: Transport = .{ .id = "build", .alias = "build", .conn = .{ .docker = .{ .target = "build-ctr" } } };
    var cmd = try t.build(alloc, &.{ "has-session", "-t", "x" }, false);
    defer cmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "docker", "exec", "-i", "-e", "LC_ALL=C.UTF-8", "build-ctr", "tmux", "has-session", "-t", "x" }),
        cmd.argv,
    );
}

test "ssh shell-quotes every tmux arg, no tty for queries" {
    const alloc = std.testing.allocator;
    const t: Transport = .{ .id = "devbox", .alias = "devbox", .conn = .{ .ssh = .{ .target = "me@devbox" } } };
    var cmd = try t.build(alloc, &.{ "has-session", "-t", "work" }, false);
    defer cmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "ssh", "me@devbox", "LC_ALL=C.UTF-8", "'tmux'", "'has-session'", "'-t'", "'work'" }),
        cmd.argv,
    );
}

test "ssh threads ssh_opts before the destination" {
    const alloc = std.testing.allocator;
    const t: Transport = .{ .conn = .{ .ssh = .{ .target = "root@127.0.0.1", .ssh_opts = &.{ "-p", "2222", "-i", "key" } } } };
    var cmd = try t.build(alloc, &.{"kill-server"}, false);
    defer cmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "ssh", "-p", "2222", "-i", "key", "root@127.0.0.1", "LC_ALL=C.UTF-8", "'tmux'", "'kill-server'" }),
        cmd.argv,
    );
}

test "ssh password auth wraps the command with sshpass" {
    const alloc = std.testing.allocator;
    const t: Transport = .{ .conn = .{ .ssh = .{ .target = "me@devbox", .password = "s3cret" } } };
    var cmd = try t.build(alloc, &.{"kill-server"}, false);
    defer cmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "sshpass", "-p", "s3cret", "ssh", "me@devbox", "LC_ALL=C.UTF-8", "'tmux'", "'kill-server'" }),
        cmd.argv,
    );
}

test "tty adds a remote tty per kind" {
    const alloc = std.testing.allocator;
    const st: Transport = .{ .conn = .{ .ssh = .{ .target = "h", .ssh_opts = &.{"-p"} } } };
    var ssh_cmd = try st.build(alloc, &.{"attach-session"}, true);
    defer ssh_cmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "ssh", "-p", "-tt", "h", "LC_ALL=C.UTF-8", "TERM=xterm-256color", "'tmux'", "'attach-session'" }),
        ssh_cmd.argv,
    );

    const dt: Transport = .{ .conn = .{ .docker = .{ .target = "ctr" } } };
    var docker_cmd = try dt.build(alloc, &.{"attach-session"}, true);
    defer docker_cmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "docker", "exec", "-it", "-e", "LC_ALL=C.UTF-8", "-e", "TERM=xterm-256color", "ctr", "tmux", "attach-session" }),
        docker_cmd.argv,
    );
}

// Server opts (e.g. `-L socket`) target a specific tmux server; they go right
// after `tmux`, before the subcommand — for every transport kind, so tests can
// drive an isolated server over ssh/docker just as over local.
test "server opts are inserted right after tmux for ssh and docker" {
    const alloc = std.testing.allocator;
    const opts = [_][]const u8{ "-L", "alt" };

    const dt: Transport = .{ .conn = .{ .docker = .{ .target = "ctr", .server_opts = &opts } } };
    var dcmd = try dt.build(alloc, &.{ "has-session", "-t", "x" }, false);
    defer dcmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "docker", "exec", "-i", "-e", "LC_ALL=C.UTF-8", "ctr", "tmux", "-L", "alt", "has-session", "-t", "x" }),
        dcmd.argv,
    );

    const st: Transport = .{ .conn = .{ .ssh = .{ .target = "h", .server_opts = &opts } } };
    var scmd = try st.build(alloc, &.{"kill-server"}, false);
    defer scmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "ssh", "h", "LC_ALL=C.UTF-8", "'tmux'", "'-L'", "'alt'", "'kill-server'" }),
        scmd.argv,
    );
}

test "layered transport builds docker over ssh" {
    const alloc = std.testing.allocator;
    const layers = [_]Layer{
        .{ .ssh = .{ .target = "h" } },
        .{ .docker = .{ .target = "ctr" } },
    };
    const t: Transport = .{ .conn = .{ .layered = .{ .layers = &layers, .server_opts = &.{ "-L", "nest" } } } };
    var cmd = try t.build(alloc, &.{ "has-session", "-t", "x" }, false);
    defer cmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "ssh", "h", "LC_ALL=C.UTF-8", "'docker'", "'exec'", "'-i'", "'-e'", "'LC_ALL=C.UTF-8'", "'ctr'", "'tmux'", "'-L'", "'nest'", "'has-session'", "'-t'", "'x'" }),
        cmd.argv,
    );
}

test "layered transport builds ssh over docker" {
    const alloc = std.testing.allocator;
    const layers = [_]Layer{
        .{ .docker = .{ .target = "ctr" } },
        .{ .ssh = .{ .target = "h" } },
    };
    const t: Transport = .{ .conn = .{ .layered = .{ .layers = &layers, .server_opts = &.{ "-L", "nest" } } } };
    var cmd = try t.build(alloc, &.{ "has-session", "-t", "x" }, false);
    defer cmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "docker", "exec", "-i", "-e", "LC_ALL=C.UTF-8", "ctr", "ssh", "h", "LC_ALL=C.UTF-8", "'tmux'", "'-L'", "'nest'", "'has-session'", "'-t'", "'x'" }),
        cmd.argv,
    );
}

test "layered transport can carry tty through every remote layer" {
    const alloc = std.testing.allocator;
    const layers = [_]Layer{
        .{ .docker = .{ .target = "ctr" } },
        .{ .ssh = .{ .target = "h" } },
    };
    const t: Transport = .{ .conn = .{ .layered = .{ .layers = &layers } } };
    var cmd = try t.build(alloc, &.{"attach-session"}, true);
    defer cmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "docker", "exec", "-it", "-e", "LC_ALL=C.UTF-8", "-e", "TERM=xterm-256color", "ctr", "ssh", "-tt", "h", "LC_ALL=C.UTF-8", "TERM=xterm-256color", "'tmux'", "'attach-session'" }),
        cmd.argv,
    );
}

// `mux_dir` (set only when that directory exists) turns on OpenSSH connection
// reuse; the socket path is baked literally so ssh expands just `%C`, never an env
// var that could be unset and abort the connection.
test "ssh bakes the mux ControlPath under mux_dir" {
    const alloc = std.testing.allocator;
    const t: Transport = .{ .conn = .{ .ssh = .{ .target = "h", .mux_dir = "/run/user/1000/recall" } } };
    var cmd = try t.build(alloc, &.{"kill-server"}, false);
    defer cmd.deinit(alloc);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "ssh", "-o", "ControlMaster=auto", "-o", "ControlPersist=10m", "-o", "ControlPath=/run/user/1000/recall/ssh-%C", "h", "LC_ALL=C.UTF-8", "'tmux'", "'kill-server'" }),
        cmd.argv,
    );
}

// The send-keys cwd payload is single-quoted for the pane shell; over ssh it gets
// a second shell layer, so the whole payload is re-quoted as one element.
test "ssh re-quotes a send-keys payload containing quotes" {
    const alloc = std.testing.allocator;
    const t: Transport = .{ .conn = .{ .ssh = .{ .target = "h" } } };
    const payload = " cd '/it'\\''s here'; clear";
    var cmd = try t.build(alloc, &.{ "send-keys", "-t", "s:0.0", payload, "C-m" }, false);
    defer cmd.deinit(alloc);
    const want = try shellQuote(alloc, payload);
    defer alloc.free(want);
    try std.testing.expectEqualStrings(want, cmd.argv[cmd.argv.len - 2]);
}

test "shellQuote wraps and escapes embedded quotes" {
    const alloc = std.testing.allocator;
    const tricky = try shellQuote(alloc, "it's");
    defer alloc.free(tricky);
    try std.testing.expectEqualStrings("'it'\\''s'", tricky);
}
