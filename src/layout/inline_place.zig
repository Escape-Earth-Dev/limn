//! The content of a line placed along it: inline box edges, text, atomic
//! inlines and forced breaks (placeItems), justified (justify) and
//! reordered for bidi (reorderBidi).

const std = @import("std");
const bidi = @import("bidi.zig");
const Allocator = std.mem.Allocator;
const unit = @import("unit.zig");
const text_mod = @import("../text.zig");
const LU = unit.LU;
const Box = @import("box.zig").Box;
const LineState = @import("inline_line.zig").LineState;
const breaking = @import("inline_break.zig");
const atomicWidth = breaking.atomicWidth;
const hyphenString = breaking.hyphenString;
const first_rtl = @import("inline.zig").first_rtl;

pub const BoxInLine = struct {
    box: *Box,
    start_x: LU,
    end_x: LU = 0,
    has_start: bool,
    has_end: bool = false,
    closed: bool = false,
    close_item: usize = std.math.maxInt(usize),
    // vertical metrics relative to the baseline (positive = above)
    ascent: LU = 0,
    descent: LU = 0,
    shift: LU = 0, // baseline shift (positive = down)
    /// Quirks mode: the box has metrics on this line (from text, atomic
    /// inlines or child boxes) / has its own text metrics.
    has_metrics: bool = false,
    has_text_metrics: bool = false,
    parent: ?usize,
    order: u32 = 0,
};

pub const Placed = struct {
    kind: enum { text, atomic, br, marker },
    item: usize,
    box: *Box,
    x: LU,
    w: LU,
    a: u32 = 0,
    e: u32 = 0,
    parent: ?usize, // index into boxes
    /// Quirks mode: a forced break whose box has no text metrics.
    no_metrics: bool = false,
    /// Right-to-left text whose characters were reversed for display.
    reversed: bool = false,
};

/// Distributes `free` space over the spaces of the line (text-align:
/// justify). Returns the width added.
pub fn justify(st: *LineState, placed: []Placed, boxes: []BoxInLine, free: LU) Allocator.Error!LU {
    var count: u32 = 0;
    for (placed) |pl| {
        if (pl.kind != .text) continue;
        for (pl.a..pl.e) |k| {
            if (isJustifySpace(st.text[k])) count += 1;
        }
    }
    if (count == 0) return 0;
    const per: f32 = unit.toPx(free) / @as(f32, @floatFromInt(count));
    // Width change of each text piece, then shift everything after it.
    var deltas: std.ArrayList(struct { item: usize, delta: LU }) = .empty;
    defer deltas.deinit(st.scratch);
    for (placed) |*pl| {
        if (pl.kind != .text) continue;
        var sum: f32 = 0;
        var n: u32 = 0;
        for (pl.a..pl.e) |k| {
            if (isJustifySpace(st.text[k])) {
                st.advances[k] += per;
                n += 1;
            }
            sum += st.advances[k];
        }
        if (n == 0) continue;
        const new_w = unit.fromPxCeil(sum);
        try deltas.append(st.scratch, .{ .item = pl.item, .delta = new_w - pl.w });
        pl.w = new_w;
    }
    const shiftBefore = struct {
        fn f(ds: anytype, item: usize, inclusive: bool) LU {
            var s: LU = 0;
            for (ds) |d| {
                if (d.item < item or (inclusive and d.item == item)) s += d.delta;
            }
            return s;
        }
    }.f;
    for (placed) |*pl| pl.x += shiftBefore(deltas.items, pl.item, false);
    for (boxes) |*bx| {
        if (bx.has_start) bx.start_x += shiftBefore(deltas.items, bx.order, false);
        if (bx.close_item != std.math.maxInt(usize)) bx.end_x += shiftBefore(deltas.items, bx.close_item, false);
    }
    var total: LU = 0;
    for (deltas.items) |d| total += d.delta;
    return total;
}

