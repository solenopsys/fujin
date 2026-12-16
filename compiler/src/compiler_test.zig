const std = @import("std");
const builtin = @import("builtin");
const compiler = @import("root.zig");
const abi = compiler.revolution_abi;

const samples_dir = "../examples";

const contract_samples = [_][]const u8{
    "01_primitives.fjc",
    "03_add.fjc",
    "04_quote.fjc",
    "05_for.fjc",
    "06_union.fjc",
    "07_pair.fjc",
    "08_arrays.fjc",
    "09_fields.fjc",
    "10_import_export.fjc",
    "11_messages.fjc",
};

// --- Live Revolution Routine Harness (executes real MCB1 x86_64 code via abi.rutine.Call) ---

const EmittedMsg = struct {
    target: u16,
    kind: u16,
    payload: []u8,
};

const HostHarness = struct {
    allocator: std.mem.Allocator,
    in_payload: []const u8,
    registered_blocks: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    emitted: std.ArrayList(EmittedMsg) = .empty,

    fn deinit(self: *HostHarness) void {
        self.registered_blocks.deinit(self.allocator);
        for (self.emitted.items) |m| self.allocator.free(m.payload);
        self.emitted.deinit(self.allocator);
    }

    fn cbBlock(token: *anyopaque, msg: *const abi.ipc.Message) callconv(.c) ?[*]u8 {
        const self: *HostHarness = @ptrCast(@alignCast(token));
        _ = msg;
        return @constCast(self.in_payload.ptr);
    }

    fn cbRegisterBlock(token: *anyopaque, id: abi.ipc.BlockId, ptr: [*]u8, len: u32) callconv(.c) abi.Status {
        const self: *HostHarness = @ptrCast(@alignCast(token));
        self.registered_blocks.put(self.allocator, id, ptr[0..len]) catch return .invalid_configuration;
        return .ok;
    }

    fn cbSend(token: *anyopaque, msg: *const abi.ipc.Message) callconv(.c) abi.Status {
        const self: *HostHarness = @ptrCast(@alignCast(token));
        const blk = self.registered_blocks.get(msg.block_id) orelse return .invalid_configuration;
        const slice = blk[msg.offset .. msg.offset + msg.length];
        const copy = self.allocator.dupe(u8, slice) catch return .queue_full;
        self.emitted.append(self.allocator, .{
            .target = msg.target,
            .kind = msg.kind,
            .payload = copy,
        }) catch {
            self.allocator.free(copy);
            return .queue_full;
        };
        return .ok;
    }

    fn cbLifecycle(_: *anyopaque, _: abi.owner.Lifecycle, _: abi.rutine_set.Id) callconv(.c) abi.Status {
        return .unsupported;
    }
    fn cbIsRunning(_: *anyopaque, _: abi.rutine_set.Id) callconv(.c) bool {
        return false;
    }
    fn cbState(token: *anyopaque) callconv(.c) *anyopaque {
        return token;
    }
};

fn executeMcbX86_64(
    allocator: std.mem.Allocator,
    mcb: *const compiler.CompileMcbResult,
    sender_ep: u16,
    input_bytes: []const u8,
) !struct { ret: usize, harness: HostHarness } {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag != .linux) {
        return error.SkipZigTest;
    }

    const page_size: usize = 4096;
    const alloc_len = std.mem.alignForward(usize, mcb.header.memory_size, page_size);
    const mem = try std.posix.mmap(
        null,
        alloc_len,
        .{ .READ = true, .WRITE = true, .EXEC = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    defer std.posix.munmap(mem);

    const image = mcb.mcb_bytes[mcb.header.header_size..];
    @memcpy(mem[0..image.len], image);
    if (alloc_len > image.len) {
        @memset(mem[image.len..alloc_len], 0);
    }

    const entry_addr = @intFromPtr(mem.ptr) + mcb.header.entry_offset;
    const entry: abi.rutine.LegacyEntry = @ptrFromInt(entry_addr);

    var harness = HostHarness{
        .allocator = allocator,
        .in_payload = input_bytes,
    };
    errdefer harness.deinit();

    const ops = abi.rutine.Operations{
        .send = HostHarness.cbSend,
        .lifecycle = HostHarness.cbLifecycle,
        .is_running = HostHarness.cbIsRunning,
        .register_block = HostHarness.cbRegisterBlock,
        .block = HostHarness.cbBlock,
        .state = HostHarness.cbState,
    };

    var call = abi.rutine.Call{
        .endpoint = 42,
        .token = &harness,
        .operations = &ops,
        .message = .{
            .source = sender_ep,
            .target = 42,
            .kind = 0x6000,
            .request_id = 7,
            .block_id = 1,
            .offset = 0,
            .length = @intCast(input_bytes.len),
        },
    };

    const ret = entry(@ptrCast(&call), @sizeOf(abi.rutine.Call));
    return .{ .ret = ret, .harness = harness };
}

// --- Tests ---

test "compile all 10 contract samples to x86_64 MCB1 at O2" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    for (contract_samples) |name| {
        const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ samples_dir, name });
        defer gpa.free(path);

        var res = try compiler.compileFileToMcb(gpa, io, path, .x86_64, .O2, .{}, .{});
        defer res.deinit(gpa);

        try std.testing.expectEqualStrings("MCB1", &res.header.magic);
        try std.testing.expectEqual(@as(u16, 2), res.header.target_arch);
        try std.testing.expect(res.header.image_size > 0);
    }
}

