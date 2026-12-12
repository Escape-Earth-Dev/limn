//! The vertical metrics of a line (line height, baseline, vertical-align)
//! and its fragments.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ComputedStyle = @import("../style/computed.zig").ComputedStyle;
const unit = @import("unit.zig");
const LU = unit.LU;
const Rect = unit.Rect;
const Box = @import("box.zig").Box;
const layout = @import("layout.zig");
const Ctx = layout.Ctx;
const FontInfo = layout.FontInfo;
const LineState = @import("inline_line.zig").LineState;
const placing = @import("inline_place.zig");
const BoxInLine = placing.BoxInLine;
const Placed = placing.Placed;
const breaking = @import("inline_break.zig");
const startEdge = breaking.startEdge;
const endEdge = breaking.endEdge;
const needsBoxFragment = @import("inline.zig").needsBoxFragment;

/// A line's extent above and below its baseline, and the tallest top- or
/// bottom-aligned atomic inline on it.
const Extent = struct { ascent: LU, descent: LU, top_aligned: LU };

/// The vertical metrics and baseline shifts of the line's inline boxes
/// (in order, parents first).
pub fn resolveBoxMetrics(st: *LineState, root_style: *const ComputedStyle) Allocator.Error!void {
    const ctx = st.ctx;
    const boxes = st.line_boxes.items;
    for (boxes) |*bx| {
        const bst = st.sty(bx.box.style);
        const f = try ctx.fontFor(bst);
        const m = boxMetrics(f, bst);
        bx.ascent = m.ascent;
        bx.descent = m.descent;
        const parent_shift: LU = if (bx.parent) |pi| boxes[pi].shift else 0;
        const parent_style = if (bx.parent) |pi| st.sty(boxes[pi].box.style) else root_style;
        bx.shift = parent_shift + try baselineShift(ctx, bst, parent_style, m.ascent, m.descent);
        if (ctx.quirks and quirksHasEdges(bx)) {
            bx.has_metrics = true;
            bx.has_text_metrics = true;
        }
    }
}

