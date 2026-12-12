//! Geometry for the rasterizer: matrices, shapes and their coverage,
//! gradient spans, row limits and the parallel loops.

const std = @import("std");
const lib = @import("limn");
const dl = lib.paint;
const Color = lib.css.values.Color;
const BlockCache = @import("../block_cache.zig").BlockCache;
const RectF = dl.RectF;
const RRect = dl.RRect;
const fillWords = @import("../raster.zig").fillWords;
const Target = @import("../raster.zig").Target;
const Mask = @import("../raster.zig").Mask;
const Source = @import("../raster.zig").Source;
const lut_size = @import("../raster.zig").lut_size;
const sampleSource = @import("fill.zig").sampleSource;
const BlendCache = @import("fill.zig").BlendCache;

// ----------------------------------------------------------------------
// Geometry

pub const Mat = [9]f32;
pub const ident: Mat = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };

pub fn mul(a: Mat, b: Mat) Mat {
    var r: Mat = @splat(0);
    for (0..3) |row| for (0..3) |col| {
        var s: f32 = 0;
        for (0..3) |k| s += a[row * 3 + k] * b[k * 3 + col];
        r[row * 3 + col] = s;
    };
    return r;
}

pub fn invert(m: Mat) ?Mat {
    const a = m[0];
    const b = m[1];
    const cc = m[2];
    const d = m[3];
    const e = m[4];
    const f = m[5];
    const g = m[6];
    const h = m[7];
    const i = m[8];
    const cof_a = e * i - f * h;
    const cof_b = -(d * i - f * g);
    const cof_c = d * h - e * g;
    const det = a * cof_a + b * cof_b + cc * cof_c;
    if (@abs(det) < 1e-12) return null;
    const inv_det = 1 / det;
    return .{
        cof_a * inv_det, -(b * i - cc * h) * inv_det, (b * f - cc * e) * inv_det,
        cof_b * inv_det, (a * i - cc * g) * inv_det,  -(a * f - cc * d) * inv_det,
        cof_c * inv_det, -(a * h - b * g) * inv_det,  (a * e - b * d) * inv_det,
    };
}

pub fn apply(m: Mat, x: f32, y: f32) [2]f32 {
    const w = m[6] * x + m[7] * y + m[8];
    const ww = if (@abs(w) < 1e-9) 1e-9 else w;
    return .{ (m[0] * x + m[1] * y + m[2]) / ww, (m[3] * x + m[4] * y + m[5]) / ww };
}

/// An inverse transform that maps device x to local x and y to y (a scale
/// and a translation): apply() then gives an x that doesn't depend on the
/// device y and the reverse (the other terms are zeros), each growing or
/// shrinking with its coordinate, so a pixel's samples lie on a grid.
pub fn axisAligned(inv: Mat) bool {
    return inv[1] == 0 and inv[3] == 0 and inv[6] == 0 and inv[7] == 0;
}

/// The local coordinates of a pixel's samples under an axisAligned()
/// inverse: sample (i, j) is at (xs[i], ys[j]), equal to
/// apply(inv, fx + ss_offsets[i], fy + ss_offsets[j]).
pub fn sampleGrid(inv: Mat, fx: f32, fy: f32) [2][ss]f32 {
    var g: [2][ss]f32 = @splat(@splat(0));
    for (ss_offsets, 0..) |o, i| {
        const s = apply(inv, fx + o, fy + o);
        g[0][i] = s[0];
        g[1][i] = s[1];
    }
    return g;
}

/// The number of a device pixel's ss x ss samples inside `shape` (local)
/// under the inverse transform `inv` (`grid`: axisAligned(inv)).
pub fn transformedHits(shape: Shape, inv: Mat, grid: bool, fx: f32, fy: f32) u32 {
    if (grid) {
        const g = sampleGrid(inv, fx, fy);
        return shape.gridHits(g[0], g[1]);
    }
    var hits: u32 = 0;
    for (ss_offsets) |oy| for (ss_offsets) |ox| {
        const s = apply(inv, fx + ox, fy + oy);
        if (shape.contains(s[0], s[1])) hits += 1;
    };
    return hits;
}

pub fn isTranslate(m: Mat) bool {
    return m[0] == 1 and m[1] == 0 and m[3] == 0 and m[4] == 1 and m[6] == 0 and m[7] == 0 and m[8] == 1;
}

pub const IRect = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,

    pub fn empty(r: IRect) bool {
        return r.x1 <= r.x0 or r.y1 <= r.y0;
    }

    pub fn intersect(a: IRect, b: IRect) IRect {
        return .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
    }

    pub fn unite(a: IRect, b: IRect) IRect {
        if (a.empty()) return b;
        if (b.empty()) return a;
        return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
    }

    pub fn outset(r: IRect, d: i32) IRect {
        return .{ .x0 = r.x0 - d, .y0 = r.y0 - d, .x1 = r.x1 + d, .y1 = r.y1 + d };
    }

    pub const none: IRect = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
};

