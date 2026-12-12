//! `limn hover`: the hover moved from element to element, the fast path
//! checked against a full recomputation.

const std = @import("std");
const lib = @import("limn");
const fonts_mod = @import("fonts.zig");
const Fonts = fonts_mod.Fonts;
const Images = @import("images.zig").Images;
const raster = @import("raster.zig");
const Page = @import("page.zig").Page;
const Sampler = @import("sampler.zig").Sampler;
const msSince = @import("timing.zig").msSince;

/// `limn hover <page> [--width W] [--limit N]`: moves the hover from
/// element to element (document order, like a pointer moving over the
/// page) and compares, for each step, the fast path (incremental restyle
/// from the previous state, boxes repointed when only paint changed, no new
/// layout) with a full recomputation: the rendered pixels must be
/// identical. Prints how often the fast path applies and the time of both.
pub fn hoverTest(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    var sample = false;
    // --chain: continue from the fast path's results (an app's sequence of
    // incremental updates) instead of from the full results.
    var chain = false;
    for (args[3..]) |a| {
        if (std.mem.eql(u8, a, "--sample")) sample = true;
        if (std.mem.eql(u8, a, "--chain")) chain = true;
    }
    var chained: std.ArrayList(lib.style.containers.Kept) = .empty;
    defer {
        for (chained.items) |*k| k.deinit();
        chained.deinit(gpa);
    }
    const sampler: ?*Sampler = if (sample) try Sampler.init(gpa) else null;
    defer if (sampler) |sp| sp.report(gpa);
    var width: f32 = 1366;
    var limit: usize = std.math.maxInt(usize);
    var i: usize = 3;
    while (i + 1 < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--width")) width = try std.fmt.parseFloat(f32, args[i + 1]);
        if (std.mem.eql(u8, args[i], "--limit")) limit = try std.fmt.parseInt(usize, args[i + 1], 10);
    }
    const height: f32 = 900;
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
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    // The selector index, kept like an app keeps it.
    const rule_index = try lib.style.RuleIndex.build(gpa, page.sheets);
    defer rule_index.deinit();
    const base_ctx: lib.style.Context = .{ .viewport_width = width, .viewport_height = height, .text = fonts.backend(), .io = io, .rule_index = rule_index };
    const vp: lib.layout.engine.Viewport = .{ .width = width, .height = height, .io = io };
    // The previous state: its styles and layout (what an app keeps).
    var prev = try lib.style.containers.computeKept(.{ .gpa = gpa, .scratch = scratch.allocator(), .doc = page.doc, .sheets = page.sheets, .text = fonts.backend(), .images = null }, base_ctx);
    defer prev.deinit();
    var prev_arena = std.heap.ArenaAllocator.init(gpa);
    defer prev_arena.deinit();
    var prev_layout = try lib.layout.layoutDocument(prev_arena.allocator(), page.doc, &prev.styles, vp, fonts.backend(), images.backend());
    // ... and its display list.
    var prev_list = try lib.paint.build(prev_arena.allocator(), &prev_layout, fonts.backend());
    // The canvas showing prev_list, and its damage bounds.
    var shown = try raster.Canvas.initIo(gpa, @intFromFloat(@ceil(prev_list.width)), @intFromFloat(@ceil(prev_list.height)), lib.css.values.Color.white, io);
    defer shown.deinit();
    var shown_bounds: []?raster.IRect = &.{};
    defer gpa.free(shown_bounds);
    {
        var rr: raster.Renderer = .{ .gpa = gpa, .fonts = &fonts, .images = &images, .io = io, .retain_bounds = true };
        defer rr.deinit();
        try rr.render(&shown, prev_list);
        shown_bounds = rr.bounds;
        rr.bounds = &.{};
    }
    var frame_arena = std.heap.ArenaAllocator.init(gpa);
    defer frame_arena.deinit();
    var h: HoverTest = .{
        .gpa = gpa,
        .io = io,
        .page = page,
        .fonts = &fonts,
        .images = &images,
        .scratch = scratch.allocator(),
        .vp = vp,
        .sampler = sampler,
        .chain = chain,
        .chained = &chained,
        .prev = &prev,
        .prev_arena = &prev_arena,
        .prev_layout = &prev_layout,
        .prev_list = &prev_list,
        .shown = &shown,
        .shown_bounds = &shown_bounds,
        .frame_arena = &frame_arena,
    };
    const root = page.doc.root();
    var it: ?*lib.dom.Node = root.first_child;
    while (it) |n| : (it = n.nextInTree(root)) {
        if (!n.isElement() or h.tested >= limit) continue;
        h.tested += 1;
        var ctx = base_ctx;
        ctx.state.hover = n;
        try h.step(n, ctx);
    }
    h.report();
}

