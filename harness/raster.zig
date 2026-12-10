//! Software rasterizer for the harness: renders a display list into an RGBA
//! framebuffer (used for PNG screenshots, pixel tests and the GLFW viewer).
//!
//! Drawing happens into premultiplied RGBA8 targets: the canvas itself
//! (always opaque) or an offscreen layer for opacity / blend / filter
//! groups. Shapes are anti-aliased by 4x4 supersampling (with exact
//! coverage for axis-aligned rectangles); clips are coverage masks in
//! device space; transforms are 3x3 projective matrices applied by inverse
//! mapping each device sample.

const std = @import("std");
const c = @import("stb");
const limn_text = @import("limn_text");
const tt = limn_text.stbtt;
const lib = @import("limn");
const dl = lib.paint;
const Color = lib.css.values.Color;
const v = lib.css.values;
const fonts_mod = @import("fonts.zig");
const BlockCache = @import("block_cache.zig").BlockCache;
const Images = @import("images.zig").Images;
const Image = @import("images.zig").Image;

const RectF = dl.RectF;
const RRect = dl.RRect;

pub const Canvas = struct {
    gpa: std.mem.Allocator,
    width: u32,
    height: u32,
    pixels: []u8, // RGBA8, opaque
    /// Document y coordinate of the canvas's first row (for scrolling).
    origin_y: i32 = 0,

    pub fn init(gpa: std.mem.Allocator, width: u32, height: u32, bg: Color) !Canvas {
        const pixels = try gpa.alloc(u8, @as(usize, width) * height * 4);
        var cv: Canvas = .{ .gpa = gpa, .width = width, .height = height, .pixels = pixels };
        cv.clear(bg);
        return cv;
    }

    pub fn clear(cv: *Canvas, bg: Color) void {
        fillWords(std.mem.bytesAsSlice(u32, cv.pixels), @bitCast([4]u8{ bg.r, bg.g, bg.b, 255 }));
    }

    /// init() with the clearing (and the first touch of the memory) spread
    /// over `io`'s thread pool.
    pub fn initIo(gpa: std.mem.Allocator, width: u32, height: u32, bg: Color, io: ?std.Io) !Canvas {
        const pixels = try gpa.alloc(u8, @as(usize, width) * height * 4);
        const cv: Canvas = .{ .gpa = gpa, .width = width, .height = height, .pixels = pixels };
        const Job = struct {
            px: []u8,
            row: usize,
            val: u32,
            fn run(j: *const @This(), lo: usize, hi: usize) void {
                fillWords(std.mem.bytesAsSlice(u32, j.px[lo * j.row .. hi * j.row]), j.val);
            }
        };
        const threads = if (io != null) std.Thread.getCpuCount() catch 1 else 1;
        const p: Par = .{ .io = io, .threads = threads };
        p.range(height, width, &Job{ .px = pixels, .row = @as(usize, width) * 4, .val = @bitCast([4]u8{ bg.r, bg.g, bg.b, 255 }) });
        return cv;
    }

    pub fn deinit(cv: *Canvas) void {
        cv.gpa.free(cv.pixels);
    }
};

// ----------------------------------------------------------------------
// Geometry

const Mat = [9]f32;
const ident: Mat = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };

fn mul(a: Mat, b: Mat) Mat {
    var r: Mat = undefined;
    for (0..3) |row| for (0..3) |col| {
        var s: f32 = 0;
        for (0..3) |k| s += a[row * 3 + k] * b[k * 3 + col];
        r[row * 3 + col] = s;
    };
    return r;
}

fn invert(m: Mat) ?Mat {
    const a = m[0];
    const b = m[1];
    const cc = m[2];
    const d = m[3];
    const e = m[4];
    const f = m[5];
    const g = m[6];
    const h = m[7];
    const i = m[8];
    const A = e * i - f * h;
    const B = -(d * i - f * g);
    const C = d * h - e * g;
    const det = a * A + b * B + cc * C;
    if (@abs(det) < 1e-12) return null;
    const inv_det = 1 / det;
    return .{
        A * inv_det, -(b * i - cc * h) * inv_det, (b * f - cc * e) * inv_det,
        B * inv_det, (a * i - cc * g) * inv_det,  -(a * f - cc * d) * inv_det,
        C * inv_det, -(a * h - b * g) * inv_det,  (a * e - b * d) * inv_det,
    };
}

fn apply(m: Mat, x: f32, y: f32) [2]f32 {
    const w = m[6] * x + m[7] * y + m[8];
    const ww = if (@abs(w) < 1e-9) 1e-9 else w;
    return .{ (m[0] * x + m[1] * y + m[2]) / ww, (m[3] * x + m[4] * y + m[5]) / ww };
}

/// An inverse transform that maps device x to local x and y to y (a scale
/// and a translation): apply() then gives an x that doesn't depend on the
/// device y and the reverse (the other terms are zeros), each growing or
/// shrinking with its coordinate, so a pixel's samples lie on a grid.
fn axisAligned(inv: Mat) bool {
    return inv[1] == 0 and inv[3] == 0 and inv[6] == 0 and inv[7] == 0;
}

/// The local coordinates of a pixel's samples under an axisAligned()
/// inverse: sample (i, j) is at (xs[i], ys[j]), equal to
/// apply(inv, fx + ss_offsets[i], fy + ss_offsets[j]).
fn sampleGrid(inv: Mat, fx: f32, fy: f32) [2][SS]f32 {
    var g: [2][SS]f32 = undefined;
    for (ss_offsets, 0..) |o, i| {
        const s = apply(inv, fx + o, fy + o);
        g[0][i] = s[0];
        g[1][i] = s[1];
    }
    return g;
}

/// The number of a device pixel's SS x SS samples inside `shape` (local)
/// under the inverse transform `inv` (`grid`: axisAligned(inv)).
fn transformedHits(shape: Shape, inv: Mat, grid: bool, fx: f32, fy: f32) u32 {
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

fn isTranslate(m: Mat) bool {
    return m[0] == 1 and m[1] == 0 and m[3] == 0 and m[4] == 1 and m[6] == 0 and m[7] == 0 and m[8] == 1;
}

pub const IRect = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,

    fn empty(r: IRect) bool {
        return r.x1 <= r.x0 or r.y1 <= r.y0;
    }

    fn intersect(a: IRect, b: IRect) IRect {
        return .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
    }

    fn unite(a: IRect, b: IRect) IRect {
        if (a.empty()) return b;
        if (b.empty()) return a;
        return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
    }

    fn outset(r: IRect, d: i32) IRect {
        return .{ .x0 = r.x0 - d, .y0 = r.y0 - d, .x1 = r.x1 + d, .y1 = r.y1 + d };
    }

    const none: IRect = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
};

fn clampI(x: f32) i32 {
    return @intFromFloat(std.math.clamp(x, -1e8, 1e8));
}

