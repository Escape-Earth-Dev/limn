//! Clips, layers (opacity, blend modes, filters, masks) and shadows for
//! the rasterizer.

const std = @import("std");
const lib = @import("limn");
const dl = lib.paint;
const Color = lib.css.values.Color;
const fillBytes = @import("../raster.zig").fillBytes;
const Target = @import("../raster.zig").Target;
const Mask = @import("../raster.zig").Mask;
const Layer = @import("../raster.zig").Layer;
const Source = @import("../raster.zig").Source;
const lut_size = @import("../raster.zig").lut_size;
const Renderer = @import("../raster.zig").Renderer;
const outsetRRect = @import("borders.zig").outsetRRect;
const toU8 = @import("fill.zig").toU8;
const compositePixel = @import("fill.zig").compositePixel;
const copyRegion = @import("fill.zig").copyRegion;
const snap = @import("fill.zig").snap;
const BlendCache = @import("fill.zig").BlendCache;
const ColumnMask = @import("filters.zig").ColumnMask;
const blurMaskColumns = @import("filters.zig").blurMaskColumns;
const blurMask = @import("filters.zig").blurMask;
const filterExtent = @import("filters.zig").filterExtent;
const applyFilters = @import("filters.zig").applyFilters;
const Mat = @import("geom.zig").Mat;
const ident = @import("geom.zig").ident;
const mul = @import("geom.zig").mul;
const invert = @import("geom.zig").invert;
const apply = @import("geom.zig").apply;
const axisAligned = @import("geom.zig").axisAligned;
const transformedHits = @import("geom.zig").transformedHits;
const isTranslate = @import("geom.zig").isTranslate;
const IRect = @import("geom.zig").IRect;
const deviceBounds = @import("geom.zig").deviceBounds;
const Shape = @import("geom.zig").Shape;
const insideSpan = @import("geom.zig").insideSpan;
const rowLimits = @import("geom.zig").rowLimits;
const parallel_min_pixels = @import("geom.zig").parallel_min_pixels;
const ss = @import("geom.zig").ss;
const ss_offsets = @import("geom.zig").ss_offsets;

// ----------------------------------------------------------------------
// Clips and layers

