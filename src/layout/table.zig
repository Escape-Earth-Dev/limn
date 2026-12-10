//! Table layout (CSS 2.1 tables, automatic table layout, separated borders).

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("../css/values.zig");
const unit = @import("unit.zig");
const LU = unit.LU;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const layout = @import("layout.zig");
const Ctx = layout.Ctx;

const Cell = struct {
    box: *Box,
    row: u32,
    col: u32,
    row_span: u32,
    col_span: u32,
    min: LU = 0,
    max: LU = 0,
};

const Row = struct {
    box: *Box,
    section: *Box,
    y: LU = 0,
    height: LU = 0,
    baseline: ?LU = null,
};

const Column = struct {
    min: LU = 0,
    max: LU = 0,
    width: LU = 0,
    x: LU = 0,
    /// Fixed width from a cell `width` (px).
    fixed: ?LU = null,
    /// Percentage width from a cell `width`.
    percent: ?f32 = null,
};

const Grid = struct {
    sections: std.ArrayList(*Box) = .empty,
    rows: std.ArrayList(Row) = .empty,
    cells: std.ArrayList(Cell) = .empty,
    cols: std.ArrayList(Column) = .empty,
    captions: std.ArrayList(*Box) = .empty,
    col_boxes: std.ArrayList(*Box) = .empty,
};

fn buildGrid(ctx: *Ctx, table: *Box) !Grid {
    const a = ctx.arena;
    var g: Grid = .{};
    var head: ?*Box = null;
    var foot: ?*Box = null;
    var bodies: std.ArrayList(*Box) = .empty;
    var c = table.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        switch (ch.kind) {
            .table_caption => try g.captions.append(a, ch),
            .table_column_group, .table_column => try g.col_boxes.append(a, ch),
            .table_section => {
                if (ch.style.display == .table_header_group and head == null) {
                    head = ch;
                } else if (ch.style.display == .table_footer_group and foot == null) {
                    foot = ch;
                } else try bodies.append(a, ch);
            },
            else => {},
        }
    }
    if (head) |h| try g.sections.append(a, h);
    try g.sections.appendSlice(a, bodies.items);
    if (foot) |f| try g.sections.append(a, f);

    // Slot occupancy for rowspans: per column, the row index until which it's taken.
    var occupied: std.ArrayList(u32) = .empty; // occupied[col] = first free row index
    for (g.sections.items) |sec| {
        const sec_first_row: u32 = @intCast(g.rows.items.len);
        var sec_rows: u32 = 0;
        var r = sec.first_child;
        while (r) |row| : (r = row.next_sibling) {
            if (row.kind == .table_row) sec_rows += 1;
        }
        // Rowspans don't extend past their section.
        for (occupied.items) |*o| o.* = @min(o.*, sec_first_row);
        r = sec.first_child;
        while (r) |row| : (r = row.next_sibling) {
            if (row.kind != .table_row) continue;
            const row_index: u32 = @intCast(g.rows.items.len);
            try g.rows.append(a, .{ .box = row, .section = sec });
            var col: u32 = 0;
            var cc = row.first_child;
            while (cc) |cell| : (cc = cell.next_sibling) {
                if (cell.kind != .table_cell) continue;
                while (col < occupied.items.len and occupied.items[col] > row_index) col += 1;
                const rs: u32 = if (cell.row_span == 0) (sec_first_row + sec_rows - row_index) else @min(cell.row_span, sec_first_row + sec_rows - row_index);
                const cs = cell.col_span;
                while (occupied.items.len < col + cs) try occupied.append(a, 0);
                for (col..col + cs) |k| occupied.items[k] = row_index + @max(rs, 1);
                cell.col_index = col;
                try g.cells.append(a, .{ .box = cell, .row = row_index, .col = col, .row_span = @max(rs, 1), .col_span = cs });
                col += cs;
            }
        }
    }
    var ncols: usize = occupied.items.len;
    // Columns defined by <col>/<colgroup>.
    var col_count: usize = 0;
    for (g.col_boxes.items) |cb| {
        if (cb.kind == .table_column_group and cb.first_child != null) {
            var cc = cb.first_child;
            while (cc) |col| : (cc = col.next_sibling) col_count += col.col_span;
        } else col_count += cb.col_span;
    }
    ncols = @max(ncols, col_count);
    try g.cols.appendNTimes(a, .{}, ncols);
    return g;
}

