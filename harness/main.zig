//! Test harness for Limn.
//!
//!   limn dom <file.html>                    DOM tree (html5lib format)
//!   limn styles <file.html>                 computed styles (JSON)
//!   limn layout <file.html> [--width W]     geometry (JSON)
//!   limn render <file.html> --width W -o out.png
//!   limn view <file.html>                   interactive GLFW window
//!   limn bindings <file.html>               data bindings and their problems (JSON)
//!   limn schema                             the display list encoding's schema (JSON)
//!   limn bench <file.html> [--width W] [--iters N] [--profile] [--serial] [--sample STAGE]
//!                                           per-stage timings (best of N); --profile: raster time
//!                                           per command kind; --sample: sampling profile of a stage

const std = @import("std");
const lib = @import("limn");
const fonts_mod = @import("fonts.zig");
const Fonts = fonts_mod.Fonts;
const Images = @import("images.zig").Images;
const dump = @import("dump.zig");
const raster = @import("raster.zig");
const viewer = @import("viewer.zig");
const Page = @import("page.zig").Page;
const Sampler = @import("sampler.zig").Sampler;

pub const Options = struct {
    command: []const u8,
    file: []const u8,
    width: f32 = 1024,
    height: f32 = 768,
    output: ?[]const u8 = null,
    /// Print the time of each stage to stderr.
    timings: bool = false,
    /// render: only the first viewport (--height tall), as a browser shows.
    viewport_only: bool = false,
    /// render: rasterize on one thread (the per-command path).
    serial: bool = false,
    /// render: print the canvas size and a hash of its pixels instead of
    /// writing a PNG (comparing renders before and after a change).
    hash: bool = false,
};

/// Stage timer for --timings.
const Timer = struct {
    io: std.Io,
    on: bool,
    mark: std.Io.Clock.Timestamp,

    fn init(io: std.Io, on: bool) Timer {
        return .{ .io = io, .on = on, .mark = std.Io.Clock.Timestamp.now(io, .awake) };
    }

    fn lap(t: *Timer, name: []const u8) void {
        if (!t.on) return;
        const now = std.Io.Clock.Timestamp.now(t.io, .awake);
        std.debug.print("{s:<10} {d:>8.2} ms   private working set {d:.1} MB\n", .{ name, @as(f64, @floatFromInt(t.mark.durationTo(now).raw.nanoseconds)) / 1e6, privateWorkingSetMb() });
        t.mark = now;
    }
};

const ProcessMemoryCounters = extern struct {
    cb: u32,
    page_fault_count: u32,
    peak_working_set_size: usize,
    working_set_size: usize,
    quota_peak_paged_pool_usage: usize,
    quota_paged_pool_usage: usize,
    quota_peak_non_paged_pool_usage: usize,
    quota_non_paged_pool_usage: usize,
    pagefile_usage: usize,
    peak_pagefile_usage: usize,
    private_usage: usize,
    private_working_set_size: usize,
    shared_commit_usage: u64,
};
extern "kernel32" fn K32GetProcessMemoryInfo(process: std.os.windows.HANDLE, counters: *ProcessMemoryCounters, cb: u32) callconv(.winapi) std.os.windows.BOOL;

/// The process's private working set now (MB; 0 if unknown).
fn privateWorkingSetMb() f64 {
    if (@import("builtin").os.tag != .windows) return 0;
    var c: ProcessMemoryCounters = std.mem.zeroes(ProcessMemoryCounters);
    c.cb = @sizeOf(ProcessMemoryCounters);
    const self: std.os.windows.HANDLE = @ptrFromInt(std.math.maxInt(usize));
    if (K32GetProcessMemoryInfo(self, &c, c.cb) == .FALSE) return 0;
    return @as(f64, @floatFromInt(c.private_working_set_size)) / 1048576;
}

/// --timings: the process's peak memory (working set, and private bytes),
/// and its current private working set.
fn printPeakMemory() void {
    if (@import("builtin").os.tag != .windows) return;
    var c: ProcessMemoryCounters = std.mem.zeroes(ProcessMemoryCounters);
    c.cb = @sizeOf(ProcessMemoryCounters);
    const self: std.os.windows.HANDLE = @ptrFromInt(std.math.maxInt(usize)); // GetCurrentProcess()
    if (K32GetProcessMemoryInfo(self, &c, c.cb) == .FALSE) return;
    std.debug.print("peak memory: working set {d:.1} MB, private {d:.1} MB; private working set now {d:.1} MB, commit now {d:.1} MB\n", .{ @as(f64, @floatFromInt(c.peak_working_set_size)) / 1048576, @as(f64, @floatFromInt(c.peak_pagefile_usage)) / 1048576, @as(f64, @floatFromInt(c.private_working_set_size)) / 1048576, @as(f64, @floatFromInt(c.pagefile_usage)) / 1048576 });
}

fn usage() noreturn {
    std.debug.print(
        \\usage: limn <dom|styles|layout|render|view> <file.html> [--width W] [--height H] [-o out.png] [--timings] [--viewport] [--serial] [--hash]
        \\
    , .{});
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    // std commits a thread's whole stack on Windows (16 MB each for the
    // thread pool by default): commit 256 KiB (the reservation stays the
    // executable's 16 MB, so stacks still grow on demand).
    if (@import("builtin").os.tag == .windows) {
        const threaded: *std.Io.Threaded = @ptrCast(@alignCast(init.io.userdata.?));
        threaded.stack_size = 256 * 1024;
    }
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 2 and std.mem.eql(u8, args[1], "schema")) {
        var buf: [64 * 1024]u8 = undefined;
        var out = std.Io.File.stdout().writer(init.io, &buf);
        try lib.wire.schemaJson(&out.interface);
        try out.interface.flush();
        return;
    }
    if (args.len < 3) usage();
    if (std.mem.eql(u8, args[1], "measure")) return measure(init, args);
    if (std.mem.eql(u8, args[1], "bench")) return bench(init, args);
    if (std.mem.eql(u8, args[1], "memstat")) return memStat(init, args);
    if (std.mem.eql(u8, args[1], "stylebench")) return styleBench(init, args);
    if (std.mem.eql(u8, args[1], "cqcheck")) return cqCheck(init, args);
    if (std.mem.eql(u8, args[1], "mutate")) return mutateTest(init, args);
    if (std.mem.eql(u8, args[1], "mutbench")) return mutBench(init, args);
    if (std.mem.eql(u8, args[1], "hover")) return hoverTest(init, args);
    if (std.mem.eql(u8, args[1], "attrs")) return attrsTest(init, args);
    if (std.mem.eql(u8, args[1], "viewcheck")) return @import("viewcheck.zig").run(init, args);
    if (std.mem.eql(u8, args[1], "bindings")) return @import("bindings.zig").run(init, args);
    if (std.mem.eql(u8, args[1], "interact")) return @import("interact.zig").run(init, args);
    if (std.mem.eql(u8, args[1], "interbench")) return @import("interbench.zig").run(init, args);
    if (std.mem.eql(u8, args[1], "animbench")) return @import("animbench.zig").run(init, args);

    var opts: Options = .{ .command = args[1], .file = args[2] };
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--width") and i + 1 < args.len) {
            i += 1;
            opts.width = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, a, "--height") and i + 1 < args.len) {
            i += 1;
            opts.height = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, a, "-o") and i + 1 < args.len) {
            i += 1;
            opts.output = args[i];
        } else if (std.mem.eql(u8, a, "--timings")) {
            opts.timings = true;
        } else if (std.mem.eql(u8, a, "--viewport")) {
            opts.viewport_only = true;
        } else if (std.mem.eql(u8, a, "--serial")) {
            opts.serial = true;
        } else if (std.mem.eql(u8, a, "--hash")) {
            opts.hash = true;
        } else usage();
    }
    var timer: Timer = .init(io, opts.timings);

    const html = try std.Io.Dir.cwd().readFileAlloc(io, opts.file, gpa, .limited(64 << 20));
    defer gpa.free(html);

    var stdout_buf: [64 * 1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_writer.interface;

    var ua = try lib.style.Stylesheet.userAgent(gpa);
    defer ua.deinit();
    const page = try Page.init(gpa, io, &ua, opts.file, html);
    defer page.deinit();
    const doc = page.doc;
    timer.lap("parse");

    if (std.mem.eql(u8, opts.command, "dom")) {
        try lib.html.serialize.dumpTree(out, doc.root());
        try out.flush();
        return;
    }

    var fonts = fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    var images = Images.init(gpa, io, page.base_dir);
    defer images.deinit();

    if (std.mem.eql(u8, opts.command, "view")) {
        var vopts: viewer.Options = .{ .width = @intFromFloat(opts.width), .height = @intFromFloat(opts.height) };
        if (opts.output) |o| vopts.hidden_output = try arena.dupeZ(u8, o);
        try viewer.run(gpa, page, &fonts, &images, std.fs.path.basename(opts.file), vopts);
        return;
    }

    // (Image files are read alongside styling.)
    var preload: std.Io.Group = .init;
    preload.async(io, Images.preload, .{ &images, doc, io });
    var styles = try page.computeStyles(opts.width, opts.height, fonts.backend());
    defer styles.deinit();
    timer.lap("styles");
    // (Layout waits for the image files still being read.)
    preload.await(io) catch {};

    var layout_arena = lib.ChunkArena.init(gpa);
    defer layout_arena.deinit();
    const result = try lib.layout.layoutDocument(layout_arena.allocator(), doc, &styles, .{ .width = opts.width, .height = opts.height, .io = io }, fonts.backend(), images.backend());
    timer.lap("layout");

    if (std.mem.eql(u8, opts.command, "styles")) {
        try dump.styles(out, gpa, doc, &styles, &result);
        try out.flush();
        return;
    }

    if (std.mem.eql(u8, opts.command, "layout")) {
        try dump.geometry(out, gpa, doc, &result, opts.width, opts.height);
        try out.flush();
        return;
    }

    const list = try lib.paint.build(layout_arena.allocator(), &result, fonts.backend());
    timer.lap("paint");

    if (std.mem.eql(u8, opts.command, "render")) {
        const w: u32 = @intFromFloat(@ceil(list.width));
        const h: u32 = @intFromFloat(@ceil(if (opts.viewport_only) @min(list.height, opts.height) else list.height));
        if (opts.timings) printPeakMemory();
        var canvas = try raster.Canvas.initIo(gpa, w, h, lib.css.values.Color.white, io);
        defer canvas.deinit();
        var renderer: raster.Renderer = .{ .gpa = gpa, .fonts = &fonts, .images = &images, .io = if (opts.serial) null else io };
        defer renderer.deinit();
        try renderer.render(&canvas, list);
        timer.lap("raster");
        if (opts.hash) {
            try out.print("{d}x{d} {x:0>16}\n", .{ w, h, std.hash.XxHash64.hash(0, canvas.pixels) });
            try out.flush();
            return;
        }
        // (The page shown: what a browser holds, before the PNG.)
        if (opts.timings) printPeakMemory();
        const path = try arena.dupeZ(u8, opts.output orelse "out.png");
        try raster.writePngIo(&canvas, path, io);
        timer.lap("png");
        if (opts.timings) printPeakMemory();
        return;
    }
    usage();
}