fn clampI(x: f32) i32 {
    return @intFromFloat(std.math.clamp(x, -1e8, 1e8));
}

/// Device-space pixel bounds of a local rect under `m`.
pub fn deviceBounds(m: Mat, r: RectF) IRect {
    if (isTranslate(m)) {
        return .{ .x0 = clampI(@floor(r.x + m[2])), .y0 = clampI(@floor(r.y + m[5])), .x1 = clampI(@ceil(r.x + r.w + m[2])), .y1 = clampI(@ceil(r.y + r.h + m[5])) };
    }
    var minx: f32 = std.math.floatMax(f32);
    var miny: f32 = std.math.floatMax(f32);
    var maxx: f32 = -std.math.floatMax(f32);
    var maxy: f32 = -std.math.floatMax(f32);
    const corners = [4][2]f32{ .{ r.x, r.y }, .{ r.x + r.w, r.y }, .{ r.x, r.y + r.h }, .{ r.x + r.w, r.y + r.h } };
    for (corners) |p| {
        const w = m[6] * p[0] + m[7] * p[1] + m[8];
        if (w <= 1e-6) return .{ .x0 = -1 << 20, .y0 = -1 << 20, .x1 = 1 << 20, .y1 = 1 << 20 };
        const q = apply(m, p[0], p[1]);
        minx = @min(minx, q[0]);
        miny = @min(miny, q[1]);
        maxx = @max(maxx, q[0]);
        maxy = @max(maxy, q[1]);
    }
    return .{ .x0 = clampI(@floor(minx)), .y0 = clampI(@floor(miny)), .x1 = clampI(@ceil(maxx)), .y1 = clampI(@ceil(maxy)) };
}

pub fn rrectContains(r: RRect, x: f32, y: f32) bool {
    const rc = r.rect;
    if (x < rc.x or y < rc.y or x > rc.x + rc.w or y > rc.y + rc.h) return false;
    const rad = r.radii;
    // Corner centers.
    if (rad[0][0] > 0 and x < rc.x + rad[0][0] and y < rc.y + rad[0][1]) return inEllipse(x, y, rc.x + rad[0][0], rc.y + rad[0][1], rad[0][0], rad[0][1]);
    if (rad[1][0] > 0 and x > rc.x + rc.w - rad[1][0] and y < rc.y + rad[1][1]) return inEllipse(x, y, rc.x + rc.w - rad[1][0], rc.y + rad[1][1], rad[1][0], rad[1][1]);
    if (rad[2][0] > 0 and x > rc.x + rc.w - rad[2][0] and y > rc.y + rc.h - rad[2][1]) return inEllipse(x, y, rc.x + rc.w - rad[2][0], rc.y + rc.h - rad[2][1], rad[2][0], rad[2][1]);
    if (rad[3][0] > 0 and x < rc.x + rad[3][0] and y > rc.y + rc.h - rad[3][1]) return inEllipse(x, y, rc.x + rad[3][0], rc.y + rc.h - rad[3][1], rad[3][0], rad[3][1]);
    return true;
}

fn inEllipse(x: f32, y: f32, cx: f32, cy: f32, rx: f32, ry: f32) bool {
    if (rx <= 0 or ry <= 0) return false;
    const dx = (x - cx) / rx;
    const dy = (y - cy) / ry;
    return dx * dx + dy * dy <= 1;
}

/// Point-in-polygon test; NaN points separate closed contours.
fn polygonContains(pts: []const [2]f32, evenodd: bool, x: f32, y: f32) bool {
    if (pts.len < 3) return false;
    var winding: i32 = 0;
    var start: usize = 0;
    while (start < pts.len) {
        var end = start;
        while (end < pts.len and !std.math.isNan(pts[end][0])) end += 1;
        const contour = pts[start..end];
        if (contour.len >= 2) {
            var j = contour.len - 1;
            for (contour, 0..) |p, i| {
                const q = contour[j];
                if ((p[1] > y) != (q[1] > y)) {
                    const xi = (q[0] - p[0]) * (y - p[1]) / (q[1] - p[1]) + p[0];
                    if (x < xi) winding += if (q[1] > p[1]) 1 else -1;
                }
                j = i;
            }
        }
        start = end + 1;
    }
    return if (evenodd) @mod(winding, 2) != 0 else winding != 0;
}