/// Splits the line's text pieces at bidi level changes and reassigns
/// their positions in visual order (odd-level text is reversed).
pub fn reorderBidi(st: *LineState, placed: *std.ArrayList(Placed), indent: LU) !void {
    const arena = st.scratch;
    const rtl = st.container.style.direction == .rtl;
    // (Left-to-right content with no right-to-left character at all.)
    if (!rtl and !st.has_rtl) return;
    var any_r = false;
    for (placed.items) |pl| if (pl.kind == .text) for (st.text[pl.a..pl.e]) |c| {
        if (c >= first_rtl and bidi.typeOf(c) == .r) any_r = true;
    };
    if (!rtl and !any_r) return;
    // Levels of the line's characters (atomics count as neutrals).
    var types: std.ArrayList(bidi.Type) = .empty;
    errdefer types.deinit(arena);
    var owner: std.ArrayList(u32) = .empty;
    errdefer owner.deinit(arena);
    for (placed.items, 0..) |pl, pi| {
        if (pl.kind == .text) {
            for (st.text[pl.a..pl.e]) |c| {
                try types.append(arena, bidi.typeOf(c));
                try owner.append(arena, @intCast(pi));
            }
        } else {
            try types.append(arena, .on);
            try owner.append(arena, @intCast(pi));
        }
    }
    const levels = try arena.alloc(u8, types.items.len);
    bidi.resolveLevels(types.items, if (rtl) 1 else 0, levels);
    // Pieces: placed items split at level changes.
    var pieces: std.ArrayList(Placed) = .empty;
    errdefer pieces.deinit(arena);
    var piece_levels: std.ArrayList(u8) = .empty;
    errdefer piece_levels.deinit(arena);
    var k: usize = 0;
    for (placed.items) |pl| {
        if (pl.kind != .text) {
            try pieces.append(arena, pl);
            try piece_levels.append(arena, levels[k]);
            k += 1;
            continue;
        }
        var a = pl.a;
        while (a < pl.e) {
            const lvl = levels[k + (a - pl.a)];
            var e = a + 1;
            while (e < pl.e and levels[k + (e - pl.a)] == lvl) e += 1;
            var piece = pl;
            piece.a = a;
            piece.e = e;
            if (a != pl.a or e != pl.e) {
                var sum: f32 = 0;
                for (a..e) |q| sum += st.advances[q];
                piece.w = unit.fromPxCeil(sum);
            }
            try pieces.append(arena, piece);
            try piece_levels.append(arena, lvl);
            a = e;
        }
        if (pl.e == pl.a) {
            try pieces.append(arena, pl);
            try piece_levels.append(arena, if (rtl) 1 else 0);
        }
        k += pl.e - pl.a;
    }
    const order = try arena.alloc(usize, pieces.items.len);
    bidi.reorder(piece_levels.items, order);
    var x: LU = indent;
    placed.clearRetainingCapacity();
    for (order) |oi| {
        var pc = pieces.items[oi];
        pc.x = x;
        if (pc.kind == .text and piece_levels.items[oi] % 2 == 1 and pc.e > pc.a + 1) {
            // Right-to-left text: glyphs in reverse order.
            std.mem.reverse(u21, st.text_mut[pc.a..pc.e]);
            std.mem.reverse(f32, st.advances[pc.a..pc.e]);
            std.mem.reverse(text_mod.FontId, st.fonts[pc.a..pc.e]);
            pc.reversed = true;
        }
        x += pc.w;
        try placed.append(arena, pc);
    }
    // Fragments stay in logical (DOM) order; only their positions moved.
    std.mem.sort(Placed, placed.items, {}, struct {
        fn lt(_: void, p: Placed, q: Placed) bool {
            if (p.item != q.item) return p.item < q.item;
            return p.a < q.a;
        }
    }.lt);
}

/// Where buildLine() is while placing a line's items: the line position,
/// the innermost open inline box (an index into line_boxes) and whether
/// the line has content so far.
pub const Pen = struct { x: LU, parent: ?usize, has_content: bool = false };

