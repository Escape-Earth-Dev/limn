//! Table column widths: the automatic and fixed table layout algorithms
//! (CSS 2.1 17.5.2) and the distribution of widths over columns.

const std = @import("std");
const unit = @import("unit.zig");
const LU = unit.LU;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const layout = @import("layout.zig");
const sizing_mod = @import("sizing.zig");
const Ctx = layout.Ctx;
const Cell = @import("table.zig").Cell;
const Column = @import("table.zig").Column;
const Grid = @import("table.zig").Grid;
const applyCollapsed = @import("table.zig").applyCollapsed;
const spacingH = @import("table.zig").spacingH;

pub fn computeColumnWidths(ctx: *Ctx, table: *Box, g: *Grid) !void {
    const sh = spacingH(table);
    // Cell intrinsic widths (border box).
    for (g.cells.items) |*cell| {
        const r = try sizing_mod.outerIntrinsic(ctx, cell.box);
        cell.min = r.min;
        cell.max = r.max;
        if (cell.box.collapsed != null) {
            // outerIntrinsic used the full borders.
            const full = cell.box.border.horizontal();
            applyCollapsed(cell.box);
            const diff = full - cell.box.border.horizontal();
            cell.min -= diff;
            cell.max -= diff;
        }
        if (cell.box.style.width == .px) {
            const w = unit.fromPx(cell.box.style.width.px);
            const bw: LU = if (cell.box.style.box_sizing == .border_box) w else w + cell.box.border.horizontal() + cell.box.padding.horizontal();
            cell.min = @max(cell.min, 0);
            cell.max = @max(cell.min, bw);
            if (cell.col_span == 1) {
                const col = &g.cols.items[cell.col];
                col.fixed = @max(col.fixed orelse 0, bw);
            }
        } else if (cell.box.style.width == .percent and cell.col_span == 1) {
            const col = &g.cols.items[cell.col];
            col.percent = @max(col.percent orelse 0, cell.box.style.width.percent);
        }
    }
    // Single-span cells first.
    for (g.cells.items) |cell| {
        if (cell.col_span != 1) continue;
        const col = &g.cols.items[cell.col];
        col.min = @max(col.min, cell.min);
        col.max = @max(col.max, cell.max);
    }
    applyColumnBoxes(g);
    for (g.cols.items) |*col| {
        if (col.fixed) |f| {
            col.max = @max(col.min, f);
        }
    }
    // Spanning cells distribute their excess, narrower spans first (like Blink).
    var spanning: std.ArrayList(Cell) = .empty;
    errdefer spanning.deinit(ctx.arena);
    for (g.cells.items) |cell| {
        if (cell.col_span > 1) try spanning.append(ctx.arena, cell);
    }
    std.mem.sort(Cell, spanning.items, {}, struct {
        fn lt(_: void, a: Cell, b: Cell) bool {
            return a.col_span < b.col_span;
        }
    }.lt);
    for (spanning.items) |cell| {
        const cols = g.cols.items[cell.col .. cell.col + cell.col_span];
        const spacing = sh * @as(LU, @intCast(cell.col_span - 1));
        var sum_min: LU = spacing;
        var sum_max: LU = spacing;
        for (cols) |c| {
            sum_min += c.min;
            sum_max += c.max;
        }
        if (cell.min > sum_min) distribute(cols, cell.min - sum_min, .min);
        if (cell.max > sum_max) distribute(cols, cell.max - sum_max, .max);
        for (cols) |*c| c.max = @max(c.max, c.min);
    }
}

/// Widths specified on <col>/<colgroup> constrain their columns; a column
/// without its own width takes its group's.
fn applyColumnBoxes(g: *Grid) void {
    var col_i: usize = 0;
    for (g.col_boxes.items) |cb| {
        if (cb.kind == .table_column_group and cb.first_child != null) {
            var cc = cb.first_child;
            while (cc) |col| : (cc = col.next_sibling) {
                const own = col.style.width;
                const w = if (own == .px or own == .percent) own else cb.style.width;
                constrainColumns(g, col_i, col.col_span, w);
                col_i += col.col_span;
            }
        } else {
            constrainColumns(g, col_i, cb.col_span, cb.style.width);
            col_i += cb.col_span;
        }
    }
}