pub const Shape = union(enum) {
    rect: RectF,
    rrect: RRect,
    /// Everything outside a rounded rect (within `bounds`).
    outside: struct { rr: RRect, bounds: RectF },
    ellipse: struct { cx: f32, cy: f32, rx: f32, ry: f32 },
    polygon: struct { pts: []const [2]f32, evenodd: bool = false },
    /// Area between two rounded rects (strokes).
    ring: struct { outer: RRect, inner: RRect },

    pub fn bounds(s: Shape) RectF {
        return switch (s) {
            .rect => |r| r,
            .rrect => |r| r.rect,
            .outside => |o| o.bounds,
            .ellipse => |e| .{ .x = e.cx - e.rx, .y = e.cy - e.ry, .w = 2 * e.rx, .h = 2 * e.ry },
            .polygon => |p| blk: {
                var minx: f32 = std.math.floatMax(f32);
                var miny: f32 = std.math.floatMax(f32);
                var maxx: f32 = -std.math.floatMax(f32);
                var maxy: f32 = -std.math.floatMax(f32);
                for (p.pts) |q| {
                    if (std.math.isNan(q[0])) continue;
                    minx = @min(minx, q[0]);
                    miny = @min(miny, q[1]);
                    maxx = @max(maxx, q[0]);
                    maxy = @max(maxy, q[1]);
                }
                if (p.pts.len == 0) break :blk .{ .x = 0, .y = 0, .w = 0, .h = 0 };
                break :blk .{ .x = minx, .y = miny, .w = maxx - minx, .h = maxy - miny };
            },
            .ring => |r| r.outer.rect,
        };
    }

    pub fn contains(s: Shape, x: f32, y: f32) bool {
        return switch (s) {
            .rect => |r| x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h,
            .rrect => |r| rrectContains(r, x, y),
            .outside => |o| !rrectContains(o.rr, x, y),
            .ellipse => |e| inEllipse(x, y, e.cx, e.cy, e.rx, e.ry),
            .polygon => |p| polygonContains(p.pts, p.evenodd, x, y),
            .ring => |r| rrectContains(r.outer, x, y) and !rrectContains(r.inner, x, y),
        };
    }

    /// The number of the ss x ss samples of the local pixel square at
    /// (x0, y0) that contains() holds for.
    pub fn hits(s: Shape, x0: f32, y0: f32) u32 {
        switch (s) {
            .rrect => |r| return rrectHits(r, x0, y0),
            .outside => |o| return ss * ss - rrectHits(o.rr, x0, y0),
            else => {},
        }
        var n: u32 = 0;
        for (ss_offsets) |oy| for (ss_offsets) |ox| {
            if (s.contains(x0 + ox, y0 + oy)) n += 1;
        };
        return n;
    }

    /// hits() for samples on a grid: sample (i, j) at (xs[i], ys[j]).
    fn gridHits(s: Shape, xs: [ss]f32, ys: [ss]f32) u32 {
        switch (s) {
            .rect => |r| {
                // (contains() is a test on x and a test on y.)
                var nx: u32 = 0;
                var ny: u32 = 0;
                for (xs) |x| nx += @intFromBool(x >= r.x and x < r.x + r.w);
                for (ys) |y| ny += @intFromBool(y >= r.y and y < r.y + r.h);
                return nx * ny;
            },
            .rrect, .outside => {
                const rr = if (s == .rrect) s.rrect else s.outside.rr;
                var n: u32 = 0;
                if (rrectAll(rr, @min(xs[0], xs[ss - 1]), @max(xs[0], xs[ss - 1]), @min(ys[0], ys[ss - 1]), @max(ys[0], ys[ss - 1]))) |all| {
                    n = if (all) ss * ss else 0;
                } else {
                    for (ys) |y| for (xs) |x| {
                        if (rrectContains(rr, x, y)) n += 1;
                    };
                }
                return if (s == .rrect) n else ss * ss - n;
            },
            else => {},
        }
        var n: u32 = 0;
        for (ys) |y| for (xs) |x| {
            if (s.contains(x, y)) n += 1;
        };
        return n;
    }

    /// Classifies a local axis-aligned pixel square: 1 fully inside, 0
    /// fully outside, null partial.
    pub fn classify(s: Shape, x0: f32, y0: f32, x1: f32, y1: f32) ?f32 {
        switch (s) {
            .rect => |r| {
                // Exact area coverage.
                const cx = @min(x1, r.x + r.w) - @max(x0, r.x);
                const cy = @min(y1, r.y + r.h) - @max(y0, r.y);
                if (cx <= 0 or cy <= 0) return 0;
                return cx * cy / ((x1 - x0) * (y1 - y0));
            },
            .rrect => |r| return classifyRRect(r, x0, y0, x1, y1),
            .outside => |o| {
                const k = classifyRRect(o.rr, x0, y0, x1, y1) orelse return null;
                if (k == 0) return 1;
                if (k == 1) return 0;
                return null;
            },
            .ring => |r| {
                const ko = classifyRRect(r.outer, x0, y0, x1, y1);
                if (ko != null and ko.? == 0) return 0;
                const ki = classifyRRect(r.inner, x0, y0, x1, y1);
                if (ki != null and ki.? == 1) return 0;
                if (ko != null and ko.? == 1 and ki != null and ki.? == 0) return 1;
                return null;
            },
            else => {
                const b = s.bounds();
                if (x1 <= b.x or y1 <= b.y or x0 >= b.x + b.w or y0 >= b.y + b.h) return 0;
                return null;
            },
        }
    }
};

