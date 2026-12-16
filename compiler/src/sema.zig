const std = @import("std");
const fujin_ast = @import("ast");
const types = @import("types.zig");

const Ast = fujin_ast.Ast;
const Node = fujin_ast.Node;
const NodeIndex = fujin_ast.NodeIndex;
const TokenIndex = fujin_ast.TokenIndex;
const TypeId = types.TypeId;
const TypePool = types.TypePool;

pub const ModuleId = u32;
pub const FnId = u32;

pub const SemaError = error{
    ParseError,
    ImportError,
    ImportCycle,
    DuplicateSymbol,
    UnknownSymbol,
    UnknownType,
    TypeMismatch,
    InvalidLiteral,
    MissingProcessEntry,
    InvalidProcessSignature,
    RecursionForbidden,
    NonExhaustiveMatch,
    DuplicateMatchArm,
    InvalidMatchTarget,
    ImmutableAssignment,
    InvalidCall,
    InvalidFieldAccess,
    InvalidIndexAccess,
    MissingReturn,
    OutOfMemory,
};

pub const Builtin = enum {
    sender,
    block_time,
    emit,
    log,
    reject,
    mul_div,

    pub fn fromName(name: []const u8) ?Builtin {
        const map = std.StaticStringMap(Builtin).initComptime(.{
            .{ "sender", .sender },
            .{ "blockTime", .block_time },
            .{ "emit", .emit },
            .{ "log", .log },
            .{ "reject", .reject },
            .{ "mulDiv", .mul_div },
        });
        return map.get(name);
    }
};

pub const CallTarget = union(enum) {
    none,
    user_fn: FnId,
    builtin: Builtin,
    int_cast: TypeId,
};

pub const FnParam = struct {
    name: []const u8,
    ty: TypeId,
};

pub const FnDecl = struct {
    id: FnId,
    module_id: ModuleId,
    node: NodeIndex,
    name: []const u8,
    is_export: bool,
    params: []FnParam,
    ret_type: TypeId,
    body: NodeIndex,
    callees: std.ArrayList(FnId) = .empty,
};

pub const Module = struct {
    id: ModuleId,
    path: []const u8,
    source: []const u8,
    owns_source: bool,
    tree: Ast,

    /// Resolved types defined or imported into this module.
    type_scope: std.StringHashMapUnmanaged(TypeId) = .empty,
    /// Exported types from this module.
    exported_types: std.StringHashMapUnmanaged(TypeId) = .empty,
    /// Functions defined or imported into this module.
    fn_scope: std.StringHashMapUnmanaged(FnId) = .empty,
    /// Exported functions from this module.
    exported_fns: std.StringHashMapUnmanaged(FnId) = .empty,

    /// Side tables indexed by `NodeIndex`.
    node_types: []TypeId = &.{},
    call_targets: []CallTarget = &.{},
    /// For `.field_access` on a narrowed tagged-union variable inside a `match` arm,
    /// records the matched variant index (`0..variants.len-1`) or `std.math.maxInt(u16)` if normal.
    narrowed_variant: []u16 = &.{},

    pub fn deinit(self: *Module, allocator: std.mem.Allocator) void {
        self.tree.deinit(allocator);
        if (self.owns_source) allocator.free(self.source);
        allocator.free(self.path);
        self.type_scope.deinit(allocator);
        self.exported_types.deinit(allocator);
        self.fn_scope.deinit(allocator);
        self.exported_fns.deinit(allocator);
        if (self.node_types.len > 0) allocator.free(self.node_types);
        if (self.call_targets.len > 0) allocator.free(self.call_targets);
        if (self.narrowed_variant.len > 0) allocator.free(self.narrowed_variant);
    }
};

pub const Program = struct {
    allocator: std.mem.Allocator,
    type_pool: TypePool,
    modules: std.ArrayList(Module) = .empty,
    functions: std.ArrayList(FnDecl) = .empty,
    process_fn: ?FnId = null,
    error_message: ?[]u8 = null,

    pub fn deinit(self: *Program) void {
        for (self.modules.items) |*m| m.deinit(self.allocator);
        self.modules.deinit(self.allocator);
        for (self.functions.items) |*f| {
            self.allocator.free(f.params);
            f.callees.deinit(self.allocator);
        }
        self.functions.deinit(self.allocator);
        self.type_pool.deinit(self.allocator);
        if (self.error_message) |msg| self.allocator.free(msg);
    }

    pub fn setError(self: *Program, comptime fmt: []const u8, args: anytype) void {
        if (self.error_message) |old| self.allocator.free(old);
        self.error_message = std.fmt.allocPrint(self.allocator, fmt, args) catch null;
    }
};

pub const SourceLoader = struct {
    ctx: *anyopaque,
    loadFn: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]u8,
};

pub fn analyzeSource(
    allocator: std.mem.Allocator,
    root_path: []const u8,
    root_source: []const u8,
    loader: ?SourceLoader,
) SemaError!Program {
    var prog = Program{
        .allocator = allocator,
        .type_pool = try TypePool.init(allocator),
    };
    errdefer prog.deinit();

    var path_to_mod: std.StringHashMapUnmanaged(ModuleId) = .empty;
    defer path_to_mod.deinit(allocator);

    var visiting: std.ArrayList(ModuleId) = .empty;
    defer visiting.deinit(allocator);

    var checker = Checker{
        .prog = &prog,
        .loader = loader,
        .path_to_mod = &path_to_mod,
        .visiting = &visiting,
    };

    const root_mod_id = try checker.loadModule(root_path, root_source, false);
    try checker.resolveModuleDecls(root_mod_id);
    try checker.checkAllFunctions();
    try checker.checkNoRecursion();

    // Locate the single exported `process(msg: T)` entry in root module.
    const root_mod = &prog.modules.items[root_mod_id];
    if (root_mod.exported_fns.get("process")) |fn_id| {
        const f = &prog.functions.items[fn_id];
        if (f.params.len != 1 or f.ret_type != .void_ty) {
            prog.setError("`export function process` must take 1 parameter and return void", .{});
            return error.InvalidProcessSignature;
        }
        prog.process_fn = fn_id;
    } else {
        prog.setError("root contract module must export `function process(msg: T)`", .{});
        return error.MissingProcessEntry;
    }

    return prog;
}

