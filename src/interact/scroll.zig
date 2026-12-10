//! Scrolling geometry: which boxes scroll (and on which axes the user can
//! scroll them), how far they can scroll (their scrollable overflow), which
//! one a wheel turn or a key scrolls, and where an element must scroll to be
//! in view. The viewport is the root element's scroll container (with the
//! root's or the body's overflow, as CSS propagates it).

const std = @import("std");
const dom = @import("../dom.zig");
const Node = dom.Node;
const Box = @import("../layout/box.zig").Box;
const unit = @import("../layout/unit.zig");
const layout = @import("../layout/layout.zig");
const paint = @import("../paint/display_list.zig");
const pg = paint.geometry;
const v = @import("../css/values.zig");

pub const Axis = enum { x, y };

fn userScrolls(o: v.Overflow) bool {
    return o == .auto or o == .scroll;
}

fn isRoot(b: *const Box) bool {
    return b.parent == null;
}

/// The overflow the viewport uses: the root element's, or the body's when
/// the root's is visible.
pub fn viewportOverflow(root: *const Box, axis: Axis) v.Overflow {
    const pick = struct {
        fn f(s: anytype, a: Axis) v.Overflow {
            return if (a == .x) s.overflow_x else s.overflow_y;
        }
    }.f;
    const ro = pick(root.style, axis);
    if (root.style.overflow_x != .visible or root.style.overflow_y != .visible) return ro;
    var c = root.first_child;
    while (c) |b| : (c = b.next_sibling) if (b.isTag(.body)) return pick(b.style, axis);
    return ro;
}

/// Whether the user can scroll the box (or the viewport, for the root box)
/// along an axis.
pub fn userScrollable(b: *const Box, axis: Axis) bool {
    if (isRoot(b)) {
        const o = viewportOverflow(b, axis);
        return o != .hidden and o != .clip;
    }
    if (!pg.isScrollContainer(b)) return false;
    return userScrolls(if (axis == .x) b.style.overflow_x else b.style.overflow_y);
}

/// The scrollport's size (the padding box; the viewport for the root).
pub fn clientSize(res: *const layout.LayoutResult, b: *const Box) [2]f32 {
    if (isRoot(b)) return .{ res.viewport.width, res.viewport.height };
    return .{ unit.toPx(b.width - b.border.horizontal()), unit.toPx(b.height - b.border.vertical()) };
}

/// The size of what scrolls (scrollWidth / scrollHeight).
pub fn scrollSize(res: *const layout.LayoutResult, b: *const Box) [2]f32 {
    if (isRoot(b)) return .{ unit.toPx(res.document_width), unit.toPx(res.document_height) };
    // (A new layout is a new result: nothing here outlives what it's of.)
    const known = &@constCast(res).scroll_sizes;
    for (known) |k| if (k) |x| if (x.box == b) return x.size;
    const cs = clientSize(res, b);
    const left = unit.toPx(b.abs_x + b.border.left);
    const top = unit.toPx(b.abs_y + b.border.top);
    var ext: [2]f32 = .{ left, top };
    extentOf(b, b, &ext);
    // (The content's end padding counts.)
    const w = ext[0] - left + unit.toPx(b.padding.right);
    const h = ext[1] - top + unit.toPx(b.padding.bottom);
    const size: [2]f32 = .{ @max(cs[0], w), @max(cs[1], h) };
    known[1] = known[0];
    known[0] = .{ .box = b, .size = size };
    return size;
}

/// The farthest right and bottom (absolute px) of what `scroller`
/// contains below `b`.
fn extentOf(scroller: *const Box, b: *const Box, ext: *[2]f32) void {
    if (b.ifc) |ifc| for (ifc.fragments) |f| {
        if (f.kind != .text and f.kind != .inline_box) continue;
        ext[0] = @max(ext[0], unit.toPx(b.abs_x + f.rect.x + f.rect.w));
        ext[1] = @max(ext[1], unit.toPx(b.abs_y + f.rect.y + f.rect.h));
    };
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.hidden_content or ch.kind == .text) continue;
        if (ch.isOutOfFlow() and !containedBy(ch, scroller)) continue;
        if (!ch.laid_out and ch.kind != .inline_box) continue;
        if (ch.kind != .inline_box) {
            ext[0] = @max(ext[0], unit.toPx(ch.abs_x + ch.width + ch.margin.right));
            ext[1] = @max(ext[1], unit.toPx(ch.abs_y + ch.height + ch.margin.bottom));
        }
        // (A nested scroll container clips its own content.)
        if (pg.clipsContent(ch)) continue;
        extentOf(scroller, ch, ext);
    }
}

