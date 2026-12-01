//! Regression tests.

const std = @import("std");
const vtzero = @import("vtzero");
const pbf = vtzero.detail.pbf;
const testlib = @import("../include/test.zig");

const Point = vtzero.Point;

fn firstLayer(data: []const u8) !vtzero.Layer {
    var tile = vtzero.VectorTile.init(data);
    return (try tile.nextLayer()).?;
}

// --- Decoding untrusted data ---

test "field key above 32 bits is truncated, not a crash" {
    // Key varint fa ff ff ff ff 01 does not fit u32. Like protozero, only
    // its low 32 bits are used: tag 2^29 - 1, length-delimited, which is
    // an unknown field and skipped.
    const data = [_]u8{ 0xfa, 0xff, 0xff, 0xff, 0xff, 0x01, 0x00 };
    var vt = vtzero.VectorTile.init(&data);
    try std.testing.expectEqual(@as(usize, 0), try vt.countLayers());
    try std.testing.expectError(error.MissingGeometryField, vtzero.Feature.init(&.{}, 0, 0, &data));

    // Tag 0 is still invalid, also when it comes from truncation.
    const tag_zero = [_]u8{ 0x82, 0x80, 0x80, 0x80, 0x10, 0x00 };
    try std.testing.expectError(error.InvalidTag, vtzero.Feature.init(&.{}, 0, 0, &tag_zero));
}

test "length prefix near 2^64 is an error, not an overflow" {
    // Field 3, length-delimited, length 2^64 - 1.
    const data = [_]u8{ 0x1a, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01 };
    var vt = vtzero.VectorTile.init(&data);
    try std.testing.expectError(error.UnexpectedEof, vt.countLayers());
    try std.testing.expectError(error.UnexpectedEof, vtzero.Layer.init(&data));
    try std.testing.expectError(error.UnexpectedEof, vtzero.Feature.init(&.{}, 0, 0, &data));

    // The same length on an unknown field, which is skipped rather than read.
    const unknown = [_]u8{ 0x2a, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01 };
    try std.testing.expectError(error.UnexpectedEof, vtzero.Feature.init(&.{}, 0, 0, &unknown));
}

fn zigzag(v: i64) u32 {
    return pbf.encodeZigZag32(@truncate(v));
}

test "signed area of a huge ring does not overflow" {
    const M: i32 = std.math.maxInt(i32);
    // Ring (M,-M) -> (M,M) -> (-M,M) -> close. Twice its area is 4 * M^2,
    // which is larger than maxInt(i64).
    const ints = [_]u32{
        vtzero.commandMoveTo(1),  zigzag(M), zigzag(-M),
        vtzero.commandLineTo(2),  zigzag(0), zigzag(2 * @as(i64, M)),
        zigzag(-2 * @as(i64, M)), zigzag(0), vtzero.commandClosePath(),
    };
    var buf: [128]u8 = undefined;
    const geometry = vtzero.Geometry{ .data = testlib.packInts(&buf, &ints), .geom_type = .POLYGON };

    const RingTypeHandler = struct {
        ring_type: ?vtzero.RingType = null,
        pub fn ring_end(self: *@This(), ring_type: vtzero.RingType) void {
            self.ring_type = ring_type;
        }
    };
    var by_type = RingTypeHandler{};
    try vtzero.decodePolygonGeometry(geometry, &by_type);
    try std.testing.expectEqual(vtzero.RingType.outer, by_type.ring_type.?);

    var by_area = testlib.AreaPolygonHandler{};
    defer by_area.deinit(std.testing.allocator);
    try vtzero.decodePolygonGeometry(geometry, &by_area);
    try std.testing.expectEqual(2 * @as(i64, M) * M, by_area.areas.items[0]);
}

test "negative int_value decodes" {
    for ([_]i64{ -1, -42, std.math.minInt(i64), std.math.maxInt(i64) }) |n| {
        var epv = try vtzero.EncodedPropertyValue.fromInt(std.testing.allocator, n);
        defer epv.deinit();
        try std.testing.expectEqual(n, try vtzero.PropertyValue.init(epv.data()).intValue());
    }
}

