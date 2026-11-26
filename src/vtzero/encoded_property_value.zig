const std = @import("std");
const pbf = @import("detail/pbf.zig");
const types = @import("types.zig");
const mvt = @import("mvt_schema.zig");

pub const PropertyValueType = types.PropertyValueType;

/// Owning encoded property value in vector tile value-message format.
pub const EncodedPropertyValue = struct {
    allocator: std.mem.Allocator,
    data_bytes: []u8,

    pub fn deinit(self: *EncodedPropertyValue) void {
        self.allocator.free(self.data_bytes);
        self.* = undefined;
    }

    pub fn data(self: EncodedPropertyValue) []const u8 {
        return self.data_bytes;
    }

    pub fn fromString(allocator: std.mem.Allocator, value: []const u8) !EncodedPropertyValue {
        const key = pbf.fieldKey(mvt.Value.string_value, .length_delimited);
        var bytes = try allocator.alloc(u8, pbf.varintSerializedLen(key) + pbf.varintSerializedLen(value.len) + value.len);
        var n = pbf.writeVarint(bytes, key);
        n += pbf.writeVarint(bytes[n..], value.len);
        @memcpy(bytes[n..], value);
        return .{ .allocator = allocator, .data_bytes = bytes };
    }

    pub fn fromFloat(allocator: std.mem.Allocator, value: f32) !EncodedPropertyValue {
        var buf: ScalarBuffer = undefined;
        return dupe(allocator, encodeFloat(&buf, value));
    }

    pub fn fromDouble(allocator: std.mem.Allocator, value: f64) !EncodedPropertyValue {
        var buf: ScalarBuffer = undefined;
        return dupe(allocator, encodeDouble(&buf, value));
    }

    pub fn fromInt(allocator: std.mem.Allocator, value: i64) !EncodedPropertyValue {
        var buf: ScalarBuffer = undefined;
        return dupe(allocator, encodeInt(&buf, value));
    }

    pub fn fromUInt(allocator: std.mem.Allocator, value: u64) !EncodedPropertyValue {
        var buf: ScalarBuffer = undefined;
        return dupe(allocator, encodeUInt(&buf, value));
    }

    pub fn fromSInt(allocator: std.mem.Allocator, value: i64) !EncodedPropertyValue {
        var buf: ScalarBuffer = undefined;
        return dupe(allocator, encodeSInt(&buf, value));
    }

    pub fn fromBool(allocator: std.mem.Allocator, value: bool) !EncodedPropertyValue {
        var buf: ScalarBuffer = undefined;
        return dupe(allocator, encodeBool(&buf, value));
    }

    fn dupe(allocator: std.mem.Allocator, bytes: []const u8) !EncodedPropertyValue {
        return .{ .allocator = allocator, .data_bytes = try allocator.dupe(u8, bytes) };
    }
};

/// Room for any non-string value message: a one-byte field key plus a
/// varint of up to 10 bytes (or an 8-byte double).
pub const ScalarBuffer = [1 + pbf.max_varint_len]u8;

// Non-allocating encoders. Each writes one value message into `buf` and
// returns the encoded bytes, which point into `buf`.

pub fn encodeFloat(buf: *ScalarBuffer, value: f32) []const u8 {
    buf[0] = @intCast(pbf.fieldKey(mvt.Value.float_value, .fixed32));
    std.mem.writeInt(u32, buf[1..5], @bitCast(value), .little);
    return buf[0..5];
}

pub fn encodeDouble(buf: *ScalarBuffer, value: f64) []const u8 {
    buf[0] = @intCast(pbf.fieldKey(mvt.Value.double_value, .fixed64));
    std.mem.writeInt(u64, buf[1..9], @bitCast(value), .little);
    return buf[0..9];
}

pub fn encodeInt(buf: *ScalarBuffer, value: i64) []const u8 {
    return encodeVarintField(buf, mvt.Value.int_value, @bitCast(value));
}

pub fn encodeUInt(buf: *ScalarBuffer, value: u64) []const u8 {
    return encodeVarintField(buf, mvt.Value.uint_value, value);
}

pub fn encodeSInt(buf: *ScalarBuffer, value: i64) []const u8 {
    return encodeVarintField(buf, mvt.Value.sint_value, pbf.encodeZigZag64(value));
}

pub fn encodeBool(buf: *ScalarBuffer, value: bool) []const u8 {
    return encodeVarintField(buf, mvt.Value.bool_value, @intFromBool(value));
}

fn encodeVarintField(buf: *ScalarBuffer, tag: u32, value: u64) []const u8 {
    buf[0] = @intCast(pbf.fieldKey(tag, .varint));
    return buf[0 .. 1 + pbf.writeVarint(buf[1..], value)];
}
