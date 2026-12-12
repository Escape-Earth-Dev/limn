//! `limn interbench <page.html> <plan.json> [--passes N] [--raster]`: replays
//! a plan of tools/edgeinteract.mjs (the same inputs Edge got) through a
//! lib.View and times each action: View.input() for its inputs and the
//! View.frame() after them (styles, layout, display list; no rasterizing).
//! Prints JSON like edgeinteract's: per action the best of N passes, their
//! median and best, and the stages of an action (ms, the least of the
//! passes' means): `input` (hit testing, event dispatch, default actions and
//! the application's DOM calls; with the updates input handling needs),
//! `frame` (View.frame()), and within both `style`, `layout` and `paint`
//! (the display list). --raster also redraws what each frame damaged into a
//! viewport canvas (`raster`; not part of the action's time).
//!
//! Plans with `frames` (tools/appgrid-plans.mjs) are what an application
//! does to the document, one list of operations per frame:
//!   ["text", id, text]            the element's text
//!   ["class", id, classes]        its class attribute
//!   ["attr", id, name, value]     an attribute (null: removed)
//!   ["bind", key, value]          View.setBinding (text, number or boolean)
//!   ["clone", id, parent id, new id]  a copy of an element, inserted first
//!   ["remove", id]
//! (`setup`: frames applied before the timed ones.)

const std = @import("std");
const lib = @import("limn");
const fonts_mod = @import("fonts.zig");
const Images = @import("images.zig").Images;
const Page = @import("page.zig").Page;
const raster = @import("raster.zig");
const In = lib.interact.input;
const Sampler = @import("sampler.zig").Sampler;
const listverify = @import("listverify.zig");

const stage_names = [_][]const u8{ "input", "frame", "style", "layout", "paint", "raster" };

const Options = struct {
    passes: usize = 5,
    sample: bool = false,
    with_raster: bool = false,
    verify: bool = false,
    why: bool = false,
};

/// The command line's options. --chain, --why and --no-reuse set the
/// library's debug knobs.
fn parseOptions(args: []const [:0]const u8) !Options {
    var o: Options = .{};
    var i: usize = 4;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--sample")) o.sample = true;
        if (std.mem.eql(u8, args[i], "--raster")) o.with_raster = true;
        if (i + 1 < args.len and std.mem.eql(u8, args[i], "--passes")) o.passes = try std.fmt.parseInt(usize, args[i + 1], 10);
    }
    for (args, 0..) |x, ai| if (std.mem.eql(u8, x, "--chain") and ai + 1 < args.len) {
        lib.view.max_chain = try std.fmt.parseInt(usize, args[ai + 1], 10);
    };
    // (--verify: each frame's list against one built from scratch.)
    for (args) |x| if (std.mem.eql(u8, x, "--verify")) {
        o.verify = true;
    };
    for (args) |x| if (std.mem.eql(u8, x, "--why")) {
        lib.view.debug_why = true;
        lib.layout.restyle.debug_why = true;
        lib.paint.debug_why = true;
        o.why = true;
    };
    // (--no-reuse: lists built anew are painted in full, for comparing.)
    for (args) |x| if (std.mem.eql(u8, x, "--no-reuse")) {
        lib.paint.reuse_enabled = false;
    };
    return o;
}

/// The page, the plan and what the passes measured.
const Bench = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The plan's arena.
    a: std.mem.Allocator,
    po: std.json.ObjectMap,
    scenario: []const u8,
    html: []const u8,
    width: f32,
    height: f32,
    fonts: *fonts_mod.Fonts,
    images: *Images,
    page: *Page,
    ua: *lib.style.Stylesheet,
    sampler: ?*Sampler,
    opt: Options,
    /// Per action: the best of the passes (ms).
    best: std.ArrayList(f64) = .empty,
    stage_best: [stage_names.len]f64 = @splat(std.math.inf(f64)),
    counts: lib.view.Stats = .{},
    full_frames: usize = 0,
    damage_px: f64 = 0,
    /// --verify: the frames whose list differed from one built from scratch.
    verify_bad: *usize,
};

pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    if (args.len < 4) return error.Usage;
    const opt = try parseOptions(args);
    var verify_bad: usize = 0;
    defer if (opt.verify) std.debug.print("verify: {d} differences\n", .{verify_bad});
    defer if (opt.why) {
        const rs = lib.paint.reuse_stats;
        std.debug.print("lists built copying from the one before: {d}, commands {d}, copied {d} ({d} parts; moved {d}, not movable {d})\n", .{ rs.builds, rs.cmds, rs.copied_cmds, rs.spans, rs.moved, rs.not_moved });
    };
    const sampler: ?*Sampler = if (opt.sample) try Sampler.init(gpa) else null;
    defer if (sampler) |sp| sp.report(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const plan_text = try std.Io.Dir.cwd().readFileAlloc(io, args[3], gpa, .limited(64 << 20));
    defer gpa.free(plan_text);
    const plan = try std.json.parseFromSliceLeaky(std.json.Value, a, plan_text, .{});
    const po = plan.object;
    const scenario = po.get("scenario").?.string;
    if (po.get("skip") != null) {
        std.debug.print("{{\"scenario\": \"{s}\", \"skip\": true}}\n", .{scenario});
        return;
    }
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

    var b: Bench = .{
        .gpa = gpa,
        .io = io,
        .a = a,
        .po = po,
        .scenario = scenario,
        .html = html,
        .width = @floatFromInt(po.get("width").?.integer),
        .height = @floatFromInt(po.get("height").?.integer),
        .fonts = &fonts,
        .images = &images,
        .page = page,
        .ua = &ua,
        .sampler = sampler,
        .opt = opt,
        .verify_bad = &verify_bad,
    };
    defer b.best.deinit(gpa);
    for (0..opt.passes) |_| try runPass(&b);
    try writeResult(&b);
}

/// The view's memory after a pass (--sample).
fn printViewMemory(view: *lib.View) void {
    const s = view.stats;
    std.debug.print("stats: full styles {d}, restyles {d}, paint-only {d}, relayouts {d}, full layouts {d}, list builds {d}, list updates {d}\n", .{ s.full_styles, s.restyles, s.paint_only, s.relayouts, s.full_layouts, s.list_builds, s.list_updates });
    const cb = view.chainBytes();
    std.debug.print("chain memory: {d} KB over a base of {d} KB (chain {d}, layouts {d})\n", .{ cb.chain / 1024, cb.base / 1024, view.kept_chain.items.len, view.layout_arenas.items.len });
    var sk: usize = 0;
    var uk: usize = 0;
    for (view.kept_chain.items[@min(1, view.kept_chain.items.len)..]) |k| {
        sk += k.styles.arena.queryCapacity();
        uk += k.styles.arena.queryUsed();
    }
    var sl: usize = 0;
    var ul: usize = 0;
    for (view.layout_arenas.items[@min(1, view.layout_arenas.items.len)..]) |*la| {
        sl += la.queryCapacity();
        ul += la.queryUsed();
    }
    std.debug.print("  of which styles {d} KB ({d} KB used), layouts {d} KB ({d} KB used)\n", .{ sk / 1024, uk / 1024, sl / 1024, ul / 1024 });
    var lc: usize = 0;
    for (view.list_chain.items) |*la| lc += la.queryCapacity();
    std.debug.print("  display lists: {d} KB, and {d} KB in the {d} arenas of those copied from\n", .{ view.list_arena.queryCapacity() / 1024, lc / 1024, view.list_chain.items.len });
}

