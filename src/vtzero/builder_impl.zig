//! Internal types for vector tile encoding.

const std = @import("std");
const pbf = @import("detail/pbf.zig");
const types = @import("types.zig");
const mvt = @import("mvt_schema.zig");

const IndexValue = types.IndexValue;

/// Below this many entries, duplicate checks scan the table; from then on
/// they use a hash index (same threshold as vtzero).
const max_entries_flat: u32 = 20;

/// One serialized key or value table, with a lazily built hash index for
/// duplicate detection. The index stores offsets into `data`, so it copies
/// no entries and survives reallocation.
pub const Table = struct {
    /// Layer field tag of the entries (`keys` or `values`).
    tag: u32,
    /// Encoded entries, each a complete length-delimited layer field.
    data: std.ArrayList(u8) = .empty,
    count: u32 = 0,
    index: Index = .empty,
    indexed: bool = false,

    /// Location of one entry's payload inside `data`.
    const Span = struct { start: usize, len: usize };

    const Index = std.HashMapUnmanaged(Span, u32, SpanContext, std.hash_map.default_max_load_percentage);

    const SpanContext = struct {
        data: []const u8,

        pub fn hash(ctx: SpanContext, s: Span) u64 {
            return std.hash.Wyhash.hash(0, ctx.data[s.start..][0..s.len]);
        }

        pub fn eql(ctx: SpanContext, a: Span, b: Span) bool {
            return std.mem.eql(u8, ctx.data[a.start..][0..a.len], ctx.data[b.start..][0..b.len]);
        }
    };

    /// Allow looking up table entries by raw byte slice.
    const BytesContext = struct {
        data: []const u8,

        pub fn hash(_: BytesContext, key: []const u8) u64 {
            return std.hash.Wyhash.hash(0, key);
        }

        pub fn eql(ctx: BytesContext, key: []const u8, s: Span) bool {
            return std.mem.eql(u8, key, ctx.data[s.start..][0..s.len]);
        }
    };

    fn deinit(self: *Table, allocator: std.mem.Allocator) void {
        self.data.deinit(allocator);
        self.index.deinit(allocator);
    }

    fn spanContext(self: *const Table) SpanContext {
        return .{ .data = self.data.items };
    }

    /// Append `bytes` as a new entry without checking for duplicates.
    /// Either the entry is added completely or the table is left unchanged.
    fn append(self: *Table, allocator: std.mem.Allocator, bytes: []const u8) !IndexValue {
        // maxInt(u32) is reserved as IndexValue's invalid sentinel.
        if (self.count == std.math.maxInt(u32)) return error.TooManyTableEntries;

        const key = pbf.fieldKey(self.tag, .length_delimited);
        const header_len = pbf.varintSerializedLen(key) + pbf.varintSerializedLen(bytes.len);
        if (self.indexed) try self.index.ensureUnusedCapacityContext(allocator, 1, self.spanContext());
        try self.data.ensureUnusedCapacity(allocator, header_len + bytes.len);

        var header: [2 * pbf.max_varint_len]u8 = undefined;
        var n = pbf.writeVarint(&header, key);
        n += pbf.writeVarint(header[n..], bytes.len);
        self.data.appendSliceAssumeCapacity(header[0..n]);
        const span: Span = .{ .start = self.data.items.len, .len = bytes.len };
        self.data.appendSliceAssumeCapacity(bytes);

        const index = self.count;
        self.count += 1;
        if (self.indexed) {
            // Keep the first index if this is a duplicate.
            const gop = self.index.getOrPutAssumeCapacityContext(span, self.spanContext());
            if (!gop.found_existing) gop.value_ptr.* = index;
        }
        return .init(index);
    }

    /// Append `bytes` unless an equal entry exists; return the entry's index.
    fn add(self: *Table, allocator: std.mem.Allocator, bytes: []const u8) !IndexValue {
        if (!self.indexed) {
            if (self.count < max_entries_flat) {
                if (try self.scan(bytes)) |index| return index;
                return self.append(allocator, bytes);
            }
            try self.buildIndex(allocator);
        }
        if (self.index.getAdapted(bytes, BytesContext{ .data = self.data.items })) |index| return .init(index);
        return self.append(allocator, bytes);
    }

    fn scan(self: *const Table, bytes: []const u8) !?IndexValue {
        var reader = pbf.Reader.init(self.data.items);
        var i: u32 = 0;
        while (try reader.skipToTag(self.tag, .length_delimited)) |payload| : (i += 1) {
            if (std.mem.eql(u8, payload, bytes)) return .init(i);
        }
        return null;
    }

    fn buildIndex(self: *Table, allocator: std.mem.Allocator) !void {
        try self.index.ensureTotalCapacityContext(allocator, self.count, self.spanContext());
        var reader = pbf.Reader.init(self.data.items);
        var i: u32 = 0;
        while (try reader.skipToTag(self.tag, .length_delimited)) |payload| : (i += 1) {
            const span: Span = .{ .start = payload.ptr - self.data.items.ptr, .len = payload.len };
            const gop = self.index.getOrPutAssumeCapacityContext(span, self.spanContext());
            if (!gop.found_existing) gop.value_ptr.* = i;
        }
        self.indexed = true;
    }
};