test "value with an extension field decodes" {
    // Value { string_value: "x", field 8 (extension range): varint 1 }
    const value = [_]u8{ 0x0a, 0x01, 'x', 0x40, 0x01 };
    const pv = vtzero.PropertyValue.init(&value);
    try std.testing.expectEqualStrings("x", try pv.stringValue());
    try std.testing.expectError(error.WrongPropertyValueType, pv.intValue());
}

test "known feature field with an unexpected wire type is skipped" {
    // id (tag 1) as length-delimited, then geometry MoveTo(1) 0 0.
    const data = [_]u8{ 0x0a, 0x01, 0x07, 0x22, 0x03, 0x09, 0x00, 0x00 };
    const feature = try vtzero.Feature.init(&.{}, 0, 0, &data);
    try std.testing.expect(!feature.hasId());
}

test "empty geometry field is treated as missing" {
    const data = [_]u8{ 0x22, 0x00 };
    try std.testing.expectError(error.MissingGeometryField, vtzero.Feature.init(&.{}, 0, 0, &data));
}

test "getFeatureById finds an id stored after the geometry" {
    // Feature: geometry MoveTo(1) 2 2, then id 7, then type POINT.
    const feature = [_]u8{ 0x22, 0x03, 0x09, 0x02, 0x02, 0x08, 0x07, 0x18, 0x01 };
    const layer_data = [_]u8{ 0x78, 0x02, 0x0a, 0x01, 'l', 0x12, feature.len } ++ feature;
    const layer = try vtzero.Layer.init(&layer_data);
    const found = (try layer.getFeatureById(7)).?;
    try std.testing.expectEqual(@as(u64, 7), found.id());
    try std.testing.expect((try layer.getFeatureById(8)) == null);
}

// --- Reading properties ---

/// One layer of `n` point features, each with properties "name" (unique),
/// "kind" (one of 4), and "rank" (an int).
fn buildPropertyTile(allocator: std.mem.Allocator, n: usize) ![]u8 {
    var tile = vtzero.TileBuilder.init(allocator);
    defer tile.deinit();
    var layer = try tile.createLayer("points", 2, 4096);
    var name_buf: [32]u8 = undefined;
    for (0..n) |i| {
        var fb = vtzero.PointFeatureBuilder.init(&layer);
        defer fb.deinit();
        try fb.setId(i);
        try fb.addPoint(.{ .x = @intCast(i), .y = 1 });
        try fb.addProperty("name", try std.fmt.bufPrint(&name_buf, "feature {d}", .{i}));
        try fb.addProperty("kind", ([_][]const u8{ "a", "b", "c", "d" })[i % 4]);
        try fb.addProperty("rank", @as(i64, @intCast(i)) - 100);
        try fb.commit();
    }
    return tile.serialize(allocator);
}

test "loaded tables give the same properties as scanning" {
    const allocator = std.testing.allocator;
    const data = try buildPropertyTile(allocator, 50);
    defer allocator.free(data);
    const tile = vtzero.VectorTile.init(data);

    var scanned = (try tile.getLayerByName("points")).?;
    var loaded = scanned;
    try loaded.loadTables(allocator);
    defer loaded.freeTables(allocator);
    try loaded.loadTables(allocator); // a second call is a no-op

    while (try scanned.nextFeature()) |f1| {
        var a = f1;
        var b = (try loaded.nextFeature()).?;
        try std.testing.expect(b.tables != null);
        try std.testing.expectError(error.TablesNotLoaded, a.nextProperty());
        while (try a.nextPropertyIndexes()) |idxs| {
            const pb = (try b.nextProperty()).?;
            try std.testing.expectEqualStrings(try scanned.key(idxs.key().value()), pb.key());
            try std.testing.expectEqualStrings((try scanned.value(idxs.value().value())).data.?, pb.value().data.?);
        }
        try std.testing.expect((try b.nextProperty()) == null);
    }
    try std.testing.expect((try loaded.nextFeature()) == null);

    for (0..loaded.keyTableSize()) |i| {
        try std.testing.expectEqualStrings(try scanned.key(@intCast(i)), try loaded.key(@intCast(i)));
    }
    try std.testing.expectError(error.IndexOutOfRange, loaded.key(@intCast(loaded.keyTableSize())));
    try std.testing.expectError(error.IndexOutOfRange, loaded.value(@intCast(loaded.valueTableSize())));
    try std.testing.expectEqual(@as(i64, -100), try (try loaded.value(2)).intValue());

    const by_id = (try loaded.getFeatureById(3)).?;
    try std.testing.expect(by_id.tables != null);
}

