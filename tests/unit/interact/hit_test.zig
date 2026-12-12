//! Tests of hit testing (src/interact/hit.zig), through the View.

const std = @import("std");
const limn = @import("limn");
const testing = std.testing;

test "rounded rect corners" {
    var fixed: limn.text.FixedText = .{};
    const v = try limn.View.initHtml(testing.allocator, "<style>body{margin:0} #r{width:100px;height:100px;border-radius:50px;background:red}</style><div id=r></div>", .{ .width = 400, .height = 300, .text = fixed.backend() });
    defer v.deinit();
    _ = try v.frame();
    const r = v.elementById("r").?;
    const on = struct {
        fn f(view: *limn.View, el: *limn.Node, x: f32, y: f32) bool {
            const h = view.hitTest(x, y) orelse return false;
            return h.element == el;
        }
    }.f;
    try testing.expect(on(v, r, 50, 50));
    try testing.expect(!on(v, r, 2, 2));
    try testing.expect(on(v, r, 50, 1));
    try testing.expect(!on(v, r, 98, 98));
}
