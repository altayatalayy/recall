const std = @import("std");

pub const TaskState = enum {
    inprogress,
    closed,
    underverification,
    other,

    pub fn fromAzureString(s: []const u8) TaskState {
        if (std.ascii.eqlIgnoreCase(s, "closed")) return .closed;
        if (std.ascii.eqlIgnoreCase(s, "in progress")) return .inprogress;
        if (std.ascii.eqlIgnoreCase(s, "inprogress")) return .inprogress;
        if (std.ascii.eqlIgnoreCase(s, "under verification")) return .underverification;
        if (std.ascii.eqlIgnoreCase(s, "underverification")) return .underverification;
        return .other;
    }

    pub fn fromDbString(s: []const u8) TaskState {
        if (std.ascii.eqlIgnoreCase(s, "closed")) return .closed;
        if (std.ascii.eqlIgnoreCase(s, "inprogress")) return .inprogress;
        if (std.ascii.eqlIgnoreCase(s, "underverification")) return .underverification;
        return .other;
    }

    pub fn dbString(self: TaskState) []const u8 {
        return switch (self) {
            .inprogress => "inprogress",
            .closed => "closed",
            .underverification => "underverification",
            .other => "other",
        };
    }
};

pub const Task = struct {
    id: u64,
    title: []u8,
    state: TaskState,
    iteration_path: []u8,
    project: []u8,
    url: []u8,
    azure_updated_at: []u8,
    local_updated_at: i64,

    pub fn deinit(self: *Task, alloc: std.mem.Allocator) void {
        alloc.free(self.title);
        alloc.free(self.iteration_path);
        alloc.free(self.project);
        alloc.free(self.url);
        alloc.free(self.azure_updated_at);
        self.* = undefined;
    }

    pub fn eql(a: *const Task, b: *const Task) bool {
        return a.id == b.id and
            a.state == b.state and
            a.local_updated_at == b.local_updated_at and
            std.mem.eql(u8, a.title, b.title) and
            std.mem.eql(u8, a.iteration_path, b.iteration_path) and
            std.mem.eql(u8, a.project, b.project) and
            std.mem.eql(u8, a.url, b.url) and
            std.mem.eql(u8, a.azure_updated_at, b.azure_updated_at);
    }
};

/// A session named `A` + 6..8 digits maps to an Azure work item. Returns the
/// numeric id, or null when the name is not a ticket.
pub fn parseTicketId(name: []const u8) ?u64 {
    if (name.len < 7 or name.len > 9) return null;
    if (name[0] != 'A') return null;
    var id: u64 = 0;
    for (name[1..]) |ch| {
        if (ch < '0' or ch > '9') return null;
        id = id * 10 + (ch - '0');
    }
    return id;
}

test "TaskState parsing" {
    try std.testing.expect(TaskState.fromAzureString("Closed") == .closed);
    try std.testing.expect(TaskState.fromAzureString("In Progress") == .inprogress);
    try std.testing.expect(TaskState.fromAzureString("Under Verification") == .underverification);
    try std.testing.expect(TaskState.fromAzureString("Something Else") == .other);

    try std.testing.expect(TaskState.fromDbString("closed") == .closed);
    try std.testing.expect(TaskState.fromDbString("inprogress") == .inprogress);
    try std.testing.expect(TaskState.fromDbString("underverification") == .underverification);
    try std.testing.expect(TaskState.fromDbString("other") == .other);
}

test "parseTicketId" {
    try std.testing.expectEqual(@as(?u64, 123456), parseTicketId("A123456"));
    try std.testing.expectEqual(@as(?u64, 12345678), parseTicketId("A12345678"));
    try std.testing.expectEqual(@as(?u64, null), parseTicketId("A12345")); // too few digits
    try std.testing.expectEqual(@as(?u64, null), parseTicketId("A123456789")); // too many digits
    try std.testing.expectEqual(@as(?u64, null), parseTicketId("B123456")); // wrong prefix
    try std.testing.expectEqual(@as(?u64, null), parseTicketId("A12x456")); // non-digit
    try std.testing.expectEqual(@as(?u64, null), parseTicketId("project"));
    try std.testing.expectEqual(@as(?u64, null), parseTicketId(""));
}
