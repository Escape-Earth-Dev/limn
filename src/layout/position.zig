//! Positions: absolute box coordinates, out-of-flow (absolute and fixed)
//! layout and sticky offsets.

const std = @import("std");
const computed = @import("../style/computed.zig");
const ComputedStyle = computed.ComputedStyle;
const unit = @import("unit.zig");
const LU = unit.LU;
const Edges = unit.Edges;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const inline_mod = @import("inline.zig");
const control_mod = @import("control.zig");

const Ctx = @import("layout.zig").Ctx;
const LayoutResult = @import("layout.zig").LayoutResult;
const OofEntry = @import("layout_cache.zig").OofEntry;
const Relayout = @import("layout.zig").Relayout;
const StaticPosition = box_mod.StaticPosition;
const applyIntrinsicMinWidth = @import("sizing.zig").applyIntrinsicMinWidth;
const intrinsicWidths = @import("sizing.zig").intrinsicWidths;
const layoutBlockContents = @import("block.zig").layoutBlockContents;
const layoutReplaced = @import("atomic.zig").layoutReplaced;
const layoutTableKept = @import("layout_cache.zig").layoutTableKept;
const minMaxConstrainHeight = @import("sizing.zig").minMaxConstrainHeight;
const minMaxConstrainWidth = @import("sizing.zig").minMaxConstrainWidth;
const resolveBoxModel = @import("sizing.zig").resolveBoxModel;
const resolveHeight = @import("sizing.zig").resolveHeight;
const resolveLength = @import("sizing.zig").resolveLength;
const specifiedContentHeight = @import("sizing.zig").specifiedContentHeight;
const specifiedContentWidth = @import("sizing.zig").specifiedContentWidth;

/// Lays out the out-of-flow boxes and computes the absolute positions of
/// the boxes under the root `r` (with their sticky offsets) and the
/// document height.
pub fn positionBoxes(ctx: *Ctx, r: *Box, bld: *const box_mod.Builder, re: ?Relayout, result: *LayoutResult) !void {
    // Relayouts: subtrees whose content layouts were kept and that did
    // not move keep their absolute positions (and sticky offsets).
    const g = ctx.reuse_gen;
    result.has_sticky = bld.saw_sticky or (g != null and re.?.prev.has_sticky);
    // Relayouts: a kept subtree that moved (as a whole) keeps its
    // descendants' positions, with a shift for them on its box (positions
    // are read after resolvePositions()). Not with sticky boxes (their
    // offsets are computed from positions here).
    const lazy = !result.has_sticky;
    // Out-of-flow boxes (absolute/fixed), laid out against their containing
    // blocks. Static positions need absolute coordinates of the in-flow
    // tree; nested out-of-flow boxes are recorded (and laid out) after
    // their ancestors.
    _ = absolute(r, g, lazy);
    var i: usize = 0;
    while (i < ctx.out_of_flow.items.len) : (i += 1) {
        const ob = ctx.out_of_flow.items[i];
        const was = [2]LU{ ob.abs_x, ob.abs_y };
        try layoutOutOfFlow(ctx, ob);
        // (Shifts left below it: noted on its ancestors.)
        if (absolute(ob, g, lazy)) {
            var p = ob.parent;
            while (p) |a| : (p = a.parent) a.shift_below = true;
        }
        // (A reused one not kept as it was, where it was.)
        if (bld.track) |t| if (ob.gen != bld.gen) {
            if (ob.clean_gen != bld.gen or ob.abs_x != was[0] or ob.abs_y != was[1]) t.oof_changed = true;
        };
    }
    // (Relayouts: out-of-flow layouts move no in-flow box, and their own
    // subtrees were done above.)
    if (g == null) _ = absolute(r, g, lazy);
    // position: sticky at scroll offset 0. (Relayouts: boxes kept from a
    // tree without any add none.)
    if (result.has_sticky and applySticky(ctx, r, g)) {
        if (bld.track) |t| t.sticky_moved = true;
        _ = absolute(r, g, lazy);
    }
    // Document height includes positioned descendants that extend it.
    if (g != null) {
        // (Every out-of-flow box is laid out again.)
        for (ctx.out_of_flow.items) |ob| result.document_height = @max(result.document_height, positionedBottom(ob));
    } else result.document_height = @max(result.document_height, scrollableBottom(r));
}

