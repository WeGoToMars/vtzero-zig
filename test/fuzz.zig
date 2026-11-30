//! Fuzz target for the decoder. `zig build fuzz` runs it once on its
//! corpus; `zig build fuzz --fuzz` fuzzes it.

const std = @import("std");
const vtzero = @import("vtzero");
const testlib = @import("include/test.zig");

/// Static scratch buffer for fuzz inputs (sized for the seed tile and mutations).
var tile_buf: [512 * 1024]u8 = undefined;

fn decodeOne(_: void, smith: *std.testing.Smith) anyerror!void {
    const n = smith.slice(&tile_buf);
    testlib.decodeAll(std.testing.allocator, tile_buf[0..n]) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    };
}

/// A corpus entry for `decodeOne`: `Smith.slice` reads a little-endian u32
/// length before the bytes.
fn seed(allocator: std.mem.Allocator, tile: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, 4 + tile.len);
    std.mem.writeInt(u32, out[0..4], @intCast(tile.len), .little);
    @memcpy(out[4..], tile);
    return out;
}

test "fuzz decoder" {
    const allocator = std.testing.allocator;
    const tile = try testlib.loadTestTile(testlib.testIo(), allocator);
    defer allocator.free(tile);
    const tile_seed = try seed(allocator, tile);
    defer allocator.free(tile_seed);
    try std.testing.fuzz({}, decodeOne, .{ .corpus = &.{tile_seed} });
}

test "the corpus seed replays as the whole test tile" {
    const allocator = std.testing.allocator;
    const tile = try testlib.loadTestTile(testlib.testIo(), allocator);
    defer allocator.free(tile);
    const tile_seed = try seed(allocator, tile);
    defer allocator.free(tile_seed);

    var smith: std.testing.Smith = .{ .in = tile_seed };
    const n = smith.slice(&tile_buf);
    try std.testing.expectEqualSlices(u8, tile, tile_buf[0..n]);

    // decodeOne ignores decoding errors, so check that this input has none
    // and reaches the features.
    try testlib.decodeAll(allocator, tile_buf[0..n]);
    var vt = vtzero.VectorTile.init(tile_buf[0..n]);
    var layer = (try vt.nextLayer()).?;
    try std.testing.expect((try layer.nextFeature()) != null);
}
