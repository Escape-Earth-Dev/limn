//! Borders for the rasterizer: border styles and colors, and nine-slice
//! border images.

const std = @import("std");
const lib = @import("limn");
const dl = lib.paint;
const Color = lib.css.values.Color;
const v = lib.css.values;
const Image = @import("../images.zig").Image;
const RectF = dl.RectF;
const RRect = dl.RRect;
const Target = @import("../raster.zig").Target;
const Mask = @import("../raster.zig").Mask;
const Source = @import("../raster.zig").Source;
const lut_size = @import("../raster.zig").lut_size;
const Renderer = @import("../raster.zig").Renderer;
const sample = @import("fill.zig").sample;
const toU8 = @import("fill.zig").toU8;
const blendPixel = @import("fill.zig").blendPixel;
const sampleImage = @import("fill.zig").sampleImage;
const Mat = @import("geom.zig").Mat;
const ident = @import("geom.zig").ident;
const invert = @import("geom.zig").invert;
const apply = @import("geom.zig").apply;
const axisAligned = @import("geom.zig").axisAligned;
const sampleGrid = @import("geom.zig").sampleGrid;
const isTranslate = @import("geom.zig").isTranslate;
const IRect = @import("geom.zig").IRect;
const deviceBounds = @import("geom.zig").deviceBounds;
const rrectContains = @import("geom.zig").rrectContains;
const Shape = @import("geom.zig").Shape;
const classifyRRect = @import("geom.zig").classifyRRect;
const insideSpan = @import("geom.zig").insideSpan;
const ss = @import("geom.zig").ss;
const ss_offsets = @import("geom.zig").ss_offsets;
const rrectAll = @import("geom.zig").rrectAll;

