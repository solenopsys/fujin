const std = @import("std");

pub const TargetArch = enum {
    aarch64,
    x86_64,
    riscv64,

    pub fn triple(self: TargetArch) []const u8 {
        return switch (self) {
            .aarch64 => "aarch64-unknown-none",
            .x86_64 => "x86_64-unknown-none",
            .riscv64 => "riscv64-unknown-none",
        };
    }

    pub fn mcbArchCode(self: TargetArch) u16 {
        return switch (self) {
            .aarch64 => 1,
            .x86_64 => 2,
            .riscv64 => 3,
        };
    }

    pub fn fromString(s: []const u8) ?TargetArch {
        if (std.mem.eql(u8, s, "aarch64") or std.mem.eql(u8, s, "arm64")) return .aarch64;
        if (std.mem.eql(u8, s, "x86_64") or std.mem.eql(u8, s, "x64")) return .x86_64;
        if (std.mem.eql(u8, s, "riscv64") or std.mem.eql(u8, s, "rv64")) return .riscv64;
        return null;
    }
};

pub const OptLevel = enum {
    O0,
    O2,
    Oz,

    pub fn passPipeline(self: OptLevel) []const u8 {
        return switch (self) {
            .O0 => "default<O0>",
            .O2 => "default<O2>",
            .Oz => "default<Oz>",
        };
    }

    pub fn llcFlag(self: OptLevel) []const u8 {
        return switch (self) {
            .O0 => "-O0",
            .O2, .Oz => "-O2",
        };
    }

    pub fn fromString(s: []const u8) ?OptLevel {
        if (std.mem.eql(u8, s, "O0")) return .O0;
        if (std.mem.eql(u8, s, "O2")) return .O2;
        if (std.mem.eql(u8, s, "Oz")) return .Oz;
        return null;
    }
};

pub const McbHeader = struct {
    magic: [4]u8,
    version: u16,
    header_size: u16,
    target_arch: u16,
    abi_version: u16,
    image_size: u32,
    memory_size: u32,
    entry_offset: u32,
    flags: u32,
    image_base: u32,

    pub fn parse(bytes: []const u8) !McbHeader {
        if (bytes.len < 32) return error.InvalidMcbHeader;
        const h = McbHeader{
            .magic = bytes[0..4].*,
            .version = std.mem.readInt(u16, bytes[4..6], .little),
            .header_size = std.mem.readInt(u16, bytes[6..8], .little),
            .target_arch = std.mem.readInt(u16, bytes[8..10], .little),
            .abi_version = std.mem.readInt(u16, bytes[10..12], .little),
            .image_size = std.mem.readInt(u32, bytes[12..16], .little),
            .memory_size = std.mem.readInt(u32, bytes[16..20], .little),
            .entry_offset = std.mem.readInt(u32, bytes[20..24], .little),
            .flags = std.mem.readInt(u32, bytes[24..28], .little),
            .image_base = std.mem.readInt(u32, bytes[28..32], .little),
        };
        if (!std.mem.eql(u8, &h.magic, "MCB1")) return error.InvalidMcbHeader;
        if (h.abi_version != 1) return error.InvalidMcbHeader;
        if (h.entry_offset >= h.image_size or h.image_size > h.memory_size) return error.InvalidMcbHeader;
        if (@as(usize, h.header_size) + @as(usize, h.image_size) != bytes.len) return error.InvalidMcbHeader;
        return h;
    }
};

pub const ToolchainConfig = struct {
    llvm_bin_dir: []const u8 = "/usr/lib/llvm21/bin",
    revolution_dir: []const u8 = "../../../platform/revolution",
    python_bin: []const u8 = "python3",
};

pub const CompileMcbResult = struct {
    mcb_bytes: []u8,
    header: McbHeader,

    pub fn deinit(self: *CompileMcbResult, allocator: std.mem.Allocator) void {
        allocator.free(self.mcb_bytes);
    }
};

