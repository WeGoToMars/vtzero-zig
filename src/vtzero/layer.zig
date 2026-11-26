const std = @import("std");
const pbf = @import("detail/pbf.zig");
const property_value_mod = @import("property_value.zig");
const feature_mod = @import("feature.zig");
const mvt = @import("mvt_schema.zig");

pub const Feature = feature_mod.Feature;
pub const LayerTables = feature_mod.LayerTables;
pub const PropertyValue = property_value_mod.PropertyValue;

/// View of a layer message, with lazy feature iteration.
pub const Layer = struct {
    data: ?[]const u8 = null,
    version_value: u32 = 1,
    extent_value: u32 = 4096,
    num_features_value: usize = 0,
    name_data: ?[]const u8 = null,
    feature_reader: pbf.Reader = .{ .data = &.{} },
    key_table_size_value: usize = 0,
    value_table_size_value: usize = 0,
    /// Offsets of the first `keys` and `values` fields, where table scans start.
    keys_offset: usize = 0,
    values_offset: usize = 0,
    /// Key and value tables, if loaded with `loadTables`.
    tables: ?*const LayerTables = null,

    /// Parse and validate a layer message.
    pub fn init(data: []const u8) !Layer {
        var result = Layer{
            .data = data,
            .feature_reader = pbf.Reader.init(data),
        };

        var reader = pbf.Reader.init(data);
        var field_start: usize = 0;
        while (try reader.next()) |field| : (field_start = reader.pos) {
            switch (field.tag) {
                mvt.Layer.version => {
                    if (field.wire_type != .varint) return error.InvalidLayerField;
                    result.version_value = std.math.cast(u32, try pbf.fieldVarintValue(field)) orelse return error.IntegerOverflow;
                },
                mvt.Layer.name => {
                    if (field.wire_type != .length_delimited) return error.InvalidLayerField;
                    result.name_data = field.data;
                },
                mvt.Layer.features => {
                    if (field.wire_type != .length_delimited) return error.InvalidLayerField;
                    result.num_features_value += 1;
                },
                mvt.Layer.keys => {
                    if (field.wire_type != .length_delimited) return error.InvalidLayerField;
                    if (result.key_table_size_value == 0) result.keys_offset = field_start;
                    result.key_table_size_value += 1;
                },
                mvt.Layer.values => {
                    if (field.wire_type != .length_delimited) return error.InvalidLayerField;
                    if (result.value_table_size_value == 0) result.values_offset = field_start;
                    result.value_table_size_value += 1;
                },
                mvt.Layer.extent => {
                    if (field.wire_type != .varint) return error.InvalidLayerField;
                    result.extent_value = std.math.cast(u32, try pbf.fieldVarintValue(field)) orelse return error.IntegerOverflow;
                },
                // Like vtzero, reject unknown layer fields.
                else => return error.UnknownLayerField,
            }
        }

        // vtzero supports vector tile layer versions 1 and 2.
        if (result.version_value < 1 or result.version_value > 2) return error.UnknownVectorTileVersion;
        // Spec 4.1 requires a layer name.
        if (result.name_data == null) return error.MissingLayerName;
        return result;
    }

    pub fn valid(self: Layer) bool {
        return self.data != null;
    }

    pub fn name(self: Layer) []const u8 {
        return self.name_data orelse "";
    }

    pub fn version(self: Layer) u32 {
        return self.version_value;
    }

    pub fn extent(self: Layer) u32 {
        return self.extent_value;
    }

    pub fn empty(self: Layer) bool {
        return self.num_features_value == 0;
    }

    pub fn numFeatures(self: Layer) usize {
        return self.num_features_value;
    }

    pub fn keyTableSize(self: Layer) usize {
        return self.key_table_size_value;
    }

    pub fn valueTableSize(self: Layer) usize {
        return self.value_table_size_value;
    }

    /// Materialize the key table into caller-owned memory.
    pub fn collectKeyTable(self: Layer, allocator: std.mem.Allocator) ![][]const u8 {
        const data = self.data orelse return error.InvalidLayer;
        const keys = try allocator.alloc([]const u8, self.key_table_size_value);
        errdefer allocator.free(keys);

        var reader = pbf.Reader{ .data = data, .pos = self.keys_offset };
        for (keys) |*k| k.* = (try reader.skipToTag(mvt.Layer.keys, .length_delimited)).?;
        return keys;
    }

    /// Materialize the value table into caller-owned memory.
    pub fn collectValueTable(self: Layer, allocator: std.mem.Allocator) ![]PropertyValue {
        const data = self.data orelse return error.InvalidLayer;
        const values = try allocator.alloc(PropertyValue, self.value_table_size_value);
        errdefer allocator.free(values);

        var reader = pbf.Reader{ .data = data, .pos = self.values_offset };
        for (values) |*v| v.* = .init((try reader.skipToTag(mvt.Layer.values, .length_delimited)).?);
        return values;
    }

    /// Build the key and value tables. `Feature.nextProperty`,
    /// `copyProperties` and `LayerBuilder.addFeature` need them, and they
    /// make `key` and `value` constant-time.
    ///
    /// Copies of the layer made afterwards, and their features, share the
    /// tables: free them once with `freeTables`, using the same allocator,
    /// after the last use.
    ///
    /// The tables are read-only, so threads can share them. Iteration state
    /// lives in each `Layer` and `Feature` value, so each thread iterates its
    /// own copy.
    pub fn loadTables(self: *Layer, allocator: std.mem.Allocator) !void {
        if (self.tables != null) return;
        // Features hold a pointer to the tables, which keeps them small.
        const tables = try allocator.create(LayerTables);
        errdefer allocator.destroy(tables);
        const keys = try self.collectKeyTable(allocator);
        errdefer allocator.free(keys);
        tables.* = .{ .keys = keys, .values = try self.collectValueTable(allocator) };
        self.tables = tables;
    }

    pub fn freeTables(self: *Layer, allocator: std.mem.Allocator) void {
        const tables = self.tables orelse return;
        allocator.free(tables.keys);
        allocator.free(tables.values);
        allocator.destroy(tables);
        self.tables = null;
    }

    /// Look up a key by table index: constant-time with loaded tables,
    /// otherwise a scan of the layer.
    pub fn key(self: Layer, index: u32) ![]const u8 {
        const data = self.data orelse return error.InvalidLayer;
        if (index >= self.key_table_size_value) return error.IndexOutOfRange;
        if (self.tables) |tables| return tables.keys[index];
        return feature_mod.tableEntry(data, self.keys_offset, mvt.Layer.keys, index);
    }

    /// Look up a value by table index; see `key`.
    pub fn value(self: Layer, index: u32) !PropertyValue {
        const data = self.data orelse return error.InvalidLayer;
        if (index >= self.value_table_size_value) return error.IndexOutOfRange;
        if (self.tables) |tables| return tables.values[index];
        return .init(try feature_mod.tableEntry(data, self.values_offset, mvt.Layer.values, index));
    }

    fn makeFeature(self: *const Layer, data: []const u8, feature_data: []const u8) !Feature {
        return Feature.initInLayer(.{
            .data = data,
            .key_table_size = self.key_table_size_value,
            .value_table_size = self.value_table_size_value,
            .tables = self.tables,
        }, feature_data);
    }

    /// Iterate features in source order.
    pub fn nextFeature(self: *Layer) !?Feature {
        const data = self.data orelse return error.InvalidLayer;
        if (try self.feature_reader.skipToTag(mvt.Layer.features, .length_delimited)) |feature_data| {
            return try self.makeFeature(data, feature_data);
        }
        return null;
    }

    pub fn resetFeature(self: *Layer) void {
        self.feature_reader = pbf.Reader.init(self.data orelse &.{});
    }

    /// Find a feature by id (linear scan). Like vtzero, the first `id` field
    /// of each feature is compared, wherever it is in the feature.
    pub fn getFeatureById(self: *const Layer, id: u64) !?Feature {
        const data = self.data orelse return error.InvalidLayer;
        var reader = pbf.Reader.init(data);
        while (try reader.skipToTag(mvt.Layer.features, .length_delimited)) |feature_data| {
            var feature_reader = pbf.Reader.init(feature_data);
            if (try feature_reader.skipToTag(mvt.Feature.id, .varint)) |_| {
                if (try pbf.decodeVarintAt(feature_data, &feature_reader.pos) == id) {
                    return try self.makeFeature(data, feature_data);
                }
            }
        }
        return null;
    }
};
