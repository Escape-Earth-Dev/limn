//! Filling shapes for the rasterizer: color sources (solid colors,
//! gradient tables, images), pixel blending and image sampling.

const std = @import("std");
const lib = @import("limn");
const dl = lib.paint;
const Color = lib.css.values.Color;
const v = lib.css.values;
const Image = @import("../images.zig").Image;
const RectF = dl.RectF;
const fillWords = @import("../raster.zig").fillWords;
const Target = @import("../raster.zig").Target;
const Mask = @import("../raster.zig").Mask;
const GlyphBitmap = @import("../raster.zig").GlyphBitmap;
const Source = @import("../raster.zig").Source;
const image_cache_limit = @import("../raster.zig").image_cache_limit;
const lut_size = @import("../raster.zig").lut_size;
const Renderer = @import("../raster.zig").Renderer;
const PendingLut = @import("bands.zig").PendingLut;
const BandPlan = @import("bands.zig").BandPlan;
const Mat = @import("geom.zig").Mat;
const invert = @import("geom.zig").invert;
const apply = @import("geom.zig").apply;
const axisAligned = @import("geom.zig").axisAligned;
const transformedHits = @import("geom.zig").transformedHits;
const isTranslate = @import("geom.zig").isTranslate;
const IRect = @import("geom.zig").IRect;
const deviceBounds = @import("geom.zig").deviceBounds;
const Shape = @import("geom.zig").Shape;
const axisGradient = @import("geom.zig").axisGradient;
const AxisCache = @import("geom.zig").AxisCache;
const gradientSpan = @import("geom.zig").gradientSpan;
const simdGradient = @import("geom.zig").simdGradient;
const gradientSpanSimd = @import("geom.zig").gradientSpanSimd;
const insideSpan = @import("geom.zig").insideSpan;
const parallel_min_pixels = @import("geom.zig").parallel_min_pixels;
const Par = @import("geom.zig").Par;
const bandOf = @import("geom.zig").bandOf;
const ss = @import("geom.zig").ss;

// ----------------------------------------------------------------------
// Filling

