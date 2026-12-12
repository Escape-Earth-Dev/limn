//! CSS Grid layout (CSS Grid Layout Level 1): explicit grid from
//! grid-template-* (repeat(), auto-fill/auto-fit, named lines and areas),
//! line-based and auto placement (row/column flow, dense), the track sizing
//! algorithm (intrinsic sizes, maximize, flexible `fr` tracks, stretching
//! auto tracks), gaps, content distribution and self alignment.

const std = @import("std");
const text_mod = @import("../text.zig");
const Allocator = std.mem.Allocator;
const v = @import("../css/values.zig");
const unit = @import("unit.zig");
const LU = unit.LU;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const layout = @import("layout.zig");
const sizing_mod = @import("sizing.zig");
const flex = @import("flex.zig");
const Ctx = layout.Ctx;

const inf: LU = unit.max;
const computed = v.computed;
const Breadth = v.BreadthT(computed);
const TrackSize = v.TrackSizeT(computed);
const Explicit = @import("grid_placement.zig").Explicit;
const areaLines = @import("grid_placement.zig").areaLines;
const buildExplicit = @import("grid_placement.zig").buildExplicit;
const buildTracks = @import("grid_placement.zig").buildTracks;
const placeItems = @import("grid_placement.zig").placeItems;
const resolveLines = @import("grid_placement.zig").resolveLines;
const sizeTracks = @import("grid_tracks.zig").sizeTracks;
const trackMinMax = @import("grid_placement.zig").trackMinMax;

pub fn isGridContainer(b: *const Box) bool {
    return b.kind == .block_flow and b.style.display.isGrid();
}

/// Whether the rows of a grid container are sized the same with an
/// indefinite height and with that height made definite: implicit rows of
/// fixed or content-based sizes (no flexible or percentage sizes, no
/// auto-repeat), gaps in px and no min-height or max-height (the content
/// height is the rows', so no free space to distribute either way).
pub fn rowsIgnoreDefiniteHeight(b: *const Box) bool {
    const s = b.style;
    if (s.rare.grid_template_rows != .none or s.min_height != .auto or s.max_height != .none) return false;
    if (s.row_gap) |gp| if (gp != .px) return false;
    for (s.rare.grid_auto_rows) |ts| {
        const mm = trackMinMax(ts);
        for ([_]Breadth{ mm[0], mm[1] }) |x| switch (x) {
            .fr => return false,
            .lp => |l| if (l != .px) return false,
            else => {},
        };
        if (mm[2]) |l| if (l != .px) return false;
    }
    return true;
}

pub const Track = struct {
    min: Breadth,
    max: Breadth,
    fit_limit: ?v.LP = null,
    base: LU = 0,
    limit: LU = inf,
    pos: LU = 0,
    /// From an auto-fit repeat with no items: collapsed.
    collapsed: bool = false,
    auto_fit: bool = false,

    pub fn flexFactor(t: *const Track) ?f32 {
        if (t.collapsed) return null;
        return if (t.max == .fr) t.max.fr else null;
    }
};

pub const Item = struct {
    box: *Box,
    /// 0-based start line and span in each axis.
    col: i32 = 0,
    col_span: u32 = 1,
    row: i32 = 0,
    row_span: u32 = 1,
    col_set: bool = false,
    row_set: bool = false,
    // Contributions (margin box) in each axis.
    min_w: LU = 0,
    /// Minimum contribution for an `auto` minimum (0 for scroll containers).
    min_auto_w: LU = 0,
    max_w: LU = 0,
    height: LU = 0,
    baseline: LU = 0,
};

fn selfAlign(container: v.Align, self: v.Align) v.AlignKeyword {
    var a = self.kw;
    if (a == .auto) a = if (container.kw == .legacy) (container.legacy orelse .normal) else container.kw;
    if (a == .legacy) a = self.legacy orelse .normal;
    return switch (a) {
        .self_start, .flex_start, .left => .start,
        .self_end, .flex_end, .right => .end,
        .auto, .normal, .stretch, .baseline, .last_baseline, .center, .start, .end, .space_between, .space_around, .space_evenly, .anchor_center, .legacy => a,
    };
}

