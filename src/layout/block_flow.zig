//! Block flow: the children of a block container in normal flow, floats
//! and clearance.

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("../css/values.zig");
const unit = @import("unit.zig");
const LU = unit.LU;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const inline_mod = @import("inline.zig");

const Ctx = @import("layout.zig").Ctx;
const FlowResult = @import("block.zig").FlowResult;
const FontInfo = @import("layout.zig").FontInfo;
const Strut = @import("block.zig").Strut;
const layoutAtomicInline = @import("atomic.zig").layoutAtomicInline;
const layoutBlockContents = @import("block.zig").layoutBlockContents;
const layoutBlockLevelFlow = @import("block.zig").layoutBlockLevelFlow;
const specifiedContentHeight = @import("sizing.zig").specifiedContentHeight;

/// The in-flow content of a block container (layoutBlockContentsInner()):
/// its inputs and the state they set up.
pub const BlockFlow = struct {
    ctx: *Ctx,
    b: *Box,
    cb_h: ?LU,
    forced_content_height: ?LU,
    ratio_h: ?LU,
    quirky_start: bool,
    content_w: LU,
    content_x: LU,
    content_y: LU,
    /// The origin of the block's formatting context (floats).
    my_ox: LU,
    my_oy: LU,
    collapse_top: bool,
    collapse_bottom: bool,
    quirky_container: bool,
    legend: ?*Box,
    own_top: Strut,

    /// Lays out inline content. Returns its height, or null when the
    /// margins collapse through the box (`result` is then final).
    pub fn inlineContent(f: *const BlockFlow, result: *FlowResult) Allocator.Error!?LU {
        const ctx = f.ctx;
        const b = f.b;
        const forced_content_height = f.forced_content_height;
        const ratio_h = f.ratio_h;
        const content_w = f.content_w;
        const content_x = f.content_x;
        const content_y = f.content_y;
        const collapse_top = f.collapse_top;
        const collapse_bottom = f.collapse_bottom;
        const own_top = f.own_top;
        var content_h: LU = 0;
        if (b.marker) |m| {
            if (b.style.list_style_position == .outside) try ctx.markers.put(ctx.arena, b, m);
        }
        const ifc = try inline_mod.layoutInline(ctx, b, content_w, content_x, content_y, collapse_top);
        b.ifc = ifc;
        const unplaced_marker: ?*Box = if (ctx.markers.fetchRemove(b)) |kv| kv.value else null;
        content_h = ifc.content_height;
        // text-box-trim: trim the first line's over edge and the last
        // line's under edge to the text-box-edge metrics.
        if (b.style.text_box_trim != .none and ifc.lines.len > 0 and !ctx.intrinsic_pass) {
            const trims = try textBoxTrims(ctx, b, ifc);
            if (trims[0] != 0) {
                shiftContent(b, -trims[0]);
                content_h -= trims[0];
            }
            content_h -= trims[1];
        }
        if (unplaced_marker) |um| content_h = @max(content_h, try placeMarkerWithoutLines(ctx, b, um, content_y));
        b.first_baseline = ifc.first_baseline;
        b.last_baseline = ifc.last_baseline;
        const has_lines = ifc.has_content;
        // An IFC without lines lets margins collapse through.
        result.top_strut = own_top;
        if (ifc.leading_margin) |lm| result.top_strut.add(lm);
        if (!has_lines and unplaced_marker == null and collapse_top and collapse_bottom and content_h == 0 and forced_content_height == null and b.style.min_height == .auto and (ratio_h orelse 0) == 0) {
            var through = own_top;
            through.add(b.margin.bottom);
            result.top_strut = through;
            result.bottom_strut = through;
            result.collapses_through = true;
            b.height = b.border.vertical() + b.padding.vertical();
            return null;
        }
        return content_h;
    }

    /// Lays out block-level children. Returns the content height, or null
    /// when the margins collapse through the box (`result` is then final).
    pub fn blockContent(f: *const BlockFlow, result: *FlowResult) Allocator.Error!?LU {
        const ctx = f.ctx;
        const b = f.b;
        const content_w = f.content_w;
        const content_x = f.content_x;
        const content_y = f.content_y;
        const my_ox = f.my_ox;
        const my_oy = f.my_oy;
        const collapse_top = f.collapse_top;
        const collapse_bottom = f.collapse_bottom;
        const quirky_container = f.quirky_container;
        var content_h: LU = 0;
        var cursor: LU = 0; // relative to content top
        var strut: Strut = .{};
        var at_top = collapse_top;
        var top_strut = f.own_top;
        var last_child_bottom: LU = 0;
        var any_content = false;
        var child = b.first_child;
        // Marker for a list item whose first child is a block: hand it to the first IFC.
        var pending_marker: ?*Box = if (b.marker != null and b.style.list_style_position == .outside) b.marker else null;
        while (child) |c| : (child = c.next_sibling) {
            if (f.legend != null and c == f.legend.?) continue;
            if (c.isOutOfFlow()) {
                const y = cursor + (if (at_top) @as(LU, 0) else strut.resolve());
                try ctx.recordStaticPosition(c, b, content_x, content_y + y);
                continue;
            }
            if (c.isFloat()) {
                const y_rel = content_y + cursor + (if (at_top) @as(LU, 0) else strut.resolve());
                try layoutFloat(ctx, c, .{ .w = content_w, .left = my_ox + content_x }, my_oy + y_rel, .{ my_ox, my_oy });
                continue;
            }
            if (pending_marker) |pm| {
                if (firstInlineContainer(c)) |ic| {
                    try ctx.markers.put(ctx.arena, ic, pm);
                    pending_marker = null;
                }
            }
            f.tentativePosition(c, strut, at_top, cursor);
            // At the start of a quirky container (directly, or through
            // collapsing ancestors), quirky top margins are ignored.
            const child_qs = at_top and !any_content and (quirky_container or (f.quirky_start and collapse_top));
            const r = try layoutBlockLevelFlow(ctx, c, content_w, child_qs);
            ctx.next_child = null;
            c.laid_out = true;
            c.x = content_x + c.margin.left;
            if (r.collapses_through) {
                strut.merge(r.top_strut);
                // Position: as if it had a bottom border (CSS 2.1 8.3.1).
                c.y = content_y + cursor + (if (at_top) @as(LU, 0) else strut.resolve()) + 0;
                if (at_top) {
                    // Still collapsing with the parent's top.
                }
                c.y -= c.margin.top;
                c.y += c.margin.top;
                continue;
            }
            strut.merge(r.top_strut);
            if (at_top) {
                top_strut.merge(strut);
                strut = .{};
                at_top = false;
                c.y = content_y + cursor;
            } else {
                cursor += strut.resolve();
                strut = .{};
                c.y = content_y + cursor;
            }
            // Clearance: below the floats on the cleared side(s).
            if (c.style.clear != .none) if (ctx.space.?.clearance(c.style.clear)) |cy| {
                c.y = @max(c.y, cy - my_oy);
            };
            // A BFC root (table, overflow, ...) must not overlap floats.
            if (c.establishesBfc() and !ctx.space.?.isEmpty()) try avoidFloats(ctx, c, content_w, my_ox + content_x, my_ox, my_oy);
            // c.y is the border-box top; FlowResult struts include its own margin-top.
            cursor = c.y - content_y + c.height;
            strut = r.bottom_strut;
            any_content = true;
            last_child_bottom = cursor;
            if (b.first_baseline == null) {
                if (c.first_baseline) |fb| b.first_baseline = c.y + fb;
            }
            if (c.last_baseline) |lb| b.last_baseline = c.y + lb;
        }
        var marker_h: LU = 0;
        if (pending_marker) |pm| marker_h = try placeMarkerWithoutLines(ctx, b, pm, content_y);

        if (marker_h == 0 and !any_content and at_top and collapse_bottom and f.forced_content_height == null and b.style.min_height == .auto and (specifiedContentHeight(b, f.cb_h) orelse 0) == 0 and (f.ratio_h orelse 0) == 0) {
            // Empty box: margins collapse through.
            var through = top_strut;
            through.merge(strut);
            through.add(b.margin.bottom);
            result.top_strut = through;
            result.bottom_strut = through;
            result.collapses_through = true;
            b.height = b.border.vertical() + b.padding.vertical();
            return null;
        }
        result.top_strut = top_strut;
        if (collapse_bottom) {
            var bottom = strut;
            bottom.append(b.margin.bottom, b.style.margin_bottom_quirk);
            result.bottom_strut = bottom;
            content_h = cursor;
        } else {
            content_h = cursor + (if (quirky_container) strut.resolveQuirkyContainer() else strut.resolve());
            var bottom: Strut = .{};
            bottom.append(b.margin.bottom, b.style.margin_bottom_quirk);
            result.bottom_strut = bottom;
        }
        if (!any_content and at_top) {
            // Margins of empty children collapsed with our top margin.
            result.top_strut = top_strut;
            result.top_strut.merge(strut);
        }
        content_h = @max(content_h, marker_h);
        return content_h;
    }

    /// Sets Ctx.next_child to child `c`'s tentative border-box position
    /// (below the floats it clears), for floats inside it.
    fn tentativePosition(f: *const BlockFlow, c: *Box, strut: Strut, at_top: bool, cursor: LU) void {
        var tent = strut;
        tent.merge(leadingMargin(c, f.content_w));
        var child_y = if (at_top) f.content_y else f.content_y + cursor + tent.resolve();
        if (c.style.clear != .none) if (f.ctx.space.?.clearance(c.style.clear)) |cy| {
            child_y = @max(child_y, cy - f.my_oy);
        };
        f.ctx.next_child = .{ .cb_x = f.my_ox + f.content_x, .y = f.my_oy + child_y };
    }
};