/// Device-space pixel bounds of a local rect under `m`.
fn deviceBounds(m: Mat, r: RectF) IRect {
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

fn rrectContains(r: RRect, x: f32, y: f32) bool {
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

const Shape = union(enum) {
    rect: RectF,
    rrect: RRect,
    /// Everything outside a rounded rect (within `bounds`).
    outside: struct { rr: RRect, bounds: RectF },
    ellipse: struct { cx: f32, cy: f32, rx: f32, ry: f32 },
    polygon: struct { pts: []const [2]f32, evenodd: bool = false },
    /// Area between two rounded rects (strokes).
    ring: struct { outer: RRect, inner: RRect },

    fn bounds(s: Shape) RectF {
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

    fn contains(s: Shape, x: f32, y: f32) bool {
        return switch (s) {
            .rect => |r| x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h,
            .rrect => |r| rrectContains(r, x, y),
            .outside => |o| !rrectContains(o.rr, x, y),
            .ellipse => |e| inEllipse(x, y, e.cx, e.cy, e.rx, e.ry),
            .polygon => |p| polygonContains(p.pts, p.evenodd, x, y),
            .ring => |r| rrectContains(r.outer, x, y) and !rrectContains(r.inner, x, y),
        };
    }

    /// The number of the SS x SS samples of the local pixel square at
    /// (x0, y0) that contains() holds for.
    fn hits(s: Shape, x0: f32, y0: f32) u32 {
        switch (s) {
            .rrect => |r| return rrectHits(r, x0, y0),
            .outside => |o| return SS * SS - rrectHits(o.rr, x0, y0),
            else => {},
        }
        var n: u32 = 0;
        for (ss_offsets) |oy| for (ss_offsets) |ox| {
            if (s.contains(x0 + ox, y0 + oy)) n += 1;
        };
        return n;
    }

    /// hits() for samples on a grid: sample (i, j) at (xs[i], ys[j]).
    fn gridHits(s: Shape, xs: [SS]f32, ys: [SS]f32) u32 {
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
                var n: u32 = undefined;
                if (rrectAll(rr, @min(xs[0], xs[SS - 1]), @max(xs[0], xs[SS - 1]), @min(ys[0], ys[SS - 1]), @max(ys[0], ys[SS - 1]))) |all| {
                    n = if (all) SS * SS else 0;
                } else {
                    n = 0;
                    for (ys) |y| for (xs) |x| {
                        if (rrectContains(rr, x, y)) n += 1;
                    };
                }
                return if (s == .rrect) n else SS * SS - n;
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
    fn classify(s: Shape, x0: f32, y0: f32, x1: f32, y1: f32) ?f32 {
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

fn classifyRRect(r: RRect, x0: f32, y0: f32, x1: f32, y1: f32) ?f32 {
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
fn axisGradient(g: *const dl.Gradient) Axis {
    if (g.kind != .linear) return .none;
    if (g.x1 == g.x0) return .vertical;
    if (g.y1 == g.y0) return .horizontal;
    return .none;
}

/// Colors of the columns of a horizontal gradient (index x - x0).
const AxisCache = struct {
    x0: i32,
    cols: [2048]?Color = undefined,
    known: [2048]bool = [_]bool{false} ** 2048,
};

/// The inside run of a row of a vertical or horizontal linear gradient
/// fill: colors are computed once per row (vertical) or column
/// (horizontal) instead of per pixel; tile bounds are still checked per
/// pixel exactly as tileCoord() does.
fn gradientSpan(t: *Target, py: i32, span: [2]i32, m: Mat, clip_mask: ?*const Mask, src: Source, payload: @FieldType(Source, "gradient"), cache: *BlendCache, axis_cache: *AxisCache) void {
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
fn simdGradient(g: *const dl.Gradient) bool {
    return !g.repeating and (g.kind == .linear or g.kind == .radial);
}

const lanes = 8;
const VF = @Vector(lanes, f32);
const VI = @Vector(lanes, i32);

/// The inside run of a row of a linear or radial gradient fill, with the
/// LUT index computed for 8 pixels at once using exactly sampleSource()'s
/// operations per lane. Chunks that need tile wrapping (or a partial chunk
/// at the end) go through sampleSource().
fn gradientSpanSimd(t: *Target, py: i32, span: [2]i32, m: Mat, clip_mask: ?*const Mask, src: Source, payload: @FieldType(Source, "gradient"), cache: *BlendCache) void {
    const tl = payload.tiling;
    const gr = payload.g;
    const ly = @as(f32, @floatFromInt(py)) - m[5] + 0.5;
    var vv = ly - tl.tile.y;
    if (tl.repeat_y and tl.step_y > 0 and !(vv >= 0 and vv < tl.step_y)) vv = @mod(vv, tl.step_y);
    if (vv < 0 or vv >= tl.tile.h) return;
    const lo = payload.lo;
    const hi = payload.hi;
    const last: i32 = lut_size - 1;
    var x = span[0];
    while (x < span[1]) {
        const n: i32 = @min(lanes, span[1] - x);
        var idx: [lanes]i32 = undefined;
        var ok: [lanes]bool = undefined;
        var vector_ok = n == lanes;
        if (vector_ok) {
            var xs: VI = undefined;
            inline for (0..lanes) |k| xs[k] = x + @as(i32, k);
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
                    else => unreachable,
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
        while (k < n) : (k += 1) {
            const px = x + k;
            var cov: f32 = 1;
            if (clip_mask) |cm| {
                const cc = cm.at(px, py);
                if (cc == 0) continue;
                cov = @as(f32, @floatFromInt(cc)) / 255;
            }
            const col: Color = if (vector_ok) blk: {
                if (!ok[@intCast(k)]) continue;
                break :blk payload.lut[@intCast(idx[@intCast(k)])];
            } else (sampleSource(src, @as(f32, @floatFromInt(px)) - m[2] + 0.5, ly, ident, true) orelse continue);
            if (col.a == 0) continue;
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
fn insideSpan(shape: Shape, m: Mat, py: i32, x0: i32, x1: i32) [2]i32 {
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
fn rowLimits(shape: Shape, m: Mat, py: i32, x0: i32, x1: i32, comptime full_only: bool) [2]i32 {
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

extern "ntdll" fn RtlFillMemory(dest: *anyopaque, len: usize, fill: u8) callconv(.winapi) void;

// compiler-rt's memset (weak; what @memset compiles to) stores one byte at
// a time. Executables using the harness get ntdll's vectorized fill.
comptime {
    if (@import("builtin").os.tag == .windows) @export(&fastMemset, .{ .name = "memset", .linkage = .strong });
}

fn fastMemset(dest: ?[*]u8, byte: u8, len: usize) callconv(.c) ?[*]u8 {
    if (len != 0) RtlFillMemory(dest.?, len, byte);
    return dest;
}

/// Fills bytes. compiler-rt's memset (what @memset compiles to here)
/// stores one byte at a time; ntdll's is vectorized.
fn fillBytes(dst: []u8, val: u8) void {
    if (dst.len == 0) return;
    if (@import("builtin").os.tag == .windows) RtlFillMemory(dst.ptr, dst.len, val) else @memset(dst, val);
}

/// Fills a run of RGBA pixels with one value.
fn fillWords(dst: []align(1) u32, val: u32) void {
    const b: [4]u8 = @bitCast(val);
    if (b[0] == b[1] and b[1] == b[2] and b[2] == b[3]) return fillBytes(std.mem.sliceAsBytes(dst), b[0]);
    const V = @Vector(16, u32);
    const vv: V = @splat(val);
    var i: usize = 0;
    while (i + 16 <= dst.len) : (i += 16) dst[i..][0..16].* = vv;
    while (i < dst.len) : (i += 1) dst[i] = val;
}

/// Pixel loops smaller than this run on one thread.
const parallel_min_pixels = 1 << 15;

/// Where parallel loops may run.
const Par = struct {
    io: ?std.Io = null,
    threads: usize = 1,

    /// Runs `job.run(lo, hi)` over sub-ranges of [0, n) (`cost` pixels of
    /// work per item), in parallel when worthwhile. Items must be
    /// independent.
    /// Runs `job.run(i, i + 1)` for each i in [0, n), threads taking the
    /// next item from a shared counter (items of uneven cost).
    fn each(p: Par, n: usize, job: anytype) void {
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
        g.await(io) catch {};
    }

    /// each(), calling `job.run(i, scratch)`: `scratch` is the calling
    /// thread's BlockCache over `gpa`, for memory an item frees again.
    fn eachCached(p: Par, n: usize, gpa: std.mem.Allocator, job: anytype) void {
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
        g.await(io) catch {};
    }

    fn range(p: Par, n: usize, cost: usize, job: anytype) void {
        const io = p.io orelse return job.run(0, n);
        const k = @min(@min(p.threads, n), n * cost / parallel_min_pixels);
        if (k <= 1) return job.run(0, n);
        var g: std.Io.Group = .init;
        var i: usize = 1;
        while (i < k) : (i += 1) g.async(io, @TypeOf(job.*).run, .{ job, n * i / k, n * (i + 1) / k });
        job.run(0, n / k);
        g.await(io) catch {};
    }
};

/// Band `k` of `n` horizontal bands of `area`.
fn bandOf(area: IRect, k: usize, n: usize) IRect {
    const rows: usize = @intCast(area.y1 - area.y0);
    const y0: i32 = area.y0 + @as(i32, @intCast(rows * k / n));
    const y1: i32 = area.y0 + @as(i32, @intCast(rows * (k + 1) / n));
    return .{ .x0 = area.x0, .y0 = y0, .x1 = area.x1, .y1 = y1 };
}

const SS = 4;
const ss_offsets: [SS]f32 = .{ 0.125, 0.375, 0.625, 0.875 };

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
fn rrectAll(r: RRect, xl: f32, xh: f32, yl: f32, yh: f32) ?bool {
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

/// The number of the SS x SS samples of the pixel square at local (x0, y0)
/// that rrectContains() holds for.
fn rrectHits(r: RRect, x0: f32, y0: f32) u32 {
    if (rrectAll(r, x0 + ss_offsets[0], x0 + ss_offsets[SS - 1], y0 + ss_offsets[0], y0 + ss_offsets[SS - 1])) |all| return if (all) SS * SS else 0;
    var hits: u32 = 0;
    for (ss_offsets) |oy| for (ss_offsets) |ox| {
        if (rrectContains(r, x0 + ox, y0 + oy)) hits += 1;
    };
    return hits;
}

// ----------------------------------------------------------------------
// Targets, clips and layers

/// Premultiplied RGBA8 surface.
const Target = struct {
    w: u32,
    h: u32,
    px: []u8,
    /// Device position of the first pixel (layers cover only the part of
    /// the canvas their content can reach).
    ox: i32 = 0,
    oy: i32 = 0,
    /// Union of the pixels drawn (layers only).
    dirty: IRect = IRect.none,
    owned: bool = false,

    fn rect(t: *const Target) IRect {
        return .{ .x0 = t.ox, .y0 = t.oy, .x1 = t.ox + @as(i32, @intCast(t.w)), .y1 = t.oy + @as(i32, @intCast(t.h)) };
    }

    /// Byte offset of device pixel (x, y) (which must be inside rect()).
    fn idx(t: *const Target, x: i32, y: i32) usize {
        return (@as(usize, @intCast(y - t.oy)) * t.w + @as(usize, @intCast(x - t.ox))) * 4;
    }
};

const Mask = struct {
    bounds: IRect,
    data: []u8,
    /// A clip whose coverage is 255 at every pixel of `bounds` (a rect on
    /// pixel boundaries): it has no data, and drawing is restricted to
    /// the bounds alone (Renderer.clip() is null, clipBounds() the bounds).
    solid: bool = false,

    fn at(m: *const Mask, x: i32, y: i32) u8 {
        if (x < m.bounds.x0 or y < m.bounds.y0 or x >= m.bounds.x1 or y >= m.bounds.y1) return 0;
        const w: usize = @intCast(m.bounds.x1 - m.bounds.x0);
        return m.data[@as(usize, @intCast(y - m.bounds.y0)) * w + @as(usize, @intCast(x - m.bounds.x0))];
    }
};

const Layer = struct {
    target: Target,
    opacity: f32,
    blend: v.BlendMode,
    filters: []const dl.FilterOp,
    /// Clip stack depth when the layer was pushed (clips below apply at
    /// composite time, not while drawing into the layer).
    clip_base: usize,
    masks: []const dl.MaskLayer = &.{},
    text_mask: []const dl.Command = &.{},
    /// Transform when the layer was pushed (mask geometry is local).
    matrix: Mat = ident,
};

const GlyphKey = struct { face: usize, glyph: c_int, size_bits: u32, sub: u8 };

const GlyphBitmap = struct {
    w: i32,
    h: i32,
    xoff: i32,
    yoff: i32,
    data: []u8,
};

/// Per-pixel color source for fills.
const Source = union(enum) {
    solid: Color,
    gradient: struct { g: *const dl.Gradient, tiling: dl.Tiling, lut: *const [lut_size]Color, lo: f32, hi: f32 },
    image: struct { img: Image, dest: RectF, tiling: ?dl.Tiling, pixelated: bool },
    /// Colors already sampled for each pixel of `area` (row-major).
    cached: struct { cols: []const Color, area: IRect },
};

/// Sampled colors of a non-tiled image draw, reused by later draws of the
/// same image whose sample coordinates are bitwise the same.
const ImageCacheEntry = struct {
    pixels: [*]const u8,
    img_w: u32,
    img_h: u32,
    dw: u32,
    dh: u32,
    pixelated: bool,
    us: []f32,
    vs: []f32,
    cols: []Color,
};

const image_cache_limit = 256 << 20;

const LutCacheEntry = struct {
    stops: []dl.GradientStop,
    space: @FieldType(dl.Gradient, "space"),
    hue: @FieldType(dl.Gradient, "hue"),
    lo: f32,
    hi: f32,
    lut: *[lut_size]Color,
};

const lut_size = 1024;

pub const Renderer = struct {
    gpa: std.mem.Allocator,
    fonts: *fonts_mod.Fonts,
    images: *Images,
    glyphs: std.AutoHashMapUnmanaged(GlyphKey, GlyphBitmap) = .empty,
    /// Skip text, text decorations and list markers (for pixel comparison
    /// against screenshots with text hidden).
    hide_text: bool = false,

    // Per-render state.
    base: Target = undefined,
    layers: std.ArrayList(Layer) = .empty,
    clips: std.ArrayList(?Mask) = .empty,
    transforms: std.ArrayList(Mat) = .empty,
    /// Device bounds of each layer of the display list (in push order) and
    /// the next one to use.
    layer_bounds: []IRect = &.{},
    next_layer: usize = 0,
    /// Print the share of time per command kind after rendering.
    profile: bool = false,
    image_cache: std.ArrayList(ImageCacheEntry) = .empty,
    /// Band-parallel rendering: set on the band renderers (commands use the
    /// plan's prepared resources and shared caches are only read).
    plan: ?*const BandPlan = null,
    /// LUTs a band renderer had to build itself (freed with the band).
    band_luts: std.ArrayList(*[lut_size]Color) = .empty,
    /// Outer shadows prepared before drawing (by command index).
    prepared: []PreparedShadow = &.{},
    next_prepared: usize = 0,
    cmd_index: usize = 0,
    lut_cache: std.ArrayList(LutCacheEntry) = .empty,
    image_cache_bytes: usize = 0,
    /// pow(a / 255, 0.8) for each glyph coverage byte (gamma boost).
    gamma: [256]f32 = undefined,
    gamma_ready: bool = false,
    /// Large pixel loops run on this I/O implementation's thread pool
    /// (null: everything on the calling thread).
    io: ?std.Io = null,
    /// Band rendering: prepare (and draw) only what reaches these rows
    /// (and, narrower than the canvas, columns: see renderBand)...
    region: ?IRect = null,
    /// ... and the background they are drawn on.
    region_bg: [4]u8 = .{ 0, 0, 0, 0 },
    /// Keep the damage bounds of the last list drawn (see renderDamage()).
    retain_bounds: bool = false,
    bounds: []?IRect = &.{},
    threads: usize = 1,

    pub fn deinit(r: *Renderer) void {
        r.gpa.free(r.bounds);
        for (r.image_cache.items) |e| {
            r.gpa.free(e.us);
            r.gpa.free(e.vs);
            r.gpa.free(e.cols);
        }
        r.image_cache.deinit(r.gpa);
        for (r.lut_cache.items) |e| {
            r.gpa.free(e.stops);
            r.gpa.destroy(e.lut);
        }
        r.lut_cache.deinit(r.gpa);
        var it = r.glyphs.valueIterator();
        while (it.next()) |g| r.gpa.free(g.data);
        r.glyphs.deinit(r.gpa);
        r.layers.deinit(r.gpa);
        r.clips.deinit(r.gpa);
        r.transforms.deinit(r.gpa);
    }

    fn target(r: *Renderer) *Target {
        if (r.layers.items.len > 0) return &r.layers.items[r.layers.items.len - 1].target;
        return &r.base;
    }

    fn matrix(r: *Renderer) Mat {
        return r.transforms.items[r.transforms.items.len - 1];
    }

    fn clipBase(r: *Renderer) usize {
        if (r.layers.items.len > 0) return r.layers.items[r.layers.items.len - 1].clip_base;
        return 0;
    }

    /// The active clip (null: unclipped).
    fn topClip(r: *Renderer) ?*const Mask {
        if (r.clips.items.len <= r.clipBase()) return null;
        if (r.clips.items[r.clips.items.len - 1]) |*m| return m;
        return null;
    }

    /// The active clip's coverage mask (null: coverage 1 everywhere inside
    /// clipBounds(), which every drawing loop is restricted to).
    fn clip(r: *Renderer) ?*const Mask {
        const m = r.topClip() orelse return null;
        return if (m.solid) null else m;
    }

    fn clipBounds(r: *Renderer) IRect {
        const t = r.target();
        const full = t.rect();
        if (r.topClip()) |m| return m.bounds.intersect(full);
        return full;
    }

    fn setup(r: *Renderer, cv: *Canvas, list: dl.DisplayList) !void {
        r.base = .{ .w = cv.width, .h = cv.height, .px = cv.pixels };
        r.layers.clearRetainingCapacity();
        r.clips.clearRetainingCapacity();
        r.transforms.clearRetainingCapacity();
        try r.transforms.append(r.gpa, .{ 1, 0, 0, 0, 1, -@as(f32, @floatFromInt(cv.origin_y)), 0, 0, 1 });
        if (r.io != null and r.threads <= 1) r.threads = std.Thread.getCpuCount() catch 1;
        if (!r.gamma_ready) {
            for (&r.gamma, 0..) |*e, a| e.* = std.math.pow(f32, @as(f32, @floatFromInt(a)) / 255.0, 0.8);
            r.gamma_ready = true;
        }
        r.layer_bounds = try r.layerBounds(list.commands, r.matrix(), r.base.rect());
        r.next_layer = 0;
    }

    fn teardown(r: *Renderer) void {
        for (r.clips.items) |m| if (m) |mm| r.gpa.free(mm.data);
        r.clips.clearRetainingCapacity();
        for (r.layers.items) |l| r.gpa.free(l.target.px);
        r.layers.clearRetainingCapacity();
        r.gpa.free(r.layer_bounds);
        r.layer_bounds = &.{};
        for (r.prepared) |*p| if (p.cols) |*cm| cm.deinit(r.gpa);
        r.gpa.free(r.prepared);
        r.prepared = &.{};
    }

    /// Draws `list` over `cv`, which shows the list it was updated from
    /// (paint.update() reporting `damage`), with `old_bounds` the damage
    /// bounds of that list (`bounds` of the renderer that drew it with
    /// retain_bounds): only the rows the changed commands reach (before or
    /// after) are cleared to `bg` and drawn again, which gives the pixels
    /// a full render gives. False (nothing done) when that isn't known to
    /// hold: render in full.
    pub fn renderDamage(r: *Renderer, cv: *Canvas, list: dl.DisplayList, old_bounds: []const ?IRect, damage: []const dl.Damage, bg: Color) !bool {
        if (r.io == null or r.profile) return false;
        if (damage.len == 0) {
            // Unchanged.
            if (r.retain_bounds) {
                if (old_bounds.len != list.commands.len) return false;
                r.gpa.free(r.bounds);
                r.bounds = try r.gpa.dupe(?IRect, old_bounds);
            }
            return true;
        }
        // Colors only (same commands at the same places): the old bounds
        // stay right, and nothing needs drawing outside the canvas.
        const same_geometry = for (damage) |d| {
            if (!d.same_geometry or d.old_start != d.new_start) break false;
        } else old_bounds.len == list.commands.len;
        var geo_region: ?IRect = null;
        if (same_geometry) {
            var region = IRect.none;
            var known = true;
            for (damage) |d| for (old_bounds[d.old_start..d.old_end]) |b| {
                if (b) |bb| region = region.unite(bb) else known = false;
            };
            const visible = region.intersect(.{ .x0 = 0, .y0 = 0, .x1 = @intCast(cv.width), .y1 = @intCast(cv.height) });
            if (known and visible.empty()) {
                if (r.retain_bounds) {
                    r.gpa.free(r.bounds);
                    r.bounds = try r.gpa.dupe(?IRect, old_bounds);
                }
                return true;
            }
            if (known) geo_region = region;
        }
        try r.setup(cv, list);
        defer r.teardown();
        // The damage bounds of the new list (nothing prepared).
        var plan1: BandPlan = .{ .base = r.matrix() };
        defer plan1.deinit(r.gpa);
        var region = IRect.none;
        if (geo_region) |gr| region = gr else {
            r.region = IRect.none;
            const ok = try r.planBands(&plan1, list.commands);
            r.region = null;
            if (!ok) return false;
            for (damage) |d| {
                if (d.old_end > old_bounds.len or d.new_end > plan1.damage.len) return false;
                for (old_bounds[d.old_start..d.old_end]) |b| region = region.unite(b orelse return false);
                for (plan1.damage[d.new_start..d.new_end]) |b| region = region.unite(b orelse return false);
            }
        }
        const rows: IRect = .{ .x0 = @max(0, region.x0), .x1 = @min(@as(i32, @intCast(cv.width)), region.x1), .y0 = @max(0, region.y0), .y1 = @min(@as(i32, @intCast(cv.height)), region.y1) };
        if (!region.empty() and rows.y0 < rows.y1 and rows.x0 < rows.x1) {
            // The area drawn again from the background (rows of the canvas
            // here; a narrower area band by band, see renderBand).
            r.region_bg = .{ bg.r, bg.g, bg.b, 255 };
            if (rows.x0 == 0 and rows.x1 == cv.width) {
                const stride = @as(usize, cv.width) * 4;
                fillWords(std.mem.bytesAsSlice(u32, cv.pixels[@as(usize, @intCast(rows.y0)) * stride .. @as(usize, @intCast(rows.y1)) * stride]), @bitCast(r.region_bg));
            }
            r.region = rows;
            defer r.region = null;
            if (!try r.renderBands(list.commands)) return error.Unexpected;
        } else if (r.retain_bounds) {
            r.gpa.free(r.bounds);
            r.bounds = try r.gpa.dupe(?IRect, if (geo_region != null) old_bounds else plan1.damage);
        }
        return true;
    }

    /// Draws the part of `list` inside `rect` (canvas pixels) over `cv`,
    /// after clearing it to `bg`: what a full render gives there.
    pub fn renderRect(r: *Renderer, cv: *Canvas, list: dl.DisplayList, rect: IRect, bg: Color) !void {
        const rows: IRect = .{ .x0 = @max(0, rect.x0), .x1 = @min(@as(i32, @intCast(cv.width)), rect.x1), .y0 = @max(0, rect.y0), .y1 = @min(@as(i32, @intCast(cv.height)), rect.y1) };
        if (rows.empty() or rows.y0 >= rows.y1 or rows.x0 >= rows.x1) return;
        if (r.io == null) return error.NeedsThreads;
        try r.setup(cv, list);
        defer r.teardown();
        r.region_bg = .{ bg.r, bg.g, bg.b, 255 };
        if (rows.x0 == 0 and rows.x1 == cv.width) {
            const stride = @as(usize, cv.width) * 4;
            fillWords(std.mem.bytesAsSlice(u32, cv.pixels[@as(usize, @intCast(rows.y0)) * stride .. @as(usize, @intCast(rows.y1)) * stride]), @bitCast(r.region_bg));
        }
        r.region = rows;
        defer r.region = null;
        if (try r.renderBands(list.commands)) return;
        // (Lists band rendering can't do, e.g. backdrop filters: rendered in
        // full, the rect copied.)
        r.region = null;
        var full = try Canvas.initIo(r.gpa, cv.width, cv.height, bg, r.io);
        defer full.deinit();
        full.origin_y = cv.origin_y;
        r.teardown();
        try r.render(&full, list);
        try r.setup(cv, list);
        const stride = @as(usize, cv.width) * 4;
        var y: usize = @intCast(rows.y0);
        while (y < rows.y1) : (y += 1) {
            const a = y * stride + @as(usize, @intCast(rows.x0)) * 4;
            const b = y * stride + @as(usize, @intCast(rows.x1)) * 4;
            @memcpy(cv.pixels[a..b], full.pixels[a..b]);
        }
    }

    /// renderRect() for the areas `rects` (a frame's damage), merged first:
    /// rects whose rows overlap make a row, and within a row those less than
    /// 64 px apart become one rect of the row's height. Each renderRect()
    /// goes through the whole list, so hundreds of small rects (as many
    /// animated boxes) cost far more than the few rows they lie in.
    pub fn renderRects(r: *Renderer, cv: *Canvas, list: dl.DisplayList, rects: []const IRect, bg: Color) !void {
        if (rects.len <= 2) {
            for (rects) |x| try r.renderRect(cv, list, x, bg);
            return;
        }
        const sorted = try r.gpa.dupe(IRect, rects);
        defer r.gpa.free(sorted);
        const Lt = struct {
            fn y(_: void, a: IRect, b: IRect) bool {
                return a.y0 < b.y0;
            }
            fn x(_: void, a: IRect, b: IRect) bool {
                return a.x0 < b.x0;
            }
        };
        std.mem.sort(IRect, sorted, {}, Lt.y);
        const gap = 64;
        var i: usize = 0;
        while (i < sorted.len) {
            const y0 = sorted[i].y0;
            var y1 = sorted[i].y1;
            var j = i + 1;
            while (j < sorted.len and sorted[j].y0 < y1) : (j += 1) y1 = @max(y1, sorted[j].y1);
            const row = sorted[i..j];
            std.mem.sort(IRect, row, {}, Lt.x);
            var x0 = row[0].x0;
            var x1 = row[0].x1;
            for (row[1..]) |b| {
                if (b.x0 <= x1 + gap) {
                    x1 = @max(x1, b.x1);
                    continue;
                }
                try r.renderRect(cv, list, .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 }, bg);
                x0 = b.x0;
                x1 = b.x1;
            }
            try r.renderRect(cv, list, .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 }, bg);
            i = j;
        }
    }

    pub fn render(r: *Renderer, cv: *Canvas, list: dl.DisplayList) !void {
        try r.setup(cv, list);
        defer {
            for (r.clips.items) |m| if (m) |mm| r.gpa.free(mm.data);
            r.clips.clearRetainingCapacity();
            for (r.layers.items) |l| r.gpa.free(l.target.px);
            r.layers.clearRetainingCapacity();
            r.gpa.free(r.layer_bounds);
            r.layer_bounds = &.{};
            for (r.prepared) |*p| if (p.cols) |*cm| cm.deinit(r.gpa);
            r.gpa.free(r.prepared);
            r.prepared = &.{};
        }
        if (r.io != null and !r.profile) {
            if (try r.renderBands(list.commands)) return;
        }
        if (!r.hide_text and r.io != null) try r.prerasterGlyphs(list.commands, r.matrix());
        if (r.io != null) try r.prepareShadows(list.commands, r.matrix());
        if (!r.profile) {
            for (list.commands, 0..) |cmd, ci| {
                r.cmd_index = ci;
                try r.exec(cmd);
            }
            return;
        }
        // Profiling: time per command kind (CPU cycles).
        var acc = [_]u64{0} ** 32;
        var cnt = [_]u64{0} ** 32;
        for (list.commands, 0..) |cmd, ci| {
            r.cmd_index = ci;
            const t0 = rdtsc();
            try r.exec(cmd);
            const k = @intFromEnum(std.meta.activeTag(cmd));
            acc[k] += rdtsc() - t0;
            cnt[k] += 1;
        }
        var total: u64 = 0;
        for (acc) |a| total += a;
        inline for (std.meta.fields(dl.Command), 0..) |fld, k| if (cnt[k] > 0) std.debug.print("  {s:<14} n={d:<7} {d:>5.1}%\n", .{ fld.name, cnt[k], @as(f64, @floatFromInt(acc[k])) * 100 / @as(f64, @floatFromInt(@max(total, 1))) });
    }

    /// The device area each layer's content can reach (drawn content plus
    /// the spread of its filters, within the canvas), so layers are
    /// allocated at that size instead of the whole canvas. Conservative:
    /// command bounds are generous (glyphs, shadows, controls).
    fn layerBounds(r: *Renderer, cmds: []const dl.Command, base: Mat, canvas: IRect) ![]IRect {
        var n: usize = 0;
        for (cmds) |cmd| if (cmd == .push_layer) {
            n += 1;
        };
        const out = try r.gpa.alloc(IRect, n);
        errdefer r.gpa.free(out);
        var mats: std.ArrayList(Mat) = .empty;
        defer mats.deinit(r.gpa);
        try mats.append(r.gpa, base);
        const Open = struct { index: usize, acc: IRect, filters: []const dl.FilterOp };
        var open: std.ArrayList(Open) = .empty;
        defer open.deinit(r.gpa);
        var next: usize = 0;
        for (cmds) |cmd| {
            const m = mats.items[mats.items.len - 1];
            const local: ?RectF = switch (cmd) {
                .rect => |x| x.rect,
                .border => |x| x.rect,
                .shadow => |x| outsetRect(x.shape.rect, @abs(x.spread) + @abs(x.dx) + @abs(x.dy) + x.blur * 2 + 4),
                .text => |x| blk: {
                    var width: f32 = 0;
                    for (x.advances) |a| width += @abs(a);
                    const s = @max(x.size, 1);
                    break :blk outsetRect(.{ .x = x.x, .y = x.baseline - 3 * s, .w = width, .h = 5 * s }, 2 * s + x.blur * 2 + 4);
                },
                .line => |x| blk: {
                    const th = @max(x.thickness, 1);
                    break :blk RectF{ .x = x.x0 - 2 * th - 2, .y = x.y - 6 * th - 2, .w = x.x1 - x.x0 + 4 * th + 4, .h = 12 * th + 4 };
                },
                .image => |x| if (x.tiling) |t| t.area else x.rect,
                .gradient => |x| x.tiling.area,
                .video => |x| x.rect,
                .border_image => |x| x.area,
                .marker => |x| x.rect,
                .control => |x| outsetRect(x.rect, 16),
                .push_transform => |pm| {
                    try mats.append(r.gpa, mul(m, pm.m));
                    continue;
                },
                .pop_transform => {
                    if (mats.items.len > 1) _ = mats.pop();
                    continue;
                },
                .push_layer => |x| {
                    var acc = IRect.none;
                    if (x.backdrop.len > 0) if (x.backdrop_shape) |s| {
                        acc = deviceBounds(m, s.rect).outset(2);
                    };
                    try open.append(r.gpa, .{ .index = next, .acc = acc, .filters = x.filters });
                    next += 1;
                    continue;
                },
                .pop_layer => {
                    const o = open.pop() orelse continue;
                    const b = filterExtent(o.acc, o.filters, canvas).intersect(canvas);
                    out[o.index] = b;
                    if (open.items.len > 0) {
                        const top = &open.items[open.items.len - 1];
                        top.acc = top.acc.unite(b);
                    }
                    continue;
                },
                .push_clip, .pop_clip => null,
            };
            if (open.items.len == 0) continue;
            const lb = local orelse continue;
            const top = &open.items[open.items.len - 1];
            top.acc = top.acc.unite(deviceBounds(m, lb).outset(2).intersect(canvas.outset(64)));
        }
        // Unbalanced pushes: whatever was accumulated.
        while (open.pop()) |o| out[o.index] = filterExtent(o.acc, o.filters, canvas).intersect(canvas);
        return out;
    }

    fn exec(r: *Renderer, cmd: dl.Command) !void {
        switch (cmd) {
            .rect => |x| {
                const rr: RRect = .{ .rect = snap(x.rect), .radii = x.radii };
                try r.fill(if (rr.isRect()) .{ .rect = rr.rect } else .{ .rrect = rr }, .{ .solid = x.color });
            },
            .border => |x| try r.drawBorder(.{ .rect = snap(x.rect), .radii = x.radii }, x.sides),
            .shadow => |x| {
                if (r.plan) |p| return r.drawPreparedShadow(p, x);
                var sh = x;
                sh.shape.rect = snap(x.shape.rect);
                try r.drawShadow(sh);
            },
            .text => |x| if (!r.hide_text) {
                if (r.plan) |p| return r.drawPlannedText(p, x);
                try r.drawText(x);
            },
            .line => |x| if (!r.hide_text or x.ua_marker) try r.drawLine(x),
            .image => |x| {
                const img = r.images.get(x.url) orelse return;
                if (img.pixels == null) return;
                if (x.tiling) |t| {
                    try r.fill(.{ .rect = t.area }, .{ .image = .{ .img = img, .dest = t.tile, .tiling = t, .pixelated = x.pixelated } });
                } else {
                    const d = snap(x.rect);
                    if (r.plan) |p| {
                        if (p.images.get(@intCast(r.cmd_index))) |cc| return r.fill(.{ .rect = d }, .{ .cached = cc });
                        return r.fill(.{ .rect = d }, .{ .image = .{ .img = img, .dest = d, .tiling = null, .pixelated = x.pixelated } });
                    }
                    if (try r.imageColors(img, d, x.pixelated)) |cc| {
                        try r.fill(.{ .rect = d }, .{ .cached = cc });
                    } else try r.fill(.{ .rect = d }, .{ .image = .{ .img = img, .dest = d, .tiling = null, .pixelated = x.pixelated } });
                }
            },
            .gradient => |x| {
                const stops = x.gradient.stops;
                if (stops.len == 0) return;
                var lo = stops[0].offset;
                var hi = stops[stops.len - 1].offset;
                if (!x.gradient.repeating) {
                    lo = @min(lo, 0);
                    hi = @max(hi, 1);
                }
                if (hi - lo < 1e-6) hi = lo + 1e-6;
                const lut = try r.gradientLut(x.gradient, lo, hi);
                try r.fill(.{ .rect = x.tiling.area }, .{ .gradient = .{ .g = x.gradient, .tiling = x.tiling, .lut = lut, .lo = lo, .hi = hi } });
            },
            .video => |x| try r.fill(.{ .rect = snap(x.rect) }, .{ .solid = Color.black }),
            .border_image => |x| try r.drawBorderImage(x),
            .marker => |x| if (!r.hide_text) try r.drawMarker(x.rect, x.kind, x.color),
            .control => |x| {
                var ctl = x;
                ctl.rect = snap(x.rect);
                try r.drawControl(ctl);
            },
            .push_clip => |shape| try r.pushClip(shape),
            .pop_clip => {
                if (r.clips.pop()) |m| if (m) |mm| r.gpa.free(mm.data);
            },
            .push_transform => |t| try r.transforms.append(r.gpa, mul(r.matrix(), t.m)),
            .pop_transform => {
                if (r.transforms.items.len > 1) _ = r.transforms.pop();
            },
            .push_layer => |x| try r.pushLayer(x),
            .pop_layer => try r.popLayer(),
        }
    }

    // ------------------------------------------------------------------
    // Filling

    /// The color table of a gradient over [lo, hi]; equal gradients (same
    /// stops, interpolation and range) share one, built once.
    fn gradientLut(r: *Renderer, g: *const dl.Gradient, lo: f32, hi: f32) !*const [lut_size]Color {
        for (r.lut_cache.items) |e| {
            if (e.space != g.space or e.hue != g.hue or e.lo != lo or e.hi != hi or e.stops.len != g.stops.len) continue;
            const same = for (e.stops, g.stops) |a, b| {
                if (!std.meta.eql(a, b)) break false;
            } else true;
            if (same) return e.lut;
        }
        const lut = try r.gpa.create([lut_size]Color);
        errdefer r.gpa.destroy(lut);
        if (r.plan != null) {
            // Band renderers only read the shared cache.
            for (lut, 0..) |*e, i| e.* = g.colorAt(lo + (hi - lo) * (@as(f32, @floatFromInt(i)) + 0.5) / lut_size);
            try r.band_luts.append(r.gpa, lut);
            return lut;
        }
        const Job = struct {
            g: *const dl.Gradient,
            lut: *[lut_size]Color,
            lo: f32,
            hi: f32,
            fn run(j: *const @This(), a: usize, b: usize) void {
                for (a..b) |i| j.lut[i] = j.g.colorAt(j.lo + (j.hi - j.lo) * (@as(f32, @floatFromInt(i)) + 0.5) / lut_size);
            }
        };
        r.par().range(lut_size, 512, &Job{ .g = g, .lut = lut, .lo = lo, .hi = hi });
        const stops = try r.gpa.dupe(dl.GradientStop, g.stops);
        errdefer r.gpa.free(stops);
        try r.lut_cache.append(r.gpa, .{ .stops = stops, .space = g.space, .hue = g.hue, .lo = lo, .hi = hi, .lut = lut });
        return lut;
    }

    /// gradientLut() while planning bands: a table missing from the cache is
    /// added to it unfilled, for fillLuts() to fill with the others.
    fn planLut(r: *Renderer, plan: *BandPlan, g: *const dl.Gradient, lo: f32, hi: f32) !void {
        for (r.lut_cache.items) |e| {
            if (e.space != g.space or e.hue != g.hue or e.lo != lo or e.hi != hi or e.stops.len != g.stops.len) continue;
            const same = for (e.stops, g.stops) |a, b| {
                if (!std.meta.eql(a, b)) break false;
            } else true;
            if (same) return;
        }
        try plan.luts.ensureUnusedCapacity(r.gpa, 1);
        try r.lut_cache.ensureUnusedCapacity(r.gpa, 1);
        const lut = try r.gpa.create([lut_size]Color);
        errdefer r.gpa.destroy(lut);
        const stops = try r.gpa.dupe(dl.GradientStop, g.stops);
        r.lut_cache.appendAssumeCapacity(.{ .stops = stops, .space = g.space, .hue = g.hue, .lo = lo, .hi = hi, .lut = lut });
        plan.luts.appendAssumeCapacity(.{ .g = g, .lut = lut, .lo = lo, .hi = hi });
    }

    /// Fills the tables planLut() added, in parallel.
    fn fillLuts(r: *Renderer, plan: *BandPlan) void {
        if (plan.luts.items.len == 0) return;
        const Job = struct {
            items: []const PendingLut,
            const chunk = 64;
            pub fn run(j: *const @This(), lo: usize, hi: usize) void {
                for (lo..hi) |i| {
                    const p = j.items[i / (lut_size / chunk)];
                    const first = i % (lut_size / chunk) * chunk;
                    for (first..first + chunk) |k| p.lut[k] = p.g.colorAt(p.lo + (p.hi - p.lo) * (@as(f32, @floatFromInt(k)) + 0.5) / lut_size);
                }
            }
        };
        r.par().each(plan.luts.items.len * (lut_size / Job.chunk), &Job{ .items = plan.luts.items });
        plan.luts.clearRetainingCapacity();
    }

    /// The colors of an unclipped, non-tiled image draw under a
    /// translation, sampled once per distinct set of sample coordinates
    /// (repeated icons). Null: draw it directly.
    fn imageColors(r: *Renderer, img: Image, d: RectF, pixelated: bool) !?@FieldType(Source, "cached") {
        const m = r.matrix();
        if (!isTranslate(m) or d.w <= 0 or d.h <= 0) return null;
        const full = deviceBounds(m, d);
        const area = full.intersect(r.clipBounds());
        if (area.empty() or !std.meta.eql(area, full)) return null;
        const w: usize = @intCast(area.x1 - area.x0);
        const h: usize = @intCast(area.y1 - area.y0);
        // Sample coordinates exactly as fill() and sampleSource() compute them.
        const us = try r.gpa.alloc(f32, w);
        var keep = false;
        defer if (!keep) r.gpa.free(us);
        const vs = try r.gpa.alloc(f32, h);
        defer if (!keep) r.gpa.free(vs);
        for (us, 0..) |*u, i| u.* = ((@as(f32, @floatFromInt(area.x0 + @as(i32, @intCast(i)))) - m[2]) + 0.5) - d.x;
        for (vs, 0..) |*v_, i| v_.* = ((@as(f32, @floatFromInt(area.y0 + @as(i32, @intCast(i)))) - m[5]) + 0.5) - d.y;
        const pix = img.pixels.?.ptr;
        for (r.image_cache.items) |e| {
            if (e.pixels != pix or e.img_w != img.width or e.img_h != img.height or e.dw != @as(u32, @bitCast(d.w)) or e.dh != @as(u32, @bitCast(d.h)) or e.pixelated != pixelated) continue;
            if (e.us.len != w or e.vs.len != h) continue;
            if (!std.mem.eql(u32, @ptrCast(e.us), @ptrCast(us)) or !std.mem.eql(u32, @ptrCast(e.vs), @ptrCast(vs))) continue;
            return .{ .cols = e.cols, .area = area };
        }
        if (r.image_cache_bytes + w * h * 4 > image_cache_limit) return null;
        const cols = try r.gpa.alloc(Color, w * h);
        errdefer r.gpa.free(cols);
        const Job = struct {
            img: Image,
            d: RectF,
            us: []const f32,
            vs: []const f32,
            cols: []Color,
            pixelated: bool,
            fn run(j: *const @This(), lo: usize, hi: usize) void {
                const iw: f32 = @floatFromInt(j.img.width);
                const ih: f32 = @floatFromInt(j.img.height);
                for (lo..hi) |y| for (j.us, 0..) |u, x| {
                    const sx = u / j.d.w * iw;
                    const sy = j.vs[y] / j.d.h * ih;
                    j.cols[y * j.us.len + x] = sampleImage(j.img, sx, sy, iw / j.d.w, ih / j.d.h, j.pixelated);
                };
            }
        };
        r.par().range(h, w * 4, &Job{ .img = img, .d = d, .us = us, .vs = vs, .cols = cols, .pixelated = pixelated });
        try r.image_cache.append(r.gpa, .{ .pixels = pix, .img_w = img.width, .img_h = img.height, .dw = @bitCast(d.w), .dh = @bitCast(d.h), .pixelated = pixelated, .us = us, .vs = vs, .cols = cols });
        keep = true;
        r.image_cache_bytes += w * h * 4;
        return .{ .cols = cols, .area = area };
    }

    /// Fills `shape` (local coordinates) with `src`.
    fn fill(r: *Renderer, shape: Shape, src: Source) !void {
        const m = r.matrix();
        const t = r.target();
        const area = deviceBounds(m, shape.bounds()).intersect(r.clipBounds());
        if (area.empty()) return;
        const translate = isTranslate(m);
        const inv = invert(m) orelse return;
        const clip_mask = r.clip();
        t.dirty = t.dirty.unite(area);
        switch (src) {
            inline else => |payload, tag| {
                if (translate) {
                    const job: FillJob(true, tag) = .{ .t = t, .shape = shape, .m = m, .inv = inv, .clip_mask = clip_mask, .payload = payload };
                    r.forRows(area, &job);
                } else {
                    const job: FillJob(false, tag) = .{ .t = t, .shape = shape, .m = m, .inv = inv, .clip_mask = clip_mask, .payload = payload };
                    r.forRows(area, &job);
                }
            },
        }
    }

    fn FillJob(comptime translate: bool, comptime kind: std.meta.Tag(Source)) type {
        return struct {
            t: *Target,
            shape: Shape,
            m: Mat,
            inv: Mat,
            clip_mask: ?*const Mask,
            payload: @FieldType(Source, @tagName(kind)),
            fn run(j: *const @This(), band: IRect) void {
                fillLoop(j.t, band, j.shape, j.m, j.inv, translate, j.clip_mask, kind, j.payload);
            }
        };
    }

    /// Runs `job.run(band)` over horizontal bands of `area`, in parallel on
    /// the I/O thread pool when the area is large. Jobs only write the rows
    /// of their band, so the result does not depend on the split.
    fn forRows(r: *const Renderer, area: IRect, job: anytype) void {
        const rows: usize = @intCast(@max(0, area.y1 - area.y0));
        const cols: usize = @intCast(@max(0, area.x1 - area.x0));
        const io = r.io orelse return job.run(area);
        const n = @min(@min(r.threads, rows), rows * cols / parallel_min_pixels);
        if (n <= 1) return job.run(area);
        var g: std.Io.Group = .init;
        var k: usize = 1;
        while (k < n) : (k += 1) g.async(io, @TypeOf(job.*).run, .{ job, bandOf(area, k, n) });
        job.run(bandOf(area, 0, n));
        g.await(io) catch {};
    }

    fn par(r: *const Renderer) Par {
        return .{ .io = r.io, .threads = r.threads };
    }

    /// The per-pixel loop of fill(), specialized on the source kind and on
    /// whether the transform is a translation.
    fn fillLoop(t: *Target, area: IRect, shape: Shape, m: Mat, inv: Mat, comptime translate: bool, clip_mask: ?*const Mask, comptime kind: std.meta.Tag(Source), payload: @FieldType(Source, @tagName(kind))) void {
        const src = @unionInit(Source, @tagName(kind), payload);
        var cache: BlendCache = .{};
        // Opaque solid fills without a clip store the color directly.
        const opaque_solid = kind == .solid and clip_mask == null and payload.a == 255;
        const grid = !translate and axisAligned(inv);
        // Horizontal gradients: the color of each column (same on every row).
        var axis_cache: AxisCache = .{ .x0 = area.x0 };
        var py = area.y0;
        while (py < area.y1) : (py += 1) {
            // Pixels entirely inside the shape (coverage exactly 1).
            const span = if (translate) insideSpan(shape, m, py, area.x0, area.x1) else [2]i32{ area.x0, area.x0 };
            if (span[1] > span[0]) {
                if (opaque_solid) {
                    const start = t.idx(span[0], py);
                    const end = t.idx(span[1] - 1, py) + 4;
                    const words = std.mem.bytesAsSlice(u32, t.px[start..end]);
                    fillWords(words, @as(u32, @bitCast([4]u8{ payload.r, payload.g, payload.b, 255 })));
                } else if (kind == .gradient and axisGradient(payload.g) != .none) {
                    gradientSpan(t, py, span, m, clip_mask, src, payload, &cache, &axis_cache);
                } else if (kind == .gradient and simdGradient(payload.g)) {
                    gradientSpanSimd(t, py, span, m, clip_mask, src, payload, &cache);
                } else {
                    const ly = @as(f32, @floatFromInt(py)) - m[5] + 0.5;
                    var x = span[0];
                    while (x < span[1]) : (x += 1) {
                        var cov: f32 = 1;
                        if (clip_mask) |cm| {
                            const cc = cm.at(x, py);
                            if (cc == 0) continue;
                            cov = @as(f32, @floatFromInt(cc)) / 255;
                        }
                        const lx = @as(f32, @floatFromInt(x)) - m[2] + 0.5;
                        const col: Color = if (kind == .solid) payload else if (kind == .cached) payload.cols[@as(usize, @intCast(py - payload.area.y0)) * @as(usize, @intCast(payload.area.x1 - payload.area.x0)) + @as(usize, @intCast(x - payload.area.x0))] else (sampleSource(src, lx, ly, inv, translate) orelse continue);
                        const i = t.idx(x, py);
                        cache.blend(t.px[i..][0..4], col, cov * 1);
                    }
                }
            }
            var px = area.x0;
            while (px < area.x1) : (px += 1) {
                if (px == span[0] and span[1] > span[0]) {
                    px = span[1] - 1;
                    continue;
                }
                var cov: f32 = 1;
                if (clip_mask) |cm| {
                    const cc = cm.at(px, py);
                    if (cc == 0) continue;
                    cov = @as(f32, @floatFromInt(cc)) / 255;
                }
                const fx: f32 = @floatFromInt(px);
                const fy: f32 = @floatFromInt(py);
                var shape_cov: f32 = undefined;
                var lx: f32 = undefined;
                var ly: f32 = undefined;
                if (translate) {
                    const x0 = fx - m[2];
                    const y0 = fy - m[5];
                    lx = x0 + 0.5;
                    ly = y0 + 0.5;
                    if (shape.classify(x0, y0, x0 + 1, y0 + 1)) |k| {
                        shape_cov = k;
                    } else {
                        shape_cov = @as(f32, @floatFromInt(shape.hits(x0, y0))) / (SS * SS);
                    }
                } else {
                    const q = apply(inv, fx + 0.5, fy + 0.5);
                    lx = q[0];
                    ly = q[1];
                    shape_cov = @as(f32, @floatFromInt(transformedHits(shape, inv, grid, fx, fy))) / (SS * SS);
                }
                if (shape_cov <= 0) continue;
                const col: Color = if (kind == .solid) payload else if (kind == .cached) payload.cols[@as(usize, @intCast(py - payload.area.y0)) * @as(usize, @intCast(payload.area.x1 - payload.area.x0)) + @as(usize, @intCast(px - payload.area.x0))] else (sampleSource(src, lx, ly, inv, translate) orelse continue);
                const i = t.idx(px, py);
                cache.blend(t.px[i..][0..4], col, cov * shape_cov);
            }
        }
    }

    /// The source color at local point (x, y).
    fn sample(r: *Renderer, src: Source, x: f32, y: f32, inv: Mat, translate: bool) ?Color {
        _ = r;
        return sampleSource(src, x, y, inv, translate);
    }

    // ------------------------------------------------------------------
    // Clips and layers

    fn clipShape(shape: dl.ClipShape) Shape {
        return switch (shape) {
            .rrect => |rr| if (rr.isRect()) .{ .rect = rr.rect } else .{ .rrect = rr },
            .rrect_outside => |rr| .{ .outside = .{ .rr = rr, .bounds = .{ .x = -1e6, .y = -1e6, .w = 2e6, .h = 2e6 } } },
            .polygon => |p| .{ .polygon = .{ .pts = p.points, .evenodd = p.evenodd } },
            .ellipse => |e| .{ .ellipse = .{ .cx = e.cx, .cy = e.cy, .rx = e.rx, .ry = e.ry } },
        };
    }

    /// Computes the blurred masks of the display list's outer box shadows
    /// in parallel, one shadow per task, before drawing. The device areas
    /// follow the transforms, layers and clips exactly as drawing will.
    fn prepareShadows(r: *Renderer, cmds: []const dl.Command, base: Mat) !void {
        var mats: std.ArrayList(Mat) = .empty;
        defer mats.deinit(r.gpa);
        try mats.append(r.gpa, base);
        // Target rects (canvas, then layers) with their clip stack depth.
        const Tgt = struct { rect: IRect, clip_base: usize };
        var targets: std.ArrayList(Tgt) = .empty;
        defer targets.deinit(r.gpa);
        try targets.append(r.gpa, .{ .rect = r.base.rect(), .clip_base = 0 });
        var clips: std.ArrayList(IRect) = .empty;
        defer clips.deinit(r.gpa);
        var layer: usize = 0;
        var tasks: std.ArrayList(PreparedShadow) = .empty;
        errdefer tasks.deinit(r.gpa);
        for (cmds, 0..) |cmd, ci| {
            const m = mats.items[mats.items.len - 1];
            const tg = targets.items[targets.items.len - 1];
            const clip_bounds = if (clips.items.len > tg.clip_base) clips.items[clips.items.len - 1].intersect(tg.rect) else tg.rect;
            switch (cmd) {
                .push_transform => |pm| try mats.append(r.gpa, mul(m, pm.m)),
                .pop_transform => {
                    if (mats.items.len > 1) _ = mats.pop();
                },
                .push_clip => |shape| {
                    const b = deviceBounds(m, clipShape(shape).bounds()).intersect(clip_bounds);
                    try clips.append(r.gpa, if (b.empty()) IRect.none else b);
                },
                .pop_clip => _ = clips.pop(),
                .push_layer => {
                    var lb = if (layer < r.layer_bounds.len) r.layer_bounds[layer] else tg.rect;
                    layer += 1;
                    if (lb.empty()) lb = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
                    try targets.append(r.gpa, .{ .rect = lb, .clip_base = clips.items.len });
                },
                .pop_layer => {
                    if (targets.items.len > 1) _ = targets.pop();
                },
                .shadow => |x| {
                    if (x.inset) continue;
                    const sigma = x.blur / 2;
                    if (!(sigma > 0)) continue;
                    var sh = outsetRRect(.{ .rect = snap(x.shape.rect), .radii = x.shape.radii }, x.spread);
                    sh.rect.x += x.dx;
                    sh.rect.y += x.dy;
                    if (sh.rect.w <= 0 or sh.rect.h <= 0) continue;
                    const pad: i32 = @intFromFloat(@ceil(sigma * 3) + 2);
                    const area = deviceBounds(m, sh.rect).outset(pad).intersect(clip_bounds);
                    if (area.empty()) continue;
                    // Large shadows parallelize within themselves when drawn.
                    if (@as(i64, area.x1 - area.x0) * (area.y1 - area.y0) > 1 << 20) continue;
                    try tasks.append(r.gpa, .{ .cmd = ci, .m = m, .shape = if (sh.isRect()) .{ .rect = sh.rect } else .{ .rrect = sh }, .area = area, .sigma = sigma });
                },
                else => {},
            }
        }
        r.prepared = try tasks.toOwnedSlice(r.gpa);
        r.next_prepared = 0;
        const Job = struct {
            gpa: std.mem.Allocator,
            items: []PreparedShadow,
            fn run(j: *const @This(), lo: usize, hi: usize) void {
                for (j.items[lo..hi]) |*p| {
                    const cov = CoverageJob.init(j.gpa, p.m, p.shape, p.area) catch continue;
                    cov.run(p.area);
                    var mask: Mask = .{ .bounds = p.area, .data = cov.data };
                    defer j.gpa.free(mask.data);
                    p.cols = blurMaskColumns(j.gpa, .{}, &mask, p.sigma) catch null;
                }
            }
        };
        var cost: usize = 0;
        for (r.prepared) |p| cost += @intCast((p.area.x1 - p.area.x0) * (p.area.y1 - p.area.y0));
        if (r.prepared.len > 0) r.par().range(r.prepared.len, cost / r.prepared.len, &Job{ .gpa = r.gpa, .items = r.prepared });
    }

    /// The prepared mask of the shadow command being drawn, if its area
    /// is the one drawing computed.
    fn takePrepared(r: *Renderer, area: IRect) ?ColumnMask {
        while (r.next_prepared < r.prepared.len and r.prepared[r.next_prepared].cmd < r.cmd_index) r.next_prepared += 1;
        if (r.next_prepared >= r.prepared.len) return null;
        const p = &r.prepared[r.next_prepared];
        if (p.cmd != r.cmd_index or !std.meta.eql(p.area, area)) return null;
        const cols = p.cols orelse return null;
        p.cols = null;
        return cols;
    }

    // ------------------------------------------------------------------
    // Band-parallel rendering

    /// Renders the display list as horizontal bands in parallel, each band
    /// running every command restricted to its rows. Everything whose
    /// result depends on a whole area (shadow and text-shadow blurs, layers
    /// with blur/drop-shadow filters, masks or text masks, image sampling)
    /// is computed for the whole canvas first, exactly as drawing would.
    /// Returns false (nothing drawn) when the list can't be split this way
    /// (backdrop filters read what the other bands draw).
    fn renderBands(r: *Renderer, cmds: []const dl.Command) !bool {
        const base = r.matrix();
        // Decode the list's images in parallel up front.
        {
            var urls: std.ArrayList([]const u8) = .empty;
            defer urls.deinit(r.gpa);
            for (cmds) |cmd| switch (cmd) {
                .image => |x| try urls.append(r.gpa, x.url),
                .border_image => |x| if (x.url) |u| try urls.append(r.gpa, u),
                .push_layer => |x| for (x.masks) |mk| if (mk.source == .url) try urls.append(r.gpa, mk.source.url),
                else => {},
            };
            r.images.prefetch(urls.items, r.io);
        }
        var plan: BandPlan = .{ .base = base };
        defer plan.deinit(r.gpa);
        if (!try r.planBands(&plan, cmds)) return false;
        if (r.retain_bounds) {
            r.gpa.free(r.bounds);
            r.bounds = try r.gpa.dupe(?IRect, plan.damage);
        }
        // Bands of about 32 rows, taken from a shared counter (within the
        // region's rows, when drawing only those).
        const first_row: usize = if (r.region) |rg| @intCast(rg.y0) else 0;
        const rows: usize = if (r.region) |rg| @intCast(rg.y1 - rg.y0) else r.base.h;
        const band_h: usize = @max(16, @min(64, rows / (r.threads * 4) + 1));
        const n_bands = (rows + band_h - 1) / band_h;
        var next: std.atomic.Value(usize) = .init(0);
        const Worker = struct {
            r: *Renderer,
            plan: *const BandPlan,
            cmds: []const dl.Command,
            next: *std.atomic.Value(usize),
            band_h: usize,
            n_bands: usize,
            first_row: usize,
            last_row: usize,
            failed: std.atomic.Value(bool) = .init(false),
            fn run(w: *@This()) void {
                while (true) {
                    const k = w.next.fetchAdd(1, .monotonic);
                    if (k >= w.n_bands) return;
                    const y0: u32 = @intCast(w.first_row + k * w.band_h);
                    const y1: u32 = @intCast(@min(w.first_row + (k + 1) * w.band_h, w.last_row));
                    w.r.renderBand(w.plan, w.cmds, y0, y1) catch w.failed.store(true, .monotonic);
                }
            }
        };
        var worker: Worker = .{ .r = r, .plan = &plan, .cmds = cmds, .next = &next, .band_h = band_h, .n_bands = n_bands, .first_row = first_row, .last_row = first_row + rows };
        const io = r.io.?;
        var g: std.Io.Group = .init;
        var t: usize = 1;
        while (t < @min(r.threads, n_bands)) : (t += 1) g.async(io, Worker.run, .{&worker});
        worker.run();
        g.await(io) catch {};
        if (worker.failed.load(.monotonic)) return error.OutOfMemory;
        return true;
    }

    /// Runs the commands for rows [y0, y1) of the canvas.
    fn renderBand(r: *Renderer, plan: *const BandPlan, cmds: []const dl.Command, y0: u32, y1: u32) !void {
        const stride = @as(usize, r.base.w) * 4;
        var rb: Renderer = .{
            .gpa = r.gpa,
            .fonts = r.fonts,
            .images = r.images,
            .hide_text = r.hide_text,
            .plan = plan,
            .layer_bounds = r.layer_bounds,
            .lut_cache = r.lut_cache,
            .gamma = r.gamma,
            .gamma_ready = true,
        };
        rb.base = .{ .w = r.base.w, .h = y1 - y0, .ox = r.base.ox, .oy = r.base.oy + @as(i32, @intCast(y0)), .px = r.base.px[@as(usize, y0) * stride .. @as(usize, y1) * stride] };
        // A region narrower than the canvas: drawn on the background in a
        // buffer of its columns, copied in after.
        var narrow: ?IRect = null;
        if (r.region) |rg| if (rg.x0 > 0 or rg.x1 < @as(i32, @intCast(r.base.w))) {
            narrow = rg;
            const w: u32 = @intCast(rg.x1 - rg.x0);
            const tmp = try r.gpa.alloc(u8, @as(usize, w) * (y1 - y0) * 4);
            fillWords(std.mem.bytesAsSlice(u32, tmp), @bitCast(r.region_bg));
            rb.base = .{ .w = w, .h = y1 - y0, .ox = r.base.ox + rg.x0, .oy = r.base.oy + @as(i32, @intCast(y0)), .px = tmp };
        };
        defer if (narrow) |rg| {
            const w: usize = @intCast(rg.x1 - rg.x0);
            const x0: usize = @intCast(rg.x0);
            for (0..y1 - y0) |j| @memcpy(r.base.px[(y0 + j) * stride + x0 * 4 ..][0 .. w * 4], rb.base.px[j * w * 4 ..][0 .. w * 4]);
            r.gpa.free(rb.base.px);
        };
        defer {
            for (rb.clips.items) |m| if (m) |mm| rb.gpa.free(mm.data);
            rb.clips.deinit(rb.gpa);
            for (rb.layers.items) |l| rb.gpa.free(l.target.px);
            rb.layers.deinit(rb.gpa);
            rb.transforms.deinit(rb.gpa);
            for (rb.band_luts.items) |l| rb.gpa.destroy(l);
            rb.band_luts.deinit(rb.gpa);
        }
        try rb.transforms.append(rb.gpa, plan.base);
        const band = rb.base.rect();
        var i: usize = 0;
        while (i < cmds.len) : (i += 1) {
            if (plan.layer_end[i] != 0) {
                // A layer prepared for the whole canvas.
                if (plan.layers.getPtr(@intCast(i))) |l| rb.compositeLayer(l);
                i = plan.layer_end[i];
                continue;
            }
            if (plan.bounds[i]) |b| if (b.intersect(band).empty()) continue;
            rb.cmd_index = i;
            try rb.exec(cmds[i]);
        }
    }

    /// Plans band rendering: layer indices, prepared layers, command
    /// bounds, glyphs of text runs, and (computed in parallel) blurred
    /// masks and image colors. False if band rendering doesn't apply.
    fn planBands(r: *Renderer, plan: *BandPlan, cmds: []const dl.Command) !bool {
        const a = r.gpa;
        // (Tables added to the cache are filled however planning ends.)
        defer r.fillLuts(plan);
        plan.bounds = try a.alloc(?IRect, cmds.len);
        @memset(plan.bounds, null);
        plan.damage = try a.alloc(?IRect, cmds.len);
        @memset(plan.damage, null);
        plan.layer_index = try a.alloc(u32, cmds.len);
        @memset(plan.layer_index, 0);
        plan.layer_end = try a.alloc(u32, cmds.len);
        @memset(plan.layer_end, 0);
        var mats: std.ArrayList(Mat) = .empty;
        defer mats.deinit(a);
        try mats.append(a, plan.base);
        const Tgt = struct { rect: IRect, clip_base: usize };
        var targets: std.ArrayList(Tgt) = .empty;
        defer targets.deinit(a);
        try targets.append(a, .{ .rect = r.base.rect(), .clip_base = 0 });
        var clips: std.ArrayList(IRect) = .empty;
        defer clips.deinit(a);
        // Open layers: push index and whether it is prepared.
        const Open = struct { push: usize, prepared: bool };
        var open: std.ArrayList(Open) = .empty;
        defer open.deinit(a);
        var prepared_depth: usize = 0;
        var layer_counter: u32 = 0;
        var tasks: std.ArrayList(BandTask) = .empty;
        defer tasks.deinit(a);
        for (cmds, 0..) |cmd, ci| {
            const m = mats.items[mats.items.len - 1];
            const tg = targets.items[targets.items.len - 1];
            const clip_bounds = if (clips.items.len > tg.clip_base) clips.items[clips.items.len - 1].intersect(tg.rect) else tg.rect;
            switch (cmd) {
                .push_transform, .pop_transform, .push_clip, .pop_clip, .pop_layer => plan.damage[ci] = IRect.none,
                else => {},
            }
            switch (cmd) {
                .push_transform => |pm| try mats.append(a, mul(m, pm.m)),
                .pop_transform => {
                    if (mats.items.len > 1) _ = mats.pop();
                },
                .push_clip => |shape| {
                    const b = deviceBounds(m, clipShape(shape).bounds()).intersect(clip_bounds);
                    try clips.append(a, if (b.empty()) IRect.none else b);
                },
                .pop_clip => _ = clips.pop(),
                .push_layer => |x| {
                    if (x.backdrop.len > 0 and x.backdrop_shape != null) return false;
                    plan.layer_index[ci] = layer_counter;
                    var lb = if (layer_counter < r.layer_bounds.len) r.layer_bounds[layer_counter] else tg.rect;
                    layer_counter += 1;
                    if (lb.empty()) lb = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
                    try targets.append(a, .{ .rect = lb, .clip_base = clips.items.len });
                    const spatial = for (x.filters) |fop| {
                        if ((fop.op == .blur and fop.amount > 0) or (fop.op == .drop_shadow and fop.shadow != null)) break true;
                    } else false;
                    const prep = prepared_depth == 0 and (spatial or x.masks.len > 0 or x.text_mask.len > 0);
                    if (!prep and prepared_depth == 0) plan.damage[ci] = lb;
                    if (prep or prepared_depth > 0) prepared_depth += 1;
                    try open.append(a, .{ .push = ci, .prepared = prep });
                },
                .pop_layer => {
                    if (targets.items.len > 1) _ = targets.pop();
                    if (open.pop()) |o| {
                        if (prepared_depth > 0) prepared_depth -= 1;
                        if (o.prepared) plan.layer_end[o.push] = @intCast(ci);
                    }
                },
                else => {
                    // Inside a prepared layer: drawn when preparing it.
                    if (prepared_depth > 0) continue;
                    if (r.region) |rg| {
                        // Only what reaches the region is prepared.
                        const qb = quickBounds(r, cmd, m, clip_bounds);
                        if (qb) |b| if (b.intersect(rg).empty()) {
                            plan.bounds[ci] = b;
                            plan.damage[ci] = b;
                            continue;
                        };
                    }
                    try r.planCommand(plan, &tasks, cmd, ci, m, clip_bounds);
                    plan.damage[ci] = plan.bounds[ci];
                },
            }
        }
        // The new gradient tables, all at once (before anything reads them).
        r.fillLuts(plan);
        // Large shadow masks use all threads themselves, first.
        for (tasks.items) |*t| if (t.kind != .text and t.cost() > 1 << 20) t.run(a, r.par(), r.images);
        // Then, in parallel: the prepared layers (in order, as one job: they
        // use this renderer's caches), the missing glyphs, and the other
        // masks and image colors. (`scratch`: the thread's block cache, for
        // stb_truetype's working memory: several allocations per glyph, up
        // to tens of kilobytes, that the threads would queue for at the
        // shared heap.)
        const Job = struct {
            r: *Renderer,
            plan: *BandPlan,
            cmds: []const dl.Command,
            tasks: []BandTask,
            failed: std.atomic.Value(bool) = .init(false),
            fn run(j: *@This(), lo: usize, scratch: std.mem.Allocator) void {
                if (lo == 0) {
                    for (j.cmds, 0..) |cmd, ci| {
                        if (j.plan.layer_end[ci] == 0) continue;
                        if (j.r.layer_bounds[j.plan.layer_index[ci]].empty()) continue;
                        if (j.r.region) |rg| if (j.r.layer_bounds[j.plan.layer_index[ci]].intersect(rg).empty()) continue;
                        j.r.prepareLayer(j.plan, j.cmds, ci, cmd.push_layer) catch j.failed.store(true, .monotonic);
                    }
                    return;
                }
                const k = lo - 1;
                if (k < j.tasks.len) {
                    const t = &j.tasks[k];
                    if (t.kind != .text) t.run(j.r.gpa, .{}, j.r.images);
                    return;
                }
                const p = &j.plan.pending.items[k - j.tasks.len];
                limn_text.glyph_scratch = scratch;
                defer limn_text.glyph_scratch = null;
                p.bm = Renderer.rasterGlyph(j.r.gpa, p.face, p.glyph, p.size, p.sub) catch {
                    p.failed = true;
                    return;
                };
            }
        };
        var job: Job = .{ .r = r, .plan = plan, .cmds = cmds, .tasks = tasks.items };
        r.par().eachCached(1 + tasks.items.len + plan.pending.items.len, a, &job);
        if (job.failed.load(.monotonic)) return error.OutOfMemory;
        // The new glyphs join the cache (unless a layer rasterized them).
        for (plan.pending.items) |*p| {
            if (p.failed) return error.OutOfMemory;
            const gop = try r.glyphs.getOrPut(r.gpa, p.key);
            if (gop.found_existing) {
                // (A prepared layer rasterized it meanwhile.)
                r.gpa.free(p.bm.data);
                p.bm = gop.value_ptr.*;
            } else gop.value_ptr.* = p.bm;
        }
        var git = plan.glyphs.valueIterator();
        while (git.next()) |gl| for (gl.*) |*g| {
            if (g.pending != no_pending) g.bm = plan.pending.items[g.pending].bm;
        };
        // Text-shadow masks (they need the glyphs).
        const TextJob = struct {
            gpa: std.mem.Allocator,
            images: *Images,
            tasks: []BandTask,
            fn run(j: *const @This(), lo: usize, hi: usize) void {
                for (j.tasks[lo..hi]) |*t| if (t.kind == .text) t.run(j.gpa, .{}, j.images);
            }
        };
        r.par().each(tasks.items.len, &TextJob{ .gpa = a, .images = r.images, .tasks = tasks.items });
        for (tasks.items) |*t| try t.store(a, plan);
        return true;
    }

    /// Plans one drawing command outside prepared layers.
    fn planCommand(r: *Renderer, plan: *BandPlan, tasks: *std.ArrayList(BandTask), cmd: dl.Command, ci: usize, m: Mat, clip_bounds: IRect) !void {
        const a = r.gpa;
        const idx: u32 = @intCast(ci);
        switch (cmd) {
            .shadow => |x| {
                const box: RRect = .{ .rect = snap(x.shape.rect), .radii = x.shape.radii };
                const sigma = x.blur / 2;
                const pad: i32 = @intFromFloat(@ceil(sigma * 3) + 2);
                var area = IRect.none;
                if (!x.inset) {
                    var sh = outsetRRect(box, x.spread);
                    sh.rect.x += x.dx;
                    sh.rect.y += x.dy;
                    if (sh.rect.w > 0 and sh.rect.h > 0) {
                        area = deviceBounds(m, sh.rect).outset(pad).intersect(clip_bounds);
                        if (!area.empty()) try tasks.append(a, .{ .cmd = idx, .kind = .{ .outer = .{ .m = m, .shape = if (sh.isRect()) .{ .rect = sh.rect } else .{ .rrect = sh }, .sigma = sigma } }, .area = area });
                    }
                } else {
                    var hole = outsetRRect(box, -x.spread);
                    hole.rect.x += x.dx;
                    hole.rect.y += x.dy;
                    area = deviceBounds(m, box.rect).intersect(clip_bounds);
                    if (!area.empty()) try tasks.append(a, .{ .cmd = idx, .kind = .{ .inset = .{ .m = m, .shape = if (hole.isRect()) .{ .rect = hole.rect } else .{ .rrect = hole }, .sigma = sigma } }, .area = area.outset(pad) });
                }
                plan.bounds[ci] = if (x.inset) area else area;
            },
            .text => |t| {
                if (r.hide_text) {
                    plan.bounds[ci] = IRect.none;
                    return;
                }
                // Runs that can't reach the canvas draw nothing.
                if (t.blur == 0 and textBounds(t, m).intersect(clip_bounds).empty()) {
                    plan.bounds[ci] = IRect.none;
                    return;
                }
                const glyphs = try r.placeGlyphs(plan, t, m);
                try plan.glyphs.put(a, idx, glyphs);
                if (t.blur > 0) {
                    const area = blurredTextArea(t, m, clip_bounds);
                    plan.bounds[ci] = area;
                    if (!area.empty()) try tasks.append(a, .{ .cmd = idx, .kind = .{ .text = .{ .glyphs = glyphs, .m = m, .baseline = t.baseline, .sigma = t.blur / 2 } }, .area = area });
                } else plan.bounds[ci] = textBounds(t, m);
            },
            .image => |x| {
                const img = r.images.get(x.url) orelse return;
                if (img.pixels == null) return;
                if (x.tiling) |tl| {
                    plan.bounds[ci] = deviceBounds(m, tl.area).outset(2);
                    return;
                }
                const d = snap(x.rect);
                const full = deviceBounds(m, d);
                plan.bounds[ci] = full.outset(2);
                if (full.intersect(clip_bounds).empty()) {
                    plan.bounds[ci] = IRect.none;
                    return;
                }
                if (isTranslate(m) and d.w > 0 and d.h > 0 and !full.empty() and @as(i64, full.x1 - full.x0) * (full.y1 - full.y0) <= 1 << 22)
                    try tasks.append(a, .{ .cmd = idx, .kind = .{ .image = .{ .img = img, .d = d, .m = m, .pixelated = x.pixelated } }, .area = full });
            },
            .gradient => |x| {
                const stops = x.gradient.stops;
                plan.bounds[ci] = deviceBounds(m, x.tiling.area).outset(2);
                if (plan.bounds[ci].?.intersect(clip_bounds).empty()) {
                    plan.bounds[ci] = IRect.none;
                    return;
                }
                if (stops.len > 0) {
                    var lo = stops[0].offset;
                    var hi = stops[stops.len - 1].offset;
                    if (!x.gradient.repeating) {
                        lo = @min(lo, 0);
                        hi = @max(hi, 1);
                    }
                    if (hi - lo < 1e-6) hi = lo + 1e-6;
                    try r.planLut(plan, x.gradient, lo, hi);
                }
                plan.bounds[ci] = deviceBounds(m, x.tiling.area).outset(2);
            },
            .border_image => |x| {
                if (x.url) |u| _ = r.images.get(u);
                plan.bounds[ci] = deviceBounds(m, x.area).outset(2);
            },
            .rect => |x| plan.bounds[ci] = deviceBounds(m, x.rect).outset(2),
            .border => |x| plan.bounds[ci] = deviceBounds(m, x.rect).outset(2),
            .line => |x| {
                const th = @max(x.thickness, 1);
                plan.bounds[ci] = deviceBounds(m, .{ .x = x.x0 - 2 * th - 2, .y = x.y - 6 * th - 2, .w = x.x1 - x.x0 + 4 * th + 4, .h = 12 * th + 4 });
            },
            .video => |x| plan.bounds[ci] = deviceBounds(m, x.rect).outset(2),
            .marker => |x| plan.bounds[ci] = deviceBounds(m, x.rect).outset(2),
            .control => |x| plan.bounds[ci] = deviceBounds(m, outsetRect(x.rect, 16)),
            else => {},
        }
    }

    /// The bounds planCommand() gives a command, without preparing
    /// anything (null: it would leave them unknown).
    fn quickBounds(r: *Renderer, cmd: dl.Command, m: Mat, clip_bounds: IRect) ?IRect {
        switch (cmd) {
            .shadow => |x| {
                const box: RRect = .{ .rect = snap(x.shape.rect), .radii = x.shape.radii };
                const pad: i32 = @intFromFloat(@ceil(x.blur / 2 * 3) + 2);
                if (!x.inset) {
                    var sh = outsetRRect(box, x.spread);
                    sh.rect.x += x.dx;
                    sh.rect.y += x.dy;
                    if (sh.rect.w > 0 and sh.rect.h > 0) return deviceBounds(m, sh.rect).outset(pad).intersect(clip_bounds);
                    return IRect.none;
                }
                return deviceBounds(m, box.rect).intersect(clip_bounds);
            },
            .text => |t| {
                if (r.hide_text) return IRect.none;
                if (t.blur == 0 and textBounds(t, m).intersect(clip_bounds).empty()) return IRect.none;
                if (t.blur > 0) return blurredTextArea(t, m, clip_bounds);
                return textBounds(t, m);
            },
            .image => |x| {
                const img = r.images.get(x.url) orelse return null;
                if (img.pixels == null) return null;
                if (x.tiling) |tl| return deviceBounds(m, tl.area).outset(2);
                const full = deviceBounds(m, snap(x.rect));
                if (full.intersect(clip_bounds).empty()) return IRect.none;
                return full.outset(2);
            },
            .gradient => |x| {
                const b = deviceBounds(m, x.tiling.area).outset(2);
                if (b.intersect(clip_bounds).empty()) return IRect.none;
                return b;
            },
            .border_image => |x| return deviceBounds(m, x.area).outset(2),
            .rect => |x| return deviceBounds(m, x.rect).outset(2),
            .border => |x| return deviceBounds(m, x.rect).outset(2),
            .line => |x| {
                const th = @max(x.thickness, 1);
                return deviceBounds(m, .{ .x = x.x0 - 2 * th - 2, .y = x.y - 6 * th - 2, .w = x.x1 - x.x0 + 4 * th + 4, .h = 12 * th + 4 });
            },
            .video => |x| return deviceBounds(m, x.rect).outset(2),
            .marker => |x| return deviceBounds(m, x.rect).outset(2),
            .control => |x| return deviceBounds(m, outsetRect(x.rect, 16)),
            else => return null,
        }
    }

    /// Device bounds a text run's glyphs can reach (generous).
    fn textBounds(t: anytype, m: Mat) IRect {
        var width: f32 = 0;
        for (t.advances) |adv| width += @abs(adv);
        const sz = @max(t.size, 1);
        return deviceBounds(m, outsetRect(.{ .x = t.x, .y = t.baseline - 3 * sz, .w = width, .h = 5 * sz }, 2 * sz + 4));
    }

    /// The glyphs drawText() would draw for a run (bitmaps from the glyph
    /// cache, x positions), resolved on this thread.
    fn placeGlyphs(r: *Renderer, plan: *BandPlan, t: anytype, m: Mat) ![]PlacedGlyph {
        const translate = isTranslate(m) or t.blur > 0;
        var out: std.ArrayList(PlacedGlyph) = .empty;
        errdefer out.deinit(r.gpa);
        var x = t.x;
        for (t.text, t.advances, 0..) |cp, adv, i| {
            defer x += adv;
            if (cp == '\n' or cp == '\t' or cp == ' ' or cp == 0xA0) continue;
            const fc = if (i < t.fonts.len) r.fonts.face(t.fonts[i]) else r.fonts.glyphFor(t.font, cp).face;
            var gi = fc.glyphIndex(cp);
            if (t.features.len > 0 and gi != 0) gi = r.fonts.applyFeatures(fc, gi, t.features);
            if (gi == 0) continue;
            var sub: u8 = 0;
            if (translate) {
                const dx = x + m[2];
                const px = @floor(dx);
                sub = @intFromFloat(@floor((dx - px) * 4));
            }
            const key: GlyphKey = .{ .face = @intFromPtr(fc), .glyph = gi, .size_bits = @bitCast(t.size), .sub = sub };
            // The glyph's bitmap from the cache, or its place among the
            // pending ones; text repeats its glyphs, so the last answers
            // are kept in a small table in front of the hash maps (which
            // were two lookups per glyph: a fifth of a text page's raster).
            var placed: PlacedGlyph = .{ .bm = undefined, .x = x, .key = key };
            const slot = &plan.front[(@as(usize, @intCast(gi)) *% 31 +% sub *% 7 +% (key.size_bits >> 12) +% (key.face >> 4)) % plan.front.len];
            if (slot.used and std.meta.eql(slot.key, key)) {
                placed.bm = slot.bm;
                placed.pending = slot.pending;
            } else {
                if (r.glyphs.get(key)) |bm| {
                    placed.bm = bm;
                } else {
                    const gop = try plan.pending_set.getOrPut(r.gpa, key);
                    if (!gop.found_existing) {
                        gop.value_ptr.* = @intCast(plan.pending.items.len);
                        try plan.pending.append(r.gpa, .{ .key = key, .face = fc, .glyph = gi, .size = t.size, .sub = sub });
                    }
                    placed.pending = gop.value_ptr.*;
                }
                slot.* = .{ .used = true, .key = key, .bm = placed.bm, .pending = placed.pending };
            }
            try out.append(r.gpa, placed);
        }
        return out.toOwnedSlice(r.gpa);
    }

    /// drawText() with planned glyphs (and a prepared text-shadow mask).
    fn drawPlannedText(r: *Renderer, plan: *const BandPlan, t: anytype) !void {
        const idx: u32 = @intCast(r.cmd_index);
        if (t.blur > 0) {
            const mask = plan.masks.getPtr(idx) orelse return;
            const tg = r.target();
            const cm = r.clip();
            const area = mask.bounds.intersect(r.clipBounds());
            if (area.empty()) return;
            tg.dirty = tg.dirty.unite(area);
            var yy = area.y0;
            while (yy < area.y1) : (yy += 1) {
                var xx = area.x0;
                while (xx < area.x1) : (xx += 1) {
                    const mv = mask.at(xx, yy);
                    if (mv == 0) continue;
                    var cov = @as(f32, @floatFromInt(mv)) / 255;
                    if (cm) |mm| cov *= @as(f32, @floatFromInt(mm.at(xx, yy))) / 255;
                    blendPixel(tg, xx, yy, t.color, cov);
                }
            }
            return;
        }
        const glyphs = plan.glyphs.get(idx) orelse return;
        const m = r.matrix();
        if (isTranslate(m)) {
            const by0: i32 = @intFromFloat(@round(t.baseline + m[5]));
            for (glyphs) |g| {
                const px = @floor(g.x + m[2]);
                r.blitGlyph(g.bm, @as(i32, @intFromFloat(px)) + g.bm.xoff, by0 + g.bm.yoff, t.color);
            }
        } else for (glyphs) |g| r.drawGlyphTransformed(g.bm, g.x, t.baseline, m, t.color);
    }

    /// drawShadow() with the mask prepared for the whole canvas.
    fn drawPreparedShadow(r: *Renderer, plan: *const BandPlan, x: anytype) !void {
        const idx: u32 = @intCast(r.cmd_index);
        const box: RRect = .{ .rect = snap(x.shape.rect), .radii = x.shape.radii };
        if (!x.inset) {
            const outside: Shape = .{ .outside = .{ .rr = box, .bounds = .{ .x = -1e6, .y = -1e6, .w = 2e6, .h = 2e6 } } };
            if (plan.col_masks.getPtr(idx)) |cm| return r.blendMask(cm, x.color, outside);
            if (plan.masks.getPtr(idx)) |mk| return r.blendMask(mk, x.color, outside);
            return;
        }
        if (plan.masks.getPtr(idx)) |mk| return r.blendMask(mk, x.color, if (box.isRect()) .{ .rect = box.rect } else .{ .rrect = box });
    }

    /// Draws a layer marked for preparation (push index `pi`) for the
    /// whole canvas, as the normal path would, and keeps it finished.
    fn prepareLayer(r: *Renderer, plan: *BandPlan, cmds: []const dl.Command, pi: usize, x: anytype) !void {
        // State at the push: the transform stack and layer numbering.
        var mats: std.ArrayList(Mat) = .empty;
        defer mats.deinit(r.gpa);
        try mats.append(r.gpa, plan.base);
        for (cmds[0..pi]) |cmd| switch (cmd) {
            .push_transform => |pm| try mats.append(r.gpa, mul(mats.items[mats.items.len - 1], pm.m)),
            .pop_transform => {
                if (mats.items.len > 1) _ = mats.pop();
            },
            else => {},
        };
        const saved_transforms = r.transforms;
        r.transforms = .empty;
        defer {
            r.transforms.deinit(r.gpa);
            r.transforms = saved_transforms;
        }
        try r.transforms.append(r.gpa, mats.items[mats.items.len - 1]);
        r.next_layer = plan.layer_index[pi];
        r.cmd_index = pi;
        try r.pushLayer(x);
        var i = pi + 1;
        while (i < plan.layer_end[pi]) : (i += 1) {
            r.cmd_index = i;
            try r.exec(cmds[i]);
        }
        var layer = r.layers.pop().?;
        if (!try r.finishLayer(&layer)) {
            r.gpa.free(layer.target.px);
            return;
        }
        try plan.layers.put(r.gpa, @intCast(pi), layer);
    }

    fn pushClip(r: *Renderer, shape: dl.ClipShape) !void {
        const sh: Shape = clipShape(shape);
        const m = r.matrix();
        const parent = r.clip();
        const bounds = deviceBounds(m, sh.bounds()).intersect(r.clipBounds());
        if (bounds.empty()) {
            try r.clips.append(r.gpa, Mask{ .bounds = IRect.none, .data = &.{} });
            return;
        }
        const w: usize = @intCast(bounds.x1 - bounds.x0);
        const h: usize = @intCast(bounds.y1 - bounds.y0);
        const translate = isTranslate(m);
        // A rect that contains the square of every pixel of the bounds
        // (and no parent mask): clipMaskRows() would store 255 everywhere
        // (classify() gives cx * cy / (cx * cy) there), so no mask is kept.
        // The first column's left edge and the last one's right edge decide
        // for all columns (the pixel edges grow with x); rows likewise.
        if (translate and parent == null and sh == .rect) {
            const rc = sh.rect;
            const left = @as(f32, @floatFromInt(bounds.x0)) - m[2];
            const right = (@as(f32, @floatFromInt(bounds.x1 - 1)) - m[2]) + 1;
            const top = @as(f32, @floatFromInt(bounds.y0)) - m[5];
            const bottom = (@as(f32, @floatFromInt(bounds.y1 - 1)) - m[5]) + 1;
            if (left >= rc.x and right <= rc.x + rc.w and top >= rc.y and bottom <= rc.y + rc.h) {
                try r.clips.append(r.gpa, Mask{ .bounds = bounds, .data = &.{}, .solid = true });
                return;
            }
        }
        const data = try r.gpa.alloc(u8, w * h);
        const inv = invert(m) orelse ident;
        const Job = struct {
            bounds: IRect,
            data: []u8,
            sh: Shape,
            parent: ?*const Mask,
            m: Mat,
            inv: Mat,
            translate: bool,
            fn run(j: *const @This(), band: IRect) void {
                clipMaskRows(j.data, j.bounds, band, j.sh, j.parent, j.m, j.inv, j.translate);
            }
        };
        const job: Job = .{ .bounds = bounds, .data = data, .sh = sh, .parent = parent, .m = m, .inv = inv, .translate = translate };
        r.forRows(bounds, &job);
        try r.clips.append(r.gpa, Mask{ .bounds = bounds, .data = data });
    }

    fn clipMaskRows(data: []u8, bounds: IRect, band: IRect, sh: Shape, parent: ?*const Mask, m: Mat, inv: Mat, translate: bool) void {
        const w: usize = @intCast(bounds.x1 - bounds.x0);
        const grid = !translate and axisAligned(inv);
        var y = band.y0;
        while (y < band.y1) : (y += 1) {
            const row = @as(usize, @intCast(y - bounds.y0)) * w;
            // Pixels entirely inside: coverage 1 (times the parent clip).
            const span = if (translate) insideSpan(sh, m, y, band.x0, band.x1) else [2]i32{ band.x0, band.x0 };
            if (span[1] > span[0]) {
                const a = row + @as(usize, @intCast(span[0] - bounds.x0));
                const b = row + @as(usize, @intCast(span[1] - bounds.x0));
                if (parent) |pm| {
                    var x = span[0];
                    for (data[a..b]) |*d| {
                        const pc = @as(f32, @floatFromInt(pm.at(x, y))) / 255;
                        d.* = if (pc == 0) 0 else @intFromFloat(@round(1 * pc * 255));
                        x += 1;
                    }
                } else fillBytes(data[a..b], 255);
            }
            var x = band.x0;
            while (x < band.x1) : (x += 1) {
                if (x == span[0] and span[1] > span[0]) {
                    x = span[1] - 1;
                    continue;
                }
                const i = row + @as(usize, @intCast(x - bounds.x0));
                const pc: f32 = if (parent) |pm| @as(f32, @floatFromInt(pm.at(x, y))) / 255 else 1;
                if (pc == 0) {
                    data[i] = 0;
                    continue;
                }
                const fx: f32 = @floatFromInt(x);
                const fy: f32 = @floatFromInt(y);
                var cov: f32 = undefined;
                if (translate) {
                    const x0 = fx - m[2];
                    const y0 = fy - m[5];
                    if (sh.classify(x0, y0, x0 + 1, y0 + 1)) |k| {
                        cov = k;
                    } else {
                        cov = @as(f32, @floatFromInt(sh.hits(x0, y0))) / (SS * SS);
                    }
                } else {
                    cov = @as(f32, @floatFromInt(transformedHits(sh, inv, grid, fx, fy))) / (SS * SS);
                }
                data[i] = @intFromFloat(@round(cov * pc * 255));
            }
        }
    }

    fn pushLayer(r: *Renderer, x: anytype) !void {
        const parent = r.target();
        var lb = if (r.plan) |p| r.layer_bounds[p.layer_index[r.cmd_index]].intersect(r.base.rect()) else if (r.next_layer < r.layer_bounds.len) r.layer_bounds[r.next_layer] else parent.rect();
        r.next_layer += 1;
        if (lb.empty()) lb = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
        const lw: u32 = @intCast(lb.x1 - lb.x0);
        const lh: u32 = @intCast(lb.y1 - lb.y0);
        const px = try r.gpa.alloc(u8, @as(usize, lw) * lh * 4);
        fillBytes(px, 0);
        var layer: Layer = .{
            .target = .{ .w = lw, .h = lh, .ox = lb.x0, .oy = lb.y0, .px = px, .owned = true },
            .opacity = x.opacity,
            .blend = x.blend,
            .filters = x.filters,
            .clip_base = r.clips.items.len,
            .masks = x.masks,
            .text_mask = x.text_mask,
            .matrix = r.matrix(),
        };
        // backdrop-filter: the filtered backdrop becomes the bottom of the group.
        if (x.backdrop.len > 0) if (x.backdrop_shape) |shape| {
            const m = r.matrix();
            var area = deviceBounds(m, shape.rect).intersect(r.clipBounds());
            if (!area.empty()) {
                const pad: i32 = 64;
                const canvas = r.base.rect();
                const region = area.outset(pad).intersect(canvas);
                // Scratch covering what the filters can reach from the region.
                const tr = filterExtent(region, x.backdrop, canvas);
                const tw: u32 = @intCast(tr.x1 - tr.x0);
                const th: u32 = @intCast(tr.y1 - tr.y0);
                var tmp: Target = .{ .w = tw, .h = th, .ox = tr.x0, .oy = tr.y0, .px = try r.gpa.alloc(u8, @as(usize, tw) * th * 4) };
                defer r.gpa.free(tmp.px);
                fillBytes(tmp.px, 0);
                copyRegion(&tmp, parent, region.intersect(parent.rect()));
                tmp.dirty = region;
                try applyFilters(r.gpa, r.par(), &tmp, x.backdrop, true);
                // Copy back within the shape.
                const sh: Shape = if (shape.isRect()) .{ .rect = shape.rect } else .{ .rrect = shape };
                const inv = invert(m) orelse ident;
                area = area.intersect(region).intersect(layer.target.rect());
                var yy = area.y0;
                while (yy < area.y1) : (yy += 1) {
                    var xx = area.x0;
                    while (xx < area.x1) : (xx += 1) {
                        var hits: u32 = 0;
                        for (ss_offsets) |oy| for (ss_offsets) |ox| {
                            const s = apply(inv, @as(f32, @floatFromInt(xx)) + ox, @as(f32, @floatFromInt(yy)) + oy);
                            if (sh.contains(s[0], s[1])) hits += 1;
                        };
                        if (hits == 0) continue;
                        const cov = @as(f32, @floatFromInt(hits)) / (SS * SS) * (if (r.clip()) |cm| @as(f32, @floatFromInt(cm.at(xx, yy))) / 255 else 1);
                        const i = tmp.idx(xx, yy);
                        const li = layer.target.idx(xx, yy);
                        for (0..4) |k| px[li + k] = @intFromFloat(@round(@as(f32, @floatFromInt(tmp.px[i + k])) * cov));
                    }
                }
                layer.target.dirty = area;
            }
        };
        try r.layers.append(r.gpa, layer);
    }

    fn popLayer(r: *Renderer) !void {
        var layer = r.layers.pop() orelse return;
        defer r.gpa.free(layer.target.px);
        if (!try r.finishLayer(&layer)) return;
        r.compositeLayer(&layer);
    }

    /// Applies a popped layer's filters, masks and text mask; false if it
    /// has nothing drawn.
    fn finishLayer(r: *Renderer, layer: *Layer) !bool {
        layer.target.dirty = layer.target.dirty.intersect(layer.target.rect());
        if (layer.target.dirty.empty()) return false;
        try applyFilters(r.gpa, r.par(), &layer.target, layer.filters, false);
        if (layer.masks.len > 0) try r.applyMasks(layer);
        if (layer.text_mask.len > 0) try r.applyTextMask(layer);
        return true;
    }

    /// Composites a finished layer onto the current target.
    fn compositeLayer(r: *Renderer, layer: *const Layer) void {
        const dst = r.target();
        const area = layer.target.dirty.intersect(dst.rect()).intersect(layer.target.rect()).intersect(r.clipBounds());
        if (area.empty()) return;
        dst.dirty = dst.dirty.unite(area);
        const cm = r.clip();
        // The last (source, destination, factor) and its result: runs of
        // equal pixels (flat areas) skip the float math.
        var last_s: u32 = 0;
        var last_d: u32 = 0;
        var last_k: u32 = 0;
        var last_out: u32 = 0;
        var have_last = false;
        const n: usize = @intCast(area.x1 - area.x0);
        var y = area.y0;
        while (y < area.y1) : (y += 1) {
            const srow = layer.target.px[layer.target.idx(area.x0, y)..][0 .. n * 4];
            const drow = dst.px[dst.idx(area.x0, y)..][0 .. n * 4];
            for (0..n) |j| {
                const s = srow[j * 4 ..][0..4];
                if (s[3] == 0 and layer.blend != .plus_lighter) continue;
                var k = layer.opacity;
                if (cm) |m| k *= @as(f32, @floatFromInt(m.at(area.x0 + @as(i32, @intCast(j)), y))) / 255;
                if (k <= 0) continue;
                const d = drow[j * 4 ..][0..4];
                const sv: u32 = @bitCast(s.*);
                const dv: u32 = @bitCast(d.*);
                const kv: u32 = @bitCast(k);
                if (have_last and sv == last_s and dv == last_d and kv == last_k) {
                    d.* = @bitCast(last_out);
                    continue;
                }
                compositePixel(d, s, k, layer.blend);
                last_s = sv;
                last_d = dv;
                last_k = kv;
                last_out = @bitCast(d.*);
                have_last = true;
            }
        }
    }

    /// Multiplies a layer by the coverage of its text runs.
    fn applyTextMask(r: *Renderer, layer: *Layer) !void {
        const t = &layer.target;
        const px = try r.gpa.alloc(u8, t.px.len);
        defer r.gpa.free(px);
        fillBytes(px, 0);
        // Draw the glyphs into a scratch target (unclipped by the layer's
        // pending clips: those apply when the layer composites).
        try r.layers.append(r.gpa, .{ .target = .{ .w = t.w, .h = t.h, .ox = t.ox, .oy = t.oy, .px = px }, .opacity = 1, .blend = .normal, .filters = &.{}, .clip_base = r.clips.items.len, .matrix = layer.matrix });
        for (layer.text_mask) |cmd| if (cmd == .text) try r.drawText(cmd.text);
        _ = r.layers.pop();
        const area = t.dirty;
        var y = area.y0;
        while (y < area.y1) : (y += 1) {
            var x = area.x0;
            while (x < area.x1) : (x += 1) {
                const i = t.idx(x, y);
                const a = @as(f32, @floatFromInt(px[i + 3])) / 255;
                for (0..4) |ch| t.px[i + ch] = toU8(@as(f32, @floatFromInt(t.px[i + ch])) * a);
            }
        }
    }

    /// Multiplies a layer by its mask layers (CSS Masking: layers composite
    /// bottom-up with mask-composite; alpha or luminance values).
    fn applyMasks(r: *Renderer, layer: *Layer) !void {
        const t = &layer.target;
        const area = t.dirty;
        if (area.empty()) return;
        const inv = invert(layer.matrix) orelse return;
        const translate = isTranslate(layer.matrix);
        // Sources with their gradient tables.
        const n = layer.masks.len;
        const sources = try r.gpa.alloc(?Source, n);
        defer r.gpa.free(sources);
        var luts: std.ArrayList(*[lut_size]Color) = .empty;
        defer {
            for (luts.items) |l| r.gpa.destroy(l);
            luts.deinit(r.gpa);
        }
        for (layer.masks, 0..) |m, i| {
            sources[i] = switch (m.source) {
                .none => null,
                .url => |u| blk: {
                    const img = r.images.get(u) orelse break :blk null;
                    if (img.pixels == null) break :blk null;
                    break :blk Source{ .image = .{ .img = img, .dest = m.tiling.tile, .tiling = m.tiling, .pixelated = false } };
                },
                .gradient => |g| blk: {
                    const lut = try r.gpa.create([lut_size]Color);
                    try luts.append(r.gpa, lut);
                    const stops = g.stops;
                    if (stops.len == 0) break :blk null;
                    var lo = stops[0].offset;
                    var hi = stops[stops.len - 1].offset;
                    if (!g.repeating) {
                        lo = @min(lo, 0);
                        hi = @max(hi, 1);
                    }
                    if (hi - lo < 1e-6) hi = lo + 1e-6;
                    for (lut, 0..) |*e, k| e.* = g.colorAt(lo + (hi - lo) * (@as(f32, @floatFromInt(k)) + 0.5) / lut_size);
                    break :blk Source{ .gradient = .{ .g = g, .tiling = m.tiling, .lut = lut, .lo = lo, .hi = hi } };
                },
            };
        }
        var y = area.y0;
        while (y < area.y1) : (y += 1) {
            var x = area.x0;
            while (x < area.x1) : (x += 1) {
                const q = apply(inv, @as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5);
                // Bottom layer first.
                var acc: f32 = 0;
                var k = n;
                while (k > 0) {
                    k -= 1;
                    const m = layer.masks[k];
                    var a: f32 = 0;
                    if (sources[k]) |src| {
                        const inside = q[0] >= m.tiling.area.x and q[1] >= m.tiling.area.y and q[0] < m.tiling.area.x + m.tiling.area.w and q[1] < m.tiling.area.y + m.tiling.area.h;
                        if (inside) if (r.sample(src, q[0], q[1], inv, translate)) |mc| {
                            const ca = @as(f32, @floatFromInt(mc.a)) / 255;
                            a = if (m.luminance) ca * (0.2125 * @as(f32, @floatFromInt(mc.r)) + 0.7154 * @as(f32, @floatFromInt(mc.g)) + 0.0721 * @as(f32, @floatFromInt(mc.b))) / 255 else ca;
                        };
                    }
                    if (k == n - 1) {
                        acc = a;
                        continue;
                    }
                    acc = switch (m.composite) {
                        .add => a + acc * (1 - a),
                        .subtract => a * (1 - acc),
                        .intersect => a * acc,
                        .exclude => a * (1 - acc) + acc * (1 - a),
                    };
                }
                const i = t.idx(x, y);
                for (0..4) |ch| t.px[i + ch] = toU8(@as(f32, @floatFromInt(t.px[i + ch])) * acc);
            }
        }
    }

    /// Nine-slice border image drawing.
    fn drawBorderImage(r: *Renderer, x: anytype) !void {
        // The source as an RGBA image (gradients are rasterized first).
        var img: Image = undefined;
        var owned: ?[]u8 = null;
        defer if (owned) |o| r.gpa.free(o);
        if (x.url) |u| {
            img = r.images.get(u) orelse return;
            if (img.pixels == null) return;
        } else if (x.gradient) |g| {
            const w: u32 = @intFromFloat(@max(1, @round(x.img_w)));
            const h: u32 = @intFromFloat(@max(1, @round(x.img_h)));
            const px = try r.gpa.alloc(u8, @as(usize, w) * h * 4);
            owned = px;
            const lut = try r.gpa.create([lut_size]Color);
            defer r.gpa.destroy(lut);
            const stops = g.stops;
            if (stops.len == 0) return;
            var lo = stops[0].offset;
            var hi = stops[stops.len - 1].offset;
            if (!g.repeating) {
                lo = @min(lo, 0);
                hi = @max(hi, 1);
            }
            if (hi - lo < 1e-6) hi = lo + 1e-6;
            for (lut, 0..) |*e, k| e.* = g.colorAt(lo + (hi - lo) * (@as(f32, @floatFromInt(k)) + 0.5) / lut_size);
            const tile: dl.Tiling = .{ .area = .{ .x = 0, .y = 0, .w = x.img_w, .h = x.img_h }, .tile = .{ .x = 0, .y = 0, .w = x.img_w, .h = x.img_h }, .step_x = x.img_w, .step_y = x.img_h, .repeat_x = false, .repeat_y = false };
            const src: Source = .{ .gradient = .{ .g = g, .tiling = tile, .lut = lut, .lo = lo, .hi = hi } };
            for (0..h) |yy| for (0..w) |xx| {
                const gc = r.sample(src, @as(f32, @floatFromInt(xx)) + 0.5, @as(f32, @floatFromInt(yy)) + 0.5, ident, true) orelse Color.rgba(0, 0, 0, 0);
                const i = (yy * w + xx) * 4;
                px[i] = gc.r;
                px[i + 1] = gc.g;
                px[i + 2] = gc.b;
                px[i + 3] = gc.a;
            };
            img = .{ .width = w, .height = h, .pixels = px };
        } else return;
        const iw: f32 = @floatFromInt(img.width);
        const ih: f32 = @floatFromInt(img.height);
        const sl = x.slices;
        const w = x.widths;
        const a = x.area;
        // Source and destination column / row boundaries.
        const sx = [4]f32{ 0, sl[3], iw - sl[1], iw };
        const sy = [4]f32{ 0, sl[0], ih - sl[2], ih };
        const dx = [4]f32{ a.x, a.x + w[3], a.x + a.w - w[1], a.x + a.w };
        const dy = [4]f32{ a.y, a.y + w[0], a.y + a.h - w[2], a.y + a.h };
        for (0..3) |row| for (0..3) |col| {
            if (row == 1 and col == 1 and !x.fill) continue;
            const s_rect: RectF = .{ .x = sx[col], .y = sy[row], .w = sx[col + 1] - sx[col], .h = sy[row + 1] - sy[row] };
            const d_rect: RectF = .{ .x = dx[col], .y = dy[row], .w = dx[col + 1] - dx[col], .h = dy[row + 1] - dy[row] };
            if (s_rect.w <= 0 or s_rect.h <= 0 or d_rect.w <= 0 or d_rect.h <= 0) continue;
            // Tile sizes: edges scale to their width; the middle scales like
            // the top/left edges.
            var scale_x: f32 = d_rect.w / s_rect.w;
            var scale_y: f32 = d_rect.h / s_rect.h;
            if (col == 1) scale_x = if (row == 1) (if (sl[0] > 0) w[0] / sl[0] else scale_y) else scale_y;
            if (row == 1) scale_y = if (col == 1) (if (sl[3] > 0) w[3] / sl[3] else scale_x) else scale_x;
            if (col != 1) scale_x = d_rect.w / s_rect.w;
            if (row != 1) scale_y = d_rect.h / s_rect.h;
            const tw = tileAxis(x.repeat[0], d_rect.w, s_rect.w * scale_x, col == 1);
            const th = tileAxis(x.repeat[1], d_rect.h, s_rect.h * scale_y, row == 1);
            try r.drawSlice(img, s_rect, d_rect, tw, th);
        };
    }

    /// Draws source rect `s` of `img` into `d` tiled per axis.
    fn drawSlice(r: *Renderer, img: Image, s: RectF, d: RectF, tx: TileAxis, ty: TileAxis) !void {
        const m = r.matrix();
        const t = r.target();
        const area = deviceBounds(m, d).intersect(r.clipBounds());
        if (area.empty()) return;
        const inv = invert(m) orelse return;
        const cm = r.clip();
        t.dirty = t.dirty.unite(area);
        var py = area.y0;
        while (py < area.y1) : (py += 1) {
            var px = area.x0;
            while (px < area.x1) : (px += 1) {
                const q = apply(inv, @as(f32, @floatFromInt(px)) + 0.5, @as(f32, @floatFromInt(py)) + 0.5);
                if (q[0] < d.x or q[1] < d.y or q[0] >= d.x + d.w or q[1] >= d.y + d.h) continue;
                const u = tx.map(q[0] - d.x) orelse continue;
                const vv = ty.map(q[1] - d.y) orelse continue;
                const src_x = s.x + u * s.w;
                const src_y = s.y + vv * s.h;
                const sc = sampleImage(img, src_x, src_y, s.w / @max(tx.tile, 0.001), s.h / @max(ty.tile, 0.001), false);
                var cov: f32 = 1;
                if (cm) |mm| cov = @as(f32, @floatFromInt(mm.at(px, py))) / 255;
                blendPixel(t, px, py, sc, cov);
            }
        }
    }

    // ------------------------------------------------------------------
    // Borders

    fn drawBorder(r: *Renderer, outer: RRect, sides: [4]dl.BorderSide) !void {
        const rc = outer.rect;
        var any = false;
        for (sides) |s| if (s.width > 0 and s.style.isVisible() and s.color.a > 0) {
            any = true;
        };
        if (!any) return;
        const w = [4]f32{
            if (sides[0].style.isVisible()) sides[0].width else 0,
            if (sides[1].style.isVisible()) sides[1].width else 0,
            if (sides[2].style.isVisible()) sides[2].width else 0,
            if (sides[3].style.isVisible()) sides[3].width else 0,
        };
        const inner = insetRRect(outer, sides[0].width, sides[1].width, sides[2].width, sides[3].width);
        // Double: outer and inner thirds (rounded like Blink).
        var third_out: [4]f32 = undefined;
        var third_in: [4]f32 = undefined;
        var half: [4]f32 = undefined;
        for (sides, 0..) |s, i| {
            third_out[i] = @round(s.width / 3);
            third_in[i] = @round(s.width / 3);
            if (third_out[i] + third_in[i] > s.width) third_in[i] = s.width - third_out[i];
            if (s.width >= 3 and third_out[i] == 0) third_out[i] = 1;
            half[i] = @round(s.width / 2);
        }
        const d_outer = insetRRect(outer, third_out[0], third_out[1], third_out[2], third_out[3]);
        const d_inner = insetRRect(outer, sides[0].width - third_in[0], sides[1].width - third_in[1], sides[2].width - third_in[2], sides[3].width - third_in[3]);
        const mid = insetRRect(outer, half[0], half[1], half[2], half[3]);
        var ctx: BorderCtx = .{ .outer = outer, .inner = inner, .w = w, .sides = sides, .d_outer = d_outer, .d_inner = d_inner, .mid = mid };
        ctx.uniform = uniformBorderSum(sides);
        ctx.prepare();
        try r.fillFn(rc, &ctx, BorderCtx.colorAt);
    }

    /// Fills the local rect `bounds` with a per-sample color function.
    fn fillFn(r: *Renderer, bounds: RectF, ctx: anytype, comptime f: fn (@TypeOf(ctx), f32, f32) ?Color) !void {
        const m = r.matrix();
        const t = r.target();
        const area = deviceBounds(m, bounds).intersect(r.clipBounds());
        if (area.empty()) return;
        const inv = invert(m) orelse return;
        const translate = isTranslate(m);
        const cm = r.clip();
        t.dirty = t.dirty.unite(area);
        const Job = struct {
            t: *Target,
            m: Mat,
            inv: Mat,
            translate: bool,
            cm: ?*const Mask,
            ctx: @TypeOf(ctx),
            fn run(j: *const @This(), band: IRect) void {
                fillFnRows(j.t, band, j.m, j.inv, j.translate, j.cm, j.ctx, f);
            }
        };
        const job: Job = .{ .t = t, .m = m, .inv = inv, .translate = translate, .cm = cm, .ctx = ctx };
        r.forRows(area, &job);
    }

    fn fillFnRows(t: *Target, area: IRect, m: Mat, inv: Mat, translate: bool, cm: ?*const Mask, ctx: anytype, comptime f: fn (@TypeOf(ctx), f32, f32) ?Color) void {
        const grid = !translate and axisAligned(inv);
        var py = area.y0;
        while (py < area.y1) : (py += 1) {
            // Pixels entirely inside the inner edge get no border color.
            const skip: [2]i32 = if (translate and @hasDecl(@TypeOf(ctx.*), "inside_shape")) insideSpan(ctx.inside_shape(), m, py, area.x0, area.x1) else .{ area.x0, area.x0 };
            var px = area.x0;
            while (px < area.x1) : (px += 1) {
                if (px == skip[0] and skip[1] > skip[0]) {
                    px = skip[1] - 1;
                    continue;
                }
                var ccov: f32 = 1;
                if (cm) |mm| {
                    const cc = mm.at(px, py);
                    if (cc == 0) continue;
                    ccov = @as(f32, @floatFromInt(cc)) / 255;
                }
                var acc = [4]f32{ 0, 0, 0, 0 };
                var n: u32 = 0;
                const fx: f32 = @floatFromInt(px);
                const fy: f32 = @floatFromInt(py);
                if (translate and @hasDecl(@TypeOf(ctx.*), "outside")) {
                    // Pixels where no sample can be colored.
                    if (ctx.outside(fx - m[2], fy - m[5])) continue;
                }
                // Pixels whose samples all get the same color: the sum of
                // the 16 samples is known.
                const uniform: ?[4]f32 = if (translate and @hasDecl(@TypeOf(ctx.*), "uniformAt")) ctx.uniformAt(fx - m[2], fy - m[5]) else null;
                var sampled = true;
                if (uniform) |u| {
                    acc = u;
                    n = SS * SS;
                    sampled = false;
                } else if (@hasDecl(@TypeOf(ctx.*), "quick") and (translate or grid)) {
                    // The same from the samples' coordinates (which form a
                    // grid): corner boxes, where the pixel square can't be
                    // classified, sides of different colors and styles.
                    var xs: [SS]f32 = undefined;
                    var ys: [SS]f32 = undefined;
                    if (translate) {
                        for (ss_offsets, 0..) |o, k| {
                            xs[k] = fx + o - m[2];
                            ys[k] = fy + o - m[5];
                        }
                    } else {
                        // (Ascending, also under a mirroring scale.)
                        const g = sampleGrid(inv, fx, fy);
                        xs = g[0];
                        ys = g[1];
                        if (xs[0] > xs[SS - 1]) std.mem.reverse(f32, &xs);
                        if (ys[0] > ys[SS - 1]) std.mem.reverse(f32, &ys);
                    }
                    switch (ctx.quick(xs, ys)) {
                        .none => continue,
                        .sum => |u| {
                            acc = u;
                            n = SS * SS;
                            sampled = false;
                        },
                        .sample => {},
                    }
                }
                if (sampled) for (ss_offsets) |oy| for (ss_offsets) |ox| {
                    const s = if (translate) [2]f32{ fx + ox - m[2], fy + oy - m[5] } else apply(inv, fx + ox, fy + oy);
                    if (f(ctx, s[0], s[1])) |col| {
                        const a: f32 = @as(f32, @floatFromInt(col.a)) / 255;
                        acc[0] += @as(f32, @floatFromInt(col.r)) * a;
                        acc[1] += @as(f32, @floatFromInt(col.g)) * a;
                        acc[2] += @as(f32, @floatFromInt(col.b)) * a;
                        acc[3] += a;
                        n += 1;
                    }
                };
                if (n == 0) continue;
                const inv_n: f32 = 1.0 / @as(f32, SS * SS);
                const sa = acc[3] * inv_n * ccov;
                if (sa <= 0) continue;
                // Premultiplied source over destination.
                const i = t.idx(px, py);
                const d = t.px[i .. i + 4];
                inline for (0..3) |k| {
                    const sc = acc[k] * inv_n * ccov;
                    d[k] = toU8(sc + @as(f32, @floatFromInt(d[k])) * (1 - sa));
                }
                d[3] = toU8(sa * 255 + @as(f32, @floatFromInt(d[3])) * (1 - sa));
            }
        }
    }

    // ------------------------------------------------------------------
    // Shadows

    fn drawShadow(r: *Renderer, x: anytype) !void {
        const m = r.matrix();
        const sigma = x.blur / 2;
        const pad: i32 = @intFromFloat(@ceil(sigma * 3) + 2);
        const box = x.shape;
        if (!x.inset) {
            var sh = outsetRRect(box, x.spread);
            sh.rect.x += x.dx;
            sh.rect.y += x.dy;
            if (sh.rect.w <= 0 or sh.rect.h <= 0) return;
            const area = deviceBounds(m, sh.rect).outset(pad).intersect(r.clipBounds());
            if (area.empty()) return;
            // Painted only outside the border box.
            const outside: Shape = .{ .outside = .{ .rr = box, .bounds = .{ .x = -1e6, .y = -1e6, .w = 2e6, .h = 2e6 } } };
            if (sigma > 0) if (r.takePrepared(area)) |prepared| {
                var cols = prepared;
                defer cols.deinit(r.gpa);
                return r.blendMask(&cols, x.color, outside);
            };
            var mask = try r.coverageMask(if (sh.isRect()) .{ .rect = sh.rect } else .{ .rrect = sh }, area);
            defer r.gpa.free(mask.data);
            if (sigma > 0) {
                var cols = try blurMaskColumns(r.gpa, r.par(), &mask, sigma);
                defer cols.deinit(r.gpa);
                try r.blendMask(&cols, x.color, outside);
            } else try r.blendMask(&mask, x.color, outside);
        } else {
            // The shadow is the area of the padding box not covered by the
            // offset, spread-shrunk "hole".
            var hole = outsetRRect(box, -x.spread);
            hole.rect.x += x.dx;
            hole.rect.y += x.dy;
            const area = deviceBounds(m, box.rect).intersect(r.clipBounds());
            if (area.empty()) return;
            const big = area.outset(pad);
            var mask = try r.coverageMask(if (hole.isRect()) .{ .rect = hole.rect } else .{ .rrect = hole }, big);
            defer r.gpa.free(mask.data);
            for (mask.data) |*d| d.* = 255 - d.*;
            if (sigma > 0) try blurMask(r.gpa, r.par(), &mask, sigma);
            try r.blendMask(&mask, x.color, if (box.isRect()) .{ .rect = box.rect } else .{ .rrect = box });
        }
    }

    /// Coverage of `shape` (local) over device `area`.
    fn coverageMask(r: *Renderer, shape: Shape, area: IRect) !Mask {
        const job = try CoverageJob.init(r.gpa, r.matrix(), shape, area);
        r.forRows(area, &job);
        return .{ .bounds = area, .data = job.data };
    }

    /// Blends `color` through `mask`, restricted to `within` (local shape).
    fn blendMask(r: *Renderer, mask: anytype, color: Color, within: Shape) !void {
        const m = r.matrix();
        const t = r.target();
        const area = mask.bounds.intersect(r.clipBounds());
        if (area.empty()) return;
        const cm = r.clip();
        const inv = invert(m) orelse ident;
        const translate = isTranslate(m);
        t.dirty = t.dirty.unite(area);
        // Outside a shape (outer shadows): the rows' skipped runs, and bands
        // of equal work (the rows above and below the box hold most of it).
        var spans: ?[][2]i32 = null;
        defer if (spans) |sp| r.gpa.free(sp);
        if (translate and within == .outside) {
            const rr = within.outside.rr;
            const box_shape: Shape = if (rr.isRect()) .{ .rect = rr.rect } else .{ .rrect = rr };
            const sp = try r.gpa.alloc([2]i32, @intCast(area.y1 - area.y0));
            for (sp, 0..) |*e, i| e.* = insideSpan(box_shape, m, area.y0 + @as(i32, @intCast(i)), area.x0, area.x1);
            spans = sp;
        }
        const Job = struct {
            t: *Target,
            mask: @TypeOf(mask),
            color: Color,
            within: Shape,
            cm: ?*const Mask,
            m: Mat,
            inv: Mat,
            translate: bool,
            spans: ?[]const [2]i32,
            y0: i32,
            fn run(j: *const @This(), band: IRect) void {
                blendMaskRows(j.t, band, j.mask, j.color, j.within, j.cm, j.m, j.inv, j.translate, j.spans, j.y0);
            }
        };
        const job: Job = .{ .t = t, .mask = mask, .color = color, .within = within, .cm = cm, .m = m, .inv = inv, .translate = translate, .spans = spans, .y0 = area.y0 };
        if (spans) |sp| r.forRowsWeighted(area, sp, &job) else r.forRows(area, &job);
    }

    /// forRows() with bands of about equal work, a row's work being its
    /// pixels outside its skipped run.
    fn forRowsWeighted(r: *const Renderer, area: IRect, skips: []const [2]i32, job: anytype) void {
        const width: usize = @intCast(area.x1 - area.x0);
        var total: usize = 0;
        for (skips) |sk| total += width - @as(usize, @intCast(sk[1] - sk[0])) + 1;
        const io = r.io orelse return job.run(area);
        const n = @min(@min(r.threads, skips.len), total / (parallel_min_pixels / 16));
        if (n <= 1) return job.run(area);
        var g: std.Io.Group = .init;
        var y = area.y0;
        var acc: usize = 0;
        var k: usize = 1;
        var start = area.y0;
        for (skips) |sk| {
            acc += width - @as(usize, @intCast(sk[1] - sk[0])) + 1;
            y += 1;
            if (k < n and acc * n >= total * k) {
                g.async(io, @TypeOf(job.*).run, .{ job, IRect{ .x0 = area.x0, .y0 = start, .x1 = area.x1, .y1 = y } });
                start = y;
                k += 1;
            }
        }
        job.run(.{ .x0 = area.x0, .y0 = start, .x1 = area.x1, .y1 = area.y1 });
        g.await(io) catch {};
    }

    fn blendMaskRows(t: *Target, area: IRect, mask: anytype, color: Color, within: Shape, cm: ?*const Mask, m: Mat, inv: Mat, translate: bool, spans: ?[]const [2]i32, spans_y0: i32) void {
        var cache: BlendCache = .{};
        const grid = !translate and axisAligned(inv);
        var y = area.y0;
        while (y < area.y1) : (y += 1) {
            // Outside a shape: nothing where the shape fully covers a pixel.
            const skip: [2]i32 = if (spans) |sp| sp[@intCast(y - spans_y0)] else .{ area.x0, area.x0 };
            // Outside a shape: pixels whose squares don't reach its rect are
            // entirely outside it (classify() gives 1).
            const reach: [2]i32 = if (translate and within == .outside) rowLimits(.{ .rrect = within.outside.rr }, m, y, area.x0, area.x1, false) else .{ area.x0, area.x1 };
            var x = area.x0;
            while (x < area.x1) : (x += 1) {
                if (x == skip[0] and skip[1] > skip[0]) {
                    x = skip[1] - 1;
                    continue;
                }
                const mv = mask.at(x, y);
                if (mv == 0) continue;
                var cov = @as(f32, @floatFromInt(mv)) / 255;
                if (cm) |mm| cov *= @as(f32, @floatFromInt(mm.at(x, y))) / 255;
                if (cov <= 0) continue;
                const fx: f32 = @floatFromInt(x);
                const fy: f32 = @floatFromInt(y);
                var wc: f32 = undefined;
                if (x < reach[0] or x >= reach[1]) {
                    wc = 1;
                } else if (translate) {
                    const x0 = fx - m[2];
                    const y0 = fy - m[5];
                    if (within.classify(x0, y0, x0 + 1, y0 + 1)) |k| {
                        wc = k;
                    } else {
                        wc = @as(f32, @floatFromInt(within.hits(x0, y0))) / (SS * SS);
                    }
                } else {
                    wc = @as(f32, @floatFromInt(transformedHits(within, inv, grid, fx, fy))) / (SS * SS);
                }
                if (wc <= 0) continue;
                {
                    const i = t.idx(x, y);
                    cache.blend(t.px[i..][0..4], color, cov * wc);
                }
            }
        }
    }

    // ------------------------------------------------------------------
    // Text

    fn glyph(r: *Renderer, face: *fonts_mod.Face, g: c_int, size: f32, sub: u8) !GlyphBitmap {
        const key: GlyphKey = .{ .face = @intFromPtr(face), .glyph = g, .size_bits = @bitCast(size), .sub = sub };
        if (r.glyphs.get(key)) |b| return b;
        const bm = try rasterGlyph(r.gpa, face, g, size, sub);
        try r.glyphs.put(r.gpa, key, bm);
        return bm;
    }

    fn rasterGlyph(gpa: std.mem.Allocator, face: *fonts_mod.Face, g: c_int, size: f32, sub: u8) !GlyphBitmap {
        const scale = size / face.upem;
        const shift_x = @as(f32, @floatFromInt(sub)) / 4.0;
        var x0: c_int = 0;
        var y0: c_int = 0;
        var x1: c_int = 0;
        var y1: c_int = 0;
        tt.stbtt_GetGlyphBitmapBoxSubpixel(&face.info, g, scale, scale, shift_x, 0, &x0, &y0, &x1, &y1);
        const w = x1 - x0;
        const h = y1 - y0;
        const data = try gpa.alloc(u8, @intCast(@max(0, w * h)));
        if (w > 0 and h > 0) tt.stbtt_MakeGlyphBitmapSubpixel(&face.info, data.ptr, w, h, w, scale, scale, shift_x, 0, g);
        return .{ .w = w, .h = h, .xoff = x0, .yoff = y0, .data = data };
    }

    /// Rasterizes the glyphs the display list's text will need, in
    /// parallel, into the glyph cache (the same keys drawText() and
    /// drawBlurredText() compute).
    fn prerasterGlyphs(r: *Renderer, cmds: []const dl.Command, base: Mat) !void {
        const Pending = struct { face: *fonts_mod.Face, glyph: c_int, size: f32, sub: u8, bm: GlyphBitmap = undefined, err: bool = false };
        var pending: std.ArrayList(Pending) = .empty;
        defer pending.deinit(r.gpa);
        var seen: std.AutoHashMapUnmanaged(GlyphKey, void) = .empty;
        defer seen.deinit(r.gpa);
        var mats: std.ArrayList(Mat) = .empty;
        defer mats.deinit(r.gpa);
        try mats.append(r.gpa, base);
        for (cmds) |cmd| switch (cmd) {
            .push_transform => |pm| try mats.append(r.gpa, mul(mats.items[mats.items.len - 1], pm.m)),
            .pop_transform => {
                if (mats.items.len > 1) _ = mats.pop();
            },
            .text => |t| {
                const m = mats.items[mats.items.len - 1];
                const translate = isTranslate(m) or t.blur > 0;
                var x = t.x;
                for (t.text, t.advances, 0..) |cp, adv, i| {
                    defer x += adv;
                    if (cp == '\n' or cp == '\t' or cp == ' ' or cp == 0xA0) continue;
                    const fc = if (i < t.fonts.len) r.fonts.face(t.fonts[i]) else r.fonts.glyphFor(t.font, cp).face;
                    var gi = fc.glyphIndex(cp);
                    if (t.features.len > 0 and gi != 0) gi = r.fonts.applyFeatures(fc, gi, t.features);
                    if (gi == 0) continue;
                    var sub: u8 = 0;
                    if (translate) {
                        const dx = x + m[2];
                        const px = @floor(dx);
                        sub = @intFromFloat(@floor((dx - px) * 4));
                    }
                    const key: GlyphKey = .{ .face = @intFromPtr(fc), .glyph = gi, .size_bits = @bitCast(t.size), .sub = sub };
                    if (r.glyphs.contains(key)) continue;
                    const gop = try seen.getOrPut(r.gpa, key);
                    if (gop.found_existing) continue;
                    try pending.append(r.gpa, .{ .face = fc, .glyph = gi, .size = t.size, .sub = sub });
                }
            },
            else => {},
        };
        if (pending.items.len == 0) return;
        const Job = struct {
            gpa: std.mem.Allocator,
            items: []Pending,
            fn run(j: *const @This(), lo: usize, hi: usize) void {
                for (j.items[lo..hi]) |*p| {
                    p.bm = rasterGlyph(j.gpa, p.face, p.glyph, p.size, p.sub) catch {
                        p.err = true;
                        continue;
                    };
                }
            }
        };
        // A glyph costs about as much as a few thousand pixels.
        r.par().each(pending.items.len, &Job{ .gpa = r.gpa, .items = pending.items });
        for (pending.items) |p| {
            if (p.err) continue;
            try r.glyphs.put(r.gpa, .{ .face = @intFromPtr(p.face), .glyph = p.glyph, .size_bits = @bitCast(p.size), .sub = p.sub }, p.bm);
        }
    }

    pub fn drawText(r: *Renderer, t: anytype) !void {
        const m = r.matrix();
        const translate = isTranslate(m);
        // Text with a blur (shadows) is drawn into a mask first.
        if (t.blur > 0) return r.drawBlurredText(t);
        var x = t.x;
        for (t.text, t.advances, 0..) |cp, adv, i| {
            defer x += adv;
            if (cp == '\n' or cp == '\t' or cp == ' ' or cp == 0xA0) continue;
            const fc = if (i < t.fonts.len) r.fonts.face(t.fonts[i]) else r.fonts.glyphFor(t.font, cp).face;
            var gi = fc.glyphIndex(cp);
            if (t.features.len > 0 and gi != 0) gi = r.fonts.applyFeatures(fc, gi, t.features);
            if (gi == 0) continue;
            if (translate) {
                const dx = x + m[2];
                const px = @floor(dx);
                const sub: u8 = @intFromFloat(@floor((dx - px) * 4));
                const bm = try r.glyph(fc, gi, t.size, sub);
                const bx: i32 = @as(i32, @intFromFloat(px)) + bm.xoff;
                const by: i32 = @as(i32, @intFromFloat(@round(t.baseline + m[5]))) + bm.yoff;
                r.blitGlyph(bm, bx, by, t.color);
            } else {
                const bm = try r.glyph(fc, gi, t.size, 0);
                r.drawGlyphTransformed(bm, x, t.baseline, m, t.color);
            }
        }
    }

    fn blitGlyph(r: *Renderer, bm: GlyphBitmap, bx: i32, by: i32, color: Color) void {
        const t = r.target();
        const cm = r.clip();
        const cb = r.clipBounds();
        t.dirty = t.dirty.unite(.{ .x0 = bx, .y0 = by, .x1 = bx + bm.w, .y1 = by + bm.h });
        var yy: i32 = 0;
        while (yy < bm.h) : (yy += 1) {
            const y = by + yy;
            if (y < cb.y0 or y >= cb.y1) continue;
            var xx: i32 = 0;
            while (xx < bm.w) : (xx += 1) {
                const x = bx + xx;
                if (x < cb.x0 or x >= cb.x1) continue;
                const a = bm.data[@intCast(yy * bm.w + xx)];
                if (a == 0) continue;
                // Slight gamma boost approximates DirectWrite's darker text.
                var cov = r.gamma[a];
                if (cm) |mm| cov *= @as(f32, @floatFromInt(mm.at(x, y))) / 255;
                blendPixel(t, x, y, color, cov);
            }
        }
    }

    fn drawGlyphTransformed(r: *Renderer, bm: GlyphBitmap, gx: f32, baseline: f32, m: Mat, color: Color) void {
        if (bm.w <= 0 or bm.h <= 0) return;
        const local: RectF = .{ .x = gx + @as(f32, @floatFromInt(bm.xoff)), .y = baseline + @as(f32, @floatFromInt(bm.yoff)), .w = @floatFromInt(bm.w), .h = @floatFromInt(bm.h) };
        const area = deviceBounds(m, local).intersect(r.clipBounds());
        if (area.empty()) return;
        const inv = invert(m) orelse return;
        const t = r.target();
        const cm = r.clip();
        t.dirty = t.dirty.unite(area);
        var y = area.y0;
        while (y < area.y1) : (y += 1) {
            var x = area.x0;
            while (x < area.x1) : (x += 1) {
                const q = apply(inv, @as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5);
                const a = bilinearA8(bm, q[0] - local.x - 0.5, q[1] - local.y - 0.5);
                if (a <= 0) continue;
                var cov = std.math.pow(f32, a, 0.8);
                if (cm) |mm| cov *= @as(f32, @floatFromInt(mm.at(x, y))) / 255;
                blendPixel(t, x, y, color, cov);
            }
        }
    }

    /// The device area of a blurred text run's mask.
    fn blurredTextArea(t: anytype, m: Mat, clip_bounds: IRect) IRect {
        // Rough device bounds of the run.
        var width: f32 = 0;
        for (t.advances) |a| width += a;
        const sigma = t.blur / 2;
        const pad: i32 = @intFromFloat(@ceil(sigma * 3) + 2);
        const local: RectF = .{ .x = t.x - t.size, .y = t.baseline - t.size * 1.5, .w = width + 2 * t.size, .h = t.size * 2.5 };
        return deviceBounds(m, local).outset(pad).intersect(clip_bounds);
    }

    fn drawBlurredText(r: *Renderer, t: anytype) !void {
        const m = r.matrix();
        const sigma = t.blur / 2;
        const area = blurredTextArea(t, m, r.clipBounds());
        if (area.empty()) return;
        const w: usize = @intCast(area.x1 - area.x0);
        const h: usize = @intCast(area.y1 - area.y0);
        var mask: Mask = .{ .bounds = area, .data = try r.gpa.alloc(u8, w * h) };
        defer r.gpa.free(mask.data);
        fillBytes(mask.data, 0);
        var x = t.x;
        for (t.text, t.advances, 0..) |cp, adv, i| {
            defer x += adv;
            if (cp == '\n' or cp == '\t' or cp == ' ' or cp == 0xA0) continue;
            const fc = if (i < t.fonts.len) r.fonts.face(t.fonts[i]) else r.fonts.glyphFor(t.font, cp).face;
            var gi = fc.glyphIndex(cp);
            if (t.features.len > 0 and gi != 0) gi = r.fonts.applyFeatures(fc, gi, t.features);
            if (gi == 0) continue;
            const dx = x + m[2];
            const px = @floor(dx);
            const sub: u8 = @intFromFloat(@floor((dx - px) * 4));
            const bm = try r.glyph(fc, gi, t.size, sub);
            const bx: i32 = @as(i32, @intFromFloat(px)) + bm.xoff;
            const by: i32 = @as(i32, @intFromFloat(@round(t.baseline + m[5]))) + bm.yoff;
            var yy: i32 = 0;
            while (yy < bm.h) : (yy += 1) {
                var xx: i32 = 0;
                while (xx < bm.w) : (xx += 1) {
                    const gx = bx + xx;
                    const gy = by + yy;
                    if (gx < area.x0 or gy < area.y0 or gx >= area.x1 or gy >= area.y1) continue;
                    const idx = @as(usize, @intCast(gy - area.y0)) * w + @as(usize, @intCast(gx - area.x0));
                    mask.data[idx] = @max(mask.data[idx], bm.data[@intCast(yy * bm.w + xx)]);
                }
            }
        }
        try blurMask(r.gpa, r.par(), &mask, sigma);
        const tg = r.target();
        const cm = r.clip();
        tg.dirty = tg.dirty.unite(area);
        var yy = area.y0;
        while (yy < area.y1) : (yy += 1) {
            var xx = area.x0;
            while (xx < area.x1) : (xx += 1) {
                const mv = mask.at(xx, yy);
                if (mv == 0) continue;
                var cov = @as(f32, @floatFromInt(mv)) / 255;
                if (cm) |mm| cov *= @as(f32, @floatFromInt(mm.at(xx, yy))) / 255;
                blendPixel(tg, xx, yy, t.color, cov);
            }
        }
    }

    fn drawLine(r: *Renderer, x: anytype) !void {
        const y = @round(x.y);
        const th = x.thickness;
        switch (x.style) {
            .dotted => {
                var px = x.x0;
                while (px < x.x1) : (px += th * 2) {
                    try r.fill(.{ .rect = .{ .x = px, .y = y, .w = @min(th, x.x1 - px), .h = th } }, .{ .solid = x.color });
                }
            },
            .dashed => {
                var px = x.x0;
                while (px < x.x1) : (px += th * 6) {
                    try r.fill(.{ .rect = .{ .x = px, .y = y, .w = @min(th * 3, x.x1 - px), .h = th } }, .{ .solid = x.color });
                }
            },
            .double => {
                try r.fill(.{ .rect = .{ .x = x.x0, .y = y, .w = x.x1 - x.x0, .h = th } }, .{ .solid = x.color });
                try r.fill(.{ .rect = .{ .x = x.x0, .y = y + 2 * th, .w = x.x1 - x.x0, .h = th } }, .{ .solid = x.color });
            },
            .wavy => {
                // A zig-zag polygon approximating the wave.
                const amp = @max(1, th) * 1.5;
                const period = amp * 4;
                var px = x.x0;
                while (px < x.x1) : (px += period / 2) {
                    const up = @mod(@floor((px - x.x0) / (period / 2)), 2) == 0;
                    const y0 = if (up) y + amp else y - amp;
                    const y1 = if (up) y - amp else y + amp;
                    const x1 = @min(px + period / 2, x.x1);
                    const pts = [_][2]f32{ .{ px, y0 }, .{ x1, y1 }, .{ x1, y1 + th }, .{ px, y0 + th } };
                    try r.fill(.{ .polygon = .{ .pts = &pts } }, .{ .solid = x.color });
                }
            },
            .solid => try r.fill(.{ .rect = .{ .x = x.x0, .y = y, .w = x.x1 - x.x0, .h = th } }, .{ .solid = x.color }),
        }
    }

    // ------------------------------------------------------------------
    // Markers and native controls

    fn fillColor(r: *Renderer, shape: Shape, col: Color) !void {
        try r.fill(shape, .{ .solid = col });
    }

    fn fillRRect(r: *Renderer, rc: RectF, radius: f32, col: Color) !void {
        const rad = @min(radius, @min(rc.w, rc.h) / 2);
        try r.fill(.{ .rrect = .{ .rect = rc, .radii = @splat(.{ rad, rad }) } }, .{ .solid = col });
    }

    /// Fills the first `w` px of a pill-shaped track (clipped to its
    /// rounded shape: the left end is round, the cut is straight).
    fn fillTrackPart(r: *Renderer, track: RectF, w: f32, col: Color) !void {
        if (w <= 0) return;
        const rad = @min(track.h / 2, track.w / 2);
        const cut = @min(w, track.w);
        // Right corners only round where the cut reaches the track's end cap.
        const right = @max(0, rad - (track.w - cut));
        const ry = if (right > 0) @sqrt(@max(0, rad * rad - (rad - right) * (rad - right))) else 0;
        _ = ry;
        const shape: RRect = .{ .rect = .{ .x = track.x, .y = track.y, .w = cut, .h = track.h }, .radii = .{ .{ rad, rad }, .{ right, @min(right, track.h / 2) }, .{ right, @min(right, track.h / 2) }, .{ rad, rad } } };
        try r.fill(.{ .rrect = shape }, .{ .solid = col });
    }

    fn strokeRRect(r: *Renderer, rc: RectF, radius: f32, width: f32, col: Color) !void {
        const rad = @min(radius, @min(rc.w, rc.h) / 2);
        const outer: RRect = .{ .rect = rc, .radii = @splat(.{ rad, rad }) };
        const inner = insetRRect(outer, width, width, width, width);
        try r.fill(.{ .ring = .{ .outer = outer, .inner = inner } }, .{ .solid = col });
    }

    fn fillEllipse(r: *Renderer, rc: RectF, col: Color) !void {
        try r.fill(.{ .ellipse = .{ .cx = rc.x + rc.w / 2, .cy = rc.y + rc.h / 2, .rx = rc.w / 2, .ry = rc.h / 2 } }, .{ .solid = col });
    }

    fn fillPolygon(r: *Renderer, pts: []const [2]f32, col: Color) !void {
        try r.fill(.{ .polygon = .{ .pts = pts } }, .{ .solid = col });
    }

    fn drawMarker(r: *Renderer, rc: RectF, kind: dl.MarkerKind, color: Color) !void {
        switch (kind) {
            .disc => try r.fillEllipse(rc, color),
            .circle => {
                const outer: RRect = .{ .rect = rc, .radii = @splat(.{ rc.w / 2, rc.h / 2 }) };
                const inner = insetRRect(outer, 1, 1, 1, 1);
                try r.fill(.{ .ring = .{ .outer = outer, .inner = inner } }, .{ .solid = color });
            },
            .square => try r.fill(.{ .rect = rc }, .{ .solid = color }),
            .disclosure_closed => {
                const pts = [_][2]f32{ .{ rc.x, rc.y }, .{ rc.x + rc.w * 0.866, rc.y + rc.h / 2 }, .{ rc.x, rc.y + rc.h } };
                try r.fillPolygon(&pts, color);
            },
            .disclosure_open => {
                const pts = [_][2]f32{ .{ rc.x, rc.y }, .{ rc.x + rc.w, rc.y }, .{ rc.x + rc.w / 2, rc.y + rc.h * 0.866 } };
                try r.fillPolygon(&pts, color);
            },
        }
    }

    /// Native control look (Chromium's "refreshed" controls on Windows, light theme).
    fn drawControl(r: *Renderer, ctl: anytype) !void {
        const rc: RectF = ctl.rect;
        const border = if (ctl.disabled) Color.rgba(118, 118, 118, 77) else Color.rgb(118, 118, 118);
        const accent = ctl.accent orelse Color.rgb(0, 117, 255);
        switch (ctl.kind) {
            .text_field, .textarea, .list_box => {
                if (ctl.dark) {
                    try r.fillRRect(rc, 2, Color.rgb(59, 59, 59));
                    try r.strokeRRect(rc, 2, 1, Color.rgb(133, 133, 133));
                } else {
                    try r.fillRRect(rc, 2, if (ctl.disabled) Color.rgba(250, 250, 250, 255) else Color.white);
                    try r.strokeRRect(rc, 2, 1, border);
                }
                if (ctl.resizer) {
                    // Chromium's resize grip: two diagonal lines.
                    const grip = Color.rgb(102, 102, 102);
                    const rx = rc.x + rc.w;
                    const by = rc.y + rc.h;
                    for (0..7) |k| {
                        const fk: f32 = @floatFromInt(k);
                        try r.fill(.{ .rect = .{ .x = rx - 10 + fk, .y = by - 4 - fk, .w = 1, .h = 1 } }, .{ .solid = grip });
                        if (k < 3) try r.fill(.{ .rect = .{ .x = rx - 6 + fk, .y = by - 4 - fk, .w = 1, .h = 1 } }, .{ .solid = grip });
                    }
                }
            },
            .select_menu, .select_arrow => {
                if (ctl.kind == .select_menu) {
                    try r.fillRRect(rc, 2, Color.white);
                    try r.strokeRRect(rc, 2, 1, border);
                }
                const cx = rc.x + rc.w - 8.25;
                const cy = rc.y + rc.h / 2;
                const arrow = if (ctl.disabled) Color.rgba(16, 16, 16, 77) else Color.rgb(16, 16, 16);
                const pts = [_][2]f32{ .{ cx - 4.6, cy - 1.6 }, .{ cx - 3.3, cy - 2.9 }, .{ cx, cy + 0.4 }, .{ cx + 3.3, cy - 2.9 }, .{ cx + 4.6, cy - 1.6 }, .{ cx, cy + 3.0 } };
                try r.fillPolygon(&pts, arrow);
            },
            .button => {
                if (ctl.dark) {
                    try r.fillRRect(rc, 3, Color.rgb(107, 107, 107));
                    return;
                }
                const bg = if (ctl.disabled) Color.rgba(239, 239, 239, 77) else Color.rgb(239, 239, 239);
                try r.fillRRect(rc, 3, bg);
                try r.strokeRRect(rc, 3, 1, border);
            },
            .color_well => {
                try r.fillRRect(rc, 2, Color.rgb(239, 239, 239));
                try r.strokeRRect(rc, 2, 1, border);
                try r.fill(.{ .rect = .{ .x = rc.x + 8, .y = rc.y + 6, .w = @max(0, rc.w - 16), .h = @max(0, rc.h - 12) } }, .{ .solid = Color.black });
            },
            .range => {
                // An 8px rounded track filled with the accent color up to
                // the 16px thumb.
                const track: RectF = .{ .x = rc.x + 1, .y = rc.y + rc.h / 2 - 4, .w = @max(0, rc.w - 2), .h = 8 };
                const track_bg = if (ctl.dark) Color.rgb(59, 59, 59) else Color.rgb(239, 239, 239);
                const track_border = if (ctl.dark) Color.rgb(133, 133, 133) else Color.rgb(178, 178, 178);
                try r.fillRRect(track, 4, track_bg);
                try r.strokeRRect(track, 4, 1, track_border);
                const frac = ctl.value orelse 0.5;
                const cx = rc.x + 8 + @max(0, rc.w - 16) * frac;
                try r.fillTrackPart(track, cx - track.x, accent);
                try r.fillEllipse(.{ .x = cx - 8, .y = rc.y + rc.h / 2 - 8, .w = 16, .h = 16 }, accent);
            },
            .checkbox => {
                // The glyph is centered in a larger box.
                const box: RectF = .{ .x = rc.x + @max(0, (rc.w - 13) / 2), .y = rc.y + @max(0, (rc.h - 13) / 2), .w = 13, .h = 13 };
                if (ctl.checked) {
                    try r.fillRRect(box, 2, accent);
                    const pts = [_][2]f32{ .{ box.x + 2.5, box.y + 6.5 }, .{ box.x + 4, box.y + 5 }, .{ box.x + 5.5, box.y + 7 }, .{ box.x + 10, box.y + 2.5 }, .{ box.x + 11.5, box.y + 4 }, .{ box.x + 5.5, box.y + 10 } };
                    try r.fillPolygon(&pts, Color.white);
                } else {
                    try r.fillRRect(box, 2, Color.white);
                    try r.strokeRRect(box, 2, 1, border);
                }
            },
            .radio => {
                // The glyph is centered in a larger box.
                const box: RectF = .{ .x = rc.x + @max(0, (rc.w - 13) / 2), .y = rc.y + @max(0, (rc.h - 13) / 2), .w = 13, .h = 13 };
                if (ctl.checked) {
                    // A thin accent ring, a white gap and an accent dot.
                    try r.fillEllipse(box, accent);
                    try r.fillEllipse(.{ .x = box.x + 1.25, .y = box.y + 1.25, .w = 10.5, .h = 10.5 }, Color.white);
                    try r.fillEllipse(.{ .x = box.x + 2.25, .y = box.y + 2.25, .w = 8.5, .h = 8.5 }, accent);
                } else {
                    try r.fillEllipse(box, border);
                    try r.fillEllipse(.{ .x = box.x + 1, .y = box.y + 1, .w = 11, .h = 11 }, Color.white);
                }
            },
            .progress, .meter => {
                const track: RectF = .{ .x = rc.x, .y = rc.y + rc.h * 0.25, .w = rc.w, .h = rc.h * 0.5 };
                try r.fillRRect(track, track.h / 2, if (ctl.dark) Color.rgb(59, 59, 59) else Color.rgb(239, 239, 239));
                try r.strokeRRect(track, track.h / 2, 1, if (ctl.dark) Color.rgb(133, 133, 133) else Color.rgb(178, 178, 178));
                if (ctl.value) |val| {
                    const fill_color = if (ctl.kind == .progress) accent else switch (ctl.meter_level) {
                        0 => Color.rgb(16, 124, 16),
                        1 => Color.rgb(255, 185, 0),
                        else => Color.rgb(209, 52, 56),
                    };
                    const fw = track.w * val;
                    if (fw > 0) try r.fillTrackPart(track, fw, fill_color);
                } else if (ctl.kind == .progress) {
                    // Indeterminate: the animated bar at its start (a fifth
                    // of the track at the left end).
                    try r.fillTrackPart(track, track.w * 0.2, accent);
                }
            },
        }
    }
};

// ----------------------------------------------------------------------
// Border image tiling

const TileAxis = struct {
    /// Tile length in destination px, the offset of the first tile and the
    /// spacing between tiles.
    tile: f32,
    offset: f32 = 0,
    gap: f32 = 0,
    stretch: bool = false,

    /// Fraction (0..1) within the source slice for destination offset `p`.
    fn map(t: TileAxis, p: f32) ?f32 {
        if (t.stretch) return std.math.clamp(p / t.tile, 0, 0.9999);
        const period = t.tile + t.gap;
        if (period <= 0) return null;
        const rel = @mod(p - t.offset, period);
        if (rel >= t.tile) return null;
        return std.math.clamp(rel / t.tile, 0, 0.9999);
    }
};

fn tileAxis(mode: v.ImageRepeat, dest: f32, tile_in: f32, middle: bool) TileAxis {
    if (!middle or mode == .stretch or tile_in <= 0) return .{ .tile = dest, .stretch = true };
    switch (mode) {
        .repeat => {
            // One tile is centered in the area.
            return .{ .tile = tile_in, .offset = @mod(dest / 2 - tile_in / 2, tile_in) };
        },
        .round => {
            const n = @max(1, @round(dest / tile_in));
            return .{ .tile = dest / n };
        },
        .space => {
            const n = @floor(dest / tile_in);
            if (n < 1) return .{ .tile = tile_in, .offset = dest, .gap = 0 };
            const gap = (dest - n * tile_in) / (n + 1);
            return .{ .tile = tile_in, .offset = gap, .gap = gap };
        },
        .stretch => return .{ .tile = dest, .stretch = true },
    }
}

// ----------------------------------------------------------------------
// Border coloring

/// For borders whose sides with a width are all solid in one color (every
/// sample between the edges gets that color): the 16-sample sum fillFn()
/// accumulates for such a pixel, added up in the same order.
fn uniformBorderSum(sides: [4]dl.BorderSide) ?[4]f32 {
    var col: ?Color = null;
    for (sides) |sd| {
        if (sd.width <= 0) continue;
        if (sd.style != .solid) return null;
        if (col) |cc| {
            if (@as(u32, @bitCast(cc)) != @as(u32, @bitCast(sd.color))) return null;
        } else col = sd.color;
    }
    const cc = col orelse return null;
    var acc = [4]f32{ 0, 0, 0, 0 };
    for (0..SS * SS) |_| {
        const a: f32 = @as(f32, @floatFromInt(cc.a)) / 255;
        acc[0] += @as(f32, @floatFromInt(cc.r)) * a;
        acc[1] += @as(f32, @floatFromInt(cc.g)) * a;
        acc[2] += @as(f32, @floatFromInt(cc.b)) * a;
        acc[3] += a;
    }
    return acc;
}

const BorderCtx = struct {
    outer: RRect,
    inner: RRect,
    w: [4]f32,
    sides: [4]dl.BorderSide,
    d_outer: RRect,
    d_inner: RRect,
    mid: RRect,
    uniform: ?[4]f32 = null,
    /// Per side: the colors of inset, outset, groove and ridge borders
    /// (outer and inner half), and the dash or dot period.
    shade: [4][2]Color = undefined,
    period: [4]f32 = undefined,
    /// Per side and half: what n samples of its color add up to (as
    /// fillFnRows() adds them, one by one), for n = 0..SS*SS.
    sums: [4][2][SS * SS + 1][4]f32 = undefined,

    fn prepare(b: *BorderCtx) void {
        const rc = b.outer.rect;
        for (b.sides, 0..) |s, i| {
            const horizontal = i == 0 or i == 2;
            const len = if (horizontal) rc.w else rc.h;
            const wd = s.width;
            b.shade[i] = .{ s.color, s.color };
            switch (s.style) {
                .groove, .ridge, .inset, .outset => b.shade[i] = .{
                    dl.borderSideColorEx(s.style, i, false, s.color, s.legacy_shading),
                    dl.borderSideColorEx(s.style, i, true, s.color, s.legacy_shading),
                },
                .dashed => {
                    const dash: f32 = if (wd < 3) 3 * wd else 2 * wd;
                    const gap0: f32 = if (wd < 3) 2 * wd else wd;
                    b.period[i] = dash + bestDashGap(len, dash, gap0);
                },
                .dotted => {
                    if (wd <= 3) {
                        const l = if (horizontal) len else len + 1;
                        b.period[i] = bestDashGap(l, wd, wd) + wd - 0.01;
                    } else b.period[i] = wd + bestDashGap(len, wd, wd);
                },
                else => {},
            }
            for (b.shade[i], 0..) |col, half| {
                var acc = [4]f32{ 0, 0, 0, 0 };
                b.sums[i][half][0] = acc;
                for (1..SS * SS + 1) |n| {
                    const a: f32 = @as(f32, @floatFromInt(col.a)) / 255;
                    acc[0] += @as(f32, @floatFromInt(col.r)) * a;
                    acc[1] += @as(f32, @floatFromInt(col.g)) * a;
                    acc[2] += @as(f32, @floatFromInt(col.b)) * a;
                    acc[3] += a;
                    b.sums[i][half][n] = acc;
                }
            }
        }
    }

    /// The side colorAt() picks for every sample of a pixel (`xs`, `ys`:
    /// the sample coordinates, ascending), when one side's largest
    /// relative distance over the pixel is below every other side's
    /// smallest. Each side's distance follows one coordinate only, growing
    /// or shrinking with it (also as rounded), so the outermost samples
    /// bound it.
    fn ownerAll(b: *const BorderCtx, xs: [SS]f32, ys: [SS]f32) ?usize {
        const rc = b.outer.rect;
        const xl = xs[0];
        const xh = xs[SS - 1];
        const yl = ys[0];
        const yh = ys[SS - 1];
        // Per side: its smallest and largest distance.
        const dist = [4][2]f32{
            .{ yl - rc.y, yh - rc.y },
            .{ rc.x + rc.w - xh, rc.x + rc.w - xl },
            .{ rc.y + rc.h - yh, rc.y + rc.h - yl },
            .{ xl - rc.x, xh - rc.x },
        };
        var lo: [4]f32 = undefined;
        var k: usize = 4;
        var k_hi: f32 = std.math.floatMax(f32);
        for (0..4) |i| {
            if (b.sides[i].width <= 0) continue;
            lo[i] = dist[i][0] / b.sides[i].width;
            const hi = dist[i][1] / b.sides[i].width;
            if (hi < k_hi) {
                k_hi = hi;
                k = i;
            }
        }
        if (k == 4) return null;
        for (0..4) |i| {
            if (i == k or b.sides[i].width <= 0) continue;
            if (!(k_hi < lo[i])) return null;
        }
        return k;
    }

    /// Whether a dashed or dotted side is painted at `pos` along it; null
    /// for round dots (wider than 3px), which also depend on the position
    /// across the side.
    fn dashAt(b: *const BorderCtx, side: usize, pos: f32) ?bool {
        const s = b.sides[side];
        const horizontal = side == 0 or side == 2;
        const rc = b.outer.rect;
        const len = if (horizontal) rc.w else rc.h;
        const wd = s.width;
        if (s.style == .dashed) {
            const dash: f32 = if (wd < 3) 3 * wd else 2 * wd;
            if (len <= 2 * dash) return true;
            return @mod(pos, b.period[side]) < dash;
        }
        // Dotted. Thin dots are crisp squares placed like Blink's
        // (measured against Edge): spacing from SelectBestDashGap,
        // positions rounded up along horizontal sides and down
        // (over one extra pixel of length) along vertical ones.
        if (wd <= 1.5) {
            const off = @floor(pos);
            return off == 0 or @mod(off, 2) == 1;
        }
        if (wd <= 3) {
            const period = b.period[side];
            if (period <= 0) return true;
            const k0 = @floor(pos / period);
            var k = @max(0, k0 - 1);
            while (k <= k0 + 1) : (k += 1) {
                const start = if (horizontal) @ceil(k * period) else @floor(k * period);
                if (start + wd > len + 0.01) break;
                if (pos >= start and pos < start + wd) return true;
            }
            return false;
        }
        return null;
    }

    /// For a pixel with sample coordinates `xs` and `ys` (ascending):
    /// `.none` when colorAt() is null for all its samples, `.sum` (what
    /// fillFnRows() would add up) when the samples it isn't null for all
    /// get one color, else `.sample`.
    fn quick(b: *const BorderCtx, xs: [SS]f32, ys: [SS]f32) union(enum) { none, sum: [4]f32, sample } {
        const xl = xs[0];
        const xh = xs[SS - 1];
        const yl = ys[0];
        const yh = ys[SS - 1];
        const o = rrectAll(b.outer, xl, xh, yl, yh);
        if (o) |all| if (!all) return .none;
        const i = rrectAll(b.inner, xl, xh, yl, yh);
        if (i) |all| if (all) return .none;
        if (o == null or i == null) return .sample;
        // Every sample lies between the edges.
        if (b.uniform) |u| return .{ .sum = u };
        const k = b.ownerAll(xs, ys) orelse return .sample;
        const s = b.sides[k];
        if (b.w[k] <= 0) return .none;
        var half: usize = 0;
        var n: usize = SS * SS;
        switch (s.style) {
            .none, .hidden => return .none,
            .solid, .inset, .outset => {},
            .groove, .ridge => half = @intFromBool(rrectAll(b.mid, xl, xh, yl, yh) orelse return .sample),
            .double => if (s.width >= 3) {
                // Painted outside d_outer and inside d_inner.
                const dout = rrectAll(b.d_outer, xl, xh, yl, yh);
                const din = rrectAll(b.d_inner, xl, xh, yl, yh);
                const painted = (if (dout) |all| !all else false) or (if (din) |all| all else false);
                if (!painted) return if (dout != null and din != null) .none else .sample;
            },
            .dashed, .dotted => {
                const horizontal = k == 0 or k == 2;
                const rc = b.outer.rect;
                n = 0;
                for (if (horizontal) xs else ys) |coord| {
                    const pos = if (horizontal) coord - rc.x else coord - rc.y;
                    if (b.dashAt(k, pos) orelse return .sample) n += SS;
                }
                if (n == 0) return .none;
            },
        }
        return .{ .sum = b.sums[k][half][n] };
    }

    /// The sample sum of a pixel square (local, at x0, y0) lying entirely
    /// between the outer and inner edges of a uniform border.
    fn uniformAt(b: *const BorderCtx, x0: f32, y0: f32) ?[4]f32 {
        const u = b.uniform orelse return null;
        const ko = classifyRRect(b.outer, x0, y0, x0 + 1, y0 + 1) orelse return null;
        if (ko != 1) return null;
        const ki = classifyRRect(b.inner, x0, y0, x0 + 1, y0 + 1) orelse return null;
        if (ki != 0) return null;
        return u;
    }

    /// The inner edge as a shape (pixels entirely inside it are not painted).
    fn inside_shape(b: *const BorderCtx) Shape {
        return if (b.inner.isRect()) .{ .rect = b.inner.rect } else .{ .rrect = b.inner };
    }

    /// The local pixel square at (x0, y0) lies entirely inside the inner
    /// edge or outside the outer one (colorAt is null for all its samples).
    fn outside(b: *const BorderCtx, x0: f32, y0: f32) bool {
        const ki = classifyRRect(b.inner, x0, y0, x0 + 1, y0 + 1);
        if (ki != null and ki.? == 1) return true;
        const ko = classifyRRect(b.outer, x0, y0, x0 + 1, y0 + 1);
        return ko != null and ko.? == 0;
    }

    fn colorAt(b: *const BorderCtx, x: f32, y: f32) ?Color {
        if (!rrectContains(b.outer, x, y) or rrectContains(b.inner, x, y)) return null;
        const rc = b.outer.rect;
        // The owning side: smallest distance to the outer edge relative to
        // the side's width (corners split along outer-to-inner diagonals).
        const dist = [4]f32{ y - rc.y, rc.x + rc.w - x, rc.y + rc.h - y, x - rc.x };
        var best: usize = 4;
        var best_v: f32 = std.math.floatMax(f32);
        for (0..4) |i| {
            if (b.sides[i].width <= 0) continue;
            const val = dist[i] / b.sides[i].width;
            if (val < best_v) {
                best_v = val;
                best = i;
            }
        }
        if (best == 4) return null;
        const s = b.sides[best];
        if (b.w[best] <= 0) return null;
        switch (s.style) {
            .none, .hidden => return null,
            .double => {
                if (s.width < 3) return s.color;
                const in_outer_band = !rrectContains(b.d_outer, x, y);
                const in_inner_band = rrectContains(b.d_inner, x, y);
                return if (in_outer_band or in_inner_band) s.color else null;
            },
            // (The shaded colors and dash periods: prepare().)
            .groove, .ridge => return b.shade[best][@intFromBool(rrectContains(b.mid, x, y))],
            .inset, .outset => return b.shade[best][0],
            .dashed, .dotted => {
                const horizontal = best == 0 or best == 2;
                const pos = if (horizontal) x - rc.x else y - rc.y;
                const wd = s.width;
                if (b.dashAt(best, pos)) |on| return if (on) s.color else null;
                // Round dots.
                const period = b.period[best];
                const k = @floor(pos / period);
                const center = k * period + wd / 2;
                const across = dist[best] - wd / 2;
                const along = pos - center;
                return if (along * along + across * across <= wd * wd / 4) s.color else null;
            },
            .solid => return s.color,
        }
    }
};

/// Blink's SelectBestDashGap for an open path.
fn bestDashGap(len: f32, dash: f32, gap: f32) f32 {
    const available = len + gap;
    const min_dashes = @floor(available / (dash + gap));
    const max_dashes = min_dashes + 1;
    const min_gaps = min_dashes - 1;
    const max_gaps = max_dashes - 1;
    const min_gap = if (min_gaps > 0) (len - min_dashes * dash) / min_gaps else gap;
    const max_gap = if (max_gaps > 0) (len - max_dashes * dash) / max_gaps else gap;
    return if (max_gap <= 0 or @abs(min_gap - gap) < @abs(max_gap - gap)) min_gap else max_gap;
}

fn insetRRect(r: RRect, t: f32, rt: f32, b: f32, l: f32) RRect {
    const sub = struct {
        fn f(x: f32, d: f32) f32 {
            return @max(0, x - d);
        }
    }.f;
    var out: RRect = .{
        .rect = .{ .x = r.rect.x + l, .y = r.rect.y + t, .w = @max(0, r.rect.w - l - rt), .h = @max(0, r.rect.h - t - b) },
        .radii = .{
            .{ sub(r.radii[0][0], l), sub(r.radii[0][1], t) },
            .{ sub(r.radii[1][0], rt), sub(r.radii[1][1], t) },
            .{ sub(r.radii[2][0], rt), sub(r.radii[2][1], b) },
            .{ sub(r.radii[3][0], l), sub(r.radii[3][1], b) },
        },
    };
    for (&out.radii) |*cr| if (cr[0] <= 0 or cr[1] <= 0) {
        cr.* = .{ 0, 0 };
    };
    return out;
}

/// Grows (or shrinks, for negative `d`) a rounded rect; non-zero radii
/// grow with it (box-shadow spread).
fn outsetRRect(r: RRect, d: f32) RRect {
    var out: RRect = .{ .rect = .{ .x = r.rect.x - d, .y = r.rect.y - d, .w = r.rect.w + 2 * d, .h = r.rect.h + 2 * d }, .radii = r.radii };
    if (out.rect.w < 0 or out.rect.h < 0) {
        out.rect.w = @max(0, out.rect.w);
        out.rect.h = @max(0, out.rect.h);
    }
    for (&out.radii) |*cr| if (cr[0] > 0 and cr[1] > 0) {
        cr[0] = @max(0, cr[0] + d);
        cr[1] = @max(0, cr[1] + d);
    };
    return out;
}

// ----------------------------------------------------------------------
// Pixel helpers

fn toU8(x: f32) u8 {
    return @intFromFloat(std.math.clamp(@round(x), 0, 255));
}

/// Blends an unpremultiplied color with coverage into a premultiplied target.
fn blendPixel(t: *Target, x: i32, y: i32, color: Color, cov: f32) void {
    if (x < t.ox or y < t.oy or x >= t.ox + @as(i32, @intCast(t.w)) or y >= t.oy + @as(i32, @intCast(t.h))) return;
    const a = std.math.clamp(cov, 0, 1) * @as(f32, @floatFromInt(color.a)) / 255.0;
    if (a <= 0) return;
    const i = t.idx(x, y);
    const p = t.px[i .. i + 4];
    p[0] = toU8(@as(f32, @floatFromInt(color.r)) * a + @as(f32, @floatFromInt(p[0])) * (1 - a));
    p[1] = toU8(@as(f32, @floatFromInt(color.g)) * a + @as(f32, @floatFromInt(p[1])) * (1 - a));
    p[2] = toU8(@as(f32, @floatFromInt(color.b)) * a + @as(f32, @floatFromInt(p[2])) * (1 - a));
    p[3] = toU8(255 * a + @as(f32, @floatFromInt(p[3])) * (1 - a));
}

/// Composites premultiplied `s` (scaled by `k`) onto premultiplied `d`.
fn compositePixel(d: []u8, s: []const u8, k: f32, mode: v.BlendMode) void {
    var src: [4]f32 = undefined;
    var dst: [4]f32 = undefined;
    for (0..4) |i| {
        src[i] = @as(f32, @floatFromInt(s[i])) / 255 * k;
        dst[i] = @as(f32, @floatFromInt(d[i])) / 255;
    }
    const as = src[3];
    const ab = dst[3];
    var out: [4]f32 = undefined;
    switch (mode) {
        .normal => {
            for (0..4) |i| out[i] = src[i] + dst[i] * (1 - as);
        },
        .plus_lighter => {
            for (0..4) |i| out[i] = @min(1, src[i] + dst[i]);
        },
        else => {
            const cs = unpremul(src);
            const cb = unpremul(dst);
            const bl = blendColor(mode, cb, cs);
            for (0..3) |i| out[i] = src[i] * (1 - ab) + dst[i] * (1 - as) + as * ab * bl[i];
            out[3] = as + ab * (1 - as);
        },
    }
    for (0..4) |i| d[i] = toU8(out[i] * 255);
}

fn unpremul(p: [4]f32) [3]f32 {
    if (p[3] <= 0) return .{ 0, 0, 0 };
    return .{ @min(1, p[0] / p[3]), @min(1, p[1] / p[3]), @min(1, p[2] / p[3]) };
}

fn lum(cc: [3]f32) f32 {
    return 0.3 * cc[0] + 0.59 * cc[1] + 0.11 * cc[2];
}

fn clipColor(cc: [3]f32) [3]f32 {
    const l = lum(cc);
    const n = @min(cc[0], @min(cc[1], cc[2]));
    const x = @max(cc[0], @max(cc[1], cc[2]));
    var out = cc;
    if (n < 0) for (&out) |*o| {
        o.* = l + (o.* - l) * l / (l - n);
    };
    if (x > 1) for (&out) |*o| {
        o.* = l + (o.* - l) * (1 - l) / (x - l);
    };
    return out;
}

fn setLum(cc: [3]f32, l: f32) [3]f32 {
    const d = l - lum(cc);
    return clipColor(.{ cc[0] + d, cc[1] + d, cc[2] + d });
}

fn sat(cc: [3]f32) f32 {
    return @max(cc[0], @max(cc[1], cc[2])) - @min(cc[0], @min(cc[1], cc[2]));
}

fn setSat(cc: [3]f32, s: f32) [3]f32 {
    const mx = @max(cc[0], @max(cc[1], cc[2]));
    const mn = @min(cc[0], @min(cc[1], cc[2]));
    var out: [3]f32 = undefined;
    for (0..3) |i| {
        out[i] = if (mx > mn) (cc[i] - mn) * s / (mx - mn) else 0;
    }
    return out;
}

/// The mixing function B(Cb, Cs) of the Compositing spec.
fn blendColor(mode: v.BlendMode, cb: [3]f32, cs: [3]f32) [3]f32 {
    switch (mode) {
        .hue => return setLum(setSat(cs, sat(cb)), lum(cb)),
        .saturation => return setLum(setSat(cb, sat(cs)), lum(cb)),
        .color => return setLum(cs, lum(cb)),
        .luminosity => return setLum(cb, lum(cs)),
        else => {},
    }
    var out: [3]f32 = undefined;
    for (0..3) |i| {
        const b = cb[i];
        const s = cs[i];
        out[i] = switch (mode) {
            .multiply => b * s,
            .screen => b + s - b * s,
            .overlay => hardLight(s, b),
            .darken => @min(b, s),
            .lighten => @max(b, s),
            .color_dodge => if (b == 0) 0 else if (s >= 1) 1 else @min(1, b / (1 - s)),
            .color_burn => if (b >= 1) 1 else if (s <= 0) 0 else 1 - @min(1, (1 - b) / s),
            .hard_light => hardLight(b, s),
            .soft_light => blk: {
                if (s <= 0.5) break :blk b - (1 - 2 * s) * b * (1 - b);
                const d = if (b <= 0.25) ((16 * b - 12) * b + 4) * b else @sqrt(b);
                break :blk b + (2 * s - 1) * (d - b);
            },
            .difference => @abs(b - s),
            .exclusion => b + s - 2 * b * s,
            else => s,
        };
    }
    return out;
}

fn hardLight(b: f32, s: f32) f32 {
    if (s <= 0.5) return b * 2 * s;
    const s2 = 2 * s - 1;
    return b + s2 - b * s2;
}

fn copyRegion(dst: *Target, src: *const Target, r: IRect) void {
    if (r.empty()) return;
    var y = r.y0;
    while (y < r.y1) : (y += 1) {
        const si = src.idx(r.x0, y);
        const di = dst.idx(r.x0, y);
        const n = @as(usize, @intCast(r.x1 - r.x0)) * 4;
        @memcpy(dst.px[di .. di + n], src.px[si .. si + n]);
    }
}

// ----------------------------------------------------------------------
// Images

fn tileCoord(t: dl.Tiling, x: f32, y: f32) ?[2]f32 {
    var u = x - t.tile.x;
    var vv = y - t.tile.y;
    if (t.repeat_x and t.step_x > 0 and !(u >= 0 and u < t.step_x)) u = @mod(u, t.step_x);
    if (t.repeat_y and t.step_y > 0 and !(vv >= 0 and vv < t.step_y)) vv = @mod(vv, t.step_y);
    if (u < 0 or vv < 0 or u >= t.tile.w or vv >= t.tile.h) return null;
    return .{ u, vv };
}

fn imgPixel(img: Image, x: i32, y: i32) [4]f32 {
    const px = img.pixels.?;
    const cx: usize = @intCast(std.math.clamp(x, 0, @as(i32, @intCast(img.width)) - 1));
    const cy: usize = @intCast(std.math.clamp(y, 0, @as(i32, @intCast(img.height)) - 1));
    const i = (cy * img.width + cx) * 4;
    const a = @as(f32, @floatFromInt(px[i + 3])) / 255;
    // Premultiply for filtering.
    return .{ @as(f32, @floatFromInt(px[i])) * a, @as(f32, @floatFromInt(px[i + 1])) * a, @as(f32, @floatFromInt(px[i + 2])) * a, a };
}

fn fromPremul(p: [4]f32) Color {
    if (p[3] <= 0) return Color.rgba(0, 0, 0, 0);
    return Color.rgba(toU8(p[0] / p[3]), toU8(p[1] / p[3]), toU8(p[2] / p[3]), toU8(p[3] * 255));
}

/// Samples an image at source position (sx, sy) with a pixel footprint of
/// (fx, fy) source pixels: area-averaged when minifying, bilinear otherwise.
fn sampleImage(img: Image, sx: f32, sy: f32, fx: f32, fy: f32, pixelated: bool) Color {
    if (pixelated) {
        return fromPremul(imgPixel(img, @intFromFloat(@floor(sx)), @intFromFloat(@floor(sy))));
    }
    if (fx > 1.01 or fy > 1.01) {
        const x0 = sx - @max(fx, 1) / 2;
        const x1 = sx + @max(fx, 1) / 2;
        const y0 = sy - @max(fy, 1) / 2;
        const y1 = sy + @max(fy, 1) / 2;
        var acc = [4]f32{ 0, 0, 0, 0 };
        var wsum: f32 = 0;
        var yy: i32 = @intFromFloat(@floor(y0));
        while (@as(f32, @floatFromInt(yy)) < y1) : (yy += 1) {
            const fyy: f32 = @floatFromInt(yy);
            const wy = @min(y1, fyy + 1) - @max(y0, fyy);
            if (wy <= 0) continue;
            var xx: i32 = @intFromFloat(@floor(x0));
            while (@as(f32, @floatFromInt(xx)) < x1) : (xx += 1) {
                const fxx: f32 = @floatFromInt(xx);
                const wx = @min(x1, fxx + 1) - @max(x0, fxx);
                if (wx <= 0) continue;
                const p = imgPixel(img, xx, yy);
                for (0..4) |k| acc[k] += p[k] * wx * wy;
                wsum += wx * wy;
            }
        }
        if (wsum <= 0) return Color.rgba(0, 0, 0, 0);
        for (&acc) |*a| a.* /= wsum;
        return fromPremul(acc);
    }
    const x = sx - 0.5;
    const y = sy - 0.5;
    const x0f = @floor(x);
    const y0f = @floor(y);
    const tx = x - x0f;
    const ty = y - y0f;
    const xi: i32 = @intFromFloat(x0f);
    const yi: i32 = @intFromFloat(y0f);
    const p00 = imgPixel(img, xi, yi);
    const p10 = imgPixel(img, xi + 1, yi);
    const p01 = imgPixel(img, xi, yi + 1);
    const p11 = imgPixel(img, xi + 1, yi + 1);
    var out: [4]f32 = undefined;
    for (0..4) |k| out[k] = (p00[k] * (1 - tx) + p10[k] * tx) * (1 - ty) + (p01[k] * (1 - tx) + p11[k] * tx) * ty;
    return fromPremul(out);
}

fn bilinearA8(bm: GlyphBitmap, x: f32, y: f32) f32 {
    const x0f = @floor(x);
    const y0f = @floor(y);
    const tx = x - x0f;
    const ty = y - y0f;
    const xi: i32 = @intFromFloat(x0f);
    const yi: i32 = @intFromFloat(y0f);
    const at = struct {
        fn f(b: GlyphBitmap, px: i32, py: i32) f32 {
            if (px < 0 or py < 0 or px >= b.w or py >= b.h) return 0;
            return @as(f32, @floatFromInt(b.data[@intCast(py * b.w + px)])) / 255;
        }
    }.f;
    return (at(bm, xi, yi) * (1 - tx) + at(bm, xi + 1, yi) * tx) * (1 - ty) + (at(bm, xi, yi + 1) * (1 - tx) + at(bm, xi + 1, yi + 1) * tx) * ty;
}

/// Pixel-snaps a rect like Blink's PixelSnappedIntRect.
fn snap(r: RectF) RectF {
    const x0 = @round(r.x);
    const y0 = @round(r.y);
    return .{ .x = x0, .y = y0, .w = @round(r.x + r.w) - x0, .h = @round(r.y + r.h) - y0 };
}

// ----------------------------------------------------------------------
// Blur and filters

/// Box sizes for a 3-pass box blur approximating a gaussian (SVG spec).
fn boxSize(sigma: f32) usize {
    const d = @floor(sigma * 3 * @sqrt(2 * std.math.pi) / 4 + 0.5);
    return @intFromFloat(@max(1, d));
}

/// Box-blurs `n` values with stride, window `d` (centered like the SVG spec).
fn boxPass(src: []const f32, dst: []f32, n: usize, stride: usize, d: usize, offset: usize) void {
    var sum: f32 = 0;
    // Window [i - offset, i - offset + d).
    const di: isize = @intCast(d);
    const off: isize = @intCast(offset);
    const ni: isize = @intCast(n);
    var k: isize = -off;
    while (k < -off + di) : (k += 1) {
        if (k >= 0 and k < ni) sum += src[@as(usize, @intCast(k)) * stride];
    }
    var i: isize = 0;
    while (i < ni) : (i += 1) {
        dst[@as(usize, @intCast(i)) * stride] = sum / @as(f32, @floatFromInt(d));
        const out_k = i - off;
        const in_k = i - off + di;
        if (out_k >= 0 and out_k < ni) sum -= src[@as(usize, @intCast(out_k)) * stride];
        if (in_k >= 0 and in_k < ni) sum += src[@as(usize, @intCast(in_k)) * stride];
    }
}

/// Gaussian-blurs a planar float buffer (w x h) in place.
fn blurPlane(gpa: std.mem.Allocator, p: Par, buf: []f32, w: usize, h: usize, sigma: f32) !void {
    if (sigma <= 0 or w == 0 or h == 0) return;
    const d = boxSize(sigma);
    const tmp = try gpa.alloc(f32, buf.len);
    defer gpa.free(tmp);
    // Offsets per the SVG spec: odd d → three centered boxes; even d →
    // two offset boxes and one of size d+1 centered.
    const passes: [3]struct { d: usize, off: usize } = if (d % 2 == 1)
        .{ .{ .d = d, .off = d / 2 }, .{ .d = d, .off = d / 2 }, .{ .d = d, .off = d / 2 } }
    else
        .{ .{ .d = d, .off = d / 2 }, .{ .d = d, .off = d / 2 - 1 }, .{ .d = d + 1, .off = d / 2 } };
    const sums = try gpa.alloc(f32, w);
    defer gpa.free(sums);
    // dup[x]: column x equals column x - 1 after the horizontal pass (the
    // vertical pass then gives equal results, so it is copied instead).
    const dup = try gpa.alloc(bool, w);
    defer gpa.free(dup);
    const Job = struct {
        buf: []f32,
        tmp: []f32,
        sums: []f32,
        dup: []bool,
        w: usize,
        h: usize,
        passes: @TypeOf(passes),
        // Horizontal: rows lo..hi. A row equal to the previous one (in
        // this range) gets a copy of its result.
        fn rows(j: *const @This(), lo: usize, hi: usize) void {
            const w_ = j.w;
            var same_as_prev = false;
            for (lo..hi) |y| {
                const row = j.buf[y * w_ .. y * w_ + w_];
                const same_next = y + 1 < hi and std.mem.eql(u32, @ptrCast(row), @ptrCast(j.buf[(y + 1) * w_ .. (y + 2) * w_]));
                if (same_as_prev) {
                    @memcpy(row, j.buf[(y - 1) * w_ .. y * w_]);
                } else {
                    const trow = j.tmp[y * w_ .. y * w_ + w_];
                    boxPass(row, trow, w_, 1, j.passes[0].d, j.passes[0].off);
                    boxPass(trow, row, w_, 1, j.passes[1].d, j.passes[1].off);
                    boxPass(row, trow, w_, 1, j.passes[2].d, j.passes[2].off);
                    @memcpy(row, trow);
                }
                same_as_prev = same_next;
            }
        }
        // Which columns lo..hi equal their left neighbour (bitwise).
        fn findDups(j: *const @This(), lo: usize, hi: usize) void {
            for (lo..hi) |x| j.dup[x] = x > 0;
            for (0..j.h) |y| {
                const row: []const u32 = @ptrCast(j.buf[y * j.w .. (y + 1) * j.w]);
                for (@max(lo, 1)..hi) |x| {
                    if (j.dup[x] and row[x] != row[x - 1]) j.dup[x] = false;
                }
            }
        }
        // Vertical: the distinct columns among lo..hi.
        fn cols(j: *const @This(), lo: usize, hi: usize) void {
            var a = lo;
            while (a < hi) {
                if (j.dup[a]) {
                    a += 1;
                    continue;
                }
                var b = a + 1;
                while (b < hi and !j.dup[b]) b += 1;
                boxPassCols(j.buf, j.tmp, j.sums, j.h, j.w, a, b, j.passes[0].d, j.passes[0].off);
                boxPassCols(j.tmp, j.buf, j.sums, j.h, j.w, a, b, j.passes[1].d, j.passes[1].off);
                boxPassCols(j.buf, j.tmp, j.sums, j.h, j.w, a, b, j.passes[2].d, j.passes[2].off);
                for (0..j.h) |y| @memcpy(j.buf[y * j.w + a .. y * j.w + b], j.tmp[y * j.w + a .. y * j.w + b]);
                a = b;
            }
        }
        // Copies the results of duplicate columns (rows lo..hi).
        fn fillDups(j: *const @This(), lo: usize, hi: usize) void {
            for (lo..hi) |y| {
                const row = j.buf[y * j.w .. (y + 1) * j.w];
                var x: usize = 1;
                while (x < j.w) {
                    if (!j.dup[x]) {
                        x += 1;
                        continue;
                    }
                    var e = x + 1;
                    while (e < j.w and j.dup[e]) e += 1;
                    @memset(row[x..e], row[x - 1]);
                    x = e;
                }
            }
        }
    };
    const job: Job = .{ .buf = buf, .tmp = tmp, .sums = sums, .dup = dup, .w = w, .h = h, .passes = passes };
    const RowJob = struct {
        j: *const Job,
        fn run(x: *const @This(), lo: usize, hi: usize) void {
            x.j.rows(lo, hi);
        }
    };
    const DupJob = struct {
        j: *const Job,
        fn run(x: *const @This(), lo: usize, hi: usize) void {
            x.j.findDups(lo, hi);
        }
    };
    const ColJob = struct {
        j: *const Job,
        fn run(x: *const @This(), lo: usize, hi: usize) void {
            x.j.cols(lo, hi);
        }
    };
    const FillJob = struct {
        j: *const Job,
        fn run(x: *const @This(), lo: usize, hi: usize) void {
            x.j.fillDups(lo, hi);
        }
    };
    p.range(h, w * 3, &RowJob{ .j = &job });
    p.range(w, h, &DupJob{ .j = &job });
    p.range(w, h * 3, &ColJob{ .j = &job });
    p.range(h, w, &FillJob{ .j = &job });
}

/// boxPass() down columns c0..c1 of a row-major plane (n rows, row stride
/// `stride`), sweeping rows so memory is read in order. Each column gets
/// exactly boxPass()'s sequence of operations.
fn boxPassCols(src: []const f32, dst: []f32, sums: []f32, n: usize, stride: usize, c0: usize, c1: usize, d: usize, offset: usize) void {
    const sum = sums[c0..c1];
    @memset(sum, 0);
    const di: isize = @intCast(d);
    const off: isize = @intCast(offset);
    const ni: isize = @intCast(n);
    const fd: f32 = @floatFromInt(d);
    var k: isize = -off;
    while (k < -off + di) : (k += 1) {
        if (k >= 0 and k < ni) {
            const row = src[@as(usize, @intCast(k)) * stride + c0 ..][0..sum.len];
            for (sum, row) |*a, val| a.* += val;
        }
    }
    var i: isize = 0;
    while (i < ni) : (i += 1) {
        const drow = dst[@as(usize, @intCast(i)) * stride + c0 ..][0..sum.len];
        for (drow, sum) |*o, a| o.* = a / fd;
        const out_k = i - off;
        const in_k = i - off + di;
        if (out_k >= 0 and out_k < ni) {
            const row = src[@as(usize, @intCast(out_k)) * stride + c0 ..][0..sum.len];
            for (sum, row) |*a, val| a.* -= val;
        }
        if (in_k >= 0 and in_k < ni) {
            const row = src[@as(usize, @intCast(in_k)) * stride + c0 ..][0..sum.len];
            for (sum, row) |*a, val| a.* += val;
        }
    }
}

/// A blurred mask stored as its distinct columns (see blurMaskColumns).
const ColumnMask = struct {
    bounds: IRect,
    /// Per column: index of its distinct column in `cols`.
    rep: []u32,
    /// The distinct columns, `h` values each.
    cols: []u8,
    h: usize,

    fn at(cm: *const ColumnMask, x: i32, y: i32) u8 {
        if (x < cm.bounds.x0 or y < cm.bounds.y0 or x >= cm.bounds.x1 or y >= cm.bounds.y1) return 0;
        return cm.cols[@as(usize, cm.rep[@intCast(x - cm.bounds.x0)]) * cm.h + @as(usize, @intCast(y - cm.bounds.y0))];
    }

    fn deinit(cm: *ColumnMask, gpa: std.mem.Allocator) void {
        gpa.free(cm.rep);
        gpa.free(cm.cols);
    }
};

/// blurMask() for masks made of few distinct rows and columns (box
/// shadows): each run of equal rows is blurred horizontally once, and each
/// distinct column of that result vertically once, with exactly
/// blurPlane()'s operations, so values equal blurMask()'s. The cost depends
/// on the shadow's edges instead of its area.
fn blurMaskColumns(gpa: std.mem.Allocator, p: Par, m: *const Mask, sigma: f32) !ColumnMask {
    const w: usize = @intCast(m.bounds.x1 - m.bounds.x0);
    const h: usize = @intCast(m.bounds.y1 - m.bounds.y0);
    const d = boxSize(sigma);
    const passes: [3]struct { d: usize, off: usize } = if (d % 2 == 1)
        .{ .{ .d = d, .off = d / 2 }, .{ .d = d, .off = d / 2 }, .{ .d = d, .off = d / 2 } }
    else
        .{ .{ .d = d, .off = d / 2 }, .{ .d = d, .off = d / 2 - 1 }, .{ .d = d + 1, .off = d / 2 } };
    // Runs of equal rows.
    const row_class = try gpa.alloc(u32, h);
    defer gpa.free(row_class);
    var firsts: std.ArrayList(usize) = .empty;
    defer firsts.deinit(gpa);
    for (0..h) |y| {
        if (y > 0 and std.mem.eql(u8, m.data[y * w ..][0..w], m.data[(y - 1) * w ..][0..w])) {
            row_class[y] = row_class[y - 1];
        } else {
            row_class[y] = @intCast(firsts.items.len);
            try firsts.append(gpa, y);
        }
    }
    const nc = firsts.items.len;
    // Horizontal pass of each run's row.
    const hrows = try gpa.alloc(f32, nc * w);
    defer gpa.free(hrows);
    const htmp = try gpa.alloc(f32, nc * w);
    defer gpa.free(htmp);
    const HJob = struct {
        m: *const Mask,
        firsts: []const usize,
        hrows: []f32,
        htmp: []f32,
        w: usize,
        passes: @TypeOf(passes),
        fn run(j: *const @This(), lo: usize, hi: usize) void {
            for (lo..hi) |ci| {
                const row = j.hrows[ci * j.w ..][0..j.w];
                const trow = j.htmp[ci * j.w ..][0..j.w];
                for (row, j.m.data[j.firsts[ci] * j.w ..][0..j.w]) |*o, b| o.* = @floatFromInt(b);
                boxPass(row, trow, j.w, 1, j.passes[0].d, j.passes[0].off);
                boxPass(trow, row, j.w, 1, j.passes[1].d, j.passes[1].off);
                boxPass(row, trow, j.w, 1, j.passes[2].d, j.passes[2].off);
                @memcpy(row, trow);
            }
        }
    };
    p.range(nc, w * 3, &HJob{ .m = m, .firsts = firsts.items, .hrows = hrows, .htmp = htmp, .w = w, .passes = passes });
    // Distinct columns (bitwise equal in every row run).
    const rep_ = try gpa.alloc(u32, w);
    errdefer gpa.free(rep_);
    var distinct: std.ArrayList(usize) = .empty;
    defer distinct.deinit(gpa);
    const bits: []const u32 = @ptrCast(hrows);
    for (0..w) |x| {
        const same = x > 0 and for (0..nc) |ci| {
            if (bits[ci * w + x] != bits[ci * w + x - 1]) break false;
        } else true;
        if (same) {
            rep_[x] = rep_[x - 1];
        } else {
            rep_[x] = @intCast(distinct.items.len);
            try distinct.append(gpa, x);
        }
    }
    const nd = distinct.items.len;
    // Vertical pass of each distinct column.
    const cols = try gpa.alloc(u8, nd * h);
    errdefer gpa.free(cols);
    const vbuf = try gpa.alloc(f32, nd * h * 2);
    defer gpa.free(vbuf);
    const VJob = struct {
        hrows: []const f32,
        row_class: []const u32,
        distinct: []const usize,
        cols: []u8,
        vbuf: []f32,
        w: usize,
        h: usize,
        passes: @TypeOf(passes),
        fn run(j: *const @This(), lo: usize, hi: usize) void {
            for (lo..hi) |k| {
                const x = j.distinct[k];
                const a = j.vbuf[k * 2 * j.h ..][0..j.h];
                const b = j.vbuf[(k * 2 + 1) * j.h ..][0..j.h];
                for (a, j.row_class) |*o, rc| o.* = j.hrows[@as(usize, rc) * j.w + x];
                boxPass(a, b, j.h, 1, j.passes[0].d, j.passes[0].off);
                boxPass(b, a, j.h, 1, j.passes[1].d, j.passes[1].off);
                boxPass(a, b, j.h, 1, j.passes[2].d, j.passes[2].off);
                for (j.cols[k * j.h ..][0..j.h], b) |*o, v_| o.* = toU8(v_);
            }
        }
    };
    p.range(nd, h * 3, &VJob{ .hrows = hrows, .row_class = row_class, .distinct = distinct.items, .cols = cols, .vbuf = vbuf, .w = w, .h = h, .passes = passes });
    return .{ .bounds = m.bounds, .rep = rep_, .cols = cols, .h = h };
}

fn blurMask(gpa: std.mem.Allocator, p: Par, m: *Mask, sigma: f32) !void {
    const w: usize = @intCast(m.bounds.x1 - m.bounds.x0);
    const h: usize = @intCast(m.bounds.y1 - m.bounds.y0);
    const buf = try gpa.alloc(f32, w * h);
    defer gpa.free(buf);
    const Conv = struct {
        data: []u8,
        buf: []f32,
        w: usize,
        fn toFloat(j: *const @This(), lo: usize, hi: usize) void {
            for (j.data[lo * j.w .. hi * j.w], j.buf[lo * j.w .. hi * j.w]) |d, *o| o.* = @floatFromInt(d);
        }
        fn toByte(j: *const @This(), lo: usize, hi: usize) void {
            for (j.data[lo * j.w .. hi * j.w], j.buf[lo * j.w .. hi * j.w]) |*d, x| d.* = toU8(x);
        }
    };
    const conv: Conv = .{ .data = m.data, .buf = buf, .w = w };
    const In = struct {
        c: *const Conv,
        fn run(x: *const @This(), lo: usize, hi: usize) void {
            x.c.toFloat(lo, hi);
        }
    };
    const Out = struct {
        c: *const Conv,
        fn run(x: *const @This(), lo: usize, hi: usize) void {
            x.c.toByte(lo, hi);
        }
    };
    p.range(h, w, &In{ .c = &conv });
    try blurPlane(gpa, p, buf, w, h, sigma);
    p.range(h, w, &Out{ .c = &conv });
}

fn outsetRect(r: RectF, d: f32) RectF {
    return .{ .x = r.x - d, .y = r.y - d, .w = r.w + 2 * d, .h = r.h + 2 * d };
}

/// The area applyFilters can touch for content within `b` (it grows the
/// dirty area the same way).
fn filterExtent(b: IRect, filters: []const dl.FilterOp, full: IRect) IRect {
    var d = b;
    for (filters) |f| switch (f.op) {
        .blur => {
            if (f.amount <= 0) continue;
            d = d.outset(@intFromFloat(@ceil(f.amount * 3) + 1)).intersect(full);
        },
        .drop_shadow => {
            const sh = f.shadow orelse continue;
            const grow: i32 = @intFromFloat(@ceil(sh.blur / 2 * 3) + 1);
            const dxi: i32 = @intFromFloat(@round(sh.dx));
            const dyi: i32 = @intFromFloat(@round(sh.dy));
            const area = d.unite(.{ .x0 = d.x0 + dxi - grow, .y0 = d.y0 + dyi - grow, .x1 = d.x1 + dxi + grow, .y1 = d.y1 + dyi + grow }).intersect(full);
            if (area.empty()) continue;
            d = area.unite(d);
        },
        else => {},
    };
    return d;
}

/// Applies a filter chain to a layer (premultiplied RGBA) within its dirty
/// bounds (grown by blur extents).
fn applyFilters(gpa: std.mem.Allocator, par: Par, t: *Target, filters: []const dl.FilterOp, clamp_edges: bool) !void {
    _ = clamp_edges;
    const full = t.rect();
    for (filters) |f| {
        switch (f.op) {
            .blur => {
                const sigma = f.amount;
                if (sigma <= 0) continue;
                t.dirty = t.dirty.outset(@intFromFloat(@ceil(sigma * 3) + 1)).intersect(full);
                try blurTarget(gpa, par, t, t.dirty, sigma);
            },
            .drop_shadow => {
                const sh = f.shadow orelse continue;
                const sigma = sh.blur / 2;
                const grow: i32 = @intFromFloat(@ceil(sigma * 3) + 1);
                const dxi: i32 = @intFromFloat(@round(sh.dx));
                const dyi: i32 = @intFromFloat(@round(sh.dy));
                const src_area = t.dirty;
                var area = src_area.unite(.{ .x0 = src_area.x0 + dxi - grow, .y0 = src_area.y0 + dyi - grow, .x1 = src_area.x1 + dxi + grow, .y1 = src_area.y1 + dyi + grow }).intersect(full);
                if (area.empty()) continue;
                const w: usize = @intCast(area.x1 - area.x0);
                const h: usize = @intCast(area.y1 - area.y0);
                const alpha = try gpa.alloc(f32, w * h);
                defer gpa.free(alpha);
                @memset(alpha, 0);
                var y = area.y0;
                while (y < area.y1) : (y += 1) {
                    var x = area.x0;
                    while (x < area.x1) : (x += 1) {
                        const sxp = x - dxi;
                        const syp = y - dyi;
                        if (sxp < full.x0 or syp < full.y0 or sxp >= full.x1 or syp >= full.y1) continue;
                        const i = t.idx(sxp, syp);
                        alpha[@as(usize, @intCast(y - area.y0)) * w + @as(usize, @intCast(x - area.x0))] = @floatFromInt(t.px[i + 3]);
                    }
                }
                try blurPlane(gpa, par, alpha, w, h, sigma);
                // Shadow under the content.
                y = area.y0;
                while (y < area.y1) : (y += 1) {
                    var x = area.x0;
                    while (x < area.x1) : (x += 1) {
                        const a = alpha[@as(usize, @intCast(y - area.y0)) * w + @as(usize, @intCast(x - area.x0))] / 255 * @as(f32, @floatFromInt(sh.color.a)) / 255;
                        if (a <= 0) continue;
                        const i = t.idx(x, y);
                        const p = t.px[i .. i + 4];
                        const sa = @as(f32, @floatFromInt(p[3])) / 255;
                        // content over shadow
                        const sc = [3]f32{ @floatFromInt(sh.color.r), @floatFromInt(sh.color.g), @floatFromInt(sh.color.b) };
                        for (0..3) |k| p[k] = toU8(@as(f32, @floatFromInt(p[k])) + sc[k] * a * (1 - sa));
                        p[3] = toU8((sa + a * (1 - sa)) * 255);
                    }
                }
                area = area.unite(src_area);
                t.dirty = area;
            },
            .url => {},
            else => {
                const mtx = colorMatrix(f.op, f.amount);
                var y = t.dirty.y0;
                while (y < t.dirty.y1) : (y += 1) {
                    var x = t.dirty.x0;
                    while (x < t.dirty.x1) : (x += 1) {
                        const i = t.idx(x, y);
                        const p = t.px[i .. i + 4];
                        const a = @as(f32, @floatFromInt(p[3])) / 255;
                        if (a <= 0 and f.op != .opacity) continue;
                        const cr = if (a > 0) @as(f32, @floatFromInt(p[0])) / 255 / a else 0;
                        const cg = if (a > 0) @as(f32, @floatFromInt(p[1])) / 255 / a else 0;
                        const cb = if (a > 0) @as(f32, @floatFromInt(p[2])) / 255 / a else 0;
                        const nr = std.math.clamp(mtx[0] * cr + mtx[1] * cg + mtx[2] * cb + mtx[3] * a + mtx[4], 0, 1);
                        const ng = std.math.clamp(mtx[5] * cr + mtx[6] * cg + mtx[7] * cb + mtx[8] * a + mtx[9], 0, 1);
                        const nb = std.math.clamp(mtx[10] * cr + mtx[11] * cg + mtx[12] * cb + mtx[13] * a + mtx[14], 0, 1);
                        const na = std.math.clamp(mtx[15] * cr + mtx[16] * cg + mtx[17] * cb + mtx[18] * a + mtx[19], 0, 1);
                        p[0] = toU8(nr * na * 255);
                        p[1] = toU8(ng * na * 255);
                        p[2] = toU8(nb * na * 255);
                        p[3] = toU8(na * 255);
                    }
                }
            },
        }
    }
}

fn blurTarget(gpa: std.mem.Allocator, p: Par, t: *Target, area: IRect, sigma: f32) !void {
    if (area.empty()) return;
    const w: usize = @intCast(area.x1 - area.x0);
    const h: usize = @intCast(area.y1 - area.y0);
    const plane = try gpa.alloc(f32, w * h);
    defer gpa.free(plane);
    for (0..4) |ch| {
        for (0..h) |y| for (0..w) |x| {
            const i = t.idx(area.x0 + @as(i32, @intCast(x)), area.y0 + @as(i32, @intCast(y))) + ch;
            plane[y * w + x] = @floatFromInt(t.px[i]);
        };
        try blurPlane(gpa, p, plane, w, h, sigma);
        for (0..h) |y| for (0..w) |x| {
            const i = t.idx(area.x0 + @as(i32, @intCast(x)), area.y0 + @as(i32, @intCast(y))) + ch;
            t.px[i] = toU8(plane[y * w + x]);
        };
    }
}

/// A 4x5 color matrix (row-major, rgba rows) for a filter function.
fn colorMatrix(op: v.FilterOp, amount: f32) [20]f32 {
    var m: [20]f32 = .{ 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0 };
    switch (op) {
        .grayscale => {
            const a = 1 - std.math.clamp(amount, 0, 1);
            const rows = [3][3]f32{
                .{ 0.2126 + 0.7874 * a, 0.7152 - 0.7152 * a, 0.0722 - 0.0722 * a },
                .{ 0.2126 - 0.2126 * a, 0.7152 + 0.2848 * a, 0.0722 - 0.0722 * a },
                .{ 0.2126 - 0.2126 * a, 0.7152 - 0.7152 * a, 0.0722 + 0.9278 * a },
            };
            setRgb(&m, rows);
        },
        .sepia => {
            const a = 1 - std.math.clamp(amount, 0, 1);
            const rows = [3][3]f32{
                .{ 0.393 + 0.607 * a, 0.769 - 0.769 * a, 0.189 - 0.189 * a },
                .{ 0.349 - 0.349 * a, 0.686 + 0.314 * a, 0.168 - 0.168 * a },
                .{ 0.272 - 0.272 * a, 0.534 - 0.534 * a, 0.131 + 0.869 * a },
            };
            setRgb(&m, rows);
        },
        .saturate => {
            const s = @max(0, amount);
            const rows = [3][3]f32{
                .{ 0.213 + 0.787 * s, 0.715 - 0.715 * s, 0.072 - 0.072 * s },
                .{ 0.213 - 0.213 * s, 0.715 + 0.285 * s, 0.072 - 0.072 * s },
                .{ 0.213 - 0.213 * s, 0.715 - 0.715 * s, 0.072 + 0.928 * s },
            };
            setRgb(&m, rows);
        },
        .hue_rotate => {
            const rad = amount * std.math.pi / 180;
            const cs = @cos(rad);
            const sn = @sin(rad);
            const rows = [3][3]f32{
                .{ 0.213 + cs * 0.787 - sn * 0.213, 0.715 - cs * 0.715 - sn * 0.715, 0.072 - cs * 0.072 + sn * 0.928 },
                .{ 0.213 - cs * 0.213 + sn * 0.143, 0.715 + cs * 0.285 + sn * 0.140, 0.072 - cs * 0.072 - sn * 0.283 },
                .{ 0.213 - cs * 0.213 - sn * 0.787, 0.715 - cs * 0.715 + sn * 0.715, 0.072 + cs * 0.928 + sn * 0.072 },
            };
            setRgb(&m, rows);
        },
        .invert => {
            const a = std.math.clamp(amount, 0, 1);
            for (0..3) |i| {
                m[i * 5 + i] = 1 - 2 * a;
                m[i * 5 + 4] = a;
            }
        },
        .brightness => {
            const a = @max(0, amount);
            for (0..3) |i| m[i * 5 + i] = a;
        },
        .contrast => {
            const a = @max(0, amount);
            for (0..3) |i| {
                m[i * 5 + i] = a;
                m[i * 5 + 4] = 0.5 - 0.5 * a;
            }
        },
        .opacity => m[18] = std.math.clamp(amount, 0, 1),
        else => {},
    }
    return m;
}

fn setRgb(m: *[20]f32, rows: [3][3]f32) void {
    for (0..3) |i| for (0..3) |j| {
        m[i * 5 + j] = rows[i][j];
    };
}

// ----------------------------------------------------------------------
// PNG I/O and comparison

/// An RGBA image loaded from a PNG file.
pub const Png = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    pub fn load(path: [:0]const u8) ?Png {
        var w: c_int = 0;
        var h: c_int = 0;
        var n: c_int = 0;
        const p = c.stbi_load(path.ptr, &w, &h, &n, 4) orelse return null;
        return .{ .width = @intCast(w), .height = @intCast(h), .pixels = p[0..@as(usize, @intCast(w * h * 4))] };
    }

    pub fn deinit(p: *Png) void {
        c.stbi_image_free(p.pixels.ptr);
    }
};

pub const PixelDiff = struct {
    bad: usize,
    total: usize,
    /// Bounding box of the differing pixels.
    x0: u32 = 0,
    y0: u32 = 0,
    x1: u32 = 0,
    y1: u32 = 0,
};

fn pixelAt(pixels: []const u8, width: u32, x: u32, y: u32) [3]i32 {
    const i = (@as(usize, y) * width + x) * 4;
    return .{ pixels[i], pixels[i + 1], pixels[i + 2] };
}

fn close(a: [3]i32, b: [3]i32, tol: i32) bool {
    return @abs(a[0] - b[0]) <= tol and @abs(a[1] - b[1]) <= tol and @abs(a[2] - b[2]) <= tol;
}

/// Counts pixels that differ by more than `tol` per channel from every
/// pixel in the 3x3 neighbourhood of the other image (both directions), so
/// one-pixel anti-aliasing shifts don't count.
pub fn comparePixels(ours: *const Canvas, ref: Png, tol: i32, mask: ?*Canvas) PixelDiff {
    const w = @min(ours.width, ref.width);
    const h = @min(ours.height, ref.height);
    var d: PixelDiff = .{ .bad = 0, .total = @as(usize, w) * h, .x0 = w, .y0 = h };
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const o = pixelAt(ours.pixels, ours.width, x, y);
            const r = pixelAt(ref.pixels, ref.width, x, y);
            if (close(o, r, tol)) continue;
            var ok_o = false;
            var ok_r = false;
            var dy: i32 = -1;
            while (dy <= 1) : (dy += 1) {
                var dx: i32 = -1;
                while (dx <= 1) : (dx += 1) {
                    const nx = @as(i32, @intCast(x)) + dx;
                    const ny = @as(i32, @intCast(y)) + dy;
                    if (nx < 0 or ny < 0 or nx >= w or ny >= h) continue;
                    if (close(o, pixelAt(ref.pixels, ref.width, @intCast(nx), @intCast(ny)), tol)) ok_o = true;
                    if (close(r, pixelAt(ours.pixels, ours.width, @intCast(nx), @intCast(ny)), tol)) ok_r = true;
                }
            }
            if (ok_o and ok_r) continue;
            d.bad += 1;
            d.x0 = @min(d.x0, x);
            d.y0 = @min(d.y0, y);
            d.x1 = @max(d.x1, x + 1);
            d.y1 = @max(d.y1, y + 1);
            if (mask) |m| {
                const i = (@as(usize, y) * m.width + x) * 4;
                m.pixels[i] = 255;
                m.pixels[i + 1] = 0;
                m.pixels[i + 2] = 0;
            }
        }
    }
    if (ours.height != ref.height) {
        // A height difference counts as differing rows.
        const extra = @as(usize, w) * (@max(ours.height, ref.height) - h);
        d.bad += extra;
        d.total += extra;
    }
    return d;
}

/// Writes [reference | ours | differences] side by side.
pub fn writeComparison(gpa: std.mem.Allocator, ours: *const Canvas, ref: Png, mask: *const Canvas, path: [:0]const u8, io: ?std.Io) !void {
    const w = @max(ours.width, ref.width);
    const h = @max(ours.height, ref.height);
    const gap = 4;
    var out = try Canvas.init(gpa, w * 3 + gap * 2, h, Color.rgb(200, 200, 200));
    defer out.deinit();
    const copy = struct {
        fn f(dst: *Canvas, src: []const u8, sw: u32, sh: u32, ox: u32) void {
            var y: u32 = 0;
            while (y < sh) : (y += 1) {
                const si = @as(usize, y) * sw * 4;
                const di = (@as(usize, y) * dst.width + ox) * 4;
                @memcpy(dst.pixels[di .. di + sw * 4], src[si .. si + sw * 4]);
            }
        }
    }.f;
    copy(&out, ref.pixels, ref.width, ref.height, 0);
    copy(&out, ours.pixels, ours.width, ours.height, w + gap);
    copy(&out, mask.pixels, mask.width, mask.height, 2 * (w + gap));
    try writePngIo(&out, path, io);
}

/// Writes the canvas as an RGBA PNG. Each row gets the cheapest of the
/// None, Sub and Up filters and the image data is deflated at the fastest
/// level (stb_image_write tries five filters per row and compresses
/// slowly, which took longer than rendering).
pub fn writePng(cv: *const Canvas, path: [:0]const u8) !void {
    return writePngIo(cv, path, null);
}

/// writePng() with the filtering and compression spread over `io`'s
/// thread pool: rows are deflated in independent chunks (each ending
/// byte-aligned, only the last final) that form one zlib stream.
pub fn writePngIo(cv: *const Canvas, path: [:0]const u8, io: ?std.Io) !void {
    const gpa = cv.gpa;
    const stride = @as(usize, cv.width) * 4;
    const raw = try gpa.alloc(u8, (stride + 1) * cv.height);
    defer gpa.free(raw);
    const threads = if (io != null) std.Thread.getCpuCount() catch 1 else 1;
    // Chunks of at least 1 MiB of image data.
    const n_chunks = @max(1, @min(threads, raw.len >> 20));
    const chunks = try gpa.alloc(PngChunk, n_chunks);
    defer gpa.free(chunks);
    for (chunks, 0..) |*ch, k| ch.* = .{
        .cv = cv,
        .raw = raw,
        .y0 = cv.height * k / n_chunks,
        .y1 = cv.height * (k + 1) / n_chunks,
        .last = k + 1 == n_chunks,
        .out = .init(gpa),
    };
    defer for (chunks) |*ch| ch.out.deinit();
    if (io) |io_| {
        var g: std.Io.Group = .init;
        for (chunks[1..]) |*ch| g.async(io_, PngChunk.run, .{ch});
        chunks[0].run();
        g.await(io_) catch {};
    } else for (chunks) |*ch| ch.run();
    var adler: u32 = 1;
    for (chunks) |*ch| {
        if (ch.err) |e| return e;
        adler = adler32Combine(adler, ch.adler, (ch.y1 - ch.y0) * (stride + 1));
    }
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try out.writer.writeAll(&.{ 0x78, 0x01 }); // zlib header (fastest)
    for (chunks) |*ch| try out.writer.writeAll(ch.out.written());
    var tail: [4]u8 = undefined;
    std.mem.writeInt(u32, &tail, adler, .big);
    try out.writer.writeAll(&tail);

    const file = std.c.fopen(path.ptr, "wb") orelse return error.WriteFailed;
    defer _ = std.c.fclose(file);
    if (std.c.fwrite("\x89PNG\r\n\x1a\n", 1, 8, file) != 8) return error.WriteFailed;
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], cv.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], cv.height, .big);
    ihdr[8..13].* = .{ 8, 6, 0, 0, 0 }; // 8-bit RGBA
    try pngChunk(file, "IHDR", &ihdr);
    try pngChunk(file, "IDAT", out.written());
    try pngChunk(file, "IEND", "");
}

/// One band of rows of a PNG: filtered and raw-deflated on its own.
const PngChunk = struct {
    cv: *const Canvas,
    raw: []u8,
    y0: usize,
    y1: usize,
    last: bool,
    out: std.Io.Writer.Allocating,
    adler: u32 = 1,
    err: ?anyerror = null,

    fn run(ch: *PngChunk) void {
        ch.compress() catch |e| {
            ch.err = e;
        };
    }

    fn compress(ch: *PngChunk) !void {
        const cv = ch.cv;
        const stride = @as(usize, cv.width) * 4;
        for (ch.y0..ch.y1) |y| {
            const row = cv.pixels[y * stride ..][0..stride];
            const prev: ?[]const u8 = if (y > 0) cv.pixels[(y - 1) * stride ..][0..stride] else null;
            filterRow(row, prev, ch.raw[y * (stride + 1) ..][0 .. stride + 1]);
        }
        const data = ch.raw[ch.y0 * (stride + 1) .. ch.y1 * (stride + 1)];
        ch.adler = std.hash.Adler32.hash(data);
        try ch.out.ensureTotalCapacity(data.len / 8 + 4096);
        const window = try ch.out.allocator.alloc(u8, std.compress.flate.max_window_len);
        defer ch.out.allocator.free(window);
        var z = try std.compress.flate.Compress.init(&ch.out.writer, window, .raw, .level_1);
        try z.writer.writeAll(data);
        if (ch.last) try z.finish() else try z.writer.flush();
    }
};

/// zlib's adler32_combine: the checksum of A ++ B from those of A and B.
fn adler32Combine(a1: u32, a2: u32, len2: usize) u32 {
    const base: u32 = 65521;
    const rem: u32 = @intCast(len2 % base);
    var sum1: u32 = a1 & 0xffff;
    var sum2: u32 = @intCast((@as(u64, rem) * sum1) % base);
    sum1 += (a2 & 0xffff) + base - 1;
    sum2 += (a1 >> 16) + (a2 >> 16) + base - rem;
    if (sum1 >= base) sum1 -= base;
    if (sum1 >= base) sum1 -= base;
    if (sum2 >= base << 1) sum2 -= base << 1;
    if (sum2 >= base) sum2 -= base;
    return sum1 | (sum2 << 16);
}

fn pngChunk(file: *std.c.FILE, kind: *const [4]u8, data: []const u8) !void {
    var head: [8]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], @intCast(data.len), .big);
    head[4..8].* = kind.*;
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    var tail: [4]u8 = undefined;
    std.mem.writeInt(u32, &tail, crc.final(), .big);
    if (std.c.fwrite(&head, 1, 8, file) != 8) return error.WriteFailed;
    if (data.len > 0 and std.c.fwrite(data.ptr, 1, data.len, file) != data.len) return error.WriteFailed;
    if (std.c.fwrite(&tail, 1, 4, file) != 4) return error.WriteFailed;
}

/// Filters one RGBA row into `dst` (filter type byte + data), picking the
/// filter with the smallest sum of absolute values.
fn filterRow(row: []const u8, prev: ?[]const u8, dst: []u8) void {
    var cost = [3]u64{ 0, 0, 0 };
    for (row, 0..) |b, i| {
        const left: u8 = if (i >= 4) row[i - 4] else 0;
        const up: u8 = if (prev) |p| p[i] else 0;
        const vals = [3]u8{ b, b -% left, b -% up };
        for (vals, &cost) |val, *k| k.* += @abs(@as(i8, @bitCast(val)));
    }
    var best: u8 = 0;
    if (cost[1] < cost[best]) best = 1;
    if (cost[2] < cost[best]) best = 2;
    const filter_type = [3]u8{ 0, 1, 2 };
    dst[0] = filter_type[best];
    const out = dst[1..];
    switch (best) {
        0 => @memcpy(out, row),
        1 => for (row, out, 0..) |b, *o, i| {
            o.* = b -% (if (i >= 4) row[i - 4] else 0);
        },
        else => for (row, out, 0..) |b, *o, i| {
            o.* = b -% (if (prev) |p| p[i] else 0);
        },
    }
}

fn rdtsc() u64 {
    if (@import("builtin").cpu.arch != .x86_64) return 0;
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("rdtsc"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
    );
    return (@as(u64, hi) << 32) | lo;
}

/// The source color at local point (x, y).
inline fn sampleSource(src: Source, x: f32, y: f32, inv: Mat, translate: bool) ?Color {
    switch (src) {
        .solid => |col| return col,
        .cached => return null,
        .gradient => |g| {
            const uv = tileCoord(g.tiling, x, y) orelse return null;
            const gr = g.g;
            var t: f32 = 0;
            switch (gr.kind) {
                .linear => {
                    const dx = gr.x1 - gr.x0;
                    const dy = gr.y1 - gr.y0;
                    const len2 = dx * dx + dy * dy;
                    t = if (len2 > 0) ((uv[0] - gr.x0) * dx + (uv[1] - gr.y0) * dy) / len2 else 0;
                },
                .radial => {
                    if (gr.rx <= 0 or gr.ry <= 0) {
                        t = if (gr.repeating) 0 else 1;
                    } else {
                        const ex = (uv[0] - gr.cx) / gr.rx;
                        const ey = (uv[1] - gr.cy) / gr.ry;
                        t = @sqrt(ex * ex + ey * ey);
                    }
                },
                .conic => {
                    var ang = std.math.atan2(uv[0] - gr.cx, -(uv[1] - gr.cy)) * 180 / std.math.pi;
                    ang -= gr.angle;
                    t = @mod(ang, 360) / 360;
                },
            }
            if (gr.repeating) {
                const span = g.hi - g.lo;
                t = g.lo + @mod(t - g.lo, span);
            }
            const f = (t - g.lo) / (g.hi - g.lo) * lut_size;
            const idx: usize = @intFromFloat(std.math.clamp(@floor(f), 0, lut_size - 1));
            if (t < g.lo) return g.lut[0];
            if (t > g.hi) return g.lut[lut_size - 1];
            return g.lut[idx];
        },
        .image => |im| {
            var u: f32 = undefined;
            var vv: f32 = undefined;
            var dw = im.dest.w;
            var dh = im.dest.h;
            if (im.tiling) |tl| {
                const uv = tileCoord(tl, x, y) orelse return null;
                u = uv[0];
                vv = uv[1];
                dw = tl.tile.w;
                dh = tl.tile.h;
            } else {
                u = x - im.dest.x;
                vv = y - im.dest.y;
            }
            if (dw <= 0 or dh <= 0) return null;
            const iw: f32 = @floatFromInt(im.img.width);
            const ih: f32 = @floatFromInt(im.img.height);
            const sx = u / dw * iw;
            const sy = vv / dh * ih;
            // Footprint of one device pixel in source pixels.
            var fx = iw / dw;
            var fy = ih / dh;
            if (!translate) {
                const a = apply(inv, 0, 0);
                const b = apply(inv, 1, 0);
                const cc = apply(inv, 0, 1);
                const sxl = @sqrt((b[0] - a[0]) * (b[0] - a[0]) + (b[1] - a[1]) * (b[1] - a[1]));
                const syl = @sqrt((cc[0] - a[0]) * (cc[0] - a[0]) + (cc[1] - a[1]) * (cc[1] - a[1]));
                fx *= sxl;
                fy *= syl;
            }
            return sampleImage(im.img, sx, sy, fx, fy, im.pixelated);
        },
    }
}

/// Blends like blendPixel(), remembering the last result: runs of equal
/// destination pixels, colors and coverage (most of any fill) skip the
/// float math. Opaque full-coverage pixels are stored directly.
const BlendCache = struct {
    dst: u32 = 0,
    col: u32 = 0,
    cov: f32 = -1,
    out: u32 = 0,

    inline fn blend(bc: *BlendCache, p: *[4]u8, color: Color, cov: f32) void {
        if (cov >= 1 and color.a == 255) {
            p.* = .{ color.r, color.g, color.b, 255 };
            return;
        }
        const d: u32 = @bitCast(p.*);
        const cc: u32 = @bitCast(color);
        if (d == bc.dst and cc == bc.col and cov == bc.cov) {
            p.* = @bitCast(bc.out);
            return;
        }
        const a = std.math.clamp(cov, 0, 1) * @as(f32, @floatFromInt(color.a)) / 255.0;
        if (a > 0) {
            p[0] = toU8(@as(f32, @floatFromInt(color.r)) * a + @as(f32, @floatFromInt(p[0])) * (1 - a));
            p[1] = toU8(@as(f32, @floatFromInt(color.g)) * a + @as(f32, @floatFromInt(p[1])) * (1 - a));
            p[2] = toU8(@as(f32, @floatFromInt(color.b)) * a + @as(f32, @floatFromInt(p[2])) * (1 - a));
            p[3] = toU8(255 * a + @as(f32, @floatFromInt(p[3])) * (1 - a));
        }
        bc.dst = d;
        bc.col = cc;
        bc.cov = cov;
        bc.out = @bitCast(p.*);
    }
};

/// Coverage of a shape (local, under `m`) over a device area, by row
/// bands (see Renderer.coverageMask).
const CoverageJob = struct {
    area: IRect,
    data: []u8,
    shape: Shape,
    m: Mat,
    inv: Mat,
    translate: bool,

    fn init(gpa: std.mem.Allocator, m: Mat, shape: Shape, area: IRect) !CoverageJob {
        const w: usize = @intCast(area.x1 - area.x0);
        const h: usize = @intCast(area.y1 - area.y0);
        return .{ .area = area, .data = try gpa.alloc(u8, w * h), .shape = shape, .m = m, .inv = invert(m) orelse ident, .translate = isTranslate(m) };
    }

    fn run(j: *const @This(), band: IRect) void {
        const m_ = j.m;
        const w_: usize = @intCast(j.area.x1 - j.area.x0);
        const grid = !j.translate and axisAligned(j.inv);
        var y = band.y0;
        while (y < band.y1) : (y += 1) {
            // Squares that don't reach the shape's rect have coverage 0 (a
            // shadow's mask extends well beyond its shape).
            var xa = band.x0;
            var xb = band.x1;
            if (j.translate) {
                const lim = rowLimits(j.shape, m_, y, band.x0, band.x1, false);
                const row = @as(usize, @intCast(y - j.area.y0)) * w_;
                fillBytes(j.data[row + @as(usize, @intCast(band.x0 - j.area.x0)) .. row + @as(usize, @intCast(lim[0] - j.area.x0))], 0);
                fillBytes(j.data[row + @as(usize, @intCast(lim[1] - j.area.x0)) .. row + @as(usize, @intCast(band.x1 - j.area.x0))], 0);
                xa = lim[0];
                xb = lim[1];
            }
            // Squares entirely inside have coverage 1 (255).
            const span = if (j.translate) insideSpan(j.shape, m_, y, xa, xb) else [2]i32{ band.x0, band.x0 };
            if (span[1] > span[0]) {
                const row = @as(usize, @intCast(y - j.area.y0)) * w_;
                fillBytes(j.data[row + @as(usize, @intCast(span[0] - j.area.x0)) .. row + @as(usize, @intCast(span[1] - j.area.x0))], 255);
            }
            var x = xa;
            while (x < xb) : (x += 1) {
                if (x == span[0] and span[1] > span[0]) {
                    x = span[1] - 1;
                    continue;
                }
                const fx: f32 = @floatFromInt(x);
                const fy: f32 = @floatFromInt(y);
                var cov: f32 = undefined;
                if (j.translate) {
                    const x0 = fx - m_[2];
                    const y0 = fy - m_[5];
                    if (j.shape.classify(x0, y0, x0 + 1, y0 + 1)) |k| {
                        cov = k;
                    } else {
                        cov = @as(f32, @floatFromInt(j.shape.hits(x0, y0))) / (SS * SS);
                    }
                } else {
                    cov = @as(f32, @floatFromInt(transformedHits(j.shape, j.inv, grid, fx, fy))) / (SS * SS);
                }
                j.data[@as(usize, @intCast(y - j.area.y0)) * w_ + @as(usize, @intCast(x - j.area.x0))] = @intFromFloat(@round(cov * 255));
            }
        }
    }
};

/// An outer box shadow's blurred mask computed before drawing (see
/// Renderer.prepareShadows).
const PreparedShadow = struct {
    cmd: usize,
    m: Mat,
    shape: Shape,
    area: IRect,
    sigma: f32,
    cols: ?ColumnMask = null,
};

/// A glyph of a planned text run: its bitmap and pen position.
const PlacedGlyph = struct {
    bm: GlyphBitmap,
    x: f32,
    key: GlyphKey,
    /// The glyph in BandPlan.pending whose bitmap this takes once it is
    /// rasterized (no_pending: `bm` is the cached one).
    pending: u32 = no_pending,
};
const no_pending = std.math.maxInt(u32);

/// An entry of BandPlan.front.
const FrontGlyph = struct {
    used: bool = false,
    key: GlyphKey = undefined,
    bm: GlyphBitmap = undefined,
    pending: u32 = no_pending,
};

/// A glyph band planning found missing from the cache.
const PendingGlyph = struct {
    key: GlyphKey,
    face: *fonts_mod.Face,
    glyph: c_int,
    size: f32,
    sub: u8,
    bm: GlyphBitmap = undefined,
    failed: bool = false,
};

/// A gradient table band planning found missing from the cache.
const PendingLut = struct { g: *const dl.Gradient, lut: *[lut_size]Color, lo: f32, hi: f32 };

/// What band rendering prepares before splitting the canvas.
const BandPlan = struct {
    base: Mat,
    /// Device bounds of each drawing command (null: always run).
    bounds: []?IRect = &.{},
    /// The pixels each command can change (null: unknown): its bounds for
    /// drawing commands, its layer's for an unprepared layer, nothing for
    /// clips and transforms.
    damage: []?IRect = &.{},
    /// Index into layer_bounds of each push_layer.
    layer_index: []u32 = &.{},
    /// For a prepared push_layer: the index of its pop_layer (else 0).
    layer_end: []u32 = &.{},
    layers: std.AutoHashMapUnmanaged(u32, Layer) = .empty,
    glyphs: std.AutoHashMapUnmanaged(u32, []PlacedGlyph) = .empty,
    col_masks: std.AutoHashMapUnmanaged(u32, ColumnMask) = .empty,
    masks: std.AutoHashMapUnmanaged(u32, Mask) = .empty,
    images: std.AutoHashMapUnmanaged(u32, @FieldType(Source, "cached")) = .empty,
    pending: std.ArrayList(PendingGlyph) = .empty,
    /// (Glyph key -> index into `pending`.)
    pending_set: std.AutoHashMapUnmanaged(GlyphKey, u32) = .empty,
    /// The glyphs placed last (see placeGlyphs).
    front: [512]FrontGlyph = @splat(.{}),
    /// Gradient tables added to the renderer's cache, still to be filled.
    luts: std.ArrayList(PendingLut) = .empty,

    fn deinit(p: *BandPlan, gpa: std.mem.Allocator) void {
        p.luts.deinit(gpa);
        p.pending.deinit(gpa);
        p.pending_set.deinit(gpa);
        gpa.free(p.bounds);
        gpa.free(p.damage);
        gpa.free(p.layer_index);
        gpa.free(p.layer_end);
        var li = p.layers.valueIterator();
        while (li.next()) |l| gpa.free(l.target.px);
        p.layers.deinit(gpa);
        var gi = p.glyphs.valueIterator();
        while (gi.next()) |g| gpa.free(g.*);
        p.glyphs.deinit(gpa);
        var ci = p.col_masks.valueIterator();
        while (ci.next()) |c_| c_.deinit(gpa);
        p.col_masks.deinit(gpa);
        var mi = p.masks.valueIterator();
        while (mi.next()) |m| gpa.free(m.data);
        p.masks.deinit(gpa);
        var ii = p.images.valueIterator();
        while (ii.next()) |im| gpa.free(im.cols);
        p.images.deinit(gpa);
    }
};

/// A whole-canvas computation for band rendering (run in parallel).
const BandTask = struct {
    cmd: u32,
    area: IRect,
    kind: union(enum) {
        outer: struct { m: Mat, shape: Shape, sigma: f32 },
        inset: struct { m: Mat, shape: Shape, sigma: f32 },
        text: struct { glyphs: []const PlacedGlyph, m: Mat, baseline: f32, sigma: f32 },
        image: struct { img: Image, d: RectF, m: Mat, pixelated: bool },
    },
    col_mask: ?ColumnMask = null,
    mask: ?Mask = null,
    cols: ?[]Color = null,
    done: bool = false,

    fn cost(t: *const BandTask) i64 {
        return @as(i64, t.area.x1 - t.area.x0) * (t.area.y1 - t.area.y0);
    }

    fn run(t: *BandTask, gpa: std.mem.Allocator, p: Par, images: *Images) void {
        _ = images;
        if (t.done) return;
        t.done = true;
        t.compute(gpa, p) catch {};
    }

    fn compute(t: *BandTask, gpa: std.mem.Allocator, p: Par) !void {
        switch (t.kind) {
            .outer => |o| {
                const cov = try CoverageJob.init(gpa, o.m, o.shape, t.area);
                if (p.io != null) {
                    p.range(@intCast(t.area.y1 - t.area.y0), @intCast(t.area.x1 - t.area.x0), &RowsOf(CoverageJob){ .job = &cov, .x0 = t.area.x0, .x1 = t.area.x1, .y0 = t.area.y0 });
                } else cov.run(t.area);
                var mask: Mask = .{ .bounds = t.area, .data = cov.data };
                if (o.sigma > 0) {
                    defer gpa.free(mask.data);
                    t.col_mask = try blurMaskColumns(gpa, p, &mask, o.sigma);
                } else t.mask = mask;
            },
            .inset => |o| {
                const cov = try CoverageJob.init(gpa, o.m, o.shape, t.area);
                cov.run(t.area);
                var mask: Mask = .{ .bounds = t.area, .data = cov.data };
                errdefer gpa.free(mask.data);
                for (mask.data) |*d| d.* = 255 - d.*;
                if (o.sigma > 0) try blurMask(gpa, p, &mask, o.sigma);
                t.mask = mask;
            },
            .text => |o| {
                const w: usize = @intCast(t.area.x1 - t.area.x0);
                const h: usize = @intCast(t.area.y1 - t.area.y0);
                var mask: Mask = .{ .bounds = t.area, .data = try gpa.alloc(u8, w * h) };
                errdefer gpa.free(mask.data);
                fillBytes(mask.data, 0);
                const area = t.area;
                for (o.glyphs) |g| {
                    const bm = g.bm;
                    const px = @floor(g.x + o.m[2]);
                    const bx: i32 = @as(i32, @intFromFloat(px)) + bm.xoff;
                    const by: i32 = @as(i32, @intFromFloat(@round(o.baseline + o.m[5]))) + bm.yoff;
                    var yy: i32 = 0;
                    while (yy < bm.h) : (yy += 1) {
                        var xx: i32 = 0;
                        while (xx < bm.w) : (xx += 1) {
                            const gx = bx + xx;
                            const gy = by + yy;
                            if (gx < area.x0 or gy < area.y0 or gx >= area.x1 or gy >= area.y1) continue;
                            const idx = @as(usize, @intCast(gy - area.y0)) * w + @as(usize, @intCast(gx - area.x0));
                            mask.data[idx] = @max(mask.data[idx], bm.data[@intCast(yy * bm.w + xx)]);
                        }
                    }
                }
                try blurMask(gpa, p, &mask, o.sigma);
                t.mask = mask;
            },
            .image => |o| {
                const w: usize = @intCast(t.area.x1 - t.area.x0);
                const h: usize = @intCast(t.area.y1 - t.area.y0);
                const cols = try gpa.alloc(Color, w * h);
                const iw: f32 = @floatFromInt(o.img.width);
                const ih: f32 = @floatFromInt(o.img.height);
                for (0..h) |y| {
                    const ly = ((@as(f32, @floatFromInt(t.area.y0 + @as(i32, @intCast(y)))) - o.m[5]) + 0.5) - o.d.y;
                    for (0..w) |x| {
                        const lx = ((@as(f32, @floatFromInt(t.area.x0 + @as(i32, @intCast(x)))) - o.m[2]) + 0.5) - o.d.x;
                        cols[y * w + x] = sampleImage(o.img, lx / o.d.w * iw, ly / o.d.h * ih, iw / o.d.w, ih / o.d.h, o.pixelated);
                    }
                }
                t.cols = cols;
            },
        }
    }

    fn store(t: *BandTask, gpa: std.mem.Allocator, plan: *BandPlan) !void {
        if (t.col_mask) |cm| try plan.col_masks.put(gpa, t.cmd, cm);
        if (t.mask) |m| try plan.masks.put(gpa, t.cmd, m);
        if (t.cols) |cols| try plan.images.put(gpa, t.cmd, .{ .cols = cols, .area = t.area });
    }
};

/// Adapts a row-band job (run(band: IRect)) to Par.range over rows.
fn RowsOf(comptime J: type) type {
    return struct {
        job: *const J,
        x0: i32,
        x1: i32,
        y0: i32,
        pub fn run(s: *const @This(), lo: usize, hi: usize) void {
            s.job.run(.{ .x0 = s.x0, .y0 = s.y0 + @as(i32, @intCast(lo)), .x1 = s.x1, .y1 = s.y0 + @as(i32, @intCast(hi)) });
        }
    };
}