// ----------------------------------------------------------------------
// Collapsing borders (CSS 2.1 17.6.2)

const Side = box_mod.CollapsedSide;

fn styleRank(s: v.BorderStyle) u8 {
    return switch (s) {
        .double => 8,
        .solid => 7,
        .dashed => 6,
        .dotted => 5,
        .ridge => 4,
        .outset => 3,
        .groove => 2,
        .inset => 1,
        else => 0,
    };
}

fn sideOf(b: *const Box, side: usize) Side {
    const s = b.style;
    const si: u8 = @intCast(side);
    return switch (side) {
        0 => .{ .width = s.border_top_width, .style = s.border_top_style, .color = s.border_top_color, .src = b, .src_side = si },
        1 => .{ .width = s.border_right_width, .style = s.border_right_style, .color = s.border_right_color, .src = b, .src_side = si },
        2 => .{ .width = s.border_bottom_width, .style = s.border_bottom_style, .color = s.border_bottom_color, .src = b, .src_side = si },
        else => .{ .width = s.border_left_width, .style = s.border_left_style, .color = s.border_left_color, .src = b, .src_side = si },
    };
}

/// The winner of two conflicting borders (`a` has priority when equal).
fn winner(a: Side, b: Side) Side {
    if (a.style == .hidden) return .{ .style = .hidden };
    if (b.style == .hidden) return .{ .style = .hidden };
    const a_none = a.style == .none or a.width <= 0;
    const b_none = b.style == .none or b.width <= 0;
    if (a_none and b_none) return .{};
    if (a_none) return b;
    if (b_none) return a;
    if (a.width != b.width) return if (a.width > b.width) a else b;
    if (styleRank(a.style) != styleRank(b.style)) return if (styleRank(a.style) > styleRank(b.style)) a else b;
    return a;
}

/// The cell covering each slot of the grid (row-major; the first one in
/// cell order where cells overlap), as index + 1, or 0.
const SlotMap = struct {
    slots: []u32,
    ncols: u32,

    fn init(a: std.mem.Allocator, g: *const Grid) !SlotMap {
        const nrows: u32 = @intCast(g.rows.items.len);
        const ncols: u32 = @intCast(g.cols.items.len);
        const slots = try a.alloc(u32, @as(usize, nrows) * ncols);
        @memset(slots, 0);
        for (g.cells.items, 0..) |c, i| {
            var r = c.row;
            while (r < @min(c.row + c.row_span, nrows)) : (r += 1) {
                var k = c.col;
                while (k < @min(c.col + c.col_span, ncols)) : (k += 1) {
                    const slot = &slots[@as(usize, r) * ncols + k];
                    if (slot.* == 0) slot.* = @intCast(i + 1);
                }
            }
        }
        return .{ .slots = slots, .ncols = ncols };
    }
};

fn cellAt(g: *const Grid, m: *const SlotMap, row: u32, col: u32) ?*const Cell {
    if (col >= m.ncols or @as(usize, row) * m.ncols + col >= m.slots.len) return null;
    const i = m.slots[@as(usize, row) * m.ncols + col];
    return if (i == 0) null else &g.cells.items[i - 1];
}