fn measure(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    {
        // measure "<family>" <size> <text...>: per-character advances (debug aid).
        var fonts = fonts_mod.init(gpa, io);
        defer fonts_mod.deinit(&fonts);
        const fam = [_][]const u8{args[2]};
        const id = fonts.resolve(.{ .families = &fam, .weight = 400, .italic = false });
        const size = try std.fmt.parseFloat(f32, args[3]);
        const s = args[4];
        var cps: std.ArrayList(u21) = .empty;
        var it = std.unicode.Utf8View.initUnchecked(s).iterator();
        while (it.nextCodepoint()) |cp| try cps.append(arena, cp);
        const adv = try arena.alloc(f32, cps.items.len);
        fonts.shape(id, size, cps.items, adv, null);
        var sum: f32 = 0;
        for (cps.items, adv) |cp, a| {
            std.debug.print("{u} {d:.4} (x={d:.4})\n", .{ cp, a, sum });
            sum += a;
        }
        std.debug.print("total {d:.5}\n", .{sum});
        return;
    }
}


const stage_names = [_][]const u8{ "ua-sheet", "parse+css", "styles", "layout", "paint", "raster", "total" };

/// Times each pipeline stage (best of N runs, milliseconds).
fn bench(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    var width: f32 = 1366;
    var iters: usize = 5;
    var profile = false;
    var serial = false;
    // --frame: rasterize one viewport (what an interactive frame redraws).
    var frame = false;
    // --warm: the renderer (its glyphs and gradient tables), the decoded
    // images and the canvas are kept between iterations, as an app
    // redrawing a page keeps them: the best time is a redraw. (By default
    // every iteration starts cold, as a page load does.)
    var warm = false;
    for (args[3..]) |a| {
        if (std.mem.eql(u8, a, "--profile")) profile = true;
        if (std.mem.eql(u8, a, "--serial")) serial = true;
        if (std.mem.eql(u8, a, "--frame")) frame = true;
        if (std.mem.eql(u8, a, "--warm")) warm = true;
    }
    // --sample <stage>: sampling profile of one stage (all iterations).
    var sample_stage: ?usize = null;
    var i: usize = 3;
    while (i + 1 < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--width")) width = try std.fmt.parseFloat(f32, args[i + 1]);
        if (std.mem.eql(u8, args[i], "--iters")) iters = try std.fmt.parseInt(usize, args[i + 1], 10);
        if (std.mem.eql(u8, args[i], "--sample")) {
            for (stage_names, 0..) |n, k| if (std.mem.eql(u8, n, args[i + 1])) {
                sample_stage = k;
            };
            if (sample_stage == null) return error.UnknownStage;
        }
    }
    const sampler: ?*Sampler = if (sample_stage != null) try Sampler.init(gpa) else null;
    defer if (sampler) |sp| sp.report(gpa);
    const html = try std.Io.Dir.cwd().readFileAlloc(io, args[2], gpa, .limited(64 << 20));
    defer gpa.free(html);
    const height: f32 = 900;
    const names = stage_names;
    var best: [names.len]f64 = @splat(std.math.inf(f64));
    var fonts = fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    var px: u64 = 0;
    var warm_images = Images.init(gpa, io, std.fs.path.dirname(args[2]) orelse ".");
    defer warm_images.deinit();
    var warm_renderer: raster.Renderer = .{ .gpa = gpa, .fonts = &fonts, .images = &warm_images, .io = if (serial) null else io };
    defer warm_renderer.deinit();
    var warm_canvas: ?raster.Canvas = null;
    defer if (warm_canvas) |*cv| cv.deinit();
    for (0..iters) |_| {
        var t: [names.len]f64 = undefined;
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
                if (l.sampler) |sp| if (l.sample_stage.? == l.stage.*) sp.resume_();
                return @as(f64, @floatFromInt(d.raw.nanoseconds)) / 1e6;
            }
        };
        const lp: Lap = .{ .io = io, .sampler = sampler, .sample_stage = sample_stage, .stage = &stage };
        if (sampler) |sp| if (sample_stage.? == 0) sp.resume_();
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
            try lib.style.computeDocumentWithContainers(gpa, page.scratch.allocator(), page.doc, page.sheets, .{ .viewport_width = width, .viewport_height = height, .text = fonts.backend(), .state = page.state(), .io = null }, fonts.backend(), null)
        else
            try page.computeStyles(width, height, fonts.backend());
        defer styles.deinit();
        t[2] = lp.lap(&mark);
        // (Layout waits for the image files still being read.)
        preload.await(io) catch {};
        var layout_arena = lib.ChunkArena.init(gpa);
        defer layout_arena.deinit();
        const result = try lib.layout.layoutDocument(layout_arena.allocator(), page.doc, &styles, .{ .width = width, .height = height, .io = if (serial) null else io }, fonts.backend(), images.backend());
        t[3] = lp.lap(&mark);
        const list = try lib.paint.build(layout_arena.allocator(), &result, fonts.backend());
        t[4] = lp.lap(&mark);
        const w: u32 = @intFromFloat(@ceil(list.width));
        const h: u32 = if (frame) @min(@as(u32, @intFromFloat(height)), @as(u32, @intFromFloat(@ceil(list.height)))) else @intFromFloat(@ceil(list.height));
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