test "04_quote.fjc compiles to valid MCB1 on all 3 targets (aarch64, riscv64, x86_64) at O0 and O2" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const path = samples_dir ++ "/04_quote.fjc";

    const arches = [_]compiler.TargetArch{ .aarch64, .riscv64, .x86_64 };
    const opts = [_]compiler.OptLevel{ .O0, .O2 };

    for (arches) |arch| {
        for (opts) |opt| {
            var res = try compiler.compileFileToMcb(gpa, io, path, arch, opt, .{}, .{});
            defer res.deinit(gpa);
            try std.testing.expectEqual(arch.mcbArchCode(), res.header.target_arch);
            try std.testing.expect(res.header.entry_offset < res.header.image_size);
        }
    }
}

test "live Revolution routine execution: 03_add.fjc (success + overflow reject)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var mcb = try compiler.compileFileToMcb(gpa, io, samples_dir ++ "/03_add.fjc", .x86_64, .O2, .{}, .{});
    defer mcb.deinit(gpa);

    // Case 1: 20 + 22 == 42
    var in_ok: [8]u8 = undefined;
    std.mem.writeInt(i32, in_ok[0..4], 20, .little);
    std.mem.writeInt(i32, in_ok[4..8], 22, .little);
    var r1 = try executeMcbX86_64(gpa, &mcb, 99, &in_ok);
    defer r1.harness.deinit();
    try std.testing.expectEqual(@as(usize, 1), r1.ret);
    try std.testing.expectEqual(@as(usize, 1), r1.harness.emitted.items.len);
    try std.testing.expectEqual(@as(u16, 99), r1.harness.emitted.items[0].target);
    try std.testing.expectEqual(@as(i32, 42), std.mem.readInt(i32, r1.harness.emitted.items[0].payload[0..4], .little));

    // Case 2: MAX_I32 + 1 -> overflow reject, 0 emitted messages!
    var in_ov: [8]u8 = undefined;
    std.mem.writeInt(i32, in_ov[0..4], std.math.maxInt(i32), .little);
    std.mem.writeInt(i32, in_ov[4..8], 1, .little);
    var r2 = try executeMcbX86_64(gpa, &mcb, 99, &in_ov);
    defer r2.harness.deinit();
    try std.testing.expectEqual(@as(usize, 1), r2.ret);
    try std.testing.expectEqual(@as(usize, 0), r2.harness.emitted.items.len);
}