const Prepared = struct {
    items: []Item,
    cols: []Track,
    rows: []Track,
    col_names: []const []const []const u8,
    row_names: []const []const []const u8,
    col_gap: LU,
    row_gap: LU,
};

/// Builds the grid (explicit + implicit tracks) and places the items.
/// The items, tracks and placement data are in the layout's temporary
/// memory (Ctx.temp): only this layout of the container reads them (as
/// Blink's GridLayoutAlgorithm keeps its GridItems and track collections
/// for the layout pass); the line names kept for serialization are in
/// the arena.
fn prepare(ctx: *Ctx, b: *Box, content_w: ?LU, def_h: ?LU) !Prepared {
    const a = ctx.arena;
    const tmp = ctx.temp;
    const s = b.style;
    // (A calc() can come out negative: gaps aren't.)
    const col_gap = if (s.column_gap) |g| @max(0, unit.fromPx(g.resolve(unit.toPx(content_w orelse 0)))) else 0;
    const row_gap = if (s.row_gap) |g| @max(0, unit.fromPx(g.resolve(unit.toPx(def_h orelse 0)))) else 0;
    var ex_cols = try buildExplicit(a, s.rare.grid_template_columns, content_w, col_gap);
    var ex_rows = try buildExplicit(a, s.rare.grid_template_rows, def_h, row_gap);
    // grid-template-areas implies tracks when the lists are shorter.
    if (s.rare.grid_template_areas) |ar| {
        while (ex_cols.sizes.items.len < ar.columns) {
            const al = if (s.rare.grid_auto_columns.len > 0) s.rare.grid_auto_columns else &[_]TrackSize{.{ .breadth = .auto }};
            try ex_cols.sizes.append(a, al[ex_cols.sizes.items.len % al.len]);
            try ex_cols.names.append(a, .empty);
        }
        while (ex_rows.sizes.items.len < ar.rows.len) {
            const al = if (s.rare.grid_auto_rows.len > 0) s.rare.grid_auto_rows else &[_]TrackSize{.{ .breadth = .auto }};
            try ex_rows.sizes.append(a, al[ex_rows.sizes.items.len % al.len]);
            try ex_rows.names.append(a, .empty);
        }
    }
    const al_cols = try areaLines(tmp, s.rare.grid_template_areas, true);
    const al_rows = try areaLines(tmp, s.rare.grid_template_areas, false);

    var items: std.ArrayList(Item) = .empty;
    errdefer items.deinit(tmp);
    {
        var n: usize = 0;
        var c = b.first_child;
        while (c) |ch| : (c = ch.next_sibling) n += 1;
        try items.ensureTotalCapacityPrecise(tmp, n);
    }
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.isOutOfFlow() or ch.hidden_content) continue;
        const st = ch.style;
        var it: Item = .{ .box = ch };
        const cr = try resolveLines(st.grid_column_start, st.grid_column_end, &ex_cols, al_cols, tmp);
        const rr = try resolveLines(st.grid_row_start, st.grid_row_end, &ex_rows, al_rows, tmp);
        it.col_span = cr.span;
        it.row_span = rr.span;
        if (cr.start) |x| {
            it.col = x;
            it.col_set = true;
        }
        if (rr.start) |x| {
            it.row = x;
            it.row_set = true;
        }
        items.appendAssumeCapacity(it);
    }
    // Implicit tracks before line 1 (negative positions).
    var min_col: i32 = 0;
    var min_row: i32 = 0;
    for (items.items) |it| {
        if (it.col_set) min_col = @min(min_col, it.col);
        if (it.row_set) min_row = @min(min_row, it.row);
    }
    for (items.items) |*it| {
        if (it.col_set) it.col -= min_col;
        if (it.row_set) it.row -= min_row;
    }
    const before_cols: usize = @intCast(-min_col);
    const before_rows: usize = @intCast(-min_row);
    try placeItems(tmp, items.items, b, ex_cols.sizes.items.len + before_cols, ex_rows.sizes.items.len + before_rows);
    var n_cols: usize = ex_cols.sizes.items.len + before_cols;
    var n_rows: usize = ex_rows.sizes.items.len + before_rows;
    for (items.items) |it| {
        n_cols = @max(n_cols, @as(usize, @intCast(it.col)) + it.col_span);
        n_rows = @max(n_rows, @as(usize, @intCast(it.row)) + it.row_span);
    }
    const cols = try buildTracks(tmp, &ex_cols, s.rare.grid_auto_columns, before_cols, n_cols);
    const rows = try buildTracks(tmp, &ex_rows, s.rare.grid_auto_rows, before_rows, n_rows);
    // auto-fit: empty repeated tracks collapse.
    for ([_][]Track{ cols, rows }, 0..) |tracks, axis| {
        tracks_loop: for (tracks, 0..) |*t, i| {
            if (!t.auto_fit) continue :tracks_loop;
            var used = false;
            for (items.items) |it| {
                const st: usize = @intCast(if (axis == 0) it.col else it.row);
                const sp = if (axis == 0) it.col_span else it.row_span;
                if (i >= st and i < st + sp) used = true;
            }
            if (!used) t.collapsed = true;
        }
    }
    // Line names for serialization (explicit grid only).
    const toNames = struct {
        fn f(al: Allocator, ex: *const Explicit, before: usize) ![]const []const []const u8 {
            const out = try al.alloc([]const []const u8, ex.names.items.len + before);
            for (out) |*o| o.* = &.{};
            for (ex.names.items, 0..) |ns, i| out[i + before] = ns.items;
            return out;
        }
    }.f;
    return .{
        .items = items.items,
        .cols = cols,
        .rows = rows,
        .col_names = try toNames(a, &ex_cols, before_cols),
        .row_names = try toNames(a, &ex_rows, before_rows),
        .col_gap = col_gap,
        .row_gap = row_gap,
    };
}

