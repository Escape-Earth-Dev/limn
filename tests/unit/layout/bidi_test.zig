const std = @import("std");
const limn = @import("limn");
const bidi = limn.layout.bidi;

test "bidi" {
    const types = [_]bidi.Type{ .l, .l, .l, .on };
    var lv: [4]u8 = undefined;
    bidi.resolveLevels(&types, 1, &lv);
    try std.testing.expectEqualSlices(u8, &.{ 2, 2, 2, 1 }, &lv);
    var order: [2]usize = undefined;
    bidi.reorder(&.{ 2, 1 }, &order);
    try std.testing.expectEqualSlices(usize, &.{ 1, 0 }, &order);
}
