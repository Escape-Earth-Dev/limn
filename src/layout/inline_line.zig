//! Line breaking of an inline formatting context: LineState goes through its
//! items line by line. Where a line ends is in inline_break.zig; its content
//! is placed in inline_place.zig and given vertical metrics and fragments in
//! inline_metrics.zig.

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("../css/values.zig");
const ComputedStyle = @import("../style/computed.zig").ComputedStyle;
const unit = @import("unit.zig");
const text_mod = @import("../text.zig");
const LU = unit.LU;
const Rect = unit.Rect;
const Box = @import("box.zig").Box;
const layout = @import("layout.zig");
const Ctx = layout.Ctx;
const inline_mod = @import("inline.zig");
const Item = inline_mod.Item;
const DomPos = inline_mod.DomPos;
const Fragment = inline_mod.Fragment;
const Line = inline_mod.Line;
const FirstLine = inline_mod.FirstLine;
const needsBoxFragment = inline_mod.needsBoxFragment;
const breaking = @import("inline_break.zig");
const placing = @import("inline_place.zig");
const BoxInLine = placing.BoxInLine;
const Placed = placing.Placed;
const Pen = placing.Pen;
const line_metrics = @import("inline_metrics.zig");
const boxMetrics = line_metrics.boxMetrics;
const atomicMetrics = line_metrics.atomicMetrics;

