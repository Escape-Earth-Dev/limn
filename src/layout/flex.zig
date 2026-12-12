//! Flexbox layout (CSS Flexible Box Layout Level 1, §9 "Flex Layout
//! Algorithm"): flex base sizes, line breaking, resolving flexible lengths,
//! cross sizes with stretch and baseline alignment, justify-content,
//! align-content and auto margins.

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("../css/values.zig");
const unit = @import("unit.zig");
const LU = unit.LU;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const layout = @import("layout.zig");
const atomic_mod = @import("atomic.zig");
const block_mod = @import("block.zig");
const sizing_mod = @import("sizing.zig");
const Ctx = layout.Ctx;

const inf: LU = unit.max;

const Item = struct {
    box: *Box,
    /// Border + padding along the main / cross axis.
    main_extra: LU,
    cross_extra: LU,
    /// Margins along the main axis (start, end) and whether they are auto.
    m_start: LU,
    m_end: LU,
    m_start_auto: bool,
    m_end_auto: bool,
    /// Cross-axis margins.
    c_start: LU,
    c_end: LU,
    c_start_auto: bool,
    c_end_auto: bool,
    c_start_used: LU = 0,
    c_end_used: LU = 0,
    /// Content-box sizes along the main axis.
    base: LU = 0,
    hyp: LU = 0,
    min_main: LU = 0,
    max_main: LU = inf,
    target: LU = 0,
    frozen: bool = false,
    grow: f32,
    shrink: f32,
    /// Border-box cross size.
    cross: LU = 0,
    /// Baseline offset from the item's cross-start margin edge (row only).
    baseline: LU = 0,
    /// Last baseline offset from the cross-start margin edge.
    last_bl: LU = 0,
    alignment: v.AlignKeyword,
    /// Main / cross position of the border box within the content box.
    main_pos: LU = 0,
    cross_pos: LU = 0,

    fn outerHyp(it: *const Item) LU {
        return it.hyp + it.main_extra + it.m_start + it.m_end;
    }
    fn outerTarget(it: *const Item) LU {
        return it.target + it.main_extra + it.m_start + it.m_end;
    }
    fn outerBase(it: *const Item) LU {
        return it.base + it.main_extra + it.m_start + it.m_end;
    }
    fn outerCross(it: *const Item) LU {
        return it.cross + it.c_start + it.c_end;
    }
};

const Line = struct {
    start: usize,
    end: usize,
    cross: LU = 0,
    pos: LU = 0,
    max_ascent: LU = 0,
    /// Largest distance from a last baseline to the cross-end margin edge.
    max_last_desc: LU = 0,
};

pub fn isFlexContainer(b: *const Box) bool {
    return b.kind == .block_flow and b.style.display.isFlex();
}

fn isRow(b: *const Box) bool {
    return b.style.flex_direction.isRow();
}

fn gapOf(g: ?v.LP, basis: LU) LU {
    const l = g orelse return 0;
    // (A calc() can come out negative: gaps aren't.)
    return @max(0, unit.fromPx(l.resolve(unit.toPx(basis))));
}

/// The used alignment of an item in the cross axis.
fn alignSelf(container: *const Box, item: *const Box) v.AlignKeyword {
    var a = item.style.align_self.kw;
    if (a == .auto) a = container.style.align_items.kw;
    return switch (a) {
        .normal, .auto => .stretch,
        .self_start => .start,
        .self_end => .end,
        .left, .right, .anchor_center => .start,
        .stretch, .baseline, .last_baseline, .center, .start, .end, .flex_start, .flex_end, .space_between, .space_around, .space_evenly, .legacy => a,
    };
}

fn clampLU(x: LU, lo: LU, hi: LU) LU {
    return @max(lo, @min(x, @max(lo, hi)));
}

fn itemCrossIsAuto(row: bool, item: *const Box) bool {
    return if (row) item.style.height == .auto else item.style.width == .auto;
}

