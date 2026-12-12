//! What the View tests share: a view to test, and checks that what it kept
//! up to date equals what is computed from scratch.

const std = @import("std");
const limn = @import("limn");
const testing = std.testing;
const View = limn.View;
const Node = limn.Node;
const paint = limn.paint;
const text_mod = limn.text;
const containers = limn.style.containers;
const cascade = limn.style.cascade;
const layout = limn.layout;

/// A view of `html` (400 by 300), measuring text with `fixed` (which must
/// outlive it).
pub fn testView(fixed: *text_mod.FixedText, html: []const u8) !*View {
    return View.initHtml(testing.allocator, html, .{ .width = 400, .height = 300, .text = fixed.backend() });
}

/// The display list of a view equals one built from scratch.
pub fn expectFresh(v: *View) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    var k = try containers.computeKept(.{ .gpa = testing.allocator, .scratch = scratch.allocator(), .doc = v.doc, .sheets = v.sheets, .text = v.text, .images = v.images }, v.ctx());
    defer k.deinit();
    const res = try layout.layoutDocument(a, v.doc, &k.styles, .{ .width = v.width, .height = v.height }, v.text, v.images);
    const fresh = try paint.build(a, &res, v.text);
    const cur = v.list.?;
    try testing.expectEqual(fresh.commands.len, cur.commands.len);
    for (fresh.commands, cur.commands) |x, y| try testing.expect(paint.sameCommand(x, y));
}

/// The opacity of the first group with opacity between 0 and 1 (exclusive)
/// in the view's list, or null.
pub fn groupOpacity(v: *View) ?f32 {
    for (v.list.?.commands) |cmd| switch (cmd) {
        .push_layer => |l| if (l.opacity > 0 and l.opacity < 1) return l.opacity,
        else => {},
    };
    return null;
}

/// Every element's style (and pseudo-element styles) in a view equals the
/// one of a computation from scratch.
pub fn expectFreshStyles(v: *View) !void {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    var k = try containers.computeKept(.{ .gpa = testing.allocator, .scratch = scratch.allocator(), .doc = v.doc, .sheets = v.sheets, .text = v.text, .images = v.images }, v.ctx());
    defer k.deinit();
    const diff = limn.style.diff;
    const ComputedStyle = limn.style.ComputedStyle;
    const root = v.doc.root();
    var it: ?*Node = root;
    while (it) |n| : (it = n.nextInTree(root)) {
        if (!n.isElement()) continue;
        const a = v.kept.?.styles.get(n);
        const b = k.styles.get(n);
        try testing.expect((a == null) == (b == null));
        if (a) |x| try testing.expect(diff.deepEql(ComputedStyle, x.*, b.?.*));
        const pa = v.kept.?.styles.pseudoOf(n);
        const pb = k.styles.pseudoOf(n);
        inline for (std.meta.fields(cascade.PseudoStyles)) |f| {
            const x = @field(pa, f.name);
            const y = @field(pb, f.name);
            try testing.expect((x == null) == (y == null));
            if (x) |px| try testing.expect(diff.deepEql(ComputedStyle, px.*, y.?.*));
        }
    }
}
