const std = @import("std");

pub const TypeId = enum(u32) {
    none = std.math.maxInt(u32),
    void_ty = 0,
    bool_ty = 1,
    address_ty = 2,
    u8_ty = 3,
    u16_ty = 4,
    u32_ty = 5,
    u64_ty = 6,
    u128_ty = 7,
    i8_ty = 8,
    i16_ty = 9,
    i32_ty = 10,
    i64_ty = 11,
    i128_ty = 12,
    _,

    pub fn isNone(self: TypeId) bool {
        return self == .none;
    }

    pub fn idx(self: TypeId) usize {
        return @intFromEnum(self);
    }

    pub fn isInt(self: TypeId) bool {
        return switch (self) {
            .u8_ty, .u16_ty, .u32_ty, .u64_ty, .u128_ty,
            .i8_ty, .i16_ty, .i32_ty, .i64_ty, .i128_ty,
            => true,
            else => false,
        };
    }

    pub fn isSigned(self: TypeId) bool {
        return switch (self) {
            .i8_ty, .i16_ty, .i32_ty, .i64_ty, .i128_ty => true,
            else => false,
        };
    }

    pub fn intBits(self: TypeId) u16 {
        return switch (self) {
            .u8_ty, .i8_ty => 8,
            .u16_ty, .i16_ty => 16,
            .u32_ty, .i32_ty => 32,
            .u64_ty, .i64_ty => 64,
            .u128_ty, .i128_ty => 128,
            else => 0,
        };
    }

    pub fn intByteWidth(self: TypeId) u32 {
        return self.intBits() / 8;
    }

    pub fn fromPrimitiveName(name: []const u8) ?TypeId {
        const map = std.StaticStringMap(TypeId).initComptime(.{
            .{ "bool", .bool_ty },
            .{ "Address", .address_ty },
            .{ "u8", .u8_ty },
            .{ "u16", .u16_ty },
            .{ "u32", .u32_ty },
            .{ "u64", .u64_ty },
            .{ "u128", .u128_ty },
            .{ "i8", .i8_ty },
            .{ "i16", .i16_ty },
            .{ "i32", .i32_ty },
            .{ "i64", .i64_ty },
            .{ "i128", .i128_ty },
        });
        return map.get(name);
    }
};

pub const RecordField = struct {
    name: []const u8,
    ty: TypeId,
};

pub const UnionVariant = struct {
    tag_name: []const u8,
    tag_index: u16,
    /// Fields excluding the discriminator `kind`.
    fields: []const RecordField,
};

pub const TypeInfo = union(enum) {
    primitive: TypeId,
    array: struct {
        elem: TypeId,
        len: u32,
    },
    string: struct {
        max_len: u32,
    },
    optional: struct {
        inner: TypeId,
    },
    record: struct {
        name: []const u8,
        fields: []const RecordField,
    },
    tagged_union: struct {
        name: []const u8,
        variants: []const UnionVariant,
    },
    string_enum: struct {
        name: []const u8,
        tags: []const []const u8,
    },
};