/// Places the items of the line from (s_item, s_pos) to (e_item, e_pos)
/// in line_boxes and line_placed, from `pen` on.
pub fn placeItems(st: *LineState, pen: *Pen, s_item: usize, s_pos: u32, e_item: usize, e_pos: u32) !void {
    const arena = st.scratch;
    const boxes = &st.line_boxes;
    const placed = &st.line_placed;
    // A line ending after a soft hyphen shows a hyphen there (the soft
    // hyphen takes its advance and glyph).
    if (e_pos > s_pos and e_pos <= st.text.len and st.text[e_pos - 1] == 0xAD and !st.ctx.intrinsic_pass) {
        if (st.styleAt(e_pos - 1)) |hs| if (hs.hyphens != .none) {
            const hyph = hyphenString(hs);
            st.advances[e_pos - 1] = try st.measureString(hs, hyph);
            st.text_mut[e_pos - 1] = hyph[0];
        };
    }
    const content_end = st.trimmedEnd(s_pos, e_pos);
    // (Tab stops are measured from the line's start.)
    const tab_origin_x: LU = 0;
    const block_oofs = &st.line_oofs;
    block_oofs.clearRetainingCapacity();

    var i = s_item;
    while (i < e_item) : (i += 1) {
        const it = st.items[i];
        switch (it.kind) {
            .open => {
                pen.x += it.box.margin.left;
                try boxes.append(arena, .{ .box = it.box, .start_x = pen.x, .has_start = true, .parent = pen.parent, .order = @intCast(i) });
                pen.parent = boxes.items.len - 1;
                pen.x += it.box.border.left + it.box.padding.left;
                if (it.box.border.left + it.box.padding.left + it.box.margin.left != 0) pen.has_content = true;
            },
            .close => {
                if (pen.parent) |pi| {
                    pen.x += it.box.padding.right + it.box.border.right;
                    boxes.items[pi].end_x = pen.x;
                    boxes.items[pi].close_item = i;
                    boxes.items[pi].has_end = true;
                    boxes.items[pi].closed = true;
                    pen.x += it.box.margin.right;
                    if (it.box.border.right + it.box.padding.right + it.box.margin.right != 0) pen.has_content = true;
                    pen.parent = boxes.items[pi].parent;
                }
            },
            .text => {
                const a = @max(it.start, s_pos);
                var e = @min(it.end, e_pos);
                if (e <= a) {
                    // Empty text piece: still record for mapping purposes.
                    continue;
                }
                // Strip forced newline chars and trailing spaces from the visible range.
                const visible_end = @min(e, content_end);
                var w: LU = 0;
                if (visible_end > a) {
                    // Tabs: advance to the next tab stop.
                    var sum: f32 = 0;
                    var k = a;
                    while (k < visible_end) : (k += 1) {
                        if (st.text[k] == '\t') st.advances[k] = try st.tabAdvance(it.style, unit.toPx(pen.x - tab_origin_x) + sum);
                        sum += st.advances[k];
                    }
                    w = unit.fromPxCeil(sum);
                    pen.has_content = true;
                }
                if (st.text[e - 1] == '\n') e -= 1;
                // Preserved spaces hanging at the end of the line still
                // belong to the fragment (they have client rects) but take
                // no room on the line.
                var frag_end = @min(e, @max(visible_end, a));
                var hang_w: LU = 0;
                if (frag_end < e and visible_end >= a) {
                    var he = e;
                    while (he > frag_end and (st.collapsible[he - 1] or st.text[he - 1] == '\n')) he -= 1;
                    if (he > frag_end) {
                        var hs: f32 = 0;
                        for (frag_end..he) |k| hs += st.advances[k];
                        hang_w = unit.fromPxCeil(hs);
                        frag_end = he;
                    }
                }
                try placed.append(arena, .{ .kind = .text, .item = i, .box = it.box, .x = pen.x, .w = w + hang_w, .a = a, .e = frag_end, .parent = pen.parent });
                pen.x += w;
            },
            .atomic => {
                const w = atomicWidth(it.box);
                try placed.append(arena, .{ .kind = if (it.box.kind == .marker) .marker else .atomic, .item = i, .box = it.box, .x = pen.x, .w = w, .parent = pen.parent });
                pen.x += w;
                pen.has_content = true;
            },
            .forced_break => {
                try placed.append(arena, .{ .kind = .br, .item = i, .box = it.box, .x = pen.x, .w = 0, .parent = pen.parent });
                pen.has_content = true;
            },
            .wbr => pen.has_content = true,
            .float => {},
            .out_of_flow => {
                // Static position: current point on this line; a
                // block-level box after content on the line starts the
                // next line (set once the line height is known).
                try st.ctx.recordStaticPosition(it.box, st.container, st.content_x + pen.x, st.content_y + st.y);
                if (pen.has_content and !it.box.style.original_display.isInlineLevel()) try block_oofs.append(arena, it.box);
            },
            .block_in_inline => {},
        }
    }
}

/// Expansion opportunities for text-align: justify.
fn isJustifySpace(c: u21) bool {
    return c == ' ' or c == 0xA0 or c == '\t';
}
