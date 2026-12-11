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
const flex = @import("flex.zig");
const Ctx = layout.Ctx;

const inf: LU = unit.max;
const C = v.computed;
const Breadth = v.BreadthT(C);
const TrackSize = v.TrackSizeT(C);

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

const Track = struct {
    min: Breadth,
    max: Breadth,
    fit_limit: ?v.LP = null,
    base: LU = 0,
    limit: LU = inf,
    pos: LU = 0,
    /// From an auto-fit repeat with no items: collapsed.
    collapsed: bool = false,
    auto_fit: bool = false,

    fn flexFactor(t: *const Track) ?f32 {
        if (t.collapsed) return null;
        return if (t.max == .fr) t.max.fr else null;
    }
};

const Item = struct {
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

/// The explicit grid of one axis.
const Explicit = struct {
    sizes: std.ArrayList(TrackSize) = .empty,
    /// Line names per line (len = sizes.len + 1).
    names: std.ArrayList(std.ArrayList([]const u8)) = .empty,
    /// Index range of auto-fit tracks.
    fit_start: usize = 0,
    fit_end: usize = 0,
};

fn breadthLen(b: Breadth, basis: ?LU) ?LU {
    return switch (b) {
        .lp => |l| switch (l) {
            .px => |p| unit.fromPx(p),
            else => if (basis) |bs| unit.fromPx(l.resolve(unit.toPx(bs))) else null,
        },
        else => null,
    };
}

fn trackMinMax(ts: TrackSize) struct { Breadth, Breadth, ?v.LP } {
    return switch (ts) {
        .breadth => |b| switch (b) {
            // A flexible size as minimum is treated as auto.
            .fr => .{ .auto, b, null },
            else => .{ b, b, null },
        },
        .minmax => |mm| .{ if (mm[0] == .fr) .auto else mm[0], mm[1], null },
        .fit_content => |l| .{ .auto, .max_content, l },
    };
}

/// A fixed size usable for auto-fill counting: the max if fixed, else the min.
fn fixedSizeFor(ts: TrackSize, basis: ?LU) ?LU {
    const mm = trackMinMax(ts);
    if (breadthLen(mm[1], basis)) |x| return x;
    if (breadthLen(mm[0], basis)) |x| return x;
    return null;
}

/// Expands a track list into an explicit grid.
fn buildExplicit(a: Allocator, list: v.TrackListT(C), areas_names: []const []const u8, avail: ?LU, gap: LU) !Explicit {
    var ex: Explicit = .{};
    try ex.names.append(a, .empty);
    switch (list) {
        .list => |entries| {
            // Auto-repeat count.
            var repeat_count: usize = 1;
            for (entries) |e| if (e == .repeat and e.repeat.count <= 0) {
                var fixed_total: LU = 0;
                var n_fixed: usize = 0;
                for (entries) |o| switch (o) {
                    .size => |ts| {
                        fixed_total += fixedSizeFor(ts, avail) orelse 0;
                        n_fixed += 1;
                    },
                    .repeat => |r| if (r.count > 0) for (r.entries) |re| if (re == .size) {
                        fixed_total += (fixedSizeFor(re.size, avail) orelse 0) * r.count;
                        n_fixed += @intCast(r.count);
                    },
                    else => {},
                };
                var rep_size: LU = 0;
                var rep_n: usize = 0;
                for (e.repeat.entries) |re| if (re == .size) {
                    rep_size += fixedSizeFor(re.size, avail) orelse 0;
                    rep_n += 1;
                };
                if (avail) |av| if (rep_size > 0 or rep_n > 0) {
                    const per = rep_size + gap * @as(LU, @intCast(rep_n));
                    const space = av - fixed_total - gap * @as(LU, @intCast(n_fixed)) + gap;
                    if (per > 0) repeat_count = @max(1, @as(usize, @intCast(@max(0, @divTrunc(space, per)))));
                };
                break;
            };
            for (entries) |e| switch (e) {
                .names => |ns| for (ns) |n| try ex.names.items[ex.names.items.len - 1].append(a, n),
                .size => |ts| {
                    try ex.sizes.append(a, ts);
                    try ex.names.append(a, .empty);
                },
                .repeat => |r| {
                    const count: usize = if (r.count > 0) @intCast(r.count) else repeat_count;
                    if (r.count < 0) ex.fit_start = ex.sizes.items.len;
                    for (0..count) |_| for (r.entries) |re| switch (re) {
                        .names => |ns| for (ns) |n| try ex.names.items[ex.names.items.len - 1].append(a, n),
                        .size => |ts| {
                            try ex.sizes.append(a, ts);
                            try ex.names.append(a, .empty);
                        },
                    };
                    if (r.count < 0) ex.fit_end = ex.sizes.items.len;
                },
            };
        },
        else => {},
    }
    // Lines implied by grid-template-areas.
    _ = areas_names;
    return ex;
}

/// Finds the line index (0-based) of the `nth` line named `name`, or null.
fn findNamedLine(ex: *const Explicit, name: []const u8, nth: i32, area_lines: []const AreaLine) ?i32 {
    var count: i32 = 0;
    const target: i32 = if (nth == 0) 1 else nth;
    if (target > 0) {
        for (ex.names.items, 0..) |ns, i| {
            var has = false;
            for (ns.items) |n| if (std.mem.eql(u8, n, name)) {
                has = true;
            };
            for (area_lines) |al| if (al.line == i and std.mem.eql(u8, al.name, name)) {
                has = true;
            };
            if (has) {
                count += 1;
                if (count == target) return @intCast(i);
            }
        }
    } else {
        var i: usize = ex.names.items.len;
        while (i > 0) {
            i -= 1;
            var has = false;
            for (ex.names.items[i].items) |n| if (std.mem.eql(u8, n, name)) {
                has = true;
            };
            for (area_lines) |al| if (al.line == i and std.mem.eql(u8, al.name, name)) {
                has = true;
            };
            if (has) {
                count -= 1;
                if (count == target) return @intCast(i);
            }
        }
    }
    return null;
}

const AreaLine = struct { name: []const u8, line: usize };

/// Implicit line names from grid-template-areas: <area>-start / <area>-end.
fn areaLines(a: Allocator, areas: ?v.GridAreas, columns: bool) ![]AreaLine {
    const ar = areas orelse return &.{};
    var out: std.ArrayList(AreaLine) = .empty;
    for (ar.areas) |area| {
        const s = if (columns) area.col_start else area.row_start;
        const e = if (columns) area.col_end else area.row_end;
        try out.append(a, .{ .name = try std.fmt.allocPrint(a, "{s}-start", .{area.name}), .line = s });
        try out.append(a, .{ .name = try std.fmt.allocPrint(a, "{s}-end", .{area.name}), .line = e });
    }
    return out.items;
}

/// Resolves a pair of grid-*-start / grid-*-end values to (start line, span)
/// or null start for auto placement.
fn resolveLines(start: v.GridLine, end: v.GridLine, ex: *const Explicit, al: []const AreaLine, a: Allocator) !struct { start: ?i32, span: u32 } {
    const n_lines: i32 = @intCast(ex.names.items.len);
    const lineOf = struct {
        fn f(g: v.GridLine, exp: *const Explicit, als: []const AreaLine, nl: i32, is_start: bool, al_: Allocator) !?i32 {
            if (g.auto or g.span) return null;
            if (g.name) |name| {
                // An area name: <name>-start / <name>-end first.
                const suffixed = try std.fmt.allocPrint(al_, "{s}-{s}", .{ name, if (is_start) "start" else "end" });
                if (g.int == 0) if (findNamedLine(exp, suffixed, 1, als)) |l| return l;
                if (findNamedLine(exp, name, g.int, als)) |l| return l;
                // Unknown name: the first implicit line after the explicit grid.
                return nl;
            }
            if (g.int > 0) return g.int - 1;
            if (g.int < 0) return nl + g.int;
            return null;
        }
    }.f;
    const s_line = try lineOf(start, ex, al, n_lines, true, a);
    const e_line = try lineOf(end, ex, al, n_lines, false, a);
    if (s_line) |sl| {
        if (e_line) |el| {
            if (el > sl) return .{ .start = sl, .span = @intCast(el - sl) };
            if (el < sl) return .{ .start = el, .span = @intCast(sl - el) };
            return .{ .start = sl, .span = 1 };
        }
        const span: u32 = if (end.span) @intCast(@max(1, end.int)) else 1;
        return .{ .start = sl, .span = span };
    }
    if (e_line) |el| {
        const span: u32 = if (start.span) @intCast(@max(1, start.int)) else 1;
        return .{ .start = el - @as(i32, @intCast(span)), .span = span };
    }
    var span: u32 = 1;
    if (start.span) span = @intCast(@max(1, start.int));
    if (end.span and !start.span) span = @intCast(@max(1, end.int));
    return .{ .start = null, .span = span };
}

const Occupancy = struct {
    cells: std.AutoHashMapUnmanaged([2]i32, void) = .empty,

    fn free(o: *const Occupancy, row: i32, col: i32, rs: u32, cs: u32) bool {
        var r: i32 = row;
        while (r < row + @as(i32, @intCast(rs))) : (r += 1) {
            var c: i32 = col;
            while (c < col + @as(i32, @intCast(cs))) : (c += 1) {
                if (o.cells.contains(.{ r, c })) return false;
            }
        }
        return true;
    }

    fn mark(o: *Occupancy, a: Allocator, row: i32, col: i32, rs: u32, cs: u32) !void {
        var r: i32 = row;
        while (r < row + @as(i32, @intCast(rs))) : (r += 1) {
            var c: i32 = col;
            while (c < col + @as(i32, @intCast(cs))) : (c += 1) try o.cells.put(a, .{ r, c }, {});
        }
    }
};

/// Places items in the grid (CSS Grid 8.5).
fn placeItems(a: Allocator, items: []Item, b: *const Box, n_cols_explicit: usize, n_rows_explicit: usize) !void {
    const flow = b.style.grid_auto_flow;
    var occ: Occupancy = .{};
    // (Room for items of one cell: no copies left behind as it grows.)
    try occ.cells.ensureTotalCapacity(a, @intCast(items.len));
    // Major axis = rows for row flow.
    const col_flow = flow.column;
    var n_minor: i32 = @intCast(if (col_flow) n_rows_explicit else n_cols_explicit);
    for (items) |*it| {
        if (it.col_set) n_minor = if (!col_flow) @max(n_minor, it.col + @as(i32, @intCast(it.col_span))) else n_minor;
        if (it.row_set) n_minor = if (col_flow) @max(n_minor, it.row + @as(i32, @intCast(it.row_span))) else n_minor;
        const sp: i32 = @intCast(if (col_flow) it.row_span else it.col_span);
        n_minor = @max(n_minor, sp);
    }
    n_minor = @max(n_minor, 1);
    // 1. Fully definite items.
    for (items) |*it| if (it.col_set and it.row_set) try occ.mark(a, it.row, it.col, it.row_span, it.col_span);
    // 2. Items locked to a major-axis position.
    var cursors: std.AutoHashMapUnmanaged(i32, i32) = .empty;
    for (items) |*it| {
        const major_set = if (col_flow) it.col_set else it.row_set;
        const minor_set = if (col_flow) it.row_set else it.col_set;
        if (!major_set or minor_set) continue;
        const major = if (col_flow) it.col else it.row;
        var minor: i32 = if (flow.dense) 0 else (cursors.get(major) orelse 0);
        while (true) : (minor += 1) {
            const ok = if (col_flow) occ.free(minor, major, it.row_span, it.col_span) else occ.free(major, minor, it.row_span, it.col_span);
            if (ok) break;
        }
        if (col_flow) {
            it.row = minor;
            it.row_set = true;
        } else {
            it.col = minor;
            it.col_set = true;
        }
        try occ.mark(a, it.row, it.col, it.row_span, it.col_span);
        try cursors.put(a, major, minor + @as(i32, @intCast(if (col_flow) it.row_span else it.col_span)));
    }
    // 3/4. Remaining items.
    var cur_major: i32 = 0;
    var cur_minor: i32 = 0;
    for (items) |*it| {
        if (it.col_set and it.row_set) continue;
        if (flow.dense) {
            cur_major = 0;
            cur_minor = 0;
        }
        const minor_set = if (col_flow) it.row_set else it.col_set;
        const minor_span: i32 = @intCast(if (col_flow) it.row_span else it.col_span);
        if (minor_set) {
            const minor = if (col_flow) it.row else it.col;
            if (minor < cur_minor and !flow.dense) cur_major += 1;
            cur_minor = minor;
            while (true) : (cur_major += 1) {
                const ok = if (col_flow) occ.free(minor, cur_major, it.row_span, it.col_span) else occ.free(cur_major, minor, it.row_span, it.col_span);
                if (ok) break;
            }
        } else {
            while (true) {
                if (cur_minor + minor_span > n_minor) {
                    cur_minor = 0;
                    cur_major += 1;
                    continue;
                }
                const ok = if (col_flow) occ.free(cur_minor, cur_major, it.row_span, it.col_span) else occ.free(cur_major, cur_minor, it.row_span, it.col_span);
                if (ok) break;
                cur_minor += 1;
            }
        }
        if (col_flow) {
            it.col = cur_major;
            it.row = cur_minor;
        } else {
            it.row = cur_major;
            it.col = cur_minor;
        }
        it.row_set = true;
        it.col_set = true;
        try occ.mark(a, it.row, it.col, it.row_span, it.col_span);
        cur_minor += minor_span;
    }
}

/// Builds the track array of one axis: explicit tracks plus implicit ones
/// (before line 1 and after the explicit grid) from grid-auto-*.
fn buildTracks(a: Allocator, ex: *const Explicit, auto_sizes: []const TrackSize, before: usize, total: usize) ![]Track {
    const tracks = try a.alloc(Track, total);
    const n_ex = ex.sizes.items.len;
    for (tracks, 0..) |*t, i| {
        var ts: TrackSize = undefined;
        if (i >= before and i - before < n_ex) {
            ts = ex.sizes.items[i - before];
        } else {
            const auto_list = if (auto_sizes.len > 0) auto_sizes else &[_]TrackSize{.{ .breadth = .auto }};
            if (i < before) {
                // Implicit tracks before the explicit grid repeat the list backwards.
                const k = (before - i - 1) % auto_list.len;
                ts = auto_list[auto_list.len - 1 - k];
            } else {
                ts = auto_list[(i - before - n_ex) % auto_list.len];
            }
        }
        const mm = trackMinMax(ts);
        t.* = .{ .min = mm[0], .max = mm[1], .fit_limit = mm[2] };
        if (i >= before and i - before >= ex.fit_start and i - before < ex.fit_end) t.auto_fit = true;
    }
    return tracks;
}

const Axis = enum { cols, rows };

fn isIntrinsic(b: Breadth) bool {
    return b == .auto or b == .min_content or b == .max_content;
}

/// The track sizing algorithm (CSS Grid 12.3-12.7) for one axis.
/// `avail`: definite free space (content size) or null. `mode`: sizing
/// under a min-content / max-content constraint for intrinsic sizes.
fn sizeTracks(tracks: []Track, items: []Item, axis: Axis, avail: ?LU, gap: LU, stretch: bool, mode: enum { normal, min_content, max_content }) void {
    // Gaps between collapsed tracks disappear; count non-collapsed gaps.
    var n_gaps: LU = 0;
    {
        var n_live: LU = 0;
        for (tracks) |t| {
            if (!t.collapsed) n_live += 1;
        }
        n_gaps = @max(0, n_live - 1);
    }
    const gaps = gap * n_gaps;
    // 12.4: initialize.
    for (tracks) |*t| {
        if (t.collapsed) {
            t.base = 0;
            t.limit = 0;
            continue;
        }
        t.base = breadthLen(t.min, avail) orelse 0;
        t.limit = if (t.max == .fr) inf else breadthLen(t.max, avail) orelse inf;
        if (t.limit != inf and t.limit < t.base) t.limit = t.base;
    }
    // 12.5: intrinsic track sizes. Single-span items first.
    var max_span: u32 = 1;
    for (items) |*it| {
        const span = if (axis == .cols) it.col_span else it.row_span;
        max_span = @max(max_span, span);
        if (span != 1) continue;
        const idx: usize = @intCast(if (axis == .cols) it.col else it.row);
        if (idx >= tracks.len) continue;
        const t = &tracks[idx];
        if (t.collapsed) continue;
        const min_c = if (axis == .cols) it.min_w else it.height;
        const max_c = if (axis == .cols) it.max_w else it.height;
        const auto_c = if (axis == .cols) it.min_auto_w else it.height;
        switch (t.min) {
            .auto => t.base = @max(t.base, if (mode == .max_content) max_c else if (mode == .min_content) min_c else auto_c),
            .min_content => t.base = @max(t.base, min_c),
            .max_content => t.base = @max(t.base, max_c),
            else => {},
        }
        const lim_or0 = if (t.limit == inf) 0 else t.limit;
        if (t.fit_limit) |fl| {
            const l = unit.fromPx(fl.resolve(unit.toPx(avail orelse 0)));
            t.limit = @max(lim_or0, @max(min_c, @min(max_c, l)));
            t.limit = @max(t.limit, t.base);
            continue;
        }
        switch (t.max) {
            .min_content => t.limit = @max(lim_or0, min_c),
            .max_content, .auto => t.limit = @max(lim_or0, max_c),
            else => {},
        }
    }
    // Intrinsic max sizes not set by items: their base.
    for (tracks) |*t| {
        if (t.limit == inf and t.max != .fr) t.limit = t.base;
        if (t.limit != inf and t.limit < t.base) t.limit = t.base;
    }
    // Spanning items (not crossing flexible tracks): distribute the extra.
    var span: u32 = 2;
    while (span <= max_span) : (span += 1) {
        for (items) |*it| {
            const sp = if (axis == .cols) it.col_span else it.row_span;
            if (sp != span) continue;
            const start: usize = @intCast(if (axis == .cols) it.col else it.row);
            const end = @min(tracks.len, start + sp);
            var has_flex = false;
            var sum_base: LU = 0;
            var n_int_min: LU = 0;
            var n_int_max: LU = 0;
            for (tracks[start..end]) |*t| {
                if (t.max == .fr) has_flex = true;
                sum_base += t.base;
                if (isIntrinsic(t.min)) n_int_min += 1;
                if (isIntrinsic(t.max)) n_int_max += 1;
            }
            if (has_flex) continue;
            const span_gaps = gap * @as(LU, @intCast(sp - 1));
            const min_c = if (axis == .cols) it.min_w else it.height;
            const max_c = if (axis == .cols) it.max_w else it.height;
            const extra = min_c - span_gaps - sum_base;
            if (extra > 0 and n_int_min > 0) {
                const each = @divTrunc(extra, n_int_min);
                for (tracks[start..end]) |*t| if (isIntrinsic(t.min)) {
                    t.base += each;
                    if (t.limit != inf and t.limit < t.base) t.limit = t.base;
                };
            }
            // Growth limits are compared after the base sizes grew (limits
            // below a base were raised to it).
            var sum_limit: LU = 0;
            for (tracks[start..end]) |t| sum_limit += if (t.limit == inf) t.base else t.limit;
            const extra2 = max_c - span_gaps - sum_limit;
            if (extra2 > 0 and n_int_max > 0) {
                const each = @divTrunc(extra2, n_int_max);
                for (tracks[start..end]) |*t| if (isIntrinsic(t.max)) {
                    t.limit = (if (t.limit == inf) t.base else t.limit) + each;
                };
            }
        }
    }
    // Items in flexible tracks contribute to their (auto) minimum.
    for (items) |*it| {
        const sp = if (axis == .cols) it.col_span else it.row_span;
        const start: usize = @intCast(if (axis == .cols) it.col else it.row);
        const end = @min(tracks.len, start + sp);
        if (start >= tracks.len) continue;
        var n_flex: LU = 0;
        var sum_base: LU = 0;
        for (tracks[start..end]) |*t| {
            if (t.max == .fr) n_flex += 1;
            sum_base += t.base;
        }
        if (n_flex == 0) continue;
        const min_c = if (axis == .cols) (if (mode == .normal) it.min_auto_w else it.min_w) else it.height;
        const extra = min_c - gap * @as(LU, @intCast(sp - 1)) - sum_base;
        if (extra > 0) {
            const each = @divTrunc(extra, n_flex);
            for (tracks[start..end]) |*t| if (t.max == .fr and t.min == .auto) {
                t.base += each;
            };
        }
    }
    // 12.6: maximize tracks. The free space is infinite under a max-content
    // constraint and when the available size is indefinite (e.g. rows of an
    // auto-height grid), so tracks grow to their growth limits.
    if (mode == .max_content or (mode == .normal and avail == null)) {
        for (tracks) |*t| if (t.limit != inf) {
            t.base = t.limit;
        };
    } else if (mode == .normal) if (avail) |av| {
        var free = av - gaps;
        for (tracks) |t| free -= t.base;
        var guard: usize = 0;
        while (free > 0 and guard < 32) : (guard += 1) {
            var n: LU = 0;
            for (tracks) |t| {
                if (t.limit != inf and t.limit > t.base) n += 1;
            }
            if (n == 0) break;
            const each = @max(1, @divTrunc(free, n));
            for (tracks) |*t| if (t.limit != inf and t.limit > t.base) {
                const add = @min(each, @min(t.limit - t.base, free));
                t.base += add;
                free -= add;
            };
        }
    };
    // 12.7: flexible tracks.
    var sum_flex: f32 = 0;
    for (tracks) |t| if (t.flexFactor()) |f| {
        sum_flex += f;
    };
    if (sum_flex > 0) {
        var fr: f32 = 0;
        if (avail != null and mode == .normal) {
            var leftover: f32 = unit.toPx(avail.? - gaps);
            var flex_set: [256]bool = @splat(true);
            var guard: usize = 0;
            var sf = sum_flex;
            for (tracks, 0..) |t, i| {
                if (t.flexFactor() == null) leftover -= unit.toPx(t.base);
                if (i < flex_set.len) flex_set[i] = t.flexFactor() != null;
            }
            while (guard < 16) : (guard += 1) {
                fr = if (sf < 1) leftover else leftover / sf;
                var changed = false;
                for (tracks, 0..) |t, i| if (i < flex_set.len and flex_set[i]) {
                    const f = t.flexFactor().?;
                    if (unit.toPx(t.base) > fr * f) {
                        flex_set[i] = false;
                        leftover -= unit.toPx(t.base);
                        sf -= f;
                        changed = true;
                    }
                };
                if (!changed) break;
            }
            // Distribute the flexible space exactly (cumulative flooring,
            // like LayoutUnit accumulation in Blink).
            var all_flex_fit = true;
            for (tracks, 0..) |t, i| if (i < flex_set.len and flex_set[i]) {
                if (t.base > unit.fromPx(fr * t.flexFactor().?)) all_flex_fit = false;
            };
            if (all_flex_fit and sf >= 1) {
                const space: f64 = @floatFromInt(unit.fromPx(leftover));
                var acc: f64 = 0;
                var prev: LU = 0;
                for (tracks, 0..) |*t, i| if (i < flex_set.len and flex_set[i]) {
                    acc += t.flexFactor().?;
                    const cum: LU = @intFromFloat(@floor(space * acc / sf));
                    t.base = @max(t.base, cum - prev);
                    prev = cum;
                };
            } else for (tracks, 0..) |*t, i| if (i < flex_set.len and flex_set[i]) {
                t.base = @max(t.base, unit.fromPx(fr * t.flexFactor().?));
            };
        } else {
            // Indefinite: the largest base / flex ratio and item contributions.
            for (tracks) |t| if (t.flexFactor()) |f| {
                const r = if (f > 1) unit.toPx(t.base) / f else unit.toPx(t.base);
                fr = @max(fr, r);
            };
            for (items) |*it| {
                const sp = if (axis == .cols) it.col_span else it.row_span;
                const start: usize = @intCast(if (axis == .cols) it.col else it.row);
                const end = @min(tracks.len, start + sp);
                var sf: f32 = 0;
                var fixed: LU = 0;
                for (tracks[start..end]) |t| {
                    if (t.flexFactor()) |f| sf += f else fixed += t.base;
                }
                if (sf == 0) continue;
                const contrib = (if (axis == .cols) (if (mode == .min_content) it.min_w else it.max_w) else it.height) - fixed - gap * @as(LU, @intCast(sp - 1));
                fr = @max(fr, unit.toPx(contrib) / @max(sf, 1));
            }
            for (tracks) |*t| if (t.flexFactor()) |f| {
                t.base = @max(t.base, unit.fromPx(fr * f));
            };
        }
    }
    // 12.8: stretch auto tracks.
    if (stretch and mode == .normal) if (avail) |av| {
        var free = av - gaps;
        for (tracks) |t| free -= t.base;
        var n: LU = 0;
        for (tracks) |t| {
            if (t.max == .auto and !t.collapsed) n += 1;
        }
        if (free > 0 and n > 0) {
            const each = @divTrunc(free, n);
            for (tracks) |*t| if (t.max == .auto and !t.collapsed) {
                t.base += each;
            };
        }
    };
}

fn selfAlign(container: v.Align, self: v.Align) v.AlignKeyword {
    var a = self.kw;
    if (a == .auto) a = if (container.kw == .legacy) (container.legacy orelse .normal) else container.kw;
    if (a == .legacy) a = self.legacy orelse .normal;
    return switch (a) {
        .self_start, .flex_start, .left => .start,
        .self_end, .flex_end, .right => .end,
        else => a,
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
    var ex_cols = try buildExplicit(a, s.rare.grid_template_columns, &.{}, content_w, col_gap);
    var ex_rows = try buildExplicit(a, s.rare.grid_template_rows, &.{}, def_h, row_gap);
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
        for (tracks, 0..) |*t, i| {
            if (!t.auto_fit) continue;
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
        layout.resolveBoxModel(it.box, cb_w);
        const oi = try layout.outerIntrinsic(ctx, it.box);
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
    if (layout.specifiedContentWidth(ch, area_w)) |w| return layout.minMaxConstrainWidth(ch, w, area_w) + horiz;
    const st = ch.style;
    const avail = area_w - ch.margin.left - ch.margin.right - horiz;
    const js = selfAlign(b.style.justify_items, st.justify_self);
    const auto_margin = st.margin_left == .auto or st.margin_right == .auto;
    const stretch = (js == .stretch or (js == .normal and ch.kind != .replaced)) and !auto_margin;
    if (stretch) return layout.minMaxConstrainWidth(ch, @max(0, avail), area_w) + horiz;
    const intr = try layout.intrinsicWidths(ctx, ch);
    return layout.minMaxConstrainWidth(ch, @min(@max(intr.min, avail), intr.max), area_w) + horiz;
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
    sizeTracks(p.cols, p.items, .cols, content_w, p.col_gap, jc == .normal or jc == .stretch, .normal);

    // Rows: item heights at their column area widths.
    const RowsJob = struct {
        b: *Box,
        p: *const Prepared,
        def_h: ?LU,
        fn run(j: *const @This(), wctx: *Ctx, it: *Item) Allocator.Error!void {
            const aw = areaSize(j.p.cols, it.col, it.col_span, j.p.col_gap);
            const w = try itemWidth(wctx, j.b, it, aw);
            const ch = it.box;
            const def_ih: ?LU = if (layout.specifiedContentHeight(ch, j.def_h)) |h| layout.minMaxConstrainHeight(ch, h, j.def_h) else null;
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
    sizeTracks(p.rows, p.items, .rows, def_h, p.row_gap, ac == .normal or ac == .stretch, .normal);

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
        content_h = layout.minMaxConstrainHeight(b, rows_total, cb_h);
    }
    if (content_h != rows_total and def_h == null and (ac == .normal or ac == .stretch)) {
        // min-height made the container taller: stretch auto rows.
        sizeTracks(p.rows, p.items, .rows, content_h, p.row_gap, true, .normal);
    }
    positionTracks(p.rows, content_h, p.row_gap, s.align_content);

    // Baselines per row (align-self: baseline).
    var row_baseline: std.AutoHashMapUnmanaged(i32, LU) = .empty;
    for (p.items) |*it| {
        const as = selfAlign(s.align_items, it.box.style.align_self);
        if (as == .baseline and it.row_span == 1) {
            const gop = try row_baseline.getOrPut(ctx.temp, it.row);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* = @max(gop.value_ptr.*, it.baseline);
        }
    }

    // Final item layout and alignment.
    const FinalJob = struct {
        b: *Box,
        p: *const Prepared,
        row_baseline: *const std.AutoHashMapUnmanaged(i32, LU),
        content_x: LU,
        content_y: LU,
        fn run(j: *const @This(), wctx: *Ctx, it: *Item) Allocator.Error!void {
            try finalItem(wctx, j.b, j.p, j.row_baseline, j.content_x, j.content_y, it);
        }
    };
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
        else => {},
    }
    // Distributed space accumulates exactly (the last track ends flush).
    const dist_total: LU = switch (kw) {
        .space_between => if (n > 1 and free > 0) free else 0,
        .space_around => if (free > 0 and n > 0) free - @divTrunc(free, n) else 0,
        .space_evenly => if (free > 0) free - 2 * @divTrunc(free, n + 1) else 0,
        else => 0,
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
pub fn intrinsicWidths(ctx: *Ctx, b: *Box) Allocator.Error!layout.Intrinsic {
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
    sizeTracks(p.cols, p.items, .cols, null, p.col_gap, false, .min_content);
    const min = sum(p.cols, p.col_gap);
    sizeTracks(p.cols, p.items, .cols, null, p.col_gap, false, .max_content);
    const max = sum(p.cols, p.col_gap);
    return .{ .min = min, .max = @max(min, max) };
}

/// The final layout and alignment of one grid item.
fn finalItem(ctx: *Ctx, b: *Box, p: *const Prepared, row_baseline: *const std.AutoHashMapUnmanaged(i32, LU), content_x: LU, content_y: LU, it: *Item) Allocator.Error!void {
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
    var def_ih: ?LU = if (layout.specifiedContentHeight(ch, ah)) |h| layout.minMaxConstrainHeight(ch, h, ah) else null;
    if (stretch_h) def_ih = layout.minMaxConstrainHeight(ch, @max(0, ah - ch.margin.top - ch.margin.bottom - ch.border.vertical() - ch.padding.vertical()), ah);
    layout.computeRelOffset(ch, aw, ah);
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
            else => 0,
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
            .baseline => if (row_baseline.get(it.row)) |mb| mb - (ch.margin.top + (ch.first_baseline orelse ch.height)) else 0,
            .last_baseline => free_y,
            else => 0,
        };
    }
    ch.x = content_x + ax + ch.margin.left + off_x;
    ch.y = content_y + ay + ch.margin.top + off_y;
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
    g.await(io) catch {};
    defer for (forks) |*w| w.deinitScratch();
    for (errs) |e| if (e) |err| return err;
    for (forks) |*w| try ctx.join(w);
}
