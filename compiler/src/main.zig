const std = @import("std");
const compiler = @import("compiler");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var args = std.process.Args.Iterator.init(init.minimal.args);
    defer args.deinit();
    _ = args.next(); // program name

    var input_path: ?[]const u8 = null;
    var output_path: ?[]const u8 = null;
    var emit_ir = false;
    var arch: compiler.TargetArch = .x86_64;
    var opt_level: compiler.OptLevel = .O2;
    var tc_config = compiler.ToolchainConfig{};

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--emit-ir")) {
            emit_ir = true;
        } else if (std.mem.eql(u8, arg, "--arch")) {
            const val = args.next() orelse return error.MissingArgument;
            arch = compiler.TargetArch.fromString(val) orelse return error.InvalidArch;
        } else if (std.mem.eql(u8, arg, "--opt")) {
            const val = args.next() orelse return error.MissingArgument;
            opt_level = compiler.OptLevel.fromString(val) orelse return error.InvalidOptLevel;
        } else if (std.mem.eql(u8, arg, "--llvm-bin")) {
            tc_config.llvm_bin_dir = args.next() orelse return error.MissingArgument;
        } else if (std.mem.eql(u8, arg, "--revolution-dir")) {
            tc_config.revolution_dir = args.next() orelse return error.MissingArgument;
        } else if (std.mem.eql(u8, arg, "-o")) {
            output_path = args.next() orelse return error.MissingArgument;
        } else if (input_path == null) {
            input_path = arg;
        } else {
            return error.UnexpectedArgument;
        }
    }

    const src_path = input_path orelse {
        std.debug.print("Usage: fujin-compile <file.fjc> [--arch x86_64|aarch64|riscv64] [--opt O0|O2|Oz] [--emit-ir] [-o out]\n", .{});
        return;
    };

    if (emit_ir) {
        const ir = try compiler.compileFileToLlvmIr(allocator, io, src_path, .{});
        defer allocator.free(ir);
        if (output_path) |out_p| {
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_p, .data = ir });
        } else {
            var offset: usize = 0;
            while (offset < ir.len) {
                offset += std.os.linux.write(1, ir[offset..].ptr, ir.len - offset);
            }
        }
        return;
    }

    var res = try compiler.compileFileToMcb(allocator, io, src_path, arch, opt_level, .{}, tc_config);
    defer res.deinit(allocator);

    if (output_path) |out_p| {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_p, .data = res.mcb_bytes });
    }
    std.debug.print("OK {s}: arch={s} opt={s} mcb={d}B (image={d}B mem={d}B entry=+{d})\n", .{
        src_path,
        @tagName(arch),
        @tagName(opt_level),
        res.mcb_bytes.len,
        res.header.image_size,
        res.header.memory_size,
        res.header.entry_offset,
    });
}