const VarBinding = struct {
    name: []const u8,
    ty: TypeId,
    mutable: bool,
    /// If narrowed from `T | null` to `T` in current scope.
    narrowed_ty: TypeId = .none,
    /// If narrowed to a specific variant of a tagged union inside a `match` arm.
    narrowed_variant: ?u16 = null,
};

const Checker = struct {
    prog: *Program,
    loader: ?SourceLoader,
    path_to_mod: *std.StringHashMapUnmanaged(ModuleId),
    visiting: *std.ArrayList(ModuleId),

    fn loadModule(self: *Checker, path: []const u8, source: []const u8, owns_source: bool) SemaError!ModuleId {
        if (self.path_to_mod.get(path)) |existing| {
            for (self.visiting.items) |v| {
                if (v == existing) {
                    self.prog.setError("import cycle involving '{s}'", .{path});
                    return error.ImportCycle;
                }
            }
            return existing;
        }

        const alloc = self.prog.allocator;
        var tree = try fujin_ast.parse(alloc, source);
        if (tree.hasErrors()) {
            const first = tree.diagnostics.items[0];
            const loc = tree.tokenLocation(first.token);
            self.prog.setError("{s}:{d}:{d}: {s}", .{ path, loc.line, loc.column, first.message() });
            tree.deinit(alloc);
            return error.ParseError;
        }

        const mod_id: ModuleId = @intCast(self.prog.modules.items.len);
        const owned_path = try alloc.dupe(u8, path);
        errdefer alloc.free(owned_path);

        const node_count = tree.nodes.len;
        const node_types = try alloc.alloc(TypeId, node_count);
        @memset(node_types, .none);
        const call_targets = try alloc.alloc(CallTarget, node_count);
        @memset(call_targets, .none);
        const narrowed_variant = try alloc.alloc(u16, node_count);
        @memset(narrowed_variant, std.math.maxInt(u16));

        try self.prog.modules.append(alloc, .{
            .id = mod_id,
            .path = owned_path,
            .source = source,
            .owns_source = owns_source,
            .tree = tree,
            .node_types = node_types,
            .call_targets = call_targets,
            .narrowed_variant = narrowed_variant,
        });
        try self.path_to_mod.put(alloc, owned_path, mod_id);
        return mod_id;
    }

    fn resolveModuleDecls(self: *Checker, mod_id: ModuleId) SemaError!void {
        const alloc = self.prog.allocator;
        try self.visiting.append(alloc, mod_id);
        defer _ = self.visiting.pop();

        // 1. Process imports first.
        const decl_count = self.prog.modules.items[mod_id].tree.rootDecls().len;
        for (0..decl_count) |i| {
            const decl = self.prog.modules.items[mod_id].tree.rootDecls()[i];
            if (self.prog.modules.items[mod_id].tree.nodeTag(decl) != .import_decl) continue;

            const data = self.prog.modules.items[mod_id].tree.nodeData(decl);
            const raw_path = self.prog.modules.items[mod_id].tree.tokenSlice(@enumFromInt(data.rhs));
            const rel_path = stripQuotes(raw_path);
            const resolved_path = try resolveRelativePath(alloc, self.prog.modules.items[mod_id].path, rel_path);
            defer alloc.free(resolved_path);

            const target_mod_id = if (self.path_to_mod.get(resolved_path)) |existing| blk: {
                for (self.visiting.items) |v| {
                    if (v == existing) return error.ImportCycle;
                }
                break :blk existing;
            } else blk: {
                const loader = self.loader orelse {
                    self.prog.setError("cannot resolve import '{s}' without a source loader", .{rel_path});
                    return error.ImportError;
                };
                const dep_src = loader.loadFn(loader.ctx, alloc, resolved_path) catch {
                    self.prog.setError("failed to load imported module '{s}'", .{resolved_path});
                    return error.ImportError;
                };
                const dep_id = try self.loadModule(resolved_path, dep_src, true);
                try self.resolveModuleDecls(dep_id);
                break :blk dep_id;
            };

            const extra = self.prog.modules.items[mod_id].tree.extraData(fujin_ast.ast.ImportDeclExtra, data.lhs);
            const names = self.prog.modules.items[mod_id].tree.extraTokenSlice(extra.items_start, extra.items_len);
            for (names) |name_tok| {
                const name = self.prog.modules.items[mod_id].tree.tokenSlice(name_tok);
                if (self.prog.modules.items[target_mod_id].exported_types.get(name)) |tid| {
                    if (self.prog.modules.items[mod_id].type_scope.contains(name)) return error.DuplicateSymbol;
                    try self.prog.modules.items[mod_id].type_scope.put(alloc, name, tid);
                } else if (self.prog.modules.items[target_mod_id].exported_fns.get(name)) |fid| {
                    if (self.prog.modules.items[mod_id].fn_scope.contains(name)) return error.DuplicateSymbol;
                    try self.prog.modules.items[mod_id].fn_scope.put(alloc, name, fid);
                } else {
                    self.prog.setError("module '{s}' does not export '{s}'", .{ rel_path, name });
                    return error.UnknownSymbol;
                }
            }
        }

        // 2. Resolve type declarations in order.
        for (0..decl_count) |i| {
            const decl = self.prog.modules.items[mod_id].tree.rootDecls()[i];
            if (self.prog.modules.items[mod_id].tree.nodeTag(decl) != .type_decl) continue;

            const data = self.prog.modules.items[mod_id].tree.nodeData(decl);
            const extra = self.prog.modules.items[mod_id].tree.extraData(fujin_ast.ast.TypeDeclExtra, data.lhs);
            const name = self.prog.modules.items[mod_id].tree.tokenSlice(extra.name_token);
            if (self.prog.modules.items[mod_id].type_scope.contains(name)) {
                self.prog.setError("duplicate type '{s}'", .{name});
                return error.DuplicateSymbol;
            }
            const val_node: NodeIndex = @enumFromInt(data.rhs);
            const tid = try self.resolveTypeExpr(mod_id, val_node, name);
            try self.prog.modules.items[mod_id].type_scope.put(alloc, name, tid);
            if (extra.is_export != 0) {
                try self.prog.modules.items[mod_id].exported_types.put(alloc, name, tid);
            }
        }

        // 3. Register function signatures.
        for (0..decl_count) |i| {
            const decl = self.prog.modules.items[mod_id].tree.rootDecls()[i];
            if (self.prog.modules.items[mod_id].tree.nodeTag(decl) != .fn_decl) continue;

            const mod = &self.prog.modules.items[mod_id];
            const data = mod.tree.nodeData(decl);
            const extra = mod.tree.extraData(fujin_ast.ast.FnDeclExtra, data.lhs);
            const name = mod.tree.tokenSlice(extra.name_token);
            if (mod.fn_scope.contains(name)) {
                self.prog.setError("duplicate function '{s}'", .{name});
                return error.DuplicateSymbol;
            }

            const param_nodes = mod.tree.extraNodeSlice(extra.params_start, extra.params_len);
            const params = try alloc.alloc(FnParam, param_nodes.len);
            errdefer alloc.free(params);
            for (param_nodes, 0..) |pnode, pi| {
                const pname = mod.tree.tokenSlice(mod.tree.nodeMainToken(pnode));
                const ptype_node: NodeIndex = @enumFromInt(mod.tree.nodeData(pnode).lhs);
                const pty = try self.resolveTypeExpr(mod_id, ptype_node, null);
                params[pi] = .{ .name = pname, .ty = pty };
            }

            const ret_ty: TypeId = if (extra.ret_type.isNone())
                .void_ty
            else
                try self.resolveTypeExpr(mod_id, extra.ret_type, null);

            const fn_id: FnId = @intCast(self.prog.functions.items.len);
            try self.prog.functions.append(alloc, .{
                .id = fn_id,
                .module_id = mod_id,
                .node = decl,
                .name = name,
                .is_export = extra.is_export != 0,
                .params = params,
                .ret_type = ret_ty,
                .body = @enumFromInt(data.rhs),
            });

            try self.prog.modules.items[mod_id].fn_scope.put(alloc, name, fn_id);
            if (extra.is_export != 0) {
                try self.prog.modules.items[mod_id].exported_fns.put(alloc, name, fn_id);
            }
        }
    }

    fn resolveTypeExpr(self: *Checker, mod_id: ModuleId, node: NodeIndex, decl_name: ?[]const u8) SemaError!TypeId {
        const alloc = self.prog.allocator;
        const mod = &self.prog.modules.items[mod_id];
        const tag = mod.tree.nodeTag(node);
        const tok = mod.tree.nodeMainToken(node);
        const data = mod.tree.nodeData(node);

        return switch (tag) {
            .type_ident => blk: {
                const name = mod.tree.tokenSlice(tok);
                if (TypeId.fromPrimitiveName(name)) |p| break :blk p;
                if (mod.type_scope.get(name)) |tid| break :blk tid;
                self.prog.setError("unknown type '{s}'", .{name});
                return error.UnknownType;
            },
            .type_string => blk: {
                const len = try self.evalConstU32(mod_id, @enumFromInt(data.lhs));
                if (len == 0) return error.InvalidLiteral;
                break :blk try self.prog.type_pool.internString(alloc, len);
            },
            .type_array => blk: {
                const elem = try self.resolveTypeExpr(mod_id, @enumFromInt(data.lhs), null);
                const len = try self.evalConstU32(mod_id, @enumFromInt(data.rhs));
                if (len == 0) return error.InvalidLiteral;
                break :blk try self.prog.type_pool.internArray(alloc, elem, len);
            },
            .type_record => blk: {
                const field_nodes = mod.tree.extraNodeSlice(data.lhs, data.rhs);
                var fields: std.ArrayList(types.RecordField) = .empty;
                defer fields.deinit(alloc);
                for (field_nodes) |fnode| {
                    const fname = mod.tree.tokenSlice(mod.tree.nodeMainToken(fnode));
                    const fty = try self.resolveTypeExpr(mod_id, @enumFromInt(mod.tree.nodeData(fnode).lhs), null);
                    try fields.append(alloc, .{ .name = fname, .ty = fty });
                }
                break :blk try self.prog.type_pool.addRecord(alloc, decl_name orelse "anon_record", fields.items);
            },
            .type_union => blk: {
                const var_nodes = mod.tree.extraNodeSlice(data.lhs, data.rhs);
                // Case 1: Optional `T | null` (or `null | T`)
                if (var_nodes.len == 2) {
                    if (mod.tree.nodeTag(var_nodes[1]) == .type_null) {
                        const inner = try self.resolveTypeExpr(mod_id, var_nodes[0], null);
                        break :blk try self.prog.type_pool.internOptional(alloc, inner);
                    }
                    if (mod.tree.nodeTag(var_nodes[0]) == .type_null) {
                        const inner = try self.resolveTypeExpr(mod_id, var_nodes[1], null);
                        break :blk try self.prog.type_pool.internOptional(alloc, inner);
                    }
                }
                // Case 2: String literal enum `"a" | "b"`
                if (mod.tree.nodeTag(var_nodes[0]) == .type_str_lit) {
                    var tags: std.ArrayList([]const u8) = .empty;
                    defer tags.deinit(alloc);
                    for (var_nodes) |vn| {
                        if (mod.tree.nodeTag(vn) != .type_str_lit) return error.TypeMismatch;
                        try tags.append(alloc, stripQuotes(mod.tree.tokenSlice(mod.tree.nodeMainToken(vn))));
                    }
                    break :blk try self.prog.type_pool.addStringEnum(alloc, decl_name orelse "anon_enum", tags.items);
                }
                // Case 3: Tagged union `{ kind: "a", ... } | { kind: "b", ... }`
                var variants: std.ArrayList(types.UnionVariant) = .empty;
                errdefer {
                    for (variants.items) |v| alloc.free(v.fields);
                    variants.deinit(alloc);
                }
                for (var_nodes, 0..) |vn, vi| {
                    if (mod.tree.nodeTag(vn) != .type_record) return error.TypeMismatch;
                    const rdata = mod.tree.nodeData(vn);
                    const fnodes = mod.tree.extraNodeSlice(rdata.lhs, rdata.rhs);
                    var tag_name: ?[]const u8 = null;
                    var vfields: std.ArrayList(types.RecordField) = .empty;
                    defer vfields.deinit(alloc);

                    for (fnodes) |fn_node| {
                        const fname = mod.tree.tokenSlice(mod.tree.nodeMainToken(fn_node));
                        const ftype_node: NodeIndex = @enumFromInt(mod.tree.nodeData(fn_node).lhs);
                        if (std.mem.eql(u8, fname, "kind") and mod.tree.nodeTag(ftype_node) == .type_str_lit) {
                            tag_name = stripQuotes(mod.tree.tokenSlice(mod.tree.nodeMainToken(ftype_node)));
                        } else {
                            const fty = try self.resolveTypeExpr(mod_id, ftype_node, null);
                            try vfields.append(alloc, .{ .name = fname, .ty = fty });
                        }
                    }
                    const tn = tag_name orelse {
                        self.prog.setError("tagged union variant must have `kind: \"...\"` field", .{});
                        return error.TypeMismatch;
                    };
                    try variants.append(alloc, .{
                        .tag_name = tn,
                        .tag_index = @intCast(vi),
                        .fields = try alloc.dupe(types.RecordField, vfields.items),
                    });
                }
                const id = try self.prog.type_pool.addTaggedUnion(alloc, decl_name orelse "anon_union", variants.items);
                variants.deinit(alloc);
                break :blk id;
            },
            else => return error.UnknownType,
        };
    }

    fn evalConstU32(self: *Checker, mod_id: ModuleId, node: NodeIndex) SemaError!u32 {
        const mod = &self.prog.modules.items[mod_id];
        if (mod.tree.nodeTag(node) != .int_lit) return error.InvalidLiteral;
        const text = mod.tree.tokenSlice(mod.tree.nodeMainToken(node));
        return parseIntLiteral(u32, text) catch return error.InvalidLiteral;
    }

    fn checkAllFunctions(self: *Checker) SemaError!void {
        for (0..self.prog.functions.items.len) |fi| {
            try self.checkFunction(@intCast(fi));
        }
    }

    fn checkFunction(self: *Checker, fn_id: FnId) SemaError!void {
        const alloc = self.prog.allocator;
        const f = &self.prog.functions.items[fn_id];
        var env: std.ArrayList(VarBinding) = .empty;
        defer env.deinit(alloc);

        for (f.params) |p| {
            try env.append(alloc, .{
                .name = p.name,
                .ty = p.ty,
                .mutable = false,
            });
        }

        const returned = try self.checkBlock(fn_id, f.body, &env);
        if (f.ret_type != .void_ty and !returned) {
            self.prog.setError("function '{s}' may exit without returning a value", .{f.name});
            return error.MissingReturn;
        }
    }

    /// Returns true if all control paths through this block return or reject.
    fn checkBlock(self: *Checker, fn_id: FnId, block_node: NodeIndex, env: *std.ArrayList(VarBinding)) SemaError!bool {
        const mod_id = self.prog.functions.items[fn_id].module_id;
        const mod = &self.prog.modules.items[mod_id];
        const data = mod.tree.nodeData(block_node);
        const stmts = mod.tree.extraNodeSlice(data.lhs, data.rhs);

        const saved_len = env.items.len;
        defer env.shrinkRetainingCapacity(saved_len);

        var always_exits = false;
        for (stmts) |stmt| {
            const exits = try self.checkStmt(fn_id, stmt, env);
            if (exits) always_exits = true;
        }
        return always_exits;
    }

    fn checkStmt(self: *Checker, fn_id: FnId, stmt: NodeIndex, env: *std.ArrayList(VarBinding)) SemaError!bool {
        const alloc = self.prog.allocator;
        const f = &self.prog.functions.items[fn_id];
        const mod_id = f.module_id;
        const mod = &self.prog.modules.items[mod_id];
        const tag = mod.tree.nodeTag(stmt);
        const tok = mod.tree.nodeMainToken(stmt);
        const data = mod.tree.nodeData(stmt);

        switch (tag) {
            .var_decl => {
                const extra = mod.tree.extraData(fujin_ast.ast.VarDeclExtra, data.lhs);
                const name = mod.tree.tokenSlice(extra.name_token);
                const init_node: NodeIndex = @enumFromInt(data.rhs);
                const annotated: TypeId = if (extra.type_node.isNone())
                    .none
                else
                    try self.resolveTypeExpr(mod_id, extra.type_node, null);

                const resolved_ty = try self.checkExpr(fn_id, init_node, annotated, env);
                if (resolved_ty == .void_ty or resolved_ty.isNone()) return error.TypeMismatch;
                mod.node_types[stmt.idx()] = resolved_ty;

                try env.append(alloc, .{
                    .name = name,
                    .ty = resolved_ty,
                    .mutable = mod.tree.tokenTag(tok) == .kw_let,
                });
                return false;
            },
            .assign => {
                const lhs_node: NodeIndex = @enumFromInt(data.lhs);
                const rhs_node: NodeIndex = @enumFromInt(data.rhs);
                const lhs_ty = try self.checkExpr(fn_id, lhs_node, .none, env);
                // Check mutability of root binding.
                if (self.rootIdentName(mod_id, lhs_node)) |root_name| {
                    if (findVarMut(env, root_name)) |binding| {
                        if (!binding.mutable) {
                            self.prog.setError("cannot assign to immutable `const` variable '{s}'", .{root_name});
                            return error.ImmutableAssignment;
                        }
                        // Clear narrowing on reassignment.
                        binding.narrowed_ty = .none;
                        binding.narrowed_variant = null;
                    }
                }
                _ = try self.checkExpr(fn_id, rhs_node, lhs_ty, env);
                mod.node_types[stmt.idx()] = lhs_ty;
                return false;
            },
            .return_stmt => {
                const val_node: NodeIndex = @enumFromInt(data.lhs);
                if (val_node.isNone()) {
                    if (f.ret_type != .void_ty) return error.TypeMismatch;
                } else {
                    if (f.ret_type == .void_ty) return error.TypeMismatch;
                    _ = try self.checkExpr(fn_id, val_node, f.ret_type, env);
                }
                return true;
            },
            .break_stmt, .continue_stmt => return false,
            .expr_stmt => {
                const expr_node: NodeIndex = @enumFromInt(data.lhs);
                _ = try self.checkExpr(fn_id, expr_node, .none, env);
                // `reject(code)` terminates execution on this path.
                if (mod.tree.nodeTag(expr_node) == .call) {
                    if (mod.call_targets[expr_node.idx()] == .builtin and
                        mod.call_targets[expr_node.idx()].builtin == .reject)
                    {
                        return true;
                    }
                }
                return false;
            },
            .if_stmt => {
                const cond_node: NodeIndex = @enumFromInt(data.lhs);
                const extra = mod.tree.extraData(fujin_ast.ast.IfStmtExtra, data.rhs);
                const cond_ty = try self.checkExpr(fn_id, cond_node, .bool_ty, env);
                if (cond_ty != .bool_ty) return error.TypeMismatch;

                // Detect `x == null` or `x != null` for flow-narrowing.
                const null_check = detectNullCheck(mod, cond_node);

                const then_exits = blk: {
                    if (null_check) |nc| {
                        if (!nc.is_eq_null) {
                            if (findVarMut(env, nc.var_name)) |b| {
                                if (self.prog.type_pool.get(b.ty) == .optional) {
                                    const prev = b.narrowed_ty;
                                    b.narrowed_ty = self.prog.type_pool.get(b.ty).optional.inner;
                                    defer b.narrowed_ty = prev;
                                    break :blk try self.checkBlock(fn_id, extra.then_block, env);
                                }
                            }
                        }
                    }
                    break :blk try self.checkBlock(fn_id, extra.then_block, env);
                };

                // If `if (x == null) { return/reject }` has no else, narrow `x` for the rest of the block!
                if (extra.else_node.isNone()) {
                    if (then_exits) {
                        if (null_check) |nc| {
                            if (nc.is_eq_null) {
                                if (findVarMut(env, nc.var_name)) |b| {
                                    if (self.prog.type_pool.get(b.ty) == .optional) {
                                        b.narrowed_ty = self.prog.type_pool.get(b.ty).optional.inner;
                                    }
                                }
                            }
                        }
                    }
                    return false;
                }

                const else_exits = if (mod.tree.nodeTag(extra.else_node) == .if_stmt)
                    try self.checkStmt(fn_id, extra.else_node, env)
                else
                    try self.checkBlock(fn_id, extra.else_node, env);

                return then_exits and else_exits;
            },
            .match_stmt => {
                const subj_node: NodeIndex = @enumFromInt(data.lhs);
                const range = mod.tree.extraData(fujin_ast.ast.ExtraRange, data.rhs);
                const arm_nodes = mod.tree.extraNodeSlice(range.start, range.len);

                // Expect `match (v.kind)` where `v` is a tagged union variable.
                if (mod.tree.nodeTag(subj_node) != .field_access) return error.InvalidMatchTarget;
                const sdata = mod.tree.nodeData(subj_node);
                const field_name = mod.tree.tokenSlice(@enumFromInt(sdata.rhs));
                if (!std.mem.eql(u8, field_name, "kind")) return error.InvalidMatchTarget;

                const base_node: NodeIndex = @enumFromInt(sdata.lhs);
                const union_ty = try self.checkExpr(fn_id, base_node, .none, env);
                mod.node_types[subj_node.idx()] = union_ty;
                const union_info = switch (self.prog.type_pool.get(union_ty)) {
                    .tagged_union => |u| u,
                    else => return error.InvalidMatchTarget,
                };

                const subj_var_name = if (mod.tree.nodeTag(base_node) == .ident)
                    mod.tree.tokenSlice(mod.tree.nodeMainToken(base_node))
                else
                    null;

                const seen = try alloc.alloc(bool, union_info.variants.len);
                defer alloc.free(seen);
                @memset(seen, false);

                var all_arms_exit = arm_nodes.len > 0;
                for (arm_nodes) |arm| {
                    const tag_str = stripQuotes(mod.tree.tokenSlice(mod.tree.nodeMainToken(arm)));
                    const variant = self.prog.type_pool.findUnionVariant(union_ty, tag_str) orelse {
                        self.prog.setError("unknown variant '{s}' in match", .{tag_str});
                        return error.InvalidMatchTarget;
                    };
                    if (seen[variant.tag_index]) return error.DuplicateMatchArm;
                    seen[variant.tag_index] = true;

                    const arm_body: NodeIndex = @enumFromInt(mod.tree.nodeData(arm).lhs);
                    const arm_exits = blk: {
                        if (subj_var_name) |vname| {
                            if (findVarMut(env, vname)) |b| {
                                const prev = b.narrowed_variant;
                                b.narrowed_variant = variant.tag_index;
                                defer b.narrowed_variant = prev;
                                break :blk try self.checkBlock(fn_id, arm_body, env);
                            }
                        }
                        break :blk try self.checkBlock(fn_id, arm_body, env);
                    };
                    if (!arm_exits) all_arms_exit = false;
                }

                for (seen) |ok| {
                    if (!ok) {
                        self.prog.setError("non-exhaustive match on tagged union '{s}'", .{union_info.name});
                        return error.NonExhaustiveMatch;
                    }
                }
                return all_arms_exit;
            },
            .for_range => {
                const extra = mod.tree.extraData(fujin_ast.ast.ForRangeExtra, data.lhs);
                const iter_name = mod.tree.tokenSlice(extra.iter_token);
                _ = try self.checkExpr(fn_id, extra.lo_expr, .u32_ty, env);
                _ = try self.checkExpr(fn_id, extra.hi_expr, .u32_ty, env);

                const saved_len = env.items.len;
                defer env.shrinkRetainingCapacity(saved_len);
                try env.append(alloc, .{ .name = iter_name, .ty = .u32_ty, .mutable = false });

                const body: NodeIndex = @enumFromInt(data.rhs);
                _ = try self.checkBlock(fn_id, body, env);
                return false;
            },
            else => return false,
        }
    }

    fn checkExpr(
        self: *Checker,
        fn_id: FnId,
        node: NodeIndex,
        expected: TypeId,
        env: *std.ArrayList(VarBinding),
    ) SemaError!TypeId {
        const mod_id = self.prog.functions.items[fn_id].module_id;
        const mod = &self.prog.modules.items[mod_id];
        const tag = mod.tree.nodeTag(node);
        const tok = mod.tree.nodeMainToken(node);
        const data = mod.tree.nodeData(node);

        const resolved: TypeId = switch (tag) {
            .int_lit => blk: {
                const target = self.unwrapOptionalIfInt(expected);
                if (!target.isInt()) {
                    self.prog.setError("integer literal '{s}' requires a typed integer context", .{mod.tree.tokenSlice(tok)});
                    return error.TypeMismatch;
                }
                try validateIntLiteralFits(mod.tree.tokenSlice(tok), target);
                break :blk target;
            },
            .bool_lit => .bool_ty,
            .str_lit => blk: {
                const target = self.unwrapOptionalIfString(expected);
                if (target.isNone() or self.prog.type_pool.get(target) != .string) {
                    self.prog.setError("string literal requires `string[N]` type context", .{});
                    return error.TypeMismatch;
                }
                const max_len = self.prog.type_pool.get(target).string.max_len;
                const raw = stripQuotes(mod.tree.tokenSlice(tok));
                if (raw.len > max_len) return error.InvalidLiteral;
                break :blk target;
            },
            .null_lit => blk: {
                if (!expected.isNone() and self.prog.type_pool.get(expected) == .optional) {
                    break :blk expected;
                }
                self.prog.setError("`null` requires `T | null` type context", .{});
                return error.TypeMismatch;
            },
            .ident => blk: {
                const name = mod.tree.tokenSlice(tok);
                const binding = findVarConst(env, name) orelse {
                    self.prog.setError("unknown identifier '{s}'", .{name});
                    return error.UnknownSymbol;
                };
                break :blk if (!binding.narrowed_ty.isNone()) binding.narrowed_ty else binding.ty;
            },
            .unary => blk: {
                const op = mod.tree.tokenTag(tok);
                const operand: NodeIndex = @enumFromInt(data.lhs);
                if (op == .bang) {
                    const ot = try self.checkExpr(fn_id, operand, .bool_ty, env);
                    if (ot != .bool_ty) return error.TypeMismatch;
                    break :blk .bool_ty;
                }
                const target = self.unwrapOptionalIfInt(expected);
                const ot = try self.checkExpr(fn_id, operand, target, env);
                if (!ot.isInt()) return error.TypeMismatch;
                if (op == .minus and !ot.isSigned()) return error.TypeMismatch;
                break :blk ot;
            },
            .binary => blk: {
                const op = mod.tree.tokenTag(tok);
                const lhs: NodeIndex = @enumFromInt(data.lhs);
                const rhs: NodeIndex = @enumFromInt(data.rhs);

                if (op == .amp_amp or op == .pipe_pipe) {
                    const lt = try self.checkExpr(fn_id, lhs, .bool_ty, env);
                    const rt = try self.checkExpr(fn_id, rhs, .bool_ty, env);
                    if (lt != .bool_ty or rt != .bool_ty) return error.TypeMismatch;
                    break :blk .bool_ty;
                }

                if (op == .eq_eq or op == .bang_eq) {
                    // Handle `x == null` or `null == x`
                    if (mod.tree.nodeTag(rhs) == .null_lit) {
                        const lt = try self.checkExpr(fn_id, lhs, .none, env);
                        if (self.prog.type_pool.get(lt) != .optional) return error.TypeMismatch;
                        _ = try self.checkExpr(fn_id, rhs, lt, env);
                        break :blk .bool_ty;
                    }
                    if (mod.tree.nodeTag(lhs) == .null_lit) {
                        const rt = try self.checkExpr(fn_id, rhs, .none, env);
                        if (self.prog.type_pool.get(rt) != .optional) return error.TypeMismatch;
                        _ = try self.checkExpr(fn_id, lhs, rt, env);
                        break :blk .bool_ty;
                    }
                    const lt = try self.checkPairExpr(fn_id, lhs, rhs, .none, env);
                    _ = lt;
                    break :blk .bool_ty;
                }

                if (op == .lt or op == .le or op == .gt or op == .ge) {
                    const elem_ty = try self.checkPairExpr(fn_id, lhs, rhs, .none, env);
                    if (!elem_ty.isInt()) return error.TypeMismatch;
                    break :blk .bool_ty;
                }

                if (op == .shl or op == .shr) {
                    const target = self.unwrapOptionalIfInt(expected);
                    const lt = try self.checkExpr(fn_id, lhs, target, env);
                    if (!lt.isInt()) return error.TypeMismatch;
                    const rt = try self.checkExpr(fn_id, rhs, .u32_ty, env);
                    if (rt != .u32_ty) return error.TypeMismatch;
                    break :blk lt;
                }

                // Arithmetic & bitwise binary ops.
                const target = self.unwrapOptionalIfInt(expected);
                const elem_ty = try self.checkPairExpr(fn_id, lhs, rhs, target, env);
                if (!elem_ty.isInt()) return error.TypeMismatch;
                break :blk elem_ty;
            },
            .field_access => blk: {
                const base_node: NodeIndex = @enumFromInt(data.lhs);
                const field_name = mod.tree.tokenSlice(@enumFromInt(data.rhs));
                const base_ty = try self.checkExpr(fn_id, base_node, .none, env);

                switch (self.prog.type_pool.get(base_ty)) {
                    .array, .string => {
                        if (!std.mem.eql(u8, field_name, "length")) return error.InvalidFieldAccess;
                        break :blk .u32_ty;
                    },
                    .record => {
                        const found = self.prog.type_pool.findRecordField(base_ty, field_name) orelse {
                            self.prog.setError("unknown field '{s}'", .{field_name});
                            return error.InvalidFieldAccess;
                        };
                        break :blk found.ty;
                    },
                    .tagged_union => |u| {
                        // Must be narrowed by an enclosing `match (base.kind)`.
                        if (mod.tree.nodeTag(base_node) != .ident) return error.InvalidFieldAccess;
                        const vname = mod.tree.tokenSlice(mod.tree.nodeMainToken(base_node));
                        const binding = findVarConst(env, vname) orelse return error.InvalidFieldAccess;
                        const vidx = binding.narrowed_variant orelse {
                            self.prog.setError("field '{s}' on union '{s}' is only accessible inside `match`", .{ field_name, u.name });
                            return error.InvalidFieldAccess;
                        };
                        mod.narrowed_variant[node.idx()] = vidx;
                        const variant = u.variants[vidx];
                        for (variant.fields) |vf| {
                            if (std.mem.eql(u8, vf.name, field_name)) break :blk vf.ty;
                        }
                        self.prog.setError("variant '{s}' has no field '{s}'", .{ variant.tag_name, field_name });
                        return error.InvalidFieldAccess;
                    },
                    else => return error.InvalidFieldAccess,
                }
            },
            .index_access => blk: {
                const base_node: NodeIndex = @enumFromInt(data.lhs);
                const idx_node: NodeIndex = @enumFromInt(data.rhs);
                const base_ty = try self.checkExpr(fn_id, base_node, .none, env);
                const idx_ty = try self.checkExpr(fn_id, idx_node, .u32_ty, env);
                if (idx_ty != .u32_ty) return error.TypeMismatch;
                switch (self.prog.type_pool.get(base_ty)) {
                    .array => |a| break :blk a.elem,
                    else => return error.InvalidIndexAccess,
                }
            },
            .call => blk: {
                const callee_node: NodeIndex = @enumFromInt(data.lhs);
                const range = mod.tree.extraData(fujin_ast.ast.ExtraRange, data.rhs);
                const args = mod.tree.extraNodeSlice(range.start, range.len);
                if (mod.tree.nodeTag(callee_node) != .ident) return error.InvalidCall;
                const callee_name = mod.tree.tokenSlice(mod.tree.nodeMainToken(callee_node));

                // 1. Explicit integer cast `u64(x)`, `i64(x)`, etc.
                if (TypeId.fromPrimitiveName(callee_name)) |cast_ty| {
                    if (!cast_ty.isInt() or args.len != 1) return error.InvalidCall;
                    const arg_ty = try self.checkExpr(fn_id, args[0], .none, env);
                    if (!arg_ty.isInt()) return error.TypeMismatch;
                    mod.call_targets[node.idx()] = .{ .int_cast = cast_ty };
                    break :blk cast_ty;
                }

                // 2. Builtin contract operations.
                if (Builtin.fromName(callee_name)) |b| {
                    mod.call_targets[node.idx()] = .{ .builtin = b };
                    break :blk switch (b) {
                        .sender => if (args.len == 0) TypeId.address_ty else return error.InvalidCall,
                        .block_time => if (args.len == 0) TypeId.u64_ty else return error.InvalidCall,
                        .reject => b2: {
                            if (args.len != 1) return error.InvalidCall;
                            _ = try self.checkExpr(fn_id, args[0], .u16_ty, env);
                            break :b2 .void_ty;
                        },
                        .emit => b2: {
                            if (args.len != 2) return error.InvalidCall;
                            const addr_ty = try self.checkExpr(fn_id, args[0], .address_ty, env);
                            if (addr_ty != .address_ty) return error.TypeMismatch;
                            const payload_ty = try self.checkExpr(fn_id, args[1], .none, env);
                            if (payload_ty == .void_ty) return error.TypeMismatch;
                            break :b2 .void_ty;
                        },
                        .log => b2: {
                            if (args.len != 1) return error.InvalidCall;
                            const payload_ty = try self.checkExpr(fn_id, args[0], .none, env);
                            if (payload_ty == .void_ty) return error.TypeMismatch;
                            break :b2 .void_ty;
                        },
                        .mul_div => b2: {
                            if (args.len != 3) return error.InvalidCall;
                            for (args) |a| {
                                const at = try self.checkExpr(fn_id, a, .u128_ty, env);
                                if (at != .u128_ty) return error.TypeMismatch;
                            }
                            break :b2 .u128_ty;
                        },
                    };
                }

                // 3. User-defined function in scope.
                const target_fn_id = mod.fn_scope.get(callee_name) orelse {
                    self.prog.setError("unknown function '{s}'", .{callee_name});
                    return error.UnknownSymbol;
                };
                const target_fn = &self.prog.functions.items[target_fn_id];
                if (args.len != target_fn.params.len) return error.InvalidCall;
                for (args, target_fn.params) |arg_node, param| {
                    const at = try self.checkExpr(fn_id, arg_node, param.ty, env);
                    if (!self.isAssignable(at, param.ty)) return error.TypeMismatch;
                }
                mod.call_targets[node.idx()] = .{ .user_fn = target_fn_id };
                try self.prog.functions.items[fn_id].callees.append(self.prog.allocator, target_fn_id);
                break :blk target_fn.ret_type;
            },
            .record_lit => blk: {
                if (expected.isNone()) {
                    self.prog.setError("record literal requires a nominal record type context", .{});
                    return error.TypeMismatch;
                }
                const rec = switch (self.prog.type_pool.get(expected)) {
                    .record => |r| r,
                    else => return error.TypeMismatch,
                };
                const init_nodes = mod.tree.extraNodeSlice(data.lhs, data.rhs);
                if (init_nodes.len != rec.fields.len) return error.TypeMismatch;
                for (init_nodes) |inode| {
                    const fname = mod.tree.tokenSlice(mod.tree.nodeMainToken(inode));
                    const found = self.prog.type_pool.findRecordField(expected, fname) orelse return error.InvalidFieldAccess;
                    const val_node: NodeIndex = @enumFromInt(mod.tree.nodeData(inode).lhs);
                    const vt = try self.checkExpr(fn_id, val_node, found.ty, env);
                    if (!self.isAssignable(vt, found.ty)) return error.TypeMismatch;
                    mod.node_types[inode.idx()] = found.ty;
                }
                break :blk expected;
            },
            .array_lit => blk: {
                if (expected.isNone()) return error.TypeMismatch;
                const arr = switch (self.prog.type_pool.get(expected)) {
                    .array => |a| a,
                    else => return error.TypeMismatch,
                };
                const elems = mod.tree.extraNodeSlice(data.lhs, data.rhs);
                if (elems.len != arr.len) return error.TypeMismatch;
                for (elems) |enode| {
                    const et = try self.checkExpr(fn_id, enode, arr.elem, env);
                    if (!self.isAssignable(et, arr.elem)) return error.TypeMismatch;
                }
                break :blk expected;
            },
            else => return error.TypeMismatch,
        };

        if (!expected.isNone() and !self.isAssignable(resolved, expected)) {
            self.prog.setError("type mismatch", .{});
            return error.TypeMismatch;
        }
        mod.node_types[node.idx()] = resolved;
        return resolved;
    }

    fn checkPairExpr(
        self: *Checker,
        fn_id: FnId,
        lhs: NodeIndex,
        rhs: NodeIndex,
        expected: TypeId,
        env: *std.ArrayList(VarBinding),
    ) SemaError!TypeId {
        const mod_id = self.prog.functions.items[fn_id].module_id;
        const mod = &self.prog.modules.items[mod_id];
        const lhs_is_lit = mod.tree.nodeTag(lhs) == .int_lit;
        const rhs_is_lit = mod.tree.nodeTag(rhs) == .int_lit;

        if (lhs_is_lit and !rhs_is_lit) {
            const rt = try self.checkExpr(fn_id, rhs, expected, env);
            const lt = try self.checkExpr(fn_id, lhs, rt, env);
            if (lt != rt) return error.TypeMismatch;
            return rt;
        }
        const lt = try self.checkExpr(fn_id, lhs, expected, env);
        const rt = try self.checkExpr(fn_id, rhs, lt, env);
        if (lt != rt) return error.TypeMismatch;
        return lt;
    }

    fn isAssignable(self: *const Checker, actual: TypeId, expected: TypeId) bool {
        if (actual == expected) return true;
        if (!expected.isNone()) {
            switch (self.prog.type_pool.get(expected)) {
                .optional => |o| if (actual == o.inner) return true,
                else => {},
            }
        }
        return false;
    }

    fn unwrapOptionalIfInt(self: *const Checker, ty: TypeId) TypeId {
        if (ty.isNone()) return .none;
        if (ty.isInt()) return ty;
        return switch (self.prog.type_pool.get(ty)) {
            .optional => |o| if (o.inner.isInt()) o.inner else .none,
            else => .none,
        };
    }

    fn unwrapOptionalIfString(self: *const Checker, ty: TypeId) TypeId {
        if (ty.isNone()) return .none;
        return switch (self.prog.type_pool.get(ty)) {
            .string => ty,
            .optional => |o| if (self.prog.type_pool.get(o.inner) == .string) o.inner else .none,
            else => .none,
        };
    }

    fn rootIdentName(self: *const Checker, mod_id: ModuleId, node: NodeIndex) ?[]const u8 {
        const mod = &self.prog.modules.items[mod_id];
        var cur = node;
        while (true) {
            switch (mod.tree.nodeTag(cur)) {
                .ident => return mod.tree.tokenSlice(mod.tree.nodeMainToken(cur)),
                .field_access, .index_access => cur = @enumFromInt(mod.tree.nodeData(cur).lhs),
                else => return null,
            }
        }
    }

    fn checkNoRecursion(self: *Checker) SemaError!void {
        const alloc = self.prog.allocator;
        const n = self.prog.functions.items.len;
        const state = try alloc.alloc(u8, n); // 0=unvisited, 1=visiting, 2=done
        defer alloc.free(state);
        @memset(state, 0);

        for (0..n) |i| {
            if (state[i] == 0) {
                try self.dfsRecursion(@intCast(i), state);
            }
        }
    }

    fn dfsRecursion(self: *Checker, fn_id: FnId, state: []u8) SemaError!void {
        state[fn_id] = 1;
        for (self.prog.functions.items[fn_id].callees.items) |callee| {
            if (state[callee] == 1) {
                self.prog.setError("recursion is forbidden in Fujin (cycle involving '{s}')", .{self.prog.functions.items[callee].name});
                return error.RecursionForbidden;
            }
            if (state[callee] == 0) {
                try self.dfsRecursion(callee, state);
            }
        }
        state[fn_id] = 2;
    }
};