/// Resolves the collapsed borders of every cell.
fn collapseBorders(ctx: *Ctx, table: *Box, g: *Grid) !void {
    const nrows: u32 = @intCast(g.rows.items.len);
    const ncols: u32 = @intCast(g.cols.items.len);
    const map = try SlotMap.init(ctx.arena, g);
    for (g.cells.items) |*cell| {
        const sides = try ctx.arena.create([4]Side);
        const row = g.rows.items[cell.row];
        const last_row = g.rows.items[cell.row + cell.row_span - 1];
        for (0..4) |si| {
            var w = sideOf(cell.box, si);
            // Neighbouring cells along the edge.
            switch (si) {
                0 => if (cell.row > 0) {
                    var cc = cell.col;
                    while (cc < cell.col + cell.col_span) : (cc += 1) if (cellAt(g, &map, cell.row - 1, cc)) |n| {
                        w = winner(w, sideOf(n.box, 2));
                    };
                },
                2 => if (cell.row + cell.row_span < nrows) {
                    var cc = cell.col;
                    while (cc < cell.col + cell.col_span) : (cc += 1) if (cellAt(g, &map, cell.row + cell.row_span, cc)) |n| {
                        w = winner(w, sideOf(n.box, 0));
                    };
                },
                3 => if (cell.col > 0) {
                    var rr = cell.row;
                    while (rr < cell.row + cell.row_span) : (rr += 1) if (cellAt(g, &map, rr, cell.col - 1)) |n| {
                        w = winner(w, sideOf(n.box, 1));
                    };
                },
                1 => if (cell.col + cell.col_span < ncols) {
                    var rr = cell.row;
                    while (rr < cell.row + cell.row_span) : (rr += 1) if (cellAt(g, &map, rr, cell.col + cell.col_span)) |n| {
                        w = winner(w, sideOf(n.box, 3));
                    };
                },
                else => {},
            }
            // Rows (top/bottom edges), then the table at its edges.
            if (si == 0) w = winner(w, sideOf(row.box, 0));
            if (si == 2) w = winner(w, sideOf(last_row.box, 2));
            if (si == 0 and cell.row > 0) w = winner(w, sideOf(g.rows.items[cell.row - 1].box, 2));
            const at_edge = switch (si) {
                0 => cell.row == 0,
                1 => cell.col + cell.col_span >= ncols,
                2 => cell.row + cell.row_span >= nrows,
                else => cell.col == 0,
            };
            if (at_edge) w = winner(w, sideOf(table, si));
            if (w.style == .hidden or w.style == .none) w.width = 0;
            sides[si] = w;
        }
        cell.box.collapsed = sides;
        cell.box.collapsed_paint = .{ true, cell.col + cell.col_span >= ncols, cell.row + cell.row_span >= nrows, true };
    }
}

/// Collapsed model: a cell's border box includes half of each collapsed border.
fn applyCollapsed(cell: *Box) void {
    const sides = cell.collapsed orelse return;
    cell.border = .{
        .top = unit.fromPx(sides[0].width / 2),
        .right = unit.fromPx(sides[1].width / 2),
        .bottom = unit.fromPx(sides[2].width / 2),
        .left = unit.fromPx(sides[3].width / 2),
    };
}

/// The table's own border: half of the collapsed outer borders.
fn applyCollapsedTable(table: *Box, g: *const Grid) void {
    if (table.style.border_collapse != .collapse or g.cells.items.len == 0) return;
    var b: [4]f32 = .{ 0, 0, 0, 0 };
    const ncols: u32 = @intCast(g.cols.items.len);
    const nrows: u32 = @intCast(g.rows.items.len);
    for (g.cells.items) |cell| {
        const sides = cell.box.collapsed orelse continue;
        if (cell.row == 0) b[0] = @max(b[0], sides[0].width);
        if (cell.col + cell.col_span >= ncols and cell.row == 0) b[1] = @max(b[1], sides[1].width);
        if (cell.row + cell.row_span >= nrows) b[2] = @max(b[2], sides[2].width);
        if (cell.col == 0 and cell.row == 0) b[3] = @max(b[3], sides[3].width);
    }
    table.border = .{ .top = unit.fromPx(b[0] / 2), .right = unit.fromPx(b[1] / 2), .bottom = unit.fromPx(b[2] / 2), .left = unit.fromPx(b[3] / 2) };
}

fn spacingH(table: *const Box) LU {
    return if (table.style.border_collapse == .separate) unit.fromPx(table.style.border_spacing[0]) else 0;
}
fn spacingV(table: *const Box) LU {
    return if (table.style.border_collapse == .separate) unit.fromPx(table.style.border_spacing[1]) else 0;
}

fn computeColumnWidths(ctx: *Ctx, table: *Box, g: *Grid) !void {
    const sh = spacingH(table);
    // Cell intrinsic widths (border box).
    for (g.cells.items) |*cell| {
        const r = try layout.outerIntrinsic(ctx, cell.box);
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
        var share: LU = undefined;
        if (i == cols.len - 1) {
            share = remaining;
        } else if (total > 0) {
            share = @as(LU, @intCast(@divTrunc(@as(i64, extra) * c.max, total)));
        } else {
            share = @divTrunc(extra, @as(LU, @intCast(cols.len)));
        }
        remaining -= share;
        switch (which) {
            .min => c.min += share,
            .max => c.max += share,
        }
    }
}

