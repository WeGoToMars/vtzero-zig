# vtzero-zig

[![Tests](https://github.com/WeGoToMars/vtzero-zig/actions/workflows/test.yml/badge.svg)](https://github.com/WeGoToMars/vtzero-zig/actions/workflows/test.yml)
[![Coveralls](https://img.shields.io/coverallsCoverage/github/WeGoToMars/vtzero-zig?branch=main&style=flat&logo=zig&link=https%3A%2F%2Fcoveralls.io%2Fgithub%2FWeGoToMars%2Fvtzero-zig)](https://coveralls.io/github/WeGoToMars/vtzero-zig)

A Zig port of the [mapbox/vtzero](https://github.com/mapbox/vtzero) C++ library for encoding and decoding vector map tiles in MVT format.

Implements the [Mapbox Vector Tile Specification 2.x](https://www.mapbox.com/vector-tiles/specification).

The API mirrors vtzero's, so its documentation mostly applies. The differences are listed [below](#differences-from-vtzero).

## Requirements

- Zig 0.17.0 or later in the 0.17 series. CI tests 0.17.0 and 0.17.1.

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
        // Reading properties needs the layer's tables.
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

- **Errors.** Exceptions are Zig errors, grouped like vtzero's in `vtzero.FormatError`, `GeometryError`, `TypeError`, `VersionError` and `OutOfRangeError`. `vtzero.UsageError` covers misuse that vtzero only asserts against, such as using a feature builder after `commit`. Every public function returns a subset of `vtzero.Error`; the geometry decoders also pass on your handler's errors.
- **Key and value tables.** vtzero builds a layer's key and value tables on the first property lookup. Here you call `Layer.loadTables` before reading properties and `Layer.freeTables` when done. Without tables, `Feature.nextProperty`, `copyProperties` and `LayerBuilder.addFeature` return `error.TablesNotLoaded`: scanning the layer for every property is quadratic, 3–330× slower than vtzero on the benchmark tiles. For a few lookups without allocating, use `Feature.nextPropertyIndexes` with `Layer.key` and `Layer.value`; to copy properties without tables, use `copyPropertiesMapped`. Copies of a layer share its tables, so free them once, after the last copy is done. Loaded tables are read-only, so threads can share them, but each thread must iterate its own copy of a layer or feature.
- **Memory.** The builders take an allocator once, in `TileBuilder.init`, and free everything in `deinit`. Feature builders need `deinit` too (it rolls back an uncommitted feature, like the C++ destructor). Layers added with `addExistingLayer` and geometries passed to `GeometryFeatureBuilder.setGeometry` are borrowed until the tile is serialized or the feature committed.
- **Property values.** `addProperty` takes strings, bools, integers, floats, `vtzero.PropertyValue`, `vtzero.EncodedPropertyValue` or a `vtzero.IndexValue`. Unsupported types are compile errors. As in C++, an integer literal becomes an `int_value` (a `uint_value` if it only fits that), and `f32` and `f64` become `float_value` and `double_value`.

## Testing

The tests use the test data and [mvt-fixtures](https://github.com/mapbox/mvt-fixtures) of the C++ library, checked out in `vtzero/`:

```sh
git clone https://github.com/mapbox/vtzero.git vtzero
git -C vtzero checkout d4e8e099a32c37dfb54c04539ce73851bbe35917
git -C vtzero submodule update --init --recursive
git clone --depth 1 --branch v1.8.1 https://github.com/mapbox/protozero.git vtzero/third_party/protozero
```

protozero provides test data for the protobuf tests and headers for the C++ benchmarks.

Then:

```sh
zig build test                        # unit, regression and robustness tests
zig build test -Doptimize=ReleaseSafe # the same with optimizations
zig build fuzz                        # run the fuzz target on its corpus
zig build fuzz --fuzz                 # fuzz it
zig build coverage                    # tests under kcov (Linux)
```

## Performance benchmarks

`zig build bench` compares this library with vtzero; the code is in [benchmark](/benchmark/). It needs the checkouts from [Testing](#testing).

It runs three modes on the real-world tilesets of [mvt-fixtures](https://github.com/mapbox/mvt-fixtures) and checks that both implementations compute the same checksum:

- **parse-only**: iterate every layer and feature, reading feature ids, types and property counts.
- **parse+decode**: the same, plus decoding every geometry.
- **properties**: read the key and value type of every property, building each layer's tables once.

The Zig library is built in ReleaseFast and C++ vtzero with `-O3 -DNDEBUG`, both using the Zig toolchain targeting the native CPU.

Speedup over vtzero (median time on an Apple M5 Pro):

| Folder            | parse-only | parse+decode | properties |
|:------------------|:-----------|:-------------|:-----------|
| bangkok           | 1.961x     | 1.709x       | 1.886x     |
| chicago           | 1.828x     | 1.758x       | 1.818x     |
| nepal             | 1.813x     | 1.822x       | 2.028x     |
| norway            | 1.851x     | 1.944x       | 1.715x     |
| osm-qa-astana     | 1.880x     | 2.133x       | 2.008x     |
| osm-qa-montevideo | 2.221x     | 2.358x       | 2.070x     |
| sanfrancisco      | 1.959x     | 2.078x       | 1.942x     |
| uruguay           | 1.871x     | 2.293x       | 1.400x     |

## License

vtzero-zig is distributed under the [MIT License](LICENSE). Portions derived
from Mapbox's vtzero are covered by its [BSD 2-Clause License](LICENSE-MAPBOX).
