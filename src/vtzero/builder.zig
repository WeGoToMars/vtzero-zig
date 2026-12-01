//! Vector tile builders. They all allocate with the allocator passed to
//! `TileBuilder.init`.

const std = @import("std");
const types = @import("types.zig");
const pbf = @import("detail/pbf.zig");
const mvt = @import("mvt_schema.zig");
const impl = @import("builder_impl.zig");
const layer_mod = @import("layer.zig");
const feature_mod = @import("feature.zig");
const property_mod = @import("property.zig");
const property_value_mod = @import("property_value.zig");
const encoded_value_mod = @import("encoded_property_value.zig");
const property_mapper_mod = @import("property_mapper.zig");
const geometry_mod = @import("geometry.zig");

pub const GeomType = types.GeomType;
pub const Point = types.Point;
pub const Geometry = types.Geometry;
pub const IndexValue = types.IndexValue;
pub const IndexValuePair = types.IndexValuePair;
pub const Layer = layer_mod.Layer;
pub const Feature = feature_mod.Feature;
pub const Property = property_mod.Property;
pub const PropertyValue = property_value_mod.PropertyValue;
pub const EncodedPropertyValue = encoded_value_mod.EncodedPropertyValue;
pub const PropertyMapper = property_mapper_mod.PropertyMapper;

const LayerBuilderImpl = impl.LayerBuilderImpl;
const commandMoveTo = geometry_mod.commandMoveTo;
const commandLineTo = geometry_mod.commandLineTo;
const commandClosePath = geometry_mod.commandClosePath;

/// Geometries hold at most 2^29 - 1 points per command (spec 4.3.1).
const max_points: u32 = (1 << 29) - 1;

const LayerEntry = union(enum) {
    existing: []const u8,
    built: *LayerBuilderImpl,
};

/// Builds a vector tile: add layers, then call `serialize`.
pub const TileBuilder = struct {
    allocator: std.mem.Allocator,
    layers: std.ArrayList(LayerEntry) = .empty,

    pub fn init(allocator: std.mem.Allocator) TileBuilder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *TileBuilder) void {
        for (self.layers.items) |entry| {
            switch (entry) {
                .existing => {},
                .built => |layer| layer.deinit(),
            }
        }
        self.layers.deinit(self.allocator);
    }

    /// Add an already-encoded layer message. `data` is not copied and must
    /// stay valid until the tile is serialized.
    pub fn addExistingLayerData(self: *TileBuilder, data: []const u8) !void {
        try self.layers.append(self.allocator, .{ .existing = data });
    }

    /// Add an existing layer unchanged. Its data is not copied and must stay
    /// valid until the tile is serialized.
    pub fn addExistingLayer(self: *TileBuilder, layer: Layer) !void {
        try self.addExistingLayerData(layer.data orelse return error.InvalidLayer);
    }

    pub fn createLayer(self: *TileBuilder, name: []const u8, version: u32, extent: u32) !LayerBuilder {
        const layer = try LayerBuilderImpl.init(self.allocator, name, version, extent);
        errdefer layer.deinit();
        try self.layers.append(self.allocator, .{ .built = layer });
        return .{ .layer = layer };
    }

    /// Create an empty layer with the name, version, and extent of `layer`.
    pub fn createLayerFromExisting(self: *TileBuilder, layer: Layer) !LayerBuilder {
        if (!layer.valid()) return error.InvalidLayer;
        return self.createLayer(layer.name(), layer.version(), layer.extent());
    }

    /// Append the encoded vector tile to `out`, keeping its existing contents.
    pub fn serializeAppend(self: *const TileBuilder, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        var estimated: usize = 0;
        for (self.layers.items) |entry| {
            estimated += switch (entry) {
                .existing => |bytes| bytes.len + 1 + pbf.max_varint_len,
                .built => |layer| layer.estimatedSize(),
            };
        }
        try out.ensureUnusedCapacity(allocator, estimated);
        try self.writeTo(pbf.ListWriter{ .list = out, .allocator = allocator });
    }

    /// Return the encoded vector tile, owned by the caller.
    pub fn serialize(self: *const TileBuilder, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try self.serializeAppend(allocator, &out);
        return out.toOwnedSlice(allocator);
    }

    /// Write the encoded tile into `buf` without allocating. Returns the
    /// number of bytes written, or `error.BufferTooSmall`.
    pub fn serializeBounded(self: *const TileBuilder, buf: []u8) !usize {
        var w = pbf.SliceWriter{ .buf = buf };
        try self.writeTo(&w);
        return w.pos;
    }

    fn writeTo(self: *const TileBuilder, w: anytype) !void {
        for (self.layers.items) |entry| {
            switch (entry) {
                .existing => |bytes| try pbf.appendLengthDelimitedField(w, mvt.Tile.layers, bytes),
                .built => |layer| try layer.appendTo(w),
            }
        }
    }
};

