//! Tests of the interaction engine (src/interact/engine.zig and its parts),
//! through the View.

const std = @import("std");
const limn = @import("limn");
const testing = std.testing;
const View = limn.View;
const Node = limn.Node;

/// Where a fling starts: the scroll offset its finger let go at, and the
/// time it goes on from.
const Flick = struct { released: f32, start: f64 };

/// A finger flicked up the scroller `s` at `speed` (px/s) from time `t0`, then
/// let go.
fn flick(v: *View, s: *Node, speed: f32, t0: f64) !Flick {
    v.setTime(t0);
    _ = try v.frame();
    const step: f32 = speed / 120;
    var y: f32 = 190;
    var t = t0;
    try v.input(.{ .pointer_down = .{ .id = 2, .kind = .touch, .x = 50, .y = y, .time = t } });
    for (0..8) |_| {
        t += 1.0 / 120.0;
        y -= step;
        try v.input(.{ .pointer_move = .{ .id = 2, .kind = .touch, .x = 50, .y = y, .time = t } });
    }
    try v.input(.{ .pointer_up = .{ .id = 2, .kind = .touch, .x = 50, .y = y, .time = t } });
    // (A fling goes on from the frame before its release, see touchUp.)
    return .{ .released = v.scrollOffset(s)[1], .start = t - 0.02 };
}

/// The scroller's offset at time `t`.
fn offsetAt(v: *View, s: *Node, t: f64) !f32 {
    v.setTime(t);
    _ = try v.frame();
    return v.scrollOffset(s)[1];
}

test "flings go further the harder they are" {
    var fixed: limn.text.FixedText = .{};
    const v = try View.initHtml(testing.allocator, "<style>body{margin:0} #s{height:200px;overflow:auto} #c{height:20000px}</style><div id=s><div id=c></div></div>", .{ .width = 400, .height = 300, .text = fixed.backend() });
    defer v.deinit();
    const s = v.elementById("s").?;
    // Android's numbers: a 2000 dp/s fling lasts about 0.9 s and goes about
    // 650 dp; an 8000 dp/s one about 2.6 s and 7000 dp.
    const f = try flick(v, s, 2000, 1);
    try testing.expectApproxEqAbs(f.released, try offsetAt(v, s, f.start), 1);
    // Most of the way in the first half.
    const half = try offsetAt(v, s, f.start + 0.93 / 2.0) - f.released;
    try testing.expect(v.animating());
    _ = try offsetAt(v, s, f.start + 0.88);
    try testing.expect(v.animating());
    const end = try offsetAt(v, s, f.start + 0.98) - f.released;
    try testing.expect(!v.animating());
    try testing.expectApproxEqAbs(@as(f32, 650), end, 30);
    try testing.expect(half > 0.7 * end);
    // (Past its end, it stays there.)
    try testing.expectEqual(f.released + end, try offsetAt(v, s, f.start + 2));
    // The fastest fling (faster releases go as far).
    try v.scrollTo(s, 0, 0);
    const g = try flick(v, s, 9600, 10);
    const far = try offsetAt(v, s, g.start + 5) - g.released;
    try testing.expect(far > 6500);
    try testing.expect(!v.animating());
}
