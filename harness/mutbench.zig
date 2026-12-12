//! `limn mutbench`: times incremental restyles and relayouts of DOM
//! mutations.

const std = @import("std");
const lib = @import("limn");
const fonts_mod = @import("fonts.zig");
const Fonts = fonts_mod.Fonts;
const Images = @import("images.zig").Images;
const Page = @import("page.zig").Page;
const Sampler = @import("sampler.zig").Sampler;
const AllocProfile = @import("sampler.zig").AllocProfile;
const viewcheck = @import("viewcheck.zig");
const timing = @import("timing.zig");
const msSince = timing.msSince;
const phaseHook = timing.phaseHook;
const phase_sampling = &timing.phase_sampling;

fn boxStats(b: *lib.layout.Box, g: u32, acc: *[4]usize) void {
    acc[0] += 1;
    if (b.gen == g) acc[1] += 1;
    if (b.clean_gen != g) acc[2] += 1;
    if (b.pos_gen == g) acc[3] += 1;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) boxStats(ch, g, acc);
}

const MutBenchOptions = struct {
    width: f32 = 800,
    limit: usize = 60,
    rounds: usize = 20,
    kind: []const u8 = "text",
    sample: bool = false,
    /// --sample-style: the sampler profiles the restyles only.
    style_only: bool = false,
    /// --sample-layout, --sample-phase: the relayouts only.
    layout_only: bool = false,
    count_allocs: bool = false,
    /// --stats: boxes and arena bytes per relayout.
    stats: bool = false,

    /// (--sample-phase sets phase_sampling.phase.)
    fn parse(args: []const [:0]const u8) !MutBenchOptions {
        var o: MutBenchOptions = .{};
        var i: usize = 3;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--sample")) o.sample = true;
            if (std.mem.eql(u8, args[i], "--sample-style")) {
                o.sample = true;
                o.style_only = true;
            }
            if (std.mem.eql(u8, args[i], "--sample-layout")) {
                o.sample = true;
                o.layout_only = true;
            }
            if (std.mem.eql(u8, args[i], "--sample-phase") and i + 1 < args.len) {
                o.sample = true;
                o.layout_only = true;
                phase_sampling.phase = std.fmt.parseInt(usize, args[i + 1], 10) catch 2;
            }
            if (std.mem.eql(u8, args[i], "--count-allocs")) o.count_allocs = true;
            if (std.mem.eql(u8, args[i], "--stats")) o.stats = true;
            if (i + 1 >= args.len) continue;
            if (std.mem.eql(u8, args[i], "--width")) o.width = try std.fmt.parseFloat(f32, args[i + 1]);
            if (std.mem.eql(u8, args[i], "--limit")) o.limit = try std.fmt.parseInt(usize, args[i + 1], 10);
            if (std.mem.eql(u8, args[i], "--rounds")) o.rounds = try std.fmt.parseInt(usize, args[i + 1], 10);
            if (std.mem.eql(u8, args[i], "--kind")) o.kind = args[i + 1];
        }
        return o;
    }
};