/// `limn mutate <page> [--width W] [--limit N] [--like-edge]`: for each
/// element (up to N; --like-edge: N spread over the body's descendants, as
/// tools/edgemutate.mjs picks them), removes it and puts it back, inserts a copy after it and removes the
/// copy, and changes the text of its first text child and changes it back;
/// after each mutation the incremental styles (restyled from the previous
/// state, containers.restyleMutations) must equal a full computation, element
/// by element (pseudo-elements included; layout and painting follow from
/// the styles). The incremental results are carried on. --every-other:
/// every other relayout is carried on unchecked (not painted, so the next
/// one starts from its unresolved positions).
var every_other_g = false;
var every_other_n: usize = 0;
fn mutateTest(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    var width: f32 = 1366;
    var limit: usize = std.math.maxInt(usize);
    var like_edge = false;
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--like-edge")) like_edge = true;
        if (std.mem.eql(u8, args[i], "--every-other")) every_other_g = true;
        if (i + 1 >= args.len) continue;
        if (std.mem.eql(u8, args[i], "--width")) width = try std.fmt.parseFloat(f32, args[i + 1]);
        if (std.mem.eql(u8, args[i], "--limit")) limit = try std.fmt.parseInt(usize, args[i + 1], 10);
    }
    const html = try std.Io.Dir.cwd().readFileAlloc(io, args[2], gpa, .limited(64 << 20));
    defer gpa.free(html);
    var ua = try lib.style.Stylesheet.userAgent(gpa);
    defer ua.deinit();
    const page = try Page.init(gpa, io, &ua, args[2], html);
    defer page.deinit();
    var fonts = fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    var images = Images.init(gpa, io, page.base_dir);
    defer images.deinit();
    const containers = lib.style.containers;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const rule_index = try lib.style.RuleIndex.build(gpa, page.sheets);
    defer rule_index.deinit();
    const ctx: lib.style.Context = .{ .viewport_width = width, .viewport_height = 900, .text = fonts.backend(), .io = io, .rule_index = rule_index };
    const doc = page.doc;
    var prev = try containers.computeKept(gpa, sa, doc, page.sheets, ctx, fonts.backend(), images.backend());
    var kept: std.ArrayList(containers.Kept) = .empty;
    defer {
        prev.deinit();
        for (kept.items) |*k| k.deinit();
        kept.deinit(gpa);
    }
    // The elements to mutate (the document changes meanwhile).
    var targets: std.ArrayList(*lib.dom.Node) = .empty;
    defer targets.deinit(gpa);
    if (like_edge) {
        var all: std.ArrayList(*lib.dom.Node) = .empty;
        defer all.deinit(gpa);
        const body = doc.body() orelse return error.NoBody;
        var it: ?*lib.dom.Node = body.first_child;
        while (it) |n| : (it = n.nextInTree(body)) if (n.isElement()) try all.append(gpa, n);
        const step = @max(1, all.items.len / @min(limit, @max(all.items.len, 1)));
        var k: usize = 0;
        while (k < all.items.len and targets.items.len < limit) : (k += step) try targets.append(gpa, all.items[k]);
    } else {
        const root = doc.root();
        var it: ?*lib.dom.Node = root.first_child;
        while (it) |n| : (it = n.nextInTree(root)) {
            if (!n.isElement() or targets.items.len >= limit) continue;
            if (n == doc.documentElement()) continue;
            try targets.append(gpa, n);
        }
    }
    const State = struct {
        gpa: std.mem.Allocator,
        sa: std.mem.Allocator,
        io: std.Io,
        doc: *lib.dom.Document,
        page: *Page,
        ctx: lib.style.Context,
        fonts: *Fonts,
        images: *Images,
        prev: *containers.Kept,
        kept: *std.ArrayList(containers.Kept),
        sampler: ?*Sampler = null,
        /// --sample-layout: the sampler profiles relayouts instead.
        sample_layout: bool = false,
        /// --only <kind>: sample only mutations of that kind.
        only: ?[]const u8 = null,
        /// The layout of prev (relaid out incrementally), and the arenas
        /// the chain of layouts lives in.
        layout: *lib.layout.LayoutResult,
        arenas: *std.ArrayList(std.heap.ArenaAllocator),
        vp: lib.layout.engine.Viewport,
        lay_checks: usize = 0,
        lay_mismatches: usize = 0,
        index_mismatches: usize = 0,
        /// Per mutation kind ("what"): count, style and layout time.
        by_kind: std.StringArrayHashMapUnmanaged([3]f64) = .empty,
        t_relayout: f64 = 0,
        t_layout: f64 = 0,
        checks: usize = 0,
        mismatches: usize = 0,
        t_inc: f64 = 0,
        t_full: f64 = 0,

        fn check(st: *@This(), muts: []const lib.style.cascade.Mutation, what: []const u8, el: *lib.dom.Node) !void {
            const old_styles = &st.prev.styles;
            var mark = std.Io.Clock.Timestamp.now(st.io, .awake);
            const t_inc_before = st.t_inc;
            const t_rel_before = st.t_relayout;
            defer {
                const g = st.by_kind.getOrPut(st.gpa, what) catch unreachable;
                if (!g.found_existing) g.value_ptr.* = .{ 0, 0, 0 };
                g.value_ptr[0] += 1;
                g.value_ptr[1] += st.t_inc - t_inc_before;
                g.value_ptr[2] += st.t_relayout - t_rel_before;
            }
            if (!st.sample_layout) if (st.sampler) |sp| sp.resume_();
            var inc = try containers.restyleMutations(st.gpa, st.sa, st.doc, st.page.sheets, st.ctx, st.prev, muts, st.fonts.backend(), st.images.backend());
            if (!st.sample_layout) if (st.sampler) |sp| sp.pause();
            st.t_inc += msSince(st.io, &mark);
            var full = try containers.computeKept(st.gpa, st.sa, st.doc, st.page.sheets, st.ctx, st.fonts.backend(), st.images.backend());
            st.t_full += msSince(st.io, &mark);
            st.checks += 1;
            const root = st.doc.root();
            var ok = true;
            // The container sizes (widths; heights of block-size ones).
            if (inc.sizes) |size_a| if (full.sizes) |size_b| {
                var same_sizes = size_a.count() == size_b.count();
                var sit = size_b.iterator();
                while (sit.next()) |e| {
                    const o = size_a.get(e.key_ptr.*) orelse {
                        same_sizes = false;
                        break;
                    };
                    const size_ct = if (full.first) |fs| (if (fs.get(e.key_ptr.*)) |cs| cs.container_type == .size else false) else false;
                    if (o[0] != e.value_ptr[0] or (size_ct and o[1] != e.value_ptr[1])) {
                        same_sizes = false;
                        break;
                    }
                }
                if (!same_sizes) {
                    ok = false;
                    std.debug.print("SIZES MISMATCH {s} <{s}>\n", .{ what, el.asElement().?.local_name });
                }
            };
            var it: ?*lib.dom.Node = root.first_child;
            while (it) |n| : (it = n.nextInTree(root)) {
                if (!n.isElement()) continue;
                const a = inc.styles.get(n);
                const b = full.styles.get(n);
                const same = if (a == null or b == null) a == null and b == null else lib.style.diff.deepEql(lib.style.ComputedStyle, a.?.*, b.?.*);
                const pa = inc.styles.pseudoOf(n);
                const pb = full.styles.pseudoOf(n);
                const psame = lib.style.diff.deepEql(lib.style.cascade.PseudoStyles, pa, pb);
                if (!same or !psame) {
                    ok = false;
                    std.debug.print("MISMATCH {s} <{s}>: at <{s}> (style {}, pseudo {})\n", .{ what, el.asElement().?.local_name, n.asElement().?.local_name, same, psame });
                    if (!same and a != null and b != null) inline for (std.meta.fields(lib.style.ComputedStyle)) |fld| {
                        if (!lib.style.diff.deepEql(fld.type, @field(a.?.*, fld.name), @field(b.?.*, fld.name))) std.debug.print("  differs: {s}\n", .{fld.name});
                    };
                    var idx: usize = 0;
                    var sb = n.prev_sibling;
                    while (sb) |x| : (sb = x.prev_sibling) if (x.isElement()) {
                        idx += 1;
                    };
                    std.debug.print("  element index {d} under <{s}>; is the mutated element's parent: {}\n", .{ idx, n.parent.?.asElement().?.local_name, n == el.parent });
                    var anc = n.parent;
                    while (anc) |x| : (anc = x.parent) {
                        const fs_ = full.styles.get(x) orelse continue;
                        if (fs_.container_type == .normal) continue;
                        const is_ = inc.styles.get(x).?;
                        std.debug.print("  container <{s}> type full {s} inc {s}; size full {any} inc {any}\n", .{ x.asElement().?.local_name, @tagName(fs_.container_type), @tagName(is_.container_type), if (full.sizes) |m| m.get(x) else null, if (inc.sizes) |m| m.get(x) else null });
                    }
                    break;
                }
            }
            if (ok) {
                // Carry on from the incremental result (it points into the
                // previous one).
                try st.kept.append(st.gpa, st.prev.*);
                st.prev.* = inc;
                full.deinit();
            } else {
                st.mismatches += 1;
                inc.deinit();
                try st.kept.append(st.gpa, st.prev.*);
                st.prev.* = full;
            }
            // Layout: incrementally from the previous layout, and anew.
            var touched: std.ArrayList(*lib.dom.Node) = .empty;
            defer touched.deinit(st.gpa);
            for (muts) |m| switch (m) {
                .inserted => |n| if (n.parent) |p| try touched.append(st.gpa, p),
                .removed => |p| try touched.append(st.gpa, p),
                .text => |t| try touched.append(st.gpa, t),
            };
            const old_layout_styles = if (st.kept.items.len > 0) &st.kept.items[st.kept.items.len - 1].styles else old_styles;
            try st.arenas.append(st.gpa, std.heap.ArenaAllocator.init(st.gpa));
            const la = st.arenas.items[st.arenas.items.len - 1].allocator();
            var lmark = std.Io.Clock.Timestamp.now(st.io, .awake);
            const sample_this = st.only == null or std.mem.eql(u8, st.only.?, what);
            if (st.sample_layout and sample_this) if (st.sampler) |sp| sp.resume_();
            const rl = try lib.layout.engine.relayoutDocument(la, st.doc, &st.prev.styles, st.vp, st.fonts.backend(), st.images.backend(), .{ .prev = st.layout, .prev_styles = old_layout_styles, .touched = touched.items });
            if (st.sample_layout) if (st.sampler) |sp| sp.pause();
            st.t_relayout += msSince(st.io, &lmark);
            every_other_n += 1;
            if (every_other_g and every_other_n % 2 == 1) {
                st.layout.* = rl;
                return;
            }
            var fresh_arena = std.heap.ArenaAllocator.init(st.gpa);
            defer fresh_arena.deinit();
            const fl = try lib.layout.layoutDocument(fresh_arena.allocator(), st.doc, &st.prev.styles, st.vp, st.fonts.backend(), st.images.backend());
            st.t_layout += msSince(st.io, &lmark);
            st.lay_checks += 1;
            // The relayout's box index against one built from its tree.
            if (try lib.layout.engine.checkIndex(st.gpa, st.doc, &rl) != 0) {
                st.index_mismatches += 1;
                std.debug.print("INDEX MISMATCH {s} <{s}>\n", .{ what, el.asElement().?.local_name });
            }
            const l_inc = try lib.paint.build(fresh_arena.allocator(), &rl, st.fonts.backend());
            const l_full = try lib.paint.build(fresh_arena.allocator(), &fl, st.fonts.backend());
            const same_list = l_inc.commands.len == l_full.commands.len and l_inc.width == l_full.width and l_inc.height == l_full.height and for (l_inc.commands, l_full.commands) |x, y| {
                if (!lib.paint.sameCommand(x, y)) break false;
            } else true;
            if (!same_list) {
                st.lay_mismatches += 1;
                std.debug.print("LAYOUT MISMATCH {s} <{s}>: commands {d} vs {d}\n", .{ what, el.asElement().?.local_name, l_inc.commands.len, l_full.commands.len });
                for (l_inc.commands, l_full.commands, 0..) |x, y, ci| {
                    if (!lib.paint.sameCommand(x, y)) {
                        std.debug.print("  first difference at {d}: {s} vs {s}\n", .{ ci, @tagName(x), @tagName(y) });
                        if (x == .border and y == .border) std.debug.print("  inc {any}\n  full {any}\n", .{ x.border.rect, y.border.rect });
                        if (x == .push_clip and y == .push_clip) std.debug.print("  inc {any}\n  full {any}\n", .{ x.push_clip, y.push_clip });
                        if (x == .control and y == .control) std.debug.print("  inc {any}\n  full {any}\n", .{ x.control, y.control });
                        if (x == .text and y == .text) std.debug.print("  inc x {d} bl {d} n {d} size {d} font {d} color {any}; full x {d} bl {d} n {d} size {d} font {d} color {any}\n", .{ x.text.x, x.text.baseline, x.text.text.len, x.text.size, x.text.font, x.text.color, y.text.x, y.text.baseline, y.text.text.len, y.text.size, y.text.font, y.text.color });
                        break;
                    }
                }
                // Continue from a fresh layout.
                try st.arenas.append(st.gpa, std.heap.ArenaAllocator.init(st.gpa));
                st.layout.* = try lib.layout.layoutDocument(st.arenas.items[st.arenas.items.len - 1].allocator(), st.doc, &st.prev.styles, st.vp, st.fonts.backend(), st.images.backend());
            } else st.layout.* = rl;
            // Each layout holds on to parts of the earlier ones: start over
            // from a fresh layout now and then, so long runs keep a bounded
            // amount of memory.
            if (st.arenas.items.len > 64) {
                for (st.arenas.items) |*ar| ar.deinit();
                st.arenas.clearRetainingCapacity();
                try st.arenas.append(st.gpa, std.heap.ArenaAllocator.init(st.gpa));
                st.layout.* = try lib.layout.layoutDocument(st.arenas.items[0].allocator(), st.doc, &st.prev.styles, st.vp, st.fonts.backend(), st.images.backend());
            }
        }
    };
    var sample = false;
    var sample_layout = false;
    var only: ?[]const u8 = null;
    for (args[3..], 3..) |a, ai| if (std.mem.eql(u8, a, "--only") and ai + 1 < args.len) {
        only = args[ai + 1];
    };
    for (args[3..]) |a| {
        if (std.mem.eql(u8, a, "--sample")) sample = true;
        if (std.mem.eql(u8, a, "--sample-layout")) {
            sample = true;
            sample_layout = true;
        }
    }
    const sampler: ?*Sampler = if (sample) try Sampler.init(gpa) else null;
    defer if (sampler) |sp| sp.report(gpa);
    const vp: lib.layout.engine.Viewport = .{ .width = width, .height = 900, .io = io };
    var arenas: std.ArrayList(std.heap.ArenaAllocator) = .empty;
    defer {
        for (arenas.items) |*ar| ar.deinit();
        arenas.deinit(gpa);
    }
    try arenas.append(gpa, std.heap.ArenaAllocator.init(gpa));
    var layout = try lib.layout.layoutDocument(arenas.items[0].allocator(), doc, &prev.styles, vp, fonts.backend(), images.backend());
    var st: State = .{ .gpa = gpa, .sa = sa, .io = io, .doc = doc, .page = page, .ctx = ctx, .fonts = &fonts, .images = &images, .prev = &prev, .kept = &kept, .sampler = sampler, .sample_layout = sample_layout, .only = only, .layout = &layout, .arenas = &arenas, .vp = vp };
    for (targets.items) |e| {
        const parent = e.parent orelse continue;
        // Removed and put back.
        const next = e.next_sibling;
        e.remove();
        try st.check(&.{.{ .removed = parent }}, "remove", e);
        parent.insertBefore(e, next);
        try st.check(&.{.{ .inserted = e }}, "insert", e);
        // A copy inserted after it, then removed.
        const copy = try doc.cloneNode(e, true);
        parent.insertBefore(copy, e.next_sibling);
        try st.check(&.{.{ .inserted = copy }}, "insert copy", e);
        copy.remove();
        try st.check(&.{.{ .removed = parent }}, "remove copy", e);
        // Text changed and back.
        var tc = e.first_child;
        while (tc) |t| : (tc = t.next_sibling) if (t.nodeType() == .text) break;
        if (tc) |t| {
            const old = try gpa.dupe(u8, t.textData());
            defer gpa.free(old);
            const longer = try std.fmt.allocPrint(gpa, "{s} more text", .{old});
            defer gpa.free(longer);
            try doc.setText(t, longer);
            try st.check(&.{.{ .text = t }}, "text", e);
            try doc.setText(t, "");
            try st.check(&.{.{ .text = t }}, "empty text", e);
            try doc.setText(t, old);
            try st.check(&.{.{ .text = t }}, "text back", e);
        }
    }
    std.debug.print("{d} mutations; mismatches {d}; styles per mutation: incremental {d:.3} ms, full {d:.3} ms\n", .{ st.checks, st.mismatches, st.t_inc / @as(f64, @floatFromInt(@max(st.checks, 1))), st.t_full / @as(f64, @floatFromInt(@max(st.checks, 1))) });
    {
        var kit = st.by_kind.iterator();
        while (kit.next()) |e| std.debug.print("  {s}: {d} x, styles {d:.3} ms, layout {d:.3} ms\n", .{ e.key_ptr.*, @as(usize, @intFromFloat(e.value_ptr[0])), e.value_ptr[1] / e.value_ptr[0], e.value_ptr[2] / e.value_ptr[0] });
        st.by_kind.deinit(gpa);
    }
    std.debug.print("layout: {d} relayouts, mismatches {d}, index mismatches {d}; per mutation: incremental {d:.3} ms, full {d:.3} ms\n", .{ st.lay_checks, st.lay_mismatches, st.index_mismatches, st.t_relayout / @as(f64, @floatFromInt(@max(st.lay_checks, 1))), st.t_layout / @as(f64, @floatFromInt(@max(st.lay_checks, 1))) });
}