fn constrainColumns(g: *Grid, start: usize, span: u32, w: anytype) void {
    var i = start;
    while (i < start + span and i < g.cols.items.len) : (i += 1) {
        const col = &g.cols.items[i];
        switch (w) {
            .px => |p| col.fixed = @max(col.fixed orelse 0, unit.fromPx(p)),
            .percent => |p| col.percent = @max(col.percent orelse 0, p),
            else => {},
        }
    }
}

const Which = enum { min, max };

fn distribute(cols: []Column, extra: LU, which: Which) void {
    var total: i64 = 0;
    for (cols) |c| total += if (which == .min) c.max else c.max;
    var remaining = extra;
    for (cols, 0..) |*c, i| {
        const share: LU = if (i == cols.len - 1)
            remaining
        else if (total > 0)
            @as(LU, @intCast(@divTrunc(@as(i64, extra) * c.max, total)))
        else
            @divTrunc(extra, @as(LU, @intCast(cols.len)));
        remaining -= share;
        switch (which) {
            .min => c.min += share,
            .max => c.max += share,
        }
    }
}

/// The fixed table layout algorithm (CSS 2.1 17.5.2.1): column widths from
/// <col> elements and the cells of the first row; the rest is shared.
pub fn fixedColumnWidths(g: *Grid, avail: LU) void {
    const n = g.cols.items.len;
    if (n == 0) return;
    var assigned = g.cols.allocatedSlice()[0..n];
    _ = &assigned;
    var set = [_]bool{false} ** 256;
    for (g.cols.items, 0..) |*c, i| {
        c.width = 0;
        if (c.fixed) |f| if (i < set.len) {
            c.width = f;
            set[i] = true;
        };
    }
    for (g.cells.items) |cell| {
        if (cell.row != 0) continue;
        const st = cell.box.style;
        if (st.width != .px) continue;
        const w = unit.fromPx(st.width.px);
        const bw: LU = if (st.box_sizing == .border_box) w else w + cell.box.border.horizontal() + cell.box.padding.horizontal();
        const per = @divTrunc(bw, @as(LU, @intCast(cell.col_span)));
        for (cell.col..cell.col + cell.col_span) |k| if (k < set.len and !set[k]) {
            g.cols.items[k].width = per;
            set[k] = true;
        };
    }
    var used: LU = 0;
    var free_cols: LU = 0;
    for (g.cols.items, 0..) |c, i| {
        if (i < set.len and set[i]) used += c.width else free_cols += 1;
    }
    const rest = @max(0, avail - used);
    if (free_cols > 0) {
        const each = @divTrunc(rest, free_cols);
        for (g.cols.items, 0..) |*c, i| if (i >= set.len or !set[i]) {
            c.width = each;
        };
    } else if (rest > 0) {
        // Extra space goes to all columns proportionally.
        const each = @divTrunc(rest, @as(LU, @intCast(n)));
        for (g.cols.items) |*c| c.width += each;
    }
}

const ColKind = enum { percent, fixed, auto };

fn colKind(c: Column) ColKind {
    if (c.percent != null) return .percent;
    if (c.fixed != null) return .fixed;
    return .auto;
}

