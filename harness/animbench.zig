//! `limn animbench <page.html> [--only ID] [--frames N] [--passes N]
//! [--width W] [--height H] [--raster] [--serial] [--sample] [--check]
//! [--png PREFIX --at F1,F2,...] [--toggle ID] [--chain-mb N]`: animation frames through a
//! lib.View, 60 per second: per frame View.setTime() + View.frame() (styles,
//! layout, display list), and with --raster the redraw of what the frame
//! damaged (or of everything, for a full frame). Prints JSON: per frame the
//! best of N passes, their median and best, and where the time went (the
//! View's own stage timers and the raster).
//!
//! --only ID   everything in <body> but the element with that id is removed
//!             first (one section of tests/bench/animations.html).
//! --toggle ID the class "on" of that element (default: "transitions") is
//!             set or removed every 30 frames: starts its transitions.
//! --chain-mb N the memory the view's updates may hold before it starts over
//!             (lib.view.min_chain_bytes; default 4).
//! --each-rect with --raster: one redraw per damage rect (not merged into
//!             rows first, Renderer.renderRects).
//! --check     every frame's display list must equal one built from scratch
//!             and its damage redraw a full render (viewcheck's checks).
//! --png P --at 7,60: writes P-<frame>.png, a full render after those
//!             frames (for comparing builds byte for byte).

const std = @import("std");
const lib = @import("limn");
const fonts_mod = @import("fonts.zig");
const Images = @import("images.zig").Images;
const raster = @import("raster.zig");
const Page = @import("page.zig").Page;
const Checker = @import("viewcheck.zig").Checker;
const Sampler = @import("sampler.zig").Sampler;

const Stage = struct { frame: f64 = 0, style: f64 = 0, layout: f64 = 0, paint: f64 = 0, raster: f64 = 0 };

const Options = struct {
    width: f32 = 1366,
    height: f32 = 900,
    frames: usize = 240,
    passes: usize = 5,
    only: ?[]const u8 = null,
    toggle: []const u8 = "transitions",
    do_raster: bool = false,
    serial: bool = false,
    sample: bool = false,
    check: bool = false,
    each_rect: bool = false,
    png: ?[]const u8 = null,
    at: []const u8 = "",
};

/// The command line's options (--chain-mb sets lib.view.min_chain_bytes).
fn parseOptions(args: []const [:0]const u8) !Options {
    var o: Options = .{};
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--raster")) o.do_raster = true;
        if (std.mem.eql(u8, a, "--serial")) o.serial = true;
        if (std.mem.eql(u8, a, "--sample")) o.sample = true;
        if (std.mem.eql(u8, a, "--check")) o.check = true;
        if (std.mem.eql(u8, a, "--each-rect")) o.each_rect = true;
        if (i + 1 >= args.len) continue;
        if (std.mem.eql(u8, a, "--width")) o.width = try std.fmt.parseFloat(f32, args[i + 1]);
        if (std.mem.eql(u8, a, "--height")) o.height = try std.fmt.parseFloat(f32, args[i + 1]);
        if (std.mem.eql(u8, a, "--frames")) o.frames = try std.fmt.parseInt(usize, args[i + 1], 10);
        if (std.mem.eql(u8, a, "--passes")) o.passes = try std.fmt.parseInt(usize, args[i + 1], 10);
        if (std.mem.eql(u8, a, "--only")) o.only = args[i + 1];
        if (std.mem.eql(u8, a, "--toggle")) o.toggle = args[i + 1];
        if (std.mem.eql(u8, a, "--png")) o.png = args[i + 1];
        if (std.mem.eql(u8, a, "--at")) o.at = args[i + 1];
        if (std.mem.eql(u8, a, "--chain-mb")) lib.view.min_chain_bytes = (try std.fmt.parseInt(usize, args[i + 1], 10)) << 20;
    }
    if (o.check or o.png != null) o.passes = 1;
    return o;
}