/// Builder for one layer.
pub const LayerBuilder = struct {
    layer: *LayerBuilderImpl,

    pub fn addKeyWithoutDupCheck(self: *LayerBuilder, text: []const u8) !IndexValue {
        return self.layer.addKeyWithoutDupCheck(text);
    }

    pub fn addKey(self: *LayerBuilder, text: []const u8) !IndexValue {
        return self.layer.addKey(text);
    }

    pub fn addValueWithoutDupCheck(self: *LayerBuilder, value: PropertyValue) !IndexValue {
        return self.layer.addValueWithoutDupCheck(value.data orelse return error.InvalidPropertyValue);
    }

    pub fn addEncodedValueWithoutDupCheck(self: *LayerBuilder, value: EncodedPropertyValue) !IndexValue {
        return self.layer.addValueWithoutDupCheck(value.data());
    }

    pub fn addValue(self: *LayerBuilder, value: PropertyValue) !IndexValue {
        return self.layer.addValue(value.data orelse return error.InvalidPropertyValue);
    }

    pub fn addEncodedValue(self: *LayerBuilder, value: EncodedPropertyValue) !IndexValue {
        return self.layer.addValue(value.data());
    }

    /// Copy a feature's id, geometry, and properties by value into this layer.
    /// Requires `Layer.loadTables` on the source layer (returns
    /// `error.TablesNotLoaded` otherwise). Without tables, use
    /// `GeometryFeatureBuilder` with `copyPropertiesMapped`.
    pub fn addFeature(self: *LayerBuilder, feature: Feature) !void {
        var fb = GeometryFeatureBuilder.init(self);
        defer fb.deinit();
        try fb.copyId(feature);
        try fb.setGeometry(feature.geometry());
        try fb.copyProperties(feature);
        try fb.commit();
    }
};

const PendingGeometry = union(enum) {
    commands: std.ArrayList(u32),
    /// Borrowed from the caller of `GeometryFeatureBuilder.setGeometry`.
    encoded: []const u8,
};

/// Lifecycle of a feature builder.
const FeatureLifecycle = enum { building, committed, rolled_back };