test "reading or copying properties without loaded tables is an error" {
    const allocator = std.testing.allocator;
    const src = try buildPropertyTile(allocator, 3);
    defer allocator.free(src);
    var layer = (try vtzero.VectorTile.init(src).getLayerByName("points")).?;
    var feature = (try layer.nextFeature()).?;
    try std.testing.expectError(error.TablesNotLoaded, feature.nextProperty());

    var dst = vtzero.TileBuilder.init(allocator);
    defer dst.deinit();
    var lb = try dst.createLayerFromExisting(layer);
    try std.testing.expectError(error.TablesNotLoaded, lb.addFeature(feature));
    {
        var fb = vtzero.PointFeatureBuilder.init(&lb);
        defer fb.deinit();
        try fb.addPoint(.{ .x = 1, .y = 1 });
        try std.testing.expectError(error.TablesNotLoaded, fb.copyProperties(feature));
    }

    // The allocation-free path still works.
    try std.testing.expectEqualStrings("name", try layer.key((try feature.nextPropertyIndexes()).?.key().value()));

    // Failed copies leave the layer empty, so serialization omits it.
    const out = try dst.serialize(allocator);
    defer allocator.free(out);
    try std.testing.expectEqual(@as(usize, 0), try vtzero.VectorTile.init(out).countLayers());
}

// --- Copying features ---

fn expectSameFeatures(allocator: std.mem.Allocator, expected: vtzero.Layer, actual: vtzero.Layer) !void {
    // Copies of a layer share its tables: only free the ones loaded here.
    var e = expected;
    var a = actual;
    const e_owns = e.tables == null;
    try e.loadTables(allocator);
    defer if (e_owns) e.freeTables(allocator);
    try a.loadTables(allocator);
    defer a.freeTables(allocator);
    while (try e.nextFeature()) |fe0| {
        var fe = fe0;
        var fa = (try a.nextFeature()).?;
        try std.testing.expectEqual(fe.id(), fa.id());
        try std.testing.expectEqualStrings(fe.geometry().data, fa.geometry().data);
        try std.testing.expectEqual(fe.numProperties(), fa.numProperties());
        while (try fe.nextProperty()) |pe| {
            const pa = (try fa.nextProperty()).?;
            try std.testing.expectEqualStrings(pe.key(), pa.key());
            try std.testing.expectEqualStrings(pe.value().data.?, pa.value().data.?);
        }
    }
    try std.testing.expect((try a.nextFeature()) == null);
}

test "addFeature into a new layer copies properties by content" {
    const allocator = std.testing.allocator;
    const src = try buildPropertyTile(allocator, 30);
    defer allocator.free(src);
    var src_layer = (try vtzero.VectorTile.init(src).getLayerByName("points")).?;
    try src_layer.loadTables(allocator);
    defer src_layer.freeTables(allocator);

    var dst = vtzero.TileBuilder.init(allocator);
    defer dst.deinit();
    var lb = try dst.createLayer("copy", 2, 4096);
    // Add an unrelated key and value first so indexes can't line up by accident.
    _ = try lb.addKey("unrelated");
    var it = src_layer;
    while (try it.nextFeature()) |f| try lb.addFeature(f);

    const out = try dst.serialize(allocator);
    defer allocator.free(out);
    try expectSameFeatures(allocator, src_layer, (try vtzero.VectorTile.init(out).getLayerByName("copy")).?);
}