/// Positions; whether shifts are left in the subtree (relayouts).
fn absolute(b: *Box, gen: ?u32, lazy: bool) bool {
    if (gen) |g| return computeAbsoluteKept(b, 0, 0, g, lazy);
    computeAbsolute(b, 0, 0);
    return false;
}

/// computeAbsolute for relayouts: below a box whose content layout was
/// kept (clean_gen), positions moved as much as the box (if at all).
/// `lazy`: they are left as they were, lagging behind by its shift
/// (Box.shift_x/y), and its ancestors note it (Box.shift_below) for
/// resolvePositions(). Returns whether shifts are left in the subtree.
fn computeAbsoluteKept(b: *Box, base_x: LU, base_y: LU, g: u32, lazy: bool) bool {
    const ox = b.abs_x;
    const oy = b.abs_y;
    setAbsolute(b, base_x, base_y);
    if (b.clean_gen == g) {
        if (b.abs_x == ox and b.abs_y == oy) return shiftsLeft(b);
        // (Inline boxes: their content is placed by the container.)
        if (lazy and b.kind != .inline_box) {
            b.shift_x += b.abs_x - ox;
            b.shift_y += b.abs_y - oy;
            b.pos_gen = g;
            // (Its marker moves with it, see resolveBelow().)
            if (b.marker) |m| {
                m.abs_x = b.abs_x + m.x;
                m.abs_y = b.abs_y + m.y;
            }
            return shiftsLeft(b);
        }
    }
    b.pos_gen = g;
    // (The children are placed anew: a shift of this box is used up.)
    b.shift_x = 0;
    b.shift_y = 0;
    const cx = if (b.kind != .inline_box) b.abs_x else base_x;
    const cy = if (b.kind != .inline_box) b.abs_y else base_y;
    var below = false;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        // (The walk is bound by loading boxes: the next one meanwhile.)
        if (ch.next_sibling) |n| prefetchBox(n);
        if (computeAbsoluteKept(ch, cx, cy, g, lazy)) below = true;
    }
    if (b.marker) |m| {
        m.abs_x = cx + m.x;
        m.abs_y = cy + m.y;
    }
    b.shift_below = below;
    return below;
}

fn shiftsLeft(b: *const Box) bool {
    return b.shift_x != 0 or b.shift_y != 0 or b.shift_below;
}

/// The absolute positions of a relayout's boxes: passes the shifts of
/// kept subtrees that moved on to their descendants (as Blink computes
/// paint offsets after layout, in pre-paint), following Box.shift_below
/// from the root. Painting and geometry queries call it first.
pub fn resolvePositions(res: *const LayoutResult) void {
    const r = res.root orelse return;
    if (!shiftsLeft(r)) return;
    const dx = r.shift_x;
    const dy = r.shift_y;
    r.shift_x = 0;
    r.shift_y = 0;
    resolveBelow(r, dx, dy);
}

/// Moves the descendants of `b` by (`dx`, `dy`) plus their ancestors'
/// shifts. (A list marker is placed from its item's position, so it moves
/// with the item.)
fn resolveBelow(b: *Box, dx: LU, dy: LU) void {
    b.shift_below = false;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.next_sibling) |n| prefetchBox(n);
        // (Out-of-flow boxes are placed anew; their subtrees follow
        // their own shifts.)
        const ix = if (ch.isOutOfFlow()) 0 else dx;
        const iy = if (ch.isOutOfFlow()) 0 else dy;
        ch.abs_x += ix;
        ch.abs_y += iy;
        if (ch.marker) |m| {
            m.abs_x += ix;
            m.abs_y += iy;
        }
        const sx = ix + ch.shift_x;
        const sy = iy + ch.shift_y;
        ch.shift_x = 0;
        ch.shift_y = 0;
        if (sx != 0 or sy != 0 or ch.shift_below) resolveBelow(ch, sx, sy);
    }
}

/// A box's absolute position during a relayout, with the shifts of its
/// ancestors (up to an out-of-flow one) not passed on yet.
fn trueAbs(b: *const Box) [2]LU {
    var x = b.abs_x;
    var y = b.abs_y;
    if (b.isOutOfFlow()) return .{ x, y };
    var p = b.parent;
    while (p) |a| : (p = a.parent) {
        x += a.shift_x;
        y += a.shift_y;
        if (a.isOutOfFlow()) break;
    }
    return .{ x, y };
}

