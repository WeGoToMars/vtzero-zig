//! Fuzz target for the decoder. `zig build fuzz` runs it once on its
//! corpus; `zig build fuzz --fuzz` fuzzes it.

const std = @import("std");
const testlib = @import("include/test.zig");

fn decodeOne(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [64 * 1024]u8 = undefined;
    const n = smith.slice(&buf);
    testlib.decodeAll(std.testing.allocator, buf[0..n]) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    };
}

test "fuzz decoder" {
    const tile = try testlib.loadTestTile(testlib.testIo(), std.testing.allocator);
    defer std.testing.allocator.free(tile);
    try std.testing.fuzz({}, decodeOne, .{ .corpus = &.{tile} });
}