test "live Revolution routine execution: 04_quote.fjc matches determinism.md control vector byte-for-byte" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var mcb = try compiler.compileFileToMcb(gpa, io, samples_dir ++ "/04_quote.fjc", .x86_64, .O2, .{}, .{});
    defer mcb.deinit(gpa);

    // Exact 24 input bytes from docs/lang/determinism.md: id = 1, amount = 2501
    const quote_in = [_]u8{
        0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0xc5, 0x09, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    };
    // Exact 40 output bytes from docs/lang/determinism.md: id = 1, fee = 2, net = 2499
    const expected_price = [_]u8{
        0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0xc3, 0x09, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    };

    var r1 = try executeMcbX86_64(gpa, &mcb, 77, &quote_in);
    defer r1.harness.deinit();
    try std.testing.expectEqual(@as(usize, 1), r1.ret);
    try std.testing.expectEqual(@as(usize, 1), r1.harness.emitted.items.len);
    try std.testing.expectEqualSlices(u8, &expected_price, r1.harness.emitted.items[0].payload);

    // Truncated 23-byte input must be rejected before process (0 emitted messages).
    var r2 = try executeMcbX86_64(gpa, &mcb, 77, quote_in[0..23]);
    defer r2.harness.deinit();
    try std.testing.expectEqual(@as(usize, 0), r2.harness.emitted.items.len);
}

