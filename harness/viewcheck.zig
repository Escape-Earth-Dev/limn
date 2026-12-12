//! `limn viewcheck <page> [--width W] [--limit N] [--no-pixels]`: drives a
//! lib.View through state changes, attribute changes, text changes and
//! insertions/removals on N elements spread over the page. After every frame
//! the view's display list must equal one built from scratch, and the
//! canvas updated by redrawing only the frame's damage rectangles must equal
//! a full render of it. Prints mismatches and the time per kind of change.

const std = @import("std");
const lib = @import("limn");
const fonts_mod = @import("fonts.zig");
const Images = @import("images.zig").Images;
const raster = @import("raster.zig");
const Page = @import("page.zig").Page;

const Options = struct {
    width: f32 = 1366,
    limit: usize = 40,
    pixels: bool = true,
    all_classes: bool = false,
};

fn parseOptions(args: []const [:0]const u8) !Options {
    var o: Options = .{};
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--no-pixels")) o.pixels = false;
        if (std.mem.eql(u8, args[i], "--all-classes")) o.all_classes = true;
        if (i + 1 >= args.len) continue;
        if (std.mem.eql(u8, args[i], "--width")) o.width = try std.fmt.parseFloat(f32, args[i + 1]);
        if (std.mem.eql(u8, args[i], "--limit")) o.limit = try std.fmt.parseInt(usize, args[i + 1], 10);
    }
    return o;
}

pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    const opt = try parseOptions(args);
    const height: f32 = 900;
    const html = try std.Io.Dir.cwd().readFileAlloc(io, args[2], gpa, .limited(64 << 20));
    defer gpa.free(html);
    var fonts = try fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    var ua = try lib.style.Stylesheet.userAgent(gpa);
    defer ua.deinit();
    // (Page: the style sheet loader reading files next to the page.)
    const page = try Page.init(gpa, io, &ua, args[2], html);
    defer page.deinit();
    var images = Images.init(gpa, io, page.base_dir);
    defer images.deinit();
    images.preload(page.doc, io);
    const view = try lib.View.initHtml(gpa, html, .{ .width = opt.width, .height = height, .text = fonts.backend(), .images = images.backend(), .loader = page.loader(), .io = io, .ua = &ua });
    defer view.deinit();

    var c: Checker = .{ .gpa = gpa, .io = io, .view = view, .fonts = &fonts, .images = &images, .pixels = opt.pixels };
    defer c.deinit();
    try c.step("first", null);

    var targets = try spreadTargets(gpa, view.doc, opt.limit);
    defer targets.deinit(gpa);
    // Class names the page's selectors use.
    // (Copied: the view reloads its sheets when a <style> changes.)
    var names = std.heap.ArenaAllocator.init(gpa);
    defer names.deinit();
    var classes: std.ArrayList([]const u8) = .empty;
    defer classes.deinit(gpa);
    for (view.author) |sh| for (sh.rules) |r| for (r.selectors) |sel| for (sel.compounds) |cp| for (cp.classes) |cl| {
        for (classes.items) |x| {
            if (std.mem.eql(u8, x, cl)) break;
        } else try classes.append(gpa, try names.allocator().dupe(u8, cl));
    };

    for (targets.items, 0..) |e, ti| {
        try checkStateAndStyle(&c, e);
        if (classes.items.len > 0) try checkClasses(&c, e, classes.items, ti, opt.all_classes);
        try checkHiddenAndDisabled(&c, e);
        try checkText(&c, e);
        // Removed and put back.
        if (e.parent) |p| {
            const next = e.next_sibling;
            try view.remove(e);
            try c.step("remove", e);
            try view.insertBefore(p, e, next);
            try c.step("insert", e);
        }
    }
    try checkScrolling(&c);
    c.report();
}

/// Up to `limit` elements spread over the body.
pub fn spreadTargets(gpa: std.mem.Allocator, doc: *lib.Document, limit: usize) !std.ArrayList(*lib.dom.Node) {
    var targets: std.ArrayList(*lib.dom.Node) = .empty;
    errdefer targets.deinit(gpa);
    var all: std.ArrayList(*lib.dom.Node) = .empty;
    defer all.deinit(gpa);
    const body = doc.body() orelse return error.NoBody;
    var it: ?*lib.dom.Node = body.first_child;
    while (it) |n| : (it = n.nextInTree(body)) if (n.isElement()) try all.append(gpa, n);
    const step = @max(1, all.items.len / @min(limit, @max(all.items.len, 1)));
    var k: usize = 0;
    while (k < all.items.len and targets.items.len < limit) : (k += step) try targets.append(gpa, all.items[k]);
    return targets;
}

