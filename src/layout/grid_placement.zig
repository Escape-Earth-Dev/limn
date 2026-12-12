//! Grid placement: the explicit grid from grid-template-* (repeat(),
//! auto-fill/auto-fit, named lines and areas), line-based and auto
//! placement of the items, and the tracks they make.

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("../css/values.zig");
const unit = @import("unit.zig");
const LU = unit.LU;
const box_mod = @import("box.zig");
const Box = box_mod.Box;

const computed = v.computed;
const Breadth = v.BreadthT(computed);
const TrackSize = v.TrackSizeT(computed);
const Item = @import("grid.zig").Item;
const Track = @import("grid.zig").Track;

/// The explicit grid of one axis.
pub const Explicit = struct {
    sizes: std.ArrayList(TrackSize) = .empty,
    /// Line names per line (len = sizes.len + 1).
    names: std.ArrayList(std.ArrayList([]const u8)) = .empty,
    /// Index range of auto-fit tracks.
    fit_start: usize = 0,
    fit_end: usize = 0,
};

pub fn breadthLen(b: Breadth, basis: ?LU) ?LU {
    return switch (b) {
        .lp => |l| switch (l) {
            .px => |p| unit.fromPx(p),
            else => if (basis) |bs| unit.fromPx(l.resolve(unit.toPx(bs))) else null,
        },
        else => null,
    };
}

pub fn trackMinMax(ts: TrackSize) struct { Breadth, Breadth, ?v.LP } {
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
pub fn buildExplicit(a: Allocator, list: v.TrackListT(computed), avail: ?LU, gap: LU) !Explicit {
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
pub fn areaLines(a: Allocator, areas: ?v.GridAreas, columns: bool) ![]AreaLine {
    const ar = areas orelse return &.{};
    var out: std.ArrayList(AreaLine) = .empty;
    errdefer out.deinit(a);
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
pub fn resolveLines(start: v.GridLine, end: v.GridLine, ex: *const Explicit, al: []const AreaLine, a: Allocator) !struct { start: ?i32, span: u32 } {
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
pub fn placeItems(a: Allocator, items: []Item, b: *const Box, n_cols_explicit: usize, n_rows_explicit: usize) !void {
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
    defer cursors.deinit(a);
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
            search: while (true) {
                if (cur_minor + minor_span > n_minor) {
                    cur_minor = 0;
                    cur_major += 1;
                    continue :search;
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
pub fn buildTracks(a: Allocator, ex: *const Explicit, auto_sizes: []const TrackSize, before: usize, total: usize) ![]Track {
    const tracks = try a.alloc(Track, total);
    const n_ex = ex.sizes.items.len;
    for (tracks, 0..) |*t, i| {
        const ts: TrackSize = if (i >= before and i - before < n_ex) ex.sizes.items[i - before] else blk: {
            const auto_list = if (auto_sizes.len > 0) auto_sizes else &[_]TrackSize{.{ .breadth = .auto }};
            if (i < before) {
                // Implicit tracks before the explicit grid repeat the list backwards.
                const k = (before - i - 1) % auto_list.len;
                break :blk auto_list[auto_list.len - 1 - k];
            }
            break :blk auto_list[(i - before - n_ex) % auto_list.len];
        };
        const mm = trackMinMax(ts);
        t.* = .{ .min = mm[0], .max = mm[1], .fit_limit = mm[2] };
        if (i >= before and i - before >= ex.fit_start and i - before < ex.fit_end) t.auto_fit = true;
    }
    return tracks;
}