/// Lays out an item at a border-box width with an optional definite content
/// height. `cb_w`/`cb_h` are the container's content size (percentages).
pub fn layoutItem(ctx: *Ctx, b: *Box, border_w: LU, def_content_h: ?LU, cb_w: LU, cb_h: ?LU) Allocator.Error!void {
    const saved_cb = ctx.cb_height;
    defer ctx.cb_height = saved_cb;
    ctx.cb_height = cb_h;
    ctx.next_child = null;
    switch (b.kind) {
        .replaced => {
            atomic_mod.layoutReplaced(ctx, b, cb_w);
            const old_cw = b.contentWidth();
            const old_ch = b.contentHeight();
            b.width = border_w;
            const vert = b.border.vertical() + b.padding.vertical();
            if (def_content_h) |h| {
                b.height = h + vert;
            } else if (b.style.height == .auto and old_cw > 0) {
                const cw = b.contentWidth();
                b.height = unit.fromPx(unit.toPx(old_ch) * unit.toPx(cw) / unit.toPx(old_cw)) + vert;
            }
        },
        .control => {
            try block_mod.layoutControlPublic(ctx, b, cb_w);
            b.width = border_w;
            if (def_content_h) |h| b.height = h + b.border.vertical() + b.padding.vertical();
        },
        .table => try block_mod.layoutTablePublic(ctx, b, border_w),
        .block_flow, .inline_box, .text, .line_break, .word_break, .marker, .table_section, .table_row, .table_cell, .table_caption, .table_column_group, .table_column => {
            b.width = border_w;
            ctx.forced_def_height = def_content_h;
            try block_mod.layoutBlockContentsPublic(ctx, b);
            ctx.forced_def_height = null;
        },
    }
    b.laid_out = true;
}

/// Content height of an item laid out at a border-box width.
fn contentHeightAt(ctx: *Ctx, b: *Box, border_w: LU, cb_w: LU, cb_h: ?LU) !LU {
    // A complete layout (as Blink's measure pass): its record answers the
    // final layout of the item's content when the inputs match.
    const saved = ctx.measuring;
    ctx.measuring = true;
    defer ctx.measuring = saved;
    try layoutItem(ctx, b, border_w, null, cb_w, cb_h);
    return b.contentHeight();
}