/// Run `opt` -> `llc` -> `ld.lld` (with Revolution's `native_block.ld`) -> `pack_mcb.py`.
pub fn compileLlvmIrToMcb(
    allocator: std.mem.Allocator,
    io: std.Io,
    llvm_ir: []const u8,
    arch: TargetArch,
    opt_level: OptLevel,
    config: ToolchainConfig,
) !CompileMcbResult {
    // Use a unique temporary directory under /tmp for intermediate artifacts.
    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const tmp_dir_path = try std.fmt.allocPrint(allocator, "/tmp/fujin-mcb-{x}", .{rand_bytes});
    defer allocator.free(tmp_dir_path);

    try std.Io.Dir.cwd().createDirPath(io, tmp_dir_path);
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir_path) catch {};

    const ir_path = try std.fmt.allocPrint(allocator, "{s}/module.ll", .{tmp_dir_path});
    defer allocator.free(ir_path);
    const bc_path = try std.fmt.allocPrint(allocator, "{s}/module.bc", .{tmp_dir_path});
    defer allocator.free(bc_path);
    const obj_path = try std.fmt.allocPrint(allocator, "{s}/module.o", .{tmp_dir_path});
    defer allocator.free(obj_path);
    const elf_path = try std.fmt.allocPrint(allocator, "{s}/module.elf", .{tmp_dir_path});
    defer allocator.free(elf_path);
    const mcb_path = try std.fmt.allocPrint(allocator, "{s}/module.mcb", .{tmp_dir_path});
    defer allocator.free(mcb_path);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ir_path, .data = llvm_ir });

    const opt_bin = try std.fmt.allocPrint(allocator, "{s}/opt", .{config.llvm_bin_dir});
    defer allocator.free(opt_bin);
    const llc_bin = try std.fmt.allocPrint(allocator, "{s}/llc", .{config.llvm_bin_dir});
    defer allocator.free(llc_bin);
    const lld_bin = try std.fmt.allocPrint(allocator, "{s}/ld.lld", .{config.llvm_bin_dir});
    defer allocator.free(lld_bin);
    const linker_script = try std.fmt.allocPrint(allocator, "{s}/tools/native_block.ld", .{config.revolution_dir});
    defer allocator.free(linker_script);
    const pack_script = try std.fmt.allocPrint(allocator, "{s}/tools/pack_mcb.py", .{config.revolution_dir});
    defer allocator.free(pack_script);

    const passes_arg = try std.fmt.allocPrint(allocator, "-passes={s}", .{opt_level.passPipeline()});
    defer allocator.free(passes_arg);
    const triple_arg = try std.fmt.allocPrint(allocator, "-mtriple={s}", .{arch.triple()});
    defer allocator.free(triple_arg);

    // 1. opt (verify + optimize)
    try runChecked(allocator, io, &.{ opt_bin, passes_arg, "-verify-each", triple_arg, ir_path, "-o", bc_path });

    // 2. llc (PIC ELF object)
    try runChecked(allocator, io, &.{ llc_bin, opt_level.llcFlag(), "-filetype=obj", "-relocation-model=pic", bc_path, "-o", obj_path });

    // 3. ld.lld (link with Revolution's native_block.ld)
    try runChecked(allocator, io, &.{ lld_bin, "-T", linker_script, obj_path, "-o", elf_path });

    // 4. pack_mcb.py (ELF -> MCB1)
    try runChecked(allocator, io, &.{ config.python_bin, pack_script, elf_path, mcb_path });

    const mcb_bytes = try std.Io.Dir.cwd().readFileAlloc(io, mcb_path, allocator, .limited(16 * 1024 * 1024));
    errdefer allocator.free(mcb_bytes);

    const header = try McbHeader.parse(mcb_bytes);
    if (header.target_arch != arch.mcbArchCode()) return error.UnexpectedMcbArchitecture;

    return .{
        .mcb_bytes = mcb_bytes,
        .header = header,
    };
}

fn runChecked(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const res = try std.process.run(allocator, io, .{ .argv = argv });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    switch (res.term) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    std.debug.print("command failed: {s}\nstderr:\n{s}\n", .{ argv[0], res.stderr });
    return error.ToolchainCommandFailed;
}
