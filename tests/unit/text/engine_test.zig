const std = @import("std");
const limn_text = @import("limn_text");
const FontEngine = limn_text.FontEngine;
const FontId = @import("limn").text.FontId;

test "an engine without fonts resolves to nothing" {
    var f = FontEngine.init(std.testing.allocator, &.{}, null);
    defer f.deinit();
    try std.testing.expectEqual(@as(FontId, 0), f.resolve(.{ .families = &.{"arial"}, .weight = 400, .italic = false }));
    try std.testing.expectEqual(@as(usize, 0), f.faces.items.len);
}