/// The amounts trimmed by text-box-trim at the start and end (px from
/// the line box edges to the text-box-edge metrics of the root font).
fn textBoxTrims(ctx: *Ctx, b: *Box, ifc: *const inline_mod.InlineLayout) Allocator.Error![2]LU {
    const s = b.style;
    const f = try ctx.fontFor(s);
    const first = ifc.lines[0];
    const last = ifc.lines[ifc.lines.len - 1];
    const edge = s.text_box_edge;
    const over: v.TextEdge = if (edge.auto) .text else edge.over;
    const under: v.TextEdge = if (edge.auto) .text else (edge.under orelse (if (edge.over == .text) .text else .alphabetic));
    const metricAbove = struct {
        fn get(fi: *const FontInfo, e: v.TextEdge) LU {
            return switch (e) {
                .cap => unit.fromPx(fi.raw.cap_height),
                .ex => unit.fromPx(fi.raw.x_height),
                .alphabetic => 0,
                .text, .ideographic, .ideographic_ink => fi.ascent,
            };
        }
    }.get;
    var trims: [2]LU = .{ 0, 0 };
    if (s.text_box_trim == .trim_start or s.text_box_trim == .trim_both) {
        const over_y = first.baseline - metricAbove(f, over);
        trims[0] = @max(0, over_y - first.top);
    }
    if (s.text_box_trim == .trim_end or s.text_box_trim == .trim_both) {
        const under_y = if (under == .alphabetic) last.baseline else last.baseline + f.descent;
        trims[1] = @max(0, last.top + last.height - under_y);
    }
    return trims;
}

