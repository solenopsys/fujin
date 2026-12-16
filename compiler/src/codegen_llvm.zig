const std = @import("std");
const fujin_ast = @import("ast");
const types = @import("types.zig");
const sema = @import("sema.zig");

const Node = fujin_ast.Node;
const NodeIndex = fujin_ast.NodeIndex;
const TypeId = types.TypeId;
const TypePool = types.TypePool;
const Program = sema.Program;
const Module = sema.Module;
const FnId = sema.FnId;

/// Status codes stored in `%TxCtx.status` (field 2).
pub const TxStatus = struct {
    pub const ok: u32 = 0;
    pub const user_reject: u32 = 1;
    pub const overflow: u32 = 2;
    pub const div_zero: u32 = 3;
    pub const bounds: u32 = 4;
    pub const invalid_shift: u32 = 5;
    pub const decode_error: u32 = 6;
    pub const out_of_space: u32 = 7;
};

pub const CodegenOptions = struct {
    /// Default IPC `kind` stamped on outgoing `emit()` messages in Revolution ABI v1.
    emit_kind: u16 = 0x6001,
    /// Base `block_id` used when registering outgoing reply buffers with Revolution.
    reply_block_id_base: u32 = 0x6000_0000,
};

pub fn emitLlvmIr(
    allocator: std.mem.Allocator,
    prog: *const Program,
    options: CodegenOptions,
) ![]u8 {
    var cg = Codegen{
        .allocator = allocator,
        .prog = prog,
        .options = options,
    };
    defer cg.deinit();

    try cg.emitProgram();
    return cg.out.toOwnedSlice(allocator);
}

const LocalSlot = struct {
    name: []const u8,
    ptr_reg: []const u8,
    ty: TypeId,
};

const LoopLabels = struct {
    step_label: []const u8,
    end_label: []const u8,
};