/// `addProperty()` stores new keys and values in the layer's shared tables
/// immediately. `commit()` writes the feature with indexes into those tables.
/// `rollback()` discards the feature and leaves the table entries in place.
const FeatureBuilderCommon = struct {
    layer: *LayerBuilderImpl,
    feature_type: GeomType,
    id: ?u64 = null,
    tags: std.ArrayList(u32) = .empty,
    geometry: ?PendingGeometry = null,
    lifecycle: FeatureLifecycle = .building,
    /// Points still expected by the geometry part being built.
    remaining: u32 = 0,
    /// Last point written, which the next point is delta-encoded against.
    cursor: Point = .{},

    fn allocator(self: *const FeatureBuilderCommon) std.mem.Allocator {
        return self.layer.allocator;
    }

    fn reset(self: *FeatureBuilderCommon) void {
        self.tags.deinit(self.allocator());
        self.tags = .empty;
        if (self.geometry) |*g| switch (g.*) {
            .commands => |*list| list.deinit(self.allocator()),
            .encoded => {},
        };
        self.geometry = null;
        self.id = null;
        self.remaining = 0;
        self.cursor = .{};
    }

    fn deinit(self: *FeatureBuilderCommon) void {
        self.reset();
        self.* = undefined;
    }

    fn checkBuilding(self: *const FeatureBuilderCommon) !void {
        if (self.lifecycle != .building) return error.FeatureBuilderFinalized;
    }

    fn setId(self: *FeatureBuilderCommon, id: u64) !void {
        try self.checkBuilding();
        if (self.geometry != null) return error.InvalidBuilderState;
        if (self.tags.items.len != 0) return error.InvalidBuilderState;
        self.id = id;
    }

    fn copyId(self: *FeatureBuilderCommon, feature: Feature) !void {
        if (feature.hasId()) try self.setId(feature.id());
    }

    /// Return the geometry command list, creating it if needed. Fails if
    /// properties have already been added.
    fn commands(self: *FeatureBuilderCommon) !*std.ArrayList(u32) {
        try self.checkBuilding();
        if (self.tags.items.len != 0) return error.InvalidBuilderState;
        if (self.geometry == null) self.geometry = .{ .commands = .empty };
        return switch (self.geometry.?) {
            .commands => |*list| list,
            .encoded => error.GeometryAlreadySet,
        };
    }

    /// Append `ints` to the geometry, all or nothing.
    fn appendCommands(self: *FeatureBuilderCommon, ints: []const u32) !void {
        const list = try self.commands();
        list.appendSlice(self.allocator(), ints) catch |err| {
            // Clear empty geometry on failure so the caller can retry.
            if (list.items.len == 0) self.geometry = null;
            return err;
        };
    }

    /// Append `point`, delta-encoded against the cursor, after `prefix` and
    /// before `suffix`.
    fn appendPoint(self: *FeatureBuilderCommon, prefix: []const u32, point: Point, suffix: []const u32) !void {
        var buf: [4]u32 = undefined;
        @memcpy(buf[0..prefix.len], prefix);
        buf[prefix.len] = pbf.encodeZigZag32(try coordinateDelta(self.cursor.x, point.x));
        buf[prefix.len + 1] = pbf.encodeZigZag32(try coordinateDelta(self.cursor.y, point.y));
        const n = prefix.len + 2 + suffix.len;
        @memcpy(buf[prefix.len + 2 .. n], suffix);
        try self.appendCommands(buf[0..n]);
        self.cursor = point;
    }

    /// MVT 4.3.2 limits the magnitude of a coordinate delta to 2^31 - 1.
    fn coordinateDelta(from: i32, to: i32) !i32 {
        const delta = @as(i64, to) - from;
        if (@abs(delta) > std.math.maxInt(i32)) return error.CoordinateDeltaTooLarge;
        return @intCast(delta);
    }

    /// Check that a geometry part (multipoint, linestring, or ring) of
    /// `count` points can start now.
    fn checkPart(self: *FeatureBuilderCommon, count: u32, min_count: u32) !void {
        if (count < min_count or count > max_points) return error.InvalidGeometryCount;
        if (self.remaining != 0) return error.IncompleteGeometry;
        _ = try self.commands();
    }

    fn checkCanAddProperty(self: *const FeatureBuilderCommon) !void {
        if (self.remaining != 0) return error.IncompleteGeometry;
        try self.checkBuilding();
        if (self.geometry == null) return error.GeometryNotSet;
    }

    fn addTag(self: *FeatureBuilderCommon, key_index: IndexValue, value_index: IndexValue) !void {
        try self.tags.appendSlice(self.allocator(), &.{ key_index.value(), value_index.value() });
    }

    fn addProperty(self: *FeatureBuilderCommon, key: anytype, value: anytype) !void {
        try self.checkCanAddProperty();
        // Validate arguments and reserve tag capacity before mutating the layer,
        // so only OOM can leave an unused key or value.
        try self.tags.ensureUnusedCapacity(self.allocator(), 2);
        if (@TypeOf(key) == IndexValue) try checkIndex(key, self.layer.numKeys());
        if (@TypeOf(value) == IndexValue) try checkIndex(value, self.layer.numValues());
        const value_index = try resolveValue(self.layer, value);
        const key_index = try resolveKey(self.layer, key);
        self.tags.appendSliceAssumeCapacity(&.{ key_index.value(), value_index.value() });
    }

    fn addPropertyObject(self: *FeatureBuilderCommon, prop: Property) !void {
        if (!prop.valid()) return error.InvalidProperty;
        try self.addProperty(prop.key(), prop.value());
    }

    fn addPropertyIndexes(self: *FeatureBuilderCommon, idxs: IndexValuePair) !void {
        try self.checkCanAddProperty();
        if (!idxs.valid()) return error.InvalidIndexPair;
        try checkIndex(idxs.key(), self.layer.numKeys());
        try checkIndex(idxs.value(), self.layer.numValues());
        try self.addTag(idxs.key(), idxs.value());
    }

    /// Copy all properties of `feature`, or none on error.
    fn copyProperties(self: *FeatureBuilderCommon, feature: Feature) !void {
        const tags_len = self.tags.items.len;
        errdefer self.tags.shrinkRetainingCapacity(tags_len);
        var f = feature;
        f.resetProperty();
        while (try f.nextProperty()) |prop| try self.addPropertyObject(prop);
    }

    /// All or nothing, like `copyProperties`.
    fn copyPropertiesMapped(self: *FeatureBuilderCommon, feature: Feature, mapper: *PropertyMapper) !void {
        const tags_len = self.tags.items.len;
        errdefer self.tags.shrinkRetainingCapacity(tags_len);
        var f = feature;
        f.resetProperty();
        while (try f.nextPropertyIndexes()) |idxs| try self.addPropertyIndexes(try mapper.map(idxs));
    }

    /// A no-op if already committed or rolled back.
    fn rollback(self: *FeatureBuilderCommon) void {
        if (self.lifecycle != .building) return;
        self.reset();
        self.lifecycle = .rolled_back;
    }

    /// Write the feature to the layer. A no-op if already committed or
    /// rolled back. On error the builder is unchanged and can be retried
    /// or rolled back.
    fn commit(self: *FeatureBuilderCommon) !void {
        if (self.lifecycle != .building) return;
        if (self.remaining != 0) return error.IncompleteGeometry;
        const geometry = self.geometry orelse return error.GeometryNotSet;
        try self.layer.appendFeature(self.id, self.feature_type, switch (geometry) {
            .commands => |list| .{ .commands = list.items },
            .encoded => |bytes| .{ .encoded = bytes },
        }, self.tags.items);
        self.lifecycle = .committed;
    }
};

