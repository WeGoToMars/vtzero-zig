//! Protobuf helpers, replacement for protozero C++ library.

const std = @import("std");

/// Subset of protobuf wire types used by vector tiles.
pub const WireType = enum(u3) {
    varint = 0,
    fixed64 = 1,
    length_delimited = 2,
    fixed32 = 5,
};

/// Decoded field metadata and a view of the raw value bytes.
pub const Field = struct {
    tag: u32,
    wire_type: WireType,
    data: []const u8,
    varint_value: ?u64 = null,
};

/// Decoded field key.
pub const Key = struct {
    tag: u32,
    wire_type: u3,
};

/// Decode a field key at `pos`. Like protozero, the key is read as a
/// 32-bit varint, so tags never exceed 2^29 - 1; tag 0 is rejected.
pub inline fn decodeKeyAt(data: []const u8, pos: *usize) !Key {
    const key: u32 = @truncate(try decodeVarintAt(data, pos));
    if (key >> 3 == 0) return error.InvalidTag;
    return .{ .tag = key >> 3, .wire_type = @truncate(key) };
}

/// Advance `pos` by `n` bytes, failing if fewer than `n` bytes remain.
/// Written as a subtraction so a huge `n` cannot overflow.
pub fn skipBytes(data: []const u8, pos: *usize, n: u64) ![]const u8 {
    if (n > data.len - pos.*) return error.UnexpectedEof;
    const start = pos.*;
    pos.* += @intCast(n);
    return data[start..pos.*];
}

/// Decode a length prefix at `pos` and return the payload that follows it.
pub fn decodeLengthDelimitedAt(data: []const u8, pos: *usize) ![]const u8 {
    const len = try decodeVarintAt(data, pos);
    return skipBytes(data, pos, len);
}

/// Advance past a field value of wire type `wt_num` without materializing it.
pub inline fn skipFieldValueAt(data: []const u8, pos: *usize, wt_num: u3) !void {
    switch (wt_num) {
        @backingInt(WireType.varint) => {
            const start = pos.*;
            while (pos.* < data.len) {
                const b = data[pos.*];
                pos.* += 1;
                if ((b & 0x80) == 0) return;
                if (pos.* - start >= 10) return error.VarintOverflow;
            }
            return error.UnexpectedEof;
        },
        @backingInt(WireType.fixed64) => _ = try skipBytes(data, pos, 8),
        @backingInt(WireType.length_delimited) => _ = try decodeLengthDelimitedAt(data, pos),
        @backingInt(WireType.fixed32) => _ = try skipBytes(data, pos, 4),
        else => return error.UnsupportedWireType,
    }
}

/// Lightweight protobuf reader that iterates fields without copying.
pub const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn init(data: []const u8) Reader {
        return .{ .data = data };
    }

    /// Skip to the next field with `target_tag` and `target_wire_type` and
    /// return its payload (empty unless length-delimited), or null at the end.
    pub fn skipToTag(self: *Reader, target_tag: u32, target_wire_type: WireType) !?[]const u8 {
        // Work on a local copy of `pos` so it can stay in a register.
        const data = self.data;
        var pos = self.pos;
        defer self.pos = pos;
        while (pos < data.len) {
            const key = try decodeKeyAt(data, &pos);
            if (key.tag == target_tag and key.wire_type == @backingInt(target_wire_type)) {
                if (target_wire_type == .length_delimited) {
                    return try decodeLengthDelimitedAt(data, &pos);
                }
                return &.{};
            }
            try skipFieldValueAt(data, &pos, key.wire_type);
        }
        return null;
    }

    /// Returns the next field in message order.
    /// `field.data` is always the raw bytes for that field value.
    pub fn next(self: *Reader) !?Field {
        const data = self.data;
        var pos = self.pos;
        defer self.pos = pos;
        if (pos >= data.len) return null;

        const key = try decodeKeyAt(data, &pos);
        return switch (key.wire_type) {
            @backingInt(WireType.varint) => blk: {
                const start = pos;
                const value = try decodeVarintAt(data, &pos);
                break :blk Field{
                    .tag = key.tag,
                    .wire_type = .varint,
                    .data = data[start..pos],
                    .varint_value = value,
                };
            },
            @backingInt(WireType.fixed64) => .{ .tag = key.tag, .wire_type = .fixed64, .data = try skipBytes(data, &pos, 8) },
            @backingInt(WireType.length_delimited) => .{ .tag = key.tag, .wire_type = .length_delimited, .data = try decodeLengthDelimitedAt(data, &pos) },
            @backingInt(WireType.fixed32) => .{ .tag = key.tag, .wire_type = .fixed32, .data = try skipBytes(data, &pos, 4) },
            else => error.UnsupportedWireType,
        };
    }
};