pub const LineState = struct {
    ctx: *Ctx,
    /// Temporary memory (lines, fragments and per-line lists until the
    /// result is copied out).
    scratch: Allocator,
    container: *Box,
    items: []Item,
    text: []const u21,
    /// The same buffer, writable (soft hyphens shown as hyphens).
    text_mut: []u21,
    advances: []f32,
    fonts: []text_mod.FontId,
    map: []const DomPos,
    collapsible: []const bool,
    can_break: []bool,
    avail: LU,
    content_x: LU,
    content_y: LU,
    /// Content box left edge and width ignoring floats.
    base_x: LU = 0,
    base_avail: LU = 0,
    /// The container's border-box origin in its BFC (for floats).
    ox: LU = 0,
    oy: LU = 0,

    frags: std.ArrayList(Fragment) = .empty,
    lines: std.ArrayList(Line) = .empty,
    y: LU = 0,
    first_baseline: ?LU = null,
    last_baseline: ?LU = null,
    line_index: u32 = 0,
    /// No newline in text[nl_from..nl_at] and one at nl_at (or the end):
    /// kept from line to line (see newlineFrom).
    nl_from: u32 = 1,
    nl_at: u32 = 0,
    first_line: bool = true,
    /// The previous line ended with a forced break.
    after_forced: bool = false,
    /// The container's top margin can collapse with a leading block-in-inline.
    collapse_top: bool = false,
    has_content: bool = false,
    leading_margin: ?LU = null,
    pending_bottom: LU = 0,
    /// Inline boxes open at the start of the current line (continued from the previous line).
    open_stack: std.ArrayList(*Box) = .empty,
    /// ::first-line styles (the first line is shaped with them; the other
    /// lines use `rest_advances`/`rest_fonts`).
    first_line_styles: ?*const FirstLine = null,
    rest_advances: []f32 = &.{},
    rest_fonts: []text_mod.FontId = &.{},
    /// The text has a tab (measure() then adds everything up each time:
    /// tabs get their advances from where they are on the line).
    has_tab: bool = false,
    /// The text has a right-to-left character (bidi.Type.r).
    has_rtl: bool = true,
    /// measure() carried on from call to call for a line starting at
    /// (mc_item, mc_pos), for `p` going forward: the items before mc_i
    /// add mc_w whatever `p` at or after mc_p is.
    mc_valid: bool = false,
    mc_item: usize = 0,
    mc_pos: u32 = 0,
    mc_p: u32 = 0,
    mc_i: usize = 0,
    mc_w: LU = 0,
    /// The advances of text[ms_a..ms_e] of item ms_item added up (in order).
    ms_item: usize = std.math.maxInt(usize),
    ms_a: u32 = 0,
    ms_e: u32 = 0,
    ms_sum: f32 = 0,
    /// buildLine()'s lists (kept from line to line).
    line_boxes: std.ArrayList(BoxInLine) = .empty,
    line_placed: std.ArrayList(Placed) = .empty,
    line_oofs: std.ArrayList(*Box) = .empty,
    line_chain: std.ArrayList(*Box) = .empty,

    /// A box's style on the current line (with ::first-line applied).
    pub fn sty(st: *const LineState, s: *const ComputedStyle) *const ComputedStyle {
        if (!st.first_line) return s;
        const f = st.first_line_styles orelse return s;
        return f.get(s);
    }

    fn itemPos(it: Item) u32 {
        return it.start;
    }

    pub fn textIndent(st: *LineState) LU {
        const ti = st.container.style.rare.text_indent;
        // The first line (and with each-line, lines after a forced break)
        // are indented; hanging inverts which lines are.
        const indented = st.first_line or (ti.each_line and st.after_forced);
        if (indented == ti.hanging) return 0;
        return layout.resolveLength(ti.len, st.avail);
    }

    pub fn run(st: *LineState) !void {
        var item_i: usize = 0;
        var pos: u32 = 0;
        st.base_x = st.content_x;
        st.base_avail = st.avail;
        st.ox = st.ctx.origin_x;
        st.oy = st.ctx.origin_y;
        while (item_i < st.items.len) {
            const start_item = item_i;
            const start_pos = pos;
            // (A new line, and the advances may be other ones.)
            st.mc_valid = false;
            // Floats before any content of this line are placed at its top.
            try st.placeLeadingFloats(start_item, start_pos);
            st.fitLineBesideFloats();
            var brk = try st.findBreak(start_item, start_pos);
            // A float met inside the line goes on this line when it fits next
            // to the content before it (the line is then broken again).
            var refit: usize = 0;
            outer: while (refit < 20) : (refit += 1) {
                const space = st.ctx.space orelse break;
                if (st.ctx.intrinsic_pass) break;
                var i = start_item;
                floats: while (i < brk.item and i < st.items.len) : (i += 1) {
                    const it = st.items[i];
                    if (it.kind != .float or space.contains(it.box)) continue :floats;
                    try layout.layoutAtomicInline(st.ctx, it.box, st.base_avail);
                    const fw = it.box.margin.left + it.box.width + it.box.margin.right;
                    if ((try st.measure(start_item, start_pos, it.start)) + fw > st.avail) break :outer;
                    // A float that can't be placed at the line's top (e.g.
                    // below an earlier float's top) goes after the line.
                    const fh = it.box.margin.top + it.box.height + it.box.margin.bottom;
                    const line_top = st.oy + st.content_y + st.y;
                    if (space.findTop(fw, fh, line_top, st.ox + st.base_x, st.ox + st.base_x + st.base_avail) > line_top) break :outer;
                    try st.placeFloat(it.box);
                    st.fitLineBesideFloats();
                    brk = try st.findBreak(start_item, start_pos);
                    continue :outer;
                }
                break;
            }
            // Content too wide for the room beside floats moves below them.
            var guard: usize = 0;
            while (guard < 100 and st.avail < st.base_avail) : (guard += 1) {
                if ((try st.measure(start_item, start_pos, brk.pos)) <= st.avail) break;
                const space = st.ctx.space orelse break;
                const next = space.nextBottom(st.oy + st.content_y + st.y) orelse break;
                st.y = next - st.oy - st.content_y;
                st.fitLineBesideFloats();
                brk = try st.findBreak(start_item, start_pos);
            }
            // Justified lines: all but the last line and lines ending in a forced break.
            const can_justify = !brk.forced and brk.block_in_inline == null and brk.next_item < st.items.len;
            try st.buildLine(start_item, start_pos, brk.item, brk.pos, can_justify);
            // Floats met inside the line go below it.
            try st.placeFloatsIn(start_item, brk.item);
            // <br clear>: the next line starts below the cleared floats.
            if (brk.item > 0 and brk.item <= st.items.len and st.items[brk.item - 1].kind == .forced_break) {
                const br = st.items[brk.item - 1].box;
                if (br.style.clear != .none) if (st.ctx.space) |space| if (space.clearance(br.style.clear)) |cy| {
                    st.y = @max(st.y, cy - st.oy - st.content_y);
                };
            }
            item_i = brk.next_item;
            pos = brk.next_pos;
            if (st.first_line and st.first_line_styles != null) {
                st.advances = st.rest_advances;
                st.fonts = st.rest_fonts;
            }
            st.first_line = false;
            st.after_forced = brk.forced;
            if (brk.block_in_inline) |bii| {
                try st.placeBlockInInline(bii);
                item_i += 1;
            }
        }
    }

    /// Narrows the line at the current offset to the room beside floats.
    fn fitLineBesideFloats(st: *LineState) void {
        st.content_x = st.base_x;
        st.avail = st.base_avail;
        const space = st.ctx.space orelse return;
        if (space.isEmpty() or st.ctx.intrinsic_pass) return;
        const top = st.oy + st.content_y + st.y;
        const left = st.ox + st.base_x;
        const o = space.opportunity(top, top, left, left + st.base_avail);
        st.content_x = o.left - st.ox;
        st.avail = @max(0, o.width());
    }

    fn placeFloat(st: *LineState, f: *Box) !void {
        const ctx = st.ctx;
        const space = ctx.space orelse return;
        if (ctx.intrinsic_pass or space.contains(f)) return;
        try layout.layoutFloat(ctx, f, .{ .w = st.base_avail, .left = st.ox + st.base_x }, st.oy + st.content_y + st.y, .{ st.ox, st.oy });
    }

    /// Places the float items before the first content at (item, pos).
    fn placeLeadingFloats(st: *LineState, item: usize, pos: u32) !void {
        var i = item;
        while (i < st.items.len) : (i += 1) {
            const it = st.items[i];
            switch (it.kind) {
                .float => try st.placeFloat(it.box),
                .open, .close, .out_of_flow, .wbr => {},
                .text => {
                    // Only collapsible spaces before the float.
                    var k = @max(it.start, pos);
                    while (k < it.end) : (k += 1) {
                        if (!st.collapsible[k]) return;
                    }
                },
                .atomic, .forced_break, .block_in_inline => return,
            }
        }
    }

    fn placeFloatsIn(st: *LineState, from: usize, to: usize) !void {
        var i = from;
        while (i < to and i < st.items.len) : (i += 1) {
            if (st.items[i].kind == .float) try st.placeFloat(st.items[i].box);
        }
    }

    // Measuring and line breaking (inline_break.zig).
    pub const measure = breaking.measure;
    pub const advanceSum = breaking.advanceSum;
    pub const measureFrom = breaking.measureFrom;
    pub const newlineFrom = breaking.newlineFrom;
    pub const fitsBroken = breaking.fitsBroken;
    pub const trimmedEnd = breaking.trimmedEnd;
    pub const isHangingSpace = breaking.isHangingSpace;
    pub const wrapsAt = breaking.wrapsAt;
    pub const hyphenWidthAt = breaking.hyphenWidthAt;
    pub const styleAt = breaking.styleAt;
    pub const measureString = breaking.measureString;
    pub const tabAdvance = breaking.tabAdvance;
    pub const textWidthAt = breaking.textWidthAt;
    pub const textWidth = breaking.textWidth;
    const findBreak = breaking.findBreak;
    pub const breakInWord = breaking.breakInWord;

    // A line's content (inline_place.zig, inline_metrics.zig).
    const justify = placing.justify;
    const reorderBidi = placing.reorderBidi;
    const placeItems = placing.placeItems;
    const resolveBoxMetrics = line_metrics.resolveBoxMetrics;
    const lineExtent = line_metrics.lineExtent;
    const placedFragments = line_metrics.placedFragments;
    const inlineBoxFragments = line_metrics.inlineBoxFragments;

    fn buildLine(st: *LineState, s_item: usize, s_pos: u32, e_item: usize, e_pos: u32, can_justify: bool) !void {
        const ctx = st.ctx;
        const arena = st.scratch;
        const boxes = &st.line_boxes;
        boxes.clearRetainingCapacity();
        const placed = &st.line_placed;
        placed.clearRetainingCapacity();
        // Boxes continued from the previous line.
        var parent: ?usize = null;
        for (st.open_stack.items) |ob| {
            try boxes.append(arena, .{ .box = ob, .start_x = 0, .has_start = false, .parent = parent });
            parent = boxes.items.len - 1;
        }
        const indent = st.textIndent();
        var pen: Pen = .{ .x = indent, .parent = parent };
        try st.placeItems(&pen, s_item, s_pos, e_item, e_pos);

        // Outside list marker on the first line of the list item.
        var marker_placed: ?Placed = null;
        if (st.first_line) {
            if (st.ctx.pendingMarker(st.container)) |m| {
                marker_placed = .{ .kind = .marker, .item = 0, .box = m, .x = m.margin.left + indent, .w = m.width, .parent = null };
                pen.has_content = true;
            }
        }

        var line_width = pen.x;
        const eff_align = effectiveAlign(st.container.style, !can_justify);
        if (eff_align == .justify and !ctx.intrinsic_pass and st.avail > line_width) {
            line_width += try st.justify(placed.items, boxes.items, st.avail - line_width);
        }
        // Bidi: reorder the line's pieces visually (lines without inline
        // box edges; explicit embeddings aren't supported).
        if (!ctx.intrinsic_pass and boxes.items.len == 0) try st.reorderBidi(placed, indent);
        // --- Vertical metrics.
        const root_style = st.sty(st.container.style);
        const root_m = boxMetrics(try ctx.fontFor(root_style), root_style);
        const line_is_empty = !pen.has_content;
        try st.resolveBoxMetrics(root_style);
        const extent = try st.lineExtent(root_style, root_m, line_is_empty, marker_placed);
        const line_height = if (line_is_empty) 0 else @max(extent.ascent + extent.descent, extent.top_aligned);
        if (!line_is_empty) {
            // A pending bottom margin of a preceding block-in-inline.
            st.y += st.pending_bottom;
            st.pending_bottom = 0;
            st.has_content = true;
        }

        const baseline = st.y + extent.ascent;

        // --- Horizontal alignment.
        const align_offset = if (ctx.intrinsic_pass) 0 else alignOffset(eff_align, st.avail - line_width, root_style.direction == .rtl);
        const ox = st.content_x + align_offset;
        const oy = st.content_y;

        // --- Fragments.
        try st.placedFragments(ox, oy, baseline, line_height, root_style);
        if (marker_placed) |mp| {
            const bm = atomicMetrics(mp.box);
            // The marker stays at the content edge even when floats shorten the line.
            mp.box.x = st.base_x + mp.x;
            mp.box.y = oy + baseline - bm.ascent;
            mp.box.laid_out = true;
            try st.frags.append(arena, .{
                .kind = .marker,
                .box = mp.box,
                .rect = .{ .x = mp.box.x, .y = mp.box.y, .w = mp.box.width, .h = mp.box.height },
                .baseline = oy + baseline,
                .line = st.line_index,
            });
        }
        try st.inlineBoxFragments(ox, oy, baseline, line_width, line_is_empty);

        // Boxes still open continue on the next line.
        st.open_stack.clearRetainingCapacity();
        {
            const chain = &st.line_chain;
            chain.clearRetainingCapacity();
            var p = pen.parent;
            while (p) |pi| : (p = boxes.items[pi].parent) try chain.append(arena, boxes.items[pi].box);
            std.mem.reverse(*Box, chain.items);
            try st.open_stack.appendSlice(arena, chain.items);
        }

        if (!line_is_empty) {
            if (st.first_baseline == null) st.first_baseline = oy + baseline;
            st.last_baseline = oy + baseline;
        }
        try st.lines.append(arena, .{ .top = oy + st.y, .height = line_height, .baseline = oy + baseline, .empty = line_is_empty });
        st.y += line_height;
        st.line_index += 1;
        for (st.line_oofs.items) |ob| try st.ctx.recordStaticPosition(ob, st.container, st.base_x, st.content_y + st.y);
    }

    fn placeBlockInInline(st: *LineState, blk: *Box) !void {
        const ctx = st.ctx;
        st.content_x = st.base_x;
        st.avail = st.base_avail;
        ctx.next_child = .{ .cb_x = st.ox + st.base_x, .y = st.oy + st.content_y + st.y + st.pending_bottom };
        // Zero-size fragments of the enclosing inline boxes before the block.
        const margins = try layout.layoutBlockInInline(ctx, blk, st.avail);
        ctx.next_child = null;
        // Block-in-inline margins collapse like block siblings: with a
        // preceding block-in-inline, or through the container's top edge.
        const top: LU = if (!st.has_content and st.collapse_top) blk: {
            st.leading_margin = margins.top;
            break :blk st.y;
        } else st.y + @max(st.pending_bottom, margins.top);
        st.pending_bottom = 0;
        blk.x = st.content_x + blk.margin.left;
        blk.y = st.content_y + top;
        blk.laid_out = true;
        const block_bottom = top + blk.height;
        st.has_content = true;
        const ln = st.line_index;
        // Enclosing inline boxes get a fragment covering the block (Blink's
        // block-in-inline); the block itself is a descendant fragment.
        const block_rect: Rect = .{ .x = blk.x, .y = blk.y, .w = blk.width, .h = blk.height };
        for (st.open_stack.items) |ob| {
            try st.frags.append(st.scratch, .{ .kind = .inline_box, .box = ob, .rect = block_rect, .has_start = false, .has_end = false, .culled = !needsBoxFragment(ob), .line = ln, .order = 0 });
        }
        try st.frags.append(st.scratch, .{ .kind = .atomic, .box = blk, .rect = block_rect, .line = ln, .order = 1 });
        st.line_index += 1;
        if (blk.last_baseline) |lb| st.last_baseline = blk.y + lb;
        if (st.first_baseline == null) {
            if (blk.first_baseline) |fb| st.first_baseline = blk.y + fb;
        }
        st.y = block_bottom;
        st.pending_bottom = margins.bottom;
    }
};

fn alignOffset(ta: v.TextAlign, free: LU, rtl: bool) LU {
    if (free <= 0) return 0;
    return switch (ta) {
        .right, ._webkit_right => free,
        .end => if (rtl) 0 else free,
        .start, .justify => if (rtl) free else 0,
        .center, ._webkit_center, ._internal_center => @divTrunc(free, 2),
        .left, .match_parent, ._webkit_left => 0,
    };
}

/// The alignment of a line: text-align, or text-align-last for the last
/// line of a paragraph (and lines before forced breaks).
fn effectiveAlign(s: *const ComputedStyle, last: bool) v.TextAlign {
    if (!last) return s.text_align;
    return switch (s.text_align_last) {
        .auto => if (s.text_align == .justify) .start else s.text_align,
        .start => .start,
        .end => .end,
        .left => .left,
        .right => .right,
        .center => .center,
        .justify => .justify,
        .match_parent => s.text_align,
    };
}
