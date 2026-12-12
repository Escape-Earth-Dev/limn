//! View: scroll offsets, and their translations in the display list.

const std = @import("std");
const dom = @import("../dom.zig");
const Node = dom.Node;
const Box = @import("../layout/box.zig").Box;
const paint = @import("../paint/display_list.zig");
const engine = @import("../interact/engine.zig");
const scroll_mod = @import("../interact/scroll.zig");
const bounds_mod = @import("../paint/bounds.zig");
const view_mod = @import("../view.zig");
const View = view_mod.View;

/// Scroll offsets past what their elements can scroll now (content
/// went, or the scrollport grew) come back to the end, as browsers keep
/// them. (One whose element isn't a scroll container now, as when it's
/// hidden, is kept for when it is.)
pub fn clampScrolls(v: *View) !void {
    const res = if (v.layout) |*x| x else return;
    var k: usize = 0;
    while (k < v.scrolled.items.len) {
        const n = v.scrolled.items[k];
        const e = n.asElement().?;
        if ((e.scroll_x == 0 and e.scroll_y == 0) or !v.contains(n)) {
            _ = v.scrolled.swapRemove(k);
            continue;
        }
        k += 1;
        const b = scrollBox(v, n) orelse continue;
        const max = scroll_mod.maxScroll(res, b);
        const nx = @min(e.scroll_x, @max(0, max[0]));
        const ny = @min(e.scroll_y, @max(0, max[1]));
        if (nx == e.scroll_x and ny == e.scroll_y) continue;
        const dx = nx - e.scroll_x;
        const dy = ny - e.scroll_y;
        e.scroll_x = nx;
        e.scroll_y = ny;
        try noteScroll(v, n, b, dx, dy);
    }
}

/// Rewrites the display list's scroll translations for the elements
/// whose scroll offsets changed, with their damage (the scrollport; the
/// whole canvas for the viewport).
pub fn applyScrolls(v: *View) !void {
    if (v.scroll_changes.items.len == 0) return;
    defer v.scroll_changes.clearRetainingCapacity();
    // (A list built anew paints them as they are, and the frame is full;
    // not copying the old list's translations, which aren't rewritten.)
    if (v.list_stale) {
        v.list_copy = false;
        return;
    }
    const l = if (v.list) |*x| x else return;
    v.acc_rewritten = true;
    // (Where the list's scroll and sticky translations are: found once
    // for the list as it is, not by reading every command at every
    // scroll.)
    if (v.scroll_cmds_list != l.id or v.scroll_cmds_updates != v.list_updates or v.scroll_cmds_len != l.commands.len) {
        v.scroll_cmds.clearRetainingCapacity();
        for (l.commands, 0..) |c, i| switch (c) {
            .push_transform => |t| if (t.scroller != null or t.sticky != null) try v.scroll_cmds.append(v.gpa, @intCast(i)),
            else => {},
        };
        v.scroll_cmds_list = l.id;
        v.scroll_cmds_updates = v.list_updates;
        v.scroll_cmds_len = l.commands.len;
    }
    for (v.scroll_cmds.items) |ci| switch (l.commands[ci]) {
        .push_transform => |*t| if (t.scroller) |sn| {
            const e = sn.asElementConst().?;
            t.m = if (t.fixed) paint.translation(e.scroll_x, e.scroll_y) else paint.translation(-e.scroll_x, -e.scroll_y);
        } else if (t.sticky) |sb| {
            const sh = bounds_mod.stickyShift(sb, v.width, v.height);
            const m = paint.translation(sh[0], sh[1]);
            if (!std.mem.eql(f32, &m, &t.m)) {
                t.m = m;
                // (Where it was and is now.)
                try v.acc_damage.append(v.gpa, .{ .x = 0, .y = 0, .w = v.width, .h = v.height });
            }
        },
        else => {},
    };
    const res = if (v.layout) |*x| x else return;
    const root_el = v.doc.documentElement();
    for (v.scroll_changes.items) |n| {
        if (n == root_el) {
            v.acc_full = true;
            continue;
        }
        const b = res.boxes.get(n) orelse continue;
        const m = bounds_mod.paintMatrix(b, true, false, v.height);
        try v.acc_damage.append(v.gpa, bounds_mod.mapRect(m, paint.geometry.overflowClip(b).rect));
    }
}

/// Whether a node is in the document. (A removed one's box stays in
/// the layout's map until its parent is laid out again.)
pub fn contains(v: *View, n: *Node) bool {
    var x = n;
    while (x.parent) |p| x = p;
    return x == v.doc.root();
}