pub fn intrinsicWidths(ctx: *Ctx, table: *Box) !layout.Intrinsic {
    layout.resolveBoxModel(table, 0);
    var g = try buildGrid(ctx, table);
    if (table.style.border_collapse == .collapse) {
        try collapseBorders(ctx, table, &g);
        applyCollapsedTable(table, &g);
    }
    try computeColumnWidths(ctx, table, &g);
    const sh = spacingH(table);
    const n: LU = @intCast(g.cols.items.len);
    const outer = table.border.horizontal() + table.padding.horizontal() + (if (n > 0) sh * (n + 1) else 0);
    var r: layout.Intrinsic = .{ .min = outer, .max = outer };
    for (g.cols.items) |c| {
        r.min += c.min;
        r.max += c.max;
    }
    for (g.captions.items) |cap| {
        const ci = try layout.outerIntrinsic(ctx, cap);
        r.min = @max(r.min, ci.min);
    }
    if (table.style.width == .px) {
        const w = unit.fromPx(table.style.width.px);
        r.min = @max(r.min, w);
        r.max = @max(r.min, w);
    }
    return r;
}

/// Lays out a table box. The box's border box includes its captions.
pub fn layoutTable(ctx: *Ctx, table: *Box, cb_width: LU, forced_width: ?LU) Allocator.Error!void {
    _ = forced_width;
    layout.resolveBoxModel(table, cb_width);
    var g = try buildGrid(ctx, table);
    if (table.style.border_collapse == .collapse) {
        try collapseBorders(ctx, table, &g);
        applyCollapsedTable(table, &g);
    }
    try computeColumnWidths(ctx, table, &g);
    const ncols: LU = @intCast(g.cols.items.len);
    // Border spacing only applies between and around existing columns/rows.
    const sh: LU = if (ncols > 0) spacingH(table) else 0;
    const sv: LU = if (g.rows.items.len > 0 and ncols > 0) spacingV(table) else 0;
    const frame_h = table.border.horizontal() + table.padding.horizontal() + (if (ncols > 0) sh * (ncols + 1) else 0);

    var sum_min: LU = 0;
    var sum_max: LU = 0;
    for (g.cols.items) |c| {
        sum_min += c.min;
        sum_max += c.max;
    }
    var cap_min: LU = 0;
    for (g.captions.items) |cap| {
        const ci = try layout.outerIntrinsic(ctx, cap);
        cap_min = @max(cap_min, ci.min);
    }
    const table_min = @max(sum_min + frame_h, cap_min);
    const table_max = @max(sum_max + frame_h, table_min);

    // Used table width (border box).
    const s = table.style;
    const ml: LU = if (s.margin_left == .auto) 0 else table.margin.left;
    const mr: LU = if (s.margin_right == .auto) 0 else table.margin.right;
    const avail = cb_width - ml - mr;
    var width: LU = undefined;
    switch (s.width) {
        .px, .percent => {
            var w = layout.resolveLength(s.width, cb_width);
            if (s.box_sizing == .content_box) w += table.border.horizontal() + table.padding.horizontal();
            width = @max(w, table_min);
        },
        else => {
            width = if (table.inline_level) table_max else @min(table_max, @max(avail, table_min));
            width = @max(width, table_min);
        },
    }
    table.width = width;
    if (!table.inline_level) {
        // Auto margins center the table.
        const free = cb_width - width;
        if (s.margin_left == .auto and s.margin_right == .auto) {
            table.margin.left = @max(0, @divTrunc(free, 2));
            table.margin.right = free - table.margin.left;
        } else if (s.margin_left == .auto) {
            table.margin.left = free - table.margin.right;
        } else if (s.margin_right == .auto) {
            table.margin.right = free - table.margin.left;
        }
    }

    // Distribute the available column space (fixed layout: from the
    // columns and the first row only).
    if (s.table_layout == .fixed and (s.width == .px or s.width == .percent)) {
        fixedColumnWidths(&g, width - frame_h);
    } else distributeColumnSpace(g.cols.items, width - frame_h);

    // Column positions relative to the table's grid border box.
    var x = table.border.left + table.padding.left + sh;
    for (g.cols.items) |*c| {
        c.x = x;
        x += c.width + sh;
    }

    // Captions (top).
    var y: LU = 0;
    for (g.captions.items) |cap| {
        if (cap.style.caption_side != .top) continue;
        try layoutCaption(ctx, cap, width);
        cap.x = cap.margin.left;
        cap.y = y + cap.margin.top;
        cap.laid_out = true;
        y = cap.y + cap.height + cap.margin.bottom;
    }
    const grid_top = y;

    // Lay out cells with their column widths.
    for (g.cells.items) |cell| {
        var w: LU = sh * @as(LU, @intCast(cell.col_span - 1));
        for (g.cols.items[cell.col .. cell.col + cell.col_span]) |c| w += c.width;
        try layoutCell(ctx, cell.box, w);
    }
    // Row heights.
    for (g.rows.items, 0..) |*row, ri| {
        var h: LU = 0;
        var base_asc: LU = 0;
        var base_desc: LU = 0;
        var has_baseline = false;
        for (g.cells.items) |cell| {
            if (cell.row != ri or cell.row_span != 1) continue;
            h = @max(h, cell.box.height);
            if (cell.box.style.vertical_align == .baseline) {
                const bl = cellBaseline(cell.box);
                base_asc = @max(base_asc, bl);
                base_desc = @max(base_desc, cell.box.height - bl);
                has_baseline = true;
            }
        }
        if (has_baseline) {
            h = @max(h, base_asc + base_desc);
            row.baseline = base_asc;
        }
        if (row.box.style.height == .px) h = @max(h, unit.fromPx(row.box.style.height.px));
        if (row.box.style.visibility == .collapse) h = 0;
        row.height = h;
    }
    // Rowspanning cells.
    for (g.cells.items) |cell| {
        if (cell.row_span == 1) continue;
        var total: LU = sv * @as(LU, @intCast(cell.row_span - 1));
        for (g.rows.items[cell.row .. cell.row + cell.row_span]) |r| total += r.height;
        if (cell.box.height > total) {
            // Distribute the excess over the spanned rows in proportion to
            // their heights (evenly if they are all empty).
            const rows = g.rows.items[cell.row .. cell.row + cell.row_span];
            const extra = cell.box.height - total;
            var sum: i64 = 0;
            for (rows) |r| sum += r.height;
            var remaining = extra;
            for (rows, 0..) |*r, k| {
                const share: LU = if (k == rows.len - 1) remaining else if (sum > 0) @as(LU, @intCast(@divTrunc(@as(i64, extra) * r.height, sum))) else @divTrunc(extra, @as(LU, @intCast(rows.len)));
                r.height += share;
                remaining -= share;
            }
        }
    }
    // Row and section positions (relative to the table border box).
    y = grid_top + table.border.top + table.padding.top + sv;
    for (g.rows.items) |*row| {
        // A collapsed row takes no space: it sits where the spacing before
        // the next row starts.
        if (row.box.style.visibility == .collapse) {
            row.y = y - sv;
            continue;
        }
        row.y = y;
        y += row.height + sv;
    }
    const grid_content_bottom = y; // after last spacing
    var grid_height = grid_content_bottom - grid_top + table.border.bottom + table.padding.bottom;
    if (g.rows.items.len == 0) grid_height = table.border.vertical() + table.padding.vertical();
    if (table.style.height == .px) grid_height = @max(grid_height, unit.fromPx(table.style.height.px));

    const grid_x = table.border.left + table.padding.left + sh;
    const grid_w = width - table.border.horizontal() - table.padding.horizontal() - 2 * sh;

    // Sections. Empty sections sit where the previous one ended (no spacing).
    var section_cursor = grid_top + table.border.top + table.padding.top;
    for (g.sections.items) |sec| {
        var first: ?LU = null;
        var last: LU = 0;
        for (g.rows.items) |row| {
            if (row.section != sec) continue;
            if (first == null) first = row.y;
            last = row.y + row.height;
        }
        sec.x = grid_x;
        sec.width = @max(0, grid_w);
        sec.y = first orelse section_cursor;
        sec.height = if (first) |f| last - f else 0;
        if (first != null) section_cursor = last;
        sec.laid_out = true;
    }
    // Rows (relative to their section).
    for (g.rows.items) |row| {
        row.box.x = 0;
        row.box.y = row.y - row.section.y;
        row.box.width = row.section.width;
        row.box.height = row.height;
        row.box.laid_out = true;
    }
    // Cells: stretch and align, position relative to their row.
    for (g.cells.items) |cell| {
        const row = g.rows.items[cell.row];
        var h: LU = sv * @as(LU, @intCast(cell.row_span - 1));
        for (g.rows.items[cell.row .. cell.row + cell.row_span]) |r| h += r.height;
        const cb = cell.box;
        const content_h = cb.intrinsic_content_h;
        const avail_h = h - cb.border.vertical() - cb.padding.vertical();
        const collapsed = row.box.style.visibility == .collapse;
        const offset: LU = if (collapsed) 0 else switch (cb.style.vertical_align) {
            .middle => @divTrunc(avail_h - content_h, 2),
            .bottom => avail_h - content_h,
            .baseline => if (row.baseline) |rb| rb - cellBaseline(cb) else 0,
            else => 0,
        };
        if (offset != 0) shiftCellContent(cb, offset);
        cb.height = h;
        cb.x = g.cols.items[cell.col].x - grid_x;
        cb.y = 0;
        cb.laid_out = true;
    }
    // Columns and column groups (geometry for getClientRects).
    {
        var col_i: usize = 0;
        const cols_top = if (g.rows.items.len > 0) g.rows.items[0].y else grid_top;
        const cols_h = if (g.rows.items.len > 0) g.rows.items[g.rows.items.len - 1].y + g.rows.items[g.rows.items.len - 1].height - cols_top else 0;
        for (g.col_boxes.items) |cb| {
            if (cb.kind == .table_column_group) {
                const start = col_i;
                if (cb.first_child != null) {
                    var cc = cb.first_child;
                    while (cc) |col| : (cc = col.next_sibling) {
                        placeColumn(&g, col, col_i, cols_top, cols_h, cb, sh);
                        col_i += col.col_span;
                    }
                } else col_i += cb.col_span;
                placeColumnGroup(&g, cb, start, col_i, cols_top, cols_h, sh);
            } else {
                placeColumn(&g, cb, col_i, cols_top, cols_h, null, sh);
                col_i += cb.col_span;
            }
        }
    }
    // Bottom captions.
    y = grid_top + grid_height;
    for (g.captions.items) |cap| {
        if (cap.style.caption_side == .top) continue;
        try layoutCaption(ctx, cap, width);
        cap.x = cap.margin.left;
        cap.y = y + cap.margin.top;
        cap.laid_out = true;
        y = cap.y + cap.height + cap.margin.bottom;
    }
    table.height = y;
    const tex = try table.extMut(ctx.arena);
    tex.table_grid_top = grid_top;
    tex.table_grid_height = grid_height;
    // Baseline: first row's baseline.
    if (g.rows.items.len > 0) {
        const r0 = g.rows.items[0];
        table.first_baseline = r0.y + (r0.baseline orelse r0.height);
        table.last_baseline = table.first_baseline;
    } else {
        table.first_baseline = null;
        table.last_baseline = null;
    }
}

