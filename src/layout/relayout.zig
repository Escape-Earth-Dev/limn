//! Relayouts (reusing the previous layout's boxes) and the index from
//! nodes to boxes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const cascade = @import("../style/cascade.zig");
const box_mod = @import("box.zig");
const Box = box_mod.Box;

const log = std.log.scoped(.layout);
const LayoutInputs = @import("layout.zig").LayoutInputs;
const LayoutResult = @import("layout.zig").LayoutResult;
const Relayout = @import("layout.zig").Relayout;

/// Relayouts: sets up `bld` to reuse the previous layout `rl`, with the
/// changed elements and their ancestors in `path` (built anew). Returns
/// whether the previous box tree is laid out again in place instead
/// (changes of text only: along the changed texts' container chains,
/// textChains()).
pub fn startReuse(arena: Allocator, in: LayoutInputs, rl: Relayout, bld: *box_mod.Builder, path: *std.AutoHashMapUnmanaged(*Node, void)) !bool {
    const styles = in.styles;
    const viewport = in.viewport;
    if (viewport.measure_containers != rl.prev.viewport.measure_containers) return false;
    var dirty: std.ArrayList(*Node) = .empty;
    errdefer dirty.deinit(arena);
    try styles.map.changedNodes(&rl.prev_styles.map, arena, &dirty);
    try styles.pseudo.changedNodes(&rl.prev_styles.pseudo, arena, &dirty);
    if (dirty.items.len == 0 and !viewport.measure_containers and !rl.prev.trimmed and try textChains(rl, styles, bld.gen)) {
        bld.anon_by_parent = rl.prev.anon_styles;
        bld.track = rl.track;
        return true;
    }
    try dirty.appendSlice(arena, rl.touched);
    for (dirty.items) |d| {
        var x: ?*Node = d;
        while (x) |n| : (x = n.parent) {
            const gop = try path.getOrPut(arena, n);
            if (gop.found_existing) break;
        }
    }
    bld.reuse = .{ .boxes = &rl.prev.boxes, .path = path, .root = rl.prev.root, .drops = rl.prev.drops };
    bld.anon_by_parent = try rl.prev.anon_styles.clone(arena);
    // (Measuring layouts leave boxes out: not tracked.)
    if (!viewport.measure_containers) if (rl.track) |t| {
        t.reset();
        t.tracked = true;
        bld.track = t;
    };
    return false;
}

/// Fills result.boxes (principal boxes), source_heads (the boxes of each
/// style source: the first element among a box's node, its node's parent
/// for text, or the source of its parent box) and first_line_sources
/// (`first_line`: inside a block with a ::first-line style).
pub fn indexBoxes(arena: Allocator, b: *Box, res: *LayoutResult, inherited: ?*Node, first_line_in: bool, first_line_boxes: *std.ArrayList(*Box)) !void {
    if (b.first_line_style != null) try first_line_boxes.append(arena, b);
    var source = inherited;
    if (b.node) |n| {
        if (!b.anonymous and b.kind != .marker) {
            if (!res.boxes.contains(n)) try res.boxes.put(arena, n, b);
        }
        if (n.isElement()) {
            source = n;
        } else if (n.parent) |p| if (p.isElement()) {
            source = p;
        };
    }
    if (source) |src| {
        b.next_same_source = res.source_heads.get(src);
        try res.source_heads.put(arena, src, b);
    }
    const first_line = first_line_in or b.first_line_style != null;
    if (first_line) if (b.ifc) |ifc| for (ifc.fragments) |f| {
        if (f.style == null) continue;
        const fs = fragmentSource(f.box) orelse continue;
        if (res.first_line_sources.len == 0) {
            res.first_line_sources = try arena.alloc(bool, fs.document.next_id);
            @memset(res.first_line_sources, false);
        }
        if (fs.id < res.first_line_sources.len) res.first_line_sources[fs.id] = true;
    };
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) try indexBoxes(arena, ch, res, source, first_line, first_line_boxes);
    if (b.marker) |m| try indexBoxes(arena, m, res, source, first_line, first_line_boxes);
}