/// Builder for point features.
pub const PointFeatureBuilder = struct {
    common: FeatureBuilderCommon,

    pub fn init(layer: *LayerBuilder) PointFeatureBuilder {
        return .{ .common = .{ .layer = layer.layer, .feature_type = .POINT } };
    }

    pub fn deinit(self: *PointFeatureBuilder) void {
        self.common.deinit();
    }

    pub fn setId(self: *PointFeatureBuilder, id: u64) !void {
        try self.common.setId(id);
    }

    pub fn copyId(self: *PointFeatureBuilder, feature: Feature) !void {
        try self.common.copyId(feature);
    }

    /// Add a single point. Cannot be combined with `addPoints`.
    pub fn addPoint(self: *PointFeatureBuilder, point: Point) !void {
        try self.common.checkBuilding();
        if (self.common.geometry != null) return error.InvalidBuilderState;
        try self.common.appendPoint(&.{commandMoveTo(1)}, point, &.{});
    }

    /// Start a multipoint of `count` points, set with `setPoint`. Cannot be
    /// combined with `addPoint`.
    pub fn addPoints(self: *PointFeatureBuilder, count: u32) !void {
        try self.common.checkBuilding();
        if (self.common.geometry != null) return error.InvalidBuilderState;
        try self.common.checkPart(count, 1);
        try self.common.appendCommands(&.{commandMoveTo(count)});
        self.common.remaining = count;
    }

    pub fn setPoint(self: *PointFeatureBuilder, point: Point) !void {
        if (self.common.remaining == 0) return error.InvalidBuilderState;
        try self.common.appendPoint(&.{}, point, &.{});
        self.common.remaining -= 1;
    }

    /// Add a multipoint of `points`.
    pub fn addPointsFromContainer(self: *PointFeatureBuilder, points: []const Point) !void {
        try self.addPoints(try pointCount(points.len));
        for (points) |pt| try self.setPoint(pt);
    }

    pub fn addProperty(self: *PointFeatureBuilder, key: anytype, value: anytype) !void {
        try self.common.addProperty(key, value);
    }

    pub fn addPropertyObject(self: *PointFeatureBuilder, prop: Property) !void {
        try self.common.addPropertyObject(prop);
    }

    pub fn addPropertyIndexes(self: *PointFeatureBuilder, idxs: IndexValuePair) !void {
        try self.common.addPropertyIndexes(idxs);
    }

    /// Copy feature properties by value (atomic on error). Requires loaded
    /// tables on the source layer; see `LayerBuilder.addFeature`.
    pub fn copyProperties(self: *PointFeatureBuilder, feature: Feature) !void {
        try self.common.copyProperties(feature);
    }

    /// Copy the properties of `feature` through `mapper`, without tables.
    pub fn copyPropertiesMapped(self: *PointFeatureBuilder, feature: Feature, mapper: *PropertyMapper) !void {
        try self.common.copyPropertiesMapped(feature, mapper);
    }

    pub fn rollback(self: *PointFeatureBuilder) void {
        self.common.rollback();
    }

    pub fn commit(self: *PointFeatureBuilder) !void {
        try self.common.commit();
    }
};