/// Encoded geometry of a feature being committed.
pub const GeometryPayload = union(enum) {
    /// Already-encoded packed geometry bytes.
    encoded: []const u8,
    /// Command and parameter integers that still need to be packed.
    commands: []const u32,

    fn encodedLen(self: GeometryPayload) usize {
        return switch (self) {
            .encoded => |bytes| bytes.len,
            .commands => |ints| pbf.packedUInt32SerializedLen(ints),
        };
    }
};

/// Internal layer state matching C++ `vtzero::detail::layer_builder_impl`.
pub const LayerBuilderImpl = struct {
    allocator: std.mem.Allocator,
    /// Layer message so far: version, name, extent, then repeated `features`.
    data: std.ArrayList(u8) = .empty,
    keys: Table = .{ .tag = mvt.Layer.keys },
    values: Table = .{ .tag = mvt.Layer.values },
    num_features: usize = 0,
    /// Reused buffer for encoding string values before they are looked up.
    scratch: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, name: []const u8, version: u32, extent: u32) !*LayerBuilderImpl {
        const layer = try allocator.create(LayerBuilderImpl);
        errdefer allocator.destroy(layer);
        layer.* = .{ .allocator = allocator };
        errdefer layer.data.deinit(allocator);

        const w = layer.writer();
        try pbf.appendVarintField(w, mvt.Layer.version, version);
        try pbf.appendLengthDelimitedField(w, mvt.Layer.name, name);
        try pbf.appendVarintField(w, mvt.Layer.extent, extent);
        return layer;
    }

    pub fn deinit(self: *LayerBuilderImpl) void {
        self.keys.deinit(self.allocator);
        self.values.deinit(self.allocator);
        self.scratch.deinit(self.allocator);
        self.data.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn writer(self: *LayerBuilderImpl) pbf.ListWriter {
        return .{ .list = &self.data, .allocator = self.allocator };
    }

    pub fn addKeyWithoutDupCheck(self: *LayerBuilderImpl, text: []const u8) !IndexValue {
        return self.keys.append(self.allocator, text);
    }

    pub fn addKey(self: *LayerBuilderImpl, text: []const u8) !IndexValue {
        return self.keys.add(self.allocator, text);
    }

    pub fn addValueWithoutDupCheck(self: *LayerBuilderImpl, value: []const u8) !IndexValue {
        return self.values.append(self.allocator, value);
    }

    pub fn addValue(self: *LayerBuilderImpl, value: []const u8) !IndexValue {
        return self.values.add(self.allocator, value);
    }

    /// Add a string value given as plain text, with duplicate check.
    pub fn addStringValue(self: *LayerBuilderImpl, text: []const u8) !IndexValue {
        self.scratch.clearRetainingCapacity();
        try pbf.appendLengthDelimitedField(pbf.ListWriter{ .list = &self.scratch, .allocator = self.allocator }, mvt.Value.string_value, text);
        return self.values.add(self.allocator, self.scratch.items);
    }

    pub fn numKeys(self: *const LayerBuilderImpl) u32 {
        return self.keys.count;
    }

    pub fn numValues(self: *const LayerBuilderImpl) u32 {
        return self.values.count;
    }

    /// Append one nested `Feature` message (layer field `features`) to the
    /// layer. Space is reserved up front, so either the whole feature is
    /// written or, on allocation failure, nothing is.
    pub fn appendFeature(
        self: *LayerBuilderImpl,
        id: ?u64,
        feature_type: types.GeomType,
        geometry: GeometryPayload,
        tags: []const u32,
    ) !void {
        const geometry_len = geometry.encodedLen();
        var inner_len: usize = 0;
        if (id) |id_value| {
            inner_len += pbf.varintSerializedLen(pbf.fieldKey(mvt.Feature.id, .varint));
            inner_len += pbf.varintSerializedLen(id_value);
        }
        inner_len += pbf.varintSerializedLen(pbf.fieldKey(mvt.Feature.type, .varint));
        inner_len += pbf.varintSerializedLen(@backingInt(feature_type));

        inner_len += pbf.varintSerializedLen(pbf.fieldKey(mvt.Feature.geometry, .length_delimited));
        inner_len += pbf.varintSerializedLen(geometry_len);
        inner_len += geometry_len;

        if (tags.len != 0) {
            const tags_len = pbf.packedUInt32SerializedLen(tags);
            inner_len += pbf.varintSerializedLen(pbf.fieldKey(mvt.Feature.tags, .length_delimited));
            inner_len += pbf.varintSerializedLen(tags_len);
            inner_len += tags_len;
        }

        const outer_key = pbf.fieldKey(mvt.Layer.features, .length_delimited);
        const total_len = pbf.varintSerializedLen(outer_key) + pbf.varintSerializedLen(inner_len) + inner_len;
        try self.data.ensureUnusedCapacity(self.allocator, total_len);
        const start = self.data.items.len;

        // Capacity is reserved, so none of the writes below can fail.
        const w = self.writer();
        pbf.appendVarint(w, outer_key) catch unreachable;
        pbf.appendVarint(w, inner_len) catch unreachable;
        if (id) |id_value| pbf.appendVarintField(w, mvt.Feature.id, id_value) catch unreachable;
        pbf.appendVarintField(w, mvt.Feature.type, @backingInt(feature_type)) catch unreachable;
        pbf.appendVarint(w, pbf.fieldKey(mvt.Feature.geometry, .length_delimited)) catch unreachable;
        pbf.appendVarint(w, geometry_len) catch unreachable;
        switch (geometry) {
            .encoded => |bytes| self.data.appendSliceAssumeCapacity(bytes),
            .commands => |ints| for (ints) |v| pbf.appendVarint(w, v) catch unreachable,
        }
        if (tags.len != 0) pbf.appendPackedUInt32Field(w, mvt.Feature.tags, tags) catch unreachable;

        std.debug.assert(self.data.items.len - start == total_len);
        self.num_features += 1;
    }

    fn payloadLen(self: *const LayerBuilderImpl) usize {
        return self.data.items.len + self.keys.data.items.len + self.values.data.items.len;
    }

    /// Upper bound on the byte length written by `appendTo`. Layers without
    /// features are not written at all (as in vtzero).
    pub fn estimatedSize(self: *const LayerBuilderImpl) usize {
        if (self.num_features == 0) return 0;
        return self.payloadLen() + 1 + pbf.max_varint_len;
    }

    /// Append this layer as a `layers` field of a tile message.
    pub fn appendTo(self: *const LayerBuilderImpl, w: anytype) !void {
        if (self.num_features == 0) return;
        try pbf.appendVarint(w, pbf.fieldKey(mvt.Tile.layers, .length_delimited));
        try pbf.appendVarint(w, self.payloadLen());
        try w.appendSlice(self.data.items);
        try w.appendSlice(self.keys.data.items);
        try w.appendSlice(self.values.data.items);
    }
};