pub fn classifyRRect(r: RRect, x0: f32, y0: f32, x1: f32, y1: f32) ?f32 {
    const rc = r.rect;
    if (x1 <= rc.x or y1 <= rc.y or x0 >= rc.x + rc.w or y0 >= rc.y + rc.h) return 0;
    if (r.isRect()) {
        const cx = @min(x1, rc.x + rc.w) - @max(x0, rc.x);
        const cy = @min(y1, rc.y + rc.h) - @max(y0, rc.y);
        if (cx <= 0 or cy <= 0) return 0;
        return cx * cy / ((x1 - x0) * (y1 - y0));
    }
    if (x0 < rc.x or y0 < rc.y or x1 > rc.x + rc.w or y1 > rc.y + rc.h) return null;
    const rad = r.radii;
    // Inside unless the square touches a corner box.
    if (x0 < rc.x + rad[0][0] and y0 < rc.y + rad[0][1]) return null;
    if (x1 > rc.x + rc.w - rad[1][0] and y0 < rc.y + rad[1][1]) return null;
    if (x1 > rc.x + rc.w - rad[2][0] and y1 > rc.y + rc.h - rad[2][1]) return null;
    if (x0 < rc.x + rad[3][0] and y1 > rc.y + rc.h - rad[3][1]) return null;
    return 1;
}

const Axis = enum { none, vertical, horizontal };

/// Linear gradients whose color depends on one coordinate only: with
/// x1 == x0 the term (u - x0) * dx is ±0 and t depends on v alone (and
/// vice versa); a ±0 term doesn't change the sum (or only the sign of a
/// zero t, which maps to the same color).
pub fn axisGradient(g: *const dl.Gradient) Axis {
    if (g.kind != .linear) return .none;
    if (g.x1 == g.x0) return .vertical;
    if (g.y1 == g.y0) return .horizontal;
    return .none;
}

/// The run [span[0], span[1]) of row `py` of a gradient fill of `t`.
const GradientRow = struct {
    t: *Target,
    py: i32,
    span: [2]i32,
    m: Mat,
    clip_mask: ?*const Mask,
    payload: @FieldType(Source, "gradient"),
};

/// Colors of the columns of a horizontal gradient (index x - x0).
pub const AxisCache = struct {
    x0: i32,
    // zlinter-disable-next-line no_undefined - cols[k] is written before it is read, when known[k] is set (zeroing it would cost every fill 10 KB)
    cols: [2048]?Color = undefined,
    known: [2048]bool = [_]bool{false} ** 2048,
};

