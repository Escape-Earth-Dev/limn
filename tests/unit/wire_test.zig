//! Tests of the display list wire encoding (src/wire.zig).

const std = @import("std");
const limn = @import("limn");
const paint = limn.paint;
const encodeList = limn.wire.encodeList;

test "a list encodes" {
    const gpa = std.testing.allocator;
    var cmds = [_]paint.Command{
        .{ .rect = .{ .rect = .{ .x = 1, .y = 2, .w = 3, .h = 4 }, .color = .rgb(255, 0, 0) } },
        .pop_clip,
    };
    const list: paint.DisplayList = .{ .commands = &cmds, .width = 10, .height = 20 };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try encodeList(&out, gpa, &list);
    try std.testing.expectEqualStrings("LMDL", out.items[0..4]);
    // Header (4 + 2 + 2 + 4 + 4 + 4 + 4 + 4 = 28), then the rect: tag, 4
    // floats, color, 8 radii floats; then pop_clip: its tag.
    try std.testing.expectEqual(@as(usize, 28 + 1 + 16 + 4 + 32 + 1), out.items.len);
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, out.items[24..28], .little));
}
