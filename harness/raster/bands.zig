//! Band-parallel rendering: the display list is planned once (glyphs,
//! gradient tables, layers, shadows) and drawn as horizontal bands in
//! parallel.

const std = @import("std");
const limn_text = @import("limn_text");
const lib = @import("limn");
const dl = lib.paint;
const Color = lib.css.values.Color;
const fonts_mod = @import("../fonts.zig");
const Image = @import("../images.zig").Image;
const RectF = dl.RectF;
const RRect = dl.RRect;
const fillBytes = @import("../raster.zig").fillBytes;
const fillWords = @import("../raster.zig").fillWords;
const Mask = @import("../raster.zig").Mask;
const Layer = @import("../raster.zig").Layer;
const GlyphKey = @import("../raster.zig").GlyphKey;
const GlyphBitmap = @import("../raster.zig").GlyphBitmap;
const Source = @import("../raster.zig").Source;
const lut_size = @import("../raster.zig").lut_size;
const Renderer = @import("../raster.zig").Renderer;
const outsetRRect = @import("borders.zig").outsetRRect;
const blendPixel = @import("fill.zig").blendPixel;
const sampleImage = @import("fill.zig").sampleImage;
const snap = @import("fill.zig").snap;
const ColumnMask = @import("filters.zig").ColumnMask;
const blurMaskColumns = @import("filters.zig").blurMaskColumns;
const blurMask = @import("filters.zig").blurMask;
const outsetRect = @import("filters.zig").outsetRect;
const Mat = @import("geom.zig").Mat;
const mul = @import("geom.zig").mul;
const isTranslate = @import("geom.zig").isTranslate;
const IRect = @import("geom.zig").IRect;
const deviceBounds = @import("geom.zig").deviceBounds;
const Shape = @import("geom.zig").Shape;
const Par = @import("geom.zig").Par;
const clipShape = @import("layers.zig").clipShape;
const CoverageJob = @import("layers.zig").CoverageJob;
const blurredTextArea = @import("text.zig").blurredTextArea;

// ----------------------------------------------------------------------
// Band-parallel rendering

/// Renders the display list as horizontal bands in parallel, each band
/// running every command restricted to its rows. Everything whose
/// result depends on a whole area (shadow and text-shadow blurs, layers
/// with blur/drop-shadow filters, masks or text masks, image sampling)
/// is computed for the whole canvas first, exactly as drawing would.
/// Returns false (nothing drawn) when the list can't be split this way
/// (backdrop filters read what the other bands draw).
pub fn renderBands(r: *Renderer, cmds: []const dl.Command) !bool {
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
    g.await(io) catch g.cancel(io);
    if (worker.failed.load(.monotonic)) return error.OutOfMemory;
    return true;
}

/// Runs the commands for rows [y0, y1) of the canvas.
pub fn renderBand(r: *Renderer, plan: *const BandPlan, cmds: []const dl.Command, y0: u32, y1: u32) !void {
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
pub fn planBands(r: *Renderer, plan: *BandPlan, cmds: []const dl.Command) !bool {
    const a = r.gpa;
    // (Tables added to the cache are filled however planning ends.)
    defer r.fillLuts(plan);
    var tasks: std.ArrayList(BandTask) = .empty;
    defer tasks.deinit(a);
    if (!try r.planCommands(plan, &tasks, cmds)) return false;
    // The new gradient tables, all at once (before anything reads them).
    r.fillLuts(plan);
    try r.runBandTasks(plan, tasks.items, cmds);
    return true;
}

/// planBands()' walk over the commands: layer indices and ends, command
/// bounds and damage, and the tasks to compute before drawing. False if
/// band rendering doesn't apply.
pub fn planCommands(r: *Renderer, plan: *BandPlan, tasks: *std.ArrayList(BandTask), cmds: []const dl.Command) !bool {
    const a = r.gpa;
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
                try r.planCommand(plan, tasks, cmd, .{ .index = ci, .m = m, .clip_bounds = clip_bounds });
                plan.damage[ci] = plan.bounds[ci];
            },
        }
    }
    return true;
}