const Codegen = struct {
    allocator: std.mem.Allocator,
    prog: *const Program,
    options: CodegenOptions,
    out: std.ArrayList(u8) = .empty,
    next_id: u32 = 0,
    /// Temporary strings allocated for register/label names, freed on `deinit`.
    temp_arena: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(std.heap.page_allocator),

    // Current function state
    cur_fn_id: FnId = 0,
    cur_ret_ty: TypeId = .void_ty,
    locals: std.ArrayList(LocalSlot) = .empty,
    loops: std.ArrayList(LoopLabels) = .empty,
    block_terminated: bool = false,

    // Codec tracking (types that need encode/decode helpers)
    decoders_emitted: std.AutoHashMapUnmanaged(TypeId, void) = .empty,
    encoders_emitted: std.AutoHashMapUnmanaged(TypeId, void) = .empty,
    decoders_queue: std.ArrayList(TypeId) = .empty,
    encoders_queue: std.ArrayList(TypeId) = .empty,

    fn deinit(self: *Codegen) void {
        self.out.deinit(self.allocator);
        self.locals.deinit(self.allocator);
        self.loops.deinit(self.allocator);
        self.decoders_emitted.deinit(self.allocator);
        self.encoders_emitted.deinit(self.allocator);
        self.decoders_queue.deinit(self.allocator);
        self.encoders_queue.deinit(self.allocator);
        self.temp_arena.deinit();
    }

    fn arena(self: *Codegen) std.mem.Allocator {
        return self.temp_arena.allocator();
    }

    fn freshReg(self: *Codegen, prefix: []const u8) ![]const u8 {
        const id = self.next_id;
        self.next_id += 1;
        return std.fmt.allocPrint(self.arena(), "%{s}.{d}", .{ prefix, id });
    }

    fn freshLabel(self: *Codegen, prefix: []const u8) ![]const u8 {
        const id = self.next_id;
        self.next_id += 1;
        return std.fmt.allocPrint(self.arena(), "{s}.{d}", .{ prefix, id });
    }

    fn w(self: *Codegen, text: []const u8) !void {
        try self.out.appendSlice(self.allocator, text);
    }

    fn wf(self: *Codegen, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(self.arena(), fmt, args);
        try self.out.appendSlice(self.allocator, s);
    }

    fn llvmType(self: *Codegen, ty: TypeId) ![]const u8 {
        return switch (self.prog.type_pool.get(ty)) {
            .primitive => |p| switch (p) {
                .void_ty => "void",
                .bool_ty => "i1",
                .address_ty => "i64",
                .u8_ty, .i8_ty => "i8",
                .u16_ty, .i16_ty => "i16",
                .u32_ty, .i32_ty => "i32",
                .u64_ty, .i64_ty => "i64",
                .u128_ty, .i128_ty => "i128",
                else => unreachable,
            },
            .array => |a| try std.fmt.allocPrint(self.arena(), "[{d} x {s}]", .{ a.len, try self.llvmType(a.elem) }),
            .string => |s| try std.fmt.allocPrint(self.arena(), "{{ i32, [{d} x i8] }}", .{s.max_len}),
            .optional => |o| try std.fmt.allocPrint(self.arena(), "{{ i1, {s} }}", .{try self.llvmType(o.inner)}),
            .record => |rec| blk: {
                var buf: std.ArrayList(u8) = .empty;
                try buf.appendSlice(self.arena(), "{ ");
                for (rec.fields, 0..) |f, i| {
                    if (i > 0) try buf.appendSlice(self.arena(), ", ");
                    try buf.appendSlice(self.arena(), try self.llvmType(f.ty));
                }
                try buf.appendSlice(self.arena(), " }");
                break :blk buf.items;
            },
            .tagged_union => |u| blk: {
                var buf: std.ArrayList(u8) = .empty;
                try buf.appendSlice(self.arena(), "{ i16");
                for (u.variants) |v| {
                    try buf.appendSlice(self.arena(), ", { ");
                    for (v.fields, 0..) |f, fi| {
                        if (fi > 0) try buf.appendSlice(self.arena(), ", ");
                        try buf.appendSlice(self.arena(), try self.llvmType(f.ty));
                    }
                    try buf.appendSlice(self.arena(), " }");
                }
                try buf.appendSlice(self.arena(), " }");
                break :blk buf.items;
            },
            .string_enum => "i16",
        };
    }

    fn emitProgram(self: *Codegen) !void {
        try self.w(
            \\; Generated by fujin-compiler (LLVM IR for Revolution MCB1 routine)
            \\
            \\; Revolution abi.rutine.Call (64 bytes) & abi.ipc.Message (36 bytes) & abi.rutine.Operations (48 bytes)
            \\%RevMsg = type { i16, i16, i16, i16, i32, i32, i32, i32, i32, i32, i32 }
            \\%RevCall = type { i16, i16, i16, i16, ptr, ptr, %RevMsg, [4 x i8] }
            \\%RevOps = type { ptr, ptr, ptr, ptr, ptr, ptr }
            \\
            \\; Bounded transaction context on routine stack
            \\; 0: sender (u64), 1: block_time (u64), 2: status (i32), 3: reject_code (i16)
            \\; 4: out_count (i32), 5: out_used (i32)
            \\; 6: out_targets [8 x i64], 7: out_offsets [8 x i32], 8: out_lengths [8 x i32]
            \\; 9: out_buf [4096 x i8]
            \\%TxCtx = type { i64, i64, i32, i16, i32, i32, [8 x i64], [8 x i32], [8 x i32], [4096 x i8] }
            \\
            \\; Checked arithmetic intrinsics
            \\declare { i8, i1 } @llvm.uadd.with.overflow.i8(i8, i8)
            \\declare { i16, i1 } @llvm.uadd.with.overflow.i16(i16, i16)
            \\declare { i32, i1 } @llvm.uadd.with.overflow.i32(i32, i32)
            \\declare { i64, i1 } @llvm.uadd.with.overflow.i64(i64, i64)
            \\declare { i128, i1 } @llvm.uadd.with.overflow.i128(i128, i128)
            \\declare { i8, i1 } @llvm.sadd.with.overflow.i8(i8, i8)
            \\declare { i16, i1 } @llvm.sadd.with.overflow.i16(i16, i16)
            \\declare { i32, i1 } @llvm.sadd.with.overflow.i32(i32, i32)
            \\declare { i64, i1 } @llvm.sadd.with.overflow.i64(i64, i64)
            \\declare { i128, i1 } @llvm.sadd.with.overflow.i128(i128, i128)
            \\declare { i8, i1 } @llvm.usub.with.overflow.i8(i8, i8)
            \\declare { i16, i1 } @llvm.usub.with.overflow.i16(i16, i16)
            \\declare { i32, i1 } @llvm.usub.with.overflow.i32(i32, i32)
            \\declare { i64, i1 } @llvm.usub.with.overflow.i64(i64, i64)
            \\declare { i128, i1 } @llvm.usub.with.overflow.i128(i128, i128)
            \\declare { i8, i1 } @llvm.ssub.with.overflow.i8(i8, i8)
            \\declare { i16, i1 } @llvm.ssub.with.overflow.i16(i16, i16)
            \\declare { i32, i1 } @llvm.ssub.with.overflow.i32(i32, i32)
            \\declare { i64, i1 } @llvm.ssub.with.overflow.i64(i64, i64)
            \\declare { i128, i1 } @llvm.ssub.with.overflow.i128(i128, i128)
            \\declare { i8, i1 } @llvm.umul.with.overflow.i8(i8, i8)
            \\declare { i16, i1 } @llvm.umul.with.overflow.i16(i16, i16)
            \\declare { i32, i1 } @llvm.umul.with.overflow.i32(i32, i32)
            \\declare { i64, i1 } @llvm.umul.with.overflow.i64(i64, i64)
            \\declare { i128, i1 } @llvm.umul.with.overflow.i128(i128, i128)
            \\declare { i8, i1 } @llvm.smul.with.overflow.i8(i8, i8)
            \\declare { i16, i1 } @llvm.smul.with.overflow.i16(i16, i16)
            \\declare { i32, i1 } @llvm.smul.with.overflow.i32(i32, i32)
            \\declare { i64, i1 } @llvm.smul.with.overflow.i64(i64, i64)
            \\declare { i128, i1 } @llvm.smul.with.overflow.i128(i128, i128)
            \\
            \\
        );

        try self.emitRuntimeHelpers();

        // Emit all user functions.
        for (0..self.prog.functions.items.len) |fi| {
            try self.emitFunction(@intCast(fi));
        }

        // Queue decoder for `process(msg: T)` parameter.
        const proc_id = self.prog.process_fn.?;
        const proc_fn = &self.prog.functions.items[proc_id];
        const msg_ty = proc_fn.params[0].ty;
        try self.requestDecoder(msg_ty);

        // Emit all requested decoders and encoders.
        while (self.decoders_queue.items.len > 0 or self.encoders_queue.items.len > 0) {
            if (self.decoders_queue.items.len > 0) {
                const tid = self.decoders_queue.pop().?;
                try self.emitDecoder(tid);
            }
            if (self.encoders_queue.items.len > 0) {
                const tid = self.encoders_queue.pop().?;
                try self.emitEncoder(tid);
            }
        }

        // Emit Revolution `microcore_entry` adapter.
        try self.emitMicrocoreEntry(proc_id, msg_ty);
    }

    fn emitRuntimeHelpers(self: *Codegen) !void {
        // Self-contained baremetal 128-bit unsigned/signed div & rem (no compiler-rt needed).
        try self.w(
            \\define internal { i128, i128 } @__fj_udivrem128(i128 %n, i128 %d) {
            \\entry:
            \\  br label %loop
            \\loop:
            \\  %i = phi i32 [ 128, %entry ], [ %i.next, %body ]
            \\  %q = phi i128 [ 0, %entry ], [ %q.next, %body ]
            \\  %r = phi i128 [ 0, %entry ], [ %r.next, %body ]
            \\  %done = icmp eq i32 %i, 0
            \\  br i1 %done, label %exit, label %body
            \\body:
            \\  %i.next = sub i32 %i, 1
            \\  %sh = zext i32 %i.next to i128
            \\  %n.shifted = lshr i128 %n, %sh
            \\  %bit = and i128 %n.shifted, 1
            \\  %r.shl = shl i128 %r, 1
            \\  %r.in = or i128 %r.shl, %bit
            \\  %ge = icmp uge i128 %r.in, %d
            \\  %r.sub = sub i128 %r.in, %d
            \\  %r.next = select i1 %ge, i128 %r.sub, i128 %r.in
            \\  %q.bit = shl i128 1, %sh
            \\  %q.set = or i128 %q, %q.bit
            \\  %q.next = select i1 %ge, i128 %q.set, i128 %q
            \\  br label %loop
            \\exit:
            \\  %res0 = insertvalue { i128, i128 } undef, i128 %q, 0
            \\  %res1 = insertvalue { i128, i128 } %res0, i128 %r, 1
            \\  ret { i128, i128 } %res1
            \\}
            \\
            \\define internal { i128, i128 } @__fj_sdivrem128(i128 %a, i128 %b) {
            \\entry:
            \\  %a.neg = icmp slt i128 %a, 0
            \\  %b.neg = icmp slt i128 %b, 0
            \\  %a.inv = sub i128 0, %a
            \\  %b.inv = sub i128 0, %b
            \\  %ua = select i1 %a.neg, i128 %a.inv, i128 %a
            \\  %ub = select i1 %b.neg, i128 %b.inv, i128 %b
            \\  %pair = call { i128, i128 } @__fj_udivrem128(i128 %ua, i128 %ub)
            \\  %uq = extractvalue { i128, i128 } %pair, 0
            \\  %ur = extractvalue { i128, i128 } %pair, 1
            \\  %q.neg = xor i1 %a.neg, %b.neg
            \\  %q.inv = sub i128 0, %uq
            \\  %q = select i1 %q.neg, i128 %q.inv, i128 %uq
            \\  %r.inv = sub i128 0, %ur
            \\  %r = select i1 %a.neg, i128 %r.inv, i128 %ur
            \\  %res0 = insertvalue { i128, i128 } undef, i128 %q, 0
            \\  %res1 = insertvalue { i128, i128 } %res0, i128 %r, 1
            \\  ret { i128, i128 } %res1
            \\}
            \\
            \\define internal void @__fj_set_fail(ptr %ctx, i32 %status, i16 %code) {
            \\entry:
            \\  %st.ptr = getelementptr inbounds %TxCtx, ptr %ctx, i32 0, i32 2
            \\  store i32 %status, ptr %st.ptr, align 4
            \\  %cd.ptr = getelementptr inbounds %TxCtx, ptr %ctx, i32 0, i32 3
            \\  store i16 %code, ptr %cd.ptr, align 2
            \\  ret void
            \\}
            \\
            \\define internal i1 @__fj_has_failed(ptr %ctx) {
            \\entry:
            \\  %st.ptr = getelementptr inbounds %TxCtx, ptr %ctx, i32 0, i32 2
            \\  %st = load i32, ptr %st.ptr, align 4
            \\  %nz = icmp ne i32 %st, 0
            \\  ret i1 %nz
            \\}
            \\
            \\define internal void @__fj_zero_bytes(ptr %dst, i32 %n) #0 {
            \\entry:
            \\  br label %loop
            \\loop:
            \\  %i = phi i32 [ 0, %entry ], [ %next, %body ]
            \\  %cond = icmp ult i32 %i, %n
            \\  br i1 %cond, label %body, label %exit
            \\body:
            \\  %p = getelementptr i8, ptr %dst, i32 %i
            \\  store i8 0, ptr %p, align 1
            \\  %next = add i32 %i, 1
            \\  br label %loop
            \\exit:
            \\  ret void
            \\}
            \\
            \\define internal void @__fj_copy_bytes(ptr %dst, ptr %src, i32 %n) #0 {
            \\entry:
            \\  br label %loop
            \\loop:
            \\  %i = phi i32 [ 0, %entry ], [ %next, %body ]
            \\  %cond = icmp ult i32 %i, %n
            \\  br i1 %cond, label %body, label %exit
            \\body:
            \\  %sp = getelementptr i8, ptr %src, i32 %i
            \\  %dp = getelementptr i8, ptr %dst, i32 %i
            \\  %b = load i8, ptr %sp, align 1
            \\  store i8 %b, ptr %dp, align 1
            \\  %next = add i32 %i, 1
            \\  br label %loop
            \\exit:
            \\  ret void
            \\}
            \\
            \\; Baremetal freestanding memset/memcpy (in case LLVM lowers aggregate zeroinit/copy to libcalls)
            \\define hidden ptr @memset(ptr %dst, i32 %val, i64 %n) #0 {
            \\entry:
            \\  %b = trunc i32 %val to i8
            \\  br label %loop
            \\loop:
            \\  %i = phi i64 [ 0, %entry ], [ %next, %body ]
            \\  %cond = icmp ult i64 %i, %n
            \\  br i1 %cond, label %body, label %exit
            \\body:
            \\  %p = getelementptr i8, ptr %dst, i64 %i
            \\  store i8 %b, ptr %p, align 1
            \\  %next = add i64 %i, 1
            \\  br label %loop
            \\exit:
            \\  ret ptr %dst
            \\}
            \\
            \\define hidden ptr @memcpy(ptr %dst, ptr %src, i64 %n) #0 {
            \\entry:
            \\  br label %loop
            \\loop:
            \\  %i = phi i64 [ 0, %entry ], [ %next, %body ]
            \\  %cond = icmp ult i64 %i, %n
            \\  br i1 %cond, label %body, label %exit
            \\body:
            \\  %sp = getelementptr i8, ptr %src, i64 %i
            \\  %dp = getelementptr i8, ptr %dst, i64 %i
            \\  %b = load i8, ptr %sp, align 1
            \\  store i8 %b, ptr %dp, align 1
            \\  %next = add i64 %i, 1
            \\  br label %loop
            \\exit:
            \\  ret ptr %dst
            \\}
            \\
            \\attributes #0 = { "no-builtins" }
            \\
            \\
        );
    }

    fn emitFunction(self: *Codegen, fn_id: FnId) !void {
        const f = &self.prog.functions.items[fn_id];
        self.cur_fn_id = fn_id;
        self.cur_ret_ty = f.ret_type;
        self.locals.clearRetainingCapacity();
        self.loops.clearRetainingCapacity();
        self.block_terminated = false;

        const ret_ir = try self.llvmType(f.ret_type);
        try self.wf("define internal {s} @fj_fn_{d}(ptr %ctx", .{ ret_ir, fn_id });
        for (f.params, 0..) |p, pi| {
            try self.wf(", {s} %arg.{d}", .{ try self.llvmType(p.ty), pi });
        }
        try self.w(") {\nentry:\n");

        // Allocate stack slots for parameters so they follow uniform local semantics.
        for (f.params, 0..) |p, pi| {
            const pty_ir = try self.llvmType(p.ty);
            const slot = try self.freshReg("param");
            try self.wf("  {s} = alloca {s}\n", .{ slot, pty_ir });
            try self.wf("  store {s} %arg.{d}, ptr {s}\n", .{ pty_ir, pi, slot });
            try self.locals.append(self.allocator, .{ .name = p.name, .ptr_reg = slot, .ty = p.ty });
        }

        try self.emitBlock(f.body);

        if (!self.block_terminated) {
            if (f.ret_type == .void_ty) {
                try self.w("  ret void\n");
            } else {
                try self.wf("  ret {s} zeroinitializer\n", .{ret_ir});
            }
        }
        try self.w("}\n\n");
    }

    fn emitFailAndReturn(self: *Codegen, status: u32, code_reg_or_lit: []const u8) !void {
        try self.wf("  call void @__fj_set_fail(ptr %ctx, i32 {d}, i16 {s})\n", .{ status, code_reg_or_lit });
        try self.emitAbortReturn();
    }

    fn emitAbortReturn(self: *Codegen) !void {
        if (self.cur_ret_ty == .void_ty) {
            try self.w("  ret void\n");
        } else {
            try self.wf("  ret {s} zeroinitializer\n", .{try self.llvmType(self.cur_ret_ty)});
        }
        self.block_terminated = true;
    }

    fn emitCheckCtxFailed(self: *Codegen) !void {
        const failed = try self.freshReg("failed");
        const abort_lbl = try self.freshLabel("abort");
        const cont_lbl = try self.freshLabel("cont");
        try self.wf("  {s} = call i1 @__fj_has_failed(ptr %ctx)\n", .{failed});
        try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ failed, abort_lbl, cont_lbl });
        try self.wf("{s}:\n", .{abort_lbl});
        try self.emitAbortReturn();
        try self.wf("{s}:\n", .{cont_lbl});
        self.block_terminated = false;
    }

    fn curMod(self: *const Codegen) *const Module {
        return &self.prog.modules.items[self.prog.functions.items[self.cur_fn_id].module_id];
    }

    fn emitBlock(self: *Codegen, block_node: NodeIndex) anyerror!void {
        const mod = self.curMod();
        const data = mod.tree.nodeData(block_node);
        const stmts = mod.tree.extraNodeSlice(data.lhs, data.rhs);

        const saved_locals = self.locals.items.len;
        defer self.locals.shrinkRetainingCapacity(saved_locals);

        for (stmts) |stmt| {
            if (self.block_terminated) break;
            try self.emitStmt(stmt);
        }
    }

    fn emitStmt(self: *Codegen, stmt: NodeIndex) anyerror!void {
        const mod = self.curMod();
        const tag = mod.tree.nodeTag(stmt);
        const tok = mod.tree.nodeMainToken(stmt);
        const data = mod.tree.nodeData(stmt);

        switch (tag) {
            .var_decl => {
                const extra = mod.tree.extraData(fujin_ast.ast.VarDeclExtra, data.lhs);
                const name = mod.tree.tokenSlice(extra.name_token);
                const var_ty = mod.node_types[stmt.idx()];
                const init_node: NodeIndex = @enumFromInt(data.rhs);
                const val = try self.emitExpr(init_node, var_ty);
                const ir_ty = try self.llvmType(var_ty);
                const slot = try self.freshReg("var");
                try self.wf("  {s} = alloca {s}\n", .{ slot, ir_ty });
                try self.wf("  store {s} {s}, ptr {s}\n", .{ ir_ty, val, slot });
                try self.locals.append(self.allocator, .{ .name = name, .ptr_reg = slot, .ty = var_ty });
            },
            .assign => {
                const op = mod.tree.tokenTag(tok);
                const lhs_node: NodeIndex = @enumFromInt(data.lhs);
                const rhs_node: NodeIndex = @enumFromInt(data.rhs);
                const ty = mod.node_types[stmt.idx()];
                const ir_ty = try self.llvmType(ty);

                // Evaluate address once (including bounds check on array index).
                const addr = try self.emitLValueAddr(lhs_node);

                if (op == .eq) {
                    const rhs_val = try self.emitExpr(rhs_node, ty);
                    try self.wf("  store {s} {s}, ptr {s}\n", .{ ir_ty, rhs_val, addr });
                } else {
                    const old_val = try self.freshReg("old");
                    try self.wf("  {s} = load {s}, ptr {s}\n", .{ old_val, ir_ty, addr });
                    const rhs_val = try self.emitExpr(rhs_node, ty);
                    const res = try self.emitCheckedAddSub(op == .plus_eq, ty, old_val, rhs_val);
                    try self.wf("  store {s} {s}, ptr {s}\n", .{ ir_ty, res, addr });
                }
            },
            .return_stmt => {
                const val_node: NodeIndex = @enumFromInt(data.lhs);
                if (val_node.isNone()) {
                    try self.w("  ret void\n");
                } else {
                    const val = try self.emitExpr(val_node, self.cur_ret_ty);
                    try self.wf("  ret {s} {s}\n", .{ try self.llvmType(self.cur_ret_ty), val });
                }
                self.block_terminated = true;
            },
            .break_stmt => {
                const loop = self.loops.items[self.loops.items.len - 1];
                try self.wf("  br label %{s}\n", .{loop.end_label});
                self.block_terminated = true;
            },
            .continue_stmt => {
                const loop = self.loops.items[self.loops.items.len - 1];
                try self.wf("  br label %{s}\n", .{loop.step_label});
                self.block_terminated = true;
            },
            .expr_stmt => {
                const expr_node: NodeIndex = @enumFromInt(data.lhs);
                _ = try self.emitExpr(expr_node, .none);
            },
            .if_stmt => {
                const cond_node: NodeIndex = @enumFromInt(data.lhs);
                const extra = mod.tree.extraData(fujin_ast.ast.IfStmtExtra, data.rhs);
                const cond_val = try self.emitExpr(cond_node, .bool_ty);

                const then_lbl = try self.freshLabel("if.then");
                const else_lbl = try self.freshLabel("if.else");
                const end_lbl = try self.freshLabel("if.end");

                if (extra.else_node.isNone()) {
                    try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ cond_val, then_lbl, end_lbl });
                    try self.wf("{s}:\n", .{then_lbl});
                    self.block_terminated = false;
                    try self.emitBlock(extra.then_block);
                    if (!self.block_terminated) {
                        try self.wf("  br label %{s}\n", .{end_lbl});
                    }
                    try self.wf("{s}:\n", .{end_lbl});
                    self.block_terminated = false;
                } else {
                    try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ cond_val, then_lbl, else_lbl });
                    try self.wf("{s}:\n", .{then_lbl});
                    self.block_terminated = false;
                    try self.emitBlock(extra.then_block);
                    const then_term = self.block_terminated;
                    if (!then_term) try self.wf("  br label %{s}\n", .{end_lbl});

                    try self.wf("{s}:\n", .{else_lbl});
                    self.block_terminated = false;
                    if (mod.tree.nodeTag(extra.else_node) == .if_stmt) {
                        try self.emitStmt(extra.else_node);
                    } else {
                        try self.emitBlock(extra.else_node);
                    }
                    const else_term = self.block_terminated;
                    if (!else_term) try self.wf("  br label %{s}\n", .{end_lbl});

                    if (then_term and else_term) {
                        self.block_terminated = true;
                    } else {
                        try self.wf("{s}:\n", .{end_lbl});
                        self.block_terminated = false;
                    }
                }
            },
            .match_stmt => {
                const subj_node: NodeIndex = @enumFromInt(data.lhs);
                const range = mod.tree.extraData(fujin_ast.ast.ExtraRange, data.rhs);
                const arm_nodes = mod.tree.extraNodeSlice(range.start, range.len);
                const union_ty = mod.node_types[subj_node.idx()];
                const base_node: NodeIndex = @enumFromInt(mod.tree.nodeData(subj_node).lhs);

                const uval = try self.emitExpr(base_node, union_ty);
                const tag_reg = try self.freshReg("match.tag");
                try self.wf("  {s} = extractvalue {s} {s}, 0\n", .{ tag_reg, try self.llvmType(union_ty), uval });

                const end_lbl = try self.freshLabel("match.end");
                const default_lbl = try self.freshLabel("match.unreach");

                const arm_labels = try self.arena().alloc([]const u8, arm_nodes.len);
                for (arm_nodes, 0..) |_, ai| {
                    arm_labels[ai] = try self.freshLabel("match.arm");
                }

                try self.wf("  switch i16 {s}, label %{s} [\n", .{ tag_reg, default_lbl });
                for (arm_nodes, 0..) |arm, ai| {
                    const tag_str = sema.stripQuotes(mod.tree.tokenSlice(mod.tree.nodeMainToken(arm)));
                    const variant = self.prog.type_pool.findUnionVariant(union_ty, tag_str).?;
                    try self.wf("    i16 {d}, label %{s}\n", .{ variant.tag_index, arm_labels[ai] });
                }
                try self.w("  ]\n");

                var all_term = true;
                for (arm_nodes, 0..) |arm, ai| {
                    try self.wf("{s}:\n", .{arm_labels[ai]});
                    self.block_terminated = false;
                    const arm_body: NodeIndex = @enumFromInt(mod.tree.nodeData(arm).lhs);
                    try self.emitBlock(arm_body);
                    if (!self.block_terminated) {
                        all_term = false;
                        try self.wf("  br label %{s}\n", .{end_lbl});
                    }
                }

                try self.wf("{s}:\n", .{default_lbl});
                try self.emitFailAndReturn(TxStatus.decode_error, "0");

                if (all_term) {
                    self.block_terminated = true;
                } else {
                    try self.wf("{s}:\n", .{end_lbl});
                    self.block_terminated = false;
                }
            },
            .for_range => {
                const extra = mod.tree.extraData(fujin_ast.ast.ForRangeExtra, data.lhs);
                const iter_name = mod.tree.tokenSlice(extra.iter_token);
                const lo = try self.emitExpr(extra.lo_expr, .u32_ty);
                const hi = try self.emitExpr(extra.hi_expr, .u32_ty);

                const iter_slot = try self.freshReg("for.i");
                try self.wf("  {s} = alloca i32\n", .{iter_slot});
                try self.wf("  store i32 {s}, ptr {s}\n", .{ lo, iter_slot });

                const cond_lbl = try self.freshLabel("for.cond");
                const body_lbl = try self.freshLabel("for.body");
                const step_lbl = try self.freshLabel("for.step");
                const end_lbl = try self.freshLabel("for.end");

                try self.wf("  br label %{s}\n", .{cond_lbl});
                try self.wf("{s}:\n", .{cond_lbl});
                const cur_i = try self.freshReg("for.cur");
                const cmp = try self.freshReg("for.cmp");
                try self.wf("  {s} = load i32, ptr {s}\n", .{ cur_i, iter_slot });
                try self.wf("  {s} = icmp ult i32 {s}, {s}\n", .{ cmp, cur_i, hi });
                try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ cmp, body_lbl, end_lbl });

                try self.wf("{s}:\n", .{body_lbl});
                self.block_terminated = false;

                const saved_locals = self.locals.items.len;
                try self.locals.append(self.allocator, .{ .name = iter_name, .ptr_reg = iter_slot, .ty = .u32_ty });
                try self.loops.append(self.allocator, .{ .step_label = step_lbl, .end_label = end_lbl });

                try self.emitBlock(@enumFromInt(data.rhs));

                _ = self.loops.pop();
                self.locals.shrinkRetainingCapacity(saved_locals);

                if (!self.block_terminated) {
                    try self.wf("  br label %{s}\n", .{step_lbl});
                }

                try self.wf("{s}:\n", .{step_lbl});
                const step_i = try self.freshReg("for.si");
                const next_i = try self.freshReg("for.next");
                try self.wf("  {s} = load i32, ptr {s}\n", .{ step_i, iter_slot });
                try self.wf("  {s} = add i32 {s}, 1\n", .{ next_i, step_i });
                try self.wf("  store i32 {s}, ptr {s}\n", .{ next_i, iter_slot });
                try self.wf("  br label %{s}\n", .{cond_lbl});

                try self.wf("{s}:\n", .{end_lbl});
                self.block_terminated = false;
            },
            else => {},
        }
    }

    fn emitLValueAddr(self: *Codegen, node: NodeIndex) anyerror![]const u8 {
        const mod = self.curMod();
        const tag = mod.tree.nodeTag(node);
        const tok = mod.tree.nodeMainToken(node);
        const data = mod.tree.nodeData(node);

        return switch (tag) {
            .ident => blk: {
                const name = mod.tree.tokenSlice(tok);
                const slot = self.findLocal(name).?;
                break :blk slot.ptr_reg;
            },
            .field_access => blk: {
                const base_node: NodeIndex = @enumFromInt(data.lhs);
                const field_name = mod.tree.tokenSlice(@enumFromInt(data.rhs));
                const base_ty = mod.node_types[base_node.idx()];
                const base_ptr = try self.emitLValueAddr(base_node);
                const found = self.prog.type_pool.findRecordField(base_ty, field_name).?;
                const gep = try self.freshReg("fgep");
                try self.wf("  {s} = getelementptr inbounds {s}, ptr {s}, i32 0, i32 {d}\n", .{
                    gep,
                    try self.llvmType(base_ty),
                    base_ptr,
                    found.index,
                });
                break :blk gep;
            },
            .index_access => blk: {
                const base_node: NodeIndex = @enumFromInt(data.lhs);
                const idx_node: NodeIndex = @enumFromInt(data.rhs);
                const base_ty = mod.node_types[base_node.idx()];
                const arr = self.prog.type_pool.get(base_ty).array;
                const base_ptr = try self.emitLValueAddr(base_node);
                const idx_val = try self.emitExpr(idx_node, .u32_ty);

                try self.emitBoundsCheck(idx_val, arr.len);

                const gep = try self.freshReg("igep");
                try self.wf("  {s} = getelementptr inbounds {s}, ptr {s}, i32 0, i32 {s}\n", .{
                    gep,
                    try self.llvmType(base_ty),
                    base_ptr,
                    idx_val,
                });
                break :blk gep;
            },
            else => unreachable,
        };
    }

    fn emitBoundsCheck(self: *Codegen, idx_val: []const u8, limit: u32) !void {
        const ok = try self.freshReg("bnd.ok");
        const ok_lbl = try self.freshLabel("bnd.pass");
        const fail_lbl = try self.freshLabel("bnd.fail");
        try self.wf("  {s} = icmp ult i32 {s}, {d}\n", .{ ok, idx_val, limit });
        try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ ok, ok_lbl, fail_lbl });
        try self.wf("{s}:\n", .{fail_lbl});
        try self.emitFailAndReturn(TxStatus.bounds, "0");
        try self.wf("{s}:\n", .{ok_lbl});
        self.block_terminated = false;
    }

    fn emitExpr(self: *Codegen, node: NodeIndex, target_ty: TypeId) anyerror![]const u8 {
        const mod = self.curMod();
        const tag = mod.tree.nodeTag(node);
        const tok = mod.tree.nodeMainToken(node);
        const data = mod.tree.nodeData(node);
        const expr_ty = mod.node_types[node.idx()];

        const raw_val: []const u8 = switch (tag) {
            .int_lit => blk: {
                const val = sema.parseIntLiteral(u128, mod.tree.tokenSlice(tok)) catch unreachable;
                break :blk try std.fmt.allocPrint(self.arena(), "{d}", .{val});
            },
            .bool_lit => if (mod.tree.tokenTag(tok) == .kw_true) "1" else "0",
            .null_lit => "zeroinitializer",
            .str_lit => blk: {
                const raw = sema.stripQuotes(mod.tree.tokenSlice(tok));
                const sinfo = self.prog.type_pool.get(expr_ty).string;
                const ir_ty = try self.llvmType(expr_ty);
                const slot = try self.freshReg("strlit");
                try self.wf("  {s} = alloca {s}\n", .{ slot, ir_ty });
                try self.wf("  store {s} zeroinitializer, ptr {s}\n", .{ ir_ty, slot });
                const len_ptr = try self.freshReg("strlen");
                try self.wf("  {s} = getelementptr inbounds {s}, ptr {s}, i32 0, i32 0\n", .{ len_ptr, ir_ty, slot });
                try self.wf("  store i32 {d}, ptr {s}\n", .{ raw.len, len_ptr });
                const buf_ptr = try self.freshReg("strbuf");
                try self.wf("  {s} = getelementptr inbounds {s}, ptr {s}, i32 0, i32 1\n", .{ buf_ptr, ir_ty, slot });
                for (raw, 0..) |b, bi| {
                    const bp = try self.freshReg("sb");
                    try self.wf("  {s} = getelementptr inbounds [{d} x i8], ptr {s}, i32 0, i32 {d}\n", .{ bp, sinfo.max_len, buf_ptr, bi });
                    try self.wf("  store i8 {d}, ptr {s}\n", .{ b, bp });
                }
                const loaded = try self.freshReg("strval");
                try self.wf("  {s} = load {s}, ptr {s}\n", .{ loaded, ir_ty, slot });
                break :blk loaded;
            },
            .ident => blk: {
                const name = mod.tree.tokenSlice(tok);
                const slot = self.findLocal(name).?;
                const loaded = try self.freshReg("ld");
                try self.wf("  {s} = load {s}, ptr {s}\n", .{ loaded, try self.llvmType(slot.ty), slot.ptr_reg });
                // If variable was narrowed from `T | null` to `T`, extract inner value (index 1).
                if (slot.ty != expr_ty and self.prog.type_pool.get(slot.ty) == .optional) {
                    const unwrapped = try self.freshReg("unw");
                    try self.wf("  {s} = extractvalue {s} {s}, 1\n", .{ unwrapped, try self.llvmType(slot.ty), loaded });
                    break :blk unwrapped;
                }
                break :blk loaded;
            },
            .unary => blk: {
                const op = mod.tree.tokenTag(tok);
                const operand: NodeIndex = @enumFromInt(data.lhs);
                const oval = try self.emitExpr(operand, expr_ty);
                const ir_ty = try self.llvmType(expr_ty);
                const res = try self.freshReg("un");
                switch (op) {
                    .bang => try self.wf("  {s} = xor i1 {s}, 1\n", .{ res, oval }),
                    .tilde => try self.wf("  {s} = xor {s} {s}, -1\n", .{ res, ir_ty, oval }),
                    .minus => {
                        // Checked negation: `0 - x` using `ssub.with.overflow`.
                        break :blk try self.emitCheckedAddSub(false, expr_ty, "0", oval);
                    },
                    else => unreachable,
                }
                break :blk res;
            },
            .binary => try self.emitBinaryExpr(node),
            .field_access => blk: {
                const base_node: NodeIndex = @enumFromInt(data.lhs);
                const field_name = mod.tree.tokenSlice(@enumFromInt(data.rhs));
                const base_ty = mod.node_types[base_node.idx()];
                const base_val = try self.emitExpr(base_node, base_ty);

                switch (self.prog.type_pool.get(base_ty)) {
                    .array => |a| break :blk try std.fmt.allocPrint(self.arena(), "{d}", .{a.len}),
                    .string => {
                        const res = try self.freshReg("slen");
                        try self.wf("  {s} = extractvalue {s} {s}, 0\n", .{ res, try self.llvmType(base_ty), base_val });
                        break :blk res;
                    },
                    .record => {
                        const found = self.prog.type_pool.findRecordField(base_ty, field_name).?;
                        const res = try self.freshReg("fld");
                        try self.wf("  {s} = extractvalue {s} {s}, {d}\n", .{ res, try self.llvmType(base_ty), base_val, found.index });
                        break :blk res;
                    },
                    .tagged_union => |u| {
                        const vidx = mod.narrowed_variant[node.idx()];
                        const variant = u.variants[vidx];
                        var field_idx: u32 = 0;
                        for (variant.fields, 0..) |vf, fi| {
                            if (std.mem.eql(u8, vf.name, field_name)) {
                                field_idx = @intCast(fi);
                                break;
                            }
                        }
                        const res = try self.freshReg("ufld");
                        try self.wf("  {s} = extractvalue {s} {s}, {d}, {d}\n", .{
                            res,
                            try self.llvmType(base_ty),
                            base_val,
                            vidx + 1,
                            field_idx,
                        });
                        break :blk res;
                    },
                    else => unreachable,
                }
            },
            .index_access => blk: {
                const base_node: NodeIndex = @enumFromInt(data.lhs);
                const idx_node: NodeIndex = @enumFromInt(data.rhs);
                const base_ty = mod.node_types[base_node.idx()];
                const arr = self.prog.type_pool.get(base_ty).array;
                const base_val = try self.emitExpr(base_node, base_ty);
                const idx_val = try self.emitExpr(idx_node, .u32_ty);

                try self.emitBoundsCheck(idx_val, arr.len);

                const tmp = try self.freshReg("arrtmp");
                const arr_ir = try self.llvmType(base_ty);
                try self.wf("  {s} = alloca {s}\n", .{ tmp, arr_ir });
                try self.wf("  store {s} {s}, ptr {s}\n", .{ arr_ir, base_val, tmp });
                const gep = try self.freshReg("arrgep");
                try self.wf("  {s} = getelementptr inbounds {s}, ptr {s}, i32 0, i32 {s}\n", .{ gep, arr_ir, tmp, idx_val });
                const res = try self.freshReg("arrelem");
                try self.wf("  {s} = load {s}, ptr {s}\n", .{ res, try self.llvmType(arr.elem), gep });
                break :blk res;
            },
            .call => try self.emitCallExpr(node),
            .record_lit => blk: {
                const ir_ty = try self.llvmType(expr_ty);
                const init_nodes = mod.tree.extraNodeSlice(data.lhs, data.rhs);
                var cur: []const u8 = "zeroinitializer";
                // Evaluate field initializers in source order (determinism.md).
                for (init_nodes) |inode| {
                    const fname = mod.tree.tokenSlice(mod.tree.nodeMainToken(inode));
                    const found = self.prog.type_pool.findRecordField(expr_ty, fname).?;
                    const val_node: NodeIndex = @enumFromInt(mod.tree.nodeData(inode).lhs);
                    const fval = try self.emitExpr(val_node, found.ty);
                    const next = try self.freshReg("rec");
                    try self.wf("  {s} = insertvalue {s} {s}, {s} {s}, {d}\n", .{
                        next,
                        ir_ty,
                        cur,
                        try self.llvmType(found.ty),
                        fval,
                        found.index,
                    });
                    cur = next;
                }
                break :blk cur;
            },
            .array_lit => blk: {
                const ir_ty = try self.llvmType(expr_ty);
                const arr = self.prog.type_pool.get(expr_ty).array;
                const elem_ir = try self.llvmType(arr.elem);
                const elems = mod.tree.extraNodeSlice(data.lhs, data.rhs);
                var cur: []const u8 = "zeroinitializer";
                for (elems, 0..) |enode, ei| {
                    const eval = try self.emitExpr(enode, arr.elem);
                    const next = try self.freshReg("arr");
                    try self.wf("  {s} = insertvalue {s} {s}, {s} {s}, {d}\n", .{ next, ir_ty, cur, elem_ir, eval, ei });
                    cur = next;
                }
                break :blk cur;
            },
            else => unreachable,
        };

        // Wrap `T` into `T | null` if target expects optional.
        if (!target_ty.isNone() and target_ty != expr_ty and self.prog.type_pool.get(target_ty) == .optional) {
            const opt_ir = try self.llvmType(target_ty);
            const inner_ir = try self.llvmType(expr_ty);
            const w0 = try self.freshReg("opt0");
            const w1 = try self.freshReg("opt1");
            try self.wf("  {s} = insertvalue {s} zeroinitializer, i1 1, 0\n", .{ w0, opt_ir });
            try self.wf("  {s} = insertvalue {s} {s}, {s} {s}, 1\n", .{ w1, opt_ir, w0, inner_ir, raw_val });
            return w1;
        }
        return raw_val;
    }

    fn emitBinaryExpr(self: *Codegen, node: NodeIndex) anyerror![]const u8 {
        const mod = self.curMod();
        const op = mod.tree.tokenTag(mod.tree.nodeMainToken(node));
        const data = mod.tree.nodeData(node);
        const lhs_node: NodeIndex = @enumFromInt(data.lhs);
        const rhs_node: NodeIndex = @enumFromInt(data.rhs);
        const lhs_ty = mod.node_types[lhs_node.idx()];

        // Short-circuit `&&` and `||`.
        if (op == .amp_amp or op == .pipe_pipe) {
            const lval = try self.emitExpr(lhs_node, .bool_ty);
            const rhs_lbl = try self.freshLabel("sc.rhs");
            const end_lbl = try self.freshLabel("sc.end");
            const res_slot = try self.freshReg("sc.slot");
            try self.wf("  {s} = alloca i1\n", .{res_slot});
            try self.wf("  store i1 {s}, ptr {s}\n", .{ lval, res_slot });
            if (op == .amp_amp) {
                try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ lval, rhs_lbl, end_lbl });
            } else {
                try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ lval, end_lbl, rhs_lbl });
            }
            try self.wf("{s}:\n", .{rhs_lbl});
            self.block_terminated = false;
            const rval = try self.emitExpr(rhs_node, .bool_ty);
            try self.wf("  store i1 {s}, ptr {s}\n", .{ rval, res_slot });
            try self.wf("  br label %{s}\n", .{end_lbl});
            try self.wf("{s}:\n", .{end_lbl});
            self.block_terminated = false;
            const res = try self.freshReg("sc.res");
            try self.wf("  {s} = load i1, ptr {s}\n", .{ res, res_slot });
            return res;
        }

        // Optional null comparison `x == null` / `x != null`.
        if ((op == .eq_eq or op == .bang_eq) and
            (mod.tree.nodeTag(lhs_node) == .null_lit or mod.tree.nodeTag(rhs_node) == .null_lit))
        {
            const opt_node = if (mod.tree.nodeTag(lhs_node) == .null_lit) rhs_node else lhs_node;
            const opt_ty = mod.node_types[opt_node.idx()];
            const opt_val = try self.emitExpr(opt_node, opt_ty);
            const present = try self.freshReg("opt.has");
            try self.wf("  {s} = extractvalue {s} {s}, 0\n", .{ present, try self.llvmType(opt_ty), opt_val });
            if (op == .bang_eq) return present;
            const is_null = try self.freshReg("opt.null");
            try self.wf("  {s} = xor i1 {s}, 1\n", .{ is_null, present });
            return is_null;
        }

        // Evaluate left-to-right.
        const lval = try self.emitExpr(lhs_node, lhs_ty);
        const rval = try self.emitExpr(rhs_node, mod.node_types[rhs_node.idx()]);
        const ir_ty = try self.llvmType(lhs_ty);

        switch (op) {
            .plus => return self.emitCheckedAddSub(true, lhs_ty, lval, rval),
            .minus => return self.emitCheckedAddSub(false, lhs_ty, lval, rval),
            .star => return self.emitCheckedMul(lhs_ty, lval, rval),
            .slash, .percent => return self.emitCheckedDivRem(op == .slash, lhs_ty, lval, rval),
            .amp, .caret, .pipe => {
                const res = try self.freshReg("bit");
                const mnem = switch (op) {
                    .amp => "and",
                    .caret => "xor",
                    .pipe => "or",
                    else => unreachable,
                };
                try self.wf("  {s} = {s} {s} {s}, {s}\n", .{ res, mnem, ir_ty, lval, rval });
                return res;
            },
            .shl, .shr => {
                const bits = lhs_ty.intBits();
                const ok = try self.freshReg("sh.ok");
                const ok_lbl = try self.freshLabel("sh.pass");
                const fail_lbl = try self.freshLabel("sh.fail");
                try self.wf("  {s} = icmp ult i32 {s}, {d}\n", .{ ok, rval, bits });
                try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ ok, ok_lbl, fail_lbl });
                try self.wf("{s}:\n", .{fail_lbl});
                try self.emitFailAndReturn(TxStatus.invalid_shift, "0");
                try self.wf("{s}:\n", .{ok_lbl});
                self.block_terminated = false;

                const sh_amt = try self.convertShiftCount(rval, lhs_ty);
                const res = try self.freshReg("sh");
                if (op == .shr) {
                    const mnem = if (lhs_ty.isSigned()) "ashr" else "lshr";
                    try self.wf("  {s} = {s} {s} {s}, {s}\n", .{ res, mnem, ir_ty, lval, sh_amt });
                    return res;
                }
                // Left shift: verify representability (`(lval << s) >> s == lval`).
                try self.wf("  {s} = shl {s} {s}, {s}\n", .{ res, ir_ty, lval, sh_amt });
                const back = try self.freshReg("sh.back");
                const back_mnem = if (lhs_ty.isSigned()) "ashr" else "lshr";
                try self.wf("  {s} = {s} {s} {s}, {s}\n", .{ back, back_mnem, ir_ty, res, sh_amt });
                const same = try self.freshReg("sh.same");
                const ov_ok = try self.freshLabel("sh.ovok");
                const ov_fail = try self.freshLabel("sh.ovfail");
                try self.wf("  {s} = icmp eq {s} {s}, {s}\n", .{ same, ir_ty, back, lval });
                try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ same, ov_ok, ov_fail });
                try self.wf("{s}:\n", .{ov_fail});
                try self.emitFailAndReturn(TxStatus.overflow, "0");
                try self.wf("{s}:\n", .{ov_ok});
                self.block_terminated = false;
                return res;
            },
            .lt, .le, .gt, .ge, .eq_eq, .bang_eq => {
                const res = try self.freshReg("cmp");
                const signed = lhs_ty.isSigned();
                const pred = switch (op) {
                    .lt => if (signed) "slt" else "ult",
                    .le => if (signed) "sle" else "ule",
                    .gt => if (signed) "sgt" else "ugt",
                    .ge => if (signed) "sge" else "uge",
                    .eq_eq => "eq",
                    .bang_eq => "ne",
                    else => unreachable,
                };
                try self.wf("  {s} = icmp {s} {s} {s}, {s}\n", .{ res, pred, ir_ty, lval, rval });
                return res;
            },
            else => unreachable,
        }
    }

    fn convertShiftCount(self: *Codegen, count_i32: []const u8, ty: TypeId) ![]const u8 {
        const bits = ty.intBits();
        if (bits == 32) return count_i32;
        const res = try self.freshReg("shc");
        const ir_ty = try self.llvmType(ty);
        if (bits < 32) {
            try self.wf("  {s} = trunc i32 {s} to {s}\n", .{ res, count_i32, ir_ty });
        } else {
            try self.wf("  {s} = zext i32 {s} to {s}\n", .{ res, count_i32, ir_ty });
        }
        return res;
    }

    fn emitCheckedAddSub(self: *Codegen, is_add: bool, ty: TypeId, lhs: []const u8, rhs: []const u8) ![]const u8 {
        const ir_ty = try self.llvmType(ty);
        const intr = if (is_add)
            (if (ty.isSigned()) "llvm.sadd.with.overflow" else "llvm.uadd.with.overflow")
        else
            (if (ty.isSigned()) "llvm.ssub.with.overflow" else "llvm.usub.with.overflow");

        const pair = try self.freshReg("ovp");
        const ov = try self.freshReg("ov");
        const val = try self.freshReg("ovv");
        const ok_lbl = try self.freshLabel("ov.ok");
        const fail_lbl = try self.freshLabel("ov.fail");

        try self.wf("  {s} = call {{ {s}, i1 }} @{s}.{s}({s} {s}, {s} {s})\n", .{ pair, ir_ty, intr, ir_ty, ir_ty, lhs, ir_ty, rhs });
        try self.wf("  {s} = extractvalue {{ {s}, i1 }} {s}, 1\n", .{ ov, ir_ty, pair });
        try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ ov, fail_lbl, ok_lbl });
        try self.wf("{s}:\n", .{fail_lbl});
        try self.emitFailAndReturn(TxStatus.overflow, "0");
        try self.wf("{s}:\n", .{ok_lbl});
        self.block_terminated = false;
        try self.wf("  {s} = extractvalue {{ {s}, i1 }} {s}, 0\n", .{ val, ir_ty, pair });
        return val;
    }

    fn emitCheckedMul(self: *Codegen, ty: TypeId, lhs: []const u8, rhs: []const u8) ![]const u8 {
        const ir_ty = try self.llvmType(ty);
        const intr = if (ty.isSigned()) "llvm.smul.with.overflow" else "llvm.umul.with.overflow";
        const pair = try self.freshReg("mp");
        const ov = try self.freshReg("mov");
        const val = try self.freshReg("mv");
        const ok_lbl = try self.freshLabel("mul.ok");
        const fail_lbl = try self.freshLabel("mul.fail");

        try self.wf("  {s} = call {{ {s}, i1 }} @{s}.{s}({s} {s}, {s} {s})\n", .{ pair, ir_ty, intr, ir_ty, ir_ty, lhs, ir_ty, rhs });
        try self.wf("  {s} = extractvalue {{ {s}, i1 }} {s}, 1\n", .{ ov, ir_ty, pair });
        try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ ov, fail_lbl, ok_lbl });
        try self.wf("{s}:\n", .{fail_lbl});
        try self.emitFailAndReturn(TxStatus.overflow, "0");
        try self.wf("{s}:\n", .{ok_lbl});
        self.block_terminated = false;
        try self.wf("  {s} = extractvalue {{ {s}, i1 }} {s}, 0\n", .{ val, ir_ty, pair });
        return val;
    }

    fn emitCheckedDivRem(self: *Codegen, is_div: bool, ty: TypeId, lhs: []const u8, rhs: []const u8) ![]const u8 {
        const ir_ty = try self.llvmType(ty);

        // 1. Check divisor == 0 -> DivZero
        const is_zero = try self.freshReg("dz");
        const nz_lbl = try self.freshLabel("div.nz");
        const dz_lbl = try self.freshLabel("div.zero");
        try self.wf("  {s} = icmp eq {s} {s}, 0\n", .{ is_zero, ir_ty, rhs });
        try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ is_zero, dz_lbl, nz_lbl });
        try self.wf("{s}:\n", .{dz_lbl});
        try self.emitFailAndReturn(TxStatus.div_zero, "0");
        try self.wf("{s}:\n", .{nz_lbl});
        self.block_terminated = false;

        // 2. For signed types, check `MIN_SIGNED / -1` -> Overflow
        if (ty.isSigned()) {
            const min_str = switch (ty) {
                .i8_ty => "-128",
                .i16_ty => "-32768",
                .i32_ty => "-2147483648",
                .i64_ty => "-9223372036854775808",
                .i128_ty => "-170141183460469231731687303715884105728",
                else => unreachable,
            };
            const c_min = try self.freshReg("dmin");
            const c_m1 = try self.freshReg("dm1");
            const c_ov = try self.freshReg("dov");
            const ok_lbl = try self.freshLabel("div.ok");
            const ov_lbl = try self.freshLabel("div.ov");
            try self.wf("  {s} = icmp eq {s} {s}, {s}\n", .{ c_min, ir_ty, lhs, min_str });
            try self.wf("  {s} = icmp eq {s} {s}, -1\n", .{ c_m1, ir_ty, rhs });
            try self.wf("  {s} = and i1 {s}, {s}\n", .{ c_ov, c_min, c_m1 });
            try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ c_ov, ov_lbl, ok_lbl });
            try self.wf("{s}:\n", .{ov_lbl});
            try self.emitFailAndReturn(TxStatus.overflow, "0");
            try self.wf("{s}:\n", .{ok_lbl});
            self.block_terminated = false;
        }

        // 3. Perform division/remainder (use self-contained 128-bit helper for i128).
        if (ty.intBits() == 128) {
            const helper = if (ty.isSigned()) "@__fj_sdivrem128" else "@__fj_udivrem128";
            const pair = try self.freshReg("dr128");
            const res = try self.freshReg("r128");
            try self.wf("  {s} = call {{ i128, i128 }} {s}(i128 {s}, i128 {s})\n", .{ pair, helper, lhs, rhs });
            try self.wf("  {s} = extractvalue {{ i128, i128 }} {s}, {d}\n", .{ res, pair, @as(u8, if (is_div) 0 else 1) });
            return res;
        }

        const mnem = if (is_div)
            (if (ty.isSigned()) "sdiv" else "udiv")
        else
            (if (ty.isSigned()) "srem" else "urem");
        const res = try self.freshReg("div");
        try self.wf("  {s} = {s} {s} {s}, {s}\n", .{ res, mnem, ir_ty, lhs, rhs });
        return res;
    }

    fn emitCallExpr(self: *Codegen, node: NodeIndex) anyerror![]const u8 {
        const mod = self.curMod();
        const data = mod.tree.nodeData(node);
        const range = mod.tree.extraData(fujin_ast.ast.ExtraRange, data.rhs);
        const args = mod.tree.extraNodeSlice(range.start, range.len);
        const target = mod.call_targets[node.idx()];

        switch (target) {
            .int_cast => |dst_ty| {
                const src_ty = mod.node_types[args[0].idx()];
                const src_val = try self.emitExpr(args[0], src_ty);
                return self.emitCheckedIntCast(src_val, src_ty, dst_ty);
            },
            .builtin => |b| switch (b) {
                .sender => {
                    const ptr = try self.freshReg("snd.p");
                    const val = try self.freshReg("snd");
                    try self.wf("  {s} = getelementptr inbounds %TxCtx, ptr %ctx, i32 0, i32 0\n", .{ptr});
                    try self.wf("  {s} = load i64, ptr {s}\n", .{ val, ptr });
                    return val;
                },
                .block_time => {
                    const ptr = try self.freshReg("bt.p");
                    const val = try self.freshReg("bt");
                    try self.wf("  {s} = getelementptr inbounds %TxCtx, ptr %ctx, i32 0, i32 1\n", .{ptr});
                    try self.wf("  {s} = load i64, ptr {s}\n", .{ val, ptr });
                    return val;
                },
                .reject => {
                    const code = try self.emitExpr(args[0], .u16_ty);
                    try self.emitFailAndReturn(TxStatus.user_reject, code);
                    return "";
                },
                .log => {
                    const payload_ty = mod.node_types[args[0].idx()];
                    _ = try self.emitExpr(args[0], payload_ty);
                    return "";
                },
                .emit => {
                    const to_val = try self.emitExpr(args[0], .address_ty);
                    const payload_ty = mod.node_types[args[1].idx()];
                    const payload_val = try self.emitExpr(args[1], payload_ty);
                    try self.requestEncoder(payload_ty);
                    try self.emitBufferedEmit(to_val, payload_ty, payload_val);
                    return "";
                },
                .mul_div => {
                    // Full 256-bit product / divisor would go here; placeholder checked 128-bit for now.
                    const a = try self.emitExpr(args[0], .u128_ty);
                    const b_val = try self.emitExpr(args[1], .u128_ty);
                    const d = try self.emitExpr(args[2], .u128_ty);
                    const prod = try self.emitCheckedMul(.u128_ty, a, b_val);
                    return self.emitCheckedDivRem(true, .u128_ty, prod, d);
                },
            },
            .user_fn => |callee_id| {
                const callee = &self.prog.functions.items[callee_id];
                const arg_vals = try self.arena().alloc([]const u8, args.len);
                for (args, callee.params, 0..) |anode, param, i| {
                    arg_vals[i] = try self.emitExpr(anode, param.ty);
                }

                const ret_ir = try self.llvmType(callee.ret_type);
                const res = if (callee.ret_type == .void_ty) "" else try self.freshReg("call");
                if (callee.ret_type == .void_ty) {
                    try self.wf("  call void @fj_fn_{d}(ptr %ctx", .{callee_id});
                } else {
                    try self.wf("  {s} = call {s} @fj_fn_{d}(ptr %ctx", .{ res, ret_ir, callee_id });
                }
                for (callee.params, arg_vals) |param, aval| {
                    try self.wf(", {s} {s}", .{ try self.llvmType(param.ty), aval });
                }
                try self.w(")\n");

                try self.emitCheckCtxFailed();
                return res;
            },
            .none => unreachable,
        }
    }

    fn emitCheckedIntCast(self: *Codegen, val: []const u8, src: TypeId, dst: TypeId) ![]const u8 {
        if (src == dst) return val;
        const src_bits = src.intBits();
        const dst_bits = dst.intBits();
        const src_ir = try self.llvmType(src);
        const dst_ir = try self.llvmType(dst);

        // Simple lossless widening: same signedness & dst_bits > src_bits, or unsigned -> wider signed.
        if (dst_bits > src_bits and (src.isSigned() == dst.isSigned() or (!src.isSigned() and dst.isSigned()))) {
            const res = try self.freshReg("cast");
            const op = if (src.isSigned()) "sext" else "zext";
            try self.wf("  {s} = {s} {s} {s} to {s}\n", .{ res, op, src_ir, val, dst_ir });
            return res;
        }

        // General range-checked cast via trunc/ext + roundtrip check.
        if (src.isSigned() and !dst.isSigned()) {
            const neg = try self.freshReg("cneg");
            const ok_lbl = try self.freshLabel("cast.nn");
            const fail_lbl = try self.freshLabel("cast.fail");
            try self.wf("  {s} = icmp slt {s} {s}, 0\n", .{ neg, src_ir, val });
            try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ neg, fail_lbl, ok_lbl });
            try self.wf("{s}:\n", .{fail_lbl});
            try self.emitFailAndReturn(TxStatus.overflow, "0");
            try self.wf("{s}:\n", .{ok_lbl});
            self.block_terminated = false;
        }

        const res = try self.freshReg("cast");
        if (dst_bits < src_bits) {
            try self.wf("  {s} = trunc {s} {s} to {s}\n", .{ res, src_ir, val, dst_ir });
            const back = try self.freshReg("cback");
            const ext = if (dst.isSigned()) "sext" else "zext";
            try self.wf("  {s} = {s} {s} {s} to {s}\n", .{ back, ext, dst_ir, res, src_ir });
            const ok = try self.freshReg("cok");
            const ok_lbl = try self.freshLabel("cast.ok");
            const fail_lbl = try self.freshLabel("cast.ov");
            try self.wf("  {s} = icmp eq {s} {s}, {s}\n", .{ ok, src_ir, back, val });
            try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ ok, ok_lbl, fail_lbl });
            try self.wf("{s}:\n", .{fail_lbl});
            try self.emitFailAndReturn(TxStatus.overflow, "0");
            try self.wf("{s}:\n", .{ok_lbl});
            self.block_terminated = false;
            return res;
        } else if (dst_bits > src_bits) {
            const ext = if (src.isSigned()) "sext" else "zext";
            try self.wf("  {s} = {s} {s} {s} to {s}\n", .{ res, ext, src_ir, val, dst_ir });
            return res;
        } else {
            // Same width, unsigned -> signed: check high bit is 0.
            if (!src.isSigned() and dst.isSigned()) {
                const neg = try self.freshReg("csign");
                const ok_lbl = try self.freshLabel("cast.sok");
                const fail_lbl = try self.freshLabel("cast.sov");
                try self.wf("  {s} = icmp slt {s} {s}, 0\n", .{ neg, src_ir, val });
                try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ neg, fail_lbl, ok_lbl });
                try self.wf("{s}:\n", .{fail_lbl});
                try self.emitFailAndReturn(TxStatus.overflow, "0");
                try self.wf("{s}:\n", .{ok_lbl});
                self.block_terminated = false;
            }
            return val;
        }
    }

    fn emitBufferedEmit(self: *Codegen, to_val: []const u8, payload_ty: TypeId, payload_val: []const u8) !void {
        const cnt_ptr = try self.freshReg("ecnt.p");
        const cnt = try self.freshReg("ecnt");
        const slot_ok = try self.freshReg("eslot.ok");
        const ok_lbl = try self.freshLabel("emit.ok");
        const fail_lbl = try self.freshLabel("emit.full");

        try self.wf("  {s} = getelementptr inbounds %TxCtx, ptr %ctx, i32 0, i32 4\n", .{cnt_ptr});
        try self.wf("  {s} = load i32, ptr {s}\n", .{ cnt, cnt_ptr });
        try self.wf("  {s} = icmp ult i32 {s}, 8\n", .{ slot_ok, cnt });
        try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ slot_ok, ok_lbl, fail_lbl });
        try self.wf("{s}:\n", .{fail_lbl});
        try self.emitFailAndReturn(TxStatus.out_of_space, "0");
        try self.wf("{s}:\n", .{ok_lbl});
        self.block_terminated = false;

        const used_ptr = try self.freshReg("eused.p");
        const used = try self.freshReg("eused");
        const buf_base = try self.freshReg("ebuf.b");
        const dst_ptr = try self.freshReg("edst");
        const rem = try self.freshReg("erem");
        const val_slot = try self.freshReg("eval.p");
        const ir_ty = try self.llvmType(payload_ty);

        try self.wf("  {s} = getelementptr inbounds %TxCtx, ptr %ctx, i32 0, i32 5\n", .{used_ptr});
        try self.wf("  {s} = load i32, ptr {s}\n", .{ used, used_ptr });
        try self.wf("  {s} = getelementptr inbounds %TxCtx, ptr %ctx, i32 0, i32 9, i32 0\n", .{buf_base});
        try self.wf("  {s} = getelementptr i8, ptr {s}, i32 {s}\n", .{ dst_ptr, buf_base, used });
        try self.wf("  {s} = sub i32 4096, {s}\n", .{ rem, used });
        try self.wf("  {s} = alloca {s}\n", .{ val_slot, ir_ty });
        try self.wf("  store {s} {s}, ptr {s}\n", .{ ir_ty, payload_val, val_slot });

        const written = try self.freshReg("ewrit");
        try self.wf("  {s} = call i32 @__fj_encode_{d}(ptr %ctx, ptr {s}, ptr {s}, i32 {s})\n", .{
            written,
            payload_ty.idx(),
            val_slot,
            dst_ptr,
            rem,
        });
        try self.emitCheckCtxFailed();

        const tgt_p = try self.freshReg("etgt.p");
        const off_p = try self.freshReg("eoff.p");
        const len_p = try self.freshReg("elen.p");
        const next_used = try self.freshReg("eused.n");
        const next_cnt = try self.freshReg("ecnt.n");
        try self.wf("  {s} = getelementptr inbounds %TxCtx, ptr %ctx, i32 0, i32 6, i32 {s}\n", .{ tgt_p, cnt });
        try self.wf("  store i64 {s}, ptr {s}\n", .{ to_val, tgt_p });
        try self.wf("  {s} = getelementptr inbounds %TxCtx, ptr %ctx, i32 0, i32 7, i32 {s}\n", .{ off_p, cnt });
        try self.wf("  store i32 {s}, ptr {s}\n", .{ used, off_p });
        try self.wf("  {s} = getelementptr inbounds %TxCtx, ptr %ctx, i32 0, i32 8, i32 {s}\n", .{ len_p, cnt });
        try self.wf("  store i32 {s}, ptr {s}\n", .{ written, len_p });
        try self.wf("  {s} = add i32 {s}, {s}\n", .{ next_used, used, written });
        try self.wf("  store i32 {s}, ptr {s}\n", .{ next_used, used_ptr });
        try self.wf("  {s} = add i32 {s}, 1\n", .{ next_cnt, cnt });
        try self.wf("  store i32 {s}, ptr {s}\n", .{ next_cnt, cnt_ptr });
    }

    // --- Canonical Wire Decoders & Encoders (`docs/lang/wire.md`) ---

    fn requestDecoder(self: *Codegen, ty: TypeId) !void {
        if (self.decoders_emitted.contains(ty)) return;
        try self.decoders_emitted.put(self.allocator, ty, {});
        try self.decoders_queue.append(self.allocator, ty);
    }

    fn requestEncoder(self: *Codegen, ty: TypeId) !void {
        if (self.encoders_emitted.contains(ty)) return;
        try self.encoders_emitted.put(self.allocator, ty, {});
        try self.encoders_queue.append(self.allocator, ty);
    }

    /// Signature: `define internal i32 @__fj_decode_<tid>(ptr %ctx, ptr %buf, i32 %len, ptr %out)`
    /// Returns bytes consumed; sets `%ctx.status = decode_error` on failure.
    fn emitDecoder(self: *Codegen, ty: TypeId) !void {
        self.cur_ret_ty = .u32_ty;
        const ir_ty = try self.llvmType(ty);
        try self.wf("define internal i32 @__fj_decode_{d}(ptr %ctx, ptr %buf, i32 %len, ptr %out) {{\nentry:\n", .{ty.idx()});
        self.block_terminated = false;

        switch (self.prog.type_pool.get(ty)) {
            .primitive => |p| {
                if (p == .bool_ty) {
                    try self.emitDecodeBoundsCheck("%len", "1");
                    const b = try self.freshReg("db");
                    const ok = try self.freshReg("dbok");
                    const ok_lbl = try self.freshLabel("db.ok");
                    const fail_lbl = try self.freshLabel("db.fail");
                    try self.wf("  {s} = load i8, ptr %buf, align 1\n", .{b});
                    try self.wf("  {s} = icmp ule i8 {s}, 1\n", .{ ok, b });
                    try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ ok, ok_lbl, fail_lbl });
                    try self.wf("{s}:\n", .{fail_lbl});
                    try self.emitFailAndReturn(TxStatus.decode_error, "0");
                    try self.wf("{s}:\n", .{ok_lbl});
                    const b1 = try self.freshReg("db1");
                    try self.wf("  {s} = trunc i8 {s} to i1\n", .{ b1, b });
                    try self.wf("  store i1 {s}, ptr %out\n", .{b1});
                    try self.w("  ret i32 1\n");
                } else {
                    const width = self.prog.type_pool.maxWireSize(ty);
                    const w_str = try std.fmt.allocPrint(self.arena(), "{d}", .{width});
                    try self.emitDecodeBoundsCheck("%len", w_str);
                    const v = try self.freshReg("dv");
                    try self.wf("  {s} = load {s}, ptr %buf, align 1\n", .{ v, ir_ty });
                    try self.wf("  store {s} {s}, ptr %out\n", .{ ir_ty, v });
                    try self.wf("  ret i32 {d}\n", .{width});
                }
            },
            .string => |s| {
                try self.emitDecodeBoundsCheck("%len", "4");
                const slen = try self.freshReg("dslen");
                try self.wf("  {s} = load i32, ptr %buf, align 1\n", .{slen});
                const cap_ok = try self.freshReg("dscap");
                const ok1 = try self.freshLabel("ds.ok1");
                const f1 = try self.freshLabel("ds.f1");
                try self.wf("  {s} = icmp ule i32 {s}, {d}\n", .{ cap_ok, slen, s.max_len });
                try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ cap_ok, ok1, f1 });
                try self.wf("{s}:\n", .{f1});
                try self.emitFailAndReturn(TxStatus.decode_error, "0");
                try self.wf("{s}:\n", .{ok1});
                const rem = try self.freshReg("dsrem");
                try self.wf("  {s} = sub i32 %len, 4\n", .{rem});
                try self.emitDecodeBoundsCheck(rem, slen);
                try self.wf("  store {s} zeroinitializer, ptr %out\n", .{ir_ty});
                const lp = try self.freshReg("dslp");
                const bp = try self.freshReg("dsbp");
                const srcp = try self.freshReg("dssrc");
                try self.wf("  {s} = getelementptr inbounds {s}, ptr %out, i32 0, i32 0\n", .{ lp, ir_ty });
                try self.wf("  store i32 {s}, ptr {s}\n", .{ slen, lp });
                try self.wf("  {s} = getelementptr inbounds {s}, ptr %out, i32 0, i32 1, i32 0\n", .{ bp, ir_ty });
                try self.wf("  {s} = getelementptr i8, ptr %buf, i32 4\n", .{srcp});
                try self.wf("  call void @__fj_copy_bytes(ptr {s}, ptr {s}, i32 {s})\n", .{ bp, srcp, slen });
                const total = try self.freshReg("dstot");
                try self.wf("  {s} = add i32 4, {s}\n", .{ total, slen });
                try self.wf("  ret i32 {s}\n", .{total});
            },
            .array => |a| {
                try self.requestDecoder(a.elem);
                const cur_slot = try self.freshReg("dacur");
                try self.wf("  {s} = alloca i32\n", .{cur_slot});
                try self.wf("  store i32 0, ptr {s}\n", .{cur_slot});
                for (0..a.len) |i| {
                    const cur = try self.freshReg("dac");
                    const rem = try self.freshReg("dar");
                    const sp = try self.freshReg("dasp");
                    const ep = try self.freshReg("daep");
                    const n = try self.freshReg("dan");
                    const nxt = try self.freshReg("danx");
                    try self.wf("  {s} = load i32, ptr {s}\n", .{ cur, cur_slot });
                    try self.wf("  {s} = sub i32 %len, {s}\n", .{ rem, cur });
                    try self.wf("  {s} = getelementptr i8, ptr %buf, i32 {s}\n", .{ sp, cur });
                    try self.wf("  {s} = getelementptr inbounds {s}, ptr %out, i32 0, i32 {d}\n", .{ ep, ir_ty, i });
                    try self.wf("  {s} = call i32 @__fj_decode_{d}(ptr %ctx, ptr {s}, i32 {s}, ptr {s})\n", .{ n, a.elem.idx(), sp, rem, ep });
                    try self.emitCheckCtxFailed();
                    try self.wf("  {s} = add i32 {s}, {s}\n", .{ nxt, cur, n });
                    try self.wf("  store i32 {s}, ptr {s}\n", .{ nxt, cur_slot });
                }
                const final_c = try self.freshReg("dafin");
                try self.wf("  {s} = load i32, ptr {s}\n", .{ final_c, cur_slot });
                try self.wf("  ret i32 {s}\n", .{final_c});
            },
            .optional => |o| {
                try self.requestDecoder(o.inner);
                try self.emitDecodeBoundsCheck("%len", "2");
                try self.wf("  store {s} zeroinitializer, ptr %out\n", .{ir_ty});
                const tag_val = try self.freshReg("dotag");
                try self.wf("  {s} = load i16, ptr %buf, align 1\n", .{tag_val});
                const is_null = try self.freshReg("donull");
                const is_some = try self.freshReg("dosome");
                const null_lbl = try self.freshLabel("do.null");
                const chk_lbl = try self.freshLabel("do.chk");
                const some_lbl = try self.freshLabel("do.some");
                const fail_lbl = try self.freshLabel("do.fail");
                try self.wf("  {s} = icmp eq i16 {s}, 0\n", .{ is_null, tag_val });
                try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ is_null, null_lbl, chk_lbl });
                try self.wf("{s}:\n", .{null_lbl});
                try self.w("  ret i32 2\n");
                try self.wf("{s}:\n", .{chk_lbl});
                try self.wf("  {s} = icmp eq i16 {s}, 1\n", .{ is_some, tag_val });
                try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ is_some, some_lbl, fail_lbl });
                try self.wf("{s}:\n", .{fail_lbl});
                try self.emitFailAndReturn(TxStatus.decode_error, "0");
                try self.wf("{s}:\n", .{some_lbl});
                const p0 = try self.freshReg("dop0");
                const p1 = try self.freshReg("dop1");
                const rem = try self.freshReg("dorem");
                const sp = try self.freshReg("dosp");
                const n = try self.freshReg("don");
                const tot = try self.freshReg("dotot");
                try self.wf("  {s} = getelementptr inbounds {s}, ptr %out, i32 0, i32 0\n", .{ p0, ir_ty });
                try self.wf("  store i1 1, ptr {s}\n", .{p0});
                try self.wf("  {s} = getelementptr inbounds {s}, ptr %out, i32 0, i32 1\n", .{ p1, ir_ty });
                try self.wf("  {s} = sub i32 %len, 2\n", .{rem});
                try self.wf("  {s} = getelementptr i8, ptr %buf, i32 2\n", .{sp});
                try self.wf("  {s} = call i32 @__fj_decode_{d}(ptr %ctx, ptr {s}, i32 {s}, ptr {s})\n", .{ n, o.inner.idx(), sp, rem, p1 });
                try self.emitCheckCtxFailed();
                try self.wf("  {s} = add i32 2, {s}\n", .{ tot, n });
                try self.wf("  ret i32 {s}\n", .{tot});
            },
            .record => |rec| {
                const cur_slot = try self.freshReg("drcur");
                try self.wf("  {s} = alloca i32\n", .{cur_slot});
                try self.wf("  store i32 0, ptr {s}\n", .{cur_slot});
                for (rec.fields, 0..) |f, fi| {
                    try self.requestDecoder(f.ty);
                    const cur = try self.freshReg("drc");
                    const rem = try self.freshReg("drr");
                    const sp = try self.freshReg("drsp");
                    const fp = try self.freshReg("drfp");
                    const n = try self.freshReg("drn");
                    const nxt = try self.freshReg("drnx");
                    try self.wf("  {s} = load i32, ptr {s}\n", .{ cur, cur_slot });
                    try self.wf("  {s} = sub i32 %len, {s}\n", .{ rem, cur });
                    try self.wf("  {s} = getelementptr i8, ptr %buf, i32 {s}\n", .{ sp, cur });
                    try self.wf("  {s} = getelementptr inbounds {s}, ptr %out, i32 0, i32 {d}\n", .{ fp, ir_ty, fi });
                    try self.wf("  {s} = call i32 @__fj_decode_{d}(ptr %ctx, ptr {s}, i32 {s}, ptr {s})\n", .{ n, f.ty.idx(), sp, rem, fp });
                    try self.emitCheckCtxFailed();
                    try self.wf("  {s} = add i32 {s}, {s}\n", .{ nxt, cur, n });
                    try self.wf("  store i32 {s}, ptr {s}\n", .{ nxt, cur_slot });
                }
                const final_c = try self.freshReg("drfin");
                try self.wf("  {s} = load i32, ptr {s}\n", .{ final_c, cur_slot });
                try self.wf("  ret i32 {s}\n", .{final_c});
            },
            .tagged_union => |u| {
                try self.emitDecodeBoundsCheck("%len", "2");
                try self.wf("  store {s} zeroinitializer, ptr %out\n", .{ir_ty});
                const tag_val = try self.freshReg("dutag");
                const tp = try self.freshReg("dutp");
                try self.wf("  {s} = load i16, ptr %buf, align 1\n", .{tag_val});
                try self.wf("  {s} = getelementptr inbounds {s}, ptr %out, i32 0, i32 0\n", .{ tp, ir_ty });
                try self.wf("  store i16 {s}, ptr {s}\n", .{ tag_val, tp });

                const fail_lbl = try self.freshLabel("du.fail");
                const v_labels = try self.arena().alloc([]const u8, u.variants.len);
                for (u.variants, 0..) |_, vi| v_labels[vi] = try self.freshLabel("du.v");

                try self.wf("  switch i16 {s}, label %{s} [\n", .{ tag_val, fail_lbl });
                for (u.variants, 0..) |v, vi| {
                    try self.wf("    i16 {d}, label %{s}\n", .{ v.tag_index, v_labels[vi] });
                }
                try self.w("  ]\n");

                for (u.variants, 0..) |v, vi| {
                    try self.wf("{s}:\n", .{v_labels[vi]});
                    self.block_terminated = false;
                    const cur_slot = try self.freshReg("ducur");
                    try self.wf("  {s} = alloca i32\n", .{cur_slot});
                    try self.wf("  store i32 2, ptr {s}\n", .{cur_slot});
                    for (v.fields, 0..) |f, fi| {
                        try self.requestDecoder(f.ty);
                        const cur = try self.freshReg("duc");
                        const rem = try self.freshReg("dur");
                        const sp = try self.freshReg("dusp");
                        const fp = try self.freshReg("dufp");
                        const n = try self.freshReg("dun");
                        const nxt = try self.freshReg("dunx");
                        try self.wf("  {s} = load i32, ptr {s}\n", .{ cur, cur_slot });
                        try self.wf("  {s} = sub i32 %len, {s}\n", .{ rem, cur });
                        try self.wf("  {s} = getelementptr i8, ptr %buf, i32 {s}\n", .{ sp, cur });
                        try self.wf("  {s} = getelementptr inbounds {s}, ptr %out, i32 0, i32 {d}, i32 {d}\n", .{ fp, ir_ty, vi + 1, fi });
                        try self.wf("  {s} = call i32 @__fj_decode_{d}(ptr %ctx, ptr {s}, i32 {s}, ptr {s})\n", .{ n, f.ty.idx(), sp, rem, fp });
                        try self.emitCheckCtxFailed();
                        try self.wf("  {s} = add i32 {s}, {s}\n", .{ nxt, cur, n });
                        try self.wf("  store i32 {s}, ptr {s}\n", .{ nxt, cur_slot });
                    }
                    const fin = try self.freshReg("dufin");
                    try self.wf("  {s} = load i32, ptr {s}\n", .{ fin, cur_slot });
                    try self.wf("  ret i32 {s}\n", .{fin});
                }

                try self.wf("{s}:\n", .{fail_lbl});
                try self.emitFailAndReturn(TxStatus.decode_error, "0");
            },
            .string_enum => |e| {
                try self.emitDecodeBoundsCheck("%len", "2");
                const v = try self.freshReg("de");
                const ok = try self.freshReg("deok");
                const ok_lbl = try self.freshLabel("de.ok");
                const fail_lbl = try self.freshLabel("de.fail");
                try self.wf("  {s} = load i16, ptr %buf, align 1\n", .{v});
                try self.wf("  {s} = icmp ult i16 {s}, {d}\n", .{ ok, v, e.tags.len });
                try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ ok, ok_lbl, fail_lbl });
                try self.wf("{s}:\n", .{fail_lbl});
                try self.emitFailAndReturn(TxStatus.decode_error, "0");
                try self.wf("{s}:\n", .{ok_lbl});
                try self.wf("  store i16 {s}, ptr %out\n", .{v});
                try self.w("  ret i32 2\n");
            },
        }
        try self.w("}\n\n");
    }

    fn emitDecodeBoundsCheck(self: *Codegen, avail: []const u8, need: []const u8) !void {
        const ok = try self.freshReg("dec.ok");
        const ok_lbl = try self.freshLabel("dec.pass");
        const fail_lbl = try self.freshLabel("dec.fail");
        try self.wf("  {s} = icmp uge i32 {s}, {s}\n", .{ ok, avail, need });
        try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ ok, ok_lbl, fail_lbl });
        try self.wf("{s}:\n", .{fail_lbl});
        try self.emitFailAndReturn(TxStatus.decode_error, "0");
        try self.wf("{s}:\n", .{ok_lbl});
        self.block_terminated = false;
    }

    /// Signature: `define internal i32 @__fj_encode_<tid>(ptr %ctx, ptr %val, ptr %dst, i32 %cap)`
    /// Returns bytes written; sets `%ctx.status = out_of_space` on overflow.
    fn emitEncoder(self: *Codegen, ty: TypeId) !void {
        self.cur_ret_ty = .u32_ty;
        const ir_ty = try self.llvmType(ty);
        try self.wf("define internal i32 @__fj_encode_{d}(ptr %ctx, ptr %val, ptr %dst, i32 %cap) {{\nentry:\n", .{ty.idx()});
        self.block_terminated = false;

        switch (self.prog.type_pool.get(ty)) {
            .primitive => |p| {
                if (p == .bool_ty) {
                    try self.emitEncodeBoundsCheck("%cap", "1");
                    const b1 = try self.freshReg("eb1");
                    const b8 = try self.freshReg("eb8");
                    try self.wf("  {s} = load i1, ptr %val\n", .{b1});
                    try self.wf("  {s} = zext i1 {s} to i8\n", .{ b8, b1 });
                    try self.wf("  store i8 {s}, ptr %dst, align 1\n", .{b8});
                    try self.w("  ret i32 1\n");
                } else {
                    const width = self.prog.type_pool.maxWireSize(ty);
                    const w_str = try std.fmt.allocPrint(self.arena(), "{d}", .{width});
                    try self.emitEncodeBoundsCheck("%cap", w_str);
                    const v = try self.freshReg("ev");
                    try self.wf("  {s} = load {s}, ptr %val\n", .{ v, ir_ty });
                    try self.wf("  store {s} {s}, ptr %dst, align 1\n", .{ ir_ty, v });
                    try self.wf("  ret i32 {d}\n", .{width});
                }
            },
            .string => {
                const lp = try self.freshReg("eslp");
                const slen = try self.freshReg("eslen");
                const tot = try self.freshReg("estot");
                try self.wf("  {s} = getelementptr inbounds {s}, ptr %val, i32 0, i32 0\n", .{ lp, ir_ty });
                try self.wf("  {s} = load i32, ptr {s}\n", .{ slen, lp });
                try self.wf("  {s} = add i32 4, {s}\n", .{ tot, slen });
                try self.emitEncodeBoundsCheck("%cap", tot);
                try self.wf("  store i32 {s}, ptr %dst, align 1\n", .{slen});
                const sp = try self.freshReg("essp");
                const dp = try self.freshReg("esdp");
                try self.wf("  {s} = getelementptr inbounds {s}, ptr %val, i32 0, i32 1, i32 0\n", .{ sp, ir_ty });
                try self.wf("  {s} = getelementptr i8, ptr %dst, i32 4\n", .{dp});
                try self.wf("  call void @__fj_copy_bytes(ptr {s}, ptr {s}, i32 {s})\n", .{ dp, sp, slen });
                try self.wf("  ret i32 {s}\n", .{tot});
            },
            .array => |a| {
                try self.requestEncoder(a.elem);
                const cur_slot = try self.freshReg("eacur");
                try self.wf("  {s} = alloca i32\n", .{cur_slot});
                try self.wf("  store i32 0, ptr {s}\n", .{cur_slot});
                for (0..a.len) |i| {
                    const cur = try self.freshReg("eac");
                    const rem = try self.freshReg("ear");
                    const dp = try self.freshReg("eadp");
                    const ep = try self.freshReg("eaep");
                    const n = try self.freshReg("ean");
                    const nxt = try self.freshReg("eanx");
                    try self.wf("  {s} = load i32, ptr {s}\n", .{ cur, cur_slot });
                    try self.wf("  {s} = sub i32 %cap, {s}\n", .{ rem, cur });
                    try self.wf("  {s} = getelementptr i8, ptr %dst, i32 {s}\n", .{ dp, cur });
                    try self.wf("  {s} = getelementptr inbounds {s}, ptr %val, i32 0, i32 {d}\n", .{ ep, ir_ty, i });
                    try self.wf("  {s} = call i32 @__fj_encode_{d}(ptr %ctx, ptr {s}, ptr {s}, i32 {s})\n", .{ n, a.elem.idx(), ep, dp, rem });
                    try self.emitCheckCtxFailed();
                    try self.wf("  {s} = add i32 {s}, {s}\n", .{ nxt, cur, n });
                    try self.wf("  store i32 {s}, ptr {s}\n", .{ nxt, cur_slot });
                }
                const fin = try self.freshReg("eafin");
                try self.wf("  {s} = load i32, ptr {s}\n", .{ fin, cur_slot });
                try self.wf("  ret i32 {s}\n", .{fin});
            },
            .optional => |o| {
                try self.requestEncoder(o.inner);
                try self.emitEncodeBoundsCheck("%cap", "2");
                const p0 = try self.freshReg("eop0");
                const has = try self.freshReg("eohas");
                const some_lbl = try self.freshLabel("eo.some");
                const null_lbl = try self.freshLabel("eo.null");
                try self.wf("  {s} = getelementptr inbounds {s}, ptr %val, i32 0, i32 0\n", .{ p0, ir_ty });
                try self.wf("  {s} = load i1, ptr {s}\n", .{ has, p0 });
                try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ has, some_lbl, null_lbl });
                try self.wf("{s}:\n", .{null_lbl});
                try self.w("  store i16 0, ptr %dst, align 1\n");
                try self.w("  ret i32 2\n");
                try self.wf("{s}:\n", .{some_lbl});
                try self.w("  store i16 1, ptr %dst, align 1\n");
                const p1 = try self.freshReg("eop1");
                const dp = try self.freshReg("eodp");
                const rem = try self.freshReg("eorem");
                const n = try self.freshReg("eon");
                const tot = try self.freshReg("eotot");
                try self.wf("  {s} = getelementptr inbounds {s}, ptr %val, i32 0, i32 1\n", .{ p1, ir_ty });
                try self.wf("  {s} = getelementptr i8, ptr %dst, i32 2\n", .{dp});
                try self.wf("  {s} = sub i32 %cap, 2\n", .{rem});
                try self.wf("  {s} = call i32 @__fj_encode_{d}(ptr %ctx, ptr {s}, ptr {s}, i32 {s})\n", .{ n, o.inner.idx(), p1, dp, rem });
                try self.emitCheckCtxFailed();
                try self.wf("  {s} = add i32 2, {s}\n", .{ tot, n });
                try self.wf("  ret i32 {s}\n", .{tot});
            },
            .record => |rec| {
                const cur_slot = try self.freshReg("ercur");
                try self.wf("  {s} = alloca i32\n", .{cur_slot});
                try self.wf("  store i32 0, ptr {s}\n", .{cur_slot});
                for (rec.fields, 0..) |f, fi| {
                    try self.requestEncoder(f.ty);
                    const cur = try self.freshReg("erc");
                    const rem = try self.freshReg("err");
                    const dp = try self.freshReg("erdp");
                    const fp = try self.freshReg("erfp");
                    const n = try self.freshReg("ern");
                    const nxt = try self.freshReg("ernx");
                    try self.wf("  {s} = load i32, ptr {s}\n", .{ cur, cur_slot });
                    try self.wf("  {s} = sub i32 %cap, {s}\n", .{ rem, cur });
                    try self.wf("  {s} = getelementptr i8, ptr %dst, i32 {s}\n", .{ dp, cur });
                    try self.wf("  {s} = getelementptr inbounds {s}, ptr %val, i32 0, i32 {d}\n", .{ fp, ir_ty, fi });
                    try self.wf("  {s} = call i32 @__fj_encode_{d}(ptr %ctx, ptr {s}, ptr {s}, i32 {s})\n", .{ n, f.ty.idx(), fp, dp, rem });
                    try self.emitCheckCtxFailed();
                    try self.wf("  {s} = add i32 {s}, {s}\n", .{ nxt, cur, n });
                    try self.wf("  store i32 {s}, ptr {s}\n", .{ nxt, cur_slot });
                }
                const fin = try self.freshReg("erfin");
                try self.wf("  {s} = load i32, ptr {s}\n", .{ fin, cur_slot });
                try self.wf("  ret i32 {s}\n", .{fin});
            },
            .tagged_union => |u| {
                try self.emitEncodeBoundsCheck("%cap", "2");
                const tp = try self.freshReg("eutp");
                const tag_val = try self.freshReg("eutag");
                try self.wf("  {s} = getelementptr inbounds {s}, ptr %val, i32 0, i32 0\n", .{ tp, ir_ty });
                try self.wf("  {s} = load i16, ptr {s}\n", .{ tag_val, tp });
                try self.wf("  store i16 {s}, ptr %dst, align 1\n", .{tag_val});

                const fail_lbl = try self.freshLabel("eu.fail");
                const v_labels = try self.arena().alloc([]const u8, u.variants.len);
                for (u.variants, 0..) |_, vi| v_labels[vi] = try self.freshLabel("eu.v");

                try self.wf("  switch i16 {s}, label %{s} [\n", .{ tag_val, fail_lbl });
                for (u.variants, 0..) |v, vi| {
                    try self.wf("    i16 {d}, label %{s}\n", .{ v.tag_index, v_labels[vi] });
                }
                try self.w("  ]\n");

                for (u.variants, 0..) |v, vi| {
                    try self.wf("{s}:\n", .{v_labels[vi]});
                    self.block_terminated = false;
                    const cur_slot = try self.freshReg("eucur");
                    try self.wf("  {s} = alloca i32\n", .{cur_slot});
                    try self.wf("  store i32 2, ptr {s}\n", .{cur_slot});
                    for (v.fields, 0..) |f, fi| {
                        try self.requestEncoder(f.ty);
                        const cur = try self.freshReg("euc");
                        const rem = try self.freshReg("eur");
                        const dp = try self.freshReg("eudp");
                        const fp = try self.freshReg("eufp");
                        const n = try self.freshReg("eun");
                        const nxt = try self.freshReg("eunx");
                        try self.wf("  {s} = load i32, ptr {s}\n", .{ cur, cur_slot });
                        try self.wf("  {s} = sub i32 %cap, {s}\n", .{ rem, cur });
                        try self.wf("  {s} = getelementptr i8, ptr %dst, i32 {s}\n", .{ dp, cur });
                        try self.wf("  {s} = getelementptr inbounds {s}, ptr %val, i32 0, i32 {d}, i32 {d}\n", .{ fp, ir_ty, vi + 1, fi });
                        try self.wf("  {s} = call i32 @__fj_encode_{d}(ptr %ctx, ptr {s}, ptr {s}, i32 {s})\n", .{ n, f.ty.idx(), fp, dp, rem });
                        try self.emitCheckCtxFailed();
                        try self.wf("  {s} = add i32 {s}, {s}\n", .{ nxt, cur, n });
                        try self.wf("  store i32 {s}, ptr {s}\n", .{ nxt, cur_slot });
                    }
                    const fin = try self.freshReg("eufin");
                    try self.wf("  {s} = load i32, ptr {s}\n", .{ fin, cur_slot });
                    try self.wf("  ret i32 {s}\n", .{fin});
                }

                try self.wf("{s}:\n", .{fail_lbl});
                try self.emitFailAndReturn(TxStatus.decode_error, "0");
            },
            .string_enum => {
                try self.emitEncodeBoundsCheck("%cap", "2");
                const v = try self.freshReg("ee");
                try self.wf("  {s} = load i16, ptr %val\n", .{v});
                try self.wf("  store i16 {s}, ptr %dst, align 1\n", .{v});
                try self.w("  ret i32 2\n");
            },
        }
        try self.w("}\n\n");
    }

    fn emitEncodeBoundsCheck(self: *Codegen, avail: []const u8, need: []const u8) !void {
        const ok = try self.freshReg("enc.ok");
        const ok_lbl = try self.freshLabel("enc.pass");
        const fail_lbl = try self.freshLabel("enc.fail");
        try self.wf("  {s} = icmp uge i32 {s}, {s}\n", .{ ok, avail, need });
        try self.wf("  br i1 {s}, label %{s}, label %{s}\n", .{ ok, ok_lbl, fail_lbl });
        try self.wf("{s}:\n", .{fail_lbl});
        try self.emitFailAndReturn(TxStatus.out_of_space, "0");
        try self.wf("{s}:\n", .{ok_lbl});
        self.block_terminated = false;
    }

    // --- Revolution Native Routine Entry Adapter ---

    fn emitMicrocoreEntry(self: *Codegen, proc_id: FnId, msg_ty: TypeId) !void {
        const msg_ir = try self.llvmType(msg_ty);
        try self.wf(
            \\define i64 @microcore_entry(ptr %memory, i64 %capacity) section ".text.microcore_entry" {{
            \\entry:
            \\  ; 1. Validate Revolution abi.rutine.Call size (64) & alignment (8)
            \\  %cap.ok = icmp eq i64 %capacity, 64
            \\  %addr.int = ptrtoint ptr %memory to i64
            \\  %addr.low = and i64 %addr.int, 7
            \\  %align.ok = icmp eq i64 %addr.low, 0
            \\  %hdr.ok = and i1 %cap.ok, %align.ok
            \\  br i1 %hdr.ok, label %check_call, label %invalid_cfg
            \\
            \\check_call:
            \\  %ver.p = getelementptr inbounds %RevCall, ptr %memory, i32 0, i32 0
            \\  %ver = load i16, ptr %ver.p, align 2
            \\  %bsz.p = getelementptr inbounds %RevCall, ptr %memory, i32 0, i32 1
            \\  %bsz = load i16, ptr %bsz.p, align 2
            \\  %ep.p = getelementptr inbounds %RevCall, ptr %memory, i32 0, i32 2
            \\  %ep = load i16, ptr %ep.p, align 2
            \\  %res.p = getelementptr inbounds %RevCall, ptr %memory, i32 0, i32 3
            \\  %res = load i16, ptr %res.p, align 2
            \\  %v1 = icmp eq i16 %ver, 1
            \\  %v2 = icmp eq i16 %bsz, 64
            \\  %v3 = icmp ne i16 %ep, 0
            \\  %v4 = icmp eq i16 %res, 0
            \\  %v12 = and i1 %v1, %v2
            \\  %v34 = and i1 %v3, %v4
            \\  %valid = and i1 %v12, %v34
            \\  br i1 %valid, label %fetch_block, label %invalid_cfg
            \\
            \\fetch_block:
            \\  %tok.p = getelementptr inbounds %RevCall, ptr %memory, i32 0, i32 4
            \\  %token = load ptr, ptr %tok.p, align 8
            \\  %ops.p = getelementptr inbounds %RevCall, ptr %memory, i32 0, i32 5
            \\  %ops = load ptr, ptr %ops.p, align 8
            \\  %msg.p = getelementptr inbounds %RevCall, ptr %memory, i32 0, i32 6
            \\  %blk_fn.p = getelementptr inbounds %RevOps, ptr %ops, i32 0, i32 4
            \\  %blk_fn = load ptr, ptr %blk_fn.p, align 8
            \\  %in_buf = call ptr %blk_fn(ptr %token, ptr %msg.p)
            \\  %in_null = icmp eq ptr %in_buf, null
            \\  br i1 %in_null, label %invalid_cfg, label %decode_input
            \\
            \\decode_input:
            \\  %ctx = alloca %TxCtx
            \\  call void @__fj_zero_bytes(ptr %ctx, i32 4256)
            \\  ; Populate ctx.sender from verified Call.message.source
            \\  %src.p = getelementptr inbounds %RevMsg, ptr %msg.p, i32 0, i32 0
            \\  %src16 = load i16, ptr %src.p, align 2
            \\  %src64 = zext i16 %src16 to i64
            \\  %ctx.snd = getelementptr inbounds %TxCtx, ptr %ctx, i32 0, i32 0
            \\  store i64 %src64, ptr %ctx.snd, align 8
            \\  ; Decode canonical input bytes with exact length check
            \\  %len.p = getelementptr inbounds %RevMsg, ptr %msg.p, i32 0, i32 8
            \\  %in_len = load i32, ptr %len.p, align 4
            \\  %decoded.slot = alloca {s}
            \\  %consumed = call i32 @__fj_decode_{d}(ptr %ctx, ptr %in_buf, i32 %in_len, ptr %decoded.slot)
            \\  %dec_failed = call i1 @__fj_has_failed(ptr %ctx)
            \\  %exact_len = icmp eq i32 %consumed, %in_len
            \\  %not_failed = xor i1 %dec_failed, 1
            \\  %dec_ok = and i1 %not_failed, %exact_len
            \\  br i1 %dec_ok, label %run_process, label %done_handled
            \\
            \\run_process:
            \\  %decoded.val = load {s}, ptr %decoded.slot
            \\  call void @fj_fn_{d}(ptr %ctx, {s} %decoded.val)
            \\  %proc_failed = call i1 @__fj_has_failed(ptr %ctx)
            \\  br i1 %proc_failed, label %done_handled, label %flush_emits
            \\
            \\flush_emits:
            \\  %ecnt.p = getelementptr inbounds %TxCtx, ptr %ctx, i32 0, i32 4
            \\  %ecnt = load i32, ptr %ecnt.p, align 4
            \\  %reg_fn.p = getelementptr inbounds %RevOps, ptr %ops, i32 0, i32 3
            \\  %reg_fn = load ptr, ptr %reg_fn.p, align 8
            \\  %snd_fn.p = getelementptr inbounds %RevOps, ptr %ops, i32 0, i32 0
            \\  %snd_fn = load ptr, ptr %snd_fn.p, align 8
            \\  %reqid.p = getelementptr inbounds %RevMsg, ptr %msg.p, i32 0, i32 4
            \\  %reqid = load i32, ptr %reqid.p, align 4
            \\  %out_msg = alloca %RevMsg
            \\  br label %flush_loop
            \\
            \\flush_loop:
            \\  %fi = phi i32 [ 0, %flush_emits ], [ %fi.next, %flush_body ]
            \\  %fcond = icmp ult i32 %fi, %ecnt
            \\  br i1 %fcond, label %flush_body, label %done_handled
            \\
            \\flush_body:
            \\  %t.p = getelementptr inbounds %TxCtx, ptr %ctx, i32 0, i32 6, i32 %fi
            \\  %t64 = load i64, ptr %t.p, align 8
            \\  %t16 = trunc i64 %t64 to i16
            \\  %o.p = getelementptr inbounds %TxCtx, ptr %ctx, i32 0, i32 7, i32 %fi
            \\  %off = load i32, ptr %o.p, align 4
            \\  %l.p = getelementptr inbounds %TxCtx, ptr %ctx, i32 0, i32 8, i32 %fi
            \\  %elen = load i32, ptr %l.p, align 4
            \\  %buf.b = getelementptr inbounds %TxCtx, ptr %ctx, i32 0, i32 9, i32 0
            \\  %ebuf = getelementptr i8, ptr %buf.b, i32 %off
            \\  %blkid = add i32 {d}, %fi
            \\  %reg_st = call i32 %reg_fn(ptr %token, i32 %blkid, ptr %ebuf, i32 %elen)
            \\  store %RevMsg zeroinitializer, ptr %out_msg
            \\  %om.tgt = getelementptr inbounds %RevMsg, ptr %out_msg, i32 0, i32 1
            \\  store i16 %t16, ptr %om.tgt, align 2
            \\  %om.kind = getelementptr inbounds %RevMsg, ptr %out_msg, i32 0, i32 2
            \\  store i16 {d}, ptr %om.kind, align 2
            \\  %om.req = getelementptr inbounds %RevMsg, ptr %out_msg, i32 0, i32 4
            \\  store i32 %reqid, ptr %om.req, align 4
            \\  %om.blk = getelementptr inbounds %RevMsg, ptr %out_msg, i32 0, i32 6
            \\  store i32 %blkid, ptr %om.blk, align 4
            \\  %om.len = getelementptr inbounds %RevMsg, ptr %out_msg, i32 0, i32 8
            \\  store i32 %elen, ptr %om.len, align 4
            \\  %snd_st = call i32 %snd_fn(ptr %token, ptr %out_msg)
            \\  %fi.next = add i32 %fi, 1
            \\  br label %flush_loop
            \\
            \\done_handled:
            \\  ret i64 1
            \\
            \\invalid_cfg:
            \\  ret i64 0
            \\}}
            \\
        , .{
            msg_ir,
            msg_ty.idx(),
            msg_ir,
            proc_id,
            msg_ir,
            self.options.reply_block_id_base,
            self.options.emit_kind,
        });
    }

    fn findLocal(self: *const Codegen, name: []const u8) ?LocalSlot {
        var i = self.locals.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.locals.items[i].name, name)) return self.locals.items[i];
        }
        return null;
    }
};