/// `limn mutbench <page> [--width W] [--limit N] [--rounds R] [--kind text|remove] [--sample]`:
/// times incremental restyles and relayouts of DOM mutations (no checks)
/// on N elements spread over the body (as tools/edgemutate.mjs picks
/// them): text changed and back, or removed and put back.
pub fn mutBench(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    // (Phase times: see the report.)
    lib.layout.engine.dbg_timing = true;
    const opt = try MutBenchOptions.parse(args);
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
    const rule_index = try lib.style.RuleIndex.build(gpa, page.sheets);
    defer rule_index.deinit();
    var b: MutBench = .{
        .gpa = gpa,
        .io = io,
        .sa = scratch.allocator(),
        .page = page,
        .ctx = .{ .viewport_width = opt.width, .viewport_height = 900, .text = fonts.backend(), .io = io, .rule_index = rule_index },
        .fonts = &fonts,
        .images = &images,
        .vp = .{ .width = opt.width, .height = 900, .io = io },
        .opt = opt,
    };
    defer b.deinit();
    var layout = try b.startChain();
    var targets = try viewcheck.spreadTargets(gpa, page.doc, opt.limit);
    defer targets.deinit(gpa);
    const sampler: ?*Sampler = if (opt.sample) try Sampler.init(gpa) else null;
    defer if (sampler) |sp| sp.report(gpa);
    b.sampler = sampler;
    if (phase_sampling.phase != null) {
        phase_sampling.sampler = sampler;
        lib.layout.engine.dbgPhaseHook = &phaseHook;
    }
    var cprof: AllocProfile = .{ .child = gpa, .gpa = gpa, .count_calls = std.c.getenv("LIMN_ALLOC_BYTES") == null, .active = false };
    defer if (opt.count_allocs) cprof.report();
    b.count_prof = if (opt.count_allocs) &cprof else null;
    for (0..opt.rounds) |_| for (targets.items) |e| {
        const t_before = b.t_style + b.t_layout;
        const ts_before = b.t_style;
        const ph_before = b.dbg_ph;
        try b.mutate(&layout, e);
        var d: [6]i96 = @splat(0);
        for (&d, b.dbg_ph, ph_before) |*x, y, z| x.* = y - z;
        try b.per.append(gpa, .{ b.t_style + b.t_layout - t_before, e, d, b.t_style - ts_before, 0 });
    };
    b.printSummary();
    b.printPerTarget();
}