/// The fixed table layout algorithm (CSS 2.1 17.5.2.1): column widths from
/// <col> elements and the cells of the first row; the rest is shared.
fn fixedColumnWidths(g: *Grid, avail: LU) void {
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
fn distributeTo(cols: []Column, kind: ?ColKind, amount: LU, comptime weight: fn (Column) i64) void {
    var total: i64 = 0;
    var count: i64 = 0;
    var last: ?usize = null;
    for (cols, 0..) |c, i| {
        if (kind != null and colKind(c) != kind.?) continue;
        total += weight(c);
        count += 1;
        last = i;
    }
    if (count == 0) return;
    var remaining = amount;
    for (cols, 0..) |*c, i| {
        if (kind != null and colKind(c.*) != kind.?) continue;
        const share: LU = if (i == last.?) remaining else if (total > 0) @intCast(@divTrunc(@as(i64, amount) * weight(c.*), total)) else @intCast(@divTrunc(@as(i64, amount), count));
        c.width += share;
        remaining -= share;
    }
}

/// Auto table layout: distributes `target` (the space for columns) like
/// Blink's DistributeInlineSizeToComputedInlineSizeAuto, using successively
/// larger guesses: all minimums, percentage columns at their percentage,
/// fixed columns at their width, auto columns at their maximum.
fn distributeColumnSpace(cols: []Column, target: LU) void {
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
        const W = struct {
            var t: LU = 0;
            fn w(c: Column) i64 {
                return pctSize(c, t) - c.min;
            }
        };
        W.t = target;
        distributeTo(cols, .percent, target - min_guess, W.w);
        return;
    }
    for (cols) |*c| {
        if (colKind(c.*) == .percent) c.width = pctSize(c.*, target);
    }
    if (target < fixed_guess) {
        distributeTo(cols, .fixed, target - percent_guess, struct {
            fn w(c: Column) i64 {
                return c.max - c.min;
            }
        }.w);
        return;
    }
    for (cols) |*c| {
        if (colKind(c.*) == .fixed) c.width = c.max;
    }
    if (target < auto_guess) {
        distributeTo(cols, .auto, target - fixed_guess, struct {
            fn w(c: Column) i64 {
                return c.max - c.min;
            }
        }.w);
        return;
    }
    for (cols) |*c| {
        if (colKind(c.*) == .auto) c.width = c.max;
    }
    const extra = target - auto_guess;
    if (extra <= 0) return;
    var has = [_]bool{ false, false, false };
    for (cols) |c| has[@intFromEnum(colKind(c))] = true;
    const maxWeight = struct {
        fn w(c: Column) i64 {
            return c.max;
        }
    }.w;
    if (has[@intFromEnum(ColKind.auto)]) {
        distributeTo(cols, .auto, extra, maxWeight);
    } else if (has[@intFromEnum(ColKind.fixed)]) {
        distributeTo(cols, .fixed, extra, maxWeight);
    } else if (has[@intFromEnum(ColKind.percent)]) {
        distributeTo(cols, .percent, extra, struct {
            fn w(c: Column) i64 {
                return @intFromFloat(c.percent.? * 64);
            }
        }.w);
    }
}