test "addFeature copies properties the caller already iterated" {
    const allocator = std.testing.allocator;
    const src = try buildPropertyTile(allocator, 5);
    defer allocator.free(src);
    var src_layer = (try vtzero.VectorTile.init(src).getLayerByName("points")).?;
    try src_layer.loadTables(allocator);
    defer src_layer.freeTables(allocator);

    var dst = vtzero.TileBuilder.init(allocator);
    defer dst.deinit();
    var lb = try dst.createLayerFromExisting(src_layer);
    var it = src_layer;
    while (try it.nextFeature()) |f0| {
        var f = f0;
        while (try f.nextProperty()) |_| {}
        try lb.addFeature(f);
    }

    const out = try dst.serialize(allocator);
    defer allocator.free(out);
    try expectSameFeatures(allocator, src_layer, (try vtzero.VectorTile.init(out).getLayerByName("points")).?);
}

test "createLayerFromExisting copies only the keys and values that are used" {
    const allocator = std.testing.allocator;
    const src = try buildPropertyTile(allocator, 30);
    defer allocator.free(src);
    var src_layer = (try vtzero.VectorTile.init(src).getLayerByName("points")).?;
    try src_layer.loadTables(allocator);
    defer src_layer.freeTables(allocator);

    var dst = vtzero.TileBuilder.init(allocator);
    defer dst.deinit();
    var lb = try dst.createLayerFromExisting(src_layer);
    try lb.addFeature((try src_layer.getFeatureById(0)).?);

    const out = try dst.serialize(allocator);
    defer allocator.free(out);
    const layer = (try firstLayer(out));
    try std.testing.expectEqual(@as(usize, 3), layer.keyTableSize());
    try std.testing.expectEqual(@as(usize, 3), layer.valueTableSize());
}

test "every feature builder can copy id and properties" {
    const allocator = std.testing.allocator;
    const src = try buildPropertyTile(allocator, 3);
    defer allocator.free(src);
    var src_layer = (try vtzero.VectorTile.init(src).getLayerByName("points")).?;
    try src_layer.loadTables(allocator);
    defer src_layer.freeTables(allocator);
    const feature = (try src_layer.nextFeature()).?;

    var dst = vtzero.TileBuilder.init(allocator);
    defer dst.deinit();
    var lb = try dst.createLayer("l", 2, 4096);
    var mapper = try vtzero.PropertyMapper.init(allocator, src_layer, &lb);
    defer mapper.deinit();

    {
        var fb = vtzero.LinestringFeatureBuilder.init(&lb);
        defer fb.deinit();
        try fb.copyId(feature);
        try fb.addLinestringFromContainer(&.{ .{ .x = 1, .y = 1 }, .{ .x = 2, .y = 2 } });
        try fb.copyProperties(feature);
        try fb.commit();
    }
    {
        var fb = vtzero.PolygonFeatureBuilder.init(&lb);
        defer fb.deinit();
        try fb.copyId(feature);
        try fb.addRingFromContainer(&.{ .{ .x = 0, .y = 0 }, .{ .x = 4, .y = 0 }, .{ .x = 4, .y = 4 }, .{ .x = 0, .y = 0 } });
        try fb.copyPropertiesMapped(feature, &mapper);
        try fb.commit();
    }

    const out = try dst.serialize(allocator);
    defer allocator.free(out);
    var layer = (try firstLayer(out));
    try layer.loadTables(allocator);
    defer layer.freeTables(allocator);
    while (try layer.nextFeature()) |f0| {
        var f = f0;
        try std.testing.expectEqual(feature.id(), f.id());
        try std.testing.expectEqual(@as(usize, 3), f.numProperties());
        const p = (try f.nextProperty()).?;
        try std.testing.expectEqualStrings("name", p.key());
        try std.testing.expectEqualStrings("feature 0", try p.value().stringValue());
    }
}