/// Hover and focus, then the style attribute.
fn checkStateAndStyle(c: *Checker, e: *lib.dom.Node) !void {
    const view = c.view;
    const gpa = c.gpa;
    view.setState(.{ .hover = e });
    try c.step("hover", e);
    view.setState(.{ .hover = e, .active = e, .focus = e, .focus_visible = true });
    try c.step("active+focus", e);
    view.setState(.{});
    try c.step("state off", e);
    var buf: [256]u8 = undefined;
    const el = e.asElement().?;
    const old_style = if (el.getAttribute("style")) |s| try gpa.dupe(u8, s) else null;
    defer if (old_style) |s| gpa.free(s);
    try view.setAttribute(e, "style", try std.fmt.bufPrint(&buf, "{s};color:rgb(200,0,0)", .{old_style orelse ""}));
    try c.step("style color", e);
    try view.setAttribute(e, "style", try std.fmt.bufPrint(&buf, "{s};padding:3px", .{old_style orelse ""}));
    try c.step("style padding", e);
    if (old_style) |s| try view.setAttribute(e, "style", s) else try view.removeAttribute(e, "style");
    try c.step("style back", e);
}

/// One of the page's classes (--all-classes: each of them in turn): added,
/// or taken away from an element that has it.
fn checkClasses(c: *Checker, e: *lib.dom.Node, classes: []const []const u8, ti: usize, all_classes: bool) !void {
    const view = c.view;
    const gpa = c.gpa;
    const old_class = if (e.asElement().?.getAttribute("class")) |s| try gpa.dupe(u8, s) else null;
    defer if (old_class) |s| gpa.free(s);
    var buf: [256]u8 = undefined;
    for (0..if (all_classes) classes.len else 1) |ci| {
        const cl = classes[(ti + ci) % classes.len];
        var w: std.Io.Writer = .fixed(&buf);
        var had = false;
        var toks = std.mem.tokenizeAny(u8, old_class orelse "", " \t\n\r\x0C");
        tokens: while (toks.next()) |tok| {
            if (std.mem.eql(u8, tok, cl)) {
                had = true;
                continue :tokens;
            }
            w.print("{s} ", .{tok}) catch break;
        }
        // (A class list longer than the buffer is cut short.)
        if (!had and cl.len <= w.unusedCapacityLen()) try w.writeAll(cl);
        if (!had and !all_classes) {
            // (As it always was: the class after the others.)
            try view.setAttribute(e, "class", try std.fmt.bufPrint(&buf, "{s} {s}", .{ old_class orelse "", cl }));
        } else try view.setAttribute(e, "class", w.buffered());
        try c.step(if (had) "class off" else "class", e);
        if (old_class) |s| try view.setAttribute(e, "class", s) else try view.removeAttribute(e, "class");
        try c.step("class back", e);
    }
}

/// Hidden and shown again; disabled and enabled again (controls, and the
/// fieldsets, forms and labels around them).
fn checkHiddenAndDisabled(c: *Checker, e: *lib.dom.Node) !void {
    const view = c.view;
    const el = e.asElement().?;
    if (!el.hasAttribute("hidden")) {
        try view.setAttribute(e, "hidden", "");
        try c.step("hidden", e);
        try view.removeAttribute(e, "hidden");
        try c.step("hidden back", e);
    }
    if (e.isHtml(.input) or e.isHtml(.button) or e.isHtml(.select) or e.isHtml(.textarea) or e.isHtml(.fieldset) or e.isHtml(.option) or e.isHtml(.optgroup)) {
        const was = el.hasAttribute("disabled");
        if (was) try view.removeAttribute(e, "disabled") else try view.setAttribute(e, "disabled", "");
        try c.step("disabled", e);
        if (was) try view.setAttribute(e, "disabled", "") else try view.removeAttribute(e, "disabled");
        try c.step("disabled back", e);
    }
}

