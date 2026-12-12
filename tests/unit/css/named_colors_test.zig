//! Tests of src/css/named_colors.zig.

const std = @import("std");
const limn = @import("limn");
const Color = limn.css.values.Color;
const parseLegacy = limn.css.named_colors.parseLegacy;

test "legacy colors" {
    try std.testing.expectEqual(Color.rgb(0xee, 0xee, 0xee), parseLegacy("#eeeeee").?);
    try std.testing.expectEqual(Color.rgb(0xff, 0, 0), parseLegacy("#f00").?);
    try std.testing.expectEqual(Color.rgb(0, 0x80, 0), parseLegacy("Green").?);
    try std.testing.expect(parseLegacy("chucknorris").?.eql(Color.rgb(0xc0, 0, 0)));
    try std.testing.expect(parseLegacy("transparent") == null);
}
