# vtzero-zig

[![Tests](https://github.com/WeGoToMars/vtzero-zig/actions/workflows/test.yml/badge.svg)](https://github.com/WeGoToMars/vtzero-zig/actions/workflows/test.yml)
[![Coveralls](https://img.shields.io/coverallsCoverage/github/WeGoToMars/vtzero-zig?branch=main&style=flat&logo=zig&link=https%3A%2F%2Fcoveralls.io%2Fgithub%2FWeGoToMars%2Fvtzero-zig)](https://coveralls.io/github/WeGoToMars/vtzero-zig)

A Zig port of the [mapbox/vtzero](https://github.com/mapbox/vtzero) C++ library for encoding and decoding vector map tiles in MVT format.

Implements the [Mapbox Vector Tile Specification 2.x](https://www.mapbox.com/vector-tiles/specification).

The API mirrors vtzero's, so its documentation mostly applies. The differences are listed [below](#differences-from-vtzero).

## Requirements

- Zig 0.17

## Features

- Everything vtzero 1.2.0 does: reading tiles, layers, features, properties and geometries, and building tiles, including copying from existing tiles
- vtzero's test suite, ported from Catch2, plus regression, robustness and fuzz tests
- Faster than vtzero; see [benchmarks](#performance-benchmarks)

## Using the library

1. Add the package:
```sh
zig fetch --save "git+https://github.com/WeGoToMars/vtzero-zig#main"
```
2. Import the `vtzero` module in `build.zig`:
```zig
pub fn build(b: *std.Build) !void {
    //...
    const vtzero_dep = b.dependency("vtzero", .{
        .target = target,
        .optimize = optimize,
    });
    //...
    exe.root_module.addImport("vtzero", vtzero_dep.module("vtzero"));
}
```

### Reading a tile

```zig
const std = @import("std");
const vtzero = @import("vtzero");

/// Geometry handler: one callback per decoded part. Unused callbacks are left out.
const PointCounter = struct {
    count: usize = 0,

    pub fn points_point(self: *PointCounter, _: vtzero.Point) void {
        self.count += 1;
    }
};

fn readTile(allocator: std.mem.Allocator, data: []const u8) !usize {
    var points: usize = 0;
    var tile = vtzero.VectorTile.init(data);
    while (try tile.nextLayer()) |l| {
        var layer = l;
        // Optional: makes property lookups constant-time.
        try layer.loadTables(allocator);
        defer layer.freeTables(allocator);

        while (try layer.nextFeature()) |f| {
            var feature = f;
            while (try feature.nextProperty()) |property| {
                if (std.mem.eql(u8, property.key(), "name")) {
                    _ = try property.value().stringValue();
                }
            }
            if (feature.geometryType() == .POINT) {
                var counter: PointCounter = .{};
                try vtzero.decodePointGeometry(feature.geometry(), &counter);
                points += counter.count;
            }
        }
    }
    return points;
}
```

### Building a tile

```zig
fn writeTile(allocator: std.mem.Allocator) ![]u8 {
    var tile = vtzero.TileBuilder.init(allocator);
    defer tile.deinit();
    var layer = try tile.createLayer("places", 2, 4096);

    var feature = vtzero.PointFeatureBuilder.init(&layer);
    defer feature.deinit();
    try feature.setId(1);
    try feature.addPoint(.{ .x = 10, .y = 20 });
    try feature.addProperty("name", "Somewhere");
    try feature.addProperty("population", 1200);
    try feature.commit();

    return tile.serialize(allocator);
}
```

`TileBuilder.serializeAppend` appends to an existing `std.ArrayList(u8)` and `TileBuilder.serializeBounded` writes into a fixed buffer.

## Differences from vtzero

- **Errors.** Exceptions are Zig errors, grouped like vtzero's in `vtzero.FormatError`, `GeometryError`, `TypeError`, `VersionError` and `OutOfRangeError`. `vtzero.UsageError` covers misuse that vtzero only asserts against, such as using a feature builder after `commit`. Every public function returns a subset of `vtzero.Error`.
- **Key and value tables.** vtzero builds a layer's key and value tables lazily. Here `Layer.loadTables` builds them, making `Layer.key`, `Layer.value` and property lookups constant-time, and `Layer.freeTables` frees them. Without tables every lookup scans the layer, which is quadratic when reading all properties.
- **Memory.** The builders take an allocator once, in `TileBuilder.init`, and free everything in `deinit`. Feature builders need `deinit` too (it rolls back an uncommitted feature, like the C++ destructor). Layers added with `addExistingLayer` and geometries passed to `GeometryFeatureBuilder.setGeometry` are borrowed until the tile is serialized or the feature committed.
- **Property values.** `addProperty` takes strings, bools, integers, floats, `vtzero.PropertyValue`, `vtzero.EncodedPropertyValue` or a `vtzero.IndexValue`. Unsupported types are compile errors. As in C++, an integer literal becomes an `int_value` (a `uint_value` if it only fits that), and `f32` and `f64` become `float_value` and `double_value`.

## Testing

The tests use the test data and [mvt-fixtures](https://github.com/mapbox/mvt-fixtures) of the C++ library, checked out in `vtzero/`:

```sh
git clone https://github.com/mapbox/vtzero.git vtzero
git -C vtzero checkout d4e8e099a32c37dfb54c04539ce73851bbe35917
git -C vtzero submodule update --init --recursive
```

Then:

```sh
zig build test                        # unit, regression and robustness tests
zig build test -Doptimize=ReleaseSafe # the same with optimizations
zig build fuzz                        # run the fuzz target on its corpus
zig build fuzz --fuzz                 # fuzz it
zig build coverage                    # tests under kcov (Linux)
```

## Performance benchmarks

`zig build bench` compares this library with vtzero; the code is in [benchmark](/benchmark/). The C++ side also needs [protozero](https://github.com/mapbox/protozero) in `vtzero/third_party/protozero`:

```sh
git clone --depth 1 --branch v1.8.1 https://github.com/mapbox/protozero.git vtzero/third_party/protozero
```

It times parsing and decoding the real-world tilesets of [mvt-fixtures](https://github.com/mapbox/mvt-fixtures).

Speedup over vtzero (median time on an Apple M5 Pro):

| Folder            | Benchmark    | Speedup |
|:------------------|:-------------|:--------|
| bangkok           | parse-only   | 1.636x  |
| chicago           | parse-only   | 1.630x  |
| nepal             | parse-only   | 1.835x  |
| norway            | parse-only   | 1.781x  |
| osm-qa-astana     | parse-only   | 1.313x  |
| osm-qa-montevideo | parse-only   | 1.430x  |
| sanfrancisco      | parse-only   | 1.714x  |
| uruguay           | parse-only   | 1.752x  |
| bangkok           | parse+decode | 1.657x  |
| chicago           | parse+decode | 1.778x  |
| nepal             | parse+decode | 1.774x  |
| norway            | parse+decode | 1.802x  |
| osm-qa-astana     | parse+decode | 1.768x  |
| osm-qa-montevideo | parse+decode | 1.647x  |
| sanfrancisco      | parse+decode | 1.881x  |
| uruguay           | parse+decode | 2.106x  |
