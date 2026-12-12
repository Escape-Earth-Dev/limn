//! `limn memstat`: what the styles, the layout and the display list of a
//! page hold.

const std = @import("std");
const lib = @import("limn");
const fonts_mod = @import("fonts.zig");
const Fonts = fonts_mod.Fonts;
const Images = @import("images.zig").Images;
const raster = @import("raster.zig");
const Page = @import("page.zig").Page;
const AllocProfile = @import("sampler.zig").AllocProfile;
const privateWorkingSetMb = @import("proc_memory.zig").privateWorkingSetMb;

/// `limn memstat <page> [--width W]`: what the styles and the layout of
/// a page hold (counts and bytes).
pub fn memStat(init: std.process.Init, args: []const [:0]const u8) !void {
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
    var box_fields = false;
    var alloc_sheets = false;
    var alloc_styles = false;
    var classes = false;
    var profile_alloc = false;
    for (args[3..]) |a| {
        if (std.mem.eql(u8, a, "--serial")) serial = true;
        if (std.mem.eql(u8, a, "--box-fields")) box_fields = true;
        if (std.mem.eql(u8, a, "--alloc-sheets")) alloc_sheets = true;
        if (std.mem.eql(u8, a, "--alloc-styles")) alloc_styles = true;
        if (std.mem.eql(u8, a, "--classes")) classes = true;
        if (std.mem.eql(u8, a, "--alloc")) profile_alloc = true;
    }
    var fonts = try fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    var images = Images.init(gpa, io, page.base_dir);
    defer images.deinit();
    printTreeStats(page.doc, box_fields);
    {
        var rules: usize = 0;
        var sheet_bytes: usize = 0;
        for (page.author) |*s| {
            rules += s.rules.len;
            sheet_bytes += s.arena.queryCapacity();
        }
        std.debug.print("author sheets: {d} rules, {d:.1} MB in arenas\n", .{ rules, mb(sheet_bytes) });
    }
    if (alloc_sheets) {
        // The author sheets parsed again, their allocations by caller.
        var sheet_prof: AllocProfile = .{ .child = gpa, .gpa = gpa };
        wrap_prof = &sheet_prof;
        lib.style.stylesheet.debugWrap = &wrapAlloc;
        const again = try lib.style.documentStylesheets(gpa, page.doc, page.loader(), "");
        lib.style.stylesheet.debugWrap = null;
        wrap_prof = null;
        for (again) |*s| s.deinit();
        gpa.free(again);
        sheet_prof.report();
    }
    var style_prof: AllocProfile = .{ .child = gpa, .gpa = gpa };
    if (alloc_styles) {
        wrap_prof = &style_prof;
        lib.style.cascade.debugWrap = &wrapAlloc;
        serial = true;
    }
    const ws0 = privateWorkingSetMb();
    var styles = try lib.style.computeDocumentWithContainers(.{ .gpa = gpa, .scratch = page.scratch.allocator(), .doc = page.doc, .sheets = page.sheets, .text = fonts.backend(), .images = null }, .{ .viewport_width = width, .viewport_height = 900, .text = fonts.backend(), .state = page.state(), .io = if (serial) null else io });
    defer styles.deinit();
    const ws1 = privateWorkingSetMb();
    {
        var lazy_bytes: usize = 0;
        for (page.author) |*s| if (s.lazy) |lz| {
            lazy_bytes += lz.arena.queryCapacity();
        };
        std.debug.print("author sheets: {d:.1} MB of blocks parsed when they first matched\n", .{mb(lazy_bytes)});
    }
    if (lib.style.cascade.debugWrap != null) {
        lib.style.cascade.debugWrap = null;
        wrap_prof = null;
        style_prof.report();
    }
    var style_bytes = styles.arena.queryCapacity();
    for (styles.worker_arenas.items) |*a| style_bytes += a.queryCapacity();
    var distinct: std.AutoHashMapUnmanaged(*const lib.style.ComputedStyle, void) = .empty;
    defer distinct.deinit(gpa);
    var sit = styles.map.valueIterator();
    while (sit.next()) |st| try distinct.put(gpa, st.*, {});
    std.debug.print("styles: {d:.1} MB in arenas, {d} entries, {d} distinct objects ({d:.1} MB of them); process +{d:.1} MB\n", .{ mb(style_bytes), styles.map.count(), distinct.count(), mb(distinct.count() * @sizeOf(lib.style.ComputedStyle)), ws1 - ws0 });
    if (classes) try printValueClasses(gpa, &distinct);
    var la = std.heap.ArenaAllocator.init(gpa);
    defer la.deinit();
    var prof: AllocProfile = .{ .child = la.allocator(), .gpa = gpa };
    const result = try lib.layout.layoutDocument(if (profile_alloc) prof.allocator() else la.allocator(), page.doc, &styles, .{ .width = width, .height = 900, .io = if (serial or profile_alloc) null else io }, fonts.backend(), images.backend());
    if (profile_alloc) prof.report();
    const ws2 = privateWorkingSetMb();
    var counts: BoxCounts = .{ .gpa = gpa, .distinct = &distinct };
    defer counts.anon_styles.deinit(gpa);
    if (result.root) |r| try counts.walk(r);
    std.debug.print("layout: {d:.1} MB in arena; process +{d:.1} MB\n", .{ mb(la.queryCapacity()), ws2 - ws1 });
    counts.print();
    std.debug.print("\n  intrinsic cache entries {d}\n", .{result.intrinsic_cache.count()});
    try printPaintStats(gpa, io, &fonts, &images, &result, profile_alloc);
}

