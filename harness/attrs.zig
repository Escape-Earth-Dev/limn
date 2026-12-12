//! `limn attrs`: attribute changes, the fast update checked against a full
//! recomputation.

const std = @import("std");
const lib = @import("limn");
const fonts_mod = @import("fonts.zig");
const Fonts = fonts_mod.Fonts;
const Images = @import("images.zig").Images;
const raster = @import("raster.zig");
const Page = @import("page.zig").Page;
const Sampler = @import("sampler.zig").Sampler;
const AllocProfile = @import("sampler.zig").AllocProfile;
const viewcheck = @import("viewcheck.zig");
const msSince = @import("timing.zig").msSince;

const AttrsOptions = struct {
    width: f32 = 1366,
    limit: usize = std.math.maxInt(usize),
    /// --like-edge: elements spread over the body's descendants, colour only.
    like_edge: bool = false,
    /// --sample-raster: the sampler profiles the damage redraws.
    sample_raster: bool = false,
    sample: bool = false,
    /// --alloc: the fast path's allocations by caller (--frees: and its frees).
    alloc: bool = false,
    frees: bool = false,

    fn parse(args: []const [:0]const u8) !AttrsOptions {
        var o: AttrsOptions = .{};
        var i: usize = 3;
        while (i + 1 < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--width")) o.width = try std.fmt.parseFloat(f32, args[i + 1]);
            if (std.mem.eql(u8, args[i], "--limit")) o.limit = try std.fmt.parseInt(usize, args[i + 1], 10);
        }
        for (args[3..]) |a| {
            if (std.mem.eql(u8, a, "--like-edge")) o.like_edge = true;
            if (std.mem.eql(u8, a, "--sample-raster")) o.sample_raster = true;
            if (std.mem.eql(u8, a, "--sample")) o.sample = true;
            if (std.mem.eql(u8, a, "--alloc")) o.alloc = true;
            if (std.mem.eql(u8, a, "--frees")) o.frees = true;
        }
        if (o.sample_raster) o.sample = true;
        return o;
    }
};