/// The inside run of a row of a vertical or horizontal linear gradient
/// fill: colors are computed once per row (vertical) or column
/// (horizontal) instead of per pixel; tile bounds are still checked per
/// pixel exactly as tileCoord() does.
pub fn gradientSpan(row: GradientRow, cache: *BlendCache, axis_cache: *AxisCache) void {
    const t = row.t;
    const py = row.py;
    const span = row.span;
    const m = row.m;
    const clip_mask = row.clip_mask;
    const payload = row.payload;
    const src: Source = .{ .gradient = payload };
    const tl = payload.tiling;
    const axis = axisGradient(payload.g);
    const ly = @as(f32, @floatFromInt(py)) - m[5] + 0.5;
    // The row's v must be inside the tile, as in tileCoord().
    var vv = ly - tl.tile.y;
    if (tl.repeat_y and tl.step_y > 0 and !(vv >= 0 and vv < tl.step_y)) vv = @mod(vv, tl.step_y);
    if (vv < 0 or vv >= tl.tile.h) return;
    if (axis == .vertical and clip_mask == null) {
        // u grows with x: when both ends of the run are inside the tile
        // (without wrapping), every pixel is, and an opaque row color is
        // stored as one run.
        const u_first = (@as(f32, @floatFromInt(span[0])) - m[2] + 0.5) - tl.tile.x;
        const u_last = (@as(f32, @floatFromInt(span[1] - 1)) - m[2] + 0.5) - tl.tile.x;
        const limit = if (tl.repeat_x and tl.step_x > 0) @min(tl.step_x, tl.tile.w) else tl.tile.w;
        if (u_first >= 0 and u_last < limit) {
            const lx = @as(f32, @floatFromInt(span[0])) - m[2] + 0.5;
            const col = sampleSource(src, lx, ly, ident, true) orelse return;
            if (col.a == 255) {
                const start = t.idx(span[0], py);
                const end = t.idx(span[1] - 1, py) + 4;
                fillWords(std.mem.bytesAsSlice(u32, t.px[start..end]), @bitCast([4]u8{ col.r, col.g, col.b, 255 }));
                return;
            }
            if (col.a == 0) return;
        }
    }
    var row_col: ?Color = null;
    var row_known = false;
    var x = span[0];
    while (x < span[1]) : (x += 1) {
        var cov: f32 = 1;
        if (clip_mask) |cm| {
            const cc = cm.at(x, py);
            if (cc == 0) continue;
            cov = @as(f32, @floatFromInt(cc)) / 255;
        }
        const lx = @as(f32, @floatFromInt(x)) - m[2] + 0.5;
        var u = lx - tl.tile.x;
        if (tl.repeat_x and tl.step_x > 0 and !(u >= 0 and u < tl.step_x)) u = @mod(u, tl.step_x);
        if (u < 0 or u >= tl.tile.w) continue;
        const col: ?Color = switch (axis) {
            .vertical => blk: {
                if (!row_known) {
                    row_col = sampleSource(src, lx, ly, ident, true);
                    row_known = true;
                }
                break :blk row_col;
            },
            .horizontal => blk: {
                const k: usize = @intCast(x - axis_cache.x0);
                if (k >= axis_cache.cols.len) break :blk sampleSource(src, lx, ly, ident, true);
                if (!axis_cache.known[k]) {
                    axis_cache.cols[k] = sampleSource(src, lx, ly, ident, true);
                    axis_cache.known[k] = true;
                }
                break :blk axis_cache.cols[k];
            },
            .none => unreachable,
        };
        const cc = col orelse continue;
        if (cc.a == 0) continue;
        const i = t.idx(x, py);
        cache.blend(t.px[i..][0..4], cc, cov * 1);
    }
}

/// Gradients sampled 8 pixels at a time (non-repeating linear and radial).
pub fn simdGradient(g: *const dl.Gradient) bool {
    return !g.repeating and (g.kind == .linear or g.kind == .radial);
}

const lanes = 8;
const VF = @Vector(lanes, f32);
const VI = @Vector(lanes, i32);

/// The inside run of a row of a linear or radial gradient fill, with the
/// LUT index computed for 8 pixels at once using exactly sampleSource()'s
/// operations per lane. Chunks that need tile wrapping (or a partial chunk
/// at the end) go through sampleSource().
pub fn gradientSpanSimd(row: GradientRow, cache: *BlendCache) void {
    const t = row.t;
    const py = row.py;
    const span = row.span;
    const m = row.m;
    const clip_mask = row.clip_mask;
    const payload = row.payload;
    const src: Source = .{ .gradient = payload };
    const tl = payload.tiling;
    const gr = payload.g;
    const ly = @as(f32, @floatFromInt(py)) - m[5] + 0.5;
    var vv = ly - tl.tile.y;
    if (tl.repeat_y and tl.step_y > 0 and !(vv >= 0 and vv < tl.step_y)) vv = @mod(vv, tl.step_y);
    if (vv < 0 or vv >= tl.tile.h) return;
    const lo = payload.lo;
    const hi = payload.hi;
    const last: i32 = lut_size - 1;
    // Written for a chunk whenever vector_ok, before they are read.
    var idx: [lanes]i32 = @splat(0);
    var ok: [lanes]bool = @splat(false);
    var x = span[0];
    while (x < span[1]) {
        const n: i32 = @min(lanes, span[1] - x);
        var vector_ok = n == lanes;
        if (vector_ok) {
            const xs: VI = @as(VI, @splat(x)) + std.simd.iota(i32, lanes);
            const lx = @as(VF, @floatFromInt(xs)) - @as(VF, @splat(m[2])) + @as(VF, @splat(0.5));
            const u = lx - @as(VF, @splat(tl.tile.x));
            // Lanes needing a wrap use the scalar path.
            if (tl.repeat_x and tl.step_x > 0) {
                const inside = (u >= @as(VF, @splat(0))) & (u < @as(VF, @splat(tl.step_x)));
                if (!@reduce(.And, inside)) vector_ok = false;
            }
            if (vector_ok) {
                const valid = (u >= @as(VF, @splat(0))) & (u < @as(VF, @splat(tl.tile.w)));
                const tv: VF = switch (gr.kind) {
                    .linear => blk: {
                        const dx = gr.x1 - gr.x0;
                        const dy = gr.y1 - gr.y0;
                        const len2 = dx * dx + dy * dy;
                        if (!(len2 > 0)) break :blk @splat(0);
                        break :blk ((u - @as(VF, @splat(gr.x0))) * @as(VF, @splat(dx)) + @as(VF, @splat((vv - gr.y0) * dy))) / @as(VF, @splat(len2));
                    },
                    .radial => blk: {
                        if (gr.rx <= 0 or gr.ry <= 0) break :blk @splat(1);
                        const ex = (u - @as(VF, @splat(gr.cx))) / @as(VF, @splat(gr.rx));
                        const ey: f32 = (vv - gr.cy) / gr.ry;
                        break :blk @sqrt(ex * ex + @as(VF, @splat(ey * ey)));
                    },
                    // simdGradient() takes linear and radial gradients only.
                    .conic => unreachable,
                };
                const fl = (tv - @as(VF, @splat(lo))) / @as(VF, @splat(hi - lo)) * @as(VF, @splat(@as(f32, lut_size)));
                const cl = @max(@as(VF, @splat(0)), @min(@floor(fl), @as(VF, @splat(@as(f32, lut_size - 1)))));
                const ii: VI = @intFromFloat(cl);
                const below = tv < @as(VF, @splat(lo));
                const above = tv > @as(VF, @splat(hi));
                inline for (0..lanes) |k| {
                    idx[k] = if (below[k]) 0 else if (above[k]) last else ii[k];
                    ok[k] = valid[k];
                }
            }
        }
        var k: i32 = 0;
        lanes_loop: while (k < n) : (k += 1) {
            const px = x + k;
            var cov: f32 = 1;
            if (clip_mask) |cm| {
                const cc = cm.at(px, py);
                if (cc == 0) continue :lanes_loop;
                cov = @as(f32, @floatFromInt(cc)) / 255;
            }
            const col: Color = if (vector_ok) blk: {
                if (!ok[@intCast(k)]) continue :lanes_loop;
                break :blk payload.lut[@intCast(idx[@intCast(k)])];
            } else (sampleSource(src, @as(f32, @floatFromInt(px)) - m[2] + 0.5, ly, ident, true) orelse continue :lanes_loop);
            if (col.a == 0) continue :lanes_loop;
            const i = t.idx(px, py);
            cache.blend(t.px[i..][0..4], col, cov * 1);
        }
        x += n;
    }
}

