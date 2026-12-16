const std = @import("std");
const proc = @import("../common/proc.zig");
const log = std.log;
const Config = @import("../config/ado.zig").Config;
const model = @import("model.zig");
const Task = model.Task;

pub fn getPat(alloc: std.mem.Allocator, io: std.Io, cfg: Config) ![]u8 {
    var res = try proc.capture(alloc, io, cfg.pat_command);
    defer res.deinit(alloc);

    if (res.exit_code != 0) {
        log.warn("ado: PAT command failed (term={any}): {s}", .{ res.term, std.mem.trimEnd(u8, res.stderr, "\r\n") });
        return error.PatFetchFailed;
    }

    const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
    if (trimmed.len == 0) return error.PatFetchEmpty;
    return alloc.dupe(u8, trimmed);
}

fn basicAuthHeader(alloc: std.mem.Allocator, pat: []const u8) ![]u8 {
    // Same as Python's HTTPBasicAuth("", pat): base64 of ":PAT".
    const raw = try std.fmt.allocPrint(alloc, ":{s}", .{pat});
    defer alloc.free(raw);

    const enc = std.base64.standard.Encoder;
    const b64 = try alloc.alloc(u8, enc.calcSize(raw.len));
    defer alloc.free(b64);
    _ = enc.encode(b64, raw);

    return std.fmt.allocPrint(alloc, "Basic {s}", .{b64});
}

/// Parse an Azure work-item JSON payload into a Task. `now` is stamped as the
/// local fetch time. Strings are duplicated into `alloc` (free via Task.deinit).
pub fn parseWorkItem(alloc: std.mem.Allocator, bytes: []const u8, now: i64) !Task {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const WorkItem = struct {
        id: i64,
        fields: struct {
            @"System.Title": []const u8,
            @"System.State": []const u8,
            @"System.IterationPath": []const u8,
            @"System.TeamProject": []const u8,
            @"System.ChangedDate": []const u8,
        },
        _links: struct { html: struct { href: []const u8 } },
    };

    const wi = try std.json.parseFromSliceLeaky(WorkItem, arena.allocator(), bytes, .{ .ignore_unknown_fields = true });
    if (wi.id <= 0) return error.BadWorkItem;

    const title = try alloc.dupe(u8, wi.fields.@"System.Title");
    errdefer alloc.free(title);
    const iteration_path = try alloc.dupe(u8, wi.fields.@"System.IterationPath");
    errdefer alloc.free(iteration_path);
    const project = try alloc.dupe(u8, wi.fields.@"System.TeamProject");
    errdefer alloc.free(project);
    const url = try alloc.dupe(u8, wi._links.html.href);
    errdefer alloc.free(url);
    const azure_updated_at = try alloc.dupe(u8, wi.fields.@"System.ChangedDate");
    errdefer alloc.free(azure_updated_at);

    return .{
        .id = @intCast(wi.id),
        .title = title,
        .state = model.TaskState.fromAzureString(wi.fields.@"System.State"),
        .iteration_path = iteration_path,
        .project = project,
        .url = url,
        .azure_updated_at = azure_updated_at,
        .local_updated_at = now,
    };
}

pub fn fetchTask(alloc: std.mem.Allocator, io: std.Io, cfg: Config, task_id: u64) !Task {
    const pat = try getPat(alloc, io, cfg);
    defer alloc.free(pat);

    const auth = try basicAuthHeader(alloc, pat);
    defer alloc.free(auth);

    const url = try std.fmt.allocPrint(alloc, "https://dev.azure.com/{s}/_apis/wit/workitems/{d}?api-version=7.0", .{ cfg.org, task_id });
    defer alloc.free(url);

    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();

    var body = std.Io.Writer.Allocating.init(alloc);
    defer body.deinit();

    const resp = try client.fetch(.{
        .location = .{ .url = url },
        .headers = .{ .user_agent = .{ .override = "recall/0.1" } },
        .extra_headers = &.{
            .{ .name = "authorization", .value = auth },
            .{ .name = "accept", .value = "application/json" },
        },
        .response_writer = &body.writer,
    });

    if (resp.status.class() != .success) {
        log.warn("ado: fetch task {d} failed HTTP {d}: {s}", .{
            task_id,
            @backingInt(resp.status),
            std.mem.trimEnd(u8, body.written(), "\r\n"),
        });
        return error.AzureHttpError;
    }

    return parseWorkItem(alloc, body.written(), std.Io.Timestamp.now(io, .real).toSeconds());
}

test "parseWorkItem maps fields and state" {
    const alloc = std.testing.allocator;
    const json =
        \\{"id":1959736,"fields":{
        \\  "System.Title":"Fix the widget",
        \\  "System.State":"Closed",
        \\  "System.IterationPath":"Proj\\Sprint 5",
        \\  "System.TeamProject":"Proj",
        \\  "System.ChangedDate":"2026-01-23T10:00:00Z"},
        \\ "_links":{"html":{"href":"https://dev.azure.com/org/_workitems/edit/1959736"}},
        \\ "unexpected":"ignored"}
    ;
    var task = try parseWorkItem(alloc, json, 1700);
    defer task.deinit(alloc);

    try std.testing.expectEqual(@as(u64, 1959736), task.id);
    try std.testing.expectEqualStrings("Fix the widget", task.title);
    try std.testing.expect(task.state == .closed);
    try std.testing.expectEqualStrings("https://dev.azure.com/org/_workitems/edit/1959736", task.url);
    try std.testing.expectEqual(@as(i64, 1700), task.local_updated_at);
}

test "parseWorkItem rejects invalid ids" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.BadWorkItem, parseWorkItem(alloc,
        \\{"id":0,"fields":{
        \\  "System.Title":"Bad",
        \\  "System.State":"Closed",
        \\  "System.IterationPath":"Proj",
        \\  "System.TeamProject":"Proj",
        \\  "System.ChangedDate":"2026-01-23T10:00:00Z"},
        \\ "_links":{"html":{"href":"https://dev.azure.com/org/_workitems/edit/0"}}}
    , 1700));
}

test "getPat runs configured command and trims output" {
    const alloc = std.testing.allocator;
    const cfg: Config = .{
        .org = "org",
        .ticket_ttl_s = 900,
        .pat_command = &.{ "printf", " token\n" },
    };

    const pat = try getPat(alloc, std.testing.io, cfg);
    defer alloc.free(pat);
    try std.testing.expectEqualStrings("token", pat);
}