/// The page and what the passes measured.
const Bench = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    opt: Options,
    html: []const u8,
    fonts: *fonts_mod.Fonts,
    images: *Images,
    page: *Page,
    ua: *lib.style.Stylesheet,
    sampler: ?*Sampler,
    /// A frame's damage rectangles (kept for its capacity).
    rects: std.ArrayList(raster.IRect) = .empty,
    /// Per frame: the best of the passes.
    best: []Stage,
    /// The fastest pass's totals and counts.
    totals: Stage = .{ .frame = std.math.inf(f64) },
    full_frames: usize = 0,
    damage_rects: usize = 0,
    stats: lib.view.Stats = .{},
    cache_hits: u64 = 0,
    /// --check: the checker's mismatches over the passes.
    mismatches: usize = 0,
};

pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    if (args.len < 3) return error.Usage;
    const opt = try parseOptions(args);
    const sampler: ?*Sampler = if (opt.sample) try Sampler.init(gpa) else null;
    defer if (sampler) |sp| sp.report(gpa);

    const html = try std.Io.Dir.cwd().readFileAlloc(io, args[2], gpa, .limited(64 << 20));
    defer gpa.free(html);
    var fonts = try fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    var ua = try lib.style.Stylesheet.userAgent(gpa);
    defer ua.deinit();
    const page = try Page.init(gpa, io, &ua, args[2], html);
    defer page.deinit();
    var images = Images.init(gpa, io, page.base_dir);
    defer images.deinit();
    images.preload(page.doc, io);

    const best = try gpa.alloc(Stage, opt.frames);
    defer gpa.free(best);
    @memset(best, .{ .frame = std.math.inf(f64), .raster = std.math.inf(f64) });
    var b: Bench = .{ .gpa = gpa, .io = io, .opt = opt, .html = html, .fonts = &fonts, .images = &images, .page = page, .ua = &ua, .sampler = sampler, .best = best };
    defer b.rects.deinit(gpa);
    for (0..opt.passes) |_| try runPass(&b);
    if (opt.check) {
        if (b.mismatches > 0) return error.Mismatch;
        return;
    }
    try writeResult(&b);
}

