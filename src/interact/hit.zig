//! Hit testing: the element under a point, like the DOM's
//! `document.elementFromPoint()`. It agrees with painting because it reads
//! the display list's runs (what was painted for which box, in painting
//! order, with which clips) and the painter's geometry: the topmost painted
//! box under the point wins, with transforms, scroll offsets, overflow
//! clips, rounded corners, `visibility` and `pointer-events` taken into
//! account. Points are in canvas (viewport) coordinates.

const std = @import("std");
const dom = @import("../dom.zig");
const Node = dom.Node;
const box_mod = @import("../layout/box.zig");
const Box = box_mod.Box;
const unit = @import("../layout/unit.zig");
const geometry = @import("../layout/geometry.zig");
const paint = @import("../paint/display_list.zig");
const bounds = @import("../paint/bounds.zig");
const pg = paint.geometry;
const RRect = paint.RRect;
const RectF = paint.RectF;
const v = @import("../css/values.zig");

pub const Hit = struct {
    /// The element under the point.
    element: *Node,
    /// The box hit.
    box: *Box,
    /// The text node under the point (over text).
    text: ?*Node = null,
    /// The cursor to show there (`cursor`, with `auto` resolved).
    cursor: v.CursorKeyword,
    /// A cursor image (url()), if the element has one.
    cursor_image: ?[]const u8 = null,
    /// The point is over the element's ::backdrop (events go to the
    /// element, which isn't hovered).
    backdrop: bool = false,
};

/// The element at (x, y) in canvas (viewport) coordinates, given the
/// laid-out root box and the display list painted from it, of a viewport
/// `vw` x `vh`. Null outside the viewport.
pub fn hitTest(list: *const paint.DisplayList, root: ?*Box, x: f32, y: f32, vw: f32, vh: f32) ?Hit {
    return hitTestCached(list, root, x, y, .{ vw, vh }, null);
}