/// The box whose scrolling an element's scroll offset is (null or the
/// root element: the viewport's, the root box).
fn scrollBox(v: *View, el: ?*Node) ?*const Box {
    const res = if (v.layout) |*x| x else return null;
    const n = el orelse return res.root;
    if (n == v.doc.documentElement()) return res.root;
    if (!v.contains(n)) return null;
    const b = res.boxes.get(n) orelse return null;
    return if (paint.geometry.isScrollContainer(b)) b else null;
}

/// An element's scroll offset (null: the viewport's).
pub fn scrollOffset(v: *View, el: ?*Node) [2]f32 {
    const n = el orelse v.doc.documentElement() orelse return .{ 0, 0 };
    const e = n.asElement() orelse return .{ 0, 0 };
    return .{ e.scroll_x, e.scroll_y };
}

/// How far an element (null: the viewport) can scroll.
pub fn maxScroll(v: *View, el: ?*Node) [2]f32 {
    const res = if (v.layout) |*x| x else return .{ 0, 0 };
    const b = scrollBox(v, el) orelse return .{ 0, 0 };
    return scroll_mod.maxScroll(res, b);
}

/// Scrolls an element (null: the viewport) to (x, y), clamped to what it
/// can scroll; a scroll event follows at the next frame. As in
/// browsers, a smooth scroll or fling it's in the middle of stops (it
/// would take it back).
pub fn scrollTo(v: *View, el: ?*Node, x: f32, y: f32) !void {
    const n = el orelse v.doc.documentElement() orelse return;
    engine.stopAnim(v, n);
    return v.setScroll(n, x, y);
}

/// Moves a scroll offset by (dx, dy), and a smooth scroll or fling it's
/// in the middle of with it: for what came in or went above what's
/// shown, which then stays where it is on the screen, still moving.
pub fn shiftScroll(v: *View, el: ?*Node, dx: f32, dy: f32) !void {
    const n = el orelse v.doc.documentElement() orelse return;
    for (v.ix.scroll_anims.items) |*a| if (a.node == n) {
        a.from[0] += dx;
        a.from[1] += dy;
        // (A fling's `to` is its velocity.)
        if (!a.fling) {
            a.to[0] += dx;
            a.to[1] += dy;
        }
    };
    const o = v.scrollOffset(n);
    try v.setScroll(n, o[0] + dx, o[1] + dy);
}

/// Sets a scroll offset (clamped), leaving its animation be (the
/// animation's own steps).
pub fn setScroll(v: *View, n: *Node, x: f32, y: f32) !void {
    try v.flushLayout();
    const b = scrollBox(v, n) orelse return;
    const res = &v.layout.?;
    const max = scroll_mod.maxScroll(res, b);
    const e = n.asElement() orelse return;
    const nx = std.math.clamp(@round(x * 64) / 64, 0, max[0]);
    const ny = std.math.clamp(@round(y * 64) / 64, 0, max[1]);
    if (nx == e.scroll_x and ny == e.scroll_y) return;
    const dx = nx - e.scroll_x;
    const dy = ny - e.scroll_y;
    e.scroll_x = nx;
    e.scroll_y = ny;
    for (v.scrolled.items) |s| {
        if (s == n) break;
    } else try v.scrolled.append(v.gpa, n);
    try noteScroll(v, n, b, dx, dy);
}

/// Scrolls by (dx, dy); returns how far it moved.
pub fn scrollBy(v: *View, el: ?*Node, dx: f32, dy: f32) ![2]f32 {
    const before = v.scrollOffset(el);
    try v.scrollTo(el, before[0] + dx, before[1] + dy);
    const after = v.scrollOffset(el);
    return .{ after[0] - before[0], after[1] - before[1] };
}

/// The scroll offset of `n` (whose scrolling box is `b`) moved by
/// (`dx`, `dy`).
fn noteScroll(v: *View, n: *Node, b: *const Box, dx: f32, dy: f32) !void {
    const was = v.scroll_epoch;
    v.scroll_epoch +%= 1;
    // (Where the runs are, for hit testing: moved along.)
    if (v.list) |*l| if (!v.list_stale) v.hit_cache.scrolled(l, b, .{ dx, dy }, was, v.scroll_epoch);
    for (v.scroll_changes.items) |x| {
        if (x == n) break;
    } else try v.scroll_changes.append(v.gpa, n);
    try engine.noteScrolled(v, n);
}