pub fn fieldVarintValue(field: Field) !u64 {
    if (field.wire_type != .varint) return error.InvalidWireType;
    return field.varint_value orelse decodeVarint(field.data);
}

pub fn decodeVarint(data: []const u8) !u64 {
    var pos: usize = 0;
    const value = try decodeVarintAt(data, &pos);
    if (pos != data.len) return error.TrailingData;
    return value;
}

/// Decode a varint from `data` at `pos`, updating `pos` to the first byte after it.
/// Most varints in a vector tile are one byte long, so that case is inlined.
pub inline fn decodeVarintAt(data: []const u8, pos: *usize) !u64 {
    if (pos.* < data.len and data[pos.*] < 0x80) {
        const b0 = data[pos.*];
        pos.* += 1;
        return b0;
    }
    return decodeVarintSlow(data, pos);
}

fn decodeVarintSlow(data: []const u8, pos: *usize) !u64 {
    if (pos.* >= data.len) return error.UnexpectedEof;

    // Fast path: two-byte varints are the most common multi-byte case.
    const b0 = data[pos.*];
    if (pos.* + 1 >= data.len) return error.UnexpectedEof;
    const b1 = data[pos.* + 1];
    if ((b1 & 0x80) == 0) {
        pos.* += 2;
        return @as(u64, b0 & 0x7f) | (@as(u64, b1) << 7);
    }

    // 3+ byte varint: seed with bytes 0–1, continue the loop from byte 2.
    var p = pos.* + 2;
    var value: u64 = @as(u64, b0 & 0x7f) | (@as(u64, b1 & 0x7f) << 7);
    var shift: u6 = 14;
    while (true) {
        if (p >= data.len) return error.UnexpectedEof;
        const byte = data[p];
        p += 1;

        value |= @as(u64, byte & 0x7f) << shift;
        if ((byte & 0x80) == 0) {
            pos.* = p;
            return value;
        }

        if (shift >= 63) return error.VarintOverflow;
        shift += 7;
    }
}

pub fn decodeFloat(data: []const u8) !f32 {
    if (data.len != 4) return error.UnexpectedEof;
    return @bitCast(std.mem.readInt(u32, data[0..4], .little));
}

pub fn decodeDouble(data: []const u8) !f64 {
    if (data.len != 8) return error.UnexpectedEof;
    return @bitCast(std.mem.readInt(u64, data[0..8], .little));
}

pub fn decodeZigZag32(value: u32) i32 {
    const shifted: i32 = @bitCast(value >> 1);
    const mask: i32 = -@as(i32, @intCast(value & 1));
    return shifted ^ mask;
}

pub fn decodeZigZag64(value: u64) i64 {
    const shifted: i64 = @bitCast(value >> 1);
    const mask: i64 = -@as(i64, @intCast(value & 1));
    return shifted ^ mask;
}

pub fn encodeZigZag32(value: i32) u32 {
    return (@as(u32, @bitCast(value)) << 1) ^ @as(u32, @bitCast(value >> 31));
}

pub fn encodeZigZag64(value: i64) u64 {
    return (@as(u64, @bitCast(value)) << 1) ^ @as(u64, @bitCast(value >> 63));
}