test "a copy of properties that fails can be retried" {
    const allocator = std.testing.allocator;
    const src = try buildPropertyTile(allocator, 3);
    defer allocator.free(src);
    var src_layer = (try vtzero.VectorTile.init(src).getLayerByName("points")).?;
    try src_layer.loadTables(allocator);
    defer src_layer.freeTables(allocator);
    const feature = (try src_layer.nextFeature()).?;

    for ([_]bool{ false, true }) |mapped| {
        // Fail each allocation the copy makes in turn, then retry.
        var fail_after: usize = 0;
        while (true) : (fail_after += 1) {
            var failing = std.testing.FailingAllocator.init(allocator, .{});
            var dst = vtzero.TileBuilder.init(failing.allocator());
            defer dst.deinit();
            var lb = try dst.createLayer("l", 2, 4096);
            var mapper = try vtzero.PropertyMapper.init(allocator, src_layer, &lb);
            defer mapper.deinit();
            var fb = vtzero.PointFeatureBuilder.init(&lb);
            defer fb.deinit();
            try fb.addPoint(.{ .x = 1, .y = 1 });

            failing.fail_index = failing.alloc_index + fail_after;
            const first = if (mapped) fb.copyPropertiesMapped(feature, &mapper) else fb.copyProperties(feature);
            failing.fail_index = std.math.maxInt(usize);
            if (first) |_| {} else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                if (mapped) try fb.copyPropertiesMapped(feature, &mapper) else try fb.copyProperties(feature);
            }
            try fb.commit();

            const out = try dst.serialize(allocator);
            defer allocator.free(out);
            var layer = (try firstLayer(out));
            try std.testing.expectEqual(feature.numProperties(), (try layer.nextFeature()).?.numProperties());
            if (!failing.has_induced_failure) break;
        }
        try std.testing.expect(fail_after > 0);
    }
}

test "GeometryFeatureBuilder rejects an empty geometry" {
    const allocator = std.testing.allocator;
    var tile = vtzero.TileBuilder.init(allocator);
    defer tile.deinit();
    var lb = try tile.createLayer("l", 2, 4096);
    var fb = vtzero.GeometryFeatureBuilder.init(&lb);
    defer fb.deinit();
    try std.testing.expectError(error.EmptyGeometry, fb.setGeometry(.{ .data = &.{}, .geom_type = .POINT }));
    try std.testing.expectError(error.GeometryNotSet, fb.commit());
}

test "PropertyMapper rejects an index outside its layer" {
    const allocator = std.testing.allocator;
    const src = try buildPropertyTile(allocator, 1);
    defer allocator.free(src);
    const src_layer = (try vtzero.VectorTile.init(src).getLayerByName("points")).?;

    var dst = vtzero.TileBuilder.init(allocator);
    defer dst.deinit();
    var lb = try dst.createLayer("l", 2, 4096);
    var mapper = try vtzero.PropertyMapper.init(allocator, src_layer, &lb);
    defer mapper.deinit();
    try std.testing.expectError(error.IndexOutOfRange, mapper.mapKey(.init(99)));
    try std.testing.expectError(error.IndexOutOfRange, mapper.mapValue(.init(99)));
}

// --- Building ---

test "point builder rejects a second addPoint or addPoints" {
    const allocator = std.testing.allocator;
    var tile = vtzero.TileBuilder.init(allocator);
    defer tile.deinit();
    var lb = try tile.createLayer("p", 2, 4096);

    var fb = vtzero.PointFeatureBuilder.init(&lb);
    defer fb.deinit();
    try fb.addPoints(1);
    try fb.setPoint(.{ .x = 1, .y = 1 });
    try std.testing.expectError(error.InvalidBuilderState, fb.addPoint(.{ .x = 5, .y = 5 }));
    try std.testing.expectError(error.InvalidBuilderState, fb.addPoints(1));

    var fb2 = vtzero.PointFeatureBuilder.init(&lb);
    defer fb2.deinit();
    try fb2.addPoint(.{ .x = 1, .y = 1 });
    try std.testing.expectError(error.InvalidBuilderState, fb2.addPoint(.{ .x = 5, .y = 5 }));
}