/// Nine-slice border image drawing.
pub fn drawBorderImage(r: *Renderer, x: anytype) !void {
    // The source as an RGBA image (gradients are rasterized first).
    var owned: ?[]u8 = null;
    defer if (owned) |o| r.gpa.free(o);
    const img: Image = if (x.url) |u| blk: {
        const im = r.images.get(u) orelse return;
        if (im.pixels == null) return;
        break :blk im;
    } else if (x.gradient) |g| blk: {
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
        break :blk .{ .width = w, .height = h, .pixels = px };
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
    for (0..3) |row| col_loop: for (0..3) |col| {
        if (row == 1 and col == 1 and !x.fill) continue :col_loop;
        const s_rect: RectF = .{ .x = sx[col], .y = sy[row], .w = sx[col + 1] - sx[col], .h = sy[row + 1] - sy[row] };
        const d_rect: RectF = .{ .x = dx[col], .y = dy[row], .w = dx[col + 1] - dx[col], .h = dy[row + 1] - dy[row] };
        if (s_rect.w <= 0 or s_rect.h <= 0 or d_rect.w <= 0 or d_rect.h <= 0) continue :col_loop;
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
pub fn drawSlice(r: *Renderer, img: Image, s: RectF, d: RectF, tx: TileAxis, ty: TileAxis) !void {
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
        px_loop: while (px < area.x1) : (px += 1) {
            const q = apply(inv, @as(f32, @floatFromInt(px)) + 0.5, @as(f32, @floatFromInt(py)) + 0.5);
            if (q[0] < d.x or q[1] < d.y or q[0] >= d.x + d.w or q[1] >= d.y + d.h) continue :px_loop;
            const u = tx.map(q[0] - d.x) orelse continue :px_loop;
            const vv = ty.map(q[1] - d.y) orelse continue :px_loop;
            const src_x = s.x + u * s.w;
            const src_y = s.y + vv * s.h;
            const sc = sampleImage(img, src_x, src_y, s.w / @max(tx.tile, 0.001), s.h / @max(ty.tile, 0.001), false);
            var cov: f32 = 1;
            if (cm) |mm| cov = @as(f32, @floatFromInt(mm.at(px, py))) / 255;
            blendPixel(t, px, py, sc, cov);
        }
    }
}

// ----------------------------------------------------------------------
// Borders

pub fn drawBorder(r: *Renderer, outer: RRect, sides: [4]dl.BorderSide) !void {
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
    var third_out: [4]f32 = @splat(0);
    var third_in: [4]f32 = @splat(0);
    var half: [4]f32 = @splat(0);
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
pub fn fillFn(r: *Renderer, bounds: RectF, ctx: anytype, comptime f: fn (@TypeOf(ctx), f32, f32) ?Color) !void {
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
        pub fn run(j: *const @This(), band: IRect) void {
            fillFnRows(j, band, f);
        }
    };
    const job: Job = .{ .t = t, .m = m, .inv = inv, .translate = translate, .cm = cm, .ctx = ctx };
    r.forRows(area, &job);
}

/// fillFn()'s rows `area` (`j`: its job).
fn fillFnRows(j: anytype, area: IRect, comptime f: fn (@TypeOf(j.ctx), f32, f32) ?Color) void {
    const t = j.t;
    const m = j.m;
    const inv = j.inv;
    const translate = j.translate;
    const cm = j.cm;
    const ctx = j.ctx;
    const grid = !translate and axisAligned(inv);
    var py = area.y0;
    while (py < area.y1) : (py += 1) {
        // Pixels entirely inside the inner edge get no border color.
        const skip: [2]i32 = if (translate and @hasDecl(@TypeOf(ctx.*), "insideShape")) insideSpan(ctx.insideShape(), m, py, area.x0, area.x1) else .{ area.x0, area.x0 };
        var px = area.x0;
        px_loop: while (px < area.x1) : (px += 1) {
            if (px == skip[0] and skip[1] > skip[0]) {
                px = skip[1] - 1;
                continue :px_loop;
            }
            var ccov: f32 = 1;
            if (cm) |mm| {
                const cc = mm.at(px, py);
                if (cc == 0) continue :px_loop;
                ccov = @as(f32, @floatFromInt(cc)) / 255;
            }
            var acc = [4]f32{ 0, 0, 0, 0 };
            var n: u32 = 0;
            const fx: f32 = @floatFromInt(px);
            const fy: f32 = @floatFromInt(py);
            if (translate and @hasDecl(@TypeOf(ctx.*), "outside")) {
                // Pixels where no sample can be colored.
                if (ctx.outside(fx - m[2], fy - m[5])) continue :px_loop;
            }
            // Pixels whose samples all get the same color: the sum of
            // the 16 samples is known.
            const uniform: ?[4]f32 = if (translate and @hasDecl(@TypeOf(ctx.*), "uniformAt")) ctx.uniformAt(fx - m[2], fy - m[5]) else null;
            var sampled = true;
            if (uniform) |u| {
                acc = u;
                n = ss * ss;
                sampled = false;
            } else if (@hasDecl(@TypeOf(ctx.*), "quick") and (translate or grid)) {
                // The same from the samples' coordinates (which form a
                // grid): corner boxes, where the pixel square can't be
                // classified, sides of different colors and styles.
                var xs: [ss]f32 = @splat(0);
                var ys: [ss]f32 = @splat(0);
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
                    if (xs[0] > xs[ss - 1]) std.mem.reverse(f32, &xs);
                    if (ys[0] > ys[ss - 1]) std.mem.reverse(f32, &ys);
                }
                switch (ctx.quick(xs, ys)) {
                    .none => continue :px_loop,
                    .sum => |u| {
                        acc = u;
                        n = ss * ss;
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
            if (n == 0) continue :px_loop;
            const inv_n: f32 = 1.0 / @as(f32, ss * ss);
            const sa = acc[3] * inv_n * ccov;
            if (sa <= 0) continue :px_loop;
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
    for (0..ss * ss) |_| {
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
    shade: [4][2]Color = @splat(@splat(Color.transparent)),
    period: [4]f32 = @splat(0),
    /// Per side and half: what n samples of its color add up to (as
    /// fillFnRows() adds them, one by one), for n = 0..ss*ss.
    sums: [4][2][ss * ss + 1][4]f32 = @splat(@splat(@splat(@splat(0)))),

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
                for (1..ss * ss + 1) |n| {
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
    fn ownerAll(b: *const BorderCtx, xs: [ss]f32, ys: [ss]f32) ?usize {
        const rc = b.outer.rect;
        const xl = xs[0];
        const xh = xs[ss - 1];
        const yl = ys[0];
        const yh = ys[ss - 1];
        // Per side: its smallest and largest distance.
        const dist = [4][2]f32{
            .{ yl - rc.y, yh - rc.y },
            .{ rc.x + rc.w - xh, rc.x + rc.w - xl },
            .{ rc.y + rc.h - yh, rc.y + rc.h - yl },
            .{ xl - rc.x, xh - rc.x },
        };
        var lo: [4]f32 = @splat(0);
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
    fn quick(b: *const BorderCtx, xs: [ss]f32, ys: [ss]f32) union(enum) { none, sum: [4]f32, sample } {
        const xl = xs[0];
        const xh = xs[ss - 1];
        const yl = ys[0];
        const yh = ys[ss - 1];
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
        var n: usize = ss * ss;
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
                    if (b.dashAt(k, pos) orelse return .sample) n += ss;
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
    fn insideShape(b: *const BorderCtx) Shape {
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

pub fn insetRRect(r: RRect, t: f32, rt: f32, b: f32, l: f32) RRect {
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
pub fn outsetRRect(r: RRect, d: f32) RRect {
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