/// Moves a block container's in-flow content down by `dy`.
pub fn shiftContent(b: *Box, dy: LU) void {
    if (b.ifc) |ifc| {
        for (ifc.fragments) |*f| {
            f.rect.y += dy;
            f.baseline += dy;
        }
        for (ifc.lines) |*l| {
            l.top += dy;
            l.baseline += dy;
        }
    }
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.isOutOfFlow() or ch.kind == .text or ch.kind == .inline_box) continue;
        ch.y += dy;
    }
    if (b.first_baseline) |*fb| fb.* += dy;
    if (b.last_baseline) |*lb| lb.* += dy;
}

/// Lays out a float and places it in the current exclusion space at or
/// below `y_min` (BFC coordinates), within the containing block content
/// range starting at `cb_left` (BFC) with width `cb_w`. Its position is
/// stored relative to the box whose BFC origin is (`ox`, `oy`).
/// `cb`: the containing block's width and left edge; `origin`: the
/// formatting context's offset.
pub fn layoutFloat(ctx: *Ctx, c: *Box, cb: struct { w: LU, left: LU }, y_min: LU, origin: [2]LU) Allocator.Error!void {
    const cb_w = cb.w;
    const cb_left = cb.left;
    const ox = origin[0];
    const oy = origin[1];
    try layoutAtomicInline(ctx, c, cb_w);
    const w = c.margin.left + c.width + c.margin.right;
    const h = c.margin.top + c.height + c.margin.bottom;
    const p = try ctx.space.?.place(ctx.arena, .{ .box = c, .side = c.style.float, .w = w, .h = h }, y_min, cb_left, cb_left + cb_w);
    c.x = p.x - ox + c.margin.left;
    c.y = p.y - oy + c.margin.top;
    c.laid_out = true;
}

