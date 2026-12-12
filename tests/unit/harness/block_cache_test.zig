//! Tests of harness/block_cache.zig.

const std = @import("std");
const BlockCache = @import("harness").BlockCache;

test "blocks are reused by size class" {
    var cache = BlockCache.init(std.testing.allocator);
    defer cache.deinit();
    const a = cache.allocator();
    const x = try a.alloc(u8, 1000);
    const px = x.ptr;
    a.free(x);
    const y = try a.alloc(u8, 600);
    try std.testing.expect(y.ptr == px);
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(a);
    for (0..5000) |i| try list.append(a, @intCast(i));
    for (list.items, 0..) |v, i| try std.testing.expect(v == i);
    a.free(y);
    const z = try a.alloc(u64, 1 << 20);
    a.free(z);
}