const NullCheck = struct {
    var_name: []const u8,
    is_eq_null: bool,
};

fn detectNullCheck(mod: *const Module, cond: NodeIndex) ?NullCheck {
    if (mod.tree.nodeTag(cond) != .binary) return null;
    const op = mod.tree.tokenTag(mod.tree.nodeMainToken(cond));
    if (op != .eq_eq and op != .bang_eq) return null;
    const data = mod.tree.nodeData(cond);
    const lhs: NodeIndex = @enumFromInt(data.lhs);
    const rhs: NodeIndex = @enumFromInt(data.rhs);
    if (mod.tree.nodeTag(lhs) == .ident and mod.tree.nodeTag(rhs) == .null_lit) {
        return .{ .var_name = mod.tree.tokenSlice(mod.tree.nodeMainToken(lhs)), .is_eq_null = op == .eq_eq };
    }
    if (mod.tree.nodeTag(rhs) == .ident and mod.tree.nodeTag(lhs) == .null_lit) {
        return .{ .var_name = mod.tree.tokenSlice(mod.tree.nodeMainToken(rhs)), .is_eq_null = op == .eq_eq };
    }
    return null;
}

fn findVarConst(env: *const std.ArrayList(VarBinding), name: []const u8) ?VarBinding {
    var i = env.items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, env.items[i].name, name)) return env.items[i];
    }
    return null;
}