/// The extent of the line around its baseline: of its text, atomic
/// inlines, inline boxes and outside marker.
pub fn lineExtent(st: *LineState, root_style: *const ComputedStyle, root_m: Metrics, line_is_empty: bool, marker_placed: ?Placed) Allocator.Error!Extent {
    const ctx = st.ctx;
    const boxes = &st.line_boxes;
    var max_asc: LU = 0;
    var max_desc: LU = 0;
    // Quirks mode line height quirk: inline boxes (including the root)
    // only contribute their strut when they directly contain text, have
    // inline-axis margins/borders/padding, or hold a forced break while
    // they have no other metrics on the line.
    const quirks = ctx.quirks;
    var root_has_metrics = false;
    var root_has_text_metrics = false;
    if (!line_is_empty and !quirks) {
        max_asc = root_m.ascent;
        max_desc = root_m.descent;
    }
    // Text and inline boxes contribute when they have content.
    var top_aligned_max: LU = 0;
    for (st.line_placed.items) |*pl| {
        switch (pl.kind) {
            .text, .br => {
                if (line_is_empty) continue;
                if (quirks and pl.kind == .text and pl.e <= pl.a) continue;
                if (quirks) {
                    const had_metrics = if (pl.parent) |pi| boxes.items[pi].has_metrics else root_has_metrics;
                    const had_text = if (pl.parent) |pi| boxes.items[pi].has_text_metrics else root_has_text_metrics;
                    markQuirksMetrics(boxes.items, pl.parent, &root_has_metrics);
                    if (pl.kind == .br and had_metrics) {
                        pl.no_metrics = !had_text;
                        continue;
                    }
                    if (pl.parent) |pi| boxes.items[pi].has_text_metrics = true else root_has_text_metrics = true;
                }
                var shift: LU = 0;
                var m = root_m;
                if (pl.parent) |pi| {
                    shift = boxes.items[pi].shift;
                    m = .{ .ascent = boxes.items[pi].ascent, .descent = boxes.items[pi].descent };
                }
                // With line-height: normal, fonts used for fallback
                // characters enlarge the box (Blink AccumulateUsedFonts).
                if (pl.kind == .text and pl.e > pl.a and st.sty(pl.box.style).line_height == .normal) {
                    if (ctx.fallbackMetrics(try ctx.fontFor(st.sty(pl.box.style)), st.fonts[pl.a..pl.e])) |fm| {
                        m.ascent = @max(m.ascent, fm.ascent);
                        m.descent = @max(m.descent, fm.descent);
                        if (pl.parent) |pi| {
                            boxes.items[pi].ascent = m.ascent;
                            boxes.items[pi].descent = m.descent;
                        }
                    }
                }
                max_asc = @max(max_asc, m.ascent - shift);
                max_desc = @max(max_desc, m.descent + shift);
                if (quirks) continue;
                // Ancestor boxes containing text also contribute.
                var p = pl.parent;
                while (p) |pi| : (p = boxes.items[pi].parent) {
                    max_asc = @max(max_asc, boxes.items[pi].ascent - boxes.items[pi].shift);
                    max_desc = @max(max_desc, boxes.items[pi].descent + boxes.items[pi].shift);
                }
            },
            .atomic, .marker => {
                const bm = atomicMetrics(pl.box);
                const parent_shift: LU = if (pl.parent) |pi| boxes.items[pi].shift else 0;
                const parent_style = if (pl.parent) |pi| boxes.items[pi].box.style else root_style;
                const va = pl.box.style.vertical_align;
                if (va == .top or va == .bottom) {
                    top_aligned_max = @max(top_aligned_max, bm.ascent + bm.descent);
                    continue;
                }
                const shift = parent_shift + try baselineShift(ctx, pl.box.style, parent_style, bm.ascent, bm.descent);
                max_asc = @max(max_asc, bm.ascent - shift);
                max_desc = @max(max_desc, bm.descent + shift);
                if (quirks) {
                    markQuirksMetrics(boxes.items, pl.parent, &root_has_metrics);
                    // An inside list marker is an inline box with text.
                    if (pl.kind == .marker and pl.parent == null) {
                        max_asc = @max(max_asc, root_m.ascent);
                        max_desc = @max(max_desc, root_m.descent);
                        root_has_text_metrics = true;
                    }
                    continue;
                }
                var p = pl.parent;
                while (p) |pi| : (p = boxes.items[pi].parent) {
                    max_asc = @max(max_asc, boxes.items[pi].ascent - boxes.items[pi].shift);
                    max_desc = @max(max_desc, boxes.items[pi].descent + boxes.items[pi].shift);
                }
            },
        }
    }
    // In standards mode every inline box on a non-empty line contributes
    // its strut, even when empty; in quirks mode only those with
    // inline-axis edges do.
    for (boxes.items) |bx| {
        if (line_is_empty) break;
        if (quirks) {
            if (!quirksHasEdges(&bx)) continue;
        }
        max_asc = @max(max_asc, bx.ascent - bx.shift);
        max_desc = @max(max_desc, bx.descent + bx.shift);
    }
    if (marker_placed) |mp| if (mp.box.ext().marker_image == null and !quirks) {
        // Blink lays out the outside marker on its own line box and
        // shifts the content down (by whole pixels) when the marker's
        // baseline is lower than the first line's.
        const m_asc = boxMetrics(try ctx.fontFor(mp.box.style), mp.box.style).ascent;
        if (m_asc > max_asc) max_asc += @divTrunc(m_asc - max_asc + 63, 64) * 64;
    } else {
        const bm = atomicMetrics(mp.box);
        max_asc = @max(max_asc, bm.ascent);
        max_desc = @max(max_desc, bm.descent);
        // Quirks mode: an outside marker gives the line box its strut.
        if (quirks) {
            max_asc = @max(max_asc, root_m.ascent);
            max_desc = @max(max_desc, root_m.descent);
        }
    };
    return .{ .ascent = max_asc, .descent = max_desc, .top_aligned = top_aligned_max };
}