/// hoverTest's previous state (what an app keeps) and the counts.
const HoverTest = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    page: *Page,
    fonts: *Fonts,
    images: *Images,
    scratch: std.mem.Allocator,
    vp: lib.layout.engine.Viewport,
    sampler: ?*Sampler,
    chain: bool,
    /// --chain: the styles the chained ones point into.
    chained: *std.ArrayList(lib.style.containers.Kept),
    prev: *lib.style.containers.Kept,
    prev_arena: *std.heap.ArenaAllocator,
    prev_layout: *lib.layout.LayoutResult,
    prev_list: *lib.paint.DisplayList,
    /// The canvas showing prev_list, and its damage bounds.
    shown: *raster.Canvas,
    shown_bounds: *[]?raster.IRect,
    /// Display lists built anew by the fast path.
    frame_arena: *std.heap.ArenaAllocator,
    chain_steps: usize = 0,
    t_raster_full: f64 = 0,
    t_raster_fast: f64 = 0,
    damage_renders: usize = 0,
    tested: usize = 0,
    fast_ok: usize = 0,
    same: usize = 0,
    repainted: usize = 0,
    partial: usize = 0,
    t_full: f64 = 0,
    t_fast: f64 = 0,
    t_full_fast_cases: f64 = 0,
    t_parts: [3]f64 = @splat(0),

    /// One hover: the full path, then the fast path from the previous state.
    fn step(h: *HoverTest, n: *lib.dom.Node, ctx: lib.style.Context) !void {
        const gpa = h.gpa;
        const io = h.io;
        const page = h.page;
        // Full: styles (with the measuring layout), layout, paint.
        var mark = std.Io.Clock.Timestamp.now(io, .awake);
        var full_arena = std.heap.ArenaAllocator.init(gpa);
        var kf = try lib.style.containers.computeKept(.{ .gpa = gpa, .scratch = h.scratch, .doc = page.doc, .sheets = page.sheets, .text = h.fonts.backend(), .images = null }, ctx);
        const rf = try lib.layout.layoutDocument(full_arena.allocator(), page.doc, &kf.styles, h.vp, h.fonts.backend(), h.images.backend());
        const lf = try lib.paint.build(full_arena.allocator(), &rf, h.fonts.backend());
        const full_ms = msSince(io, &mark);
        h.t_full += full_ms;
        var cf = try raster.Canvas.initIo(gpa, @intFromFloat(@ceil(lf.width)), @intFromFloat(@ceil(lf.height)), lib.css.values.Color.white, io);
        defer cf.deinit();
        var rr_full: raster.Renderer = .{ .gpa = gpa, .fonts = h.fonts, .images = h.images, .io = io, .retain_bounds = true };
        defer rr_full.deinit();
        {
            var rmark = std.Io.Clock.Timestamp.now(io, .awake);
            try rr_full.render(&cf, lf);
            h.t_raster_full += msSince(io, &rmark);
        }
        if (try h.fast(n, ctx, full_ms, &cf)) {
            // Continued from the fast path's state.
            kf.deinit();
            full_arena.deinit();
            return;
        }
        // The full result becomes the previous state (and shown).
        h.prev.deinit();
        h.prev.* = kf;
        h.prev_arena.deinit();
        h.prev_arena.* = full_arena;
        h.prev_layout.* = rf;
        // (The layout names its arena, which has moved: what later steps
        // derive for its boxes, anonymous boxes' styles, would be allocated
        // from the next step's arena, at the address this one had, and
        // freed with it.)
        h.prev_layout.arena = h.prev_arena.allocator();
        h.prev_list.* = lf;
        h.shown.deinit();
        h.shown.* = try raster.Canvas.initIo(gpa, cf.width, cf.height, lib.css.values.Color.white, io);
        @memcpy(h.shown.pixels, cf.pixels);
        gpa.free(h.shown_bounds.*);
        h.shown_bounds.* = rr_full.bounds;
        rr_full.bounds = &.{};
    }

    /// The fast path from the previous state, its pixels compared with the
    /// full path's `cf`. True when --chain continues from its state.
    fn fast(h: *HoverTest, n: *lib.dom.Node, ctx: lib.style.Context, full_ms: f64, cf: *const raster.Canvas) !bool {
        const gpa = h.gpa;
        const io = h.io;
        const page = h.page;
        // The display list memory is reused between frames (as an app would).
        _ = h.frame_arena.reset(.retain_capacity);
        var mark = std.Io.Clock.Timestamp.now(io, .awake);
        if (h.sampler) |sp| sp.unpause();
        const k1_opt = try lib.style.containers.restyle(gpa, page.doc, page.sheets, ctx, h.prev);
        if (h.sampler) |sp| sp.pause();
        var k1 = k1_opt orelse return false;
        var keep_k1 = false;
        defer if (!keep_k1) k1.deinit();
        var m2 = mark;
        h.t_parts[0] += msSince(io, &m2);
        var boxes: std.ArrayList(*lib.layout.Box) = .empty;
        defer boxes.deinit(gpa);
        const updated = (try lib.layout.restyle.applyPaintOnlyBoxes(gpa, h.prev_layout, &h.prev.styles, &k1.styles, k1.changed, &boxes)) orelse return false;
        h.t_parts[1] += msSince(io, &m2);
        // The kept display list is updated in place where possible.
        var damage: std.ArrayList(lib.paint.Damage) = .empty;
        errdefer damage.deinit(h.prev_arena.allocator());
        const l1 = if (try lib.paint.updateDamage(h.prev_arena.allocator(), h.prev_list, h.prev_layout, h.fonts.backend(), boxes.items, &damage)) blk: {
            h.partial += 1;
            break :blk h.prev_list.*;
        } else try lib.paint.build(h.frame_arena.allocator(), h.prev_layout, h.fonts.backend());
        h.t_parts[2] += msSince(io, &m2);
        const fast_ms = msSince(io, &mark);
        h.fast_ok += 1;
        if (updated > 0) h.repainted += 1;
        h.t_fast += fast_ms;
        h.t_full_fast_cases += full_ms;
        // Pixels: the shown canvas redrawn where the list changed (in
        // full when the list was built again).
        const c1 = h.shown;
        {
            var rmark = std.Io.Clock.Timestamp.now(io, .awake);
            var rr: raster.Renderer = .{ .gpa = gpa, .fonts = h.fonts, .images = h.images, .io = io, .retain_bounds = true };
            defer rr.deinit();
            const same_size = c1.width == @as(u32, @intFromFloat(@ceil(l1.width))) and c1.height == @as(u32, @intFromFloat(@ceil(l1.height)));
            if (same_size and l1.id == h.prev_list.id and try rr.renderDamage(c1, l1, h.shown_bounds.*, damage.items, lib.css.values.Color.white)) {
                h.damage_renders += 1;
            } else {
                c1.deinit();
                c1.* = try raster.Canvas.initIo(gpa, @intFromFloat(@ceil(l1.width)), @intFromFloat(@ceil(l1.height)), lib.css.values.Color.white, io);
                try rr.render(c1, l1);
            }
            h.t_raster_fast += msSince(io, &rmark);
            gpa.free(h.shown_bounds.*);
            h.shown_bounds.* = rr.bounds;
            rr.bounds = &.{};
        }
        if (c1.width == cf.width and c1.height == cf.height and std.mem.eql(u8, c1.pixels, cf.pixels)) {
            h.same += 1;
            if (h.chain and l1.id == h.prev_list.id) {
                // Continue from the updated state: the previous styles
                // stay alive (the new ones point into them).
                try h.chained.append(gpa, h.prev.*);
                h.prev.* = k1;
                keep_k1 = true;
                h.chain_steps += 1;
                return true;
            }
        } else {
            const e = n.asElement().?;
            std.debug.print("MISMATCH hovering <{s}> id={s}\n", .{ e.local_name, e.getAttribute("id") orelse "" });
        }
        return false;
    }

    fn report(h: *const HoverTest) void {
        const fast_n: f64 = @floatFromInt(@max(h.fast_ok, 1));
        std.debug.print("raster per step: full {d:.3} ms, fast {d:.3} ms (redrawn by damage {d} times)\n", .{ h.t_raster_full / @as(f64, @floatFromInt(@max(h.tested, 1))), h.t_raster_fast / fast_n, h.damage_renders });
        std.debug.print("{d} elements hovered; fast path applied to {d}, identical pixels {d}, mismatches {d}, with paint changes {d}\n", .{ h.tested, h.fast_ok, h.same, h.fast_ok - h.same, h.repainted });
        if (h.fast_ok > 0) std.debug.print("styles+layout+paint per hover: full {d:.2} ms, fast {d:.2} ms (same cases)\n", .{ h.t_full_fast_cases / fast_n, h.t_fast / fast_n });
        if (h.tested > 0) std.debug.print("full path average over all hovers: {d:.2} ms\n", .{h.t_full / @as(f64, @floatFromInt(h.tested))});
        if (h.chain) std.debug.print("chained steps: {d}\n", .{h.chain_steps});
        if (h.fast_ok > 0) std.debug.print("fast path parts: restyle {d:.3} ms, boxes {d:.3} ms, display list {d:.3} ms (updated in place {d} times)\n", .{ h.t_parts[0] / fast_n, h.t_parts[1] / fast_n, h.t_parts[2] / fast_n, h.partial });
    }
};