/// One flex container's layout: the inputs its steps share.
const Flex = struct {
    ctx: *Ctx,
    b: *Box,
    row: bool,
    reverse: bool,
    wrap: bool,
    wrap_reverse: bool,
    content_w: LU,
    content_x: LU,
    content_y: LU,
    main_gap: LU,
    cross_gap: LU,
    def_content_h: ?LU,
    cb_h: ?LU,

    /// The in-flow items in order-modified document order (the builder
    /// sorted them); out-of-flow children get their static position.
    fn collectItems(f: *const Flex, items: *std.ArrayList(Item)) Allocator.Error!void {
        const ctx = f.ctx;
        const row = f.row;
        var c = f.b.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            if (ch.isOutOfFlow()) {
                try ctx.recordStaticPosition(ch, f.b, f.content_x, f.content_y);
                continue;
            }
            if (ch.hidden_content) continue;
            sizing_mod.resolveBoxModel(ch, f.content_w);
            sizing_mod.computeRelOffset(ch, f.content_w, f.def_content_h);
            const st = ch.style;
            var it: Item = .{
                .box = ch,
                .main_extra = if (row) ch.border.horizontal() + ch.padding.horizontal() else ch.border.vertical() + ch.padding.vertical(),
                .cross_extra = if (row) ch.border.vertical() + ch.padding.vertical() else ch.border.horizontal() + ch.padding.horizontal(),
                .m_start = if (row) ch.margin.left else ch.margin.top,
                .m_end = if (row) ch.margin.right else ch.margin.bottom,
                .m_start_auto = if (row) st.margin_left == .auto else st.margin_top == .auto,
                .m_end_auto = if (row) st.margin_right == .auto else st.margin_bottom == .auto,
                .c_start = if (row) ch.margin.top else ch.margin.left,
                .c_end = if (row) ch.margin.bottom else ch.margin.right,
                .c_start_auto = if (row) st.margin_top == .auto else st.margin_left == .auto,
                .c_end_auto = if (row) st.margin_bottom == .auto else st.margin_right == .auto,
                .grow = st.flex_grow,
                .shrink = st.flex_shrink,
                .alignment = alignSelf(f.b, ch),
            };
            if (it.m_start_auto) it.m_start = 0;
            if (it.m_end_auto) it.m_end = 0;
            if (it.c_start_auto) it.c_start = 0;
            if (it.c_end_auto) it.c_end = 0;
            try items.append(ctx.temp, it);
        }
    }

    /// 9.3: collects the items into lines.
    fn collectLines(f: *const Flex, items: []Item, main_size: LU, lines: *std.ArrayList(Line)) Allocator.Error!void {
        const temp = f.ctx.temp;
        var start: usize = 0;
        var sum: LU = 0;
        for (items, 0..) |*it, i| {
            const o = it.outerHyp();
            if (f.wrap and i > start and sum + f.main_gap + o > main_size) {
                try lines.append(temp, .{ .start = start, .end = i });
                start = i;
                sum = o;
            } else {
                sum += if (i > start) f.main_gap + o else o;
            }
        }
        if (items.len > 0 or lines.items.len == 0) try lines.append(temp, .{ .start = start, .end = items.len });
    }

    /// 9.4: hypothetical cross sizes (layout at the used main size).
    fn hypotheticalCross(f: *const Flex, items: []Item) Allocator.Error!void {
        const ctx = f.ctx;
        for (items) |*it| {
            const ch = it.box;
            if (f.row) {
                const def_h: ?LU = if (sizing_mod.specifiedContentHeight(ch, f.def_content_h)) |h| sizing_mod.minMaxConstrainHeight(ch, h, f.def_content_h) else null;
                // Stretched items are laid out again: only the size is read.
                const saved_m = ctx.measuring;
                ctx.measuring = it.alignment == .stretch and itemCrossIsAuto(f.row, ch) and !it.c_start_auto and !it.c_end_auto;
                defer ctx.measuring = saved_m;
                try layoutItem(ctx, ch, it.target + it.main_extra, def_h, f.content_w, f.def_content_h);
                it.cross = ch.height;
                const bl = ch.first_baseline orelse ch.height;
                it.baseline = it.c_start + bl;
                it.last_bl = it.c_start + (ch.last_baseline orelse ch.height);
            } else {
                try layoutItem(ctx, ch, it.cross, it.target, f.content_w, f.def_content_h);
                it.baseline = it.c_start + (ch.first_baseline orelse ch.height);
            }
        }
    }

    /// 9.4 (8): line cross sizes; a single-line container's line takes
    /// the container's cross size.
    fn lineCrossSizes(f: *const Flex, items: []Item, lines: []Line, cross_avail: ?LU) void {
        const row = f.row;
        for (lines) |*ln| {
            var mx: LU = 0;
            var max_asc: LU = 0;
            var max_desc: LU = 0;
            var last_asc: LU = 0;
            var last_desc: LU = 0;
            for (items[ln.start..ln.end]) |*it| {
                if (row and it.alignment == .baseline and !it.c_start_auto and !it.c_end_auto) {
                    max_asc = @max(max_asc, it.baseline);
                    max_desc = @max(max_desc, it.outerCross() - it.baseline);
                } else if (row and it.alignment == .last_baseline and !it.c_start_auto and !it.c_end_auto) {
                    last_asc = @max(last_asc, it.last_bl);
                    last_desc = @max(last_desc, it.outerCross() - it.last_bl);
                } else mx = @max(mx, it.outerCross());
            }
            ln.max_ascent = max_asc;
            ln.max_last_desc = last_desc;
            ln.cross = @max(@max(mx, max_asc + max_desc), last_asc + last_desc);
        }
        if (!f.wrap and lines.len == 1) {
            if (cross_avail) |ca| {
                lines[0].cross = ca;
            } else if (row) {
                lines[0].cross = sizing_mod.minMaxConstrainHeight(f.b, lines[0].cross, f.cb_h);
            }
        }
    }

    /// 9.4 (15) / 9.6: align-content; sets the lines' cross positions.
    fn alignContent(f: *const Flex, lines: []Line, container_cross: LU, total_cross: LU) void {
        const s = f.b.style;
        const single = !f.wrap;
        var free = container_cross - total_cross;
        const n: LU = @intCast(lines.len);
        var ac = s.align_content.kw;
        if (ac == .normal) ac = .stretch;
        if (single) ac = .stretch;
        var offset: LU = 0;
        var between: LU = 0;
        if (free > 0 and ac == .stretch and !single) {
            const add = @divTrunc(free, n);
            for (lines) |*ln| ln.cross += add;
            free -= add * n;
        } else if (!single) {
            if (free < 0 and s.align_content.overflow == .safe) ac = .start;
            switch (ac) {
                .end, .flex_end => offset = free,
                .center => offset = @divTrunc(free, 2),
                .space_between => {
                    if (n > 1 and free > 0) between = @divTrunc(free, n - 1);
                },
                .space_around => {
                    if (free > 0) {
                        between = @divTrunc(free, n);
                        offset = @divTrunc(between, 2);
                    } else offset = @divTrunc(free, 2);
                },
                .space_evenly => {
                    if (free > 0) {
                        between = @divTrunc(free, n + 1);
                        offset = between;
                    } else offset = @divTrunc(free, 2);
                },
                .auto, .normal, .stretch, .baseline, .last_baseline, .start, .self_start, .self_end, .flex_start, .left, .right, .anchor_center, .legacy => {},
            }
        }
        var pos = offset;
        for (lines) |*ln| {
            ln.pos = pos;
            pos += ln.cross + f.cross_gap + between;
        }
        if (f.wrap_reverse) {
            // Lines stack from the cross-end.
            for (lines) |*ln| ln.pos = container_cross - ln.pos - ln.cross;
        }
    }

    /// Stretches the items of line `ln` and aligns them in the cross axis.
    fn alignCross(f: *const Flex, ln: Line, line_items: []Item) Allocator.Error!void {
        const row = f.row;
        for (line_items) |*it| {
            const ch = it.box;
            if (it.alignment == .stretch and itemCrossIsAuto(row, ch) and !it.c_start_auto and !it.c_end_auto) {
                var cs = ln.cross - it.c_start - it.c_end - it.cross_extra;
                if (row) {
                    cs = sizing_mod.minMaxConstrainHeight(ch, @max(0, cs), f.def_content_h);
                    try layoutItem(f.ctx, ch, it.target + it.main_extra, cs, f.content_w, f.def_content_h);
                    it.cross = ch.height;
                } else {
                    cs = sizing_mod.minMaxConstrainWidth(ch, @max(0, cs), f.content_w);
                    if (cs + it.cross_extra != it.cross) {
                        it.cross = cs + it.cross_extra;
                        try layoutItem(f.ctx, ch, it.cross, it.target, f.content_w, f.def_content_h);
                    }
                }
            }
            // Cross position within the line.
            const free = ln.cross - it.outerCross();
            var off: LU = 0;
            if (it.c_start_auto or it.c_end_auto) {
                const fr = @max(0, free);
                if (it.c_start_auto and it.c_end_auto) {
                    off = @divTrunc(fr, 2);
                } else if (it.c_start_auto) off = fr;
                // Record the used auto margins (resolved values).
                if (it.c_start_auto) it.c_start_used = off;
                if (it.c_end_auto) it.c_end_used = fr - off;
            } else {
                var a = it.alignment;
                if (f.wrap_reverse) a = switch (a) {
                    .flex_start => .flex_end,
                    .flex_end => .flex_start,
                    .auto, .normal, .stretch, .baseline, .last_baseline, .center, .start, .end, .self_start, .self_end, .left, .right, .space_between, .space_around, .space_evenly, .anchor_center, .legacy => a,
                };
                off = switch (a) {
                    .end, .flex_end => free,
                    .center => @divTrunc(free, 2),
                    .baseline => if (row) ln.max_ascent - it.baseline else 0,
                    .last_baseline => if (row) ln.cross - ln.max_last_desc - it.last_bl else free,
                    .auto, .normal, .stretch, .start, .self_start, .self_end, .flex_start, .left, .right, .space_between, .space_around, .space_evenly, .anchor_center, .legacy => 0,
                };
                if (free < 0 and it.box.style.align_self.overflow == .safe) off = 0;
            }
            it.cross_pos = ln.pos + off + it.c_start;
        }
    }

    /// Main-axis alignment of one line's items: auto margins, then
    /// justify-content.
    fn alignMain(f: *const Flex, line_items: []Item, main_size: LU) void {
        const s = f.b.style;
        const row = f.row;
        const reverse = f.reverse;
        var used: LU = 0;
        var n_auto: LU = 0;
        for (line_items, 0..) |*it, i| {
            used += it.outerTarget();
            if (i > 0) used += f.main_gap;
            if (it.m_start_auto) n_auto += 1;
            if (it.m_end_auto) n_auto += 1;
        }
        var free = main_size - used;
        var offset: LU = 0;
        var between: LU = 0;
        const n: LU = @intCast(line_items.len);
        if (n_auto > 0 and free > 0) {
            const each = @divTrunc(free, n_auto);
            for (line_items) |*it| {
                if (it.m_start_auto) it.m_start = each;
                if (it.m_end_auto) it.m_end = each;
            }
            free = 0;
        } else {
            var jc = s.justify_content.kw;
            if (free < 0 and s.justify_content.overflow == .safe) jc = .start;
            // left/right are physical; in a column they behave as start.
            const end_side = switch (jc) {
                .end => true,
                .flex_end => true,
                .right => row and !reverse,
                .left => row and reverse,
                .auto, .normal, .stretch, .baseline, .last_baseline, .center, .start, .self_start, .self_end, .flex_start, .space_between, .space_around, .space_evenly, .anchor_center, .legacy => false,
            };
            if (end_side) {
                offset = free;
            } else switch (jc) {
                .center => offset = @divTrunc(free, 2),
                .space_between => {
                    if (n > 1 and free > 0) between = @divTrunc(free, n - 1);
                },
                .space_around => {
                    if (free > 0) {
                        between = @divTrunc(free, n);
                        offset = @divTrunc(between, 2);
                    } else offset = @divTrunc(free, 2);
                },
                .space_evenly => {
                    if (free > 0) {
                        between = @divTrunc(free, n + 1);
                        offset = between;
                    } else offset = @divTrunc(free, 2);
                },
                .auto, .normal, .stretch, .baseline, .last_baseline, .start, .end, .self_start, .self_end, .flex_start, .flex_end, .left, .right, .anchor_center, .legacy => {},
            }
            // `end`/`start` are writing-mode relative (not flipped by reverse).
            if (reverse and (jc == .end or jc == .start)) offset = if (jc == .end) 0 else free;
        }
        // Distributed space accumulates exactly (the last item ends flush).
        var pos = offset;
        var k: LU = 0;
        const spread: LU = if (between > 0) free - 2 * offset else 0;
        const slots: LU = n - 1;
        for (line_items) |*it| {
            pos += it.m_start;
            const dist = if (between > 0 and slots > 0) @divTrunc(spread * k, slots) else 0;
            it.main_pos = pos + dist;
            pos += it.target + it.main_extra + it.m_end + f.main_gap;
            k += 1;
        }
    }

    /// Positions the items and records the used values of auto margins.
    fn placeItems(f: *const Flex, items: []Item, main_len: LU) void {
        const row = f.row;
        const reverse = f.reverse;
        for (items) |*it| {
            const ch = it.box;
            const size = it.target + it.main_extra;
            const mp = if (reverse) main_len - it.main_pos - size else it.main_pos;
            if (row) {
                ch.x = f.content_x + mp;
                ch.y = f.content_y + it.cross_pos;
            } else {
                ch.x = f.content_x + it.cross_pos;
                ch.y = f.content_y + mp;
            }
            const m = &ch.margin;
            const main_s = if (row) (if (reverse) &m.right else &m.left) else (if (reverse) &m.bottom else &m.top);
            const main_e = if (row) (if (reverse) &m.left else &m.right) else (if (reverse) &m.top else &m.bottom);
            if (it.m_start_auto) main_s.* = it.m_start;
            if (it.m_end_auto) main_e.* = it.m_end;
            if (it.c_start_auto) (if (row) &m.top else &m.left).* = it.c_start_used;
            if (it.c_end_auto) (if (row) &m.bottom else &m.right).* = it.c_end_used;
            ch.laid_out = true;
        }
    }

    /// Baselines: the first item of the first line participating in
    /// baseline alignment, else the first item.
    fn setBaselines(f: *const Flex, items: []Item, lines: []const Line) void {
        const b = f.b;
        b.first_baseline = null;
        b.last_baseline = null;
        if (lines.len == 0 or items.len == 0) return;
        const first_line = lines[0];
        var pick: ?*Item = null;
        if (f.row) for (items[first_line.start..first_line.end]) |*it| {
            if (it.alignment == .baseline) {
                pick = it;
                break;
            }
        };
        if (pick == null and first_line.end > first_line.start) pick = &items[first_line.start];
        if (pick) |it| {
            const ch = it.box;
            const bl = ch.first_baseline orelse ch.height;
            b.first_baseline = ch.y + bl;
            b.last_baseline = b.first_baseline;
        }
    }

    /// Out-of-flow children: static position as if the sole flex item.
    fn placeOutOfFlow(f: *const Flex, content_h: LU) Allocator.Error!void {
        const b = f.b;
        const s = b.style;
        const row = f.row;
        var oc = b.first_child;
        while (oc) |ch| : (oc = ch.next_sibling) {
            if (!ch.isOutOfFlow()) continue;
            var main_f: f32 = switch (s.justify_content.kw) {
                .center, .space_around, .space_evenly => 0.5,
                .end, .flex_end => 1,
                .right => if (row) 1 else 0,
                .auto, .normal, .stretch, .baseline, .last_baseline, .start, .self_start, .self_end, .flex_start, .left, .space_between, .anchor_center, .legacy => 0,
            };
            if (f.reverse and (s.justify_content.kw == .flex_start or s.justify_content.kw == .flex_end or s.justify_content.kw == .normal or s.justify_content.kw == .space_between)) main_f = 1 - main_f;
            var cross_f: f32 = switch (alignSelf(b, ch)) {
                .center => 0.5,
                .end, .flex_end => 1,
                .auto, .normal, .stretch, .baseline, .last_baseline, .start, .self_start, .self_end, .flex_start, .left, .right, .space_between, .space_around, .space_evenly, .anchor_center, .legacy => 0,
            };
            if (f.wrap_reverse and cross_f != 0.5) {
                const a = alignSelf(b, ch);
                if (a == .flex_start or a == .flex_end or a == .stretch or a == .baseline) cross_f = 1 - cross_f;
            }
            const fx = if (row) main_f else cross_f;
            const fy = if (row) cross_f else main_f;
            try f.ctx.recordAlignedStaticPosition(ch, .{ .container = b, .x = f.content_x, .y = f.content_y, .area = .{ f.content_w, content_h }, .fx = fx, .fy = fy });
        }
    }
};

