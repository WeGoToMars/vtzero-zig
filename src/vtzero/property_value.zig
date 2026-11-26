const std = @import("std");
const pbf = @import("detail/pbf.zig");
const types = @import("types.zig");
const mvt = @import("mvt_schema.zig");

pub const PropertyValueType = types.PropertyValueType;

/// View over a serialized `Value` message in the layer value table.
pub const PropertyValue = struct {
    data: ?[]const u8 = null,

    pub fn init(data: []const u8) PropertyValue {
        return .{ .data = data };
    }

    pub fn valid(self: PropertyValue) bool {
        return self.data != null;
    }

    /// The value's type, read from the key of its first field. As in vtzero,
    /// only the getter for that type reads and checks the value.
    pub fn @"type"(self: PropertyValue) !PropertyValueType {
        const data = self.data orelse return error.InvalidPropertyValue;
        if (data.len == 0) return error.MissingTagValue;
        var pos: usize = 0;
        const key = try pbf.decodeKeyAt(data, &pos);
        const wire_type = std.enums.fromInt(pbf.WireType, key.wire_type) orelse return error.UnsupportedWireType;
        return validPropertyType(key.tag, wire_type);
    }

    pub fn stringValue(self: PropertyValue) ![]const u8 {
        return self.getValue(.string_value);
    }

    pub fn floatValue(self: PropertyValue) !f32 {
        return self.getValue(.float_value);
    }

    pub fn doubleValue(self: PropertyValue) !f64 {
        return self.getValue(.double_value);
    }

    pub fn intValue(self: PropertyValue) !i64 {
        return self.getValue(.int_value);
    }

    pub fn uintValue(self: PropertyValue) !u64 {
        return self.getValue(.uint_value);
    }

    pub fn sintValue(self: PropertyValue) !i64 {
        return self.getValue(.sint_value);
    }

    pub fn boolValue(self: PropertyValue) !bool {
        return self.getValue(.bool_value);
    }

    /// Decode the last occurrence of `expected` from the message. Fields with
    /// any other tag or wire type are skipped, as in vtzero, so values that
    /// carry extension fields (spec-allowed tags 8 and up) still decode.
    fn getValue(self: PropertyValue, comptime expected: PropertyValueType) !ValueType(expected) {
        const data = self.data orelse return error.InvalidPropertyValue;
        const tag: u32 = @backingInt(expected);
        const wire_type = comptime expectedWireType(expected);
        var reader = pbf.Reader.init(data);
        var result: ?ValueType(expected) = null;

        while (try reader.next()) |field| {
            if (field.tag != tag or field.wire_type != wire_type) continue;
            result = switch (expected) {
                .string_value => field.data,
                .float_value => try pbf.decodeFloat(field.data),
                .double_value => try pbf.decodeDouble(field.data),
                // Protobuf `int64` stores negative numbers as two's complement.
                .int_value => @bitCast(try pbf.fieldVarintValue(field)),
                .uint_value => try pbf.fieldVarintValue(field),
                .sint_value => pbf.decodeZigZag64(try pbf.fieldVarintValue(field)),
                .bool_value => (try pbf.fieldVarintValue(field)) != 0,
            };
        }

        return result orelse error.WrongPropertyValueType;
    }
};

/// Zig type returned for each property value type.
pub fn ValueType(comptime t: PropertyValueType) type {
    return switch (t) {
        .string_value => []const u8,
        .float_value => f32,
        .double_value => f64,
        .int_value => i64,
        .uint_value => u64,
        .sint_value => i64,
        .bool_value => bool,
    };
}

fn expectedWireType(comptime t: PropertyValueType) pbf.WireType {
    return switch (t) {
        .string_value => .length_delimited,
        .float_value => .fixed32,
        .double_value => .fixed64,
        .int_value, .uint_value, .sint_value, .bool_value => .varint,
    };
}

/// Validate that a value field tag/wire-type pair is legal.
fn validPropertyType(tag: u32, wire_type: pbf.WireType) !PropertyValueType {
    return switch (tag) {
        mvt.Value.string_value => if (wire_type == .length_delimited) .string_value else error.IllegalPropertyValueType,
        mvt.Value.float_value => if (wire_type == .fixed32) .float_value else error.IllegalPropertyValueType,
        mvt.Value.double_value => if (wire_type == .fixed64) .double_value else error.IllegalPropertyValueType,
        mvt.Value.int_value => if (wire_type == .varint) .int_value else error.IllegalPropertyValueType,
        mvt.Value.uint_value => if (wire_type == .varint) .uint_value else error.IllegalPropertyValueType,
        mvt.Value.sint_value => if (wire_type == .varint) .sint_value else error.IllegalPropertyValueType,
        mvt.Value.bool_value => if (wire_type == .varint) .bool_value else error.IllegalPropertyValueType,
        else => error.IllegalPropertyValueType,
    };
}