/// For a translation `m`: the run [lo, hi) of pixels of row `py` within
/// [x0, x1) whose squares classify() as entirely inside the convex `shape`
/// (rect or rounded rect; such squares form one contiguous run). Pixels
/// outside the run are left for the caller to classify.
pub fn insideSpan(shape: Shape, m: Mat, py: i32, x0: i32, x1: i32) [2]i32 {
    switch (shape) {
        .rect, .rrect => {},
        else => return .{ x0, x0 },
    }
    const ly = @as(f32, @floatFromInt(py)) - m[5];
    const full = struct {
        fn f(sh: Shape, mm: Mat, yy: f32, px: i32) bool {
            const lx = @as(f32, @floatFromInt(px)) - mm[2];
            const k = sh.classify(lx, yy, lx + 1, yy + 1) orelse return false;
            return k == 1;
        }
    }.f;
    // The pixels before lim[0] and from lim[1] on are known not to be full
    // (a shadow's mask or a clipped fill reaches well beyond the shape):
    // the scans start there.
    const lim = rowLimits(shape, m, py, x0, x1, true);
    var lo = lim[0];
    while (lo < lim[1] and !full(shape, m, ly, lo)) lo += 1;
    if (lo >= lim[1]) return .{ x0, x0 };
    var hi = lim[1];
    while (hi > lo and !full(shape, m, ly, hi - 1)) hi -= 1;
    return .{ lo, hi };
}