/// Lays out a flex container whose width is set. Returns the content height.
pub fn layoutFlex(ctx: *Ctx, b: *Box, def_content_h: ?LU, cb_h: ?LU) Allocator.Error!LU {
    const s = b.style;
    const row = isRow(b);
    const content_w = b.contentWidth();
    const f: Flex = .{
        .ctx = ctx,
        .b = b,
        .row = row,
        .reverse = s.flex_direction.isReverse(),
        .wrap = s.flex_wrap != .nowrap,
        .wrap_reverse = s.flex_wrap == .wrap_reverse,
        .content_w = content_w,
        .content_x = b.border.left + b.padding.left,
        .content_y = b.border.top + b.padding.top,
        .main_gap = if (row) gapOf(s.column_gap, content_w) else gapOf(s.row_gap, def_content_h orelse 0),
        .cross_gap = if (row) gapOf(s.row_gap, def_content_h orelse 0) else gapOf(s.column_gap, content_w),
        .def_content_h = def_content_h,
        .cb_h = cb_h,
    };

    // (In the layout's temporary memory: nothing keeps the items.)
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(ctx.temp);
    try f.collectItems(&items);

    // Column items: their cross size (width) is needed to find their
    // content heights.
    if (!row) {
        for (items.items) |*it| it.cross = try columnItemWidth(ctx, it, content_w);
    }

    // Available main space.
    const avail_main: ?LU = if (row) content_w else def_content_h;

    // 9.2.3: flex base size and hypothetical main size.
    for (items.items) |*it| try computeBase(ctx, it, row, content_w, def_content_h, avail_main);

    // Indefinite column container: main size from the items.
    const main_size: LU = avail_main orelse blk: {
        var sum: LU = 0;
        for (items.items, 0..) |*it, i| {
            sum += it.outerHyp();
            if (i > 0) sum += f.main_gap;
        }
        // min/max-height of the container.
        break :blk sizing_mod.minMaxConstrainHeight(b, sum, cb_h);
    };

    var lines: std.ArrayList(Line) = .empty;
    defer lines.deinit(ctx.temp);
    try f.collectLines(items.items, main_size, &lines);

    // 9.7: resolve flexible lengths per line.
    for (lines.items) |ln| resolveFlexible(items.items[ln.start..ln.end], main_size, f.main_gap);

    try f.hypotheticalCross(items.items);
    const cross_avail: ?LU = if (row) def_content_h else content_w;
    f.lineCrossSizes(items.items, lines.items, cross_avail);

    // Container cross size.
    var total_cross: LU = 0;
    for (lines.items, 0..) |ln, i| {
        total_cross += ln.cross;
        if (i > 0) total_cross += f.cross_gap;
    }
    var container_cross: LU = cross_avail orelse total_cross;
    if (row and cross_avail == null) container_cross = sizing_mod.minMaxConstrainHeight(b, total_cross, cb_h);

    f.alignContent(lines.items, container_cross, total_cross);

    // Stretch, cross alignment and main-axis alignment.
    for (lines.items) |ln| {
        const line_items = items.items[ln.start..ln.end];
        try f.alignCross(ln, line_items);
        f.alignMain(line_items, main_size);
    }

    f.placeItems(items.items, main_size);
    f.setBaselines(items.items, lines.items);

    const content_h = if (row) container_cross else main_size;
    try f.placeOutOfFlow(content_h);
    return content_h;
}

