//! Multi-column layout (CSS Multi-column Layout Level 1): column count and
//! width, gaps, balancing (column-fill), column-span: all, and the data for
//! painting column rules.
//!
//! The content is laid out as one column of the used column width; it is
//! then fragmented at line boundaries (lines and unbreakable boxes are the
//! pieces) and each piece is moved into its column.

const std = @import("std");
const Allocator = std.mem.Allocator;
const unit = @import("unit.zig");
const LU = unit.LU;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const layout = @import("layout.zig");
const Ctx = layout.Ctx;

pub const Segment = struct {
    /// Top of the column row (content-box coordinates) and its height.
    top: LU,
    height: LU,
    /// Number of columns holding content.
    used: u32,
};

pub const Info = struct {
    count: u32,
    width: LU,
    gap: LU,
    segments: []const Segment,
};

pub fn isMulticol(b: *const Box) bool {
    if (b.kind != .block_flow or b.isFlexOrGridContainer()) return false;
    const s = b.style;
    return s.rare.column_count != null or s.rare.column_width != null;
}

const Piece = struct {
    top: LU,
    bottom: LU,
    kind: union(enum) {
        line: struct { owner: *Box, index: u32 },
        box: *Box,
    },
};

/// Used column count and width (CSS Multi-column 3.4 pseudo-algorithm).
pub fn columnGeometry(b: *const Box, avail: LU) struct { n: u32, w: LU, gap: LU } {
    const s = b.style;
    // (A calc() can come out negative: gaps aren't.)
    const gap: LU = if (s.column_gap) |g| @max(0, unit.fromPx(g.resolve(unit.toPx(avail)))) else unit.fromPx(s.font_size);
    var n: u32 = 1;
    var w: LU = avail;
    if (s.rare.column_width) |cw_px| {
        const cw = @max(unit.fromPx(cw_px), 1);
        const fit: u32 = @intCast(@max(1, @divTrunc(avail + gap, cw + gap)));
        n = if (s.rare.column_count) |cc| @min(@as(u32, @intCast(@max(1, cc))), fit) else fit;
    } else if (s.rare.column_count) |cc| {
        n = @intCast(@max(1, cc));
    }
    const nl: LU = @intCast(n);
    w = @max(0, @divTrunc(avail - gap * (nl - 1), nl));
    return .{ .n = n, .w = w, .gap = gap };
}

const Group = struct { box: *Box, start: usize, end: usize };

fn collectPieces(a: Allocator, b: *Box, oy: LU, pieces: *std.ArrayList(Piece), spanners: *std.ArrayList(*Box), groups: *std.ArrayList(Group), top_level: bool) !void {
    if (b.ifc) |ifc| {
        for (ifc.lines, 0..) |ln, i| {
            if (ln.height == 0 and ln.empty) continue;
            try pieces.append(a, .{ .top = oy + ln.top, .bottom = oy + ln.top + ln.height, .kind = .{ .line = .{ .owner = b, .index = @intCast(i) } } });
        }
        return;
    }
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.isOutOfFlow() or !ch.laid_out or ch.hidden_content) continue;
        if (top_level and ch.style.column_span == .all) {
            try spanners.append(a, ch);
            // A marker piece separating segments.
            try pieces.append(a, .{ .top = oy + ch.y, .bottom = oy + ch.y + ch.height, .kind = .{ .box = ch } });
            continue;
        }
        const splittable = ch.kind == .block_flow and !ch.isFloat() and ch.style.overflow_x == .visible and !ch.isFlexOrGridContainer() and !ch.inline_level;
        if (splittable and (ch.ifc != null or ch.first_child != null)) {
            const gi = groups.items.len;
            try groups.append(a, .{ .box = ch, .start = pieces.items.len, .end = 0 });
            try collectPieces(a, ch, oy + ch.y, pieces, spanners, groups, false);
            groups.items[gi].end = pieces.items.len;
        } else {
            try pieces.append(a, .{ .top = oy + ch.y, .bottom = oy + ch.y + ch.height, .kind = .{ .box = ch } });
        }
    }
}

/// Whether a column break is allowed before piece `i` (orphans and
/// widows: at least two lines of a paragraph on each side of a break).
fn breakAllowed(pieces: []const Piece, i: usize) bool {
    if (i == 0) return false;
    const p = pieces[i];
    const q = pieces[i - 1];
    if (p.kind != .line or q.kind != .line or p.kind.line.owner != q.kind.line.owner) return true;
    const owner = p.kind.line.owner;
    const n_lines = owner.ifc.?.lines.len;
    const idx = p.kind.line.index;
    return idx >= 2 and n_lines - idx >= 2;
}

