//! Table layout (CSS 2.1 tables, automatic table layout, separated borders).

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("../css/values.zig");
const unit = @import("unit.zig");
const LU = unit.LU;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const layout = @import("layout.zig");
const block_mod = @import("block.zig");
const sizing_mod = @import("sizing.zig");
const Ctx = layout.Ctx;
const computeColumnWidths = @import("table_columns.zig").computeColumnWidths;
const distributeColumnSpace = @import("table_columns.zig").distributeColumnSpace;
const fixedColumnWidths = @import("table_columns.zig").fixedColumnWidths;

pub const Cell = struct {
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

pub const Column = struct {
    min: LU = 0,
    max: LU = 0,
    width: LU = 0,
    x: LU = 0,
    /// Fixed width from a cell `width` (px).
    fixed: ?LU = null,
    /// Percentage width from a cell `width`.
    percent: ?f32 = null,
};

pub const Grid = struct {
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
    errdefer bodies.deinit(a);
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
            .block_flow, .inline_box, .text, .replaced, .control, .line_break, .word_break, .marker, .table, .table_row, .table_cell => {},
        }
    }
    if (head) |h| try g.sections.append(a, h);
    try g.sections.appendSlice(a, bodies.items);
    if (foot) |f| try g.sections.append(a, f);

    // Slot occupancy for rowspans: per column, the row index until which it's taken.
    var occupied: std.ArrayList(u32) = .empty; // occupied[col] = first free row index
    errdefer occupied.deinit(a);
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
        rows: while (r) |row| : (r = row.next_sibling) {
            if (row.kind != .table_row) continue :rows;
            const row_index: u32 = @intCast(g.rows.items.len);
            try g.rows.append(a, .{ .box = row, .section = sec });
            var col: u32 = 0;
            var cc = row.first_child;
            cells: while (cc) |cell| : (cc = cell.next_sibling) {
                if (cell.kind != .table_cell) continue :cells;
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
        .none, .hidden => 0,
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
pub fn applyCollapsed(cell: *Box) void {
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

pub fn spacingH(table: *const Box) LU {
    return if (table.style.border_collapse == .separate) unit.fromPx(table.style.border_spacing[0]) else 0;
}
fn spacingV(table: *const Box) LU {
    return if (table.style.border_collapse == .separate) unit.fromPx(table.style.border_spacing[1]) else 0;
}

pub fn intrinsicWidths(ctx: *Ctx, table: *Box) !sizing_mod.Intrinsic {
    sizing_mod.resolveBoxModel(table, 0);
    var g = try buildGrid(ctx, table);
    if (table.style.border_collapse == .collapse) {
        try collapseBorders(ctx, table, &g);
        applyCollapsedTable(table, &g);
    }
    try computeColumnWidths(ctx, table, &g);
    const sh = spacingH(table);
    const n: LU = @intCast(g.cols.items.len);
    const outer = table.border.horizontal() + table.padding.horizontal() + (if (n > 0) sh * (n + 1) else 0);
    var r: sizing_mod.Intrinsic = .{ .min = outer, .max = outer };
    for (g.cols.items) |c| {
        r.min += c.min;
        r.max += c.max;
    }
    for (g.captions.items) |cap| {
        const ci = try sizing_mod.outerIntrinsic(ctx, cap);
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
pub fn layoutTable(ctx: *Ctx, table: *Box, cb_width: LU) Allocator.Error!void {
    sizing_mod.resolveBoxModel(table, cb_width);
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
        const ci = try sizing_mod.outerIntrinsic(ctx, cap);
        cap_min = @max(cap_min, ci.min);
    }
    const table_min = @max(sum_min + frame_h, cap_min);
    const table_max = @max(sum_max + frame_h, table_min);
    const width = setUsedWidth(table, cb_width, table_min, table_max);
    const s = table.style;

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

    const grid_top = try layoutCaptions(ctx, &g, width, 0, true);

    // Lay out cells with their column widths.
    for (g.cells.items) |cell| {
        var w: LU = sh * @as(LU, @intCast(cell.col_span - 1));
        for (g.cols.items[cell.col .. cell.col + cell.col_span]) |c| w += c.width;
        try layoutCell(ctx, cell.box, w);
    }
    rowHeights(&g, sv);
    // Row and section positions (relative to the table border box).
    var y = grid_top + table.border.top + table.padding.top + sv;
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
    placeSections(&g, grid_top + table.border.top + table.padding.top, grid_x, grid_w);
    placeRowsAndCells(&g, sv, grid_x);
    placeColumns(&g, grid_top);
    y = try layoutCaptions(ctx, &g, width, grid_top + grid_height, false);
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

/// Sets the used width (border box) of a table whose columns and captions
/// need `table_min` to `table_max`, and resolves its auto margins.
fn setUsedWidth(table: *Box, cb_width: LU, table_min: LU, table_max: LU) LU {
    const s = table.style;
    const ml: LU = if (s.margin_left == .auto) 0 else table.margin.left;
    const mr: LU = if (s.margin_right == .auto) 0 else table.margin.right;
    const avail = cb_width - ml - mr;
    const width: LU = switch (s.width) {
        .px, .percent => blk: {
            var w = sizing_mod.resolveLength(s.width, cb_width);
            if (s.box_sizing == .content_box) w += table.border.horizontal() + table.padding.horizontal();
            break :blk @max(w, table_min);
        },
        else => @max(if (table.inline_level) table_max else @min(table_max, @max(avail, table_min)), table_min),
    };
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
    return width;
}

/// Lays out the captions on the top (`top`) or bottom side of a table of
/// border-box `width`, stacked from `y_start`. Returns where they end.
fn layoutCaptions(ctx: *Ctx, g: *const Grid, width: LU, y_start: LU, top: bool) !LU {
    var y = y_start;
    for (g.captions.items) |cap| {
        if ((cap.style.caption_side == .top) != top) continue;
        try layoutCaption(ctx, cap, width);
        cap.x = cap.margin.left;
        cap.y = y + cap.margin.top;
        cap.laid_out = true;
        y = cap.y + cap.height + cap.margin.bottom;
    }
    return y;
}

/// Row heights from their cells (`sv`: the vertical border spacing);
/// rowspanning cells grow the rows they span.
fn rowHeights(g: *Grid, sv: LU) void {
    for (g.rows.items, 0..) |*row, ri| {
        var h: LU = 0;
        var base_asc: LU = 0;
        var base_desc: LU = 0;
        var has_baseline = false;
        cells: for (g.cells.items) |cell| {
            if (cell.row != ri or cell.row_span != 1) continue :cells;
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
}

/// Places the sections of the grid (at `grid_x`, `grid_w` wide), from
/// `section_top`. Empty sections sit where the previous one ended (no
/// spacing).
fn placeSections(g: *Grid, section_top: LU, grid_x: LU, grid_w: LU) void {
    var section_cursor = section_top;
    for (g.sections.items) |sec| {
        var first: ?LU = null;
        var last: LU = 0;
        rows: for (g.rows.items) |row| {
            if (row.section != sec) continue :rows;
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
}

/// Places the rows (relative to their section) and the cells: stretched,
/// aligned and positioned relative to their row.
fn placeRowsAndCells(g: *Grid, sv: LU, grid_x: LU) void {
    for (g.rows.items) |row| {
        row.box.x = 0;
        row.box.y = row.y - row.section.y;
        row.box.width = row.section.width;
        row.box.height = row.height;
        row.box.laid_out = true;
    }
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
}

/// Columns and column groups (geometry for getClientRects).
fn placeColumns(g: *Grid, grid_top: LU) void {
    var col_i: usize = 0;
    const cols_top = if (g.rows.items.len > 0) g.rows.items[0].y else grid_top;
    const cols_h = if (g.rows.items.len > 0) g.rows.items[g.rows.items.len - 1].y + g.rows.items[g.rows.items.len - 1].height - cols_top else 0;
    for (g.col_boxes.items) |cb| {
        if (cb.kind == .table_column_group) {
            const start = col_i;
            if (cb.first_child != null) {
                var cc = cb.first_child;
                while (cc) |col| : (cc = col.next_sibling) {
                    placeColumn(g, col, col_i, cols_top, cols_h);
                    col_i += col.col_span;
                }
            } else col_i += cb.col_span;
            placeColumnGroup(g, cb, start, col_i, cols_top, cols_h);
        } else {
            placeColumn(g, cb, col_i, cols_top, cols_h);
            col_i += cb.col_span;
        }
    }
}

fn placeColumn(g: *Grid, col: *Box, start: usize, top: LU, h: LU) void {
    if (start >= g.cols.items.len) return;
    const end = @min(start + col.col_span, g.cols.items.len);
    const first = g.cols.items[start];
    const last = g.cols.items[end - 1];
    col.x = first.x;
    col.y = top;
    col.width = last.x + last.width - first.x;
    col.height = h;
    col.laid_out = true;
}

fn placeColumnGroup(g: *Grid, cg: *Box, start: usize, end_in: usize, top: LU, h: LU) void {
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
    sizing_mod.resolveBoxModel(cell, width);
    applyCollapsed(cell);
    cell.margin = .{};
    cell.width = width;
    try block_mod.layoutBlockContentsPublic(ctx, cell);
}

fn layoutCaption(ctx: *Ctx, cap: *Box, table_width: LU) !void {
    try block_mod.layoutBlockLevel(ctx, cap, table_width);
}