/// One pass over the plan with a new view.
fn runPass(b: *Bench) !void {
    const gpa = b.gpa;
    const io = b.io;
    const view = try lib.View.initHtml(gpa, b.html, .{ .width = b.width, .height = b.height, .text = b.fonts.backend(), .images = b.images.backend(), .loader = b.page.loader(), .io = io, .ua = b.ua });
    defer {
        if (b.opt.sample) printViewMemory(view);
        view.deinit();
    }
    const f0 = try view.frame();
    // --raster: the viewport's canvas, kept up to date by redrawing each
    // frame's damage.
    var canvas: ?raster.Canvas = null;
    defer if (canvas) |*cv| cv.deinit();
    var renderer: raster.Renderer = .{ .gpa = gpa, .fonts = b.fonts, .images = b.images, .io = io };
    defer renderer.deinit();
    if (b.opt.with_raster) {
        const w: u32 = @intFromFloat(@ceil(f0.list.width));
        const h: u32 = @intFromFloat(@min(b.height, @ceil(f0.list.height)));
        canvas = try raster.Canvas.initIo(gpa, w, h, lib.css.values.Color.white, io);
        try renderer.render(&canvas.?, f0.list.*);
    }
    var ids: std.StringHashMapUnmanaged(*lib.dom.Node) = .empty;
    defer ids.deinit(gpa);
    if (b.po.get("frames")) |fv| if (fv == .array) try indexIds(gpa, view, &ids);
    var p: Pass = .{
        .b = b,
        .view = view,
        .ids = &ids,
        .tm = .{ .io = io, .view = view, .mark = std.Io.Clock.Timestamp.now(io, .awake), .sp = b.sampler, .renderer = &renderer, .canvas = if (canvas) |*cv| cv else null },
    };
    try p.setup();
    if (canvas) |*cv| try renderer.render(cv, view.displayList().?.*);
    view.clearEvents();
    const stats_before = view.stats;
    try p.actions();
    if (p.k > 0) {
        const n: f64 = @floatFromInt(p.k);
        for (&b.stage_best, p.tm.acc) |*sb, x| sb.* = @min(sb.*, x / n);
        const s = view.stats;
        b.counts = .{
            .full_styles = s.full_styles - stats_before.full_styles,
            .restyles = s.restyles - stats_before.restyles,
            .paint_only = s.paint_only - stats_before.paint_only,
            .relayouts = s.relayouts - stats_before.relayouts,
            .full_layouts = s.full_layouts - stats_before.full_layouts,
            .list_builds = s.list_builds - stats_before.list_builds,
            .list_updates = s.list_updates - stats_before.list_updates,
        };
        b.full_frames = p.tm.full_frames;
        b.damage_px = p.tm.damage_px / n;
    }
}

/// The elements with an id, for plans with `frames` of operations.
fn indexIds(gpa: std.mem.Allocator, view: *lib.View, ids: *std.StringHashMapUnmanaged(*lib.dom.Node)) !void {
    const root = view.doc.root();
    var it: ?*lib.dom.Node = root.first_child;
    while (it) |n| : (it = n.nextInTree(root)) {
        const e = n.asElement() orelse continue;
        if (e.getAttribute("id")) |id| {
            const g = try ids.getOrPut(gpa, id);
            if (!g.found_existing) g.value_ptr.* = n;
        }
    }
}

