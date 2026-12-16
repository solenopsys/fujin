const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const ast_mod = b.addModule("ast", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const tests = b.addTest(.{
        .root_module = ast_mod,
    });
    const run_tests = b.addRunArtifact(tests);
    run_tests.setCwd(b.path("."));

    const test_step = b.step("test", "Run Fujin AST unit and sample corpus tests");
    test_step.dependOn(&run_tests.step);
}