/// The element's first text child changed, and put back.
fn checkText(c: *Checker, e: *lib.dom.Node) !void {
    const view = c.view;
    var tc = e.first_child;
    while (tc) |t| : (tc = t.next_sibling) if (t.data == .text) break;
    const t = tc orelse return;
    var buf: [256]u8 = undefined;
    const old = try c.gpa.dupe(u8, t.textData());
    defer c.gpa.free(old);
    try view.setText(t, try std.fmt.bufPrint(&buf, "{s} changed", .{old[0..@min(old.len, 200)]}));
    try c.step("text", e);
    try view.setText(t, old);
    try c.step("text back", e);
    // The same characters in another order (ASCII): often as wide
    // as before, when the layout comes out the same around it and
    // the list is updated in place.
    const ascii = for (old) |ch| {
        if (ch >= 0x80) break false;
    } else true;
    if (ascii and old.len > 1 and old.len <= buf.len) {
        for (old, 0..) |ch, k| buf[old.len - 1 - k] = ch;
        try view.setText(t, buf[0..old.len]);
        try c.step("text reversed", e);
        try view.setText(t, old);
        try c.step("text rev. back", e);
    }
}

/// Scrolling: the viewport and the page's scroll containers.
fn checkScrolling(c: *Checker) !void {
    const view = c.view;
    try view.scrollTo(null, 0, 123);
    try c.step("scroll viewport", null);
    var scrollers: usize = 0;
    if (view.layoutResult()) |res| {
        var bit = res.boxes.iterator();
        var list: std.ArrayList(*lib.dom.Node) = .empty;
        defer list.deinit(c.gpa);
        while (bit.next()) |e| if (lib.paint.geometry.isScrollContainer(e.value_ptr.*)) try list.append(c.gpa, e.key_ptr.*);
        for (list.items) |n| {
            if (scrollers >= 6) break;
            const max = view.maxScroll(n);
            if (max[0] == 0 and max[1] == 0) continue;
            scrollers += 1;
            try view.scrollTo(n, max[0] / 2, max[1] / 3);
            try c.step("scroll box", n);
            try view.scrollTo(n, 0, 0);
            try c.step("scroll box back", n);
        }
    }
    try view.scrollTo(null, 0, 0);
    try c.step("scroll back", null);
}