fn prefetchBox(b: *const Box) void {
    const p: [*]const u8 = @ptrCast(b);
    inline for (0..@sizeOf(Box) / 64) |k| @prefetch(p + k * 64, .{});
}

fn setAbsolute(b: *Box, base_x: LU, base_y: LU) void {
    if (b.isOutOfFlow()) {
        b.abs_x = b.x;
        b.abs_y = b.y;
    } else if (b.kind == .inline_box or b.kind == .text) {
        b.abs_x = base_x + b.x;
        b.abs_y = base_y + b.y;
    } else {
        b.abs_x = base_x + b.x + b.rel_x;
        b.abs_y = base_y + b.y + b.rel_y;
    }
}

/// Converts relative positions to absolute ones. Every box's (x, y) is
/// relative to its "position parent": the nearest ancestor block container
/// for in-flow boxes, or the initial containing block for out-of-flow ones.
fn computeAbsolute(b: *Box, base_x: LU, base_y: LU) void {
    b.shift_x = 0;
    b.shift_y = 0;
    b.shift_below = false;
    if (b.isOutOfFlow()) {
        b.abs_x = b.x;
        b.abs_y = b.y;
    } else if (b.kind == .inline_box or b.kind == .text) {
        // Inline content is positioned by its fragments (offsets applied there).
        b.abs_x = base_x + b.x;
        b.abs_y = base_y + b.y;
    } else {
        b.abs_x = base_x + b.x + b.rel_x;
        b.abs_y = base_y + b.y + b.rel_y;
    }
    // Children of block containers / tables are relative to this box; children
    // of inline boxes are relative to the enclosing container (same base).
    const is_container = b.kind != .inline_box;
    const cx = if (is_container) b.abs_x else base_x;
    const cy = if (is_container) b.abs_y else base_y;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) computeAbsolute(ch, cx, cy);
    if (b.marker) |m| {
        m.abs_x = cx + m.x;
        m.abs_y = cy + m.y;
    }
}

/// The box establishing the containing block of an out-of-flow box (null:
/// the initial containing block / viewport).
fn containingBlockOf(b: *Box) ?*Box {
    var p = b.parent;
    while (p) |a| : (p = a.parent) {
        const s = a.style;
        const establishes_fixed = s.hasTransform() or s.rare.filter.len > 0 or s.rare.backdrop_filter.len > 0 or s.contain.paint or s.contain.layout or s.rare.perspective != null;
        if (b.style.position == .fixed) {
            if (establishes_fixed and a.parent != null) return a;
            continue;
        }
        if (s.position != .static or establishes_fixed) return a;
    }
    return null;
}

const CbRect = struct { x: LU, y: LU, w: LU, h: LU };

/// Padding box of the containing block in absolute coordinates.
fn containingRect(ctx: *Ctx, cb: ?*Box) CbRect {
    const a = cb orelse return .{ .x = 0, .y = 0, .w = ctx.viewport_w, .h = ctx.viewport_h };
    if (a.kind == .inline_box) {
        // The bounding box of the inline's first and last fragments.
        if (geometryContainer(a)) |container| if (container.ifc) |ifc| {
            var first: ?inline_mod.Fragment = null;
            var last: ?inline_mod.Fragment = null;
            for (ifc.fragments) |f| {
                if (f.box != a or f.kind != .inline_box) continue;
                if (first == null) first = f;
                last = f;
            }
            if (first) |f0| {
                const l = last.?;
                const ca = trueAbs(container);
                const x0 = ca[0] + f0.rect.x + a.border.left;
                const y0 = ca[1] + f0.rect.y + a.border.top;
                const x1 = ca[0] + l.rect.x + l.rect.w - a.border.right;
                const y1 = ca[1] + l.rect.y + l.rect.h - a.border.bottom;
                return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
            }
        };
        const aa = trueAbs(a);
        return .{ .x = aa[0], .y = aa[1], .w = 0, .h = 0 };
    }
    const aa = trueAbs(a);
    return .{ .x = aa[0] + a.border.left, .y = aa[1] + a.border.top, .w = a.width - a.border.horizontal(), .h = a.height - a.border.vertical() };
}

fn geometryContainer(b: *Box) ?*Box {
    var p = b.parent;
    while (p) |x| : (p = x.parent) {
        if (x.kind != .inline_box) return x;
    }
    return null;
}