fn areaSize(tracks: []const Track, start: i32, span: u32, gap: LU) LU {
    const st: usize = @intCast(start);
    var sum: LU = 0;
    var n: LU = 0;
    for (tracks[st..@min(tracks.len, st + span)]) |t| {
        sum += t.base;
        if (!t.collapsed) n += 1;
    }
    return sum + gap * @max(0, n - 1);
}

fn columnContributions(ctx: *Ctx, p: *Prepared, cb_w: LU) !void {
    for (p.items) |*it| {
        sizing_mod.resolveBoxModel(it.box, cb_w);
        const oi = try sizing_mod.outerIntrinsic(ctx, it.box);
        it.min_w = oi.min;
        it.max_w = oi.max;
        it.min_auto_w = oi.min;
        // Scroll containers have a zero automatic minimum.
        const st = it.box.style;
        if ((st.overflow_x != .visible and st.overflow_x != .clip) and st.min_width == .auto and st.width == .auto) it.min_auto_w = 0;
    }
}

/// The border-box width an item gets within its area.
fn itemWidth(ctx: *Ctx, b: *Box, it: *Item, area_w: LU) !LU {
    const ch = it.box;
    const horiz = ch.border.horizontal() + ch.padding.horizontal();
    if (sizing_mod.specifiedContentWidth(ch, area_w)) |w| return sizing_mod.minMaxConstrainWidth(ch, w, area_w) + horiz;
    const st = ch.style;
    const avail = area_w - ch.margin.left - ch.margin.right - horiz;
    const js = selfAlign(b.style.justify_items, st.justify_self);
    const auto_margin = st.margin_left == .auto or st.margin_right == .auto;
    const stretch = (js == .stretch or (js == .normal and ch.kind != .replaced)) and !auto_margin;
    if (stretch) return sizing_mod.minMaxConstrainWidth(ch, @max(0, avail), area_w) + horiz;
    const intr = try sizing_mod.intrinsicWidths(ctx, ch);
    return sizing_mod.minMaxConstrainWidth(ch, @min(@max(intr.min, avail), intr.max), area_w) + horiz;
}