/// Moves (and, for auto widths, narrows) a BFC root so that its border box
/// does not overlap floats.
fn avoidFloats(ctx: *Ctx, c: *Box, cb_w: LU, cb_left: LU, ox: LU, oy: LU) Allocator.Error!void {
    const space = ctx.space.?;
    const cb_right = cb_left + cb_w;
    var y = oy + c.y;
    var guard: usize = 0;
    while (guard < 100) : (guard += 1) {
        const o = space.opportunity(y, y + c.height, cb_left, cb_right);
        if (o.left == cb_left and o.right == cb_right) break;
        const auto_w = c.style.width == .auto and (c.kind == .block_flow or c.kind == .table);
        if (auto_w and o.width() < cb_w and o.width() > 0) {
            // Lay out again in the space beside the floats.
            _ = try layoutBlockLevelFlow(ctx, c, o.width(), false);
        }
        const need = c.width + @max(c.margin.left, 0) + @max(c.margin.right, 0);
        if (need <= o.width() or (c.style.margin_left == .auto and c.width <= o.width())) {
            const both_auto = c.style.margin_left == .auto and c.style.margin_right == .auto;
            const x = if (both_auto) o.left + @divTrunc(o.width() - c.width, 2) else o.left + c.margin.left;
            c.x = x - ox;
            // Used margins fill the containing block around the box (as
            // getComputedStyle reports them).
            c.margin.left = x - cb_left;
            c.margin.right = cb_right - (x + c.width);
            break;
        }
        y = space.nextBottom(y) orelse break;
    }
    c.y = y - oy;
}

/// Margins that collapse through the top of `c` (its own and its first
/// in-flow descendants' when nothing separates them), resolved before layout.
fn leadingMargin(c: *Box, cb_w: LU) Strut {
    var s: Strut = .{};
    var cur: *Box = c;
    var guard: usize = 0;
    while (guard < 64) : (guard += 1) {
        const mt: LU = switch (cur.style.margin_top) {
            .px => |p| unit.fromPx(p),
            .percent => |p| unit.fromPx(unit.toPx(cb_w) * p / 100),
            else => 0,
        };
        s.append(mt, cur.style.margin_top_quirk);
        if (cur.kind != .block_flow or cur.children_inline or cur.establishesBfc()) break;
        if (cur.style.border_top_style != .none and cur.style.border_top_width > 0) break;
        switch (cur.style.padding_top) {
            .px => |p| if (p != 0) break,
            .percent => |p| if (p != 0) break,
            else => {},
        }
        var ch = cur.first_child;
        while (ch) |x| : (ch = x.next_sibling) {
            if (!x.isOutOfFlow() and !x.isFloat()) break;
        }
        cur = ch orelse break;
    }
    return s;
}

/// A list item without line boxes: its outside marker sits at the content
/// top, and the item is at least as tall as the marker's line (Blink
/// PositionListMarkerWithoutLineBoxes). Returns the marker's block size.
fn placeMarkerWithoutLines(ctx: *Ctx, b: *Box, m: *Box, content_y: LU) Allocator.Error!LU {
    const f = try ctx.fontFor(m.style);
    const lh = inline_mod.lineHeightLU(f, m.style);
    m.x = b.border.left + b.padding.left + m.margin.left;
    m.y = content_y;
    m.laid_out = true;
    return lh;
}

/// The first legend child of a fieldset (if not floated or positioned).
pub fn renderedLegend(fieldset: *Box) ?*Box {
    var c = fieldset.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.isTag(.legend) and !ch.isOutOfFlow() and ch.style.float == .none) return ch;
    }
    return null;
}

fn firstInlineContainer(b: *Box) ?*Box {
    if (b.kind != .block_flow) return null;
    if (b.children_inline) return b;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.isOutOfFlow()) continue;
        return firstInlineContainer(ch);
    }
    return null;
}

/// Lays out a table cell (or other block container) whose width is already set.
/// Lays out a multi-column container's content as one column (normal flow).
pub fn layoutMulticolFlow(ctx: *Ctx, b: *Box) !void {
    const saved = ctx.multicol_inner;
    ctx.multicol_inner = b;
    defer ctx.multicol_inner = saved;
    _ = try layoutBlockContents(ctx, b, null);
}