/// Greedy column filling with height `h`: the index of the first piece of
/// each column.
fn columnStarts(a: Allocator, pieces: []const Piece, h: LU, flow_top: LU) ![]usize {
    var starts: std.ArrayList(usize) = .empty;
    if (pieces.len == 0) return starts.items;
    try starts.append(a, 0);
    var first: usize = 0;
    var i: usize = 0;
    while (i < pieces.len) : (i += 1) {
        const p = pieces[i];
        const top = if (first == 0) flow_top else pieces[first].top;
        if (p.bottom - top > h and i > first) {
            // Break at the latest allowed point after the column's first piece.
            var k = i;
            while (k > first + 1 and !breakAllowed(pieces, k)) k -= 1;
            if (!breakAllowed(pieces, k)) k = i;
            first = k;
            try starts.append(a, k);
            i = k;
        }
    }
    return starts.items;
}

fn countColumns(a: Allocator, pieces: []const Piece, h: LU, flow_top: LU) !u32 {
    return @intCast((try columnStarts(a, pieces, h, flow_top)).len);
}

fn isSpanner(p: Piece, spanners: []const *Box) bool {
    if (p.kind != .box) return false;
    for (spanners) |s| if (s == p.kind.box) return true;
    return false;
}

/// `x` (inside multi-column container `mc`) had parts moved apart: its
/// recorded content layouts no longer hold, and neither does it or any
/// ancestor up to `mc` keep its content layout in this relayout
/// (clean_gen: its absolute positions are computed again).
fn split(x: *Box, mc: *Box) void {
    layout.markStale(x);
    var y: ?*Box = x;
    while (y) |z| : (y = z.parent) {
        if (z == mc) break;
        z.clean_gen = 0;
    }
}