/// The border-box width of a column flex item.
fn columnItemWidth(ctx: *Ctx, it: *Item, content_w: LU) !LU {
    const ch = it.box;
    const horiz = it.cross_extra;
    if (sizing_mod.specifiedContentWidth(ch, content_w)) |w| return sizing_mod.minMaxConstrainWidth(ch, w, content_w) + horiz;
    const avail = content_w - it.c_start - it.c_end - horiz;
    if (it.alignment == .stretch and !it.c_start_auto and !it.c_end_auto) {
        return sizing_mod.minMaxConstrainWidth(ch, @max(0, avail), content_w) + horiz;
    }
    const intr = try sizing_mod.intrinsicWidths(ctx, ch);
    const w = @min(@max(intr.min, avail), intr.max);
    return sizing_mod.minMaxConstrainWidth(ch, w, content_w) + horiz;
}

/// Flex base size, min/max main sizes and hypothetical main size of an item.
fn computeBase(ctx: *Ctx, it: *Item, row: bool, content_w: LU, def_h: ?LU, avail_main: ?LU) !void {
    const ch = it.box;
    const st = ch.style;
    const border_box = st.box_sizing == .border_box;
    const percent_basis: ?LU = avail_main;

    // Content size along the main axis (content box).
    const content_size = struct {
        fn get(cx: *Ctx, item: *Item, r: bool, cw: LU, dh: ?LU, which: enum { min, max }) !LU {
            if (r) {
                const intr = try sizing_mod.intrinsicWidths(cx, item.box);
                return if (which == .min) intr.min else intr.max;
            }
            return contentHeightAt(cx, item.box, item.cross, cw, dh);
        }
    };

    // Flex basis.
    var base: ?LU = null;
    var basis = st.flex_basis;
    if (basis == .auto) basis = if (row) st.width else st.height;
    switch (basis) {
        .px, .percent, .calc => {
            const pct_ok = basis == .px or percent_basis != null;
            if (pct_ok) {
                var x = sizing_mod.resolveLength(basis, percent_basis orelse 0);
                if (border_box) x = @max(0, x - it.main_extra);
                base = x;
            }
        },
        .min_content => base = try content_size.get(ctx, it, row, content_w, def_h, .min),
        .max_content, .fit_content => base = try content_size.get(ctx, it, row, content_w, def_h, .max),
        else => {},
    }
    if (base == null) {
        // content: max-content size (replaced: natural size).
        base = try content_size.get(ctx, it, row, content_w, def_h, .max);
    }
    it.base = @max(0, base.?);

    // Min / max main size.
    const min_prop = if (row) st.min_width else st.min_height;
    const max_prop = if (row) st.max_width else st.max_height;
    const cb_main: ?LU = if (row) content_w else def_h;
    it.max_main = inf;
    if (max_prop.isLength()) {
        if (row or max_prop == .px or cb_main != null) {
            var x = sizing_mod.resolveLength(max_prop, cb_main orelse 0);
            if (border_box) x -= it.main_extra;
            it.max_main = @max(0, x);
        }
    } else if (max_prop == .min_content or max_prop == .max_content or max_prop == .fit_content) {
        it.max_main = try content_size.get(ctx, it, row, content_w, def_h, if (max_prop == .min_content) .min else .max);
    }
    it.min_main = 0;
    if (min_prop.isLength()) {
        if (row or min_prop == .px or cb_main != null) {
            var x = sizing_mod.resolveLength(min_prop, cb_main orelse 0);
            if (border_box) x -= it.main_extra;
            it.min_main = @max(0, x);
        }
    } else if (min_prop == .min_content or min_prop == .max_content or min_prop == .fit_content) {
        it.min_main = try content_size.get(ctx, it, row, content_w, def_h, if (min_prop == .min_content) .min else .max);
    } else if (min_prop == .auto) {
        // Automatic minimum size: the content-based minimum unless the item
        // is a scroll container.
        const scroll = st.overflow_x != .visible and st.overflow_x != .clip or (st.overflow_y != .visible and st.overflow_y != .clip);
        if (!scroll) {
            var m = try content_size.get(ctx, it, row, content_w, def_h, .min);
            // A definite specified size caps it.
            const size_prop = if (row) st.width else st.height;
            if (size_prop.isLength() and (row or size_prop == .px or cb_main != null)) {
                var sz = sizing_mod.resolveLength(size_prop, cb_main orelse 0);
                if (border_box) sz -= it.main_extra;
                m = @min(m, @max(0, sz));
            }
            it.min_main = @min(m, it.max_main);
        }
    }
    it.hyp = clampLU(it.base, it.min_main, it.max_main);
}