fn findVarMut(env: *std.ArrayList(VarBinding), name: []const u8) ?*VarBinding {
    var i = env.items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, env.items[i].name, name)) return &env.items[i];
    }
    return null;
}

pub fn stripQuotes(raw: []const u8) []const u8 {
    if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"') {
        return raw[1 .. raw.len - 1];
    }
    return raw;
}

pub fn parseIntLiteral(comptime T: type, text: []const u8) !T {
    if (text.len > 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X')) {
        return std.fmt.parseInt(T, text[2..], 16);
    }
    if (text.len > 2 and text[0] == '0' and (text[1] == 'b' or text[1] == 'B')) {
        return std.fmt.parseInt(T, text[2..], 2);
    }
    return std.fmt.parseInt(T, text, 10);
}

fn validateIntLiteralFits(text: []const u8, ty: TypeId) SemaError!void {
    const val = parseIntLiteral(u128, text) catch return error.InvalidLiteral;
    const max_val: u128 = switch (ty) {
        .u8_ty => std.math.maxInt(u8),
        .u16_ty => std.math.maxInt(u16),
        .u32_ty => std.math.maxInt(u32),
        .u64_ty => std.math.maxInt(u64),
        .u128_ty => std.math.maxInt(u128),
        .i8_ty => std.math.maxInt(i8) + 1, // allow -128 when negated
        .i16_ty => std.math.maxInt(i16) + 1,
        .i32_ty => @as(u128, std.math.maxInt(i32)) + 1,
        .i64_ty => @as(u128, std.math.maxInt(i64)) + 1,
        .i128_ty => @as(u128, std.math.maxInt(i128)) + 1,
        else => return error.TypeMismatch,
    };
    if (val > max_val) return error.InvalidLiteral;
}

fn resolveRelativePath(allocator: std.mem.Allocator, base_file: []const u8, rel: []const u8) ![]u8 {
    const dir = std.fs.path.dirname(base_file) orelse ".";
    return std.fs.path.resolve(allocator, &.{ dir, rel });
}