/// Lays out a grid container whose width is set. Returns the content height.
pub fn layoutGrid(ctx: *Ctx, b: *Box, def_h: ?LU, cb_h: ?LU) Allocator.Error!LU {
    const s = b.style;
    const content_w = b.contentWidth();
    const content_x = b.border.left + b.padding.left;
    const content_y = b.border.top + b.padding.top;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.isOutOfFlow()) try ctx.recordStaticPosition(ch, b, content_x, content_y);
    }
    var p = try prepare(ctx, b, content_w, def_h);
    const jc = s.justify_content.kw;
    const ac = s.align_content.kw;

    // Columns.
    try columnContributions(ctx, &p, content_w);
    sizeTracks(p.cols, p.items, .cols, content_w, p.col_gap, .{ .stretch = jc == .normal or jc == .stretch });

    // Rows: item heights at their column area widths.
    const RowsJob = struct {
        b: *Box,
        p: *const Prepared,
        def_h: ?LU,
        fn run(j: *const @This(), wctx: *Ctx, it: *Item) Allocator.Error!void {
            const aw = areaSize(j.p.cols, it.col, it.col_span, j.p.col_gap);
            const w = try itemWidth(wctx, j.b, it, aw);
            const ch = it.box;
            const def_ih: ?LU = if (sizing_mod.specifiedContentHeight(ch, j.def_h)) |h| sizing_mod.minMaxConstrainHeight(ch, h, j.def_h) else null;
            // Only the size is read: the final layout follows.
            const saved_m = wctx.measuring;
            wctx.measuring = true;
            defer wctx.measuring = saved_m;
            try flex.layoutItem(wctx, ch, w, def_ih, aw, null);
            it.height = ch.margin.top + ch.height + ch.margin.bottom;
            it.baseline = ch.margin.top + (ch.first_baseline orelse ch.height);
        }
    };
    try forEachItem(ctx, p.items, &RowsJob{ .b = b, .p = &p, .def_h = def_h });
    sizeTracks(p.rows, p.items, .rows, def_h, p.row_gap, .{ .stretch = ac == .normal or ac == .stretch });

    // Content distribution and track positions.
    positionTracks(p.cols, content_w, p.col_gap, s.justify_content);
    var rows_total: LU = 0;
    {
        var n: LU = 0;
        for (p.rows) |t| {
            rows_total += t.base;
            if (!t.collapsed) n += 1;
        }
        rows_total += p.row_gap * @max(0, n - 1);
    }
    var content_h = rows_total;
    if (def_h) |dh| content_h = dh else {
        content_h = sizing_mod.minMaxConstrainHeight(b, rows_total, cb_h);
    }
    if (content_h != rows_total and def_h == null and (ac == .normal or ac == .stretch)) {
        // min-height made the container taller: stretch auto rows.
        sizeTracks(p.rows, p.items, .rows, content_h, p.row_gap, .{ .stretch = true });
    }
    positionTracks(p.rows, content_h, p.row_gap, s.align_content);

    // Baselines per row (align-self: baseline).
    var row_baseline: std.AutoHashMapUnmanaged(i32, LU) = .empty;
    defer row_baseline.deinit(ctx.temp);
    for (p.items) |*it| {
        const as = selfAlign(s.align_items, it.box.style.align_self);
        if (as == .baseline and it.row_span == 1) {
            const gop = try row_baseline.getOrPut(ctx.temp, it.row);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* = @max(gop.value_ptr.*, it.baseline);
        }
    }

    // Final item layout and alignment.
    try forEachItem(ctx, p.items, &FinalJob{ .b = b, .p = &p, .row_baseline = &row_baseline, .content_x = content_x, .content_y = content_y });

    // Baseline: the first item in the first row.
    b.first_baseline = null;
    b.last_baseline = null;
    var first: ?*Item = null;
    for (p.items) |*it| {
        if (first == null or it.row < first.?.row or (it.row == first.?.row and it.col < first.?.col)) first = it;
    }
    if (first) |it| {
        const ch = it.box;
        b.first_baseline = ch.y + (ch.first_baseline orelse ch.height);
        b.last_baseline = b.first_baseline;
    }

    // Used track sizes for getComputedStyle.
    const ex = try b.extMut(ctx.arena);
    ex.grid_cols = if (s.rare.grid_template_columns == .subgrid) &.{} else try trackPx(ctx.arena, p.cols);
    ex.grid_rows = if (s.rare.grid_template_rows == .subgrid) &.{} else try trackPx(ctx.arena, p.rows);
    ex.grid_col_names = p.col_names;
    ex.grid_row_names = p.row_names;
    return content_h;
}