/// Whether `scroller` is on the containing block chain of `b`.
fn containedBy(b: *const Box, scroller: *const Box) bool {
    var x = pg.clipParent(@constCast(b));
    while (x) |cb| : (x = pg.clipParent(cb)) if (cb == scroller) return true;
    return false;
}

/// How far the box (or the viewport) can scroll.
pub fn maxScroll(res: *const layout.LayoutResult, b: *const Box) [2]f32 {
    const cs = clientSize(res, b);
    const ss = scrollSize(res, b);
    return .{ @max(0, ss[0] - cs[0]), @max(0, ss[1] - cs[1]) };
}

/// The element whose scroll offset a box's scrolling changes (the root
/// element for the viewport).
pub fn scrollElement(b: *const Box) ?*Node {
    const n = b.node orelse return null;
    return if (n.isElement()) n else null;
}

pub fn offsetOf(b: *const Box) [2]f32 {
    const n = b.node orelse return .{ 0, 0 };
    const e = n.asElementConst() orelse return .{ 0, 0 };
    return .{ e.scroll_x, e.scroll_y };
}

/// The scroll container a scroll from `from` (an element's box) moves by
/// (dx, dy): the nearest on its containing block chain the user can scroll
/// that way and that isn't at its end, else the viewport's (the root box)
/// when it can. Null: nothing scrolls.
pub fn target(res: *const layout.LayoutResult, from: ?*const Box, dx: f32, dy: f32) ?*const Box {
    const root = res.root orelse return null;
    var x: ?*const Box = from;
    while (x) |b| : (x = pg.clipParent(@constCast(b))) {
        if (isRoot(b)) break;
        if (canScroll(res, b, dx, dy)) return b;
    }
    if (canScroll(res, root, dx, dy)) return root;
    return null;
}

fn canScroll(res: *const layout.LayoutResult, b: *const Box, dx: f32, dy: f32) bool {
    const off = offsetOf(b);
    const max = maxScroll(res, b);
    if (dy != 0 and userScrollable(b, .y)) {
        if ((dy > 0 and off[1] < max[1] - 0.5) or (dy < 0 and off[1] > 0.5)) return true;
    }
    if (dx != 0 and userScrollable(b, .x)) {
        if ((dx > 0 and off[0] < max[0] - 0.5) or (dx < 0 and off[0] > 0.5)) return true;
    }
    return false;
}

/// The scroll offsets that put `b`'s border box in view in each scroll
/// container around it (innermost first, the viewport last): centered when
/// it isn't fully visible, unchanged when it is.
/// A scroll container and where it scrolls to.
pub const Move = struct { box: *const Box, x: f32, y: f32 };

pub fn intoView(res: *const layout.LayoutResult, b: *const Box, out: *std.ArrayList(Move), gpa: std.mem.Allocator) !void {
    // The element's rect in each container's content coordinates (absolute,
    // unscrolled): containers are visited from the inside out.
    var r = [4]f32{ unit.toPx(b.abs_x), unit.toPx(b.abs_y), unit.toPx(b.width), unit.toPx(b.height) };
    var x = pg.clipParent(@constCast(b));
    const root = res.root orelse return;
    while (true) {
        const sc: *const Box = x orelse root;
        const is_root = isRoot(sc);
        if (is_root or pg.isScrollContainer(sc)) {
            const off = offsetOf(sc);
            const cs = clientSize(res, sc);
            const port_x: f32 = if (is_root) 0 else unit.toPx(sc.abs_x + sc.border.left);
            const port_y: f32 = if (is_root) 0 else unit.toPx(sc.abs_y + sc.border.top);
            const max = maxScroll(res, sc);
            var nx = off[0];
            var ny = off[1];
            // Visible part along each axis: [port + off, port + off + client).
            if (r[1] < port_y + ny or r[1] + r[3] > port_y + ny + cs[1]) ny = std.math.clamp(r[1] - port_y + r[3] / 2 - cs[1] / 2, 0, max[1]);
            if (r[0] < port_x + nx or r[0] + r[2] > port_x + nx + cs[0]) nx = std.math.clamp(r[0] - port_x + r[2] / 2 - cs[0] / 2, 0, max[0]);
            if (nx != off[0] or ny != off[1]) try out.append(gpa, .{ .box = sc, .x = nx, .y = ny });
            // In the next container out, the element is where it shows here.
            r[0] -= nx;
            r[1] -= ny;
        }
        if (is_root) break;
        x = pg.clipParent(@constCast(sc));
    }
}
