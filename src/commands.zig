const std = @import("std");
const arg_cli = @import("cli");

pub const ParseError = arg_cli.ParseError || error{ EmptyName, BadFallback };

pub const Command = union(enum) {
    list: List,
    select: Select,
    daemon: void,
    tickets: void,
    version: void,

    pub const about = "recall — tmux session manager with Azure ticket info";
    pub const footer = "Run 'recall <command> --help' for command details.";
    pub const descriptions = .{
        .list = "list live and saved sessions",
        .select = "jump to a session (no name -> picker)",
        .daemon = "deprecated; use recall-daemon",
        .tickets = "refresh stale open Azure tickets",
        .version = "print the version",
    };
};

/// The top-level `--help` screen, generated from `Command` at comptime.
pub const usage = arg_cli.help(Command, "recall");

/// True when argv (the slice after the program name) asks for help.
pub const wantsHelp = arg_cli.helpRequested;

/// The help screen for `recall --help` / `recall <command> --help`, or null
/// when no help flag is present.
pub fn helpText(args: []const [:0]const u8) ?[]const u8 {
    return arg_cli.helpFor(Command, "recall", args);
}

pub const List = struct {
    no_color: bool = false,

    pub const about = "List live and saved sessions.";
    pub const descriptions = .{ .no_color = "disable colored output" };
};

pub const Select = struct {
    fallback: ?[]const u8 = null,
    name: ?[]const u8 = null,

    pub const positionals = .{"name"};
    pub const about = "Jump to a session; with no name, open the interactive picker.";
    pub const descriptions = .{
        .name = "session to jump to (omit to open the picker)",
        .fallback = "host-id:session to attach if the picker is cancelled",
    };
};

pub const HostSession = struct {
    host: []const u8,
    session: []const u8,
};

pub fn parse(args: []const [:0]const u8, offending: *?[]const u8) ParseError!Command {
    var parser = arg_cli.Parser.init(args);
    const command = arg_cli.parse(Command, &parser) catch |err| {
        offending.* = parser.offending;
        return err;
    };
    try validate(command, offending);
    offending.* = null;
    return command;
}

pub fn splitHostSession(spec: []const u8) ParseError!HostSession {
    const sep = std.mem.indexOfScalar(u8, spec, ':') orelse return error.BadFallback;
    if (sep == 0 or sep + 1 == spec.len) return error.BadFallback;
    return .{ .host = spec[0..sep], .session = spec[sep + 1 ..] };
}

fn validate(command: Command, offending: *?[]const u8) ParseError!void {
    switch (command) {
        .select => |select| {
            if (select.name) |name| if (name.len == 0) {
                offending.* = name;
                return error.EmptyName;
            };
            if (select.fallback) |fallback| {
                _ = splitHostSession(fallback) catch |err| {
                    offending.* = fallback;
                    return err;
                };
            }
        },
        else => {},
    }
}

test "parses list options" {
    var offending: ?[]const u8 = null;

    try std.testing.expect(!(try parse(&.{"list"}, &offending)).list.no_color);
    try std.testing.expect((try parse(&.{ "list", "--no-color" }, &offending)).list.no_color);
    try std.testing.expectError(error.UnknownFlag, parse(&.{ "list", "--nope" }, &offending));
}

test "parses select name and fallback" {
    var offending: ?[]const u8 = null;

    try std.testing.expect((try parse(&.{"select"}, &offending)).select.name == null);
    try std.testing.expectEqualStrings("work", (try parse(&.{ "select", "work" }, &offending)).select.name.?);
    try std.testing.expectEqualStrings("devbox:rop", (try parse(&.{ "select", "--fallback", "devbox:rop" }, &offending)).select.fallback.?);
    try std.testing.expectError(error.UnexpectedArgument, parse(&.{ "select", "a", "b" }, &offending));
    try std.testing.expectError(error.MissingValue, parse(&.{ "select", "--fallback" }, &offending));
}

test "rejects invalid select values with offender" {
    var offending: ?[]const u8 = null;
    try std.testing.expectError(error.EmptyName, parse(&.{ "select", "" }, &offending));
    try std.testing.expectEqualStrings("", offending.?);

    offending = null;
    try std.testing.expectError(error.BadFallback, parse(&.{ "select", "work", "--fallback", "bad" }, &offending));
    try std.testing.expectEqualStrings("bad", offending.?);
}

test "generated help covers commands and command-level detail" {
    try std.testing.expect(std.mem.indexOf(u8, usage, "recall — tmux session manager") != null);
    try std.testing.expect(std.mem.indexOf(u8, usage, "list live and saved sessions") != null);

    try std.testing.expect(helpText(&.{ "list", "--name", "x" }) == null);

    const top = helpText(&.{"--help"}).?;
    try std.testing.expect(std.mem.indexOf(u8, top, "usage: recall <command> [args]") != null);

    const select_help = helpText(&.{ "select", "--help" }).?;
    try std.testing.expect(std.mem.indexOf(u8, select_help, "usage: recall select") != null);
    try std.testing.expect(std.mem.indexOf(u8, select_help, "open the picker") != null);
}

test "splitHostSession splits on the first colon" {
    const got = try splitHostSession("devbox:rop");
    try std.testing.expectEqualStrings("devbox", got.host);
    try std.testing.expectEqualStrings("rop", got.session);

    const got2 = try splitHostSession("h:a:b");
    try std.testing.expectEqualStrings("h", got2.host);
    try std.testing.expectEqualStrings("a:b", got2.session);
}

test "splitHostSession rejects malformed specs" {
    try std.testing.expectError(error.BadFallback, splitHostSession("host:"));
    try std.testing.expectError(error.BadFallback, splitHostSession(":session"));
    try std.testing.expectError(error.BadFallback, splitHostSession("missing-separator"));
}