fn trackPx(a: Allocator, tracks: []const Track) ![]const f32 {
    const out = try a.alloc(f32, tracks.len);
    for (tracks, 0..) |t, i| out[i] = unit.toPx(t.base);
    return out;
}

/// Positions tracks along an axis of size `size` with content distribution.
fn positionTracks(tracks: []Track, size: LU, gap: LU, al: v.Align) void {
    var total: LU = 0;
    var n: LU = 0;
    for (tracks) |t| {
        total += t.base;
        if (!t.collapsed) n += 1;
    }
    total += gap * @max(0, n - 1);
    const free = size - total;
    var kw = al.kw;
    if (free < 0 and al.overflow == .safe) kw = .start;
    var offset: LU = 0;
    var between: LU = 0;
    switch (kw) {
        .end, .flex_end, .right => offset = free,
        .center => offset = @divTrunc(free, 2),
        .space_between => {
            if (n > 1 and free > 0) between = @divTrunc(free, n - 1);
        },
        .space_around => {
            if (free > 0 and n > 0) {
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
        .auto, .normal, .stretch, .baseline, .last_baseline, .start, .self_start, .self_end, .flex_start, .left, .anchor_center, .legacy => {},
    }
    // Distributed space accumulates exactly (the last track ends flush).
    const dist_total: LU = switch (kw) {
        .space_between => if (n > 1 and free > 0) free else 0,
        .space_around => if (free > 0 and n > 0) free - @divTrunc(free, n) else 0,
        .space_evenly => if (free > 0) free - 2 * @divTrunc(free, n + 1) else 0,
        .auto, .normal, .stretch, .baseline, .last_baseline, .center, .start, .end, .self_start, .self_end, .flex_start, .flex_end, .left, .right, .anchor_center, .legacy => 0,
    };
    const n_between: LU = @max(1, n - 1);
    var pos = offset;
    var k: LU = 0;
    for (tracks) |*t| {
        if (t.collapsed) {
            t.pos = pos;
            continue;
        }
        const dist = if (n > 1) @divTrunc(dist_total * k, n_between) else 0;
        t.pos = pos + dist;
        pos += t.base + gap;
        k += 1;
    }
}

/// Min-/max-content widths of a grid container's content box.
pub fn intrinsicWidths(ctx: *Ctx, b: *Box) Allocator.Error!sizing_mod.Intrinsic {
    var p = try prepare(ctx, b, null, null);
    try columnContributions(ctx, &p, 0);
    const sum = struct {
        fn f(tracks: []const Track, gap: LU) LU {
            var t: LU = 0;
            var n: LU = 0;
            for (tracks) |tr| {
                t += tr.base;
                if (!tr.collapsed) n += 1;
            }
            return t + gap * @max(0, n - 1);
        }
    }.f;
    sizeTracks(p.cols, p.items, .cols, null, p.col_gap, .{ .mode = .min_content });
    const min = sum(p.cols, p.col_gap);
    sizeTracks(p.cols, p.items, .cols, null, p.col_gap, .{ .mode = .max_content });
    const max = sum(p.cols, p.col_gap);
    return .{ .min = min, .max = @max(min, max) };
}

/// The final layout and alignment of the items of grid container `b`.
const FinalJob = struct {
    b: *Box,
    p: *const Prepared,
    /// The largest baseline of the row's baseline-aligned items, by row.
    row_baseline: *const std.AutoHashMapUnmanaged(i32, LU),
    content_x: LU,
    content_y: LU,

    fn run(j: *const FinalJob, wctx: *Ctx, it: *Item) Allocator.Error!void {
        try finalItem(wctx, j, it);
    }
};

/// The final layout and alignment of one grid item.
fn finalItem(ctx: *Ctx, j: *const FinalJob, it: *Item) Allocator.Error!void {
    const b = j.b;
    const p = j.p;
    const s = b.style;
    const ch = it.box;
    const st = ch.style;
    const ax = p.cols[@intCast(it.col)].pos;
    const ay = p.rows[@intCast(it.row)].pos;
    const aw = areaSize(p.cols, it.col, it.col_span, p.col_gap);
    const ah = areaSize(p.rows, it.row, it.row_span, p.row_gap);
    const w = try itemWidth(ctx, b, it, aw);
    const as = selfAlign(s.align_items, st.align_self);
    const v_auto_margin = st.margin_top == .auto or st.margin_bottom == .auto;
    const stretch_h = (as == .stretch or (as == .normal and ch.kind != .replaced)) and st.height == .auto and !v_auto_margin;
    var def_ih: ?LU = if (sizing_mod.specifiedContentHeight(ch, ah)) |h| sizing_mod.minMaxConstrainHeight(ch, h, ah) else null;
    if (stretch_h) def_ih = sizing_mod.minMaxConstrainHeight(ch, @max(0, ah - ch.margin.top - ch.margin.bottom - ch.border.vertical() - ch.padding.vertical()), ah);
    sizing_mod.computeRelOffset(ch, aw, ah);
    try flex.layoutItem(ctx, ch, w, def_ih, aw, ah);
    // Horizontal.
    const free_x = aw - ch.margin.left - w - ch.margin.right;
    var off_x: LU = 0;
    if (st.margin_left == .auto and st.margin_right == .auto) {
        off_x = @divTrunc(@max(0, free_x), 2);
    } else if (st.margin_left == .auto) {
        off_x = @max(0, free_x);
    } else if (st.margin_right == .auto) {
        off_x = 0;
    } else {
        const js = selfAlign(s.justify_items, st.justify_self);
        off_x = switch (js) {
            .end => free_x,
            .center => @divTrunc(free_x, 2),
            .auto, .normal, .stretch, .baseline, .last_baseline, .start, .self_start, .self_end, .flex_start, .flex_end, .left, .right, .space_between, .space_around, .space_evenly, .anchor_center, .legacy => 0,
        };
        if (free_x < 0 and st.justify_self.overflow == .safe) off_x = 0;
    }
    // Vertical.
    const free_y = ah - ch.margin.top - ch.height - ch.margin.bottom;
    var off_y: LU = 0;
    if (st.margin_top == .auto and st.margin_bottom == .auto) {
        off_y = @divTrunc(@max(0, free_y), 2);
    } else if (st.margin_top == .auto) {
        off_y = @max(0, free_y);
    } else if (st.margin_bottom == .auto) {
        off_y = 0;
    } else {
        off_y = switch (as) {
            .end => free_y,
            .center => @divTrunc(free_y, 2),
            .baseline => if (j.row_baseline.get(it.row)) |mb| mb - (ch.margin.top + (ch.first_baseline orelse ch.height)) else 0,
            .last_baseline => free_y,
            .auto, .normal, .stretch, .start, .self_start, .self_end, .flex_start, .flex_end, .left, .right, .space_between, .space_around, .space_evenly, .anchor_center, .legacy => 0,
        };
    }
    ch.x = j.content_x + ax + ch.margin.left + off_x;
    ch.y = j.content_y + ay + ch.margin.top + off_y;
    ch.laid_out = true;
}

/// Runs `job.run(ctx, item)` for each item: in order on this thread, or,
/// at the top level of a parallel layout, on forked contexts on the thread
/// pool (items are independent formatting contexts), joined in item order.
/// A forked context lays out a run of consecutive items in order (a
/// context per item would make a large one per item).
/// Boxes in the grid items below which they are laid out on one thread.
const min_parallel_boxes = 256;

/// Runs of items per thread in a parallel layout (see forEachItem).
const runs_per_thread = 8;

/// Boxes in the subtree of `b` (`b` included), counting no further than `limit`.
fn countBoxes(b: *const Box, limit: usize) usize {
    var n: usize = 1;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (n >= limit) break;
        n += countBoxes(ch, limit - n);
    }
    return n;
}

/// Relayouts: the boxes of this build in the subtree of `b` (a reused
/// box's subtree has none: it counts as one).
fn countNew(b: *const Box, g: u32, limit: usize) usize {
    if (b.gen != g) return 1;
    var n: usize = 1;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (n >= limit) break;
        n += countNew(ch, g, limit - n);
    }
    return n;
}

