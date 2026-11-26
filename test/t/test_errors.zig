//! Every public function returns a subset of `vtzero.Error`, so callers can
//! switch on the documented error sets. The geometry decoders also pass on
//! the errors of the handler's callbacks, so they aren't checked here.

const std = @import("std");
const vtzero = @import("vtzero");

fn errorSetOf(comptime f: anytype) type {
    const ret = @typeInfo(@TypeOf(f)).@"fn".return_type.?;
    return @typeInfo(ret).error_union.error_set;
}

fn expectDocumented(comptime f: anytype) !void {
    @setEvalBranchQuota(100_000);
    const documented = @typeInfo(vtzero.Error).error_set.error_names.?;
    inline for (@typeInfo(errorSetOf(f)).error_set.error_names.?) |name| {
        comptime var found = false;
        inline for (documented) |d| {
            if (comptime std.mem.eql(u8, name, d)) found = true;
        }
        if (!found) {
            std.debug.print("error.{s} is not part of vtzero.Error\n", .{name});
            return error.UndocumentedError;
        }
    }
}

test "decoding functions return documented errors" {
    try expectDocumented(vtzero.VectorTile.countLayers);
    try expectDocumented(vtzero.VectorTile.nextLayer);
    try expectDocumented(vtzero.VectorTile.getLayer);
    try expectDocumented(vtzero.VectorTile.getLayerByName);
    try expectDocumented(vtzero.Layer.init);
    try expectDocumented(vtzero.Layer.key);
    try expectDocumented(vtzero.Layer.value);
    try expectDocumented(vtzero.Layer.loadTables);
    try expectDocumented(vtzero.Layer.nextFeature);
    try expectDocumented(vtzero.Layer.getFeatureById);
    try expectDocumented(vtzero.Feature.init);
    try expectDocumented(vtzero.Feature.nextProperty);
    try expectDocumented(vtzero.Feature.nextPropertyIndexes);
    try expectDocumented(vtzero.PropertyValue.type);
    try expectDocumented(vtzero.PropertyValue.stringValue);
    try expectDocumented(vtzero.PropertyValue.intValue);
    try expectDocumented(vtzero.PropertyValue.doubleValue);
}

test "building functions return documented errors" {
    try expectDocumented(vtzero.TileBuilder.serialize);
    try expectDocumented(vtzero.TileBuilder.serializeBounded);
    try expectDocumented(vtzero.TileBuilder.createLayerFromExisting);
    try expectDocumented(vtzero.LayerBuilder.addFeature);
    try expectDocumented(vtzero.LayerBuilder.addKey);
    try expectDocumented(vtzero.PointFeatureBuilder.addPoint);
    try expectDocumented(vtzero.PointFeatureBuilder.addPointsFromContainer);
    try expectDocumented(vtzero.PointFeatureBuilder.copyProperties);
    try expectDocumented(vtzero.PointFeatureBuilder.commit);
    try expectDocumented(vtzero.LinestringFeatureBuilder.addLinestringFromContainer);
    try expectDocumented(vtzero.PolygonFeatureBuilder.addRingFromContainer);
    try expectDocumented(vtzero.PolygonFeatureBuilder.closeRing);
    try expectDocumented(vtzero.GeometryFeatureBuilder.copyPropertiesMapped);
    try expectDocumented(vtzero.PropertyMapper.map);
    try expectDocumented(vtzero.GeometryFeatureBuilder.setGeometry);
}

test "output helpers return documented errors" {
    try expectDocumented(vtzero.output.indexValueToString);
    try expectDocumented(vtzero.output.indexValuePairToString);
    try expectDocumented(vtzero.output.pointToString);
}