/// mutBench's chain of states and its measurements.
const MutBench = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    sa: std.mem.Allocator,
    page: *Page,
    ctx: lib.style.Context,
    fonts: *Fonts,
    images: *Images,
    vp: lib.layout.engine.Viewport,
    opt: MutBenchOptions,
    sampler: ?*Sampler = null,
    /// --count-allocs: the relayouts' allocations.
    count_prof: ?*AllocProfile = null,
    /// The chain of styles and layouts (started over every 64 mutations).
    chain: std.ArrayList(lib.style.containers.Kept) = .empty,
    arenas: std.ArrayList(lib.ChunkArena) = .empty,
    /// Recycled layout arenas.
    arena_pool: std.ArrayList(lib.ChunkArena) = .empty,
    t_style: f64 = 0,
    t_layout: f64 = 0,
    count: usize = 0,
    /// The relayouts' phase times (ns; see PhaseSampling).
    dbg_ph: [6]i96 = @splat(0),
    /// --stats: boxes over the relayouts (total, new, laid out,
    /// positioned), and their arenas' bytes.
    box_stats: [4]usize = @splat(0),
    arena_used: usize = 0,
    arena_cap: usize = 0,
    /// Per target and round: time, element, phase times, style time.
    per: std.ArrayList(struct { f64, *lib.dom.Node, [6]i96, f64, usize }) = .empty,

    fn deinit(b: *MutBench) void {
        for (b.chain.items) |*k| k.deinit();
        b.chain.deinit(b.gpa);
        for (b.arenas.items) |*a| a.deinit();
        b.arenas.deinit(b.gpa);
        for (b.arena_pool.items) |*a| a.deinit();
        b.arena_pool.deinit(b.gpa);
        b.per.deinit(b.gpa);
    }

    /// A chain started from full styles and a full layout (returned).
    fn startChain(b: *MutBench) !lib.layout.LayoutResult {
        const g = b.gpa;
        try b.chain.append(g, try lib.style.containers.computeKept(.{ .gpa = g, .scratch = b.sa, .doc = b.page.doc, .sheets = b.page.sheets, .text = b.fonts.backend(), .images = b.images.backend() }, b.ctx));
        try b.arenas.append(g, lib.ChunkArena.init(g));
        return lib.layout.layoutDocument(b.arenas.items[0].allocator(), b.page.doc, &b.chain.items[0].styles, b.vp, b.fonts.backend(), b.images.backend());
    }

    fn restart(b: *MutBench) !lib.layout.LayoutResult {
        for (b.chain.items) |*k| k.deinit();
        b.chain.clearRetainingCapacity();
        // (Layout arenas are recycled, as an app would.)
        for (b.arenas.items) |*a| {
            a.reset();
            try b.arena_pool.append(b.gpa, a.*);
        }
        b.arenas.clearRetainingCapacity();
        return b.startChain();
    }

    /// The target's text changed and back, or (--kind remove) the target
    /// removed and put back.
    fn mutate(b: *MutBench, layout: *lib.layout.LayoutResult, e: *lib.dom.Node) !void {
        const gpa = b.gpa;
        if (b.chain.items.len > 64) layout.* = try b.restart();
        if (std.mem.eql(u8, b.opt.kind, "remove")) {
            const parent = e.parent orelse return;
            const next = e.next_sibling;
            e.remove();
            try b.step(layout, &.{.{ .removed = parent }});
            parent.insertBefore(e, next);
            try b.step(layout, &.{.{ .inserted = e }});
            b.count += 2;
            return;
        }
        var tc = e.first_child;
        while (tc) |t| : (tc = t.next_sibling) if (t.nodeType() == .text) break;
        const t = tc orelse return;
        const old = try gpa.dupe(u8, t.textData());
        defer gpa.free(old);
        const longer = try std.fmt.allocPrint(gpa, "{s} changed", .{old});
        defer gpa.free(longer);
        try b.page.doc.setText(t, longer);
        try b.step(layout, &.{.{ .text = t }});
        try b.page.doc.setText(t, old);
        try b.step(layout, &.{.{ .text = t }});
        b.count += 2;
    }

    /// The restyle and relayout after `muts`, timed.
    fn step(b: *MutBench, layout: *lib.layout.LayoutResult, muts: []const lib.style.cascade.Mutation) !void {
        const g = b.gpa;
        const sp = b.sampler;
        const prev = &b.chain.items[b.chain.items.len - 1];
        var touched: std.ArrayList(*lib.dom.Node) = .empty;
        defer touched.deinit(g);
        for (muts) |m| switch (m) {
            .inserted => |n| if (n.parent) |p| try touched.append(g, p),
            .removed => |p| try touched.append(g, p),
            .text => |t| try touched.append(g, t),
        };
        if (!b.opt.layout_only) if (sp) |x| x.unpause();
        var mark = std.Io.Clock.Timestamp.now(b.io, .awake);
        const k = try lib.style.containers.restyleMutations(.{ .gpa = g, .scratch = b.sa, .doc = b.page.doc, .sheets = b.page.sheets, .text = b.fonts.backend(), .images = b.images.backend() }, b.ctx, prev, muts);
        b.t_style += msSince(b.io, &mark);
        if (b.opt.style_only) if (sp) |x| x.pause();
        if (b.opt.layout_only and phase_sampling.phase == null) if (sp) |x| x.unpause();
        try b.chain.append(g, k);
        const old_styles = &b.chain.items[b.chain.items.len - 2].styles;
        try b.arenas.append(g, b.arena_pool.pop() orelse lib.ChunkArena.init(g));
        const la_real = b.arenas.items[b.arenas.items.len - 1].allocator();
        const la = if (b.count_prof) |cp| blk: {
            cp.child = la_real;
            cp.active = true;
            break :blk cp.allocator();
        } else la_real;
        defer if (b.count_prof) |cp| {
            cp.active = false;
        };
        const saved_ph = lib.layout.engine.dbg_phase;
        lib.layout.engine.dbg_phase = .{ 0, 0, 0, 0, 0, 0 };
        defer {
            for (&b.dbg_ph, lib.layout.engine.dbg_phase) |*x, y| x.* += y;
            lib.layout.engine.dbg_phase = saved_ph;
        }
        phase_sampling.in_relayout = true;
        defer {
            phase_sampling.in_relayout = false;
            if (phase_sampling.phase != null) if (sp) |x| x.pause();
        }
        layout.* = try lib.layout.engine.relayoutDocument(la, .{ .doc = b.page.doc, .styles = &b.chain.items[b.chain.items.len - 1].styles, .viewport = b.vp, .text = b.fonts.backend(), .images = b.images.backend() }, .{ .prev = layout, .prev_styles = old_styles, .touched = touched.items });
        b.t_layout += msSince(b.io, &mark);
        if (sp) |x| x.pause();
        if (b.opt.stats) {
            if (layout.root) |r| boxStats(r, layout.gen, &b.box_stats);
            b.arena_used += b.arenas.items[b.arenas.items.len - 1].queryUsed();
            b.arena_cap += b.arenas.items[b.arenas.items.len - 1].queryCapacity();
        }
    }

    fn printSummary(b: *const MutBench) void {
        const n: f64 = @floatFromInt(@max(b.count, 1));
        const ph = b.dbg_ph;
        std.debug.print("phases (ms per mutation): path {d:.4}, build {d:.4}, ctx {d:.4}, layout {d:.4}, positions {d:.4}, index {d:.4}\n", .{ @as(f64, @floatFromInt(ph[0])) / 1e6 / n, @as(f64, @floatFromInt(ph[1])) / 1e6 / n, @as(f64, @floatFromInt(ph[2])) / 1e6 / n, @as(f64, @floatFromInt(ph[3])) / 1e6 / n, @as(f64, @floatFromInt(ph[4])) / 1e6 / n, @as(f64, @floatFromInt(ph[5])) / 1e6 / n });
        if (b.opt.stats) {
            const acc = b.box_stats;
            std.debug.print("arena per relayout: used {d:.0} B, capacity {d:.0} B\n", .{ @as(f64, @floatFromInt(b.arena_used)) / n, @as(f64, @floatFromInt(b.arena_cap)) / n });
            std.debug.print("boxes per relayout: {d:.0} total, {d:.1} new, {d:.1} not kept, {d:.1} positioned\n", .{ @as(f64, @floatFromInt(acc[0])) / n, @as(f64, @floatFromInt(acc[1])) / n, @as(f64, @floatFromInt(acc[2])) / n, @as(f64, @floatFromInt(acc[3])) / n });
        }
        std.debug.print("{d} mutations ({s}): styles {d:.4} ms, layout {d:.4} ms, total {d:.4} ms per mutation\n", .{ b.count, b.opt.kind, b.t_style / n, b.t_layout / n, (b.t_style + b.t_layout) / n });
    }

    /// The targets that took longest.
    fn printPerTarget(b: *MutBench) void {
        const Per = @TypeOf(b.per.items[0]);
        std.mem.sort(Per, b.per.items, {}, struct {
            fn f(_: void, x: Per, y: Per) bool {
                return x[0] > y[0];
            }
        }.f);
        var tot: f64 = 0;
        for (b.per.items) |x| tot += x[0];
        std.debug.print("per target total {d:.3} ms; top:\n", .{tot});
        for (b.per.items[0..@min(15, b.per.items.len)]) |x| {
            const e = x[1].asElement().?;
            const p = if (x[1].parent) |pp| (if (pp.asElement()) |pe| pe.local_name else "#") else "-";
            std.debug.print("  {d:.4} ms <{s}> in <{s}>: style {d:.3} build {d:.3} layout {d:.3} pos {d:.3} index {d:.3}\n", .{ x[0], e.local_name, p, x[3], @as(f64, @floatFromInt(x[2][1])) / 1e6, @as(f64, @floatFromInt(x[2][3])) / 1e6, @as(f64, @floatFromInt(x[2][4])) / 1e6, @as(f64, @floatFromInt(x[2][5])) / 1e6 });
        }
    }
};