/// Applies position: sticky offsets for an unscrolled viewport.
/// True if a box moved. Relayouts (gen): subtrees kept in place
/// (computeAbsoluteKept) keep their offsets.
fn applySticky(ctx: *Ctx, b: *Box, gen: ?u32) bool {
    var moved = false;
    if (b.style.position == .sticky and b.parent != null) {
        const s = b.style;
        var dy: LU = 0;
        const top = trueAbs(b)[1] - b.rel_y;
        if (resolveHeight(s.top, ctx.viewport_h)) |t| {
            if (top < t) dy = t - top;
        } else if (resolveHeight(s.bottom, ctx.viewport_h)) |bt| {
            const limit = ctx.viewport_h - bt;
            if (top + b.height > limit) dy = limit - (top + b.height);
        }
        if (dy != 0) {
            // Stay inside the parent's content box.
            const p = b.parent.?;
            const p_abs_y = trueAbs(p)[1];
            const p_top = p_abs_y + p.border.top + p.padding.top;
            const p_bottom = p_abs_y + p.height - p.border.bottom - p.padding.bottom;
            if (dy > 0) dy = @max(0, @min(dy, p_bottom - (top + b.height + b.margin.bottom)));
            if (dy < 0) dy = @min(0, @max(dy, p_top - (top - b.margin.top)));
            if (b.rel_y != dy) moved = true;
            b.rel_y = dy;
        }
    }
    if (gen) |g| if (b.clean_gen == g and b.pos_gen != g) return moved;
    if (!b.sticky_below) return moved;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (applySticky(ctx, ch, gen)) moved = true;
    }
    return moved;
}

fn positionedBottom(b: *const Box) LU {
    return if (b.isOutOfFlow() and b.laid_out and b.style.position == .absolute) b.abs_y + b.height + b.margin.bottom else 0;
}

/// The bottom of the scrollable overflow from positioned boxes.
fn scrollableBottom(b: *Box) LU {
    var m: LU = 0;
    if (b.isOutOfFlow() and b.laid_out and b.style.position == .absolute) m = b.abs_y + b.height + b.margin.bottom;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) m = @max(m, scrollableBottom(ch));
    return m;
}

/// What an out-of-flow box's layout depends on besides its subtree...
const OofKey = struct { cbr: CbRect, sx: LU, sy: LU, area: ?[2]LU, fx: f32, fy: f32, style: *const ComputedStyle, vw: LU, vh: LU };

/// ... and what it produced (Box.Extra.oof_memo).
const OofMemo = struct {
    key: OofKey,
    x: LU,
    y: LU,
    width: LU,
    height: LU,
    margin: Edges,
    border: Edges,
    padding: Edges,
    /// The out-of-flow boxes inside it, where they were recorded.
    nested: []const OofEntry,
};

fn oofKey(ctx: *const Ctx, b: *const Box, cbr: CbRect, sp: ?StaticPosition) OofKey {
    const s = b.style;
    var k: OofKey = .{ .cbr = cbr, .sx = 0, .sy = 0, .area = null, .fx = 0, .fy = 0, .style = s, .vw = ctx.viewport_w, .vh = ctx.viewport_h };
    // (The static position counts along an axis without insets.)
    const p = sp orelse return k;
    const need_x = !s.left.isLength() and !s.right.isLength();
    const need_y = !s.top.isLength() and !s.bottom.isLength();
    if (need_x) k.sx = trueAbs(p.container)[0] + p.x;
    if (need_y) k.sy = trueAbs(p.container)[1] + p.y;
    if (need_x or need_y) {
        k.area = p.area;
        k.fx = p.fx;
        k.fy = p.fy;
    }
    return k;
}

fn layoutOutOfFlow(ctx: *Ctx, b: *Box) !void {
    const cb_box = containingBlockOf(b);
    const cbr = containingRect(ctx, cb_box);
    // Relayouts: a box kept (its subtree the same) with the same inputs
    // keeps its layout.
    const key = oofKey(ctx, b, cbr, ctx.staticPosition(b));
    if (ctx.reuse_gen) |g| if (b.gen != g and b.laid_out) if (b.extra) |e| if (e.oof_memo) |p| {
        const m: *const OofMemo = @ptrCast(@alignCast(p));
        if (std.meta.eql(m.key, key)) {
            b.x = m.x;
            b.y = m.y;
            b.width = m.width;
            b.height = m.height;
            b.margin = m.margin;
            b.border = m.border;
            b.padding = m.padding;
            b.clean_gen = g;
            for (m.nested) |ne| try ctx.setStaticPosition(ne.box, ne.pos);
            return;
        }
    };
    const log_start = ctx.oof_log.items.len;
    try layoutOutOfFlowUncached(ctx, b, cbr);
    var nested: std.ArrayList(OofEntry) = .empty;
    errdefer nested.deinit(ctx.arena);
    for (ctx.oof_log.items[log_start..]) |ob| try nested.append(ctx.arena, .{ .box = ob, .pos = ctx.staticPosition(ob).? });
    const m = try ctx.arena.create(OofMemo);
    m.* = .{ .key = key, .x = b.x, .y = b.y, .width = b.width, .height = b.height, .margin = b.margin, .border = b.border, .padding = b.padding, .nested = nested.items };
    (try b.extMut(ctx.arena)).oof_memo = m;
}