/// Where a display list's runs are on the canvas (conservatively: what
/// they can be hit at), kept between hit tests of the same list while
/// nothing scrolls. Runs added by updates get theirs when first needed.
pub const Cache = struct {
    list_id: u32 = 0,
    epoch: u64 = 0,
    /// By run index; w < 0: not computed yet.
    rects: std.ArrayList(RectF) = .empty,
    /// The paint matrix of the stacking context last asked for (runs of
    /// one context follow each other): good while no run is added and
    /// nothing scrolls.
    m_sc: ?*const Box = null,
    m: paint.Matrix = paint.identity,

    /// Scrolls since the rectangles were last worked out from scratch
    /// (each moves them, with a rounding error: worked out again now and
    /// then).
    moves: u32 = 0,

    pub fn deinit(c: *Cache, gpa: std.mem.Allocator) void {
        c.rects.deinit(gpa);
    }

    /// A scroll container scrolled by (`dx`, `dy`) (`sb`: its box; the
    /// root box: the viewport), the scroll epoch having moved on from
    /// `was` to `now`: the rectangles of the runs that scroll with it move as much,
    /// and the cache stays good, instead of every run's being worked out
    /// again at the next hit test (a wheel turn over a long list).
    /// Rectangles that don't simply move (a transform above the scroll
    /// container, sticky boxes) are forgotten.
    pub fn scrolled(c: *Cache, list: *const paint.DisplayList, sb: *const Box, d: [2]f32, was: u64, now: u64) void {
        const dx = d[0];
        const dy = d[1];
        if (c.list_id != list.id or c.epoch != was) return;
        c.m_sc = null;
        c.moves += 1;
        // (Left as it is, a scroll behind: the next hit test starts over.)
        if (c.moves > 256) return;
        c.epoch = now;
        const viewport = sb.parent == null;
        // A transform on the way to the canvas: not a move by (dx, dy).
        var pure = true;
        var a: ?*const Box = sb;
        while (a) |x| : (a = x.parent) if (geometry.boxTransform(x) != null) {
            pure = false;
            break;
        };
        const follow = struct {
            /// Whether what `sc` paints scrolls with `sb` through `sc`'s
            /// containing blocks (bounds.paintMatrix).
            fn follows(sc: *const Box, s: *const Box, vp: bool) bool {
                var fixed = false;
                var x: ?*const Box = sc;
                while (x) |cb| {
                    const next = pg.clipParent(@constCast(cb));
                    if (cb.style.position == .fixed and cb.kind != .text and cb.kind != .marker and next == null) fixed = true;
                    if (next) |nx| if (nx == s and !vp) return true;
                    x = next;
                }
                return vp and !fixed;
            }
            fn sticky(sc: *const Box) bool {
                var x: ?*const Box = sc;
                while (x) |b| : (x = b.parent) if (b.style.position == .sticky) return true;
                return false;
            }
        };
        var last_sc: ?*const Box = null;
        var last_follows = false;
        var last_sticky = false;
        const n = @min(c.rects.items.len, list.runs.items.len);
        for (list.runs.items[0..n], c.rects.items[0..n]) |*run, *r| {
            if (r.w < 0 or run.dead) continue;
            if (run.sc != last_sc) {
                last_sc = run.sc;
                last_follows = follow.follows(run.sc, sb, viewport);
                last_sticky = follow.sticky(run.sc);
            }
            var dep = last_follows;
            if (!dep and !viewport) for (run.clips) |cb| if (cb == sb) {
                dep = true;
                break;
            };
            // (Sticky boxes: their offsets follow every scroll container
            // around them in their own way.)
            if (last_sticky) {
                r.w = -1;
                continue;
            }
            if (!dep) continue;
            if (!pure) {
                r.w = -1;
                continue;
            }
            r.x -= dx;
            r.y -= dy;
        }
    }

    /// The canvas rectangle of run `ri` (null: unknown, test it).
    fn rectOf(c: *Cache, ref: CacheRef, list: *const paint.DisplayList, ri: usize) ?RectF {
        const gpa = ref.gpa;
        if (c.list_id != list.id or c.epoch != ref.epoch) {
            c.rects.clearRetainingCapacity();
            c.list_id = list.id;
            c.epoch = ref.epoch;
            c.m_sc = null;
            c.moves = 0;
        }
        if (ri >= c.rects.items.len) {
            const old = c.rects.items.len;
            c.rects.resize(gpa, list.runs.items.len) catch return null;
            for (c.rects.items[old..]) |*r| r.w = -1;
            // (Runs were painted again: a context's transform may be new.)
            c.m_sc = null;
        }
        const slot = &c.rects.items[ri];
        if (slot.w >= 0) return slot.*;
        const run = list.runs.items[ri];
        // In the run's coordinates (its stacking context's, scrolled by its
        // clips): what can be hit.
        var lr: RectF = switch (run.kind) {
            .decorations, .replaced => pg.borderRect(run.box),
            .marker => boxRect(run.box),
            .ifc => blk: {
                const ifc = run.box.ifc orelse break :blk .{ .x = 0, .y = 0, .w = 0, .h = 0 };
                const bb = ifc.bounds();
                if (bb[2] < bb[0]) break :blk .{ .x = 0, .y = 0, .w = 0, .h = 0 };
                break :blk RectF.fromLU(run.box.abs_x + bb[0], run.box.abs_y + bb[1], bb[2] - bb[0], bb[3] - bb[1]);
            },
            .outline => .{ .x = 0, .y = 0, .w = 0, .h = 0 },
        };
        for (run.clips) |cb| if (scrollOf(cb)) |s| {
            lr.x -= s[0];
            lr.y -= s[1];
        };
        if (c.m_sc != run.sc) {
            c.m = bounds.paintMatrix(run.sc, true, false, ref.viewport_h);
            c.m_sc = run.sc;
        }
        var cr = bounds.mapRect(c.m, lr);
        // (A pixel of slack for rounding.)
        cr.x -= 1;
        cr.y -= 1;
        cr.w += 2;
        cr.h += 2;
        if (!(cr.w >= 0)) return null;
        slot.* = cr;
        return cr;
    }
};

/// A Cache and the allocator it grows with.
/// A View's hit-test cache: `epoch` changes whenever a scroll offset does (what
/// was mapped to the canvas may have moved); `viewport_h` is the viewport
/// height sticky offsets are computed for.
const CacheRef = struct { cache: *Cache, gpa: std.mem.Allocator, epoch: u64, viewport_h: f32 };