/// Relayouts after changes of text only (no style changed; `rl.touched`
/// all text nodes): marks the boxes from each text's box up to the root
/// as built anew (markBuilt()), keeping the box tree, and returns true;
/// or false (nothing marked) when a build could make a different tree.
/// As Blink, whose LayoutText::SetTextWithOffset() keeps the layout
/// objects (and the inline node's data where it can) and marks the
/// containing block chain for layout (LayoutObject::SetNeedsLayout(),
/// MarkContainerChainForLayout(), stopping at an ancestor already
/// marked); the layout that follows lays out the chain again, the
/// subtrees beside it keeping their layouts (LayCache, as Blink's layout
/// result cache).
/// Not when: the text isn't one text box in the tree (none, or split by
/// ::first-letter); a build could leave its box out or wrap it
/// differently (empty or white space only: fixBlockContainer() and the
/// other fix-ups only drop white space); ::first-letter, ::first-line or
/// vertical writing modes along the chain (relayouts build those
/// subtrees anew, see Builder.buildChildren()).
fn textChains(rl: Relayout, styles: *const cascade.Styles, gen: u32) !bool {
    const root = rl.prev.root orelse return false;
    if (rl.touched.len == 0) return false;
    for (rl.touched) |t| {
        if (t.nodeType() != .text) return false;
        const data = t.textData();
        if (std.mem.findNone(u8, data, " \t\n\r\x0C") == null) return false;
        const tb = rl.prev.boxes.get(t) orelse return false;
        if (tb.kind != .text or tb.node != t or tb.generated_text != null or tb.text_start != 0 or tb.text_end != std.math.maxInt(u32)) return false;
        var x: *Box = tb;
        while (true) {
            if (x.is_first_letter or x.first_line_style != null or x.wm_root != .horizontal_tb or x.style.writing_mode != .horizontal_tb or x.contents_skipped) return false;
            if (x.node) |n| if (n.isElement()) if (styles.pseudo.get(n)) |ps| if (ps.first_letter != null or ps.first_line != null) return false;
            x = x.parent orelse break;
        }
        if (x != root) return false;
    }
    // (Updating the display list in place: the boxes laid out again
    // and what is beside them, see paint.updateRelayout().)
    const track = rl.track;
    if (track) |t| {
        t.reset();
        t.tracked = true;
        t.in_place = true;
    }
    for (rl.touched) |t| {
        var x: ?*Box = rl.prev.boxes.get(t).?;
        while (x) |b| : (x = b.parent) {
            // (The rest of the chain is marked.)
            if (b.gen == gen) break;
            if (track) |tr| try tr.chain.append(tr.gpa, .{ .box = b, .old = b.* });
            markBuilt(b, gen, track == null);
            if (b.marker) |m| markBuilt(m, gen, track == null);
        }
    }
    if (track) |tr| for (tr.chain.items) |sn| try tr.besideChain(sn.box, gen);
    return true;
}

/// A box of the previous tree as one built anew by generation `gen`: laid
/// out again (its content layouts, intrinsic widths and out-of-flow
/// layout forgotten), not in any display list (`unlist`; else standing
/// for itself in the list, see paint.updateRelayout()).
fn markBuilt(b: *Box, gen: u32, unlist: bool) void {
    b.gen = gen;
    b.lay = null;
    b.imemo = null;
    b.clean_gen = 0;
    b.pos_gen = 0;
    b.laid_out = false;
    if (b.extra) |e| e.oof_memo = null;
    if (!unlist) return;
    b.paint_list = 0;
    b.paint_start = 0;
    b.paint_end = 0;
    b.paint_real = false;
    b.paint_seq = .{ 0, 0 };
    b.run_list = 0;
    b.run_head = 0;
    b.span_list = 0;
    b.span_idx = 0;
}

