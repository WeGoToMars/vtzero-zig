//! Corrupted tiles must return errors rather than crash. In Debug and
//! ReleaseSafe builds, any integer overflow or out-of-bounds access in the
//! decoder would panic here.

const std = @import("std");
const testlib = @import("../include/test.zig");

fn mutate(random: std.Random, tile: []const u8, buf: []u8) []u8 {
    const out = buf[0..tile.len];
    @memcpy(out, tile);
    for (0..random.intRangeAtMost(usize, 1, 8)) |_| {
        const i = random.uintLessThan(usize, out.len);
        out[i] = switch (random.uintLessThan(u8, 4)) {
            0 => random.int(u8),
            1 => 0xff, // continuation bit: long varints and lengths
            2 => out[i] ^ 0x80,
            else => out[i] +% 1,
        };
    }
    // Sometimes cut the tile short.
    if (random.boolean()) return out[0..random.uintLessThan(usize, out.len)];
    return out;
}

/// Small real-world tiles with points, lines, polygons, and many value types.
const tiles = [_][]const u8{
    "vtzero/test/mvt-fixtures/real-world/norway/12-2172-1071.mvt",
    "vtzero/test/mvt-fixtures/real-world/osm-qa-astana/12-2861-1366.mvt",
    "vtzero/test/mvt-fixtures/real-world/uruguay/9-175-304.mvt",
    "vtzero/test/mvt-fixtures/real-world/chicago/13-2102-3043.mvt",
    "vtzero/test/mvt-fixtures/real-world/bangkok/12-3188-1888.mvt",
};

test "corrupted tiles return errors instead of panicking" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eed);
    for (tiles) |path| {
        const tile = try std.Io.Dir.cwd().readFileAlloc(testlib.testIo(), path, allocator, .limited(1 << 20));
        defer allocator.free(tile);
        const buf = try allocator.alloc(u8, tile.len);
        defer allocator.free(buf);

        try testlib.decodeAll(allocator, tile);
        for (0..200) |_| {
            testlib.decodeAll(allocator, mutate(prng.random(), tile, buf)) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {},
            };
        }
    }
}