fn mb(x: usize) f64 {
    return @as(f64, @floatFromInt(x)) / 1048576;
}

/// memstat --alloc-sheets / --alloc-styles: the profile the library's
/// allocations are made through.
// zlinter-disable-next-line no_global_vars - read by wrapAlloc, a library callback (debugWrap) without a context
var wrap_prof: ?*AllocProfile = null;

fn wrapAlloc(a: std.mem.Allocator) std.mem.Allocator {
    const p = wrap_prof orelse return a;
    p.child = a;
    return p.allocator();
}

/// memstat: the widest element, the deepest one and the node counts
/// (--box-fields: and the layout box's fields).
fn printTreeStats(doc: *lib.dom.Document, box_fields: bool) void {
    var nodes: usize = 0;
    var elements: usize = 0;
    var max_kids: usize = 0;
    var max_depth: usize = 0;
    var widest: ?*lib.dom.Node = null;
    const root = doc.root();
    var it: ?*lib.dom.Node = root.first_child;
    while (it) |n| : (it = n.nextInTree(root)) {
        nodes += 1;
        if (!n.isElement()) continue;
        elements += 1;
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
    if (box_fields) {
        inline for (std.meta.fields(lib.layout.Box)) |fld| std.debug.print("BOXFIELD {d} {s} @{d}\n", .{ @sizeOf(fld.type), fld.name, @offsetOf(lib.layout.Box, fld.name) });
    }
    std.debug.print("nodes {d}, elements {d}; sizeof Node {d}, Box {d}, ComputedStyle {d}, Fragment {d}\n", .{ nodes, elements, @sizeOf(lib.dom.Node), @sizeOf(lib.layout.Box), @sizeOf(lib.style.ComputedStyle), @sizeOf(lib.layout.inline_layout.Fragment) });
}

/// memstat --classes: value classes among the distinct style objects, and
/// the fields whose bytes differ between equal values.
fn printValueClasses(gpa: std.mem.Allocator, distinct: *const std.AutoHashMapUnmanaged(*const lib.style.ComputedStyle, void)) !void {
    var reps: std.ArrayList(*const lib.style.ComputedStyle) = .empty;
    defer reps.deinit(gpa);
    var field_hits: std.array_hash_map.String(usize) = .empty;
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
}

/// memstat: what a layout's boxes hold.
const BoxCounts = struct {
    gpa: std.mem.Allocator,
    /// The styles computed for elements (anonymous boxes' own styles are
    /// the others).
    distinct: *const std.AutoHashMapUnmanaged(*const lib.style.ComputedStyle, void),
    anon_styles: std.AutoHashMapUnmanaged(*const lib.style.ComputedStyle, void) = .empty,
    boxes: usize = 0,
    anon: usize = 0,
    ifcs: usize = 0,
    frags: usize = 0,
    chars: usize = 0,
    lines: usize = 0,
    cached: usize = 0,
    kinds: [32]usize = @splat(0),

    fn walk(c: *BoxCounts, b: *lib.layout.Box) !void {
        c.boxes += 1;
        c.kinds[@intFromEnum(b.kind)] += 1;
        if (b.lay != null) c.cached += 1;
        if (b.node == null or b.anonymous) {
            c.anon += 1;
            if (!c.distinct.contains(b.style)) try c.anon_styles.put(c.gpa, b.style, {});
        }
        if (b.ifc) |ifc| {
            c.ifcs += 1;
            c.frags += ifc.fragments.len;
            c.lines += ifc.lines.len;
            for (ifc.fragments) |fr| c.chars += fr.text.len;
        }
        var ch = b.first_child;
        while (ch) |x| : (ch = x.next_sibling) try c.walk(x);
        if (b.marker) |m| try c.walk(m);
    }

    fn print(c: *const BoxCounts) void {
        std.debug.print("  boxes {d} ({d:.1} MB), anonymous {d}, own styles of those {d} ({d:.1} MB), with content-layout cache {d}\n", .{ c.boxes, mb(c.boxes * @sizeOf(lib.layout.Box)), c.anon, c.anon_styles.count(), mb(c.anon_styles.count() * @sizeOf(lib.style.ComputedStyle)), c.cached });
        std.debug.print("  IFCs {d}, lines {d}, fragments {d} ({d:.1} MB), text chars {d} (~{d:.1} MB as text+advances+fonts)\n", .{ c.ifcs, c.lines, c.frags, mb(c.frags * @sizeOf(lib.layout.inline_layout.Fragment)), c.chars, mb(c.chars * 12) });
        std.debug.print("  kinds:", .{});
        inline for (@typeInfo(lib.layout.box.Kind).@"enum".fields) |fld| if (c.kinds[fld.value] > 0) std.debug.print(" {s} {d}", .{ fld.name, c.kinds[fld.value] });
    }
};

/// memstat: the display list, and the raster of the first viewport
/// (--alloc: their allocations by caller).
fn printPaintStats(gpa: std.mem.Allocator, io: std.Io, fonts: *Fonts, images: *Images, result: *const lib.layout.LayoutResult, profile_alloc: bool) !void {
    var pa = std.heap.ArenaAllocator.init(gpa);
    defer pa.deinit();
    var dprof: AllocProfile = .{ .child = pa.allocator(), .gpa = gpa };
    const ws3 = privateWorkingSetMb();
    const list = try lib.paint.build(if (profile_alloc) dprof.allocator() else pa.allocator(), result, fonts.backend());
    const ws4 = privateWorkingSetMb();
    var kinds_c = [_]usize{0} ** 64;
    for (list.commands) |cmd| kinds_c[@intFromEnum(std.meta.activeTag(cmd))] += 1;
    std.debug.print("paint: {d:.1} MB in arena; process +{d:.1} MB; commands {d} x {d} bytes ({d:.1} MB), runs {d} x {d} bytes, units {d}\n  command kinds:", .{ mb(pa.queryCapacity()), ws4 - ws3, list.commands.len, @sizeOf(lib.paint.Command), mb(list.commands.len * @sizeOf(lib.paint.Command)), list.runs.items.len, @sizeOf(lib.paint.Run), list.units.len });
    inline for (@typeInfo(std.meta.Tag(lib.paint.Command)).@"enum".fields) |fld| if (kinds_c[fld.value] > 0) std.debug.print(" {s} {d}", .{ fld.name, kinds_c[fld.value] });
    std.debug.print("\n", .{});
    if (profile_alloc) dprof.report();
    // Raster of the first viewport.
    var rprof: AllocProfile = .{ .child = gpa, .gpa = gpa };
    const ra = if (profile_alloc) rprof.allocator() else gpa;
    const ws5 = privateWorkingSetMb();
    var canvas = try raster.Canvas.initIo(ra, @intFromFloat(@ceil(list.width)), @intFromFloat(@min(@ceil(list.height), 900)), lib.css.values.Color.white, if (profile_alloc) null else io);
    defer canvas.deinit();
    var renderer: raster.Renderer = .{ .gpa = ra, .fonts = fonts, .images = images, .io = if (profile_alloc) null else io };
    defer renderer.deinit();
    try renderer.render(&canvas, list);
    std.debug.print("raster: process +{d:.1} MB (canvas {d:.1} MB)\n", .{ privateWorkingSetMb() - ws5, mb(canvas.pixels.len) });
    if (profile_alloc) rprof.report();
}