/// A pass's timed actions.
const Pass = struct {
    b: *Bench,
    view: *lib.View,
    ids: *std.StringHashMapUnmanaged(*lib.dom.Node),
    tm: Timer,
    t: f64 = 1,
    /// Actions done.
    k: usize = 0,

    /// The setup (untimed).
    fn setup(p: *Pass) !void {
        const view = p.view;
        if (std.mem.eql(u8, p.b.scenario, "type")) {
            const f = p.b.po.get("field").?.array.items;
            const ptr: In.Pointer = .{ .x = num(f[0]), .y = num(f[1]), .click_count = 1, .time = p.t };
            try view.input(.{ .pointer_down = ptr });
            try view.input(.{ .pointer_up = ptr });
            _ = try view.frame();
        }
        if (std.mem.eql(u8, p.b.scenario, "hover")) {
            try view.input(.{ .pointer_move = .{ .x = 1, .y = 1, .time = p.t } });
            _ = try view.frame();
        }
        if (p.b.po.get("setup")) |su| for (su.array.items) |fr| {
            try applyOps(view, p.b.gpa, p.b.a, p.ids, fr.array.items);
            _ = try view.frame();
        };
    }

    /// The action's inputs are in: its frame, timed, and (--verify, when
    /// `verify`) the list checked.
    fn done(p: *Pass, verify: bool) !void {
        const b = p.b;
        const ms = try p.tm.frame();
        if (p.k >= b.best.items.len) try b.best.append(b.gpa, ms) else b.best.items[p.k] = @min(b.best.items[p.k], ms);
        if (verify and b.opt.verify) b.verify_bad.* += try listverify.check(b.gpa, b.io, p.view, b.fonts, b.images, p.k);
        p.view.clearEvents();
        p.k += 1;
    }

    fn actions(p: *Pass) !void {
        const view = p.view;
        const po = p.b.po;
        const scenario = p.b.scenario;
        // (`frames`: a count of animation frames, or the frames' operations.)
        const op_frames: ?[]const std.json.Value = if (po.get("frames")) |f| (if (f == .array) f.array.items else null) else null;
        const anim_frames: ?i64 = if (po.get("frames")) |f| (if (f == .integer) f.integer else null) else null;
        if (op_frames) |frames| {
            for (frames) |fr| {
                p.t += 0.05;
                p.tm.start();
                try applyOps(view, p.b.gpa, p.b.a, p.ids, fr.array.items);
                view.setTime(p.t);
                try p.done(true);
            }
        } else if (po.get("points")) |pts| {
            const dy: f32 = if (po.get("dy")) |d| num(d) else 0;
            for (pts.array.items) |pt| {
                p.t += 0.05;
                const x = num(pt.array.items[0]);
                const y = num(pt.array.items[1]);
                p.tm.start();
                if (std.mem.eql(u8, scenario, "hover")) try view.input(.{ .pointer_move = .{ .x = x, .y = y, .time = p.t } });
                if (std.mem.eql(u8, scenario, "click") or std.mem.eql(u8, scenario, "overlay")) {
                    try view.input(.{ .pointer_move = .{ .x = x, .y = y, .time = p.t } });
                    const ptr: In.Pointer = .{ .x = x, .y = y, .click_count = 1, .time = p.t };
                    try view.input(.{ .pointer_down = ptr });
                    try view.input(.{ .pointer_up = ptr });
                }
                if (std.mem.eql(u8, scenario, "scroll")) try view.input(.{ .wheel = .{ .x = x, .y = y, .dy = dy } });
                view.setTime(p.t);
                try p.done(true);
                if (po.get("escape") != null) {
                    p.t += 0.05;
                    p.tm.start();
                    try view.input(.{ .key_down = .{ .key = "Escape", .code = "Escape" } });
                    try view.input(.{ .key_up = .{ .key = "Escape", .code = "Escape" } });
                    view.setTime(p.t);
                    try p.done(false);
                }
            }
        } else if (po.get("text")) |txt| {
            var it = std.unicode.Utf8View.initUnchecked(txt.string).iterator();
            while (it.nextCodepointSlice()) |ch| {
                p.t += 0.05;
                p.tm.start();
                try view.input(.{ .key_down = .{ .key = ch, .code = "" } });
                try view.input(.{ .text = ch });
                try view.input(.{ .key_up = .{ .key = ch, .code = "" } });
                view.setTime(p.t);
                try p.done(true);
            }
        } else if (anim_frames) |nf| {
            // Animation frames, 60 per second.
            for (0..@intCast(nf)) |_| {
                p.t += 1.0 / 60.0;
                p.tm.start();
                view.setTime(p.t);
                try p.done(true);
            }
        } else if (po.get("keys")) |nk| {
            for (0..@intCast(nk.integer)) |_| {
                p.t += 0.05;
                p.tm.start();
                try view.input(.{ .key_down = .{ .key = "Tab", .code = "Tab" } });
                try view.input(.{ .key_up = .{ .key = "Tab", .code = "Tab" } });
                view.setTime(p.t);
                try p.done(true);
            }
        }
    }
};