test "coordinate deltas outside the MVT parameter range are rejected" {
    const allocator = std.testing.allocator;
    const max = std.math.maxInt(i32);

    var tile = vtzero.TileBuilder.init(allocator);
    defer tile.deinit();
    var lb = try tile.createLayer("l", 2, 4096);
    {
        var fb = vtzero.LinestringFeatureBuilder.init(&lb);
        defer fb.deinit();
        try fb.addLinestring(3);
        try fb.setPoint(.{ .x = max - 1, .y = -max });
        try fb.setPoint(.{ .x = -1, .y = -1 });
        // -1 to maxInt is 2^31, which a wrapping encoder would write as
        // -2^31 and other decoders would read as a different point.
        try std.testing.expectError(error.CoordinateDeltaTooLarge, fb.setPoint(.{ .x = max, .y = 0 }));
        try std.testing.expectError(error.CoordinateDeltaTooLarge, fb.setPoint(.{ .x = 0, .y = max }));
        // Rejected points did not move the cursor or consume a point slot.
        try fb.setPoint(.{ .x = 0, .y = 0 });
        try fb.commit();
    }
    {
        var fb = vtzero.PointFeatureBuilder.init(&lb);
        defer fb.deinit();
        try fb.addPoints(2);
        try fb.setPoint(.{ .x = max, .y = 0 });
        try std.testing.expectError(error.CoordinateDeltaTooLarge, fb.setPoint(.{ .x = -2, .y = 0 }));
        try std.testing.expectError(error.CoordinateDeltaTooLarge, fb.setPoint(.{ .x = -1, .y = 0 }));
        try fb.setPoint(.{ .x = 0, .y = 0 });
        try fb.commit();
    }
    const out = try tile.serialize(allocator);
    defer allocator.free(out);

    const Collect = struct {
        points: [3]Point = undefined,
        n: usize = 0,
        pub fn linestring_point(self: *@This(), p: Point) void {
            self.points[self.n] = p;
            self.n += 1;
        }
    };
    var layer = (try firstLayer(out));
    var c = Collect{};
    try vtzero.decodeLinestringGeometry((try layer.nextFeature()).?.geometry(), &c);
    try std.testing.expectEqualSlices(Point, &.{ .{ .x = max - 1, .y = -max }, .{ .x = -1, .y = -1 }, .{ .x = 0, .y = 0 } }, &c.points);
}

test "a rejected point does not consume a geometry slot" {
    const allocator = std.testing.allocator;
    var tile = vtzero.TileBuilder.init(allocator);
    defer tile.deinit();
    var lb = try tile.createLayer("l", 2, 4096);

    var line = vtzero.LinestringFeatureBuilder.init(&lb);
    defer line.deinit();
    try line.addLinestring(2);
    try line.setPoint(.{ .x = 1, .y = 1 });
    try std.testing.expectError(error.ZeroLengthSegment, line.setPoint(.{ .x = 1, .y = 1 }));
    try line.setPoint(.{ .x = 2, .y = 2 });
    try line.commit();

    var poly = vtzero.PolygonFeatureBuilder.init(&lb);
    defer poly.deinit();
    try poly.addRing(4);
    try poly.setPoint(.{ .x = 0, .y = 0 });
    try poly.setPoint(.{ .x = 4, .y = 0 });
    try poly.setPoint(.{ .x = 4, .y = 4 });
    try std.testing.expectError(error.UnclosedRing, poly.setPoint(.{ .x = 9, .y = 9 }));
    try poly.setPoint(.{ .x = 0, .y = 0 });
    try poly.commit();

    const out = try tile.serialize(allocator);
    defer allocator.free(out);
    var layer = (try firstLayer(out));
    var lh = testlib.DummyLineHandler{};
    try std.testing.expectEqual(@as(i32, 10201), try vtzero.decodeLinestringGeometry((try layer.nextFeature()).?.geometry(), &lh));
    var ph = testlib.DummyPolygonHandler{};
    try std.testing.expectEqual(@as(i32, 10401), try vtzero.decodePolygonGeometry((try layer.nextFeature()).?.geometry(), &ph));
}

