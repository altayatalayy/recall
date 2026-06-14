const std = @import("std");

fn requireProgram(b: *std.Build, name: []const u8) void {
    _ = b.findProgram(&.{name}, &.{}) catch {
        std.debug.print(
            "error: `{s}` is required by recall but was not found in PATH\n",
            .{name},
        );
        std.process.exit(1);
    };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    requireProgram(b, "tmux");

    const sqlite_translate = b.addTranslateC(.{
        .root_source_file = b.path("src/c/sqlite.h"),
        .target = target,
        .optimize = optimize,
    });

    const sqlite_c = sqlite_translate.createModule();

    const fzy_dep = b.dependency("fzy", .{});
    const fzy_src = fzy_dep.path("src");

    const fzy_gen = b.addWriteFiles();
    _ = fzy_gen.addCopyFile(fzy_dep.path("src/config.def.h"), "config.h");
    _ = fzy_gen.add("src/.keep", "");
    const fzy_generated_src = fzy_gen.getDirectory().path(b, "src");

    const fzy_translate = b.addTranslateC(.{
        .root_source_file = b.path("src/c/fzy.h"),
        .target = target,
        .optimize = optimize,
    });
    fzy_translate.addIncludePath(fzy_src);

    const fzy_c = fzy_translate.createModule();

    const tui_dep = b.dependency("tui", .{
        .target = target,
        .optimize = optimize,
    });
    const tui_mod = tui_dep.module("tui");
    const cli_mod = b.dependency("zig_cli", .{
        .target = target,
        .optimize = optimize,
    }).module("cli");

    const shared_mod = b.createModule(.{
        .root_source_file = b.path("src/shared.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "sqlite_c", .module = sqlite_c },
        },
    });
    shared_mod.linkSystemLibrary("sqlite3", .{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "sqlite_c", .module = sqlite_c },
            .{ .name = "fzy_c", .module = fzy_c },
            .{ .name = "tui", .module = tui_mod },
            .{ .name = "cli", .module = cli_mod },
        },
    });

    mod.addIncludePath(fzy_src);
    mod.addIncludePath(fzy_generated_src);
    mod.addCSourceFile(.{
        .file = fzy_dep.path("src/match.c"),
        .flags = &.{
            "-std=c99",
            "-D_GNU_SOURCE",
            "-Wall",
            "-Wextra",
            "-Werror=vla",
        },
    });

    const exe = b.addExecutable(.{
        .name = "recall",
        .root_module = mod,
    });

    exe.root_module.linkSystemLibrary("sqlite3", .{});

    b.installArtifact(exe);

    const daemon_mod = b.createModule(.{
        .root_source_file = b.path("src/daemon/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "sqlite_c", .module = sqlite_c },
            .{ .name = "recall_shared", .module = shared_mod },
        },
    });
    const daemon_exe = b.addExecutable(.{
        .name = "recall-daemon",
        .root_module = daemon_mod,
    });
    daemon_exe.root_module.linkSystemLibrary("sqlite3", .{});
    b.installArtifact(daemon_exe);

    const run_cmd = b.addRunArtifact(exe);
    if (b.args) |args| run_cmd.addArgs(args);

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    const hotkey_mod = b.createModule(.{
        .root_source_file = b.path("src/hotkey/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "sqlite_c", .module = sqlite_c },
            .{ .name = "recall_shared", .module = shared_mod },
        },
    });
    const hotkey_exe = b.addExecutable(.{ .name = "recall-hotkey", .root_module = hotkey_mod });
    hotkey_exe.root_module.linkSystemLibrary("sqlite3", .{});
    b.installArtifact(hotkey_exe);

    const run_hotkey = b.addRunArtifact(hotkey_exe);
    if (b.args) |args| run_hotkey.addArgs(args);
    const run_hotkey_step = b.step("run-hotkey", "Run the hotkey helper");
    run_hotkey_step.dependOn(&run_hotkey.step);

    const perf_mod = b.createModule(.{
        .root_source_file = b.path("src/perf.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "sqlite_c", .module = sqlite_c },
        },
    });
    const perf_exe = b.addExecutable(.{ .name = "recall-perf", .root_module = perf_mod });
    perf_exe.root_module.linkSystemLibrary("sqlite3", .{});

    const run_perf = b.addRunArtifact(perf_exe);
    const perf_step = b.step("perf", "Run local performance measurements");
    perf_step.dependOn(&run_perf.step);

    const unit_tests = b.addTest(.{
        .root_module = mod,
    });
    unit_tests.root_module.linkSystemLibrary("sqlite3", .{});

    const run_unit_tests = b.addRunArtifact(unit_tests);
    run_unit_tests.step.dependOn(b.getInstallStep());

    const daemon_tests = b.addTest(.{
        .root_module = daemon_mod,
    });
    daemon_tests.root_module.linkSystemLibrary("sqlite3", .{});
    const run_daemon_tests = b.addRunArtifact(daemon_tests);
    run_daemon_tests.has_side_effects = true;

    const hotkey_tests = b.addTest(.{
        .root_module = hotkey_mod,
    });
    hotkey_tests.root_module.linkSystemLibrary("sqlite3", .{});
    const run_hotkey_tests = b.addRunArtifact(hotkey_tests);

    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_daemon_tests.step);
    test_step.dependOn(&run_hotkey_tests.step);

    const e2e_image = "recall-e2e:latest";
    const e2e_build = b.addSystemCommand(&.{
        "docker",
        "build",
        "-q",
        "-t",
        e2e_image,
        "-f",
        b.pathFromRoot("tests/Dockerfile"),
        b.pathFromRoot("."),
    });
    e2e_build.step.dependOn(b.getInstallStep());

    const e2e_run = b.addSystemCommand(&.{ "docker", "run", "--rm", e2e_image });
    e2e_run.step.dependOn(&e2e_build.step);

    const e2e_step = b.step("test-e2e", "Run black-box recall binary tests in docker");
    e2e_step.dependOn(&e2e_run.step);
}