const Timer = struct {
    io: std.Io,
    view: *lib.View,
    mark: std.Io.Clock.Timestamp,
    sp: ?*Sampler = null,
    /// This pass's stage totals (ms).
    acc: [stage_names.len]f64 = @splat(0),
    st0: lib.view.Stats = .{},
    renderer: *raster.Renderer,
    canvas: ?*raster.Canvas = null,
    full_frames: usize = 0,
    damage_px: f64 = 0,

    fn start(s: *Timer) void {
        s.st0 = s.view.stats;
        s.mark = std.Io.Clock.Timestamp.now(s.io, .awake);
        if (s.sp) |x| x.unpause();
    }

    fn lap(s: *Timer) f64 {
        const now = std.Io.Clock.Timestamp.now(s.io, .awake);
        const d = @as(f64, @floatFromInt(s.mark.durationTo(now).raw.nanoseconds)) / 1e6;
        s.mark = now;
        return d;
    }

    /// The inputs are in: the frame, then the action's time.
    fn frame(s: *Timer) !f64 {
        const in_ms = s.lap();
        const f = try s.view.frame();
        const frame_ms = s.lap();
        if (s.sp) |x| x.pause();
        const st = s.view.stats;
        s.acc[0] += in_ms;
        s.acc[1] += frame_ms;
        s.acc[2] += @as(f64, @floatFromInt(st.style_ns - s.st0.style_ns)) / 1e6;
        s.acc[3] += @as(f64, @floatFromInt(st.layout_ns - s.st0.layout_ns)) / 1e6;
        s.acc[4] += @as(f64, @floatFromInt(st.paint_ns - s.st0.paint_ns)) / 1e6;
        if (f.full) s.full_frames += 1;
        if (s.canvas) |cv| {
            _ = s.lap();
            if (f.full) {
                try s.renderer.render(cv, f.list.*);
                s.damage_px += @floatFromInt(@as(u64, cv.width) * cv.height);
            } else {
                var rects_buf: [64]raster.IRect = undefined;
                for (joinDamage(f.damage, cv, &rects_buf)) |r| {
                    try s.renderer.renderRect(cv, f.list.*, r, f.list.background);
                    s.damage_px += @floatFromInt(area(r));
                }
            }
            s.acc[5] += s.lap();
        }
        return in_ms + frame_ms;
    }
};

fn area(r: raster.IRect) i64 {
    return @as(i64, r.x1 - r.x0) * (r.y1 - r.y0);
}

/// The damage rectangles on the canvas, those that overlap or nearly touch
/// joined (a renderer sets up for each area it redraws): a frame of many
/// small changes isn't redrawn rectangle by rectangle.
fn joinDamage(damage: []const lib.view.Rect, cv: *const raster.Canvas, rects: *[64]raster.IRect) []const raster.IRect {
    var n: usize = 0;
    const cw: i32 = @intCast(cv.width);
    const ch: i32 = @intCast(cv.height);
    for (damage) |d| {
        var r: raster.IRect = .{ .x0 = @max(0, @as(i32, @intFromFloat(@floor(d.x)))), .y0 = @max(0, @as(i32, @intFromFloat(@floor(d.y)))), .x1 = @min(cw, @as(i32, @intFromFloat(@ceil(d.x + d.w)))), .y1 = @min(ch, @as(i32, @intFromFloat(@ceil(d.y + d.h)))) };
        if (r.x1 <= r.x0 or r.y1 <= r.y0) continue;
        // Joined with every rectangle it comes close to
        // (the union little larger than the two).
        var j: usize = 0;
        while (j < n) {
            const o = rects[j];
            const u: raster.IRect = .{ .x0 = @min(r.x0, o.x0), .y0 = @min(r.y0, o.y0), .x1 = @max(r.x1, o.x1), .y1 = @max(r.y1, o.y1) };
            if (area(u) <= area(r) + area(o) + 16384 or n == rects.len) {
                r = u;
                rects[j] = rects[n - 1];
                n -= 1;
                j = 0;
            } else j += 1;
        }
        rects[n] = r;
        n += 1;
    }
    return rects[0..n];
}