/// Builder for linestring features.
pub const LinestringFeatureBuilder = struct {
    common: FeatureBuilderCommon,
    start_line: bool = false,

    pub fn init(layer: *LayerBuilder) LinestringFeatureBuilder {
        return .{ .common = .{ .layer = layer.layer, .feature_type = .LINESTRING } };
    }

    pub fn deinit(self: *LinestringFeatureBuilder) void {
        self.common.deinit();
    }

    pub fn setId(self: *LinestringFeatureBuilder, id: u64) !void {
        try self.common.setId(id);
    }

    pub fn copyId(self: *LinestringFeatureBuilder, feature: Feature) !void {
        try self.common.copyId(feature);
    }

    /// Start a linestring of `count` points, set with `setPoint`.
    pub fn addLinestring(self: *LinestringFeatureBuilder, count: u32) !void {
        try self.common.checkPart(count, 2);
        self.common.remaining = count;
        self.start_line = true;
    }

    pub fn setPoint(self: *LinestringFeatureBuilder, point: Point) !void {
        const c = &self.common;
        if (c.remaining == 0) return error.InvalidBuilderState;
        if (self.start_line) {
            try c.appendPoint(&.{commandMoveTo(1)}, point, &.{commandLineTo(c.remaining - 1)});
            self.start_line = false;
        } else {
            if (point.x == c.cursor.x and point.y == c.cursor.y) return error.ZeroLengthSegment;
            try c.appendPoint(&.{}, point, &.{});
        }
        c.remaining -= 1;
    }

    /// Add a linestring of `points`.
    pub fn addLinestringFromContainer(self: *LinestringFeatureBuilder, points: []const Point) !void {
        try self.addLinestring(try pointCount(points.len));
        for (points) |pt| try self.setPoint(pt);
    }

    pub fn addProperty(self: *LinestringFeatureBuilder, key: anytype, value: anytype) !void {
        try self.common.addProperty(key, value);
    }

    pub fn addPropertyObject(self: *LinestringFeatureBuilder, prop: Property) !void {
        try self.common.addPropertyObject(prop);
    }

    pub fn addPropertyIndexes(self: *LinestringFeatureBuilder, idxs: IndexValuePair) !void {
        try self.common.addPropertyIndexes(idxs);
    }

    /// Copy feature properties by value (atomic on error). Requires loaded
    /// tables on the source layer; see `LayerBuilder.addFeature`.
    pub fn copyProperties(self: *LinestringFeatureBuilder, feature: Feature) !void {
        try self.common.copyProperties(feature);
    }

    pub fn copyPropertiesMapped(self: *LinestringFeatureBuilder, feature: Feature, mapper: *PropertyMapper) !void {
        try self.common.copyPropertiesMapped(feature, mapper);
    }

    pub fn rollback(self: *LinestringFeatureBuilder) void {
        self.common.rollback();
        self.start_line = false;
    }

    pub fn commit(self: *LinestringFeatureBuilder) !void {
        try self.common.commit();
    }
};