test "live Revolution routine execution: 05_for.fjc, 06_union.fjc, 09_fields.fjc, 10_import_export.fjc, 11_messages.fjc" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 05_for.fjc: [7, -2, 4, ...] count=3 -> 9; count=9 -> reject(1)
    {
        var mcb = try compiler.compileFileToMcb(gpa, io, samples_dir ++ "/05_for.fjc", .x86_64, .O2, .{}, .{});
        defer mcb.deinit(gpa);

        var in_buf: [36]u8 = @splat(0);
        std.mem.writeInt(i32, in_buf[0..4], 7, .little);
        std.mem.writeInt(i32, in_buf[4..8], -2, .little);
        std.mem.writeInt(i32, in_buf[8..12], 4, .little);
        std.mem.writeInt(u32, in_buf[32..36], 3, .little);

        var r1 = try executeMcbX86_64(gpa, &mcb, 10, &in_buf);
        defer r1.harness.deinit();
        try std.testing.expectEqual(@as(usize, 1), r1.harness.emitted.items.len);
        try std.testing.expectEqual(@as(i64, 9), std.mem.readInt(i64, r1.harness.emitted.items[0].payload[0..8], .little));

        std.mem.writeInt(u32, in_buf[32..36], 9, .little);
        var r2 = try executeMcbX86_64(gpa, &mcb, 10, &in_buf);
        defer r2.harness.deinit();
        try std.testing.expectEqual(@as(usize, 0), r2.harness.emitted.items.len);
    }

    // 06_union.fjc: pending -> null (00 00); done(result=0) -> Some(0) (01 00 00 00 00 00)
    {
        var mcb = try compiler.compileFileToMcb(gpa, io, samples_dir ++ "/06_union.fjc", .x86_64, .O2, .{}, .{});
        defer mcb.deinit(gpa);

        // pending: tag=0 (u16), id=1 (u64)
        var pending: [10]u8 = @splat(0);
        std.mem.writeInt(u16, pending[0..2], 0, .little);
        std.mem.writeInt(u64, pending[2..10], 1, .little);
        var r1 = try executeMcbX86_64(gpa, &mcb, 11, &pending);
        defer r1.harness.deinit();
        try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0 }, r1.harness.emitted.items[0].payload);

        // done: tag=2 (u16), id=1 (u64), result=0 (i32)
        var done_zero: [14]u8 = @splat(0);
        std.mem.writeInt(u16, done_zero[0..2], 2, .little);
        std.mem.writeInt(u64, done_zero[2..10], 1, .little);
        std.mem.writeInt(i32, done_zero[10..14], 0, .little);
        var r2 = try executeMcbX86_64(gpa, &mcb, 11, &done_zero);
        defer r2.harness.deinit();
        try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 0, 0, 0, 0, 0 }, r2.harness.emitted.items[0].payload);
    }

    // 09_fields.fjc (imports Point from 02_simple_type.fjc): (2, 5) + [3, -1] -> (5, 4)
    {
        var mcb = try compiler.compileFileToMcb(gpa, io, samples_dir ++ "/09_fields.fjc", .x86_64, .O2, .{}, .{});
        defer mcb.deinit(gpa);

        var in_buf: [16]u8 = undefined;
        std.mem.writeInt(i32, in_buf[0..4], 2, .little);
        std.mem.writeInt(i32, in_buf[4..8], 5, .little);
        std.mem.writeInt(i32, in_buf[8..12], 3, .little);
        std.mem.writeInt(i32, in_buf[12..16], -1, .little);
        var r = try executeMcbX86_64(gpa, &mcb, 12, &in_buf);
        defer r.harness.deinit();
        try std.testing.expectEqual(@as(i32, 5), std.mem.readInt(i32, r.harness.emitted.items[0].payload[0..4], .little));
        try std.testing.expectEqual(@as(i32, 4), std.mem.readInt(i32, r.harness.emitted.items[0].payload[4..8], .little));
    }

    // 10_import_export.fjc (imports User, hasEmail): empty string != null
    {
        var mcb = try compiler.compileFileToMcb(gpa, io, samples_dir ++ "/10_import_export.fjc", .x86_64, .O2, .{}, .{});
        defer mcb.deinit(gpa);

        // User{ id=5, name="", email="" } -> id(8) + str_len(4) + opt_some(2) + str_len(4) = 18 bytes
        var with_empty_email: [18]u8 = @splat(0);
        std.mem.writeInt(u64, with_empty_email[0..8], 5, .little);
        std.mem.writeInt(u32, with_empty_email[8..12], 0, .little);
        std.mem.writeInt(u16, with_empty_email[12..14], 1, .little);
        std.mem.writeInt(u32, with_empty_email[14..18], 0, .little);
        var r1 = try executeMcbX86_64(gpa, &mcb, 13, &with_empty_email);
        defer r1.harness.deinit();
        try std.testing.expectEqual(@as(u64, 5), std.mem.readInt(u64, r1.harness.emitted.items[0].payload[0..8], .little));
        try std.testing.expectEqual(@as(u8, 1), r1.harness.emitted.items[0].payload[8]);

        // User{ id=5, name="", email=null } -> 14 bytes
        var with_null_email: [14]u8 = @splat(0);
        std.mem.writeInt(u64, with_null_email[0..8], 5, .little);
        std.mem.writeInt(u32, with_null_email[8..12], 0, .little);
        std.mem.writeInt(u16, with_null_email[12..14], 0, .little);
        var r2 = try executeMcbX86_64(gpa, &mcb, 13, &with_null_email);
        defer r2.harness.deinit();
        try std.testing.expectEqual(@as(u8, 0), r2.harness.emitted.items[0].payload[8]);
    }

    // 11_messages.fjc: approve -> approved=true, voter=sender()
    {
        var mcb = try compiler.compileFileToMcb(gpa, io, samples_dir ++ "/11_messages.fjc", .x86_64, .O2, .{}, .{});
        defer mcb.deinit(gpa);

        var cmd: [10]u8 = @splat(0);
        std.mem.writeInt(u16, cmd[0..2], 0, .little); // "approve"
        std.mem.writeInt(u64, cmd[2..10], 555, .little);
        var r = try executeMcbX86_64(gpa, &mcb, 321, &cmd);
        defer r.harness.deinit();
        const out = r.harness.emitted.items[0].payload;
        try std.testing.expectEqual(@as(u64, 555), std.mem.readInt(u64, out[0..8], .little));
        try std.testing.expectEqual(@as(u64, 321), std.mem.readInt(u64, out[8..16], .little));
        try std.testing.expectEqual(@as(u8, 1), out[16]);
    }
}

test "negative sema checks: recursion, non-exhaustive match, const assignment" {
    const gpa = std.testing.allocator;

    const rec_src =
        \\type M = { x: u32 }
        \\function loop(x: u32): u32 { return loop(x) }
        \\export function process(m: M) { const y = loop(m.x) }
    ;
    try std.testing.expectError(error.RecursionForbidden, compiler.sema.analyzeSource(gpa, "rec.fjc", rec_src, null));

    const match_src =
        \\type T = { kind: "a", x: u32 } | { kind: "b", y: u32 }
        \\export function process(m: T) {
        \\    match (m.kind) {
        \\        "a" => { return }
        \\    }
        \\}
    ;
    try std.testing.expectError(error.NonExhaustiveMatch, compiler.sema.analyzeSource(gpa, "m.fjc", match_src, null));

    const immut_src =
        \\type M = { x: u32 }
        \\export function process(m: M) {
        \\    const a: u32 = 1
        \\    a = 2
        \\}
    ;
    try std.testing.expectError(error.ImmutableAssignment, compiler.sema.analyzeSource(gpa, "im.fjc", immut_src, null));
}