/// The index of a relayout that kept the box tree (textChains()): the
/// previous one.
pub fn indexKept(arena: Allocator, res: *LayoutResult, rl: Relayout, gen: u32) !void {
    res.boxes = try rl.prev.boxes.clone(arena);
    res.source_heads = try rl.prev.source_heads.clone(arena);
    res.first_line_boxes = rl.prev.first_line_boxes;
    // (As indexChanged(): fragments on first lines, unless all of those
    // boxes were laid out as before.)
    const kept = for (res.first_line_boxes) |b| {
        if (b.gen == gen or !layoutKept(b, gen)) break false;
    } else true;
    if (kept) res.first_line_sources = rl.prev.first_line_sources else for (res.first_line_boxes) |b| try firstLineSources(arena, b, res);
}

/// Relayouts: the index of the previous layout (shared until written),
/// with the boxes built anew (gen) entered and the entries of the nodes
/// the build looked at that no longer have them dropped.
/// What a relayout built anew (indexChanged()).
const Changed = struct {
    rl: Relayout,
    /// The nodes the builder visited.
    visited: []const *Node,
    styles: *const cascade.Styles,
    gen: u32,
    adopted: *const std.AutoHashMapUnmanaged(*Box, void),
};

pub fn indexChanged(arena: Allocator, r: *Box, res: *LayoutResult, ch: Changed) !void {
    const rl = ch.rl;
    const gen = ch.gen;
    res.boxes = try rl.prev.boxes.clone(arena);
    res.source_heads = try rl.prev.source_heads.clone(arena);
    var first_line_boxes: std.ArrayList(*Box) = .empty;
    errdefer first_line_boxes.deinit(arena);
    // The previous ones still in the tree (reused), and new ones.
    for (rl.prev.first_line_boxes) |b| {
        var top = b;
        while (top.parent) |p| top = p;
        if (top == r) try first_line_boxes.append(arena, b);
    }
    const ids: usize = if (res.boxes.doc) |d| d.next_id else if (r.node) |n| n.document.next_id else 0;
    var ix: IndexPass = .{ .arena = arena, .res = res, .gen = gen, .adopted = ch.adopted, .first_line_boxes = &first_line_boxes, .started = try .initEmpty(arena, ids), .put = try .initEmpty(arena, ids) };
    try ix.visit(r, null, false);
    res.first_line_boxes = first_line_boxes.items;
    // Which fragments are on first lines depends on the lines (the same
    // when all of those boxes are the previous ones, laid out as before).
    const kept = first_line_boxes.items.len == rl.prev.first_line_boxes.len and for (first_line_boxes.items) |b| {
        if (b.gen == gen or !layoutKept(b, gen)) break false;
    } else true;
    if (kept) res.first_line_sources = rl.prev.first_line_sources else for (first_line_boxes.items) |b| try firstLineSources(arena, b, res);
    for (ch.visited) |n| {
        try dropStale(arena, res, n, r, &ix);
        // Descendants of an element that stopped generating boxes.
        if (!n.isElement()) continue;
        const st = ch.styles.get(n) orelse continue;
        if (st.display != .none) continue;
        const old = rl.prev_styles.get(n);
        if (old != null and old.?.display == .none) continue;
        var c = n.first_child;
        while (c) |d| : (c = d.nextInTree(n)) try dropStale(arena, res, d, r, &ix);
    }
}

/// Drops the entries of `n` whose boxes are not in the tree under `root`
/// (entries made and source chains started in this pass are current).
fn dropStale(arena: Allocator, res: *LayoutResult, n: *Node, root: *Box, ix: *const IndexPass) !void {
    if (!bitHas(&ix.put, n.id)) if (res.boxes.get(n)) |b| if (!inTree(b, root)) {
        _ = try res.boxes.remove(arena, n);
    };
    if (!bitHas(&ix.started, n.id)) if (res.source_heads.get(n)) |b| if (!inTree(b, root)) {
        _ = try res.source_heads.remove(arena, n);
    };
}

fn bitHas(bs: *const std.DynamicBitSetUnmanaged, i: usize) bool {
    return i < bs.bit_length and bs.isSet(i);
}