/// §9.7: resolves the flexible lengths of one line's items.
fn resolveFlexible(items: []Item, main_size: LU, gap: LU) void {
    if (items.len == 0) return;
    var sum_hyp: LU = 0;
    for (items, 0..) |*it, i| {
        sum_hyp += it.outerHyp();
        if (i > 0) sum_hyp += gap;
    }
    const gaps: LU = gap * @as(LU, @intCast(items.len - 1));
    const grow = sum_hyp < main_size;
    // Freeze inflexible items.
    for (items) |*it| {
        it.frozen = false;
        it.target = it.hyp;
        const factor = if (grow) it.grow else it.shrink;
        if (factor == 0 or (grow and it.base > it.hyp) or (!grow and it.base < it.hyp)) it.frozen = true;
    }
    var initial_free: f64 = @floatFromInt(main_size - gaps);
    for (items) |*it| initial_free -= @floatFromInt(if (it.frozen) it.outerTarget() else it.outerBase());

    var guard: usize = 0;
    while (guard < 64) : (guard += 1) {
        var all_frozen = true;
        for (items) |*it| if (!it.frozen) {
            all_frozen = false;
        };
        if (all_frozen) break;
        var remaining: f64 = @floatFromInt(main_size - gaps);
        var sum_factors: f64 = 0;
        for (items) |*it| {
            remaining -= @floatFromInt(if (it.frozen) it.outerTarget() else it.outerBase());
            if (!it.frozen) sum_factors += if (grow) it.grow else it.shrink;
        }
        if (sum_factors < 1) {
            const cand = initial_free * sum_factors;
            if (@abs(cand) < @abs(remaining)) remaining = cand;
        }
        // Distribute.
        if (remaining != 0) {
            if (grow) {
                for (items) |*it| if (!it.frozen) {
                    const share = if (sum_factors > 0) remaining * it.grow / sum_factors else 0;
                    // (Infinite factors make NaN shares.)
                    it.target = it.base + unit.clampRaw(@trunc(share));
                };
            } else {
                var sum_scaled: f64 = 0;
                for (items) |*it| if (!it.frozen) {
                    sum_scaled += it.shrink * @as(f64, @floatFromInt(it.base));
                };
                for (items) |*it| if (!it.frozen) {
                    const scaled = it.shrink * @as(f64, @floatFromInt(it.base));
                    const share = if (sum_scaled > 0) @abs(remaining) * scaled / sum_scaled else 0;
                    it.target = it.base - unit.clampRaw(@trunc(share));
                };
            }
        } else {
            for (items) |*it| if (!it.frozen) {
                it.target = it.base;
            };
        }
        // Fix min/max violations.
        var total: LU = 0;
        for (items) |*it| if (!it.frozen) {
            const clamped = clampLU(it.target, it.min_main, it.max_main);
            total += clamped - it.target;
        };
        for (items) |*it| if (!it.frozen) {
            const clamped = clampLU(it.target, it.min_main, it.max_main);
            if (total == 0 or (total > 0 and clamped > it.target) or (total < 0 and clamped < it.target)) it.frozen = true;
            it.target = clamped;
        };
    }
}