pub const TypePool = struct {
    items: std.ArrayList(TypeInfo) = .empty,

    pub fn init(allocator: std.mem.Allocator) !TypePool {
        var pool = TypePool{};
        errdefer pool.deinit(allocator);
        const prims = [_]TypeId{
            .void_ty, .bool_ty, .address_ty,
            .u8_ty,   .u16_ty,  .u32_ty,  .u64_ty,  .u128_ty,
            .i8_ty,   .i16_ty,  .i32_ty,  .i64_ty,  .i128_ty,
        };
        for (prims) |p| {
            try pool.items.append(allocator, .{ .primitive = p });
        }
        return pool;
    }

    pub fn deinit(self: *TypePool, allocator: std.mem.Allocator) void {
        for (self.items.items) |item| {
            switch (item) {
                .record => |rec| allocator.free(rec.fields),
                .tagged_union => |u| {
                    for (u.variants) |v| allocator.free(v.fields);
                    allocator.free(u.variants);
                },
                .string_enum => |e| allocator.free(e.tags),
                else => {},
            }
        }
        self.items.deinit(allocator);
    }

    pub fn get(self: *const TypePool, id: TypeId) TypeInfo {
        return self.items.items[id.idx()];
    }

    pub fn internArray(self: *TypePool, allocator: std.mem.Allocator, elem: TypeId, len: u32) !TypeId {
        for (self.items.items, 0..) |item, i| {
            switch (item) {
                .array => |a| if (a.elem == elem and a.len == len) return @enumFromInt(i),
                else => {},
            }
        }
        const id: TypeId = @enumFromInt(self.items.items.len);
        try self.items.append(allocator, .{ .array = .{ .elem = elem, .len = len } });
        return id;
    }

    pub fn internString(self: *TypePool, allocator: std.mem.Allocator, max_len: u32) !TypeId {
        for (self.items.items, 0..) |item, i| {
            switch (item) {
                .string => |s| if (s.max_len == max_len) return @enumFromInt(i),
                else => {},
            }
        }
        const id: TypeId = @enumFromInt(self.items.items.len);
        try self.items.append(allocator, .{ .string = .{ .max_len = max_len } });
        return id;
    }

    pub fn internOptional(self: *TypePool, allocator: std.mem.Allocator, inner: TypeId) !TypeId {
        for (self.items.items, 0..) |item, i| {
            switch (item) {
                .optional => |o| if (o.inner == inner) return @enumFromInt(i),
                else => {},
            }
        }
        const id: TypeId = @enumFromInt(self.items.items.len);
        try self.items.append(allocator, .{ .optional = .{ .inner = inner } });
        return id;
    }

    pub fn addRecord(self: *TypePool, allocator: std.mem.Allocator, name: []const u8, fields: []const RecordField) !TypeId {
        const owned = try allocator.dupe(RecordField, fields);
        errdefer allocator.free(owned);
        const id: TypeId = @enumFromInt(self.items.items.len);
        try self.items.append(allocator, .{ .record = .{ .name = name, .fields = owned } });
        return id;
    }

    pub fn addTaggedUnion(self: *TypePool, allocator: std.mem.Allocator, name: []const u8, variants: []const UnionVariant) !TypeId {
        const owned = try allocator.dupe(UnionVariant, variants);
        errdefer allocator.free(owned);
        const id: TypeId = @enumFromInt(self.items.items.len);
        try self.items.append(allocator, .{ .tagged_union = .{ .name = name, .variants = owned } });
        return id;
    }

    pub fn addStringEnum(self: *TypePool, allocator: std.mem.Allocator, name: []const u8, tags: []const []const u8) !TypeId {
        const owned = try allocator.dupe([]const u8, tags);
        errdefer allocator.free(owned);
        const id: TypeId = @enumFromInt(self.items.items.len);
        try self.items.append(allocator, .{ .string_enum = .{ .name = name, .tags = owned } });
        return id;
    }

    /// Maximum canonical wire byte size of a type (per `docs/lang/wire.md`).
    pub fn maxWireSize(self: *const TypePool, id: TypeId) u32 {
        return switch (self.get(id)) {
            .primitive => |p| switch (p) {
                .void_ty => 0,
                .bool_ty => 1,
                .address_ty => 8,
                else => p.intByteWidth(),
            },
            .array => |a| a.len * self.maxWireSize(a.elem),
            .string => |s| 4 + s.max_len,
            .optional => |o| 2 + self.maxWireSize(o.inner),
            .record => |rec| blk: {
                var sum: u32 = 0;
                for (rec.fields) |f| sum += self.maxWireSize(f.ty);
                break :blk sum;
            },
            .tagged_union => |u| blk: {
                var max_v: u32 = 0;
                for (u.variants) |v| {
                    var sum: u32 = 0;
                    for (v.fields) |f| sum += self.maxWireSize(f.ty);
                    if (sum > max_v) max_v = sum;
                }
                break :blk 2 + max_v;
            },
            .string_enum => 2,
        };
    }

    /// Look up field index & type in a record.
    pub fn findRecordField(self: *const TypePool, rec_ty: TypeId, field_name: []const u8) ?struct { index: u32, ty: TypeId } {
        switch (self.get(rec_ty)) {
            .record => |rec| {
                for (rec.fields, 0..) |f, i| {
                    if (std.mem.eql(u8, f.name, field_name)) {
                        return .{ .index = @intCast(i), .ty = f.ty };
                    }
                }
                return null;
            },
            else => return null,
        }
    }

    /// Look up variant by tag name in a tagged union.
    pub fn findUnionVariant(self: *const TypePool, union_ty: TypeId, tag_name: []const u8) ?UnionVariant {
        switch (self.get(union_ty)) {
            .tagged_union => |u| {
                for (u.variants) |v| {
                    if (std.mem.eql(u8, v.tag_name, tag_name)) return v;
                }
                return null;
            },
            else => return null,
        }
    }
};
