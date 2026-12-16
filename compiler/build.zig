const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const ast_dep = b.dependency("ast", .{
        .target = target,
        .optimize = optimize,
    });
    const revolution_abi_dep = b.dependency("revolution_abi", .{});

    const compiler_mod = b.addModule("compiler", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ast", .module = ast_dep.module("ast") },
            .{ .name = "revolution-abi", .module = revolution_abi_dep.module("revolution-abi") },
        },
    });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "compiler", .module = compiler_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "fujin-compile",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const tests = b.addTest(.{
        .root_module = compiler_mod,
    });
    const run_tests = b.addRunArtifact(tests);
    run_tests.setCwd(b.path("."));

    const test_step = b.step("test", "Run Fujin compiler unit, 3-arch MCB, and live Revolution ABI tests");
    test_step.dependOn(&run_tests.step);
}