/// The fragments of the line's text, forced breaks and atomic inlines
/// (and the positions of the atomic inlines), with the line's content
/// box at (ox, oy).
pub fn placedFragments(st: *LineState, ox: LU, oy: LU, baseline: LU, line_height: LU, root_style: *const ComputedStyle) !void {
    const ctx = st.ctx;
    const arena = st.scratch;
    const boxes = st.line_boxes.items;
    for (st.line_placed.items) |pl| {
        switch (pl.kind) {
            .text => {
                const f = try ctx.fontFor(st.sty(pl.box.style));
                const shift: LU = if (pl.parent) |pi| boxes[pi].shift else 0;
                const bl = baseline + shift;
                var dstart: u32 = 0;
                var dend: u32 = 0;
                // DOM range of the visible characters (zero-width ones at
                // the ends, like U+200B, don't count).
                var va = pl.a;
                var ve = pl.e;
                while (ve > va and st.advances[ve - 1] == 0) ve -= 1;
                while (va < ve and st.advances[va] == 0) va += 1;
                if (ve > va) {
                    dstart = st.map[va].offset;
                    const last = st.map[ve - 1];
                    dend = last.offset + (if (st.text[ve - 1] >= 0x10000) @as(u32, 2) else 1);
                }
                try st.frags.append(arena, .{
                    .kind = .text,
                    .box = pl.box,
                    .rect = .{ .x = ox + pl.x, .y = oy + bl - f.ascent, .w = pl.w, .h = f.ascent + f.descent },
                    .baseline = oy + bl,
                    .text = st.text[pl.a..pl.e],
                    .advances = st.advances[pl.a..pl.e],
                    .fonts = st.fonts[pl.a..pl.e],
                    .dom_start = dstart,
                    .dom_end = dend,
                    .font = f,
                    .style = if (st.first_line and st.first_line_styles != null) st.sty(pl.box.style) else null,
                    .reversed = pl.reversed,
                    .line = st.line_index,
                    .order = @intCast(pl.item),
                });
            },
            .br => {
                const f = try ctx.fontFor(pl.box.style);
                const shift: LU = if (pl.parent) |pi| boxes[pi].shift else 0;
                const bl = baseline + shift;
                const asc: LU = if (pl.no_metrics) 0 else f.ascent;
                const desc: LU = if (pl.no_metrics) 0 else f.descent;
                try st.frags.append(arena, .{
                    .kind = .line_break,
                    .box = pl.box,
                    .rect = .{ .x = ox + pl.x, .y = oy + bl - asc, .w = 0, .h = asc + desc },
                    .baseline = oy + bl,
                    .line = st.line_index,
                    .order = @intCast(pl.item),
                });
            },
            .atomic, .marker => {
                const bm = atomicMetrics(pl.box);
                const parent_shift: LU = if (pl.parent) |pi| boxes[pi].shift else 0;
                const parent_style = if (pl.parent) |pi| boxes[pi].box.style else root_style;
                const top: LU = switch (pl.box.style.vertical_align) {
                    .top => st.y,
                    .bottom => st.y + line_height - (bm.ascent + bm.descent),
                    else => blk: {
                        const shift = parent_shift + try baselineShift(ctx, pl.box.style, parent_style, bm.ascent, bm.descent);
                        break :blk baseline + shift - bm.ascent;
                    },
                };
                pl.box.x = ox + pl.x + pl.box.margin.left;
                pl.box.y = oy + top + pl.box.margin.top;
                pl.box.laid_out = true;
                try st.frags.append(arena, .{
                    .kind = if (pl.kind == .marker) .marker else .atomic,
                    .box = pl.box,
                    .rect = .{ .x = pl.box.x, .y = pl.box.y, .w = pl.box.width, .h = pl.box.height },
                    .baseline = oy + baseline,
                    .line = st.line_index,
                    .order = @intCast(pl.item),
                });
            },
        }
    }
}

/// The fragments of the line's inline boxes (`line_width`: where those
/// still open at its end end).
pub fn inlineBoxFragments(st: *LineState, ox: LU, oy: LU, baseline: LU, line_width: LU, line_is_empty: bool) !void {
    for (st.line_boxes.items) |bx| {
        const end_x = if (bx.closed) bx.end_x else line_width;
        const bl = baseline + bx.shift;
        const b = bx.box;
        const bf = try st.ctx.fontFor(b.style);
        const frag_x = if (bx.has_start) bx.start_x else 0;
        // On an empty line, inline boxes collapse to zero height at the line top.
        const rect: Rect = if (line_is_empty)
            .{ .x = ox + frag_x, .y = oy + st.y + st.pending_bottom, .w = end_x - frag_x, .h = 0 }
        else
            .{
                .x = ox + frag_x,
                .y = oy + bl - bf.ascent - b.padding.top - b.border.top,
                .w = end_x - frag_x,
                .h = bf.ascent + bf.descent + b.padding.vertical() + b.border.vertical(),
            };
        try st.frags.append(st.scratch, .{
            .kind = .inline_box,
            .box = b,
            .rect = rect,
            .baseline = oy + bl,
            .has_start = bx.has_start,
            .has_end = bx.closed,
            .culled = !needsBoxFragment(b),
            .line = st.line_index,
            .order = if (bx.has_start) bx.order else 0,
        });
    }
}

