const std = @import("std");

pub fn hostsConfigPath(alloc: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    if (env.get("XDG_CONFIG_HOME")) |xdg| if (xdg.len > 0) {
        return std.fmt.allocPrint(alloc, "{s}/recall/hosts.json", .{xdg});
    };

    const home = env.get("HOME") orelse return error.NoHomeDir;
    return std.fmt.allocPrint(alloc, "{s}/.config/recall/hosts.json", .{home});
}

pub fn runtimeMuxDir(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !?[]u8 {
    const xdg = env.get("XDG_RUNTIME_DIR") orelse return null;
    if (xdg.len == 0) return null;

    const dir = try std.fmt.allocPrint(alloc, "{s}/recall", .{xdg});
    std.Io.Dir.cwd().createDirPath(io, dir) catch {
        alloc.free(dir);
        return null;
    };
    return dir;
}