/// Builder for polygon features.
pub const PolygonFeatureBuilder = struct {
    common: FeatureBuilderCommon,
    first: Point = .{},
    start_ring: bool = false,

    pub fn init(layer: *LayerBuilder) PolygonFeatureBuilder {
        return .{ .common = .{ .layer = layer.layer, .feature_type = .POLYGON } };
    }

    pub fn deinit(self: *PolygonFeatureBuilder) void {
        self.common.deinit();
    }

    pub fn setId(self: *PolygonFeatureBuilder, id: u64) !void {
        try self.common.setId(id);
    }

    pub fn copyId(self: *PolygonFeatureBuilder, feature: Feature) !void {
        try self.common.copyId(feature);
    }

    /// Start a ring of `count` points, set with `setPoint`. The last point
    /// must equal the first; alternatively end the ring with `closeRing`.
    pub fn addRing(self: *PolygonFeatureBuilder, count: u32) !void {
        try self.common.checkPart(count, 4);
        self.common.remaining = count;
        self.start_ring = true;
    }

    pub fn setPoint(self: *PolygonFeatureBuilder, point: Point) !void {
        const c = &self.common;
        if (c.remaining == 0) return error.InvalidBuilderState;
        if (self.start_ring) {
            try c.appendPoint(&.{commandMoveTo(1)}, point, &.{commandLineTo(c.remaining - 2)});
            self.first = point;
            self.start_ring = false;
        } else if (c.remaining == 1) {
            // The closing point is not written; ClosePath returns to `first`.
            if (point.x != self.first.x or point.y != self.first.y) return error.UnclosedRing;
            try c.appendCommands(&.{commandClosePath()});
        } else {
            if (point.x == c.cursor.x and point.y == c.cursor.y) return error.ZeroLengthSegment;
            try c.appendPoint(&.{}, point, &.{});
        }
        c.remaining -= 1;
    }

    /// Close the current ring instead of setting its last point.
    pub fn closeRing(self: *PolygonFeatureBuilder) !void {
        if (self.common.remaining != 1) return error.InvalidBuilderState;
        try self.common.appendCommands(&.{commandClosePath()});
        self.common.remaining = 0;
    }

    /// Add a ring of `points`; the last must equal the first.
    pub fn addRingFromContainer(self: *PolygonFeatureBuilder, points: []const Point) !void {
        try self.addRing(try pointCount(points.len));
        for (points) |pt| try self.setPoint(pt);
    }

    pub fn addProperty(self: *PolygonFeatureBuilder, key: anytype, value: anytype) !void {
        try self.common.addProperty(key, value);
    }

    pub fn addPropertyObject(self: *PolygonFeatureBuilder, prop: Property) !void {
        try self.common.addPropertyObject(prop);
    }

    pub fn addPropertyIndexes(self: *PolygonFeatureBuilder, idxs: IndexValuePair) !void {
        try self.common.addPropertyIndexes(idxs);
    }

    /// Copy feature properties by value (atomic on error). Requires loaded
    /// tables on the source layer; see `LayerBuilder.addFeature`.
    pub fn copyProperties(self: *PolygonFeatureBuilder, feature: Feature) !void {
        try self.common.copyProperties(feature);
    }

    pub fn copyPropertiesMapped(self: *PolygonFeatureBuilder, feature: Feature, mapper: *PropertyMapper) !void {
        try self.common.copyPropertiesMapped(feature, mapper);
    }

    pub fn rollback(self: *PolygonFeatureBuilder) void {
        self.common.rollback();
        self.first = .{};
        self.start_ring = false;
    }

    pub fn commit(self: *PolygonFeatureBuilder) !void {
        try self.common.commit();
    }
};

