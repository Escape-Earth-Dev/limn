const std = @import("std");
const limn = @import("limn");
const unit = limn.layout.unit;
const LU = unit.LU;

test "units" {
    try std.testing.expectEqual(@as(LU, 1372), unit.fromPx(21.44));
    try std.testing.expectEqual(@as(LU, 626), unit.fromPxCeil(9.7734375));
    try std.testing.expectEqual(@as(f32, 0.5), unit.toPx(32));
}