/// A threshold test on the left edge lx = px - m[2] of a pixel's local
/// square. Each holds for a prefix (le1, lt) or a suffix (ge, gt1) of a row,
/// the left edge growing (weakly) with px.
const EdgeTest = enum {
    /// lx + 1 <= t
    le1,
    /// lx < t
    lt,
    /// lx >= t
    ge,
    /// lx + 1 > t
    gt1,

    inline fn holds(comptime e: EdgeTest, m2: f32, px: i32, t: f32) bool {
        const lx = @as(f32, @floatFromInt(px)) - m2;
        return switch (e) {
            .le1 => lx + 1 <= t,
            .lt => lx < t,
            .ge => lx >= t,
            .gt1 => lx + 1 > t,
        };
    }

    /// The first pixel of [x0, x1) a prefix test fails for, or a suffix
    /// test holds for (x1 if none).
    fn bound(comptime e: EdgeTest, m2: f32, x0: i32, x1: i32, t: f32) i32 {
        if (x0 >= x1) return x1;
        const prefix = e == .le1 or e == .lt;
        if (prefix) {
            if (!e.holds(m2, x0, t)) return x0;
        } else if (!e.holds(m2, x1 - 1, t)) return x1;
        var lo = x0;
        var hi = x1;
        while (lo < hi) {
            const mid = lo + @divFloor(hi - lo, 2);
            if (e.holds(m2, mid, t) == prefix) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
};

/// For a translation `m` and a rect or rounded rect: [a, b) within
/// [x0, x1) such that, on row `py`, the pixels before a and from b on
/// classify() as 0 (their squares don't reach the shape's rect), or, with
/// `full_only`, as something other than 1 (they also include the squares
/// that leave the rect or touch a corner box of the row, which a rounded
/// rect never classifies as 1). Empty when that is so for the whole row.
pub fn rowLimits(shape: Shape, m: Mat, py: i32, x0: i32, x1: i32, comptime full_only: bool) [2]i32 {
    const rr: RRect = switch (shape) {
        .rect => |r| .{ .rect = r },
        .rrect => |r| r,
        else => return .{ x0, x1 },
    };
    const rc = rr.rect;
    const ly = @as(f32, @floatFromInt(py)) - m[5];
    // (classify(): cy <= 0 for a rect; the first test of classifyRRect().)
    if (ly + 1 <= rc.y or ly >= rc.y + rc.h) return .{ x0, x0 };
    if (!full_only or rr.isRect()) {
        const a = EdgeTest.bound(.le1, m[2], x0, x1, rc.x);
        return .{ a, EdgeTest.bound(.ge, m[2], a, x1, rc.x + rc.w) };
    }
    // classifyRRect() with corners: null for squares leaving the rect...
    if (ly < rc.y or ly + 1 > rc.y + rc.h) return .{ x0, x0 };
    // ... or touching a corner box.
    const rad = rr.radii;
    var left = rc.x;
    var right = rc.x + rc.w;
    if (ly < rc.y + rad[0][1]) left = @max(left, rc.x + rad[0][0]);
    if (ly + 1 > rc.y + rc.h - rad[3][1]) left = @max(left, rc.x + rad[3][0]);
    if (ly < rc.y + rad[1][1]) right = @min(right, rc.x + rc.w - rad[1][0]);
    if (ly + 1 > rc.y + rc.h - rad[2][1]) right = @min(right, rc.x + rc.w - rad[2][0]);
    const a = EdgeTest.bound(.lt, m[2], x0, x1, left);
    return .{ a, EdgeTest.bound(.gt1, m[2], a, x1, right) };
}

/// Pixel loops smaller than this run on one thread.
pub const parallel_min_pixels = 1 << 15;

/// Where parallel loops may run.
pub const Par = struct {
    io: ?std.Io = null,
    threads: usize = 1,

    /// Runs `job.run(lo, hi)` over sub-ranges of [0, n) (`cost` pixels of
    /// work per item), in parallel when worthwhile. Items must be
    /// independent.
    /// Runs `job.run(i, i + 1)` for each i in [0, n), threads taking the
    /// next item from a shared counter (items of uneven cost).
    pub fn each(p: Par, n: usize, job: anytype) void {
        const Shared = struct {
            job: @TypeOf(job),
            n: usize,
            next: std.atomic.Value(usize) = .init(0),
            fn work(sh: *@This()) void {
                while (true) {
                    const i = sh.next.fetchAdd(1, .monotonic);
                    if (i >= sh.n) return;
                    sh.job.run(i, i + 1);
                }
            }
        };
        var sh: Shared = .{ .job = job, .n = n };
        const io = p.io orelse return sh.work();
        const k = @min(p.threads, n);
        if (k <= 1) return sh.work();
        var g: std.Io.Group = .init;
        var i: usize = 1;
        while (i < k) : (i += 1) g.async(io, Shared.work, .{&sh});
        sh.work();
        // (When canceled, cancel() still waits for the workers: they use `sh`.)
        g.await(io) catch g.cancel(io);
    }

    /// each(), calling `job.run(i, scratch)`: `scratch` is the calling
    /// thread's BlockCache over `gpa`, for memory an item frees again.
    pub fn eachCached(p: Par, n: usize, gpa: std.mem.Allocator, job: anytype) void {
        const Shared = struct {
            job: @TypeOf(job),
            n: usize,
            gpa: std.mem.Allocator,
            next: std.atomic.Value(usize) = .init(0),
            fn work(sh: *@This()) void {
                var cache = BlockCache.init(sh.gpa);
                defer cache.deinit();
                while (true) {
                    const i = sh.next.fetchAdd(1, .monotonic);
                    if (i >= sh.n) return;
                    sh.job.run(i, cache.allocator());
                }
            }
        };
        var sh: Shared = .{ .job = job, .n = n, .gpa = gpa };
        const io = p.io orelse return sh.work();
        const k = @min(p.threads, n);
        if (k <= 1) return sh.work();
        var g: std.Io.Group = .init;
        var i: usize = 1;
        while (i < k) : (i += 1) g.async(io, Shared.work, .{&sh});
        sh.work();
        g.await(io) catch g.cancel(io);
    }

    pub fn range(p: Par, n: usize, cost: usize, job: anytype) void {
        const io = p.io orelse return job.run(0, n);
        const k = @min(@min(p.threads, n), n * cost / parallel_min_pixels);
        if (k <= 1) return job.run(0, n);
        var g: std.Io.Group = .init;
        var i: usize = 1;
        while (i < k) : (i += 1) g.async(io, @TypeOf(job.*).run, .{ job, n * i / k, n * (i + 1) / k });
        job.run(0, n / k);
        g.await(io) catch g.cancel(io);
    }
};

/// Band `k` of `n` horizontal bands of `area`.
pub fn bandOf(area: IRect, k: usize, n: usize) IRect {
    const rows: usize = @intCast(area.y1 - area.y0);
    const y0: i32 = area.y0 + @as(i32, @intCast(rows * k / n));
    const y1: i32 = area.y0 + @as(i32, @intCast(rows * (k + 1) / n));
    return .{ .x0 = area.x0, .y0 = y0, .x1 = area.x1, .y1 = y1 };
}

pub const ss = 4;
pub const ss_offsets: [ss]f32 = .{ 0.125, 0.375, 0.625, 0.875 };

/// Which branch of rrectContains() a point takes: 0 to 3 the corner whose
/// ellipse decides, 4 inside the rect and no corner box (true), 5 outside
/// the rect (false).
fn rrectBranch(r: RRect, x: f32, y: f32) u8 {
    const rc = r.rect;
    if (x < rc.x or y < rc.y or x > rc.x + rc.w or y > rc.y + rc.h) return 5;
    const rad = r.radii;
    if (rad[0][0] > 0 and x < rc.x + rad[0][0] and y < rc.y + rad[0][1]) return 0;
    if (rad[1][0] > 0 and x > rc.x + rc.w - rad[1][0] and y < rc.y + rad[1][1]) return 1;
    if (rad[2][0] > 0 and x > rc.x + rc.w - rad[2][0] and y > rc.y + rc.h - rad[2][1]) return 2;
    if (rad[3][0] > 0 and x < rc.x + rad[3][0] and y > rc.y + rc.h - rad[3][1]) return 3;
    return 4;
}

/// Whether rrectContains() holds for all (true) or none (false) of a
/// pixel's samples, given the coordinates of its outermost ones (xl <= xh,
/// yl <= yh; the others lie between, on a grid); null when that takes
/// testing them one by one.
///
/// When the four outermost samples take the same branch of rrectContains(),
/// every sample does: each branch condition is a conjunction of threshold
/// tests on x and on y, so a condition that holds at the outermost samples
/// holds between them, and one that fails at the outermost sample nearest
/// its corner fails at all. Within a corner's branch the ellipse sum
/// ((x - cx) / rx)^2 + ((y - cy) / ry)^2 grows (weakly, also as rounded)
/// with the distance from the center along each axis, so the farthest
/// sample being inside puts all inside, and the nearest being outside puts
/// all outside.
pub fn rrectAll(r: RRect, xl: f32, xh: f32, yl: f32, yh: f32) ?bool {
    const b = rrectBranch(r, xl, yl);
    if (b == 5 or b != rrectBranch(r, xh, yl) or b != rrectBranch(r, xl, yh) or b != rrectBranch(r, xh, yh)) return null;
    if (b == 4) return true;
    // The samples farthest from and nearest to the corner's center.
    const far_near: [2][2]f32 = switch (b) {
        0 => .{ .{ xl, yl }, .{ xh, yh } },
        1 => .{ .{ xh, yl }, .{ xl, yh } },
        2 => .{ .{ xh, yh }, .{ xl, yl } },
        else => .{ .{ xl, yh }, .{ xh, yl } },
    };
    if (rrectContains(r, far_near[0][0], far_near[0][1])) return true;
    if (!rrectContains(r, far_near[1][0], far_near[1][1])) return false;
    return null;
}

/// The number of the ss x ss samples of the pixel square at local (x0, y0)
/// that rrectContains() holds for.
fn rrectHits(r: RRect, x0: f32, y0: f32) u32 {
    if (rrectAll(r, x0 + ss_offsets[0], x0 + ss_offsets[ss - 1], y0 + ss_offsets[0], y0 + ss_offsets[ss - 1])) |all| return if (all) ss * ss else 0;
    var hits: u32 = 0;
    for (ss_offsets) |oy| for (ss_offsets) |ox| {
        if (rrectContains(r, x0 + ox, y0 + oy)) hits += 1;
    };
    return hits;
}
