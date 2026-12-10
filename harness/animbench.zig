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

pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    if (args.len < 3) return error.Usage;
    var width: f32 = 1366;
    var height: f32 = 900;
    var frames: usize = 240;
    var passes: usize = 5;
    var only: ?[]const u8 = null;
    var toggle: []const u8 = "transitions";
    var do_raster = false;
    var serial = false;
    var sample = false;
    var check = false;
    var each_rect = false;
    var rects: std.ArrayList(raster.IRect) = .empty;
    defer rects.deinit(gpa);
    var png: ?[]const u8 = null;
    var at: []const u8 = "";
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--raster")) do_raster = true;
        if (std.mem.eql(u8, a, "--serial")) serial = true;
        if (std.mem.eql(u8, a, "--sample")) sample = true;
        if (std.mem.eql(u8, a, "--check")) check = true;
        if (std.mem.eql(u8, a, "--each-rect")) each_rect = true;
        if (i + 1 >= args.len) continue;
        if (std.mem.eql(u8, a, "--width")) width = try std.fmt.parseFloat(f32, args[i + 1]);
        if (std.mem.eql(u8, a, "--height")) height = try std.fmt.parseFloat(f32, args[i + 1]);
        if (std.mem.eql(u8, a, "--frames")) frames = try std.fmt.parseInt(usize, args[i + 1], 10);
        if (std.mem.eql(u8, a, "--passes")) passes = try std.fmt.parseInt(usize, args[i + 1], 10);
        if (std.mem.eql(u8, a, "--only")) only = args[i + 1];
        if (std.mem.eql(u8, a, "--toggle")) toggle = args[i + 1];
        if (std.mem.eql(u8, a, "--png")) png = args[i + 1];
        if (std.mem.eql(u8, a, "--at")) at = args[i + 1];
        if (std.mem.eql(u8, a, "--chain-mb")) lib.view.min_chain_bytes = (try std.fmt.parseInt(usize, args[i + 1], 10)) << 20;
    }
    if (check or png != null) passes = 1;
    const sampler: ?*Sampler = if (sample) try Sampler.init(gpa) else null;
    defer if (sampler) |sp| sp.report(gpa);

    const html = try std.Io.Dir.cwd().readFileAlloc(io, args[2], gpa, .limited(64 << 20));
    defer gpa.free(html);
    var fonts = fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    var ua = try lib.style.Stylesheet.userAgent(gpa);
    defer ua.deinit();
    const page = try Page.init(gpa, io, &ua, args[2], html);
    defer page.deinit();
    var images = Images.init(gpa, io, page.base_dir);
    defer images.deinit();
    images.preload(page.doc, io);

    // Per frame: the best of the passes.
    const best = try gpa.alloc(Stage, frames);
    defer gpa.free(best);
    @memset(best, .{ .frame = std.math.inf(f64), .raster = std.math.inf(f64) });
    var totals: Stage = .{ .frame = std.math.inf(f64) };
    var full_frames: usize = 0;
    var damage_rects: usize = 0;
    var stats: lib.view.Stats = .{};
    var mismatches: usize = 0;
    var cache_hits: u64 = 0;

    for (0..passes) |_| {
        const view = try lib.View.initHtml(gpa, html, .{ .width = width, .height = height, .text = fonts.backend(), .images = images.backend(), .loader = page.loader(), .io = io, .ua = &ua });
        defer view.deinit();
        view.serial = serial;
        view.setTime(0);
        _ = try view.frame();
        if (only) |id| {
            const keep = view.elementById(id) orelse return error.NoSuchElement;
            const body = view.doc.body() orelse return error.NoBody;
            var it = body.first_child;
            while (it) |n| {
                it = n.next_sibling;
                if (n != keep) try view.remove(n);
            }
            _ = try view.frame();
        }
        const toggled = view.elementById(toggle);
        var checker: Checker = .{ .gpa = gpa, .io = io, .view = view, .fonts = &fonts, .images = &images, .pixels = true };
        defer checker.deinit();
        if (check) try checker.step("first", null);

        var canvas: ?raster.Canvas = null;
        defer if (canvas) |*cv| cv.deinit();
        var renderer: raster.Renderer = .{ .gpa = gpa, .fonts = &fonts, .images = &images, .io = if (serial) null else io };
        defer renderer.deinit();
        if (do_raster) {
            const l = view.displayList().?.*;
            canvas = try raster.Canvas.initIo(gpa, @intFromFloat(@ceil(l.width)), @intFromFloat(@ceil(l.height)), lib.css.values.Color.white, io);
            try renderer.render(&canvas.?, l);
        }

        var pass: Stage = .{};
        var pass_full: usize = 0;
        var pass_rects: usize = 0;
        const s0 = view.stats;
        var on = false;
        for (0..frames) |k| {
            const t = @as(f64, @floatFromInt(k + 1)) / 60.0;
            const before = view.stats;
            if (sampler) |sp| sp.resume_();
            var mark = std.Io.Clock.Timestamp.now(io, .awake);
            if (toggled) |el| if (k % 30 == 0) {
                on = !on;
                try view.setAttribute(el, "class", if (on) "on" else "");
            };
            view.setTime(t);
            if (check) {
                try checker.step("frame", null);
                continue;
            }
            const f = try view.frame();
            const frame_ms = msSince(io, &mark);
            if (sampler) |sp| sp.pause();
            var raster_ms: f64 = 0;
            if (do_raster) {
                const l = f.list.*;
                const w: u32 = @intFromFloat(@ceil(l.width));
                const h: u32 = @intFromFloat(@ceil(l.height));
                mark = std.Io.Clock.Timestamp.now(io, .awake);
                if (f.full or canvas.?.width != w or canvas.?.height != h) {
                    if (canvas.?.width != w or canvas.?.height != h) {
                        canvas.?.deinit();
                        canvas = try raster.Canvas.initIo(gpa, w, h, lib.css.values.Color.white, io);
                    }
                    try renderer.render(&canvas.?, l);
                } else {
                    rects.clearRetainingCapacity();
                    for (f.damage) |d| try rects.append(gpa, .{ .x0 = @intFromFloat(@floor(d.x)), .y0 = @intFromFloat(@floor(d.y)), .x1 = @intFromFloat(@ceil(d.x + d.w)), .y1 = @intFromFloat(@ceil(d.y + d.h)) });
                    if (each_rect) {
                        for (rects.items) |rect| try renderer.renderRect(&canvas.?, l, rect, l.background);
                    } else try renderer.renderRects(&canvas.?, l, rects.items, l.background);
                }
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
            if (cur.frame < best[k].frame) {
                best[k].frame = cur.frame;
                best[k].style = cur.style;
                best[k].layout = cur.layout;
                best[k].paint = cur.paint;
            }
            best[k].raster = @min(best[k].raster, cur.raster);
            if (png) |prefix| {
                var tok = std.mem.tokenizeScalar(u8, at, ',');
                while (tok.next()) |x| if ((std.fmt.parseInt(usize, x, 10) catch 0) == k + 1) {
                    const l = f.list.*;
                    var cv = try raster.Canvas.initIo(gpa, @intFromFloat(@ceil(l.width)), @intFromFloat(@ceil(l.height)), lib.css.values.Color.white, io);
                    defer cv.deinit();
                    var r2: raster.Renderer = .{ .gpa = gpa, .fonts = &fonts, .images = &images, .io = io };
                    defer r2.deinit();
                    try r2.render(&cv, l);
                    var buf: [512]u8 = undefined;
                    const path = try std.fmt.bufPrintZ(&buf, "{s}-{d}.png", .{ prefix, k + 1 });
                    try raster.writePngIo(&cv, path, io);
                };
            }
        }
        if (check) {
            checker.report();
            mismatches += checker.list_mismatches + checker.pixel_mismatches + checker.hit_mismatches;
            continue;
        }
        if (pass.frame < totals.frame) {
            totals = pass;
            full_frames = pass_full;
            cache_hits = view.anim_cache.hits;
            damage_rects = pass_rects;
            const s1 = view.stats;
            stats = .{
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
    if (check) {
        if (mismatches > 0) return error.Mismatch;
        return;
    }

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const fr = try a.alloc(f64, frames);
    const rs = try a.alloc(f64, frames);
    var sum: Stage = .{};
    for (best, 0..) |b, k| {
        fr[k] = b.frame;
        rs[k] = b.raster;
        sum.frame += b.frame;
        sum.style += b.style;
        sum.layout += b.layout;
        sum.paint += b.paint;
        sum.raster += b.raster;
    }
    std.mem.sort(f64, fr, {}, std.sort.asc(f64));
    std.mem.sort(f64, rs, {}, std.sort.asc(f64));
    const n: f64 = @floatFromInt(@max(frames, 1));
    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    const w = &stdout.interface;
    try w.print("{{\"only\": \"{s}\", \"frames\": {d}, \"passes\": {d}, \"serial\": {}, ", .{ only orelse "all", frames, passes, serial });
    try w.print("\"median\": {d:.4}, \"best\": {d:.4}, \"p90\": {d:.4}, \"worst\": {d:.4}, \"mean\": {d:.4}, ", .{ fr[frames / 2], fr[0], fr[frames * 9 / 10], fr[frames - 1], sum.frame / n });
    try w.print("\"style\": {d:.4}, \"layout\": {d:.4}, \"paint\": {d:.4}, ", .{ sum.style / n, sum.layout / n, sum.paint / n });
    if (do_raster) try w.print("\"raster_median\": {d:.4}, \"raster_best\": {d:.4}, \"raster_mean\": {d:.4}, ", .{ rs[frames / 2], rs[0], sum.raster / n });
    try w.print("\"cache_hits\": {d:.1}, ", .{@as(f64, @floatFromInt(cache_hits)) / n});
    try w.print("\"full_frames\": {d}, \"damage_rects\": {d:.1}, \"restyles\": {d}, \"paint_only\": {d}, \"relayouts\": {d}, \"full_layouts\": {d}, \"list_builds\": {d}, \"list_updates\": {d}}}\n", .{ full_frames, @as(f64, @floatFromInt(damage_rects)) / n, stats.restyles, stats.paint_only, stats.relayouts, stats.full_layouts, stats.list_builds, stats.list_updates });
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