/// `limn attrs <page> [--width W] [--limit N]`: for each element, sets
/// a style attribute that only recolors, one that changes layout, and
/// toggles a class used by the page's style sheets; each time the fast
/// update (incremental restyle, boxes repointed, no layout) is compared
/// with a full recomputation, pixel for pixel.
pub fn attrsTest(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    const opt = try AttrsOptions.parse(args);
    const height: f32 = 900;
    const attr_sampler: ?*Sampler = if (opt.sample) try Sampler.init(gpa) else null;
    defer if (attr_sampler) |sp| sp.report(gpa);
    var aprof: AllocProfile = .{ .child = gpa, .gpa = gpa };
    defer if (opt.alloc) aprof.report();
    aprof.active = false;
    aprof.record_frees = opt.frees;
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
    const sa = scratch.allocator();
    // The selector index, kept like an app keeps it.
    const rule_index = try lib.style.RuleIndex.build(gpa, page.sheets);
    defer rule_index.deinit();
    const ctx: lib.style.Context = .{ .viewport_width = opt.width, .viewport_height = height, .text = fonts.backend(), .io = io, .rule_index = rule_index };
    // Class names used in the page's selectors.
    var classes: std.ArrayList([]const u8) = .empty;
    errdefer classes.deinit(sa);
    for (page.author) |sh| for (sh.rules) |r| for (r.selectors) |sel| for (sel.compounds) |cp| for (cp.classes) |cl| {
        var dup = false;
        for (classes.items) |x| if (std.mem.eql(u8, x, cl)) {
            dup = true;
        };
        if (!dup) try classes.append(sa, cl);
    };
    var prev = try lib.style.containers.computeKept(.{ .gpa = gpa, .scratch = sa, .doc = page.doc, .sheets = page.sheets, .text = fonts.backend(), .images = null }, ctx);
    defer prev.deinit();
    var prev_arena = std.heap.ArenaAllocator.init(gpa);
    defer prev_arena.deinit();
    const vp: lib.layout.engine.Viewport = .{ .width = opt.width, .height = height, .io = io };
    _ = try lib.layout.layoutDocument(prev_arena.allocator(), page.doc, &prev.styles, vp, fonts.backend(), images.backend());

    var t: AttrsTest = .{
        .gpa = gpa,
        .io = io,
        .fgpa = if (opt.alloc) aprof.allocator() else gpa,
        .sa = sa,
        .page = page,
        .fonts = &fonts,
        .images = &images,
        .ctx = ctx,
        .vp = vp,
        .prev = &prev,
        .classes = classes.items,
        .sampler = attr_sampler,
        .aprof = &aprof,
        .opt = opt,
    };
    var targets: std.ArrayList(*lib.dom.Node) = .empty;
    defer targets.deinit(gpa);
    if (opt.like_edge) {
        targets = try viewcheck.spreadTargets(gpa, page.doc, opt.limit);
    } else {
        const root = page.doc.root();
        var it: ?*lib.dom.Node = root.first_child;
        while (it) |n| : (it = n.nextInTree(root)) {
            if (n.isElement() and targets.items.len < opt.limit) try targets.append(gpa, n);
        }
    }
    for (targets.items) |n| {
        if (!n.isElement()) continue;
        t.elements += 1;
        // (--like-edge: the colour only.)
        for (0..if (opt.like_edge) 1 else 3) |kind| try t.change(n, kind);
    }
    std.debug.print("{d} attribute changes; fast path applied to {d}, identical pixels {d}, mismatches {d}, with paint changes {d}, display list updated in place {d}, redrawn by damage {d}\n", .{ t.changes, t.fast_ok, t.same, t.fast_ok - t.same, t.repainted, t.partial, t.damage_renders });
    if (t.fast_ok > 0) std.debug.print("styles+layout+paint per change: full {d:.2} ms, fast {d:.2} ms (same cases)\n", .{ t.t_full / @as(f64, @floatFromInt(t.fast_ok)), t.t_fast / @as(f64, @floatFromInt(t.fast_ok)) });
    if (t.fast_ok > 0) std.debug.print("fast path parts: restyle {d:.3} ms, boxes {d:.3} ms, display list {d:.3} ms; damage redraw {d:.3} ms\n", .{ t.t_parts[0] / @as(f64, @floatFromInt(t.fast_ok)), t.t_parts[1] / @as(f64, @floatFromInt(t.fast_ok)), t.t_parts[2] / @as(f64, @floatFromInt(t.fast_ok)), t.t_damage / @as(f64, @floatFromInt(@max(t.damage_renders, 1))) });
}

/// The height of a list's canvas (--like-edge: the first viewport, as an
/// app shows it).
fn visibleHeight(l: lib.paint.DisplayList, like_edge: bool) u32 {
    return @intFromFloat(@ceil(if (like_edge) @min(l.height, 900) else l.height));
}