/// Iterator for packed `uint32` payloads (for example geometry and tags arrays).
pub const PackedUInt32Iterator = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn init(data: []const u8) PackedUInt32Iterator {
        return .{ .data = data };
    }

    /// Returns the next unpacked integer from the packed sequence.
    pub fn next(self: *PackedUInt32Iterator) !?u32 {
        if (self.pos >= self.data.len) return null;
        const value = try decodeVarintAt(self.data, &self.pos);
        return std.math.cast(u32, value) orelse error.IntegerOverflow;
    }
};

// Encoding

/// Longest possible varint encoding of a `u64`.
pub const max_varint_len = 10;

/// Protobuf field key: `(tag << 3) | wire_type`.
pub fn fieldKey(tag: u32, wire: WireType) u64 {
    return (@as(u64, tag) << 3) | @as(u64, @backingInt(wire));
}

/// Byte length of `value` when encoded as a protobuf varint.
pub fn varintSerializedLen(value: u64) usize {
    var n: usize = 1;
    var v = value;
    while (v >= 0x80) {
        v >>= 7;
        n += 1;
    }
    return n;
}

/// Byte length of a packed `repeated uint32` payload (each element as a varint).
pub fn packedUInt32SerializedLen(values: []const u32) usize {
    var n: usize = 0;
    for (values) |x| n += varintSerializedLen(x);
    return n;
}

/// Write `value` as a varint to the start of `buf` and return the number of
/// bytes written. `buf` must hold at least `varintSerializedLen(value)` bytes.
pub fn writeVarint(buf: []u8, value: u64) usize {
    var v = value;
    var i: usize = 0;
    while (v >= 0x80) : (i += 1) {
        buf[i] = @as(u8, @truncate(v)) | 0x80;
        v >>= 7;
    }
    buf[i] = @truncate(v);
    return i + 1;
}

/// Writer that appends to an `std.ArrayList(u8)`.
pub const ListWriter = struct {
    list: *std.ArrayList(u8),
    allocator: std.mem.Allocator,

    pub fn append(self: ListWriter, b: u8) std.mem.Allocator.Error!void {
        try self.list.append(self.allocator, b);
    }

    pub fn appendSlice(self: ListWriter, s: []const u8) std.mem.Allocator.Error!void {
        try self.list.appendSlice(self.allocator, s);
    }
};

/// Writer into a fixed buffer.
pub const SliceWriter = struct {
    buf: []u8,
    pos: usize = 0,

    pub fn append(self: *SliceWriter, b: u8) error{BufferTooSmall}!void {
        if (self.pos >= self.buf.len) return error.BufferTooSmall;
        self.buf[self.pos] = b;
        self.pos += 1;
    }

    pub fn appendSlice(self: *SliceWriter, s: []const u8) error{BufferTooSmall}!void {
        if (s.len > self.buf.len - self.pos) return error.BufferTooSmall;
        @memcpy(self.buf[self.pos..][0..s.len], s);
        self.pos += s.len;
    }
};

/// Append `value` as a varint. `writer` is a `ListWriter`, a `*SliceWriter`
/// or anything else with `append(u8)` and `appendSlice([]const u8)`.
pub fn appendVarint(writer: anytype, value: u64) !void {
    var buf: [max_varint_len]u8 = undefined;
    try writer.appendSlice(buf[0..writeVarint(&buf, value)]);
}

pub fn appendVarintField(writer: anytype, tag: u32, value: u64) !void {
    try appendVarint(writer, fieldKey(tag, .varint));
    try appendVarint(writer, value);
}

pub fn appendLengthDelimitedField(writer: anytype, tag: u32, payload: []const u8) !void {
    try appendVarint(writer, fieldKey(tag, .length_delimited));
    try appendVarint(writer, payload.len);
    try writer.appendSlice(payload);
}

/// Append a packed `repeated uint32` field.
pub fn appendPackedUInt32Field(writer: anytype, tag: u32, values: []const u32) !void {
    try appendVarint(writer, fieldKey(tag, .length_delimited));
    try appendVarint(writer, packedUInt32SerializedLen(values));
    for (values) |v| try appendVarint(writer, v);
}