fn writeResult(b: *const Bench) !void {
    const sorted = try b.a.dupe(f64, b.best.items);
    std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
    var out_buf: [16 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(b.io, &out_buf);
    const w = &stdout.interface;
    try w.print("{{\"scenario\": \"{s}\", \"n\": {d}, \"median\": {d:.5}, \"best\": {d:.5}, \"stages\": {{", .{ b.scenario, sorted.len, if (sorted.len > 0) sorted[sorted.len / 2] else 0, if (sorted.len > 0) sorted[0] else 0 });
    for (stage_names, b.stage_best, 0..) |name, ms, si| {
        if (si == 5 and !b.opt.with_raster) continue;
        if (si > 0) try w.writeAll(", ");
        try w.print("\"{s}\": {d:.5}", .{ name, if (std.math.isInf(ms)) 0 else ms });
    }
    const c = b.counts;
    try w.print("}}, \"counts\": {{\"full_styles\": {d}, \"restyles\": {d}, \"paint_only\": {d}, \"relayouts\": {d}, \"full_layouts\": {d}, \"list_builds\": {d}, \"list_updates\": {d}, \"full_frames\": {d}, \"damage_px\": {d:.0}}}, \"actions\": [", .{ c.full_styles, c.restyles, c.paint_only, c.relayouts, c.full_layouts, c.list_builds, c.list_updates, b.full_frames, b.damage_px });
    for (b.best.items, 0..) |ms, k| {
        if (k > 0) try w.writeAll(", ");
        try w.print("{d:.5}", .{ms});
    }
    try w.writeAll("]}\n");
    try w.flush();
}

/// What an application does to the document in one frame (see the top).
fn applyOps(view: *lib.View, gpa: std.mem.Allocator, a: std.mem.Allocator, ids: *std.StringHashMapUnmanaged(*lib.dom.Node), ops: []const std.json.Value) !void {
    for (ops) |opv| {
        const op = opv.array.items;
        const kind = op[0].string;
        if (std.mem.eql(u8, kind, "bind")) {
            const value: lib.bind.Value = switch (op[2]) {
                .string => |s| .{ .text = s },
                .bool => |b| .{ .boolean = b },
                .integer => |x| .{ .number = @floatFromInt(x) },
                .float => |x| .{ .number = x },
                else => return error.BadPlan,
            };
            _ = try view.setBinding(op[1].string, value);
            continue;
        }
        const el = ids.get(op[1].string) orelse return error.NoSuchId;
        if (std.mem.eql(u8, kind, "text")) {
            try view.setTextContent(el, op[2].string);
        } else if (std.mem.eql(u8, kind, "class")) {
            try view.setAttribute(el, "class", op[2].string);
        } else if (std.mem.eql(u8, kind, "attr")) {
            switch (op[3]) {
                .string => |s| try view.setAttribute(el, op[2].string, s),
                else => try view.removeAttribute(el, op[2].string),
            }
        } else if (std.mem.eql(u8, kind, "clone")) {
            const parent = ids.get(op[2].string) orelse return error.NoSuchId;
            const copy = try view.doc.cloneNode(el, true);
            // (The copy isn't in the document yet: its id is set directly.)
            try copy.asElement().?.setAttribute(view.doc, "id", op[3].string);
            try view.insertBefore(parent, copy, parent.first_child);
            try ids.put(gpa, try a.dupe(u8, op[3].string), copy);
        } else if (std.mem.eql(u8, kind, "remove")) {
            try view.remove(el);
            _ = ids.remove(op[1].string);
        } else return error.BadPlan;
    }
}

fn num(v: std.json.Value) f32 {
    return switch (v) {
        .integer => |x| @floatFromInt(x),
        .float => |x| @floatCast(x),
        else => 0,
    };
}
