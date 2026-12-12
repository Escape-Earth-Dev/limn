//! `limn bench`, `limn stylebench` and `limn cqcheck`: pipeline timings,
//! style computation timings, and the container query measuring check.

const std = @import("std");
const lib = @import("limn");
const fonts_mod = @import("fonts.zig");
const Images = @import("images.zig").Images;
const raster = @import("raster.zig");
const Page = @import("page.zig").Page;
const Sampler = @import("sampler.zig").Sampler;
const timing = @import("timing.zig");
const msSince = timing.msSince;
const phaseHook = timing.phaseHook;
const phase_sampling = &timing.phase_sampling;

const stage_names = [_][]const u8{ "ua-sheet", "parse+css", "styles", "layout", "paint", "raster", "total" };

const BenchOptions = struct {
    width: f32 = 1366,
    iters: usize = 5,
    profile: bool = false,
    serial: bool = false,
    /// --frame: rasterize one viewport (what an interactive frame redraws).
    frame: bool = false,
    /// --warm: the renderer (its glyphs and gradient tables), the decoded
    /// images and the canvas are kept between iterations, as an app
    /// redrawing a page keeps them: the best time is a redraw. (By default
    /// every iteration starts cold, as a page load does.)
    warm: bool = false,
    /// --sample <stage>: sampling profile of one stage (all iterations).
    sample_stage: ?usize = null,

    fn parse(args: []const [:0]const u8) !BenchOptions {
        var o: BenchOptions = .{};
        for (args[3..]) |a| {
            if (std.mem.eql(u8, a, "--profile")) o.profile = true;
            if (std.mem.eql(u8, a, "--serial")) o.serial = true;
            if (std.mem.eql(u8, a, "--frame")) o.frame = true;
            if (std.mem.eql(u8, a, "--warm")) o.warm = true;
        }
        var i: usize = 3;
        while (i + 1 < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--width")) o.width = try std.fmt.parseFloat(f32, args[i + 1]);
            if (std.mem.eql(u8, args[i], "--iters")) o.iters = try std.fmt.parseInt(usize, args[i + 1], 10);
            if (std.mem.eql(u8, args[i], "--sample")) {
                for (stage_names, 0..) |n, k| if (std.mem.eql(u8, n, args[i + 1])) {
                    o.sample_stage = k;
                };
                if (o.sample_stage == null) return error.UnknownStage;
            }
        }
        return o;
    }
};