pub const Checker = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    view: *lib.View,
    fonts: *fonts_mod.Fonts,
    images: *Images,
    pixels: bool,
    canvas: ?raster.Canvas = null,
    steps: usize = 0,
    list_mismatches: usize = 0,
    hit_mismatches: usize = 0,
    pixel_mismatches: usize = 0,
    full_frames: usize = 0,
    by_kind: std.array_hash_map.String(struct { n: usize, ms: f64, full: usize }) = .empty,

    pub fn deinit(c: *Checker) void {
        if (c.canvas) |*cv| cv.deinit();
        c.by_kind.deinit(c.gpa);
    }

    pub fn step(c: *Checker, what: []const u8, el: ?*lib.dom.Node) !void {
        var mark = std.Io.Clock.Timestamp.now(c.io, .awake);
        const f = try c.view.frame();
        const ms = msSince(c.io, &mark);
        c.steps += 1;
        const g = try c.by_kind.getOrPut(c.gpa, what);
        if (!g.found_existing) g.value_ptr.* = .{ .n = 0, .ms = 0, .full = 0 };
        g.value_ptr.n += 1;
        g.value_ptr.ms += ms;
        if (f.full) {
            g.value_ptr.full += 1;
            c.full_frames += 1;
        }
        // The list against one built from scratch.
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var scratch = std.heap.ArenaAllocator.init(c.gpa);
        defer scratch.deinit();
        const v = c.view;
        // (The view's context: its state, time and timeline.)
        const ctx = v.ctx();
        var k = try lib.style.containers.computeKept(.{ .gpa = c.gpa, .scratch = scratch.allocator(), .doc = v.doc, .sheets = v.sheets, .text = c.fonts.backend(), .images = c.images.backend() }, ctx);
        defer k.deinit();
        const res = try lib.layout.layoutDocument(a, v.doc, &k.styles, .{ .width = v.width, .height = v.height, .io = c.io }, c.fonts.backend(), c.images.backend());
        const fresh = try lib.paint.build(a, &res, c.fonts.backend());
        const cur = f.list.*;
        const same = fresh.commands.len == cur.commands.len and for (fresh.commands, cur.commands) |x, y| {
            if (!lib.paint.sameCommand(x, y)) break false;
        } else true;
        // Hit testing (with the view's cache) against an uncached hit test.
        if (v.layoutResult()) |lr| {
            var hy: f32 = 3;
            while (hy < v.height) : (hy += 37) {
                var hx: f32 = 5;
                while (hx < v.width) : (hx += 41) {
                    const want = lib.interact.hit.hitTest(f.list, lr.root, hx, hy, v.width, v.height);
                    const got = v.hitTest(hx, hy);
                    const wb = if (want) |h| h.box else null;
                    const gb = if (got) |h| h.box else null;
                    if (wb != gb) {
                        c.hit_mismatches += 1;
                        if (c.hit_mismatches <= 5) std.debug.print("HIT MISMATCH {s} at {d},{d}\n", .{ what, hx, hy });
                    }
                }
            }
        }
        if (!same) {
            c.list_mismatches += 1;
            const name = if (el) |e| e.asElement().?.local_name else "-";
            std.debug.print("LIST MISMATCH {s} <{s}>: commands {d} vs fresh {d}\n", .{ what, name, cur.commands.len, fresh.commands.len });
        }
        if (!c.pixels) return;
        // Pixels: the canvas drawn again only where damaged, against a full
        // render of the fresh list.
        const w: u32 = @intFromFloat(@ceil(cur.width));
        const h: u32 = @intFromFloat(@ceil(cur.height));
        var r: raster.Renderer = .{ .gpa = c.gpa, .fonts = c.fonts, .images = c.images, .io = c.io };
        defer r.deinit();
        const resized = if (c.canvas) |cv| cv.width != w or cv.height != h else true;
        if (f.full or resized) {
            if (c.canvas) |*cv| cv.deinit();
            c.canvas = try raster.Canvas.initIo(c.gpa, w, h, lib.css.values.Color.white, c.io);
            try r.render(&c.canvas.?, cur);
        } else {
            // (Merged into rows as a renderer would: Renderer.renderRects.)
            var rects: std.ArrayList(raster.IRect) = .empty;
            defer rects.deinit(c.gpa);
            for (f.damage) |d| try rects.append(c.gpa, .{ .x0 = @intFromFloat(@floor(d.x)), .y0 = @intFromFloat(@floor(d.y)), .x1 = @intFromFloat(@ceil(d.x + d.w)), .y1 = @intFromFloat(@ceil(d.y + d.h)) });
            try r.renderRects(&c.canvas.?, cur, rects.items, cur.background);
        }
        var full = try raster.Canvas.initIo(c.gpa, w, h, lib.css.values.Color.white, c.io);
        defer full.deinit();
        var r2: raster.Renderer = .{ .gpa = c.gpa, .fonts = c.fonts, .images = c.images, .io = c.io };
        defer r2.deinit();
        try r2.render(&full, fresh);
        if (!std.mem.eql(u8, full.pixels, c.canvas.?.pixels)) {
            c.pixel_mismatches += 1;
            var diff: usize = 0;
            var i: usize = 0;
            while (i < full.pixels.len) : (i += 4) {
                if (!std.mem.eql(u8, full.pixels[i..][0..4], c.canvas.?.pixels[i..][0..4])) diff += 1;
            }
            const name = if (el) |e| e.asElement().?.local_name else "-";
            std.debug.print("PIXEL MISMATCH {s} <{s}>: {d} pixels (damage rects {d}, full {})\n", .{ what, name, diff, f.damage.len, f.full });
            // Continue from the right pixels.
            @memcpy(c.canvas.?.pixels, full.pixels);
        }
    }

    pub fn report(c: *Checker) void {
        std.debug.print("{d} frames ({d} full); list mismatches {d}, pixel mismatches {d}, hit mismatches {d}\n", .{ c.steps, c.full_frames, c.list_mismatches, c.pixel_mismatches, c.hit_mismatches });
        var it = c.by_kind.iterator();
        while (it.next()) |e| std.debug.print("  {s:<14} {d:>4} x  {d:.3} ms per frame ({d} full)\n", .{ e.key_ptr.*, e.value_ptr.n, e.value_ptr.ms / @as(f64, @floatFromInt(e.value_ptr.n)), e.value_ptr.full });
        const s = c.view.stats;
        std.debug.print("view: full styles {d}, restyles {d}, paint-only {d}, relayouts {d}, full layouts {d}, list builds {d}, list updates {d}\nincremental frames' time: styles {d:.2} ms, layout {d:.2} ms, paint {d:.2} ms\n", .{ s.full_styles, s.restyles, s.paint_only, s.relayouts, s.full_layouts, s.list_builds, s.list_updates, @as(f64, @floatFromInt(s.style_ns)) / 1e6, @as(f64, @floatFromInt(s.layout_ns)) / 1e6, @as(f64, @floatFromInt(s.paint_ns)) / 1e6 });
    }
};

fn msSince(io: std.Io, mark: *std.Io.Clock.Timestamp) f64 {
    const now = std.Io.Clock.Timestamp.now(io, .awake);
    const d = mark.durationTo(now);
    mark.* = now;
    return @as(f64, @floatFromInt(d.raw.nanoseconds)) / 1e6;
}