fn placeColumn(g: *Grid, col: *Box, start: usize, top: LU, h: LU, group: ?*Box, sh: LU) void {
    if (start >= g.cols.items.len) return;
    const end = @min(start + col.col_span, g.cols.items.len);
    const first = g.cols.items[start];
    const last = g.cols.items[end - 1];
    col.x = first.x;
    col.y = top;
    col.width = last.x + last.width - first.x;
    col.height = h;
    col.laid_out = true;
    _ = group;
    _ = sh;
}

fn placeColumnGroup(g: *Grid, cg: *Box, start: usize, end_in: usize, top: LU, h: LU, sh: LU) void {
    _ = sh;
    if (start >= g.cols.items.len) return;
    const end = @min(end_in, g.cols.items.len);
    if (end <= start) return;
    const first = g.cols.items[start];
    const last = g.cols.items[end - 1];
    cg.x = first.x;
    cg.y = top;
    cg.width = last.x + last.width - first.x;
    cg.height = h;
    cg.laid_out = true;
    // Child columns are relative to the group.
    var cc = cg.first_child;
    while (cc) |col| : (cc = col.next_sibling) {
        col.x -= cg.x;
        col.y -= cg.y;
    }
}

fn cellBaseline(cell: *const Box) LU {
    if (cell.first_baseline) |fb| return fb;
    return cell.height - cell.border.bottom - cell.padding.bottom;
}

pub fn shiftCellContent(cell: *Box, dy: LU) void {
    cell.content_shift += dy;
    // (The content moved within the cell: positions below are computed
    // anew.)
    cell.clean_gen = 0;
    if (!cell.children_inline) {
        var c = cell.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            if (ch.isOutOfFlow()) continue;
            ch.y += dy;
        }
    }
    if (cell.ifc) |ifc| {
        for (ifc.fragments) |*f| {
            f.rect.y += dy;
            f.baseline += dy;
            if (f.kind == .atomic or f.kind == .marker) f.box.y += dy;
        }
        for (ifc.lines) |*l| {
            l.top += dy;
            l.baseline += dy;
        }
    }
    if (cell.first_baseline) |*fb| fb.* += dy;
    if (cell.last_baseline) |*lb| lb.* += dy;
}

fn layoutCell(ctx: *Ctx, cell: *Box, width: LU) !void {
    layout.resolveBoxModel(cell, width);
    applyCollapsed(cell);
    cell.margin = .{};
    cell.width = width;
    try layout.layoutBlockContentsPublic(ctx, cell);
}

fn layoutCaption(ctx: *Ctx, cap: *Box, table_width: LU) !void {
    try layout.layoutBlockLevel(ctx, cap, table_width);
}
