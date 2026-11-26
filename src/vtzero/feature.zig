const std = @import("std");
const pbf = @import("detail/pbf.zig");
const types = @import("types.zig");
const property_mod = @import("property.zig");
const property_value_mod = @import("property_value.zig");
const mvt = @import("mvt_schema.zig");

pub const GeomType = types.GeomType;
pub const Geometry = types.Geometry;
pub const IndexValuePair = types.IndexValuePair;
pub const Property = property_mod.Property;
pub const PropertyValue = property_value_mod.PropertyValue;

/// A layer's key and value tables, loaded by `Layer.loadTables`.
pub const LayerTables = struct {
    keys: []const []const u8,
    values: []const PropertyValue,
};

/// What a feature needs to know about its layer.
pub const LayerRef = struct {
    data: []const u8,
    key_table_size: usize,
    value_table_size: usize,
    keys_offset: usize = 0,
    values_offset: usize = 0,
    tables: ?*const LayerTables = null,
};

/// View of a feature message, with lazy property iteration.
pub const Feature = struct {
    layer_data: ?[]const u8 = null,
    key_table_size: usize = 0,
    value_table_size: usize = 0,
    /// Offsets of the first `keys` and `values` fields in `layer_data`.
    /// Lookups without `tables` start scanning there.
    keys_offset: usize = 0,
    values_offset: usize = 0,
    /// Set if the layer had its tables loaded; makes lookups constant time.
    tables: ?*const LayerTables = null,

    id_value: u64 = 0,
    properties: []const u8 = &.{},
    property_pos: usize = 0,
    num_properties_value: usize = 0,
    geometry_data: ?[]const u8 = null,
    geometry_type_value: GeomType = .UNKNOWN,
    has_id_value: bool = false,

    /// Parse and validate a feature message of the layer `layer_data`.
    pub fn init(layer_data: []const u8, key_table_size: usize, value_table_size: usize, data: []const u8) !Feature {
        return initInLayer(.{
            .data = layer_data,
            .key_table_size = key_table_size,
            .value_table_size = value_table_size,
        }, data);
    }

    /// Parse and validate a feature message of `layer`.
    pub fn initInLayer(layer: LayerRef, data: []const u8) !Feature {
        var result = Feature{
            .layer_data = layer.data,
            .key_table_size = layer.key_table_size,
            .value_table_size = layer.value_table_size,
            .keys_offset = layer.keys_offset,
            .values_offset = layer.values_offset,
            .tables = layer.tables,
        };
        var properties_seen = false;
        var pos: usize = 0;

        while (pos < data.len) {
            const key = try pbf.decodeKeyAt(data, &pos);
            const varint = @backingInt(pbf.WireType.varint);
            const length_delimited = @backingInt(pbf.WireType.length_delimited);

            // Known fields with an unexpected wire type are skipped as unknown
            // fields, as in vtzero.
            switch (key.tag) {
                mvt.Feature.id => if (key.wire_type == varint) {
                    result.id_value = try pbf.decodeVarintAt(data, &pos);
                    result.has_id_value = true;
                    continue;
                },
                mvt.Feature.tags => if (key.wire_type == length_delimited) {
                    if (properties_seen) return error.DuplicateTagsField;
                    result.properties = try pbf.decodeLengthDelimitedAt(data, &pos);
                    properties_seen = true;
                    continue;
                },
                mvt.Feature.type => if (key.wire_type == varint) {
                    result.geometry_type_value = switch (try pbf.decodeVarintAt(data, &pos)) {
                        0 => .UNKNOWN,
                        1 => .POINT,
                        2 => .LINESTRING,
                        3 => .POLYGON,
                        else => return error.UnknownGeometryTypeValue,
                    };
                    continue;
                },
                mvt.Feature.geometry => if (key.wire_type == length_delimited) {
                    if (result.geometry_data != null) return error.DuplicateGeometryField;
                    // As in vtzero, an empty geometry field counts as absent.
                    const geometry_data = try pbf.decodeLengthDelimitedAt(data, &pos);
                    if (geometry_data.len != 0) result.geometry_data = geometry_data;
                    continue;
                },
                else => {},
            }
            try pbf.skipFieldValueAt(data, &pos, key.wire_type);
        }

        // Spec 4.2 requires a geometry field.
        if (result.geometry_data == null) return error.MissingGeometryField;

        // Count the varints: one per byte with the high bit clear.
        var count: usize = 0;
        for (result.properties) |b| {
            if ((b & 0x80) == 0) count += 1;
        }
        // Spec 4.4 stores tags as key/value index pairs.
        if ((count % 2) != 0) return error.UnpairedPropertyIndexes;
        result.num_properties_value = count / 2;

        return result;
    }

    pub fn valid(self: Feature) bool {
        return self.geometry_data != null;
    }

    pub fn id(self: Feature) u64 {
        return self.id_value;
    }

    pub fn hasId(self: Feature) bool {
        return self.has_id_value;
    }

    pub fn geometryType(self: Feature) GeomType {
        return self.geometry_type_value;
    }

    pub fn geometry(self: Feature) Geometry {
        return .{
            .data = self.geometry_data orelse &.{},
            .geom_type = self.geometry_type_value,
        };
    }

    pub fn empty(self: Feature) bool {
        return self.num_properties_value == 0;
    }

    pub fn numProperties(self: Feature) usize {
        return self.num_properties_value;
    }

    pub fn resetProperty(self: *Feature) void {
        self.property_pos = 0;
    }

    /// Return the next key/value index pair from the packed tags array.
    pub fn nextPropertyIndexes(self: *Feature) !?IndexValuePair {
        _ = self.layer_data orelse return error.InvalidFeature;
        if (self.property_pos >= self.properties.len) return null;

        var pos = self.property_pos;
        const key_index = try pbf.decodeVarintAt(self.properties, &pos);
        const value_index = try pbf.decodeVarintAt(self.properties, &pos);
        self.property_pos = pos;

        const ki = std.math.cast(u32, key_index) orelse return error.IndexOutOfRange;
        const vi = std.math.cast(u32, value_index) orelse return error.IndexOutOfRange;

        // Validate against table sizes before callers dereference indexes.
        if (@as(usize, ki) >= self.key_table_size) return error.IndexOutOfRange;
        if (@as(usize, vi) >= self.value_table_size) return error.IndexOutOfRange;

        return .{
            .key_index = .init(ki),
            .value_index = .init(vi),
        };
    }

    /// Return the next property. Without loaded layer tables (see
    /// `Layer.loadTables`) each call scans the layer's key and value fields.
    pub fn nextProperty(self: *Feature) !?Property {
        const idxs = (try self.nextPropertyIndexes()) orelse return null;
        const ki = idxs.key().value();
        const vi = idxs.value().value();
        if (self.tables) |tables| {
            return .{ .key_data = tables.keys[ki], .value_data = tables.values[vi] };
        }
        const layer_data = self.layer_data.?;
        return .{
            .key_data = try tableEntry(layer_data, self.keys_offset, mvt.Layer.keys, ki),
            .value_data = PropertyValue.init(try tableEntry(layer_data, self.values_offset, mvt.Layer.values, vi)),
        };
    }
};

/// Find entry `index` of the key or value table (`tag`) in `layer_data`,
/// scanning from `offset`, which must not be past the table's first entry.
pub fn tableEntry(layer_data: []const u8, offset: usize, tag: u32, index: u32) ![]const u8 {
    var reader = pbf.Reader{ .data = layer_data, .pos = offset };
    var current: u32 = 0;
    while (try reader.skipToTag(tag, .length_delimited)) |data| : (current += 1) {
        if (current == index) return data;
    }
    return error.IndexOutOfRange;
}
