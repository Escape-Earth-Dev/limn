//! Blur and CSS filters for the rasterizer.

const std = @import("std");
const lib = @import("limn");
const dl = lib.paint;
const v = lib.css.values;
const RectF = dl.RectF;
const Target = @import("../raster.zig").Target;
const Mask = @import("../raster.zig").Mask;
const toU8 = @import("fill.zig").toU8;
const IRect = @import("geom.zig").IRect;
const Par = @import("geom.zig").Par;

// ----------------------------------------------------------------------
// Blur and filters

/// Box sizes for a 3-pass box blur approximating a gaussian (SVG spec).
fn boxSize(sigma: f32) usize {
    const d = @floor(sigma * 3 * @sqrt(2 * std.math.pi) / 4 + 0.5);
    return @intFromFloat(@max(1, d));
}

/// One box pass: window `d` starting `off` before the value.
const BoxPass = struct { d: usize, off: usize };

/// Columns c0..c1 of a row-major plane with row stride `stride`.
const ColumnRange = struct { c0: usize, c1: usize, stride: usize };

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
    const passes: [3]BoxPass = if (d % 2 == 1)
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
                const range: ColumnRange = .{ .c0 = a, .c1 = b, .stride = j.w };
                boxPassCols(j.buf, j.tmp, j.sums, j.h, range, j.passes[0]);
                boxPassCols(j.tmp, j.buf, j.sums, j.h, range, j.passes[1]);
                boxPassCols(j.buf, j.tmp, j.sums, j.h, range, j.passes[2]);
                for (0..j.h) |y| @memcpy(j.buf[y * j.w + a .. y * j.w + b], j.tmp[y * j.w + a .. y * j.w + b]);
                a = b;
            }
        }
        // Copies the results of duplicate columns (rows lo..hi).
        fn fillDups(j: *const @This(), lo: usize, hi: usize) void {
            for (lo..hi) |y| {
                const row = j.buf[y * j.w .. (y + 1) * j.w];
                var x: usize = 1;
                x_loop: while (x < j.w) {
                    if (!j.dup[x]) {
                        x += 1;
                        continue :x_loop;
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
        pub fn run(x: *const @This(), lo: usize, hi: usize) void {
            x.j.rows(lo, hi);
        }
    };
    const DupJob = struct {
        j: *const Job,
        pub fn run(x: *const @This(), lo: usize, hi: usize) void {
            x.j.findDups(lo, hi);
        }
    };
    const ColJob = struct {
        j: *const Job,
        pub fn run(x: *const @This(), lo: usize, hi: usize) void {
            x.j.cols(lo, hi);
        }
    };
    const FillJob = struct {
        j: *const Job,
        pub fn run(x: *const @This(), lo: usize, hi: usize) void {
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
fn boxPassCols(src: []const f32, dst: []f32, sums: []f32, n: usize, range: ColumnRange, pass: BoxPass) void {
    const stride = range.stride;
    const c0 = range.c0;
    const c1 = range.c1;
    const d = pass.d;
    const offset = pass.off;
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
pub const ColumnMask = struct {
    bounds: IRect,
    /// Per column: index of its distinct column in `cols`.
    rep: []u32,
    /// The distinct columns, `h` values each.
    cols: []u8,
    h: usize,

    pub fn at(cm: *const ColumnMask, x: i32, y: i32) u8 {
        if (x < cm.bounds.x0 or y < cm.bounds.y0 or x >= cm.bounds.x1 or y >= cm.bounds.y1) return 0;
        return cm.cols[@as(usize, cm.rep[@intCast(x - cm.bounds.x0)]) * cm.h + @as(usize, @intCast(y - cm.bounds.y0))];
    }

    pub fn deinit(cm: *ColumnMask, gpa: std.mem.Allocator) void {
        gpa.free(cm.rep);
        gpa.free(cm.cols);
    }
};

/// blurMask() for masks made of few distinct rows and columns (box
/// shadows): each run of equal rows is blurred horizontally once, and each
/// distinct column of that result vertically once, with exactly
/// blurPlane()'s operations, so values equal blurMask()'s. The cost depends
/// on the shadow's edges instead of its area.
pub fn blurMaskColumns(gpa: std.mem.Allocator, p: Par, m: *const Mask, sigma: f32) !ColumnMask {
    const w: usize = @intCast(m.bounds.x1 - m.bounds.x0);
    const h: usize = @intCast(m.bounds.y1 - m.bounds.y0);
    const d = boxSize(sigma);
    const passes: [3]BoxPass = if (d % 2 == 1)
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
        pub fn run(j: *const @This(), lo: usize, hi: usize) void {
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
        pub fn run(j: *const @This(), lo: usize, hi: usize) void {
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

pub fn blurMask(gpa: std.mem.Allocator, p: Par, m: *Mask, sigma: f32) !void {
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
        pub fn run(x: *const @This(), lo: usize, hi: usize) void {
            x.c.toFloat(lo, hi);
        }
    };
    const Out = struct {
        c: *const Conv,
        pub fn run(x: *const @This(), lo: usize, hi: usize) void {
            x.c.toByte(lo, hi);
        }
    };
    p.range(h, w, &In{ .c = &conv });
    try blurPlane(gpa, p, buf, w, h, sigma);
    p.range(h, w, &Out{ .c = &conv });
}

pub fn outsetRect(r: RectF, d: f32) RectF {
    return .{ .x = r.x - d, .y = r.y - d, .w = r.w + 2 * d, .h = r.h + 2 * d };
}

/// The area applyFilters can touch for content within `b` (it grows the
/// dirty area the same way).
pub fn filterExtent(b: IRect, filters: []const dl.FilterOp, full: IRect) IRect {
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
pub fn applyFilters(gpa: std.mem.Allocator, par: Par, t: *Target, filters: []const dl.FilterOp) !void {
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
                    x_loop: while (x < area.x1) : (x += 1) {
                        const sxp = x - dxi;
                        const syp = y - dyi;
                        if (sxp < full.x0 or syp < full.y0 or sxp >= full.x1 or syp >= full.y1) continue :x_loop;
                        const i = t.idx(sxp, syp);
                        alpha[@as(usize, @intCast(y - area.y0)) * w + @as(usize, @intCast(x - area.x0))] = @floatFromInt(t.px[i + 3]);
                    }
                }
                try blurPlane(gpa, par, alpha, w, h, sigma);
                // Shadow under the content.
                y = area.y0;
                while (y < area.y1) : (y += 1) {
                    var x = area.x0;
                    x_loop: while (x < area.x1) : (x += 1) {
                        const a = alpha[@as(usize, @intCast(y - area.y0)) * w + @as(usize, @intCast(x - area.x0))] / 255 * @as(f32, @floatFromInt(sh.color.a)) / 255;
                        if (a <= 0) continue :x_loop;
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
                    x_loop: while (x < t.dirty.x1) : (x += 1) {
                        const i = t.idx(x, y);
                        const p = t.px[i .. i + 4];
                        const a = @as(f32, @floatFromInt(p[3])) / 255;
                        if (a <= 0 and f.op != .opacity) continue :x_loop;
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