/// Min-/max-content widths of a flex container's content box.
pub fn intrinsicWidths(ctx: *Ctx, b: *Box) Allocator.Error!sizing_mod.Intrinsic {
    const s = b.style;
    const row = isRow(b);
    const gap = if (row) gapOf(s.column_gap, 0) else 0;
    var r: sizing_mod.Intrinsic = .{ .min = 0, .max = 0 };
    var n: LU = 0;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.isOutOfFlow() or ch.hidden_content) continue;
        var ci = try sizing_mod.outerIntrinsic(ctx, ch);
        if (row) {
            // A definite flex-basis sets the contribution (clamped by min/max).
            const st = ch.style;
            if (st.flex_basis == .px) {
                var x = unit.fromPx(st.flex_basis.px);
                const horiz = ch.border.horizontal() + ch.padding.horizontal();
                if (st.box_sizing != .border_box) x += horiz;
                const m = ch.margin.left + ch.margin.right;
                if (st.flex_grow == 0) ci.max = @min(ci.max, x + m) else ci.max = @max(ci.max, x + m);
                if (st.flex_shrink == 0) ci.min = @max(ci.min, x + m);
            }
            if (n > 0) r.max += gap;
            r.max += ci.max;
            if (s.flex_wrap == .nowrap) {
                if (n > 0) r.min += gap;
                r.min += ci.min;
            } else r.min = @max(r.min, ci.min);
        } else {
            r.min = @max(r.min, ci.min);
            r.max = @max(r.max, ci.max);
        }
        n += 1;
    }
    return r;
}