var style_only_g = false;
/// mutbench: recycled layout arenas.
var arena_pool_g: std.ArrayList(lib.ChunkArena) = .empty;
var layout_only_g = false;
/// mutbench --sample-phase K: samples only phase K of the relayouts
/// (layout.zig dbgPhase: 0 path, 1 build, 2 ctx, 3 layout, 4 positions,
/// 5 index).
var sample_phase_g: ?usize = null;
var sampler_g: ?*Sampler = null;
var in_relayout_g = false;
fn phaseHook(k: usize) void {
    const sp = sampler_g orelse return;
    const want = sample_phase_g orelse return;
    if (in_relayout_g and k == want) sp.resume_() else sp.pause();
}
var dbg_ph_g: [6]i96 = .{ 0, 0, 0, 0, 0, 0 };
/// mutbench --stats: boxes per relayout (total, new, laid out, positioned).
var stats_g: ?*[4]usize = null;
var arena_used_g: usize = 0;
var arena_cap_g: usize = 0;

fn boxStats(b: *lib.layout.Box, g: u32, acc: *[4]usize) void {
    acc[0] += 1;
    if (b.gen == g) acc[1] += 1;
    if (b.clean_gen != g) acc[2] += 1;
    if (b.pos_gen == g) acc[3] += 1;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) boxStats(ch, g, acc);
}
var count_prof_g: ?*@import("sampler.zig").AllocProfile = null;

/// `limn mutbench <page> [--width W] [--limit N] [--rounds R] [--kind text|remove] [--sample]`:
/// times incremental restyles and relayouts of DOM mutations (no checks)
/// on N elements spread over the body (as tools/edgemutate.mjs picks
/// them): text changed and back, or removed and put back.
fn mutBench(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    // (Phase times: see the report.)
    lib.layout.engine.dbg_timing = true;
    var width: f32 = 800;
    var limit: usize = 60;
    var rounds: usize = 20;
    var kind: []const u8 = "text";
    var sample = false;
    var style_only = false;
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--sample")) sample = true;
        if (std.mem.eql(u8, args[i], "--sample-style")) {
            sample = true;
            style_only = true;
        }
        if (std.mem.eql(u8, args[i], "--sample-layout")) {
            sample = true;
            layout_only_g = true;
        }
        if (std.mem.eql(u8, args[i], "--sample-phase") and i + 1 < args.len) {
            sample = true;
            layout_only_g = true;
            sample_phase_g = std.fmt.parseInt(usize, args[i + 1], 10) catch 2;
        }
        if (i + 1 >= args.len) continue;
        if (std.mem.eql(u8, args[i], "--width")) width = try std.fmt.parseFloat(f32, args[i + 1]);
        if (std.mem.eql(u8, args[i], "--limit")) limit = try std.fmt.parseInt(usize, args[i + 1], 10);
        if (std.mem.eql(u8, args[i], "--rounds")) rounds = try std.fmt.parseInt(usize, args[i + 1], 10);
        if (std.mem.eql(u8, args[i], "--kind")) kind = args[i + 1];
    }
    const html = try std.Io.Dir.cwd().readFileAlloc(io, args[2], gpa, .limited(64 << 20));
    defer gpa.free(html);
    var ua = try lib.style.Stylesheet.userAgent(gpa);
    defer ua.deinit();
    const page = try Page.init(gpa, io, &ua, args[2], html);
    defer page.deinit();
    var fonts = fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    var images = Images.init(gpa, io, page.base_dir);
    defer images.deinit();
    const containers = lib.style.containers;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const rule_index = try lib.style.RuleIndex.build(gpa, page.sheets);
    defer rule_index.deinit();
    const ctx: lib.style.Context = .{ .viewport_width = width, .viewport_height = 900, .text = fonts.backend(), .io = io, .rule_index = rule_index };
    const doc = page.doc;
    const vp: lib.layout.engine.Viewport = .{ .width = width, .height = 900, .io = io };
    // The chain of styles and layouts (started over every 64 mutations).
    var chain: std.ArrayList(containers.Kept) = .empty;
    var arenas: std.ArrayList(lib.ChunkArena) = .empty;
    defer {
        for (chain.items) |*k| k.deinit();
        chain.deinit(gpa);
        for (arenas.items) |*a| a.deinit();
        arenas.deinit(gpa);
    }
    var layout: lib.layout.LayoutResult = undefined;
    defer {
        for (arena_pool_g.items) |*a| a.deinit();
        arena_pool_g.deinit(gpa);
    }
    const Restart = struct {
        fn f(g: std.mem.Allocator, c: *std.ArrayList(containers.Kept), ar: *std.ArrayList(lib.ChunkArena), l: *lib.layout.LayoutResult, sa_: std.mem.Allocator, d: *lib.dom.Document, pg: *Page, cx: lib.style.Context, fo: *Fonts, im: *Images, v: lib.layout.engine.Viewport) !void {
            for (c.items) |*k| k.deinit();
            c.clearRetainingCapacity();
            // (Layout arenas are recycled, as an app would.)
            for (ar.items) |*a| {
                a.reset();
                try arena_pool_g.append(g, a.*);
            }
            ar.clearRetainingCapacity();
            try c.append(g, try containers.computeKept(g, sa_, d, pg.sheets, cx, fo.backend(), im.backend()));
            try ar.append(g, lib.ChunkArena.init(g));
            l.* = try lib.layout.layoutDocument(ar.items[0].allocator(), d, &c.items[0].styles, v, fo.backend(), im.backend());
        }
    }.f;
    try Restart(gpa, &chain, &arenas, &layout, sa, doc, page, ctx, &fonts, &images, vp);
    // The targets.
    var targets: std.ArrayList(*lib.dom.Node) = .empty;
    defer targets.deinit(gpa);
    {
        var all: std.ArrayList(*lib.dom.Node) = .empty;
        defer all.deinit(gpa);
        const body = doc.body() orelse return error.NoBody;
        var it: ?*lib.dom.Node = body.first_child;
        while (it) |n| : (it = n.nextInTree(body)) if (n.isElement()) try all.append(gpa, n);
        const step = @max(1, all.items.len / @min(limit, @max(all.items.len, 1)));
        var k: usize = 0;
        while (k < all.items.len and targets.items.len < limit) : (k += step) try targets.append(gpa, all.items[k]);
    }
    const sampler: ?*Sampler = if (sample) try Sampler.init(gpa) else null;
    defer if (sampler) |sp| sp.report(gpa);
    if (sample_phase_g != null) {
        sampler_g = sampler;
        lib.layout.engine.dbg_phase_hook = &phaseHook;
    }
    var count_allocs = false;
    for (args[3..]) |a| if (std.mem.eql(u8, a, "--count-allocs")) {
        count_allocs = true;
    };
    var cprof: @import("sampler.zig").AllocProfile = .{ .child = gpa, .gpa = gpa, .count_calls = std.c.getenv("LIMN_ALLOC_BYTES") == null, .active = false };
    defer if (count_allocs) cprof.report();
    count_prof_g = if (count_allocs) &cprof else null;
    var t_style: f64 = 0;
    var t_layout: f64 = 0;
    var count: usize = 0;
    style_only_g = style_only;
    var stats_acc: [4]usize = .{ 0, 0, 0, 0 };
    for (args[3..]) |a| if (std.mem.eql(u8, a, "--stats")) {
        stats_g = &stats_acc;
    };
    const Step = struct {
        fn run(g: std.mem.Allocator, c: *std.ArrayList(containers.Kept), ar: *std.ArrayList(lib.ChunkArena), l: *lib.layout.LayoutResult, sa_: std.mem.Allocator, d: *lib.dom.Document, pg: *Page, cx: lib.style.Context, fo: *Fonts, im: *Images, v: lib.layout.engine.Viewport, i_o: std.Io, muts: []const lib.style.cascade.Mutation, ts: *f64, tl: *f64, sp: ?*Sampler) !void {
            const prev = &c.items[c.items.len - 1];
            var touched: std.ArrayList(*lib.dom.Node) = .empty;
            defer touched.deinit(g);
            for (muts) |m| switch (m) {
                .inserted => |n| if (n.parent) |p| try touched.append(g, p),
                .removed => |p| try touched.append(g, p),
                .text => |t| try touched.append(g, t),
            };
            if (!layout_only_g) if (sp) |x| x.resume_();
            var mark = std.Io.Clock.Timestamp.now(i_o, .awake);
            const k = try containers.restyleMutations(g, sa_, d, pg.sheets, cx, prev, muts, fo.backend(), im.backend());
            ts.* += msSince(i_o, &mark);
            if (style_only_g) if (sp) |x| x.pause();
            if (layout_only_g and sample_phase_g == null) if (sp) |x| x.resume_();
            try c.append(g, k);
            const old_styles = &c.items[c.items.len - 2].styles;
            try ar.append(g, arena_pool_g.pop() orelse lib.ChunkArena.init(g));
            const la_real = ar.items[ar.items.len - 1].allocator();
            const la = if (count_prof_g) |cp| blk: {
                cp.child = la_real;
                cp.active = true;
                break :blk cp.allocator();
            } else la_real;
            defer if (count_prof_g) |cp| {
                cp.active = false;
            };
            const saved_ph = lib.layout.engine.dbg_phase;
            lib.layout.engine.dbg_phase = .{ 0, 0, 0, 0, 0, 0 };
            defer {
                for (&dbg_ph_g, lib.layout.engine.dbg_phase) |*x, y| x.* += y;
                lib.layout.engine.dbg_phase = saved_ph;
            }
            in_relayout_g = true;
            defer {
                in_relayout_g = false;
                if (sample_phase_g != null) if (sp) |x| x.pause();
            }
            l.* = try lib.layout.engine.relayoutDocument(la, d, &c.items[c.items.len - 1].styles, v, fo.backend(), im.backend(), .{ .prev = l, .prev_styles = old_styles, .touched = touched.items });
            tl.* += msSince(i_o, &mark);
            if (sp) |x| x.pause();
            if (stats_g) |acc| if (l.root) |r| boxStats(r, l.gen, acc);
            if (stats_g != null) {
                arena_used_g += ar.items[ar.items.len - 1].queryUsed();
                arena_cap_g += ar.items[ar.items.len - 1].queryCapacity();
            }
        }
    }.run;
    var per: std.ArrayList(struct { f64, *lib.dom.Node, [6]i96, f64, usize }) = .empty;
    defer {
        std.mem.sort(@TypeOf(per.items[0]), per.items, {}, struct {
            fn f(_: void, a: @TypeOf(per.items[0]), b: @TypeOf(per.items[0])) bool {
                return a[0] > b[0];
            }
        }.f);
        var tot: f64 = 0;
        for (per.items) |x| tot += x[0];
        std.debug.print("per target total {d:.3} ms; top:\n", .{tot});
        for (per.items[0..@min(15, per.items.len)]) |x| {
            const e = x[1].asElement().?;
            const p = if (x[1].parent) |pp| (if (pp.asElement()) |pe| pe.local_name else "#") else "-";
            std.debug.print("  {d:.4} ms <{s}> in <{s}>: style {d:.3} build {d:.3} layout {d:.3} pos {d:.3} index {d:.3}\n", .{ x[0], e.local_name, p, x[3], @as(f64, @floatFromInt(x[2][1])) / 1e6, @as(f64, @floatFromInt(x[2][3])) / 1e6, @as(f64, @floatFromInt(x[2][4])) / 1e6, @as(f64, @floatFromInt(x[2][5])) / 1e6 });
        }
        per.deinit(gpa);
    }
    for (0..rounds) |_| for (targets.items) |e| {
        const t_before = t_style + t_layout;
        const ts_before = t_style;
        const ph_before = dbg_ph_g;
        defer {
            var d: [6]i96 = undefined;
            for (&d, dbg_ph_g, ph_before) |*x, y, z| x.* = y - z;
            per.append(gpa, .{ t_style + t_layout - t_before, e, d, t_style - ts_before, 0 }) catch {};
        }
        if (chain.items.len > 64) try Restart(gpa, &chain, &arenas, &layout, sa, doc, page, ctx, &fonts, &images, vp);
        if (std.mem.eql(u8, kind, "remove")) {
            const parent = e.parent orelse continue;
            const next = e.next_sibling;
            e.remove();
            try Step(gpa, &chain, &arenas, &layout, sa, doc, page, ctx, &fonts, &images, vp, io, &.{.{ .removed = parent }}, &t_style, &t_layout, sampler);
            parent.insertBefore(e, next);
            try Step(gpa, &chain, &arenas, &layout, sa, doc, page, ctx, &fonts, &images, vp, io, &.{.{ .inserted = e }}, &t_style, &t_layout, sampler);
            count += 2;
        } else {
            var tc = e.first_child;
            while (tc) |t| : (tc = t.next_sibling) if (t.nodeType() == .text) break;
            const t = tc orelse continue;
            const old = try gpa.dupe(u8, t.textData());
            defer gpa.free(old);
            const longer = try std.fmt.allocPrint(gpa, "{s} changed", .{old});
            defer gpa.free(longer);
            try doc.setText(t, longer);
            try Step(gpa, &chain, &arenas, &layout, sa, doc, page, ctx, &fonts, &images, vp, io, &.{.{ .text = t }}, &t_style, &t_layout, sampler);
            try doc.setText(t, old);
            try Step(gpa, &chain, &arenas, &layout, sa, doc, page, ctx, &fonts, &images, vp, io, &.{.{ .text = t }}, &t_style, &t_layout, sampler);
            count += 2;
        }
    };
    const n: f64 = @floatFromInt(@max(count, 1));
    {
        const ph = dbg_ph_g;
        std.debug.print("phases (ms per mutation): path {d:.4}, build {d:.4}, ctx {d:.4}, layout {d:.4}, positions {d:.4}, index {d:.4}\n", .{ @as(f64, @floatFromInt(ph[0])) / 1e6 / n, @as(f64, @floatFromInt(ph[1])) / 1e6 / n, @as(f64, @floatFromInt(ph[2])) / 1e6 / n, @as(f64, @floatFromInt(ph[3])) / 1e6 / n, @as(f64, @floatFromInt(ph[4])) / 1e6 / n, @as(f64, @floatFromInt(ph[5])) / 1e6 / n });
    }
    if (stats_g != null) std.debug.print("arena per relayout: used {d:.0} B, capacity {d:.0} B\n", .{ @as(f64, @floatFromInt(arena_used_g)) / n, @as(f64, @floatFromInt(arena_cap_g)) / n });
    if (stats_g) |acc| std.debug.print("boxes per relayout: {d:.0} total, {d:.1} new, {d:.1} not kept, {d:.1} positioned\n", .{ @as(f64, @floatFromInt(acc[0])) / n, @as(f64, @floatFromInt(acc[1])) / n, @as(f64, @floatFromInt(acc[2])) / n, @as(f64, @floatFromInt(acc[3])) / n });
    std.debug.print("{d} mutations ({s}): styles {d:.4} ms, layout {d:.4} ms, total {d:.4} ms per mutation\n", .{ count, kind, t_style / n, t_layout / n, (t_style + t_layout) / n });
}