fn layoutOutOfFlowUncached(ctx: *Ctx, b: *Box, cbr: CbRect) !void {
    const cb_w = cbr.w;
    const cb_h = cbr.h;
    ctx.cb_height = cb_h;
    defer ctx.cb_height = null;
    resolveBoxModel(b, cb_w);
    const s = b.style;
    const horiz = b.border.horizontal() + b.padding.horizontal();
    const vert = b.border.vertical() + b.padding.vertical();
    const left: ?LU = if (s.left.isLength()) resolveLength(s.left, cb_w) else null;
    const right: ?LU = if (s.right.isLength()) resolveLength(s.right, cb_w) else null;
    const top: ?LU = if (s.top.isLength()) resolveLength(s.top, cb_h) else null;
    const bottom: ?LU = if (s.bottom.isLength()) resolveLength(s.bottom, cb_h) else null;
    const ml: LU = if (s.margin_left == .auto) 0 else b.margin.left;
    const mr: LU = if (s.margin_right == .auto) 0 else b.margin.right;
    const mt: LU = if (s.margin_top == .auto) 0 else b.margin.top;
    const mb: LU = if (s.margin_bottom == .auto) 0 else b.margin.bottom;
    // Static position relative to the containing block.
    const sp = ctx.staticPosition(b);
    const static_x: LU = if (sp) |p| trueAbs(p.container)[0] + p.x - cbr.x else 0;
    const static_y: LU = if (sp) |p| trueAbs(p.container)[1] + p.y - cbr.y else 0;

    // --- Width.
    if (b.kind == .replaced or b.kind == .control or b.kind == .table) {
        switch (b.kind) {
            .replaced => layoutReplaced(ctx, b, cb_w),
            .control => try control_mod.layoutControl(ctx, b, cb_w),
            .block_flow, .inline_box, .text, .line_break, .word_break, .marker, .table, .table_section, .table_row, .table_cell, .table_caption, .table_column_group, .table_column => try layoutTableKept(ctx, b, cb_w),
        }
    } else {
        var content_w: LU = 0;
        if (specifiedContentWidth(b, cb_w)) |w| {
            content_w = w;
        } else if (left != null and right != null and s.width == .auto) {
            content_w = cb_w - left.? - right.? - ml - mr - horiz;
        } else {
            const used_left = left orelse (if (right == null) static_x else 0);
            const avail = cb_w - used_left - (right orelse 0) - ml - mr - horiz;
            const intr = try intrinsicWidths(ctx, b);
            content_w = switch (s.width) {
                .min_content => intr.min,
                .max_content => intr.max,
                else => @min(@max(intr.min, avail), intr.max),
            };
        }
        content_w = minMaxConstrainWidth(b, content_w, cb_w);
        content_w = try applyIntrinsicMinWidth(ctx, b, content_w);
        b.width = content_w + horiz;
    }

    // --- Horizontal position.
    const x = oofX(b, .{ .start = left, .end = right, .m_start = ml, .m_end = mr, .static = static_x, .cb = cb_w }, sp);

    // --- Height and contents.
    if (b.kind == .block_flow) {
        if (specifiedContentHeight(b, cb_h) == null and s.height == .auto and top != null and bottom != null) {
            const stretched = minMaxConstrainHeight(b, @max(0, cb_h - top.? - bottom.? - mt - mb - vert), cb_h);
            ctx.forced_def_height = stretched;
        }
        _ = try layoutBlockContents(ctx, b, null);
        ctx.forced_def_height = null;
    }

    // --- Vertical position.
    const y = oofY(b, .{ .start = top, .end = bottom, .m_start = mt, .m_end = mb, .static = static_y, .cb = cb_h }, sp);
    b.x = cbr.x + x;
    b.y = cbr.y + y;
    b.laid_out = true;
}

