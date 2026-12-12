//! Tests of src/chunk_arena.zig.

const std = @import("std");
const limn = @import("limn");
const ChunkArena = limn.ChunkArena;

test "chunk arena" {
    var a = ChunkArena.init(std.testing.allocator);
    defer a.deinit();
    const al = a.allocator();
    var list: std.ArrayList(u32) = .empty;
    for (0..100_000) |i| try list.append(al, @intCast(i));
    for (list.items, 0..) |x, i| try std.testing.expectEqual(@as(u32, @intCast(i)), x);
    const big = try al.alloc(u8, 1 << 20);
    @memset(big, 7);
    const small = try al.create(u64);
    small.* = 9;
    try std.testing.expectEqual(@as(u8, 7), big[big.len - 1]);
    a.reset();
    const again = try al.alloc(u8, 100);
    @memset(again, 1);
}
