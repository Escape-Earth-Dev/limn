//! `limn mutate`: DOM mutations, each restyled and relaid out incrementally
//! and checked against a full computation.

const std = @import("std");
const lib = @import("limn");
const fonts_mod = @import("fonts.zig");
const Fonts = fonts_mod.Fonts;
const Images = @import("images.zig").Images;
const Page = @import("page.zig").Page;
const Sampler = @import("sampler.zig").Sampler;
const viewcheck = @import("viewcheck.zig");
const msSince = @import("timing.zig").msSince;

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
pub fn mutateTest(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    var width: f32 = 1366;
    var limit: usize = std.math.maxInt(usize);
    var like_edge = false;
    var every_other = false;
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--like-edge")) like_edge = true;
        if (std.mem.eql(u8, args[i], "--every-other")) every_other = true;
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
    var fonts = try fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    var images = Images.init(gpa, io, page.base_dir);
    defer images.deinit();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const rule_index = try lib.style.RuleIndex.build(gpa, page.sheets);
    defer rule_index.deinit();
    const ctx: lib.style.Context = .{ .viewport_width = width, .viewport_height = 900, .text = fonts.backend(), .io = io, .rule_index = rule_index };
    const doc = page.doc;
    var prev = try lib.style.containers.computeKept(.{ .gpa = gpa, .scratch = sa, .doc = doc, .sheets = page.sheets, .text = fonts.backend(), .images = images.backend() }, ctx);
    var kept: std.ArrayList(lib.style.containers.Kept) = .empty;
    defer {
        prev.deinit();
        for (kept.items) |*k| k.deinit();
        kept.deinit(gpa);
    }
    // The elements to mutate (the document changes meanwhile).
    var targets: std.ArrayList(*lib.dom.Node) = .empty;
    defer targets.deinit(gpa);
    if (like_edge) {
        targets = try viewcheck.spreadTargets(gpa, doc, limit);
    } else {
        const root = doc.root();
        var it: ?*lib.dom.Node = root.first_child;
        while (it) |n| : (it = n.nextInTree(root)) {
            if (!n.isElement() or targets.items.len >= limit) continue;
            if (n == doc.documentElement()) continue;
            try targets.append(gpa, n);
        }
    }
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
    var st: MutateState = .{ .gpa = gpa, .sa = sa, .io = io, .doc = doc, .page = page, .ctx = ctx, .fonts = &fonts, .images = &images, .prev = &prev, .kept = &kept, .sampler = sampler, .sample_layout = sample_layout, .only = only, .layout = &layout, .arenas = &arenas, .vp = vp, .every_other = every_other };
    defer st.by_kind.deinit(gpa);
    for (targets.items) |e| try mutateAndCheck(&st, e);
    std.debug.print("{d} mutations; mismatches {d}; styles per mutation: incremental {d:.3} ms, full {d:.3} ms\n", .{ st.checks, st.mismatches, st.t_inc / @as(f64, @floatFromInt(@max(st.checks, 1))), st.t_full / @as(f64, @floatFromInt(@max(st.checks, 1))) });
    var kit = st.by_kind.iterator();
    while (kit.next()) |e| std.debug.print("  {s}: {d} x, styles {d:.3} ms, layout {d:.3} ms\n", .{ e.key_ptr.*, @as(usize, @intFromFloat(e.value_ptr[0])), e.value_ptr[1] / e.value_ptr[0], e.value_ptr[2] / e.value_ptr[0] });
    std.debug.print("layout: {d} relayouts, mismatches {d}, index mismatches {d}; per mutation: incremental {d:.3} ms, full {d:.3} ms\n", .{ st.lay_checks, st.lay_mismatches, st.index_mismatches, st.t_relayout / @as(f64, @floatFromInt(@max(st.lay_checks, 1))), st.t_layout / @as(f64, @floatFromInt(@max(st.lay_checks, 1))) });
}