/// hitTest() of a viewport `viewport` (width, height), with the runs' canvas
/// rectangles kept in `cached` (null: none).
pub fn hitTestCached(list: *const paint.DisplayList, root: ?*Box, x: f32, y: f32, viewport: [2]f32, cached: ?CacheRef) ?Hit {
    const r = root orelse return null;
    if (x < 0 or y < 0 or x >= @max(viewport[0], list.width) or y >= @max(viewport[1], list.height)) return null;
    var best: ?Candidate = null;
    var cache: MatrixCache = .{ .viewport_h = viewport[1] };
    // (Topmost first, mostly: once something is hit, the runs below it are
    // passed over by their sequence numbers.)
    var ri = list.runs.items.len;
    while (ri > 0) {
        ri -= 1;
        const run = list.runs.items[ri];
        if (run.dead or run.kind == .outline) continue;
        if (best) |b| if (run.seq[0] <= b.seq) continue;
        if (cached) |hc| if (hc.cache.rectOf(hc, list, ri)) |cr| if (!inRect(cr, x, y)) continue;
        // The run's coordinates: its stacking context's, scrolled by the
        // clips pushed for it.
        const p0 = cache.local(run.sc, false, x, y) orelse continue;
        var sx: f32 = 0;
        var sy: f32 = 0;
        for (run.clips) |cb| if (scrollOf(cb)) |s| {
            sx += s[0];
            sy += s[1];
        };
        const p = [2]f32{ p0[0] + sx, p0[1] + sy };
        const found: ?Candidate = switch (run.kind) {
            .decorations, .replaced => blk: {
                const b = run.box;
                if (!b.laid_out) break :blk null;
                // (The rectangle first: corner radii cost more.)
                if (!inRect(pg.borderRect(b), p[0], p[1])) break :blk null;
                if (!hittable(b)) break :blk null;
                if (!inRRect(pg.borderBox(b), p[0], p[1])) break :blk null;
                break :blk .{ .box = b, .seq = run.seq[0], .run = run };
            },
            .marker => blk: {
                const m = run.box;
                if (!hittable(m)) break :blk null;
                if (!inRect(boxRect(m), p[0], p[1])) break :blk null;
                const li = run.aux orelse m.parent orelse break :blk null;
                break :blk .{ .box = li, .seq = run.seq[0], .run = run };
            },
            .ifc => ifcHit(run.box, run.box, p, run.seq[0], run),
            .outline => null,
        };
        if (found) |f| {
            if (!clipsHold(&cache, f, x, y, p0)) continue;
            best = f;
        }
    }
    // Positioned (or stacking-context) inline boxes paint their inline
    // content as units, without runs of their own.
    for (list.units) |u| {
        if (u.kind != .inline_box or u.paint_list != list.id) continue;
        if (best) |b| if (u.paint_seq[0] <= b.seq) continue;
        const container = pg.inlineContainer(u) orelse continue;
        const p = cache.local(u, false, x, y) orelse continue;
        if (ifcHit(container, u, p, u.paint_seq[0], null)) |f| {
            if (!outerClipsHold(&cache, pg.clipParent(u), x, y)) continue;
            best = f;
        }
    }
    const b = best orelse {
        // The canvas: the root element.
        const el = elementOf(r) orelse return null;
        return finish(.{ .box = r, .seq = 0 }, el);
    };
    const el = elementOf(b.box) orelse return null;
    return finish(b, el);
}

const Candidate = struct {
    box: *Box,
    seq: u64,
    text: ?*Node = null,
    /// The run it was found in (its clips apply).
    run: ?paint.Run = null,
};

fn finish(c: Candidate, el: *Node) Hit {
    const s = c.box.style;
    var cursor = s.rare.cursor.keyword;
    if (cursor == .auto) {
        // Over (selectable) text: the text cursor.
        cursor = if (c.text != null and s.user_select != .none) .text else .default;
    }
    return .{ .element = el, .box = c.box, .text = c.text, .cursor = cursor, .cursor_image = if (s.rare.cursor.images.len > 0) s.rare.cursor.images[0].url else null, .backdrop = c.box.top_layer and c.box.anonymous };
}

/// The scroll offset of a scroll container (null: not one).
fn scrollOf(b: *const Box) ?[2]f32 {
    if (!pg.isScrollContainer(b)) return null;
    const n = b.node orelse return null;
    const e = n.asElementConst() orelse return null;
    return .{ e.scroll_x, e.scroll_y };
}