fn bitSet(bs: *std.DynamicBitSetUnmanaged, i: usize) void {
    if (i < bs.bit_length) bs.set(i);
}

fn inTree(b: *const Box, root: *const Box) bool {
    var top = b;
    while (top.parent) |p| top = p;
    return top == root;
}

/// indexBoxes for the boxes of generation `gen` and the adopted subtrees
/// (Builder.adopted); a reused box's subtree is indexed as before.
const IndexPass = struct {
    arena: Allocator,
    res: *LayoutResult,
    gen: u32,
    adopted: *const std.AutoHashMapUnmanaged(*Box, void),
    first_line_boxes: *std.ArrayList(*Box),
    /// The sources whose chains this pass started, and the nodes entered
    /// (by node id).
    started: std.DynamicBitSetUnmanaged,
    put: std.DynamicBitSetUnmanaged,

    fn visit(ix: *IndexPass, b: *Box, inherited: ?*Node, forced: bool) !void {
        const res = ix.res;
        if (b.first_line_style != null) try ix.first_line_boxes.append(ix.arena, b);
        var source = inherited;
        if (b.node) |n| {
            if (!b.anonymous and b.kind != .marker) {
                // (The first in tree order among those indexed now.)
                if (!bitHas(&ix.put, n.id)) {
                    bitSet(&ix.put, n.id);
                    try res.boxes.put(ix.arena, n, b);
                }
            }
            if (n.isElement()) {
                source = n;
            } else if (n.parent) |p| if (p.isElement()) {
                source = p;
            };
        }
        if (source) |src| {
            const found = bitHas(&ix.started, src.id);
            bitSet(&ix.started, src.id);
            b.next_same_source = if (found) res.source_heads.get(src) else null;
            try res.source_heads.put(ix.arena, src, b);
        }
        var c = b.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            const f = forced or ix.adopted.contains(ch);
            if (ch.gen == ix.gen or f) try ix.visit(ch, source, f);
        }
        if (b.marker) |m| if (m.gen == ix.gen or forced) try ix.visit(m, source, forced);
    }
};

/// indexBoxes for the boxes of generation `gen` (a reused box's subtree
/// is indexed as before; the sources of new boxes have only new boxes).
fn indexNew(arena: Allocator, b: *Box, res: *LayoutResult, inherited: ?*Node, gen: u32, first_line_boxes: *std.ArrayList(*Box)) !void {
    if (b.first_line_style != null) try first_line_boxes.append(arena, b);
    var source = inherited;
    if (b.node) |n| {
        if (!b.anonymous and b.kind != .marker) {
            const old = res.boxes.get(n);
            if (old == null or old.?.gen != gen) try res.boxes.put(arena, n, b);
        }
        if (n.isElement()) {
            source = n;
        } else if (n.parent) |p| if (p.isElement()) {
            source = p;
        };
    }
    if (source) |src| {
        const head = res.source_heads.get(src);
        b.next_same_source = if (head != null and head.?.gen == gen) head else null;
        try res.source_heads.put(arena, src, b);
    }
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) if (ch.gen == gen) try indexNew(arena, ch, res, source, gen, first_line_boxes);
    if (b.marker) |m| if (m.gen == gen) try indexNew(arena, m, res, source, gen, first_line_boxes);
}

/// Relayouts: whether the content layout of `b` was kept (it or an
/// ancestor's).
fn layoutKept(b: *const Box, gen: u32) bool {
    var x: ?*const Box = b;
    while (x) |a| : (x = a.parent) if (a.clean_gen == gen) return true;
    return false;
}

/// Enters the sources of the ::first-line fragments below `b`.
fn firstLineSources(arena: Allocator, b: *Box, res: *LayoutResult) !void {
    if (b.ifc) |ifc| for (ifc.fragments) |f| {
        if (f.style == null) continue;
        const fs = fragmentSource(f.box) orelse continue;
        if (res.first_line_sources.len == 0) {
            res.first_line_sources = try arena.alloc(bool, fs.document.next_id);
            @memset(res.first_line_sources, false);
        }
        if (fs.id < res.first_line_sources.len) res.first_line_sources[fs.id] = true;
    };
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) try firstLineSources(arena, ch, res);
    if (b.marker) |m| try firstLineSources(arena, m, res);
}