pub fn clipShape(shape: dl.ClipShape) Shape {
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
pub fn prepareShadows(r: *Renderer, cmds: []const dl.Command, base: Mat) !void {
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
        pub fn run(j: *const @This(), lo: usize, hi: usize) void {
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
pub fn takePrepared(r: *Renderer, area: IRect) ?ColumnMask {
    while (r.next_prepared < r.prepared.len and r.prepared[r.next_prepared].cmd < r.cmd_index) r.next_prepared += 1;
    if (r.next_prepared >= r.prepared.len) return null;
    const p = &r.prepared[r.next_prepared];
    if (p.cmd != r.cmd_index or !std.meta.eql(p.area, area)) return null;
    const cols = p.cols orelse return null;
    p.cols = null;
    return cols;
}

pub fn pushClip(r: *Renderer, shape: dl.ClipShape) !void {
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
    errdefer r.gpa.free(data);
    const inv = invert(m) orelse ident;
    const job: ClipMaskJob = .{ .bounds = bounds, .data = data, .sh = sh, .parent = parent, .m = m, .inv = inv, .translate = translate };
    r.forRows(bounds, &job);
    try r.clips.append(r.gpa, Mask{ .bounds = bounds, .data = data });
}

/// The coverage of clip shape `sh` (under `m`, times the `parent` clip)
/// over `bounds`, by row bands.
const ClipMaskJob = struct {
    bounds: IRect,
    data: []u8,
    sh: Shape,
    parent: ?*const Mask,
    m: Mat,
    inv: Mat,
    translate: bool,
    pub fn run(j: *const ClipMaskJob, band: IRect) void {
        clipMaskRows(j, band);
    }
};

fn clipMaskRows(j: *const ClipMaskJob, band: IRect) void {
    const data = j.data;
    const bounds = j.bounds;
    const sh = j.sh;
    const parent = j.parent;
    const m = j.m;
    const inv = j.inv;
    const translate = j.translate;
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
        x_loop: while (x < band.x1) : (x += 1) {
            if (x == span[0] and span[1] > span[0]) {
                x = span[1] - 1;
                continue :x_loop;
            }
            const i = row + @as(usize, @intCast(x - bounds.x0));
            const pc: f32 = if (parent) |pm| @as(f32, @floatFromInt(pm.at(x, y))) / 255 else 1;
            if (pc == 0) {
                data[i] = 0;
                continue :x_loop;
            }
            const fx: f32 = @floatFromInt(x);
            const fy: f32 = @floatFromInt(y);
            const cov: f32 = if (translate) blk: {
                const x0 = fx - m[2];
                const y0 = fy - m[5];
                break :blk sh.classify(x0, y0, x0 + 1, y0 + 1) orelse @as(f32, @floatFromInt(sh.hits(x0, y0))) / (ss * ss);
            } else @as(f32, @floatFromInt(transformedHits(sh, inv, grid, fx, fy))) / (ss * ss);
            data[i] = @intFromFloat(@round(cov * pc * 255));
        }
    }
}

pub fn pushLayer(r: *Renderer, x: anytype) !void {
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
            try applyFilters(r.gpa, r.par(), &tmp, x.backdrop);
            // Copy back within the shape.
            const sh: Shape = if (shape.isRect()) .{ .rect = shape.rect } else .{ .rrect = shape };
            const inv = invert(m) orelse ident;
            area = area.intersect(region).intersect(layer.target.rect());
            var yy = area.y0;
            while (yy < area.y1) : (yy += 1) {
                var xx = area.x0;
                xx_loop: while (xx < area.x1) : (xx += 1) {
                    var hits: u32 = 0;
                    for (ss_offsets) |oy| for (ss_offsets) |ox| {
                        const s = apply(inv, @as(f32, @floatFromInt(xx)) + ox, @as(f32, @floatFromInt(yy)) + oy);
                        if (sh.contains(s[0], s[1])) hits += 1;
                    };
                    if (hits == 0) continue :xx_loop;
                    const cov = @as(f32, @floatFromInt(hits)) / (ss * ss) * (if (r.clip()) |cm| @as(f32, @floatFromInt(cm.at(xx, yy))) / 255 else 1);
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

pub fn popLayer(r: *Renderer) !void {
    var layer = r.layers.pop() orelse return;
    defer r.gpa.free(layer.target.px);
    if (!try r.finishLayer(&layer)) return;
    r.compositeLayer(&layer);
}

/// Applies a popped layer's filters, masks and text mask; false if it
/// has nothing drawn.
pub fn finishLayer(r: *Renderer, layer: *Layer) !bool {
    layer.target.dirty = layer.target.dirty.intersect(layer.target.rect());
    if (layer.target.dirty.empty()) return false;
    try applyFilters(r.gpa, r.par(), &layer.target, layer.filters);
    if (layer.masks.len > 0) try r.applyMasks(layer);
    if (layer.text_mask.len > 0) try r.applyTextMask(layer);
    return true;
}

/// Composites a finished layer onto the current target.
pub fn compositeLayer(r: *Renderer, layer: *const Layer) void {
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
        j_loop: for (0..n) |j| {
            const s = srow[j * 4 ..][0..4];
            if (s[3] == 0 and layer.blend != .plus_lighter) continue :j_loop;
            var k = layer.opacity;
            if (cm) |m| k *= @as(f32, @floatFromInt(m.at(area.x0 + @as(i32, @intCast(j)), y))) / 255;
            if (k <= 0) continue :j_loop;
            const d = drow[j * 4 ..][0..4];
            const sv: u32 = @bitCast(s.*);
            const dv: u32 = @bitCast(d.*);
            const kv: u32 = @bitCast(k);
            if (have_last and sv == last_s and dv == last_d and kv == last_k) {
                d.* = @bitCast(last_out);
                continue :j_loop;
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
pub fn applyTextMask(r: *Renderer, layer: *Layer) !void {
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
pub fn applyMasks(r: *Renderer, layer: *Layer) !void {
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
            k_loop: while (k > 0) {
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
                    continue :k_loop;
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

// ----------------------------------------------------------------------
// Shadows

pub fn drawShadow(r: *Renderer, x: anytype) !void {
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
pub fn coverageMask(r: *Renderer, shape: Shape, area: IRect) !Mask {
    const job = try CoverageJob.init(r.gpa, r.matrix(), shape, area);
    r.forRows(area, &job);
    return .{ .bounds = area, .data = job.data };
}

/// Blends `color` through `mask`, restricted to `within` (local shape).
pub fn blendMask(r: *Renderer, mask: anytype, color: Color, within: Shape) !void {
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
        pub fn run(j: *const @This(), band: IRect) void {
            blendMaskRows(j, band);
        }
    };
    const job: Job = .{ .t = t, .mask = mask, .color = color, .within = within, .cm = cm, .m = m, .inv = inv, .translate = translate, .spans = spans, .y0 = area.y0 };
    if (spans) |sp| r.forRowsWeighted(area, sp, &job) else r.forRows(area, &job);
}

/// forRows() with bands of about equal work, a row's work being its
/// pixels outside its skipped run.
pub fn forRowsWeighted(r: *const Renderer, area: IRect, skips: []const [2]i32, job: anytype) void {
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
    g.await(io) catch g.cancel(io);
}

/// blendMask()'s rows `area` (`j`: its job).
fn blendMaskRows(j: anytype, area: IRect) void {
    const t = j.t;
    const mask = j.mask;
    const color = j.color;
    const within = j.within;
    const cm = j.cm;
    const m = j.m;
    const inv = j.inv;
    const translate = j.translate;
    const spans = j.spans;
    const spans_y0 = j.y0;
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
        x_loop: while (x < area.x1) : (x += 1) {
            if (x == skip[0] and skip[1] > skip[0]) {
                x = skip[1] - 1;
                continue :x_loop;
            }
            const mv = mask.at(x, y);
            if (mv == 0) continue :x_loop;
            var cov = @as(f32, @floatFromInt(mv)) / 255;
            if (cm) |mm| cov *= @as(f32, @floatFromInt(mm.at(x, y))) / 255;
            if (cov <= 0) continue :x_loop;
            const fx: f32 = @floatFromInt(x);
            const fy: f32 = @floatFromInt(y);
            const wc: f32 = if (x < reach[0] or x >= reach[1]) 1 else if (translate) blk: {
                const x0 = fx - m[2];
                const y0 = fy - m[5];
                break :blk within.classify(x0, y0, x0 + 1, y0 + 1) orelse @as(f32, @floatFromInt(within.hits(x0, y0))) / (ss * ss);
            } else @as(f32, @floatFromInt(transformedHits(within, inv, grid, fx, fy))) / (ss * ss);
            if (wc <= 0) continue :x_loop;
            {
                const i = t.idx(x, y);
                cache.blend(t.px[i..][0..4], color, cov * wc);
            }
        }
    }
}

/// Coverage of a shape (local, under `m`) over a device area, by row
/// bands (see Renderer.coverageMask).
pub const CoverageJob = struct {
    area: IRect,
    data: []u8,
    shape: Shape,
    m: Mat,
    inv: Mat,
    translate: bool,

    pub fn init(gpa: std.mem.Allocator, m: Mat, shape: Shape, area: IRect) !CoverageJob {
        const w: usize = @intCast(area.x1 - area.x0);
        const h: usize = @intCast(area.y1 - area.y0);
        return .{ .area = area, .data = try gpa.alloc(u8, w * h), .shape = shape, .m = m, .inv = invert(m) orelse ident, .translate = isTranslate(m) };
    }

    pub fn run(j: *const @This(), band: IRect) void {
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
            x_loop: while (x < xb) : (x += 1) {
                if (x == span[0] and span[1] > span[0]) {
                    x = span[1] - 1;
                    continue :x_loop;
                }
                const fx: f32 = @floatFromInt(x);
                const fy: f32 = @floatFromInt(y);
                const cov: f32 = if (j.translate) blk: {
                    const x0 = fx - m_[2];
                    const y0 = fy - m_[5];
                    break :blk j.shape.classify(x0, y0, x0 + 1, y0 + 1) orelse @as(f32, @floatFromInt(j.shape.hits(x0, y0))) / (ss * ss);
                } else @as(f32, @floatFromInt(transformedHits(j.shape, j.inv, grid, fx, fy))) / (ss * ss);
                j.data[@as(usize, @intCast(y - j.area.y0)) * w_ + @as(usize, @intCast(x - j.area.x0))] = @intFromFloat(@round(cov * 255));
            }
        }
    }
};

/// An outer box shadow's blurred mask computed before drawing (see
/// Renderer.prepareShadows).
pub const PreparedShadow = struct {
    cmd: usize,
    m: Mat,
    shape: Shape,
    area: IRect,
    sigma: f32,
    cols: ?ColumnMask = null,
};