/// The clips a candidate is painted under contain the point: those pushed
/// for its run (in its stacking context, outermost first) and those of the
/// stacking contexts around it.
fn clipsHold(cache: *MatrixCache, c: Candidate, x: f32, y: f32, p0: [2]f32) bool {
    const run = c.run orelse return true;
    var sx: f32 = 0;
    var sy: f32 = 0;
    for (run.clips) |cb| {
        if (!inRRect(pg.overflowClip(cb), p0[0] + sx, p0[1] + sy)) return false;
        if (scrollOf(cb)) |s| {
            sx += s[0];
            sy += s[1];
        }
    }
    // (A stacking context's own clip doesn't clip its own decorations;
    // the clips around it start at its containing block.)
    return outerClipsHold(cache, pg.clipParent(run.sc), x, y);
}

/// Every clip on the containing block chain from `start` (inclusive), each
/// in its own coordinates, contains the point.
fn outerClipsHold(cache: *MatrixCache, start: ?*Box, x: f32, y: f32) bool {
    var cur = start;
    var guard: usize = 0;
    while (cur) |cb| : (cur = pg.clipParent(cb)) {
        guard += 1;
        if (guard > 512) break;
        if (!pg.clipsContent(cb)) continue;
        const p = cache.local(cb, false, x, y) orelse return false;
        if (!inRRect(pg.overflowClip(cb), p[0], p[1])) return false;
    }
    return true;
}

/// The inline content of `container` painted for `root` (the container, or
/// a positioned inline box inside it) under the point `p` (in the
/// coordinates its fragments are painted in).
fn ifcHit(container: *Box, root: *Box, p: [2]f32, seq: u64, run: ?paint.Run) ?Candidate {
    const ifc = container.ifc orelse return null;
    const ox = unit.toPx(container.abs_x);
    const oy = unit.toPx(container.abs_y);
    // (Outside all of its fragments: nothing to look at.)
    const bb = ifc.bounds();
    if (p[0] < ox + unit.toPx(bb[0]) or p[1] < oy + unit.toPx(bb[1]) or p[0] >= ox + unit.toPx(bb[2]) or p[1] >= oy + unit.toPx(bb[3])) return null;
    // Text above inline box backgrounds; later fragments above earlier.
    var i = ifc.fragments.len;
    while (i > 0) {
        i -= 1;
        const f = &ifc.fragments[i];
        if (f.kind != .text and f.kind != .marker) continue;
        if (f.kind == .marker and root != container) continue;
        if (f.kind == .text and !owned(f.box, root)) continue;
        if (!hittable(f.box)) continue;
        if (f.style) |fs| if (fs.visibility != .visible or fs.pointer_events == .none) continue;
        const rect: RectF = .{ .x = ox + unit.toPx(f.rect.x), .y = oy + unit.toPx(f.rect.y), .w = unit.toPx(f.rect.w), .h = unit.toPx(f.rect.h) };
        if (!inRect(rect, p[0], p[1])) continue;
        if (f.kind == .marker) return .{ .box = f.box.parent orelse container, .seq = seq, .run = run };
        return .{ .box = f.box, .seq = seq, .text = textNode(f.box), .run = run };
    }
    i = ifc.fragments.len;
    while (i > 0) {
        i -= 1;
        const f = &ifc.fragments[i];
        if (f.kind != .inline_box) continue;
        if (!owned(f.box, root) or !hittable(f.box)) continue;
        const rect: RectF = .{ .x = ox + unit.toPx(f.rect.x), .y = oy + unit.toPx(f.rect.y), .w = unit.toPx(f.rect.w), .h = unit.toPx(f.rect.h) };
        if (!inRect(rect, p[0], p[1])) continue;
        return .{ .box = f.box, .seq = seq, .run = run };
    }
    return null;
}

/// Whether `b` is painted as part of `root` (not inside a nested
/// positioned or stacking-context inline box).
fn owned(b: *Box, root: *Box) bool {
    var x: ?*Box = b;
    while (x) |a| : (x = a.parent) {
        if (a == root) return true;
        if (a.kind == .inline_box and (pg.isStackingContext(a) or pg.isPositioned(a))) return false;
    }
    return false;
}

fn hittable(b: *const Box) bool {
    return pg.isVisible(b) and b.style.pointer_events != .none;
}

/// The element whose box `b` is (or that generated it).
fn elementOf(b: *Box) ?*Node {
    var x: ?*Box = b;
    while (x) |bx| : (x = bx.parent) {
        if (bx.node) |n| {
            if (n.isElement()) return n;
            if (n.parent) |p| if (p.isElement()) return p;
        }
    }
    return null;
}