/// mutateTest's mutations of one element, each checked.
fn mutateAndCheck(st: *MutateState, e: *lib.dom.Node) !void {
    const gpa = st.gpa;
    const doc = st.doc;
    const parent = e.parent orelse return;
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
    const t = tc orelse return;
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

/// mutateTest's state: the incremental styles and layout carried on, and
/// the counts.
const MutateState = struct {
    gpa: std.mem.Allocator,
    sa: std.mem.Allocator,
    io: std.Io,
    doc: *lib.dom.Document,
    page: *Page,
    ctx: lib.style.Context,
    fonts: *Fonts,
    images: *Images,
    prev: *lib.style.containers.Kept,
    kept: *std.ArrayList(lib.style.containers.Kept),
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
    /// --every-other: every other relayout carried on unchecked.
    every_other: bool = false,
    relayouts: usize = 0,
    lay_checks: usize = 0,
    lay_mismatches: usize = 0,
    index_mismatches: usize = 0,
    /// Per mutation kind ("what"): count, style and layout time.
    by_kind: std.array_hash_map.String([3]f64) = .empty,
    t_relayout: f64 = 0,
    t_layout: f64 = 0,
    checks: usize = 0,
    mismatches: usize = 0,
    t_inc: f64 = 0,
    t_full: f64 = 0,

    fn check(st: *MutateState, muts: []const lib.style.cascade.Mutation, what: []const u8, el: *lib.dom.Node) !void {
        const old_styles = &st.prev.styles;
        const t_inc_before = st.t_inc;
        const t_rel_before = st.t_relayout;
        try st.checkStyles(muts, what, el);
        try st.checkLayout(muts, what, el, old_styles);
        const g = try st.by_kind.getOrPut(st.gpa, what);
        if (!g.found_existing) g.value_ptr.* = .{ 0, 0, 0 };
        g.value_ptr[0] += 1;
        g.value_ptr[1] += st.t_inc - t_inc_before;
        g.value_ptr[2] += st.t_relayout - t_rel_before;
    }

    /// The incremental styles against a full computation; carries on from
    /// the incremental ones when they match (else from the full ones).
    fn checkStyles(st: *MutateState, muts: []const lib.style.cascade.Mutation, what: []const u8, el: *lib.dom.Node) !void {
        var mark = std.Io.Clock.Timestamp.now(st.io, .awake);
        if (!st.sample_layout) if (st.sampler) |sp| sp.unpause();
        var inc = try lib.style.containers.restyleMutations(.{ .gpa = st.gpa, .scratch = st.sa, .doc = st.doc, .sheets = st.page.sheets, .text = st.fonts.backend(), .images = st.images.backend() }, st.ctx, st.prev, muts);
        if (!st.sample_layout) if (st.sampler) |sp| sp.pause();
        st.t_inc += msSince(st.io, &mark);
        var full = try lib.style.containers.computeKept(.{ .gpa = st.gpa, .scratch = st.sa, .doc = st.doc, .sheets = st.page.sheets, .text = st.fonts.backend(), .images = st.images.backend() }, st.ctx);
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
            const psame = lib.style.diff.deepEql(lib.style.cascade.PseudoStyles, inc.styles.pseudoOf(n), full.styles.pseudoOf(n));
            if (!same or !psame) {
                ok = false;
                std.debug.print("MISMATCH {s} <{s}>: at <{s}> (style {}, pseudo {})\n", .{ what, el.asElement().?.local_name, n.asElement().?.local_name, same, psame });
                printStyleMismatch(&inc, &full, n, el, same);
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
    }

    /// Layout: incrementally from the previous layout, against one anew.
    fn checkLayout(st: *MutateState, muts: []const lib.style.cascade.Mutation, what: []const u8, el: *lib.dom.Node, old_styles: *const lib.style.Styles) !void {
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
        if (st.sample_layout and sample_this) if (st.sampler) |sp| sp.unpause();
        const rl = try lib.layout.engine.relayoutDocument(la, .{ .doc = st.doc, .styles = &st.prev.styles, .viewport = st.vp, .text = st.fonts.backend(), .images = st.images.backend() }, .{ .prev = st.layout, .prev_styles = old_layout_styles, .touched = touched.items });
        if (st.sample_layout) if (st.sampler) |sp| sp.pause();
        st.t_relayout += msSince(st.io, &lmark);
        st.relayouts += 1;
        if (st.every_other and st.relayouts % 2 == 1) {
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
            printFirstDifference(l_inc, l_full);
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

/// mutateTest: where the incremental style of `n` differs from the full one.
fn printStyleMismatch(inc: *const lib.style.containers.Kept, full: *const lib.style.containers.Kept, n: *lib.dom.Node, el: *lib.dom.Node, same: bool) void {
    const a = inc.styles.get(n);
    const b = full.styles.get(n);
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
}

/// mutateTest: the first command where two display lists differ.
fn printFirstDifference(l_inc: lib.paint.DisplayList, l_full: lib.paint.DisplayList) void {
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
}