/// Lays out a multi-column container whose width is set (`b.width`).
/// Returns the content height.
pub fn layoutMulticol(ctx: *Ctx, b: *Box, def_h: ?LU, cb_h: ?LU) Allocator.Error!LU {
    _ = cb_h;
    const a = ctx.arena;
    const s = b.style;
    const full_w = b.width;
    const horiz = b.border.horizontal() + b.padding.horizontal();
    const avail = full_w - horiz;
    const geo = columnGeometry(b, avail);
    const content_x = b.border.left + b.padding.left;
    const content_y = b.border.top + b.padding.top;

    // One long column at the column width.
    b.width = geo.w + horiz;
    try layout.layoutMulticolFlow(ctx, b);
    b.width = full_w;
    // End of the content in the long column (with the last child's
    // bottom margin), when the height is auto.
    const flow_end: ?LU = if (def_h == null) b.height - b.border.bottom - b.padding.bottom else null;

    var pieces: std.ArrayList(Piece) = .empty;
    var spanners: std.ArrayList(*Box) = .empty;
    var groups: std.ArrayList(Group) = .empty;
    try collectPieces(a, b, 0, &pieces, &spanners, &groups, true);
    const shifts = try a.alloc([2]LU, pieces.items.len);
    for (shifts) |*sh| sh.* = .{ 0, 0 };

    var segments: std.ArrayList(Segment) = .empty;
    var cursor: LU = content_y;
    // Where the current segment's content starts in the long column (the
    // first column keeps the space above its first piece: padding, margins).
    var flow_top: LU = content_y;
    var i: usize = 0;
    while (i <= pieces.items.len) {
        // A segment: pieces up to the next spanner.
        var j = i;
        while (j < pieces.items.len and !isSpanner(pieces.items[j], spanners.items)) j += 1;
        // Trailing space of the segment (margins before a spanner or at
        // the end of the content) belongs to a single column (balanced
        // columns drop it).
        if (j > i and geo.n == 1) {
            const seg_end: ?LU = if (j < pieces.items.len) pieces.items[j].top - pieces.items[j].kind.box.margin.top else flow_end;
            if (seg_end) |e| pieces.items[j - 1].bottom = @max(pieces.items[j - 1].bottom, e);
        }
        const seg = pieces.items[i..j];
        if (seg.len > 0) {
            var max_piece: LU = 0;
            var total: LU = 0;
            for (seg) |p| max_piece = @max(max_piece, p.bottom - p.top);
            const seg_top = @min(flow_top, seg[0].top);
            total = seg[seg.len - 1].bottom - seg_top;
            max_piece = @max(max_piece, seg[0].bottom - seg_top);
            var h: LU = undefined;
            const balance = s.column_fill != .auto or def_h == null;
            if (balance) {
                var lo = max_piece;
                var hi = @max(total, max_piece);
                while (lo < hi) {
                    const mid = lo + @divTrunc(hi - lo, 2);
                    if (try countColumns(a, seg, mid, seg_top) <= geo.n) hi = mid else lo = mid + 1;
                }
                h = lo;
                if (def_h) |dh| if (spanners.items.len == 0) {
                    h = @min(h, dh);
                };
            } else {
                h = def_h.?;
            }
            // Assign pieces to columns.
            const starts = try columnStarts(a, seg, h, seg_top);
            var col: u32 = 0;
            var start = seg_top;
            for (seg, 0..) |p, pi| {
                if (col + 1 < starts.len and pi == starts[col + 1]) {
                    col += 1;
                    start = p.top;
                }
                const dx: LU = @as(LU, @intCast(col)) * (geo.w + geo.gap);
                // Piece coordinates are in the container's border box; the
                // column's first piece moves to the segment top.
                const move_y = cursor - start;
                shifts[i + pi] = .{ dx, move_y };
            }
            try segments.append(a, .{ .top = cursor - content_y, .height = h, .used = col + 1 });
            cursor += h;
        }
        if (j < pieces.items.len) {
            // The spanner: full width, below the columns.
            const sp = pieces.items[j].kind.box;
            try layout.layoutBlockLevel(ctx, sp, avail);
            sp.x = content_x + sp.margin.left;
            sp.y = cursor + sp.margin.top;
            sp.laid_out = true;
            cursor += sp.margin.top + sp.height + sp.margin.bottom;
            flow_top = pieces.items[j].bottom + sp.margin.bottom;
        }
        i = j + 1;
    }

    // Apply the moves: a block whose pieces all moved together moves as a
    // whole; otherwise its lines move individually.
    const handled = try a.alloc(bool, pieces.items.len);
    @memset(handled, false);
    for (groups.items) |g| {
        if (g.end <= g.start or handled[g.start]) continue;
        var uniform = true;
        for (shifts[g.start..g.end]) |sh| {
            if (sh[0] != shifts[g.start][0] or sh[1] != shifts[g.start][1]) uniform = false;
        }
        if (!uniform) continue;
        g.box.x += shifts[g.start][0];
        g.box.y += shifts[g.start][1];
        @memset(handled[g.start..g.end], true);
    }
    for (pieces.items, 0..) |p, pi| {
        if (handled[pi] or isSpanner(p, spanners.items)) continue;
        const dx = shifts[pi][0];
        const move_y = shifts[pi][1];
        switch (p.kind) {
            .line => |ln| {
                const ifc = ln.owner.ifc.?;
                for (ifc.fragments) |*f| if (f.line == ln.index) {
                    f.rect.x += dx;
                    f.rect.y += move_y;
                    f.baseline += move_y;
                };
                ifc.lines[ln.index].top += move_y;
                ifc.lines[ln.index].baseline += move_y;
            },
            .box => |bx| {
                bx.x += dx;
                bx.y += move_y;
            },
        }
    }

    // Boxes split across columns no longer hold the content layouts
    // recorded for them (their lines or children moved apart).
    for (groups.items) |g| {
        if (g.end <= g.start) continue;
        const rigid = for (shifts[g.start..g.end]) |sh| {
            if (sh[0] != shifts[g.start][0] or sh[1] != shifts[g.start][1]) break false;
        } else true;
        if (!rigid) split(g.box, b);
    }
    for (pieces.items, 0..) |p, pi| {
        if (handled[pi] or isSpanner(p, spanners.items)) continue;
        switch (p.kind) {
            .line => |ln| split(ln.owner, b),
            .box => |bx| if (bx.parent) |par| if (par != b) split(par, b),
        }
    }

    const info = try a.create(Info);
    info.* = .{ .count = geo.n, .width = geo.w, .gap = geo.gap, .segments = segments.items };
    (try b.extMut(ctx.arena)).multicol = info;
    b.first_baseline = null;
    b.last_baseline = null;
    if (b.ifc) |ifc| if (ifc.lines.len > 0) {
        b.first_baseline = ifc.lines[0].baseline;
    };
    return cursor - content_y;
}