/// The color table of a gradient over [lo, hi]; equal gradients (same
/// stops, interpolation and range) share one, built once.
pub fn gradientLut(r: *Renderer, g: *const dl.Gradient, lo: f32, hi: f32) !*const [lut_size]Color {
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
        pub fn run(j: *const @This(), a: usize, b: usize) void {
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
pub fn planLut(r: *Renderer, plan: *BandPlan, g: *const dl.Gradient, lo: f32, hi: f32) !void {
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
pub fn fillLuts(r: *Renderer, plan: *BandPlan) void {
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
pub fn imageColors(r: *Renderer, img: Image, d: RectF, pixelated: bool) !?@FieldType(Source, "cached") {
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
        pub fn run(j: *const @This(), lo: usize, hi: usize) void {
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
pub fn fill(r: *Renderer, shape: Shape, src: Source) !void {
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

pub fn FillJob(comptime translate: bool, comptime kind: std.meta.Tag(Source)) type {
    return struct {
        t: *Target,
        shape: Shape,
        m: Mat,
        inv: Mat,
        clip_mask: ?*const Mask,
        payload: @FieldType(Source, @tagName(kind)),
        fn run(j: *const @This(), band: IRect) void {
            fillLoop(translate, kind, j, band);
        }
    };
}

/// Runs `job.run(band)` over horizontal bands of `area`, in parallel on
/// the I/O thread pool when the area is large. Jobs only write the rows
/// of their band, so the result does not depend on the split.
pub fn forRows(r: *const Renderer, area: IRect, job: anytype) void {
    const rows: usize = @intCast(@max(0, area.y1 - area.y0));
    const cols: usize = @intCast(@max(0, area.x1 - area.x0));
    const io = r.io orelse return job.run(area);
    const n = @min(@min(r.threads, rows), rows * cols / parallel_min_pixels);
    if (n <= 1) return job.run(area);
    var g: std.Io.Group = .init;
    var k: usize = 1;
    while (k < n) : (k += 1) g.async(io, @TypeOf(job.*).run, .{ job, bandOf(area, k, n) });
    job.run(bandOf(area, 0, n));
    g.await(io) catch g.cancel(io);
}

pub fn par(r: *const Renderer) Par {
    return .{ .io = r.io, .threads = r.threads };
}

/// The per-pixel loop of fill(), specialized on the source kind and on
/// whether the transform is a translation.
fn fillLoop(comptime translate: bool, comptime kind: std.meta.Tag(Source), j: *const FillJob(translate, kind), area: IRect) void {
    const t = j.t;
    const shape = j.shape;
    const m = j.m;
    const inv = j.inv;
    const clip_mask = j.clip_mask;
    const payload = j.payload;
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
                gradientSpan(.{ .t = t, .py = py, .span = span, .m = m, .clip_mask = clip_mask, .payload = payload }, &cache, &axis_cache);
            } else if (kind == .gradient and simdGradient(payload.g)) {
                gradientSpanSimd(.{ .t = t, .py = py, .span = span, .m = m, .clip_mask = clip_mask, .payload = payload }, &cache);
            } else {
                const ly = @as(f32, @floatFromInt(py)) - m[5] + 0.5;
                var x = span[0];
                inside: while (x < span[1]) : (x += 1) {
                    var cov: f32 = 1;
                    if (clip_mask) |cm| {
                        const cc = cm.at(x, py);
                        if (cc == 0) continue :inside;
                        cov = @as(f32, @floatFromInt(cc)) / 255;
                    }
                    const lx = @as(f32, @floatFromInt(x)) - m[2] + 0.5;
                    const col: Color = if (kind == .solid) payload else if (kind == .cached) payload.cols[@as(usize, @intCast(py - payload.area.y0)) * @as(usize, @intCast(payload.area.x1 - payload.area.x0)) + @as(usize, @intCast(x - payload.area.x0))] else (sampleSource(src, lx, ly, inv, translate) orelse continue :inside);
                    const i = t.idx(x, py);
                    cache.blend(t.px[i..][0..4], col, cov * 1);
                }
            }
        }
        var px = area.x0;
        edge: while (px < area.x1) : (px += 1) {
            if (px == span[0] and span[1] > span[0]) {
                px = span[1] - 1;
                continue :edge;
            }
            var cov: f32 = 1;
            if (clip_mask) |cm| {
                const cc = cm.at(px, py);
                if (cc == 0) continue :edge;
                cov = @as(f32, @floatFromInt(cc)) / 255;
            }
            const fx: f32 = @floatFromInt(px);
            const fy: f32 = @floatFromInt(py);
            // The local point sampled and the shape's coverage.
            const lx: f32, const ly: f32, const shape_cov: f32 = if (translate) blk: {
                const x0 = fx - m[2];
                const y0 = fy - m[5];
                const k = shape.classify(x0, y0, x0 + 1, y0 + 1) orelse @as(f32, @floatFromInt(shape.hits(x0, y0))) / (ss * ss);
                break :blk .{ x0 + 0.5, y0 + 0.5, k };
            } else blk: {
                const q = apply(inv, fx + 0.5, fy + 0.5);
                break :blk .{ q[0], q[1], @as(f32, @floatFromInt(transformedHits(shape, inv, grid, fx, fy))) / (ss * ss) };
            };
            if (shape_cov <= 0) continue :edge;
            const col: Color = if (kind == .solid) payload else if (kind == .cached) payload.cols[@as(usize, @intCast(py - payload.area.y0)) * @as(usize, @intCast(payload.area.x1 - payload.area.x0)) + @as(usize, @intCast(px - payload.area.x0))] else (sampleSource(src, lx, ly, inv, translate) orelse continue :edge);
            const i = t.idx(px, py);
            cache.blend(t.px[i..][0..4], col, cov * shape_cov);
        }
    }
}

/// The source color at local point (x, y).
pub fn sample(_: *Renderer, src: Source, x: f32, y: f32, inv: Mat, translate: bool) ?Color {
    return sampleSource(src, x, y, inv, translate);
}

// ----------------------------------------------------------------------
// Pixel helpers

pub fn toU8(x: f32) u8 {
    return @intFromFloat(std.math.clamp(@round(x), 0, 255));
}

/// Blends an unpremultiplied color with coverage into a premultiplied target.
pub fn blendPixel(t: *Target, x: i32, y: i32, color: Color, cov: f32) void {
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
pub fn compositePixel(d: []u8, s: []const u8, k: f32, mode: v.BlendMode) void {
    var src: [4]f32 = @splat(0);
    var dst: [4]f32 = @splat(0);
    for (0..4) |i| {
        src[i] = @as(f32, @floatFromInt(s[i])) / 255 * k;
        dst[i] = @as(f32, @floatFromInt(d[i])) / 255;
    }
    const as = src[3];
    const ab = dst[3];
    var out: [4]f32 = @splat(0);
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
    var out: [3]f32 = @splat(0);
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
    var out: [3]f32 = @splat(0);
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

pub fn copyRegion(dst: *Target, src: *const Target, r: IRect) void {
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
pub fn sampleImage(img: Image, sx: f32, sy: f32, fx: f32, fy: f32, pixelated: bool) Color {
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
            xx_loop: while (@as(f32, @floatFromInt(xx)) < x1) : (xx += 1) {
                const fxx: f32 = @floatFromInt(xx);
                const wx = @min(x1, fxx + 1) - @max(x0, fxx);
                if (wx <= 0) continue :xx_loop;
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
    var out: [4]f32 = @splat(0);
    for (0..4) |k| out[k] = (p00[k] * (1 - tx) + p10[k] * tx) * (1 - ty) + (p01[k] * (1 - tx) + p11[k] * tx) * ty;
    return fromPremul(out);
}

pub fn bilinearA8(bm: GlyphBitmap, x: f32, y: f32) f32 {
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
pub fn snap(r: RectF) RectF {
    const x0 = @round(r.x);
    const y0 = @round(r.y);
    return .{ .x = x0, .y = y0, .w = @round(r.x + r.w) - x0, .h = @round(r.y + r.h) - y0 };
}

/// The source color at local point (x, y).
pub inline fn sampleSource(src: Source, x: f32, y: f32, inv: Mat, translate: bool) ?Color {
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
            // The point in the image's (or tile's) box, and the box's size.
            const u: f32, const vv: f32, const dw: f32, const dh: f32 = if (im.tiling) |tl| blk: {
                const uv = tileCoord(tl, x, y) orelse return null;
                break :blk .{ uv[0], uv[1], tl.tile.w, tl.tile.h };
            } else .{ x - im.dest.x, y - im.dest.y, im.dest.w, im.dest.h };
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
pub const BlendCache = struct {
    dst: u32 = 0,
    col: u32 = 0,
    cov: f32 = -1,
    out: u32 = 0,

    pub inline fn blend(bc: *BlendCache, p: *[4]u8, color: Color, cov: f32) void {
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