fn textNode(b: *Box) ?*Node {
    const n = b.node orelse return null;
    return if (n.data == .text) n else null;
}

fn boxRect(b: *const Box) RectF {
    return RectF.fromLU(b.abs_x, b.abs_y, b.width, b.height);
}

fn inRect(r: RectF, x: f32, y: f32) bool {
    return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
}

/// Whether the point is inside a rounded rectangle (elliptical corners).
fn inRRect(r: RRect, x: f32, y: f32) bool {
    const rc = r.rect;
    if (!inRect(rc, x, y)) return false;
    const corners = [4][2]f32{ .{ rc.x, rc.y }, .{ rc.x + rc.w, rc.y }, .{ rc.x + rc.w, rc.y + rc.h }, .{ rc.x, rc.y + rc.h } };
    for (r.radii, corners, 0..) |rad, c, k| {
        const rx = rad[0];
        const ry = rad[1];
        if (rx <= 0 or ry <= 0) continue;
        // The corner's ellipse center, inward from the corner.
        const cx = if (k == 0 or k == 3) c[0] + rx else c[0] - rx;
        const cy = if (k == 0 or k == 1) c[1] + ry else c[1] - ry;
        const in_x = if (k == 0 or k == 3) x < cx else x > cx;
        const in_y = if (k == 0 or k == 1) y < cy else y > cy;
        if (!in_x or !in_y) continue;
        const dx = (x - cx) / rx;
        const dy = (y - cy) / ry;
        if (dx * dx + dy * dy > 1) return false;
    }
    return true;
}

/// Maps a canvas point to a box's painting coordinates (null: the box's
/// transform can't be inverted: nothing there can be hit).
/// (`viewport_h`: the viewport height sticky offsets are computed for.)
pub fn toLocal(b: *const Box, own_scroll: bool, p: [2]f32, viewport_h: f32) ?[2]f32 {
    const inv = invert(bounds.paintMatrix(b, true, own_scroll, viewport_h)) orelse return null;
    return apply(inv, p[0], p[1]);
}

/// A point in a box's painting coordinates in the viewport (toLocal's
/// inverse).
pub fn toViewport(b: *const Box, x: f32, y: f32, viewport_h: f32) [2]f32 {
    return apply(bounds.paintMatrix(b, true, false, viewport_h), x, y);
}

fn apply(m: paint.Matrix, x: f32, y: f32) [2]f32 {
    var w = m[6] * x + m[7] * y + m[8];
    if (@abs(w) < 1e-9) w = 1e-9;
    return .{ (m[0] * x + m[1] * y + m[2]) / w, (m[3] * x + m[4] * y + m[5]) / w };
}

fn invert(m: paint.Matrix) ?paint.Matrix {
    var md: geometry.Matrix = @splat(0);
    for (0..9) |k| md[k] = m[k];
    const inv = geometry.invert3(md) orelse return null;
    var r: paint.Matrix = @splat(0);
    for (0..9) |k| r[k] = @floatCast(inv[k]);
    return r;
}

/// The inverses of boxes' painting transforms, cached for one hit test.
const MatrixCache = struct {
    // zlinter-disable-next-line no_undefined - entries [0, n) are written before they are read
    keys: [64]*const Box = undefined,
    // zlinter-disable-next-line no_undefined - entries [0, n) are written before they are read
    scrolled: [64]bool = undefined,
    // zlinter-disable-next-line no_undefined - entries [0, n) are written before they are read
    vals: [64]?paint.Matrix = undefined,
    n: usize = 0,
    viewport_h: f32,

    fn local(c: *MatrixCache, b: *const Box, own_scroll: bool, x: f32, y: f32) ?[2]f32 {
        const inv = c.inverse(b, own_scroll) orelse return null;
        return apply(inv, x, y);
    }

    fn inverse(c: *MatrixCache, b: *const Box, own_scroll: bool) ?paint.Matrix {
        for (c.keys[0..c.n], c.scrolled[0..c.n], c.vals[0..c.n]) |k, s, val| if (k == b and s == own_scroll) return val;
        const val = invert(bounds.paintMatrix(b, true, own_scroll, c.viewport_h));
        if (c.n < c.keys.len) {
            c.keys[c.n] = b;
            c.scrolled[c.n] = own_scroll;
            c.vals[c.n] = val;
            c.n += 1;
        }
        return val;
    }
};
