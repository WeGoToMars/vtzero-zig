const std = @import("std");
const pbf = @import("detail/pbf.zig");
const layer_mod = @import("layer.zig");
const mvt = @import("mvt_schema.zig");

pub const Layer = layer_mod.Layer;

/// Vector tile view and layer iterator.
pub const VectorTile = struct {
    data: []const u8,
    layer_reader: pbf.Reader,

    pub fn init(data: []const u8) VectorTile {
        return .{
            .data = data,
            .layer_reader = pbf.Reader.init(data),
        };
    }

    pub fn empty(self: VectorTile) bool {
        return self.data.len == 0;
    }

    pub fn countLayers(self: VectorTile) !usize {
        var count: usize = 0;
        var reader = pbf.Reader.init(self.data);
        while (try reader.skipToTag(mvt.Tile.layers, .length_delimited)) |_| count += 1;
        return count;
    }

    /// Iterate layers in source order.
    pub fn nextLayer(self: *VectorTile) !?Layer {
        if (try self.layer_reader.skipToTag(mvt.Tile.layers, .length_delimited)) |data| {
            return try Layer.init(data);
        }
        return null;
    }

    pub fn resetLayer(self: *VectorTile) void {
        self.layer_reader = pbf.Reader.init(self.data);
    }

    /// Get layer by zero-based index.
    pub fn getLayer(self: VectorTile, index: usize) !?Layer {
        var current: usize = 0;
        var reader = pbf.Reader.init(self.data);
        while (try reader.skipToTag(mvt.Tile.layers, .length_delimited)) |data| {
            if (current == index) return try Layer.init(data);
            current += 1;
        }
        return null;
    }

    /// Get layer by name (linear scan).
    pub fn getLayerByName(self: VectorTile, name: []const u8) !?Layer {
        var reader = pbf.Reader.init(self.data);
        while (try reader.skipToTag(mvt.Tile.layers, .length_delimited)) |layer_data| {
            // Match C++ vtzero behavior: scan for the name field anywhere in the layer.
            // If a layer is missing a name field, this is a format error (spec 4.1).
            var layer_reader = pbf.Reader.init(layer_data);
            var found_name = false;
            while (try layer_reader.skipToTag(mvt.Layer.name, .length_delimited)) |name_data| {
                found_name = true;
                if (std.mem.eql(u8, name_data, name)) return try Layer.init(layer_data);
                break; // name exists but doesn't match; continue with next layer
            }
            if (!found_name) return error.MissingLayerName;
        }
        return null;
    }
};

/// Fast check: returns true if data starts with a `Tile.layers` field tag (0x1a).
pub fn isVectorTile(data: []const u8) bool {
    return data.len > 0 and data[0] == 0x1a;
}