/// Times each pipeline stage (best of N runs, milliseconds).
pub fn bench(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    const opt = try BenchOptions.parse(args);
    const width = opt.width;
    const serial = opt.serial;
    const warm = opt.warm;
    var profile = opt.profile;
    const sample_stage = opt.sample_stage;
    const sampler: ?*Sampler = if (sample_stage != null) try Sampler.init(gpa) else null;
    defer if (sampler) |sp| sp.report(gpa);
    const html = try std.Io.Dir.cwd().readFileAlloc(io, args[2], gpa, .limited(64 << 20));
    defer gpa.free(html);
    const height: f32 = 900;
    const names = stage_names;
    var best: [names.len]f64 = @splat(std.math.inf(f64));
    var fonts = try fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    var px: u64 = 0;
    var warm_images = Images.init(gpa, io, std.Io.Dir.path.dirname(args[2]) orelse ".");
    defer warm_images.deinit();
    var warm_renderer: raster.Renderer = .{ .gpa = gpa, .fonts = &fonts, .images = &warm_images, .io = if (serial) null else io };
    defer warm_renderer.deinit();
    var warm_canvas: ?raster.Canvas = null;
    defer if (warm_canvas) |*cv| cv.deinit();
    for (0..opt.iters) |_| {
        var t: [names.len]f64 = @splat(0);
        var mark = std.Io.Clock.Timestamp.now(io, .awake);
        var stage: usize = 0;
        const Lap = struct {
            io: std.Io,
            sampler: ?*Sampler,
            sample_stage: ?usize,
            stage: *usize,
            fn lap(l: @This(), m: *std.Io.Clock.Timestamp) f64 {
                if (l.sampler) |sp| sp.pause();
                const now = std.Io.Clock.Timestamp.now(l.io, .awake);
                const d = m.durationTo(now);
                m.* = now;
                l.stage.* += 1;
                if (l.sampler) |sp| if (l.sample_stage.? == l.stage.*) sp.unpause();
                return @as(f64, @floatFromInt(d.raw.nanoseconds)) / 1e6;
            }
        };
        const lp: Lap = .{ .io = io, .sampler = sampler, .sample_stage = sample_stage, .stage = &stage };
        if (sampler) |sp| if (sample_stage.? == 0) sp.unpause();
        var ua = try lib.style.Stylesheet.userAgent(gpa);
        defer ua.deinit();
        t[0] = lp.lap(&mark);
        const page = try Page.init(gpa, io, &ua, args[2], html);
        defer page.deinit();
        t[1] = lp.lap(&mark);
        var cold_images = Images.init(gpa, io, page.base_dir);
        defer cold_images.deinit();
        const images = if (warm) &warm_images else &cold_images;
        // (Image files are read alongside styling.)
        var preload: std.Io.Group = .init;
        preload.async(io, Images.preload, .{ images, page.doc, io });
        // (--serial: styles and layout on one thread too.)
        var styles = if (serial)
            try lib.style.computeDocumentWithContainers(.{ .gpa = gpa, .scratch = page.scratch.allocator(), .doc = page.doc, .sheets = page.sheets, .text = fonts.backend(), .images = null }, .{ .viewport_width = width, .viewport_height = height, .text = fonts.backend(), .state = page.state(), .io = null })
        else
            try page.computeStyles(width, height, fonts.backend());
        defer styles.deinit();
        t[2] = lp.lap(&mark);
        // (Layout waits for the image files still being read.)
        try preload.await(io);
        var layout_arena = lib.ChunkArena.init(gpa);
        defer layout_arena.deinit();
        const result = try lib.layout.layoutDocument(layout_arena.allocator(), page.doc, &styles, .{ .width = width, .height = height, .io = if (serial) null else io }, fonts.backend(), images.backend());
        t[3] = lp.lap(&mark);
        const list = try lib.paint.build(layout_arena.allocator(), &result, fonts.backend());
        t[4] = lp.lap(&mark);
        const w: u32 = @intFromFloat(@ceil(list.width));
        const h: u32 = if (opt.frame) @min(@as(u32, @intFromFloat(height)), @as(u32, @intFromFloat(@ceil(list.height)))) else @intFromFloat(@ceil(list.height));
        px = @as(u64, w) * h;
        // (The cold canvas and renderer are freed after the stage is timed.)
        var cold_canvas: ?raster.Canvas = null;
        defer if (cold_canvas) |*cv| cv.deinit();
        var cold_renderer: raster.Renderer = .{ .gpa = gpa, .fonts = &fonts, .images = &cold_images, .profile = profile, .io = if (serial) null else io };
        defer cold_renderer.deinit();
        if (warm) {
            if (warm_canvas) |*cv| {
                if (cv.width == w and cv.height == h) cv.clear(lib.css.values.Color.white) else {
                    cv.deinit();
                    warm_canvas = null;
                }
            }
            if (warm_canvas == null) warm_canvas = try raster.Canvas.initIo(gpa, w, h, lib.css.values.Color.white, io);
            warm_renderer.profile = profile;
            try warm_renderer.render(&warm_canvas.?, list);
        } else {
            cold_canvas = try raster.Canvas.initIo(gpa, w, h, lib.css.values.Color.white, io);
            try cold_renderer.render(&cold_canvas.?, list);
        }
        profile = false;
        t[5] = lp.lap(&mark);
        t[6] = t[0] + t[1] + t[2] + t[3] + t[4] + t[5];
        for (&best, t) |*b, x| b.* = @min(b.*, x);
    }
    for (names, best) |n, b| std.debug.print("{s:<10} {d:>9.2} ms\n", .{ n, b });
    std.debug.print("canvas     {d:.1} Mpx\n", .{@as(f64, @floatFromInt(px)) / 1e6});
    std.debug.print("style      {d} bytes, {d} properties, specified value {d} bytes\n", .{ @sizeOf(lib.style.ComputedStyle), lib.css.properties.count, @sizeOf(lib.css.properties.Specified) });
}

