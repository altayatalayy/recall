const std = @import("std");

const recall = @import("recall_shared");
const paths = recall.paths;
const state_db = recall.common_db;
const supervisor = @import("supervisor.zig");

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;
    const env = init.environ_map;

    const db_path = try state_db.defaultPath(alloc, io, env);
    defer alloc.free(db_path);

    const mux_dir = try paths.runtimeMuxDir(alloc, io, env);
    defer if (mux_dir) |d| alloc.free(d);

    const cfg_path = try paths.hostsConfigPath(alloc, env);
    defer alloc.free(cfg_path);

    try supervisor.run(alloc, io, db_path, cfg_path, mux_dir);
}

test {
    _ = @import("daemon.zig");
}