/// `limn memstat <page> [--width W]`: what the styles and the layout of
/// a page hold (counts and bytes).
fn memStat(init: std.process.Init, args: []const [:0]const u8) !void {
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
    var serial = false;
    for (args[3..]) |a| if (std.mem.eql(u8, a, "--serial")) {
        serial = true;
    };
    var fonts = fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    var images = Images.init(gpa, io, page.base_dir);
    defer images.deinit();
    const mb = struct {
        fn f(x: usize) f64 {
            return @as(f64, @floatFromInt(x)) / 1048576;
        }
    }.f;
    var nodes: usize = 0;
    var elements: usize = 0;
    {
        const root = page.doc.root();
        var it: ?*lib.dom.Node = root.first_child;
        while (it) |n| : (it = n.nextInTree(root)) {
            nodes += 1;
            if (n.isElement()) elements += 1;
        }
    }
    {
        var max_kids: usize = 0;
        var max_depth: usize = 0;
        var widest: ?*lib.dom.Node = null;
        const root = page.doc.root();
        var it: ?*lib.dom.Node = root.first_child;
        while (it) |n| : (it = n.nextInTree(root)) {
            if (!n.isElement()) continue;
            var k: usize = 0;
            var c = n.first_child;
            while (c) |x| : (c = x.next_sibling) if (x.isElement()) {
                k += 1;
            };
            if (k > max_kids) {
                max_kids = k;
                widest = n;
            }
            var d: usize = 0;
            var p = n.parent;
            while (p) |q| : (p = q.parent) d += 1;
            max_depth = @max(max_depth, d);
        }
        std.debug.print("max element children {d} (<{s}>), max depth {d}\n", .{ max_kids, if (widest) |w| w.asElement().?.local_name else "", max_depth });
    }
    for (args[3..]) |arg| if (std.mem.eql(u8, arg, "--box-fields")) {
        inline for (std.meta.fields(lib.layout.Box)) |fld| std.debug.print("BOXFIELD {d} {s} @{d}\n", .{ @sizeOf(fld.type), fld.name, @offsetOf(lib.layout.Box, fld.name) });
    };
    std.debug.print("nodes {d}, elements {d}; sizeof Node {d}, Box {d}, ComputedStyle {d}, Fragment {d}\n", .{ nodes, elements, @sizeOf(lib.dom.Node), @sizeOf(lib.layout.Box), @sizeOf(lib.style.ComputedStyle), @sizeOf(lib.layout.inline_layout.Fragment) });
    {
        var rules: usize = 0;
        var sheet_bytes: usize = 0;
        for (page.author) |*s| {
            rules += s.rules.len;
            sheet_bytes += s.arena.queryCapacity();
        }
        std.debug.print("author sheets: {d} rules, {d:.1} MB in arenas\n", .{ rules, mb(sheet_bytes) });
    }
    for (args[3..]) |arg| if (std.mem.eql(u8, arg, "--alloc-sheets")) {
        // The author sheets parsed again, their allocations by caller.
        const SheetWrap = struct {
            var prof: @import("sampler.zig").AllocProfile = undefined;
            fn wrap(a: std.mem.Allocator) std.mem.Allocator {
                prof.child = a;
                return prof.allocator();
            }
        };
        SheetWrap.prof = .{ .child = gpa, .gpa = gpa };
        lib.style.stylesheet.debug_wrap = &SheetWrap.wrap;
        const again = try lib.style.documentStylesheets(gpa, page.doc, page.loader(), "");
        lib.style.stylesheet.debug_wrap = null;
        for (again) |*s| s.deinit();
        gpa.free(again);
        SheetWrap.prof.report();
    };
    var style_prof: @import("sampler.zig").AllocProfile = .{ .child = gpa, .gpa = gpa };
    const Wrap = struct {
        var prof: *@import("sampler.zig").AllocProfile = undefined;
        fn wrap(a: std.mem.Allocator) std.mem.Allocator {
            prof.child = a;
            return prof.allocator();
        }
    };
    for (args[3..]) |a| if (std.mem.eql(u8, a, "--alloc-styles")) {
        Wrap.prof = &style_prof;
        lib.style.cascade.debug_wrap = &Wrap.wrap;
        serial = true;
    };
    const ws0 = privateWorkingSetMb();
    var styles = try lib.style.computeDocumentWithContainers(gpa, page.scratch.allocator(), page.doc, page.sheets, .{ .viewport_width = width, .viewport_height = 900, .text = fonts.backend(), .state = page.state(), .io = if (serial) null else io }, fonts.backend(), null);
    defer styles.deinit();
    const ws1 = privateWorkingSetMb();
    {
        var lazy_bytes: usize = 0;
        for (page.author) |*s| if (s.lazy) |lz| {
            lazy_bytes += lz.arena.queryCapacity();
        };
        std.debug.print("author sheets: {d:.1} MB of blocks parsed when they first matched\n", .{mb(lazy_bytes)});
    }
    if (lib.style.cascade.debug_wrap != null) {
        lib.style.cascade.debug_wrap = null;
        style_prof.report();
    }
    var style_bytes = styles.arena.queryCapacity();
    for (styles.worker_arenas.items) |*a| style_bytes += a.queryCapacity();
    var distinct: std.AutoHashMapUnmanaged(*const lib.style.ComputedStyle, void) = .empty;
    defer distinct.deinit(gpa);
    var sit = styles.map.valueIterator();
    while (sit.next()) |st| try distinct.put(gpa, st.*, {});
    std.debug.print("styles: {d:.1} MB in arenas, {d} entries, {d} distinct objects ({d:.1} MB of them); process +{d:.1} MB\n", .{ mb(style_bytes), styles.map.count(), distinct.count(), mb(distinct.count() * @sizeOf(lib.style.ComputedStyle)), ws1 - ws0 });
    // Value classes among the distinct objects, and the fields whose
    // bytes differ between equal values.
    for (args[3..]) |a| if (std.mem.eql(u8, a, "--classes")) {
        var reps: std.ArrayList(*const lib.style.ComputedStyle) = .empty;
        defer reps.deinit(gpa);
        var field_hits: std.StringArrayHashMapUnmanaged(usize) = .empty;
        defer field_hits.deinit(gpa);
        var dit = distinct.keyIterator();
        while (dit.next()) |k| {
            const st = k.*;
            const found = for (reps.items) |r| {
                if (lib.style.diff.deepEql(lib.style.ComputedStyle, r.*, st.*)) break r;
            } else null;
            if (found) |r| {
                @setEvalBranchQuota(100000);
                inline for (std.meta.fields(lib.style.ComputedStyle)) |fld| {
                    if (!std.mem.eql(u8, std.mem.asBytes(&@field(r.*, fld.name)), std.mem.asBytes(&@field(st.*, fld.name)))) {
                        const g = try field_hits.getOrPut(gpa, fld.name);
                        if (!g.found_existing) g.value_ptr.* = 0;
                        g.value_ptr.* += 1;
                    }
                }
            } else try reps.append(gpa, st);
        }
        std.debug.print("value classes {d}; fields differing in bytes:", .{reps.items.len});
        var fit = field_hits.iterator();
        while (fit.next()) |e| std.debug.print(" {s}={d}", .{ e.key_ptr.*, e.value_ptr.* });
        std.debug.print("\n", .{});
    };
    var la = std.heap.ArenaAllocator.init(gpa);
    defer la.deinit();
    var profile_alloc = false;
    for (args[3..]) |a| if (std.mem.eql(u8, a, "--alloc")) {
        profile_alloc = true;
    };
    var prof: @import("sampler.zig").AllocProfile = .{ .child = la.allocator(), .gpa = gpa };
    const result = try lib.layout.layoutDocument(if (profile_alloc) prof.allocator() else la.allocator(), page.doc, &styles, .{ .width = width, .height = 900, .io = if (serial or profile_alloc) null else io }, fonts.backend(), images.backend());
    if (profile_alloc) prof.report();
    const ws2 = privateWorkingSetMb();
    var boxes: usize = 0;
    var anon: usize = 0;
    var anon_styles: std.AutoHashMapUnmanaged(*const lib.style.ComputedStyle, void) = .empty;
    defer anon_styles.deinit(gpa);
    var ifcs: usize = 0;
    var frags: usize = 0;
    var chars: usize = 0;
    var lines: usize = 0;
    var cached: usize = 0;
    var kinds = [_]usize{0} ** 32;
    const W = struct {
        fn walk(b: *lib.layout.Box, c: anytype) !void {
            c.boxes.* += 1;
            c.kinds[@intFromEnum(b.kind)] += 1;
            if (b.lay != null) c.cached.* += 1;
            if (b.node == null or b.anonymous) {
                c.anon.* += 1;
                if (!c.distinct.contains(b.style)) try c.anon_styles.put(c.gpa, b.style, {});
            }
            if (b.ifc) |ifc| {
                c.ifcs.* += 1;
                c.frags.* += ifc.fragments.len;
                c.lines.* += ifc.lines.len;
                for (ifc.fragments) |fr| c.chars.* += fr.text.len;
            }
            var ch = b.first_child;
            while (ch) |x| : (ch = x.next_sibling) try walk(x, c);
            if (b.marker) |m| try walk(m, c);
        }
    };
    if (result.root) |r| try W.walk(r, .{ .boxes = &boxes, .anon = &anon, .anon_styles = &anon_styles, .ifcs = &ifcs, .frags = &frags, .chars = &chars, .lines = &lines, .cached = &cached, .kinds = &kinds, .distinct = &distinct, .gpa = gpa });
    std.debug.print("layout: {d:.1} MB in arena; process +{d:.1} MB\n", .{ mb(la.queryCapacity()), ws2 - ws1 });
    std.debug.print("  boxes {d} ({d:.1} MB), anonymous {d}, own styles of those {d} ({d:.1} MB), with content-layout cache {d}\n", .{ boxes, mb(boxes * @sizeOf(lib.layout.Box)), anon, anon_styles.count(), mb(anon_styles.count() * @sizeOf(lib.style.ComputedStyle)), cached });
    std.debug.print("  IFCs {d}, lines {d}, fragments {d} ({d:.1} MB), text chars {d} (~{d:.1} MB as text+advances+fonts)\n", .{ ifcs, lines, frags, mb(frags * @sizeOf(lib.layout.inline_layout.Fragment)), chars, mb(chars * 12) });
    std.debug.print("  kinds:", .{});
    inline for (@typeInfo(lib.layout.box.Kind).@"enum".fields) |fld| if (kinds[fld.value] > 0) std.debug.print(" {s} {d}", .{ fld.name, kinds[fld.value] });
    std.debug.print("\n  intrinsic cache entries {d}\n", .{result.intrinsic_cache.count()});
    var pa = std.heap.ArenaAllocator.init(gpa);
    defer pa.deinit();
    var dprof: @import("sampler.zig").AllocProfile = .{ .child = pa.allocator(), .gpa = gpa };
    const ws3 = privateWorkingSetMb();
    const list = try lib.paint.build(if (profile_alloc) dprof.allocator() else pa.allocator(), &result, fonts.backend());
    const ws4 = privateWorkingSetMb();
    var kinds_c = [_]usize{0} ** 64;
    for (list.commands) |cmd| kinds_c[@intFromEnum(std.meta.activeTag(cmd))] += 1;
    std.debug.print("paint: {d:.1} MB in arena; process +{d:.1} MB; commands {d} x {d} bytes ({d:.1} MB), runs {d} x {d} bytes, units {d}\n  command kinds:", .{ mb(pa.queryCapacity()), ws4 - ws3, list.commands.len, @sizeOf(lib.paint.Command), mb(list.commands.len * @sizeOf(lib.paint.Command)), list.runs.items.len, @sizeOf(lib.paint.Run), list.units.len });
    inline for (@typeInfo(std.meta.Tag(lib.paint.Command)).@"enum".fields) |fld| if (kinds_c[fld.value] > 0) std.debug.print(" {s} {d}", .{ fld.name, kinds_c[fld.value] });
    std.debug.print("\n", .{});
    if (profile_alloc) dprof.report();
    // Raster of the first viewport.
    {
        var rprof: @import("sampler.zig").AllocProfile = .{ .child = gpa, .gpa = gpa };
        const ra = if (profile_alloc) rprof.allocator() else gpa;
        const ws5 = privateWorkingSetMb();
        var canvas = try raster.Canvas.initIo(ra, @intFromFloat(@ceil(list.width)), @intFromFloat(@min(@ceil(list.height), 900)), lib.css.values.Color.white, if (profile_alloc) null else io);
        defer canvas.deinit();
        var renderer: raster.Renderer = .{ .gpa = ra, .fonts = &fonts, .images = &images, .io = if (profile_alloc) null else io };
        defer renderer.deinit();
        try renderer.render(&canvas, list);
        std.debug.print("raster: process +{d:.1} MB (canvas {d:.1} MB)\n", .{ privateWorkingSetMb() - ws5, mb(canvas.pixels.len * 4) });
        if (profile_alloc) rprof.report();
    }
}