test "literal and other property value types" {
    const allocator = std.testing.allocator;
    var tile = vtzero.TileBuilder.init(allocator);
    defer tile.deinit();
    var lb = try tile.createLayer("p", 2, 4096);
    {
        var fb = vtzero.PointFeatureBuilder.init(&lb);
        defer fb.deinit();
        try fb.addPoint(.{ .x = 1, .y = 1 });
        try fb.addProperty("int", 42);
        try fb.addProperty("neg", -7);
        try fb.addProperty("big", std.math.maxInt(u64));
        try fb.addProperty("double", 1.5);
        try fb.addProperty("float", @as(f32, 2.5));
        try fb.addProperty("u8", @as(u8, 200));
        try fb.addProperty("bool", true);
        try fb.addProperty("str", @as([]const u8, "s"));
        try fb.commit();
    }
    const out = try tile.serialize(allocator);
    defer allocator.free(out);
    var layer = (try firstLayer(out));
    try layer.loadTables(allocator);
    defer layer.freeTables(allocator);
    var f = (try layer.nextFeature()).?;
    try std.testing.expectEqual(@as(i64, 42), try (try f.nextProperty()).?.value().intValue());
    try std.testing.expectEqual(@as(i64, -7), try (try f.nextProperty()).?.value().intValue());
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), try (try f.nextProperty()).?.value().uintValue());
    try std.testing.expectEqual(@as(f64, 1.5), try (try f.nextProperty()).?.value().doubleValue());
    try std.testing.expectEqual(@as(f32, 2.5), try (try f.nextProperty()).?.value().floatValue());
    try std.testing.expectEqual(@as(u64, 200), try (try f.nextProperty()).?.value().uintValue());
    try std.testing.expectEqual(true, try (try f.nextProperty()).?.value().boolValue());
    try std.testing.expectEqualStrings("s", try (try f.nextProperty()).?.value().stringValue());
}

test "invalid or unknown indexes are rejected" {
    const allocator = std.testing.allocator;
    var tile = vtzero.TileBuilder.init(allocator);
    defer tile.deinit();
    var lb = try tile.createLayer("p", 2, 4096);
    const k = try lb.addKey("k");

    var fb = vtzero.PointFeatureBuilder.init(&lb);
    defer fb.deinit();
    try fb.addPoint(.{ .x = 1, .y = 1 });
    try std.testing.expectError(error.InvalidIndexValue, fb.addProperty(vtzero.IndexValue{}, "v"));
    try std.testing.expectError(error.IndexOutOfRange, fb.addProperty(vtzero.IndexValue.init(5), "v"));
    try std.testing.expectError(error.IndexOutOfRange, fb.addProperty(k, vtzero.IndexValue.init(0)));
    try std.testing.expectError(error.IndexOutOfRange, fb.addPropertyIndexes(.{ .key_index = k, .value_index = .init(3) }));
    try fb.addProperty(k, "v");
    try fb.commit();
}

test "duplicate detection works past the hash index threshold" {
    const allocator = std.testing.allocator;
    var tile = vtzero.TileBuilder.init(allocator);
    defer tile.deinit();
    var lb = try tile.createLayer("p", 2, 4096);

    var buf: [16]u8 = undefined;
    for (0..2) |_| {
        for (0..200) |i| {
            const idx = try lb.addKey(try std.fmt.bufPrint(&buf, "key{d}", .{i}));
            try std.testing.expectEqual(@as(u32, @intCast(i)), idx.value());
        }
    }
    try std.testing.expectEqual(@as(u32, 200), lb.layer.numKeys());

    // An entry added without the check, after the index exists, is still
    // found by later lookups, which return the first copy.
    const dup = try lb.addKeyWithoutDupCheck("key7");
    try std.testing.expectEqual(@as(u32, 200), dup.value());
    try std.testing.expectEqual(@as(u32, 7), (try lb.addKey("key7")).value());
    const fresh = try lb.addKeyWithoutDupCheck("fresh");
    try std.testing.expectEqual(fresh.value(), (try lb.addKey("fresh")).value());
}