const Metrics = struct { ascent: LU, descent: LU };

/// Quirks mode: an inline box with inline-axis margins/borders/padding on
/// this line always contributes its strut.
fn quirksHasEdges(bx: *const BoxInLine) bool {
    return (bx.has_start and startEdge(bx.box) != 0) or (bx.has_end and endEdge(bx.box) != 0);
}

/// Quirks mode: content placed in box `parent` gives it (and its ancestors,
/// once it closes) metrics on this line.
fn markQuirksMetrics(boxes: []BoxInLine, parent: ?usize, root: *bool) void {
    root.* = true;
    var p = parent;
    while (p) |pi| : (p = boxes[pi].parent) boxes[pi].has_metrics = true;
}

/// Ascent/descent of an inline box including half-leading (Blink's floor rule).
pub fn boxMetrics(f: *const FontInfo, style: *const ComputedStyle) Metrics {
    const content = f.ascent + f.descent;
    const lh = lineHeightLU(f, style);
    const leading = lh - content;
    const asc_leading = unit.floor(@divTrunc(leading, 2));
    return .{ .ascent = f.ascent + asc_leading, .descent = f.descent + (leading - asc_leading) };
}

pub fn lineHeightLU(f: *const FontInfo, style: *const ComputedStyle) LU {
    return switch (style.line_height) {
        .normal => f.line_spacing,
        // Blink: a percentage of the font size rounded to LayoutUnit, truncated.
        .number => |n| unit.fromPx(unit.toPx(unit.fromPxRound(style.font_size)) * n),
        .px => |p| unit.fromPxRound(p),
    };
}

pub fn atomicMetrics(bx: *const Box) Metrics {
    const h = bx.margin.top + bx.height + bx.margin.bottom;
    if (bx.kind == .marker) {
        const asc = bx.first_baseline orelse bx.height;
        return .{ .ascent = asc, .descent = bx.height - asc };
    }
    const baseline = layout.atomicBaseline(bx);
    const asc = bx.margin.top + baseline;
    return .{ .ascent = asc, .descent = h - asc };
}

/// Baseline shift (positive = down) for vertical-align relative to the parent.
fn baselineShift(ctx: *Ctx, style: *const ComputedStyle, parent_style: *const ComputedStyle, ascent: LU, descent: LU) Allocator.Error!LU {
    return switch (style.vertical_align) {
        .baseline, .top, .bottom => 0,
        .sub => unit.fromPx(parent_style.font_size / 5 + 1),
        .super => -unit.fromPx(parent_style.font_size / 3 + 1),
        .px => |p| -unit.fromPx(p),
        .percent => |pc| blk: {
            const pf = try ctx.fontFor(style);
            const lh = lineHeightLU(pf, style);
            break :blk -unit.mulF(lh, pc / 100);
        },
        .calc => |n| blk: {
            const pf = try ctx.fontFor(style);
            const lh = lineHeightLU(pf, style);
            break :blk -unit.fromPx(@floatCast(@import("../css/numeric.zig").evalComputed(n.*, unit.toPx(lh))));
        },
        .middle => blk: {
            const pf = try ctx.fontFor(parent_style);
            // Box center at parent baseline - x-height/2.
            const half_x = unit.fromPx(pf.x_height / 2);
            const center_from_baseline = @divTrunc(ascent - descent, 2);
            break :blk center_from_baseline - half_x;
        },
        .baseline_middle => @divTrunc(ascent - descent, 2),
        .text_top => blk: {
            const pf = try ctx.fontFor(parent_style);
            break :blk ascent - pf.ascent;
        },
        .text_bottom => blk: {
            const pf = try ctx.fontFor(parent_style);
            break :blk pf.descent - descent;
        },
    };
}