/// `limn cqcheck <page> [--width W]`: compares the container sizes of
/// the trimmed measuring layout with those of a full one.
fn cqCheck(init: std.process.Init, args: []const [:0]const u8) !void {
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
    var fonts = fonts_mod.init(gpa, io);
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
fn styleBench(init: std.process.Init, args: []const [:0]const u8) !void {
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
            sample_phase_g = try std.fmt.parseInt(usize, args[i + 1], 10);
        }
    }
    const sampler: ?*Sampler = if (sample) try Sampler.init(gpa) else null;
    defer if (sampler) |sp| sp.report(gpa);
    if (sample_phase_g != null) {
        sampler_g = sampler;
        in_relayout_g = true;
        lib.layout.engine.dbg_phase_hook = &phaseHook;
    }
    const html = try std.Io.Dir.cwd().readFileAlloc(io, args[2], gpa, .limited(64 << 20));
    defer gpa.free(html);
    var ua = try lib.style.Stylesheet.userAgent(gpa);
    defer ua.deinit();
    const page = try Page.init(gpa, io, &ua, args[2], html);
    defer page.deinit();
    var fonts = fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    const ctx: lib.style.Context = .{ .viewport_width = width, .viewport_height = 900, .text = fonts.backend(), .state = page.state(), .io = if (serial) null else io };
    const times = try gpa.alloc(f64, iters);
    defer gpa.free(times);
    var count: usize = 0;
    for (times) |*t| {
        var mark = std.Io.Clock.Timestamp.now(io, .awake);
        if (sample_phase_g == null) if (sampler) |sp| sp.resume_();
        var st = if (plain) try lib.style.computeDocument(gpa, page.doc, page.sheets, ctx) else try lib.style.computeDocumentWithContainers(gpa, page.scratch.allocator(), page.doc, page.sheets, ctx, fonts.backend(), null);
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

/// `limn hover <page> [--width W] [--limit N]`: moves the hover from
/// element to element (document order, like a pointer moving over the
/// page) and compares, for each step, the fast path (incremental restyle
/// from the previous state, boxes repointed when only paint changed, no new
/// layout) with a full recomputation: the rendered pixels must be
/// identical. Prints how often the fast path applies and the time of both.
fn hoverTest(init: std.process.Init, args: []const [:0]const u8) !void {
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
    var chain_steps: usize = 0;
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
    var fonts = fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    var images = Images.init(gpa, io, page.base_dir);
    defer images.deinit();
    const containers = lib.style.containers;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    // The selector index, kept like an app keeps it.
    const rule_index = try lib.style.RuleIndex.build(gpa, page.sheets);
    defer rule_index.deinit();
    const base_ctx: lib.style.Context = .{ .viewport_width = width, .viewport_height = height, .text = fonts.backend(), .io = io, .rule_index = rule_index };
    const vp: lib.layout.engine.Viewport = .{ .width = width, .height = height, .io = io };
    // The previous state: its styles and layout (what an app keeps).
    var prev = try containers.computeKept(gpa, scratch.allocator(), page.doc, page.sheets, base_ctx, fonts.backend(), null);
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
    var t_raster_full: f64 = 0;
    var t_raster_fast: f64 = 0;
    var damage_renders: usize = 0;

    var tested: usize = 0;
    var fast_ok: usize = 0;
    var same: usize = 0;
    var repainted: usize = 0;
    var partial: usize = 0;
    var t_full: f64 = 0;
    var t_fast: f64 = 0;
    var t_full_fast_cases: f64 = 0;
    var t_parts: [3]f64 = @splat(0);
    var frame_arena = std.heap.ArenaAllocator.init(gpa);
    defer frame_arena.deinit();
    const root = page.doc.root();
    var it: ?*lib.dom.Node = root.first_child;
    while (it) |n| : (it = n.nextInTree(root)) {
        if (!n.isElement() or tested >= limit) continue;
        tested += 1;
        var ctx = base_ctx;
        ctx.state.hover = n;
        // Full: styles (with the measuring layout), layout, paint.
        var mark = std.Io.Clock.Timestamp.now(io, .awake);
        var full_arena = std.heap.ArenaAllocator.init(gpa);
        var kf = try containers.computeKept(gpa, scratch.allocator(), page.doc, page.sheets, ctx, fonts.backend(), null);
        const rf = try lib.layout.layoutDocument(full_arena.allocator(), page.doc, &kf.styles, vp, fonts.backend(), images.backend());
        const lf = try lib.paint.build(full_arena.allocator(), &rf, fonts.backend());
        const full_ms = msSince(io, &mark);
        t_full += full_ms;
        var cf = try raster.Canvas.initIo(gpa, @intFromFloat(@ceil(lf.width)), @intFromFloat(@ceil(lf.height)), lib.css.values.Color.white, io);
        defer cf.deinit();
        var rr_full: raster.Renderer = .{ .gpa = gpa, .fonts = &fonts, .images = &images, .io = io, .retain_bounds = true };
        defer rr_full.deinit();
        {
            var rmark = std.Io.Clock.Timestamp.now(io, .awake);
            try rr_full.render(&cf, lf);
            t_raster_full += msSince(io, &rmark);
        }
        // Fast: from the previous state.
        fast: {
            // The display list memory is reused between frames (as an app would).
            _ = frame_arena.reset(.retain_capacity);
            const tmp_arena = &frame_arena;
            mark = std.Io.Clock.Timestamp.now(io, .awake);
            if (sampler) |sp| sp.resume_();
            const k1_opt = try containers.restyle(gpa, page.doc, page.sheets, ctx, &prev);
            if (sampler) |sp| sp.pause();
            var k1 = k1_opt orelse break :fast;
            var keep_k1 = false;
            defer if (!keep_k1) k1.deinit();
            var m2 = mark;
            t_parts[0] += msSince(io, &m2);
            var boxes: std.ArrayList(*lib.layout.Box) = .empty;
            defer boxes.deinit(gpa);
            const updated = (try lib.layout.restyle.applyPaintOnlyBoxes(gpa, &prev_layout, &prev.styles, &k1.styles, k1.changed, &boxes)) orelse break :fast;
            t_parts[1] += msSince(io, &m2);
            // The kept display list is updated in place where possible.
            var damage: std.ArrayList(lib.paint.Damage) = .empty;
            const l1 = if (try lib.paint.updateDamage(prev_arena.allocator(), &prev_list, &prev_layout, fonts.backend(), boxes.items, &damage)) blk: {
                partial += 1;
                break :blk prev_list;
            } else try lib.paint.build(tmp_arena.allocator(), &prev_layout, fonts.backend());
            t_parts[2] += msSince(io, &m2);
            const fast_ms = msSince(io, &mark);
            fast_ok += 1;
            if (updated > 0) repainted += 1;
            t_fast += fast_ms;
            t_full_fast_cases += full_ms;
            // Pixels: the shown canvas redrawn where the list changed (in
            // full when the list was built again).
            const c1 = &shown;
            {
                var rmark = std.Io.Clock.Timestamp.now(io, .awake);
                var rr: raster.Renderer = .{ .gpa = gpa, .fonts = &fonts, .images = &images, .io = io, .retain_bounds = true };
                defer rr.deinit();
                const same_size = c1.width == @as(u32, @intFromFloat(@ceil(l1.width))) and c1.height == @as(u32, @intFromFloat(@ceil(l1.height)));
                if (same_size and l1.id == prev_list.id and try rr.renderDamage(c1, l1, shown_bounds, damage.items, lib.css.values.Color.white)) {
                    damage_renders += 1;
                } else {
                    c1.deinit();
                    c1.* = try raster.Canvas.initIo(gpa, @intFromFloat(@ceil(l1.width)), @intFromFloat(@ceil(l1.height)), lib.css.values.Color.white, io);
                    try rr.render(c1, l1);
                }
                t_raster_fast += msSince(io, &rmark);
                gpa.free(shown_bounds);
                shown_bounds = rr.bounds;
                rr.bounds = &.{};
            }
            if (c1.width == cf.width and c1.height == cf.height and std.mem.eql(u8, c1.pixels, cf.pixels)) {
                same += 1;
                if (chain and l1.id == prev_list.id) {
                    // Continue from the updated state: the previous styles
                    // stay alive (the new ones point into them).
                    try chained.append(gpa, prev);
                    prev = k1;
                    keep_k1 = true;
                    chain_steps += 1;
                    kf.deinit();
                    full_arena.deinit();
                    continue;
                }
            } else {
                const e = n.asElement().?;
                std.debug.print("MISMATCH hovering <{s}> id={s}\n", .{ e.local_name, e.getAttribute("id") orelse "" });
            }
        }
        // The full result becomes the previous state (and shown).
        prev.deinit();
        prev = kf;
        prev_arena.deinit();
        prev_arena = full_arena;
        prev_layout = rf;
        // (The layout names its arena, which has moved: what later steps
        // derive for its boxes, anonymous boxes' styles, would be allocated
        // from the next step's arena, at the address this one had, and
        // freed with it.)
        prev_layout.arena = prev_arena.allocator();
        prev_list = lf;
        shown.deinit();
        shown = try raster.Canvas.initIo(gpa, cf.width, cf.height, lib.css.values.Color.white, io);
        @memcpy(shown.pixels, cf.pixels);
        gpa.free(shown_bounds);
        shown_bounds = rr_full.bounds;
        rr_full.bounds = &.{};
    }
    std.debug.print("raster per step: full {d:.3} ms, fast {d:.3} ms (redrawn by damage {d} times)\n", .{ t_raster_full / @as(f64, @floatFromInt(@max(tested, 1))), t_raster_fast / @as(f64, @floatFromInt(@max(fast_ok, 1))), damage_renders });
    std.debug.print("{d} elements hovered; fast path applied to {d}, identical pixels {d}, mismatches {d}, with paint changes {d}\n", .{ tested, fast_ok, same, fast_ok - same, repainted });
    if (fast_ok > 0) std.debug.print("styles+layout+paint per hover: full {d:.2} ms, fast {d:.2} ms (same cases)\n", .{ t_full_fast_cases / @as(f64, @floatFromInt(fast_ok)), t_fast / @as(f64, @floatFromInt(fast_ok)) });
    if (tested > 0) std.debug.print("full path average over all hovers: {d:.2} ms\n", .{t_full / @as(f64, @floatFromInt(tested))});
    if (chain) std.debug.print("chained steps: {d}\n", .{chain_steps});
    if (fast_ok > 0) std.debug.print("fast path parts: restyle {d:.3} ms, boxes {d:.3} ms, display list {d:.3} ms (updated in place {d} times)\n", .{ t_parts[0] / @as(f64, @floatFromInt(fast_ok)), t_parts[1] / @as(f64, @floatFromInt(fast_ok)), t_parts[2] / @as(f64, @floatFromInt(fast_ok)), partial });
}

fn msSince(io: std.Io, mark: *std.Io.Clock.Timestamp) f64 {
    const now = std.Io.Clock.Timestamp.now(io, .awake);
    const d = mark.durationTo(now);
    mark.* = now;
    return @as(f64, @floatFromInt(d.raw.nanoseconds)) / 1e6;
}

/// `limn attrs <page> [--width W] [--limit N]`: for each element, sets
/// a style attribute that only recolors, one that changes layout, and
/// toggles a class used by the page's style sheets; each time the fast
/// update (incremental restyle, boxes repointed, no layout) is compared
/// with a full recomputation, pixel for pixel.
fn attrsTest(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    var width: f32 = 1366;
    var limit: usize = std.math.maxInt(usize);
    var i: usize = 3;
    while (i + 1 < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--width")) width = try std.fmt.parseFloat(f32, args[i + 1]);
        if (std.mem.eql(u8, args[i], "--limit")) limit = try std.fmt.parseInt(usize, args[i + 1], 10);
    }
    const height: f32 = 900;
    var attr_like_edge = false;
    for (args[3..]) |a| if (std.mem.eql(u8, a, "--like-edge")) {
        attr_like_edge = true;
    };
    var sample_raster = false;
    for (args[3..]) |a| if (std.mem.eql(u8, a, "--sample-raster")) {
        sample_raster = true;
    };
    var attr_sample = sample_raster;
    for (args[3..]) |a| if (std.mem.eql(u8, a, "--sample")) {
        attr_sample = true;
    };
    const attr_sampler: ?*Sampler = if (attr_sample) try Sampler.init(gpa) else null;
    defer if (attr_sampler) |sp| sp.report(gpa);
    var attr_alloc = false;
    for (args[3..]) |a| if (std.mem.eql(u8, a, "--alloc")) {
        attr_alloc = true;
    };
    var aprof: @import("sampler.zig").AllocProfile = .{ .child = gpa, .gpa = gpa };
    defer if (attr_alloc) aprof.report();
    aprof.active = false;
    for (args[3..]) |arg| if (std.mem.eql(u8, arg, "--frees")) {
        aprof.record_frees = true;
    };
    const fgpa = if (attr_alloc) aprof.allocator() else gpa;
    const html = try std.Io.Dir.cwd().readFileAlloc(io, args[2], gpa, .limited(64 << 20));
    defer gpa.free(html);
    var ua = try lib.style.Stylesheet.userAgent(gpa);
    defer ua.deinit();
    const page = try Page.init(gpa, io, &ua, args[2], html);
    defer page.deinit();
    var fonts = fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    var images = Images.init(gpa, io, page.base_dir);
    defer images.deinit();
    const containers = lib.style.containers;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    // The selector index, kept like an app keeps it.
    const rule_index = try lib.style.RuleIndex.build(gpa, page.sheets);
    defer rule_index.deinit();
    const ctx: lib.style.Context = .{ .viewport_width = width, .viewport_height = height, .text = fonts.backend(), .io = io, .rule_index = rule_index };
    const vp: lib.layout.engine.Viewport = .{ .width = width, .height = height, .io = io };
    // Class names used in the page's selectors.
    var classes: std.ArrayList([]const u8) = .empty;
    for (page.author) |sh| for (sh.rules) |r| for (r.selectors) |sel| for (sel.compounds) |cp| for (cp.classes) |cl| {
        var dup = false;
        for (classes.items) |x| if (std.mem.eql(u8, x, cl)) {
            dup = true;
        };
        if (!dup) try classes.append(sa, cl);
    };
    var prev = try containers.computeKept(gpa, sa, page.doc, page.sheets, ctx, fonts.backend(), null);
    defer prev.deinit();
    var prev_arena = std.heap.ArenaAllocator.init(gpa);
    defer prev_arena.deinit();
    var prev_layout = try lib.layout.layoutDocument(prev_arena.allocator(), page.doc, &prev.styles, vp, fonts.backend(), images.backend());

    var changes: usize = 0;
    var fast_ok: usize = 0;
    var same: usize = 0;
    var repainted: usize = 0;
    var t_full: f64 = 0;
    var t_fast: f64 = 0;
    var t_parts = [3]f64{ 0, 0, 0 };
    var t_damage: f64 = 0;
    var elements: usize = 0;
    var partial: usize = 0;
    var damage_renders: usize = 0;
    const root = page.doc.root();
    var it: ?*lib.dom.Node = root.first_child;
    // --like-edge: elements spread over the body's descendants, colour only.
    var spread: std.ArrayList(*lib.dom.Node) = .empty;
    defer spread.deinit(gpa);
    if (attr_like_edge) {
        var all: std.ArrayList(*lib.dom.Node) = .empty;
        defer all.deinit(gpa);
        const body_el = page.doc.body() orelse return error.NoBody;
        var bi: ?*lib.dom.Node = body_el.first_child;
        while (bi) |x| : (bi = x.nextInTree(body_el)) if (x.isElement()) try all.append(gpa, x);
        const step = @max(1, all.items.len / @min(limit, @max(all.items.len, 1)));
        var k: usize = 0;
        while (k < all.items.len and spread.items.len < limit) : (k += step) try spread.append(gpa, all.items[k]);
    }
    var spread_i: usize = 0;
    while (if (attr_like_edge) (if (spread_i < spread.items.len) spread.items[spread_i] else null) else it) |n| : ({
        if (attr_like_edge) spread_i += 1 else it = n.nextInTree(root);
    }) {
        if (!n.isElement() or elements >= limit) continue;
        elements += 1;
        const e = &n.data.element;
        for (0..3) |kind| {
            if (attr_like_edge and kind != 0) continue;
            if (attr_sampler) |sp| sp.pause();
            aprof.active = false;
            // The change (each is undone after its comparison).
            const name: []const u8 = if (kind == 2) "class" else "style";
            const old_value = e.getAttribute(name);
            var new_value: []const u8 = undefined;
            switch (kind) {
                // (--like-edge: the colour only, as tools/edgebench.mjs does.)
                0 => new_value = if (attr_like_edge) try std.fmt.allocPrint(sa, "{s};color:rgb(255,0,0)", .{old_value orelse ""}) else try std.fmt.allocPrint(sa, "{s};color:rgb(200,0,0);background-color:rgb(0,0,200)", .{old_value orelse ""}),
                1 => new_value = try std.fmt.allocPrint(sa, "{s};padding:7px", .{old_value orelse ""}),
                else => {
                    if (classes.items.len == 0) continue;
                    const cl = classes.items[elements % classes.items.len];
                    new_value = try std.fmt.allocPrint(sa, "{s} {s}", .{ old_value orelse "", cl });
                },
            }
            try setAttr(page.doc.arena.allocator(), e, name, new_value);
            defer setAttr(page.doc.arena.allocator(), e, name, old_value) catch {};
            changes += 1;
            // Full.
            var mark = std.Io.Clock.Timestamp.now(io, .awake);
            var full_arena = std.heap.ArenaAllocator.init(gpa);
            defer full_arena.deinit();
            var kf = try containers.computeKept(gpa, sa, page.doc, page.sheets, ctx, fonts.backend(), null);
            defer kf.deinit();
            const rf = try lib.layout.layoutDocument(full_arena.allocator(), page.doc, &kf.styles, vp, fonts.backend(), images.backend());
            const lf = try lib.paint.build(full_arena.allocator(), &rf, fonts.backend());
            const full_ms = msSince(io, &mark);
            // Fast (on a copy of the previous layout's boxes: lay it out again, untimed).
            var tmp_arena = std.heap.ArenaAllocator.init(fgpa);
            defer tmp_arena.deinit();
            var base = try lib.layout.layoutDocument(tmp_arena.allocator(), page.doc, &prev.styles, vp, fonts.backend(), images.backend());
            var base_list = try lib.paint.build(tmp_arena.allocator(), &base, fonts.backend());
            _ = &prev_layout;
            // The base list's pixels (redrawn where the update changes them).
            // (--like-edge: the first viewport, as an app shows it.)
            const vis = struct {
                fn h(l: lib.paint.DisplayList, like: bool) u32 {
                    return @intFromFloat(@ceil(if (like) @min(l.height, 900) else l.height));
                }
            }.h;
            var c1 = try raster.Canvas.initIo(gpa, @intFromFloat(@ceil(base_list.width)), vis(base_list, attr_like_edge), lib.css.values.Color.white, io);
            defer c1.deinit();
            var rr_base: raster.Renderer = .{ .gpa = gpa, .fonts = &fonts, .images = &images, .io = io, .retain_bounds = true };
            defer rr_base.deinit();
            try rr_base.render(&c1, base_list);
            mark = std.Io.Clock.Timestamp.now(io, .awake);
            if (!sample_raster) if (attr_sampler) |sp| sp.resume_();
            aprof.active = attr_alloc;
            var k1 = (try containers.restyleAttribute(fgpa, page.doc, page.sheets, ctx, &prev, n, name)) orelse {
                if (attr_sampler) |sp| sp.pause();
            aprof.active = false;
                continue;
            };
            defer k1.deinit();
            var pmark = mark;
            const t_restyle = msSince(io, &pmark);
            var boxes: std.ArrayList(*lib.layout.Box) = .empty;
            defer boxes.deinit(gpa);
            const updated = (try lib.layout.restyle.applyPaintOnlyBoxes(fgpa, &base, &prev.styles, &k1.styles, k1.changed, &boxes)) orelse {
                if (attr_sampler) |sp| sp.pause();
                aprof.active = false;
                continue;
            };
            const t_boxes = msSince(io, &pmark);
            // The display list is updated in place where possible.
            var damage: std.ArrayList(lib.paint.Damage) = .empty;
            const l1 = if (try lib.paint.updateDamage(tmp_arena.allocator(), &base_list, &base, fonts.backend(), boxes.items, &damage)) blk: {
                if (updated > 0) partial += 1;
                break :blk base_list;
            } else try lib.paint.build(tmp_arena.allocator(), &base, fonts.backend());
            if (attr_sampler) |sp| sp.pause();
            aprof.active = false;
            t_parts[0] += t_restyle;
            t_parts[1] += t_boxes;
            t_parts[2] += msSince(io, &pmark);
            const fast_ms = msSince(io, &mark);
            fast_ok += 1;
            if (updated > 0) repainted += 1;
            t_full += full_ms;
            t_fast += fast_ms;
            var cf = try raster.Canvas.initIo(gpa, @intFromFloat(@ceil(lf.width)), vis(lf, attr_like_edge), lib.css.values.Color.white, io);
            defer cf.deinit();
            {
                var rr: raster.Renderer = .{ .gpa = gpa, .fonts = &fonts, .images = &images, .io = io };
                defer rr.deinit();
                try rr.render(&cf, lf);
                const same_size = c1.width == @as(u32, @intFromFloat(@ceil(l1.width))) and c1.height == vis(l1, attr_like_edge);
                var rmark = std.Io.Clock.Timestamp.now(io, .awake);
                if (sample_raster) if (attr_sampler) |sp| sp.resume_();
                const dmg_ok = same_size and l1.id == base_list.id and try rr.renderDamage(&c1, l1, rr_base.bounds, damage.items, lib.css.values.Color.white);
                if (sample_raster) if (attr_sampler) |sp| sp.pause();
                if (dmg_ok) {
                    damage_renders += 1;
                    t_damage += msSince(io, &rmark);
                } else {
                    c1.deinit();
                    c1 = try raster.Canvas.initIo(gpa, @intFromFloat(@ceil(l1.width)), vis(l1, attr_like_edge), lib.css.values.Color.white, io);
                    try rr.render(&c1, l1);
                }
            }
            if (c1.width == cf.width and c1.height == cf.height and std.mem.eql(u8, c1.pixels, cf.pixels)) {
                same += 1;
            } else {
                std.debug.print("MISMATCH <{s}> change {d}\n", .{ e.local_name, kind });
                const fresh = try lib.paint.build(tmp_arena.allocator(), &base, fonts.backend());
                std.debug.print("  commands: updated {d}, fresh {d}\n", .{ l1.commands.len, fresh.commands.len });
                for (l1.commands, fresh.commands, 0..) |x, y, ci| {
                    if (!lib.paint.sameCommand(x, y)) {
                        std.debug.print("  first difference at {d}: {s} vs {s}\n", .{ ci, @tagName(x), @tagName(y) });
                        break;
                    }
                }
            }
        }
    }
    std.debug.print("{d} attribute changes; fast path applied to {d}, identical pixels {d}, mismatches {d}, with paint changes {d}, display list updated in place {d}, redrawn by damage {d}\n", .{ changes, fast_ok, same, fast_ok - same, repainted, partial, damage_renders });
    if (fast_ok > 0) std.debug.print("styles+layout+paint per change: full {d:.2} ms, fast {d:.2} ms (same cases)\n", .{ t_full / @as(f64, @floatFromInt(fast_ok)), t_fast / @as(f64, @floatFromInt(fast_ok)) });
    if (fast_ok > 0) std.debug.print("fast path parts: restyle {d:.3} ms, boxes {d:.3} ms, display list {d:.3} ms; damage redraw {d:.3} ms\n", .{ t_parts[0] / @as(f64, @floatFromInt(fast_ok)), t_parts[1] / @as(f64, @floatFromInt(fast_ok)), t_parts[2] / @as(f64, @floatFromInt(fast_ok)), t_damage / @as(f64, @floatFromInt(@max(damage_renders, 1))) });
}

fn setAttr(a: std.mem.Allocator, e: *lib.dom.Element, name: []const u8, value: ?[]const u8) !void {
    for (e.attributes.items, 0..) |*at, k| {
        if (at.namespace == .none and std.mem.eql(u8, at.name, name)) {
            if (value) |v| at.value = v else _ = e.attributes.orderedRemove(k);
            return;
        }
    }
    const v = value orelse return;
    // Attribute lists live in the document arena.
    try e.attributes.append(a, .{ .name = name, .value = v, .namespace = .none });
}