/// Builder for directly setting an already-encoded geometry.
pub const GeometryFeatureBuilder = struct {
    common: FeatureBuilderCommon,

    pub fn init(layer: *LayerBuilder) GeometryFeatureBuilder {
        return .{ .common = .{ .layer = layer.layer, .feature_type = .UNKNOWN } };
    }

    pub fn deinit(self: *GeometryFeatureBuilder) void {
        self.common.deinit();
    }

    pub fn setId(self: *GeometryFeatureBuilder, id: u64) !void {
        try self.common.setId(id);
    }

    pub fn copyId(self: *GeometryFeatureBuilder, feature: Feature) !void {
        try self.common.copyId(feature);
    }

    /// Set the encoded geometry, which must not be empty. `geometry.data` is
    /// borrowed until `commit`.
    pub fn setGeometry(self: *GeometryFeatureBuilder, geometry: Geometry) !void {
        try self.common.checkBuilding();
        if (self.common.geometry != null) return error.GeometryAlreadySet;
        if (geometry.data.len == 0) return error.EmptyGeometry;
        self.common.feature_type = geometry.geom_type;
        self.common.geometry = .{ .encoded = geometry.data };
    }

    pub fn addProperty(self: *GeometryFeatureBuilder, key: anytype, value: anytype) !void {
        try self.common.addProperty(key, value);
    }

    pub fn addPropertyObject(self: *GeometryFeatureBuilder, prop: Property) !void {
        try self.common.addPropertyObject(prop);
    }

    pub fn addPropertyIndexes(self: *GeometryFeatureBuilder, idxs: IndexValuePair) !void {
        try self.common.addPropertyIndexes(idxs);
    }

    /// Copy feature properties by value (atomic on error). Requires loaded
    /// tables on the source layer; see `LayerBuilder.addFeature`.
    pub fn copyProperties(self: *GeometryFeatureBuilder, feature: Feature) !void {
        try self.common.copyProperties(feature);
    }

    pub fn copyPropertiesMapped(self: *GeometryFeatureBuilder, feature: Feature, mapper: *PropertyMapper) !void {
        try self.common.copyPropertiesMapped(feature, mapper);
    }

    pub fn rollback(self: *GeometryFeatureBuilder) void {
        self.common.rollback();
    }

    pub fn commit(self: *GeometryFeatureBuilder) !void {
        try self.common.commit();
    }
};

fn pointCount(len: usize) !u32 {
    if (len > max_points) return error.InvalidGeometryCount;
    return @intCast(len);
}

fn isBytes(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => p.child == u8,
            .one => switch (@typeInfo(p.child)) {
                .array => |arr| arr.child == u8,
                else => false,
            },
            else => false,
        },
        else => false,
    };
}

fn checkIndex(index: IndexValue, table_size: u32) !void {
    if (!index.valid()) return error.InvalidIndexValue;
    if (index.value() >= table_size) return error.IndexOutOfRange;
}

/// Resolve a key to its index. Index arguments must have been checked.
fn resolveKey(layer: *LayerBuilderImpl, key: anytype) !IndexValue {
    const T = @TypeOf(key);
    if (T == IndexValue) return key;
    if (comptime isBytes(T)) return layer.addKey(key);
    @compileError("unsupported property key type " ++ @typeName(T) ++ "; expected a string or vtzero.IndexValue");
}

/// Resolve a value to its index. Index arguments must have been checked.
fn resolveValue(layer: *LayerBuilderImpl, value: anytype) !IndexValue {
    const T = @TypeOf(value);
    const enc = encoded_value_mod;
    var buf: enc.ScalarBuffer = undefined;

    if (T == IndexValue) return value;
    if (T == PropertyValue) return layer.addValue(value.data orelse return error.InvalidPropertyValue);
    if (T == EncodedPropertyValue) return layer.addValue(value.data());
    if (comptime isBytes(T)) return layer.addStringValue(value);
    return layer.addValue(switch (@typeInfo(T)) {
        .bool => enc.encodeBool(&buf, value),
        // Like an `int` literal in C++, an integer literal becomes an
        // `int_value`, unless it only fits a `uint_value`.
        .comptime_int => if (value <= std.math.maxInt(i64))
            enc.encodeInt(&buf, value)
        else
            enc.encodeUInt(&buf, value),
        .int => |info| if (info.bits > 64)
            @compileError("property values hold at most 64-bit integers, got " ++ @typeName(T))
        else if (info.signedness == .signed)
            enc.encodeInt(&buf, value)
        else
            enc.encodeUInt(&buf, value),
        .comptime_float => enc.encodeDouble(&buf, value),
        .float => if (T == f32)
            enc.encodeFloat(&buf, value)
        else if (T == f64)
            enc.encodeDouble(&buf, value)
        else
            @compileError("property values hold f32 or f64, got " ++ @typeName(T)),
        else => @compileError("unsupported property value type " ++ @typeName(T) ++
            "; expected a string, bool, integer, float, vtzero.PropertyValue, " ++
            "vtzero.EncodedPropertyValue, or vtzero.IndexValue"),
    });
}