test "serializeBounded reports a buffer that is too small" {
    const allocator = std.testing.allocator;
    const data = try buildPropertyTile(allocator, 3);
    defer allocator.free(data);

    var tile = vtzero.TileBuilder.init(allocator);
    defer tile.deinit();
    try tile.addExistingLayerData((try firstLayer(data)).data.?);
    var buf: [256]u8 = undefined;
    const n = try tile.serializeBounded(&buf);
    try std.testing.expectEqualStrings(data, buf[0..n]);
    try std.testing.expectError(error.BufferTooSmall, tile.serializeBounded(buf[0 .. n - 1]));
}

test "generic value indexes for uint, float, and double" {
    const allocator = std.testing.allocator;
    var tile = vtzero.TileBuilder.init(allocator);
    defer tile.deinit();
    var lb = try tile.createLayer("p", 2, 4096);

    var uints = vtzero.index.ValueIndexUInt.init(allocator, &lb);
    defer uints.deinit();
    var floats = vtzero.index.ValueIndexFloat.init(allocator, &lb);
    defer floats.deinit();
    var doubles = vtzero.index.ValueIndexDouble.init(allocator, &lb);
    defer doubles.deinit();

    const a = try uints.get(std.math.maxInt(u64));
    const b = try floats.get(1.5);
    const c = try doubles.get(1.5);
    try std.testing.expectEqual(a, try uints.get(std.math.maxInt(u64)));
    try std.testing.expectEqual(b, try floats.get(1.5));
    try std.testing.expectEqual(c, try doubles.get(1.5));
    try std.testing.expect(b.value() != c.value());
    try std.testing.expectEqual(@as(u32, 3), lb.layer.numValues());
}

// --- Fast paths ---

test "PropertyValue.type reads only the key; getters validate the value" {
    // string_value (tag 1, length-delimited) whose length runs past the end.
    const truncated = vtzero.PropertyValue.init(&.{ 0x0a, 0x05, 'a' });
    try std.testing.expectEqual(vtzero.PropertyValueType.string_value, try truncated.type());
    try std.testing.expectError(error.UnexpectedEof, truncated.stringValue());
    // Wire type 3 (start group) is not supported.
    try std.testing.expectError(error.UnsupportedWireType, vtzero.PropertyValue.init(&.{0x0b}).type());
    try std.testing.expectError(error.MissingTagValue, vtzero.PropertyValue.init(&.{}).type());
}

test "property count is right for any tags length" {
    // Tags of one-byte and two-byte varints, at lengths around the
    // eight-byte steps of the word-at-a-time count.
    var tags: [40]u8 = undefined;
    for (0..tags.len) |len| {
        var expected: usize = 0;
        var n: usize = 0;
        while (n < len) {
            if (n + 2 <= len and n % 3 == 0) {
                tags[n] = 0x81;
                tags[n + 1] = 0x01;
                n += 2;
            } else {
                tags[n] = 0x00;
                n += 1;
            }
            expected += 1;
        }
        if (expected % 2 != 0) continue;
        var feature_data: [64]u8 = undefined;
        feature_data[0] = 0x12; // tags, length-delimited
        feature_data[1] = @intCast(len);
        @memcpy(feature_data[2..][0..len], tags[0..len]);
        @memcpy(feature_data[2 + len ..][0..4], &[_]u8{ 0x22, 0x02, 0x09, 0x00 }); // geometry
        // Table sizes large enough for the indexes used above.
        const feature = try vtzero.Feature.init(&.{}, 200, 200, feature_data[0 .. len + 6]);
        try std.testing.expectEqual(expected / 2, feature.numProperties());
    }
}
