const std = @import("std");
const limn = @import("limn");
const Command = limn.paint.Command;
const ofCommands = limn.paint_bounds.ofCommands;

test "bounds of a transformed rect" {
    const cmds = [_]Command{
        .{ .push_transform = .{ .m = .{ 1, 0, 10, 0, 1, 20, 0, 0, 1 } } },
        .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 5, .h = 5 }, .color = .{ .r = 0, .g = 0, .b = 0, .a = 255 } } },
        .pop_transform,
        .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .color = .{ .r = 0, .g = 0, .b = 0, .a = 255 } } },
    };
    const r = ofCommands(&cmds, null).?;
    try std.testing.expectEqual(@as(f32, 0), r.x);
    try std.testing.expectEqual(@as(f32, 0), r.y);
    try std.testing.expectEqual(@as(f32, 15), r.w);
    try std.testing.expectEqual(@as(f32, 25), r.h);
}