fn forEachItem(ctx: *Ctx, items: []Item, job: anytype) Allocator.Error!void {
    const io = ctx.io orelse {
        for (items) |*it| try job.run(ctx, it);
        return;
    };
    if (ctx.parent != null or ctx.intrinsic_pass or items.len < 2) {
        for (items) |*it| try job.run(ctx, it);
        return;
    }
    // Threads cost more than they save on small items.
    // (Relayouts: a reused item with a kept layout is likely not laid out
    // again.)
    var boxes: usize = 0;
    for (items) |*it| {
        boxes += if (ctx.reuse_gen) |g| countNew(it.box, g, min_parallel_boxes - boxes) else countBoxes(it.box, min_parallel_boxes - boxes);
        if (boxes >= min_parallel_boxes) break;
    }
    if (boxes < min_parallel_boxes) {
        for (items) |*it| try job.run(ctx, it);
        return;
    }
    var text: text_mod.LockedText = .{ .inner = ctx.text };
    var images: ?text_mod.LockedImages = if (ctx.images) |ib| .{ .inner = ib } else null;
    const threads = @min(std.Thread.getCpuCount() catch 1, items.len);
    // (Runs of about the same number of items, several per thread to
    // even out the work.)
    const n_runs = @min(items.len, threads * runs_per_thread);
    // (Only this function reads them: the layout's temporary memory.)
    const forks = try ctx.temp.alloc(Ctx, n_runs);
    const errs = try ctx.temp.alloc(?Allocator.Error, n_runs);
    var arena_lock: std.atomic.Value(bool) = .init(false);
    for (forks, errs) |*w, *e| {
        w.* = ctx.fork(text.backend(), if (images) |*im| im.backend() else null);
        e.* = null;
    }
    const Shared = struct {
        items: []Item,
        forks: []Ctx,
        errs: []?Allocator.Error,
        job: @TypeOf(job),
        next: std.atomic.Value(usize) = .init(0),
        parent: Allocator,
        lock: *std.atomic.Value(bool),
        fn work(sh: *@This()) void {
            // (One allocator per thread: chunks of the layout's arena.)
            var fa: layout.ForkAllocator = .{ .parent = sh.parent, .lock = sh.lock };
            const n = sh.forks.len;
            while (true) {
                const r = sh.next.fetchAdd(1, .monotonic);
                if (r >= n) return;
                const w = &sh.forks[r];
                w.arena = fa.allocator();
                for (sh.items[r * sh.items.len / n .. (r + 1) * sh.items.len / n]) |*it| {
                    sh.job.run(w, it) catch |e| {
                        sh.errs[r] = e;
                        break;
                    };
                }
            }
        }
    };
    var sh: Shared = .{ .items = items, .forks = forks, .errs = errs, .job = job, .parent = ctx.arena, .lock = &arena_lock };
    var g: std.Io.Group = .init;
    var k: usize = 1;
    while (k < threads) : (k += 1) g.async(io, Shared.work, .{&sh});
    sh.work();
    // The tasks are done either way (and this thread ran any run no task
    // took): keep a cancelation request for the caller's next cancelation
    // point.
    g.await(io) catch |err| switch (err) {
        error.Canceled => io.recancel(),
    };
    defer for (forks) |*w| w.deinitScratch();
    for (errs) |e| if (e) |err| return err;
    for (forks) |*w| try ctx.join(w);
}