/// `limn cqcheck <page> [--width W]`: compares the container sizes of
/// the trimmed measuring layout with those of a full one.
pub fn cqCheck(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    var width: f32 = 1366;
    var i: usize = 3;
    while (i + 1 < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--width")) width = try std.fmt.parseFloat(f32, args[i + 1]);
    }
    const html = try std.Io.Dir.cwd().readFileAlloc(io, args[2], gpa, .limited(64 << 20));
    defer gpa.free(html);
    var ua = try lib.style.Stylesheet.userAgent(gpa);
    defer ua.deinit();
    const page = try Page.init(gpa, io, &ua, args[2], html);
    defer page.deinit();
    var fonts = try fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    var images = Images.init(gpa, io, page.base_dir);
    defer images.deinit();
    const ctx: lib.style.Context = .{ .viewport_width = width, .viewport_height = 900, .text = fonts.backend(), .state = page.state(), .io = io };
    const r = try lib.style.containers.checkMeasure(gpa, page.doc, page.sheets, ctx, fonts.backend(), images.backend());
    std.debug.print("containers {d} mismatches {d}\n", .{ r[0], r[1] });
}

/// `limn stylebench <page> [--width W] [--iters N] [--serial] [--sample]`:
/// times style computation alone (the page parsed once), best and median
/// of N runs; --serial styles on one thread, --sample profiles it.
pub fn styleBench(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    // (Phase times: see the report.)
    lib.layout.engine.dbg_timing = true;
    var width: f32 = 1366;
    var iters: usize = 50;
    var serial = false;
    var sample = false;
    var plain = false;
    for (args[3..]) |a| {
        if (std.mem.eql(u8, a, "--plain")) plain = true;
        if (std.mem.eql(u8, a, "--full-measure")) lib.style.containers.measure_mode = false;
        if (std.mem.eql(u8, a, "--serial")) serial = true;
        if (std.mem.eql(u8, a, "--sample")) sample = true;
    }
    var i: usize = 3;
    while (i + 1 < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--width")) width = try std.fmt.parseFloat(f32, args[i + 1]);
        if (std.mem.eql(u8, args[i], "--iters")) iters = try std.fmt.parseInt(usize, args[i + 1], 10);
        // --sample-phase K: samples phase K of the measuring layouts only.
        if (std.mem.eql(u8, args[i], "--sample-phase")) {
            sample = true;
            phase_sampling.phase = try std.fmt.parseInt(usize, args[i + 1], 10);
        }
    }
    const sampler: ?*Sampler = if (sample) try Sampler.init(gpa) else null;
    defer if (sampler) |sp| sp.report(gpa);
    if (phase_sampling.phase != null) {
        phase_sampling.sampler = sampler;
        phase_sampling.in_relayout = true;
        lib.layout.engine.dbgPhaseHook = &phaseHook;
    }
    const html = try std.Io.Dir.cwd().readFileAlloc(io, args[2], gpa, .limited(64 << 20));
    defer gpa.free(html);
    var ua = try lib.style.Stylesheet.userAgent(gpa);
    defer ua.deinit();
    const page = try Page.init(gpa, io, &ua, args[2], html);
    defer page.deinit();
    var fonts = try fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    const ctx: lib.style.Context = .{ .viewport_width = width, .viewport_height = 900, .text = fonts.backend(), .state = page.state(), .io = if (serial) null else io };
    const times = try gpa.alloc(f64, iters);
    defer gpa.free(times);
    var count: usize = 0;
    for (times) |*t| {
        var mark = std.Io.Clock.Timestamp.now(io, .awake);
        if (phase_sampling.phase == null) if (sampler) |sp| sp.unpause();
        var st = if (plain) try lib.style.computeDocument(gpa, page.doc, page.sheets, ctx) else try lib.style.computeDocumentWithContainers(.{ .gpa = gpa, .scratch = page.scratch.allocator(), .doc = page.doc, .sheets = page.sheets, .text = fonts.backend(), .images = null }, ctx);
        if (sampler) |sp| sp.pause();
        t.* = msSince(io, &mark);
        count = st.map.count();
        st.deinit();
    }
    std.mem.sort(f64, times, {}, std.sort.asc(f64));
    {
        const ph = lib.layout.engine.dbg_phase;
        const it: f64 = @floatFromInt(iters + 1);
        std.debug.print("measure phases (ms per run): path {d:.3}, build {d:.3}, ctx {d:.3}, layout {d:.3}, positions {d:.3}\n", .{ @as(f64, @floatFromInt(ph[0])) / 1e6 / it, @as(f64, @floatFromInt(ph[1])) / 1e6 / it, @as(f64, @floatFromInt(ph[2])) / 1e6 / it, @as(f64, @floatFromInt(ph[3])) / 1e6 / it, @as(f64, @floatFromInt(ph[4])) / 1e6 / it });
    }
    std.debug.print("styles ({d} elements): best {d:.3} ms, median {d:.3} ms\n", .{ count, times[0], times[times.len / 2] });
}