/// Computes planBands()' tasks, prepared layers and missing glyphs (in
/// parallel) and adds the results to the plan.
pub fn runBandTasks(r: *Renderer, plan: *BandPlan, tasks: []BandTask, cmds: []const dl.Command) !void {
    const a = r.gpa;
    // Large shadow masks use all threads themselves, first.
    for (tasks) |*t| if (t.kind != .text and t.cost() > 1 << 20) t.run(a, r.par());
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
        pub fn run(j: *@This(), lo: usize, scratch: std.mem.Allocator) void {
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
                if (t.kind != .text) t.run(j.r.gpa, .{});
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
    var job: Job = .{ .r = r, .plan = plan, .cmds = cmds, .tasks = tasks };
    r.par().eachCached(1 + tasks.len + plan.pending.items.len, a, &job);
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
        tasks: []BandTask,
        pub fn run(j: *const @This(), lo: usize, hi: usize) void {
            for (j.tasks[lo..hi]) |*t| if (t.kind == .text) t.run(j.gpa, .{});
        }
    };
    r.par().each(tasks.len, &TextJob{ .gpa = a, .tasks = tasks });
    for (tasks) |*t| try t.store(a, plan);
    for (tasks) |t| if (t.failed) return error.OutOfMemory;
}

/// Plans one drawing command outside prepared layers.
pub fn planCommand(r: *Renderer, plan: *BandPlan, tasks: *std.ArrayList(BandTask), cmd: dl.Command, at: CommandPlace) !void {
    const a = r.gpa;
    const ci = at.index;
    const m = at.m;
    const clip_bounds = at.clip_bounds;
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
pub fn placeGlyphs(r: *Renderer, plan: *BandPlan, t: anytype, m: Mat) ![]PlacedGlyph {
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
        var placed: PlacedGlyph = .{ .bm = .empty, .x = x, .key = key };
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
pub fn drawPlannedText(r: *Renderer, plan: *const BandPlan, t: anytype) !void {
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
            xx_loop: while (xx < area.x1) : (xx += 1) {
                const mv = mask.at(xx, yy);
                if (mv == 0) continue :xx_loop;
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
pub fn drawPreparedShadow(r: *Renderer, plan: *const BandPlan, x: anytype) !void {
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
pub fn prepareLayer(r: *Renderer, plan: *BandPlan, cmds: []const dl.Command, pi: usize, x: anytype) !void {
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

/// Where a command is drawn, for Renderer.planCommand().
const CommandPlace = struct { index: usize, m: Mat, clip_bounds: IRect };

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
    key: GlyphKey = .{ .face = 0, .glyph = 0, .size_bits = 0, .sub = 0 },
    bm: GlyphBitmap = .empty,
    pending: u32 = no_pending,
};

/// A glyph band planning found missing from the cache.
const PendingGlyph = struct {
    key: GlyphKey,
    face: *fonts_mod.Face,
    glyph: c_int,
    size: f32,
    sub: u8,
    bm: GlyphBitmap = .empty,
    failed: bool = false,
};

/// A gradient table band planning found missing from the cache.
pub const PendingLut = struct { g: *const dl.Gradient, lut: *[lut_size]Color, lo: f32, hi: f32 };

/// What band rendering prepares before splitting the canvas.
pub const BandPlan = struct {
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

    pub fn deinit(p: *BandPlan, gpa: std.mem.Allocator) void {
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
    failed: bool = false,

    fn cost(t: *const BandTask) i64 {
        return @as(i64, t.area.x1 - t.area.x0) * (t.area.y1 - t.area.y0);
    }

    fn run(t: *BandTask, gpa: std.mem.Allocator, p: Par) void {
        if (t.done) return;
        t.done = true;
        // (Out of memory: nothing is stored; planning then fails.)
        t.compute(gpa, p) catch {
            t.failed = true;
        };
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
                        xx_loop: while (xx < bm.w) : (xx += 1) {
                            const gx = bx + xx;
                            const gy = by + yy;
                            if (gx < area.x0 or gy < area.y0 or gx >= area.x1 or gy >= area.y1) continue :xx_loop;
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
