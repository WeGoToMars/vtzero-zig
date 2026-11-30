const std = @import("std");
const types = @import("types.zig");

pub fn geomTypeName(geom_type: types.GeomType) []const u8 {
    return types.geomTypeName(geom_type);
}

pub fn propertyValueTypeName(value_type: types.PropertyValueType) []const u8 {
    return types.propertyValueTypeName(value_type);
}

// The helpers below write into `buf` and return the formatted slice, or
// `error.BufferTooSmall`.
pub const FormatBufferError = error{BufferTooSmall};

fn print(buf: []u8, comptime fmt: []const u8, args: anytype) FormatBufferError![]const u8 {
    return std.fmt.bufPrint(buf, fmt, args) catch error.BufferTooSmall;
}

pub fn indexValueToString(buf: []u8, value: types.IndexValue) FormatBufferError![]const u8 {
    if (!value.valid()) return "invalid";
    return print(buf, "{d}", .{value.value()});
}

pub fn indexValuePairToString(buf: []u8, value: types.IndexValuePair) FormatBufferError![]const u8 {
    if (!value.valid()) return "invalid";
    return print(buf, "[{d},{d}]", .{ value.key().value(), value.value().value() });
}

pub fn pointToString(buf: []u8, point: types.Point) FormatBufferError![]const u8 {
    return print(buf, "({d},{d})", .{ point.x, point.y });
}