/// One axis of an out-of-flow box's placement in its containing block:
/// its insets, its margins (auto ones as 0), its static position and the
/// containing block's size.
const OofAxis = struct { start: ?LU, end: ?LU, m_start: LU, m_end: LU, static: LU, cb: LU };

/// The horizontal position of out-of-flow box `b` (of set width) in its
/// containing block; resolves its auto margins. `sp`: its static position.
fn oofX(b: *Box, ax: OofAxis, sp: ?StaticPosition) LU {
    const s = b.style;
    const left = ax.start;
    const right = ax.end;
    const ml = ax.m_start;
    const mr = ax.m_end;
    const static_x = ax.static;
    const cb_w = ax.cb;
    var x: LU = 0;
    if (left != null and right != null) {
        const free = cb_w - left.? - right.? - b.width - ml - mr;
        if (s.margin_left == .auto and s.margin_right == .auto) {
            if (free < 0) {
                b.margin.left = 0;
                b.margin.right = free;
            } else {
                b.margin.left = @divTrunc(free, 2);
                b.margin.right = free - b.margin.left;
            }
        } else if (s.margin_left == .auto) {
            b.margin.left = free;
        } else if (s.margin_right == .auto) {
            b.margin.right = free + mr - mr;
            b.margin.right = cb_w - left.? - right.? - b.width - b.margin.left;
        } else {
            // Over-constrained: right is ignored (ltr).
            b.margin.right = cb_w - left.? - right.? - b.width - b.margin.left;
        }
        x = left.? + b.margin.left;
    } else if (left) |l| {
        if (s.margin_left == .auto) b.margin.left = 0;
        if (s.margin_right == .auto) b.margin.right = 0;
        x = l + b.margin.left;
    } else if (right) |r| {
        if (s.margin_left == .auto) b.margin.left = 0;
        if (s.margin_right == .auto) b.margin.right = 0;
        x = cb_w - r - b.margin.right - b.width;
    } else {
        if (s.margin_left == .auto) b.margin.left = 0;
        if (s.margin_right == .auto) b.margin.right = 0;
        x = static_x + b.margin.left;
        if (sp) |p| if (p.area) |ar| if (p.fx != 0) {
            const free = ar[0] - b.width - b.margin.left - b.margin.right;
            x += unit.fromPx(unit.toPx(free) * p.fx);
        };
    }
    return x;
}

/// The vertical position of out-of-flow box `b` (laid out) in its
/// containing block; resolves its auto margins. `sp`: its static position.
fn oofY(b: *Box, ax: OofAxis, sp: ?StaticPosition) LU {
    const s = b.style;
    const top = ax.start;
    const bottom = ax.end;
    const mt = ax.m_start;
    const mb = ax.m_end;
    const static_y = ax.static;
    const cb_h = ax.cb;
    var y: LU = 0;
    if (top != null and bottom != null) {
        const free = cb_h - top.? - bottom.? - b.height - mt - mb;
        if (s.margin_top == .auto and s.margin_bottom == .auto) {
            b.margin.top = @divTrunc(free, 2);
            b.margin.bottom = free - b.margin.top;
        } else if (s.margin_top == .auto) {
            b.margin.top = free;
        } else if (s.margin_bottom == .auto) {
            b.margin.bottom = free;
        }
        y = top.? + b.margin.top;
    } else if (top) |t| {
        if (s.margin_top == .auto) b.margin.top = 0;
        if (s.margin_bottom == .auto) b.margin.bottom = 0;
        y = t + b.margin.top;
    } else if (bottom) |bt| {
        if (s.margin_top == .auto) b.margin.top = 0;
        if (s.margin_bottom == .auto) b.margin.bottom = 0;
        y = cb_h - bt - b.margin.bottom - b.height;
    } else {
        if (s.margin_top == .auto) b.margin.top = 0;
        if (s.margin_bottom == .auto) b.margin.bottom = 0;
        y = static_y + b.margin.top;
        if (sp) |p| if (p.area) |ar| if (p.fy != 0) {
            const free = ar[1] - b.height - b.margin.top - b.margin.bottom;
            y += unit.fromPx(unit.toPx(free) * p.fy);
        };
    }
    return y;
}
