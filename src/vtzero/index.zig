pub const types = @import("types.zig");

pub const IndexValue = types.IndexValue;
pub const IndexValuePair = types.IndexValuePair;

const std = @import("std");
const builder_mod = @import("builder.zig");
const encoded_value_mod = @import("encoded_property_value.zig");
const property_value_mod = @import("property_value.zig");

pub const LayerBuilder = builder_mod.LayerBuilder;
pub const EncodedPropertyValue = encoded_value_mod.EncodedPropertyValue;
pub const PropertyValue = property_value_mod.PropertyValue;
pub const PropertyValueType = types.PropertyValueType;

/// Cache for mapping property keys to key table indexes.
/// Mirrors the behavior tested in C++ `vtzero::key_index`.
pub const KeyIndex = struct {
    allocator: std.mem.Allocator,
    layer_builder: *LayerBuilder,
    map: std.StringHashMapUnmanaged(IndexValue) = .empty,

    pub fn init(allocator: std.mem.Allocator, layer_builder: *LayerBuilder) KeyIndex {
        return .{ .allocator = allocator, .layer_builder = layer_builder };
    }

    pub fn deinit(self: *KeyIndex) void {
        var it = self.map.iterator();
        while (it.next()) |e| self.allocator.free(e.key_ptr.*);
        self.map.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn get(self: *KeyIndex, key: []const u8) !IndexValue {
        if (self.map.get(key)) |idx| return idx;
        const owned = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned);
        const idx = try self.layer_builder.addKey(owned);
        try self.map.put(self.allocator, owned, idx);
        return idx;
    }
};

/// Cache for mapping encoded property values to value table indexes.
/// Mirrors the behavior tested in C++ `vtzero::value_index_internal`.
pub const ValueIndexInternal = struct {
    allocator: std.mem.Allocator,
    layer_builder: *LayerBuilder,
    map: std.StringHashMapUnmanaged(IndexValue) = .empty,

    pub fn init(allocator: std.mem.Allocator, layer_builder: *LayerBuilder) ValueIndexInternal {
        return .{ .allocator = allocator, .layer_builder = layer_builder };
    }

    pub fn deinit(self: *ValueIndexInternal) void {
        var it = self.map.iterator();
        while (it.next()) |e| self.allocator.free(e.key_ptr.*);
        self.map.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn getEncoded(self: *ValueIndexInternal, encoded: []const u8) !IndexValue {
        if (self.map.get(encoded)) |idx| return idx;
        const owned = try self.allocator.dupe(u8, encoded);
        errdefer self.allocator.free(owned);
        const pv = PropertyValue.init(owned);
        const idx = try self.layer_builder.addValue(pv);
        // Store our owned copy as the key; the index value is stable.
        try self.map.put(self.allocator, owned, idx);
        return idx;
    }

    pub fn get(self: *ValueIndexInternal, value: EncodedPropertyValue) !IndexValue {
        return self.getEncoded(value.data());
    }

    pub fn getPropertyValue(self: *ValueIndexInternal, value: PropertyValue) !IndexValue {
        const data = value.data orelse return error.InvalidPropertyValue;
        return self.getEncoded(data);
    }
};

pub const ValueIndexString = struct {
    allocator: std.mem.Allocator,
    layer_builder: *LayerBuilder,
    map: std.StringHashMapUnmanaged(IndexValue) = .empty,

    pub fn init(allocator: std.mem.Allocator, layer_builder: *LayerBuilder) ValueIndexString {
        return .{ .allocator = allocator, .layer_builder = layer_builder };
    }

    pub fn deinit(self: *ValueIndexString) void {
        var it = self.map.iterator();
        while (it.next()) |e| self.allocator.free(e.key_ptr.*);
        self.map.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn get(self: *ValueIndexString, value: []const u8) !IndexValue {
        if (self.map.get(value)) |idx| return idx;
        const owned = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(owned);
        try self.map.ensureUnusedCapacity(self.allocator, 1);
        const idx = try self.layer_builder.layer.addStringValue(owned);
        self.map.putAssumeCapacityNoClobber(owned, idx);
        return idx;
    }
};

/// Cache mapping values of type `T` to value table indexes, storing them as
/// `value_type`. Like C++ `vtzero::value_index<TInternal, TExternal>`.
/// Floats are compared by bit pattern, so 0.0 and -0.0 are different
/// values and every NaN equals itself.
pub fn ValueIndex(comptime T: type, comptime value_type: PropertyValueType) type {
    const Key = switch (@typeInfo(T)) {
        .float => @Int(.unsigned, @bitSizeOf(T)),
        else => T,
    };
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        layer_builder: *LayerBuilder,
        map: std.AutoHashMapUnmanaged(Key, IndexValue) = .empty,

        pub fn init(allocator: std.mem.Allocator, layer_builder: *LayerBuilder) Self {
            return .{ .allocator = allocator, .layer_builder = layer_builder };
        }

        pub fn deinit(self: *Self) void {
            self.map.deinit(self.allocator);
            self.* = undefined;
        }

        pub fn get(self: *Self, value: T) !IndexValue {
            const gop = try self.map.getOrPut(self.allocator, if (Key == T) value else @bitCast(value));
            if (gop.found_existing) return gop.value_ptr.*;
            errdefer self.map.removeByPtr(gop.key_ptr);
            var buf: encoded_value_mod.ScalarBuffer = undefined;
            const encoded = switch (value_type) {
                .float_value => encoded_value_mod.encodeFloat(&buf, value),
                .double_value => encoded_value_mod.encodeDouble(&buf, value),
                .int_value => encoded_value_mod.encodeInt(&buf, value),
                .uint_value => encoded_value_mod.encodeUInt(&buf, value),
                .sint_value => encoded_value_mod.encodeSInt(&buf, value),
                .bool_value => encoded_value_mod.encodeBool(&buf, value),
                .string_value => @compileError("use ValueIndexString for strings"),
            };
            gop.value_ptr.* = try self.layer_builder.layer.addValue(encoded);
            return gop.value_ptr.*;
        }
    };
}

pub const ValueIndexInt = ValueIndex(i64, .int_value);
pub const ValueIndexSInt = ValueIndex(i64, .sint_value);
pub const ValueIndexUInt = ValueIndex(u64, .uint_value);
pub const ValueIndexFloat = ValueIndex(f32, .float_value);
pub const ValueIndexDouble = ValueIndex(f64, .double_value);
/// For small unsigned integers such as enums.
pub const ValueIndexSmallUInt = ValueIndex(u32, .uint_value);

/// Index for the two boolean values.
pub const ValueIndexBool = struct {
    allocator: std.mem.Allocator,
    layer_builder: *LayerBuilder,
    indexes: [2]?IndexValue = .{ null, null },

    pub fn init(allocator: std.mem.Allocator, layer_builder: *LayerBuilder) ValueIndexBool {
        return .{ .allocator = allocator, .layer_builder = layer_builder };
    }

    pub fn deinit(self: *ValueIndexBool) void {
        self.* = undefined;
    }

    pub fn get(self: *ValueIndexBool, value: bool) !IndexValue {
        const slot = &self.indexes[@intFromBool(value)];
        if (slot.*) |idx| return idx;
        var buf: encoded_value_mod.ScalarBuffer = undefined;
        slot.* = try self.layer_builder.layer.addValue(encoded_value_mod.encodeBool(&buf, value));
        return slot.*.?;
    }
};