/// Checks a layout's index (boxes, source_heads, first_line_sources)
/// against one built from its box tree, for the nodes in the document.
/// Returns the number of differences (printed).
pub fn checkIndex(gpa: Allocator, doc: *dom.Document, res: *const LayoutResult) !usize {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const Expect = struct {
        boxes: std.AutoHashMapUnmanaged(*Node, *Box) = .empty,
        sources: std.AutoHashMapUnmanaged(*Node, std.ArrayList(*Box)) = .empty,
        first_line: std.AutoHashMapUnmanaged(*Node, void) = .empty,
        fn walk(e: *@This(), al: Allocator, b: *Box, inherited: ?*Node, first_line_in: bool) !void {
            var source = inherited;
            if (b.node) |n| {
                if (!b.anonymous and b.kind != .marker) {
                    const gop = try e.boxes.getOrPut(al, n);
                    if (!gop.found_existing) gop.value_ptr.* = b;
                }
                if (n.isElement()) {
                    source = n;
                } else if (n.parent) |p| if (p.isElement()) {
                    source = p;
                };
            }
            if (source) |src| {
                const gop = try e.sources.getOrPut(al, src);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(al, b);
            }
            const first_line = first_line_in or b.first_line_style != null;
            if (first_line) if (b.ifc) |ifc| for (ifc.fragments) |f| {
                if (f.style == null) continue;
                const fs = fragmentSource(f.box) orelse continue;
                try e.first_line.put(al, fs, {});
            };
            var c = b.first_child;
            while (c) |ch| : (c = ch.next_sibling) try e.walk(al, ch, source, first_line);
            if (b.marker) |m| try e.walk(al, m, source, first_line);
        }
    };
    var e: Expect = .{};
    if (res.root) |r| try e.walk(a, r, null, false);
    var diffs: usize = 0;
    const root = doc.root();
    var it: ?*Node = root.first_child;
    while (it) |n| : (it = n.nextInTree(root)) {
        const want = e.boxes.get(n);
        const got = res.boxes.get(n);
        if (want != got) {
            diffs += 1;
            if (diffs <= 5) log.err("INDEX boxes differ for node {d} ({s}): want {any} got {any}", .{ n.id, if (n.asElement()) |el| el.local_name else "#text", want != null, got != null });
        }
        var chain: std.ArrayList(*Box) = .empty;
        var x = res.source_heads.get(n);
        while (x) |bx| : (x = bx.next_same_source) {
            try chain.append(a, bx);
            if (chain.items.len > 1 << 20) break;
        }
        std.mem.reverse(*Box, chain.items);
        const want_chain: []const *Box = if (e.sources.get(n)) |l| l.items else &.{};
        if (!std.mem.eql(*Box, chain.items, want_chain)) {
            diffs += 1;
            if (diffs <= 5) log.err("INDEX sources differ for node {d} ({s}): want {d} got {d}", .{ n.id, if (n.asElement()) |el| el.local_name else "#text", want_chain.len, chain.items.len });
        }
        const fl_got = n.id < res.first_line_sources.len and res.first_line_sources[n.id];
        if (fl_got != e.first_line.contains(n)) {
            diffs += 1;
            if (diffs <= 5) log.err("INDEX first-line differs for node {d}", .{n.id});
        }
    }
    return diffs;
}

/// The style source of a box (as indexBoxes finds it).
fn fragmentSource(b: *const Box) ?*Node {
    var x: ?*const Box = b;
    while (x) |bx| : (x = bx.parent) {
        if (bx.node) |n| {
            if (n.isElement()) return n;
            if (n.parent) |p| if (p.isElement()) return p;
        }
    }
    return null;
}