/// attrsTest's page, its previous state and the counts.
const AttrsTest = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The fast path's allocator (--alloc: profiled).
    fgpa: std.mem.Allocator,
    sa: std.mem.Allocator,
    page: *Page,
    fonts: *Fonts,
    images: *Images,
    ctx: lib.style.Context,
    vp: lib.layout.engine.Viewport,
    prev: *lib.style.containers.Kept,
    classes: []const []const u8,
    sampler: ?*Sampler,
    aprof: *AllocProfile,
    opt: AttrsOptions,
    changes: usize = 0,
    fast_ok: usize = 0,
    same: usize = 0,
    repainted: usize = 0,
    t_full: f64 = 0,
    t_fast: f64 = 0,
    t_parts: [3]f64 = .{ 0, 0, 0 },
    t_damage: f64 = 0,
    elements: usize = 0,
    partial: usize = 0,
    damage_renders: usize = 0,

    fn stopSampling(t: *AttrsTest) void {
        if (t.sampler) |sp| sp.pause();
        t.aprof.active = false;
    }

    /// One change of the element (each is undone after its comparison):
    /// kind 0 a colour, 1 a padding, 2 a class.
    fn change(t: *AttrsTest, n: *lib.dom.Node, kind: usize) !void {
        const gpa = t.gpa;
        const io = t.io;
        const page = t.page;
        const like_edge = t.opt.like_edge;
        const e = &n.data.element;
        t.stopSampling();
        const name: []const u8 = if (kind == 2) "class" else "style";
        const old_value = e.getAttribute(name);
        const new_value: []const u8 = switch (kind) {
            // (--like-edge: the colour only, as tools/edgebench.mjs does.)
            0 => if (like_edge) try std.fmt.allocPrint(t.sa, "{s};color:rgb(255,0,0)", .{old_value orelse ""}) else try std.fmt.allocPrint(t.sa, "{s};color:rgb(200,0,0);background-color:rgb(0,0,200)", .{old_value orelse ""}),
            1 => try std.fmt.allocPrint(t.sa, "{s};padding:7px", .{old_value orelse ""}),
            else => blk: {
                if (t.classes.len == 0) return;
                const cl = t.classes[t.elements % t.classes.len];
                break :blk try std.fmt.allocPrint(t.sa, "{s} {s}", .{ old_value orelse "", cl });
            },
        };
        try setAttr(page.doc.arena.allocator(), e, name, new_value);
        defer restoreAttr(e, name, old_value);
        t.changes += 1;
        // Full.
        var mark = std.Io.Clock.Timestamp.now(io, .awake);
        var full_arena = std.heap.ArenaAllocator.init(gpa);
        defer full_arena.deinit();
        var kf = try lib.style.containers.computeKept(.{ .gpa = gpa, .scratch = t.sa, .doc = page.doc, .sheets = page.sheets, .text = t.fonts.backend(), .images = null }, t.ctx);
        defer kf.deinit();
        const rf = try lib.layout.layoutDocument(full_arena.allocator(), page.doc, &kf.styles, t.vp, t.fonts.backend(), t.images.backend());
        const lf = try lib.paint.build(full_arena.allocator(), &rf, t.fonts.backend());
        const full_ms = msSince(io, &mark);
        // Fast (on a copy of the previous layout's boxes: lay it out again, untimed).
        var tmp_arena = std.heap.ArenaAllocator.init(t.fgpa);
        defer tmp_arena.deinit();
        var base = try lib.layout.layoutDocument(tmp_arena.allocator(), page.doc, &t.prev.styles, t.vp, t.fonts.backend(), t.images.backend());
        var base_list = try lib.paint.build(tmp_arena.allocator(), &base, t.fonts.backend());
        // The base list's pixels (redrawn where the update changes them).
        var c1 = try raster.Canvas.initIo(gpa, @intFromFloat(@ceil(base_list.width)), visibleHeight(base_list, like_edge), lib.css.values.Color.white, io);
        defer c1.deinit();
        var rr_base: raster.Renderer = .{ .gpa = gpa, .fonts = t.fonts, .images = t.images, .io = io, .retain_bounds = true };
        defer rr_base.deinit();
        try rr_base.render(&c1, base_list);
        mark = std.Io.Clock.Timestamp.now(io, .awake);
        if (!t.opt.sample_raster) if (t.sampler) |sp| sp.unpause();
        t.aprof.active = t.opt.alloc;
        var k1 = (try lib.style.containers.restyleAttribute(.{ .gpa = t.fgpa, .doc = page.doc, .sheets = page.sheets, .ctx = t.ctx }, t.prev, n, name)) orelse return t.stopSampling();
        defer k1.deinit();
        var pmark = mark;
        const t_restyle = msSince(io, &pmark);
        var boxes: std.ArrayList(*lib.layout.Box) = .empty;
        defer boxes.deinit(gpa);
        const updated = (try lib.layout.restyle.applyPaintOnlyBoxes(t.fgpa, &base, &t.prev.styles, &k1.styles, k1.changed, &boxes)) orelse return t.stopSampling();
        const t_boxes = msSince(io, &pmark);
        // The display list is updated in place where possible.
        var damage: std.ArrayList(lib.paint.Damage) = .empty;
        errdefer damage.deinit(tmp_arena.allocator());
        const l1 = if (try lib.paint.updateDamage(tmp_arena.allocator(), &base_list, &base, t.fonts.backend(), boxes.items, &damage)) blk: {
            if (updated > 0) t.partial += 1;
            break :blk base_list;
        } else try lib.paint.build(tmp_arena.allocator(), &base, t.fonts.backend());
        t.stopSampling();
        t.t_parts[0] += t_restyle;
        t.t_parts[1] += t_boxes;
        t.t_parts[2] += msSince(io, &pmark);
        const fast_ms = msSince(io, &mark);
        t.fast_ok += 1;
        if (updated > 0) t.repainted += 1;
        t.t_full += full_ms;
        t.t_fast += fast_ms;
        var cf = try raster.Canvas.initIo(gpa, @intFromFloat(@ceil(lf.width)), visibleHeight(lf, like_edge), lib.css.values.Color.white, io);
        defer cf.deinit();
        {
            var rr: raster.Renderer = .{ .gpa = gpa, .fonts = t.fonts, .images = t.images, .io = io };
            defer rr.deinit();
            try rr.render(&cf, lf);
            const same_size = c1.width == @as(u32, @intFromFloat(@ceil(l1.width))) and c1.height == visibleHeight(l1, like_edge);
            var rmark = std.Io.Clock.Timestamp.now(io, .awake);
            if (t.opt.sample_raster) if (t.sampler) |sp| sp.unpause();
            const dmg_ok = same_size and l1.id == base_list.id and try rr.renderDamage(&c1, l1, rr_base.bounds, damage.items, lib.css.values.Color.white);
            if (t.opt.sample_raster) if (t.sampler) |sp| sp.pause();
            if (dmg_ok) {
                t.damage_renders += 1;
                t.t_damage += msSince(io, &rmark);
            } else {
                c1.deinit();
                c1 = try raster.Canvas.initIo(gpa, @intFromFloat(@ceil(l1.width)), visibleHeight(l1, like_edge), lib.css.values.Color.white, io);
                try rr.render(&c1, l1);
            }
        }
        if (c1.width == cf.width and c1.height == cf.height and std.mem.eql(u8, c1.pixels, cf.pixels)) {
            t.same += 1;
        } else {
            std.debug.print("MISMATCH <{s}> change {d}\n", .{ e.local_name, kind });
            const fresh = try lib.paint.build(tmp_arena.allocator(), &base, t.fonts.backend());
            std.debug.print("  commands: updated {d}, fresh {d}\n", .{ l1.commands.len, fresh.commands.len });
            for (l1.commands, fresh.commands, 0..) |x, y, ci| {
                if (!lib.paint.sameCommand(x, y)) {
                    std.debug.print("  first difference at {d}: {s} vs {s}\n", .{ ci, @tagName(x), @tagName(y) });
                    break;
                }
            }
        }
    }
};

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

/// Undoes setAttr(e, name, ...): the attribute is there, so this only
/// assigns or removes (nothing to allocate).
fn restoreAttr(e: *lib.dom.Element, name: []const u8, old: ?[]const u8) void {
    for (e.attributes.items, 0..) |*at, k| {
        if (at.namespace == .none and std.mem.eql(u8, at.name, name)) {
            if (old) |v| at.value = v else _ = e.attributes.orderedRemove(k);
            return;
        }
    }
}