/// One pass of the frames with a new view.
fn runPass(b: *Bench) !void {
    const gpa = b.gpa;
    const io = b.io;
    const opt = b.opt;
    const view = try lib.View.initHtml(gpa, b.html, .{ .width = opt.width, .height = opt.height, .text = b.fonts.backend(), .images = b.images.backend(), .loader = b.page.loader(), .io = io, .ua = b.ua });
    defer view.deinit();
    view.serial = opt.serial;
    view.setTime(0);
    _ = try view.frame();
    if (opt.only) |id| {
        const keep = view.elementById(id) orelse return error.NoSuchElement;
        const body = view.doc.body() orelse return error.NoBody;
        var it = body.first_child;
        while (it) |n| {
            it = n.next_sibling;
            if (n != keep) try view.remove(n);
        }
        _ = try view.frame();
    }
    const toggled = view.elementById(opt.toggle);
    var checker: Checker = .{ .gpa = gpa, .io = io, .view = view, .fonts = b.fonts, .images = b.images, .pixels = true };
    defer checker.deinit();
    if (opt.check) try checker.step("first", null);

    var canvas: ?raster.Canvas = null;
    defer if (canvas) |*cv| cv.deinit();
    var renderer: raster.Renderer = .{ .gpa = gpa, .fonts = b.fonts, .images = b.images, .io = if (opt.serial) null else io };
    defer renderer.deinit();
    if (opt.do_raster) {
        const l = view.displayList().?.*;
        canvas = try raster.Canvas.initIo(gpa, @intFromFloat(@ceil(l.width)), @intFromFloat(@ceil(l.height)), lib.css.values.Color.white, io);
        try renderer.render(&canvas.?, l);
    }

    var pass: Stage = .{};
    var pass_full: usize = 0;
    var pass_rects: usize = 0;
    const s0 = view.stats;
    var on = false;
    for (0..opt.frames) |k| {
        const t = @as(f64, @floatFromInt(k + 1)) / 60.0;
        const before = view.stats;
        if (b.sampler) |sp| sp.unpause();
        var mark = std.Io.Clock.Timestamp.now(io, .awake);
        if (toggled) |el| if (k % 30 == 0) {
            on = !on;
            try view.setAttribute(el, "class", if (on) "on" else "");
        };
        view.setTime(t);
        if (opt.check) {
            try checker.step("frame", null);
            continue;
        }
        const f = try view.frame();
        const frame_ms = msSince(io, &mark);
        if (b.sampler) |sp| sp.pause();
        var raster_ms: f64 = 0;
        if (opt.do_raster) {
            mark = std.Io.Clock.Timestamp.now(io, .awake);
            try redraw(b, &canvas.?, &renderer, f);
            raster_ms = msSince(io, &mark);
        }
        if (f.full) pass_full += 1;
        pass_rects += f.damage.len;
        const st = view.stats;
        const cur: Stage = .{
            .frame = frame_ms,
            .style = ns(st.style_ns - before.style_ns),
            .layout = ns(st.layout_ns - before.layout_ns),
            .paint = ns(st.paint_ns - before.paint_ns),
            .raster = raster_ms,
        };
        pass.frame += cur.frame;
        pass.style += cur.style;
        pass.layout += cur.layout;
        pass.paint += cur.paint;
        pass.raster += cur.raster;
        const best = &b.best[k];
        if (cur.frame < best.frame) {
            best.frame = cur.frame;
            best.style = cur.style;
            best.layout = cur.layout;
            best.paint = cur.paint;
        }
        best.raster = @min(best.raster, cur.raster);
        if (opt.png) |prefix| try writePngAt(b, prefix, k + 1, f.list.*);
    }
    if (opt.check) {
        checker.report();
        b.mismatches += checker.list_mismatches + checker.pixel_mismatches + checker.hit_mismatches;
        return;
    }
    if (pass.frame < b.totals.frame) {
        b.totals = pass;
        b.full_frames = pass_full;
        b.cache_hits = view.anim_cache.hits;
        b.damage_rects = pass_rects;
        const s1 = view.stats;
        b.stats = .{
            .full_styles = s1.full_styles - s0.full_styles,
            .restyles = s1.restyles - s0.restyles,
            .paint_only = s1.paint_only - s0.paint_only,
            .relayouts = s1.relayouts - s0.relayouts,
            .full_layouts = s1.full_layouts - s0.full_layouts,
            .list_builds = s1.list_builds - s0.list_builds,
            .list_updates = s1.list_updates - s0.list_updates,
        };
    }
}

/// --raster: what the frame damaged drawn again (all of it for a full frame
/// or a new size).
fn redraw(b: *Bench, canvas: *raster.Canvas, renderer: *raster.Renderer, f: lib.view.Frame) !void {
    const l = f.list.*;
    const w: u32 = @intFromFloat(@ceil(l.width));
    const h: u32 = @intFromFloat(@ceil(l.height));
    if (f.full or canvas.width != w or canvas.height != h) {
        if (canvas.width != w or canvas.height != h) {
            canvas.deinit();
            canvas.* = try raster.Canvas.initIo(b.gpa, w, h, lib.css.values.Color.white, b.io);
        }
        try renderer.render(canvas, l);
        return;
    }
    b.rects.clearRetainingCapacity();
    for (f.damage) |d| try b.rects.append(b.gpa, .{ .x0 = @intFromFloat(@floor(d.x)), .y0 = @intFromFloat(@floor(d.y)), .x1 = @intFromFloat(@ceil(d.x + d.w)), .y1 = @intFromFloat(@ceil(d.y + d.h)) });
    if (b.opt.each_rect) {
        for (b.rects.items) |rect| try renderer.renderRect(canvas, l, rect, l.background);
    } else try renderer.renderRects(canvas, l, b.rects.items, l.background);
}