/// Splits `amount` over the columns of `kind` in proportion to `weight`
/// (evenly if all weights are zero), adding to their widths.
/// Shares `amount` among the columns of `kind` (all when null) in
/// proportion to `weight.of(column)` (evenly when the weights sum to 0):
/// `weight` is a namespace or a value with an `of` method.
fn distributeTo(cols: []Column, kind: ?ColKind, amount: LU, weight: anytype) void {
    var total: i64 = 0;
    var count: i64 = 0;
    var last: ?usize = null;
    for (cols, 0..) |c, i| {
        if (kind != null and colKind(c) != kind.?) continue;
        total += weight.of(c);
        count += 1;
        last = i;
    }
    if (count == 0) return;
    var remaining = amount;
    for (cols, 0..) |*c, i| {
        if (kind != null and colKind(c.*) != kind.?) continue;
        const share: LU = if (i == last.?) remaining else if (total > 0) @intCast(@divTrunc(@as(i64, amount) * weight.of(c.*), total)) else @intCast(@divTrunc(@as(i64, amount), count));
        c.width += share;
        remaining -= share;
    }
}

/// Column weight: the room between a column's minimum and maximum.
const max_minus_min = struct {
    fn of(c: Column) i64 {
        return c.max - c.min;
    }
};

/// Auto table layout: distributes `target` (the space for columns) like
/// Blink's DistributeInlineSizeToComputedInlineSizeAuto, using successively
/// larger guesses: all minimums, percentage columns at their percentage,
/// fixed columns at their width, auto columns at their maximum.
pub fn distributeColumnSpace(cols: []Column, target: LU) void {
    var min_guess: LU = 0;
    var percent_guess: LU = 0;
    var fixed_guess: LU = 0;
    var auto_guess: LU = 0;
    for (cols) |*c| {
        const pct: LU = if (c.percent) |p| @max(c.min, @as(LU, @intFromFloat(@as(f32, @floatFromInt(target)) * p / 100))) else 0;
        min_guess += c.min;
        switch (colKind(c.*)) {
            .percent => {
                percent_guess += pct;
                fixed_guess += pct;
                auto_guess += pct;
            },
            .fixed => {
                percent_guess += c.min;
                fixed_guess += c.max;
                auto_guess += c.max;
            },
            .auto => {
                percent_guess += c.min;
                fixed_guess += c.min;
                auto_guess += c.max;
            },
        }
        // Start every column at its guess for the stage we end up in.
        c.width = c.min;
    }
    if (target <= min_guess) return;
    const pctSize = struct {
        fn f(c: Column, t: LU) LU {
            return @max(c.min, @as(LU, @intFromFloat(@as(f32, @floatFromInt(t)) * c.percent.? / 100)));
        }
    }.f;
    if (target < percent_guess) {
        // Percentage columns grow from their minimum towards their percentage.
        const Growth = struct {
            target: LU,
            fn of(gr: @This(), c: Column) i64 {
                return pctSize(c, gr.target) - c.min;
            }
        };
        distributeTo(cols, .percent, target - min_guess, Growth{ .target = target });
        return;
    }
    for (cols) |*c| {
        if (colKind(c.*) == .percent) c.width = pctSize(c.*, target);
    }
    if (target < fixed_guess) {
        distributeTo(cols, .fixed, target - percent_guess, max_minus_min);
        return;
    }
    for (cols) |*c| {
        if (colKind(c.*) == .fixed) c.width = c.max;
    }
    if (target < auto_guess) {
        distributeTo(cols, .auto, target - fixed_guess, max_minus_min);
        return;
    }
    for (cols) |*c| {
        if (colKind(c.*) == .auto) c.width = c.max;
    }
    const extra = target - auto_guess;
    if (extra <= 0) return;
    var has = [_]bool{ false, false, false };
    for (cols) |c| has[@intFromEnum(colKind(c))] = true;
    const max_weight = struct {
        fn of(c: Column) i64 {
            return c.max;
        }
    };
    if (has[@intFromEnum(ColKind.auto)]) {
        distributeTo(cols, .auto, extra, max_weight);
    } else if (has[@intFromEnum(ColKind.fixed)]) {
        distributeTo(cols, .fixed, extra, max_weight);
    } else if (has[@intFromEnum(ColKind.percent)]) {
        distributeTo(cols, .percent, extra, struct {
            fn of(c: Column) i64 {
                return @intFromFloat(c.percent.? * 64);
            }
        });
    }
}
