const std = @import("std");
pub const fujin_ast = @import("ast");
pub const revolution_abi = @import("revolution-abi");
pub const types = @import("types.zig");
pub const sema = @import("sema.zig");
pub const codegen_llvm = @import("codegen_llvm.zig");
pub const toolchain = @import("toolchain.zig");

pub const TargetArch = toolchain.TargetArch;
pub const OptLevel = toolchain.OptLevel;
pub const ToolchainConfig = toolchain.ToolchainConfig;
pub const McbHeader = toolchain.McbHeader;
pub const CompileMcbResult = toolchain.CompileMcbResult;
pub const CodegenOptions = codegen_llvm.CodegenOptions;

const FsLoader = struct {
    io: std.Io,

    fn load(ctx: *anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        const self: *FsLoader = @ptrCast(@alignCast(ctx));
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, allocator, .limited(4 * 1024 * 1024));
    }
};

/// Parse, type-check, and emit LLVM IR for a `.fjc` file on disk (resolving relative imports).
pub fn compileFileToLlvmIr(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    options: CodegenOptions,
) ![]u8 {
    const source = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(source);

    var fs_loader = FsLoader{ .io = io };
    var prog = try sema.analyzeSource(allocator, path, source, .{
        .ctx = &fs_loader,
        .loadFn = FsLoader.load,
    });
    defer prog.deinit();

    return codegen_llvm.emitLlvmIr(allocator, &prog, options);
}

/// Compile a `.fjc` file end-to-end into a Revolution `MCB1` native routine block.
pub fn compileFileToMcb(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    arch: TargetArch,
    opt_level: OptLevel,
    codegen_opts: CodegenOptions,
    tc_config: ToolchainConfig,
) !CompileMcbResult {
    const ir = try compileFileToLlvmIr(allocator, io, path, codegen_opts);
    defer allocator.free(ir);
    return toolchain.compileLlvmIrToMcb(allocator, io, ir, arch, opt_level, tc_config);
}

test {
    _ = types;
    _ = sema;
    _ = codegen_llvm;
    _ = toolchain;
    _ = @import("compiler_test.zig");
}