/// --png P --at F1,F2,...: a full render after frame `frame` when it is one
/// of those.
fn writePngAt(b: *Bench, prefix: []const u8, frame: usize, l: lib.paint.DisplayList) !void {
    var tok = std.mem.tokenizeScalar(u8, b.opt.at, ',');
    while (tok.next()) |x| if ((std.fmt.parseInt(usize, x, 10) catch 0) == frame) {
        var cv = try raster.Canvas.initIo(b.gpa, @intFromFloat(@ceil(l.width)), @intFromFloat(@ceil(l.height)), lib.css.values.Color.white, b.io);
        defer cv.deinit();
        var r2: raster.Renderer = .{ .gpa = b.gpa, .fonts = b.fonts, .images = b.images, .io = b.io };
        defer r2.deinit();
        try r2.render(&cv, l);
        var buf: [512]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&buf, "{s}-{d}.png", .{ prefix, frame }, 0);
        try raster.writePngIo(&cv, path, b.io);
    };
}

fn writeResult(b: *const Bench) !void {
    const opt = b.opt;
    const frames = opt.frames;
    var arena = std.heap.ArenaAllocator.init(b.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const fr = try a.alloc(f64, frames);
    const rs = try a.alloc(f64, frames);
    var sum: Stage = .{};
    for (b.best, 0..) |x, k| {
        fr[k] = x.frame;
        rs[k] = x.raster;
        sum.frame += x.frame;
        sum.style += x.style;
        sum.layout += x.layout;
        sum.paint += x.paint;
        sum.raster += x.raster;
    }
    std.mem.sort(f64, fr, {}, std.sort.asc(f64));
    std.mem.sort(f64, rs, {}, std.sort.asc(f64));
    const n: f64 = @floatFromInt(@max(frames, 1));
    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(b.io, &out_buf);
    const w = &stdout.interface;
    try w.print("{{\"only\": \"{s}\", \"frames\": {d}, \"passes\": {d}, \"serial\": {}, ", .{ opt.only orelse "all", frames, opt.passes, opt.serial });
    try w.print("\"median\": {d:.4}, \"best\": {d:.4}, \"p90\": {d:.4}, \"worst\": {d:.4}, \"mean\": {d:.4}, ", .{ fr[frames / 2], fr[0], fr[frames * 9 / 10], fr[frames - 1], sum.frame / n });
    try w.print("\"style\": {d:.4}, \"layout\": {d:.4}, \"paint\": {d:.4}, ", .{ sum.style / n, sum.layout / n, sum.paint / n });
    if (opt.do_raster) try w.print("\"raster_median\": {d:.4}, \"raster_best\": {d:.4}, \"raster_mean\": {d:.4}, ", .{ rs[frames / 2], rs[0], sum.raster / n });
    try w.print("\"cache_hits\": {d:.1}, ", .{@as(f64, @floatFromInt(b.cache_hits)) / n});
    const st = b.stats;
    try w.print("\"full_frames\": {d}, \"damage_rects\": {d:.1}, \"restyles\": {d}, \"paint_only\": {d}, \"relayouts\": {d}, \"full_layouts\": {d}, \"list_builds\": {d}, \"list_updates\": {d}}}\n", .{ b.full_frames, @as(f64, @floatFromInt(b.damage_rects)) / n, st.restyles, st.paint_only, st.relayouts, st.full_layouts, st.list_builds, st.list_updates });
    try w.flush();
}

fn ns(x: u64) f64 {
    return @as(f64, @floatFromInt(x)) / 1e6;
}

fn msSince(io: std.Io, mark: *std.Io.Clock.Timestamp) f64 {
    const now = std.Io.Clock.Timestamp.now(io, .awake);
    const d = mark.durationTo(now);
    mark.* = now;
    return @as(f64, @floatFromInt(d.raw.nanoseconds)) / 1e6;
}
