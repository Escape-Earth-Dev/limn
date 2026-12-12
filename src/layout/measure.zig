//! Measuring layouts (container queries): leaving out what can't change
//! the size containers' sizes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const v = @import("../css/values.zig");
const cascade = @import("../style/cascade.zig");
const box_mod = @import("box.zig");
const Box = box_mod.Box;

const Drop = box_mod.Drop;
const LayoutInputs = @import("layout.zig").LayoutInputs;
const Relayout = @import("layout.zig").Relayout;
const next_gen = &@import("layout.zig").next_gen;

/// A measuring layout (Viewport.measure_containers) of the box tree at
/// `root`: leaves out what doesn't change the size containers' sizes
/// (trimForMeasure(), into `lo`), or, when that isn't safe, builds the
/// tree again with `bld` with every content. Collects the size containers
/// into `containers`. Returns whether boxes were left out.
pub fn trimMeasuring(lo: *LeftOut, in: LayoutInputs, re: ?Relayout, bld: *box_mod.Builder, root: *?*Box, containers: *std.ArrayList(*Box)) !bool {
    const arena = lo.arena;
    const r = root.* orelse return false;
    var sc: MeasureScan = .{ .arena = arena };
    const tr = try trimForMeasure(r, &sc, lo);
    // A relayout of a trimmed layout reuses boxes without their
    // contents: valid when trimmed again, with every box whose
    // children were left out reached again.
    var ok = tr != .unsafe;
    const reused_trimmed = if (re) |rl| bld.reuse != null and rl.prev.trimmed else false;
    if (reused_trimmed) {
        if (tr != .trimmed) ok = false;
        if (ok) for (re.?.prev.drops) |d| {
            if (d.parent.gen == bld.gen) continue;
            var top = d.parent;
            while (top.parent) |p| top = p;
            if (top != r) continue;
            if (!lo.visited.contains(d.parent)) {
                ok = false;
                break;
            }
            try lo.dropped.appendSlice(arena, d.nodes);
            try lo.drops.append(arena, d);
        };
    }
    // Boxes built without contents must have been left out (they or
    // an ancestor).
    if (bld.skipped_blocks.items.len > 0) {
        var out: std.AutoHashMapUnmanaged(*const Box, void) = .empty;
        errdefer out.deinit(arena);
        for (lo.drops.items) |d| for (d.boxes) |db| try out.put(arena, db, {});
        for (bld.skipped_blocks.items) |sb| {
            var x: ?*const Box = sb;
            const left_out = while (x) |y| : (x = y.parent) {
                if (out.contains(y)) break true;
            } else false;
            if (tr != .trimmed or !left_out) {
                ok = false;
                break;
            }
        }
    }
    var trimmed = false;
    if (!ok and (bld.skipped.items.len > 0 or bld.skipped_blocks.items.len > 0 or reused_trimmed)) {
        // Not safe to leave the contents out: build them.
        bld.* = .{ .arena = arena, .styles = in.styles, .gen = next_gen.fetchAdd(1, .monotonic) };
        root.* = try bld.build(in.doc);
        lo.sealed = .empty;
        lo.dropped = .empty;
        lo.drops = .empty;
        sc = .{ .arena = arena };
        if (root.*) |nr| _ = try sc.visit(nr, false);
    } else trimmed = tr == .trimmed;
    containers.* = sc.containers;
    return trimmed;
}

fn isContainerBox(b: *const Box) bool {
    const n = b.node orelse return false;
    return n.isElement() and !b.anonymous and b.kind != .text and b.style.container_type != .normal;
}

/// Elements with container-type but no such element below them (where
/// measuring layouts need not build the contents).
fn innermostContainers(arena: Allocator, styles: *const cascade.Styles, el: *Node, out: *std.AutoHashMapUnmanaged(*Node, void)) !bool {
    var below = false;
    var c = el.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.isElement() and try innermostContainers(arena, styles, ch, out)) below = true;
    }
    const st = styles.get(el) orelse return below;
    const is_container = st.container_type != .normal;
    if (is_container and !below) try out.put(arena, el, {});
    return below or is_container;
}

const MeasureScan = struct {
    arena: Allocator,
    /// Size containers without containers below them (their contents can
    /// be left out).
    leaves: std.ArrayList(*Box) = .empty,
    /// The size containers.
    containers: std.ArrayList(*Box) = .empty,
    /// A ::first-line block has size containers inside (only there can
    /// leaving boxes out change what is on its first line in a way that
    /// matters: a block without containers is left out whole or kept
    /// whole), or there is a ::first-letter.
    first_line: bool = false,

    const Result = struct {
        /// It is or has a size container (Box.measure_containers).
        containers: bool,
        /// Whether the boxes laid out in the measuring layout (all but the
        /// contents of the leaves) only size widths independently of
        /// block sizes (measureSafeSelf(); no float escaping a leaf).
        safe: bool,
    };

    fn visit(sc: *MeasureScan, b: *Box, in_marker: bool) !Result {
        var below = false;
        var safe_below = true;
        var c = b.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            const r = try sc.visit(ch, in_marker);
            below = below or r.containers;
            safe_below = safe_below and r.safe;
        }
        if (b.marker) |m| {
            const r = try sc.visit(m, true);
            below = below or r.containers;
            safe_below = safe_below and r.safe;
        }
        const is_container = isContainerBox(b);
        if (is_container) try sc.containers.append(sc.arena, b);
        // Inline-size containment makes the intrinsic width of a block
        // container independent of its contents (containedContentWidth).
        const leaf = is_container and !below and b.kind == .block_flow and !b.isFlexOrGridContainer() and b.parent != null;
        if (leaf) try sc.leaves.append(sc.arena, b);
        const has = below or is_container;
        b.measure_containers = has;
        if (!in_marker and ((b.first_line_style != null and has) or b.is_first_letter)) sc.first_line = true;
        const safe = measureSafeSelf(b) and (if (leaf) b.establishesBfc() or !(hasFloat(b) or b.skipped_floats) else safe_below);
        return .{ .containers = has, .safe = safe };
    }
};

/// No box whose width can follow from a height (aspect ratios, replaced
/// elements without a fixed width), no wrapping column flexbox, no float,
/// no vertical writing mode and no block-size container.
fn measureSafeSelf(b: *const Box) bool {
    const s = b.style;
    if (s.float != .none or s.writing_mode != .horizontal_tb or s.container_type == .size) return false;
    if ((s.aspect_ratio.ratio != null or b.kind == .replaced) and widthMayFollowHeight(b)) return false;
    if (b.isFlexOrGridContainer() and s.display.isFlex() and (s.flex_direction == .column or s.flex_direction == .column_reverse) and s.flex_wrap != .nowrap) return false;
    return true;
}

/// Whether a box with an aspect ratio can get its width from a block size
/// that layout makes definite: a percentage of the containing block's
/// height or the insets of a positioned box. (Flex and grid items get
/// their widths before they are stretched.)
fn widthMayFollowHeight(b: *const Box) bool {
    const s = b.style;
    if (s.width.isLength()) return false;
    const pct = struct {
        fn f(x: v.ComputedSize) bool {
            return x == .percent or x == .calc;
        }
    }.f;
    if (pct(s.height) or pct(s.min_height) or pct(s.max_height)) return true;
    if (s.height == .px) return false;
    return s.isOutOfFlowPositioned();
}

fn hasFloat(b: *const Box) bool {
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.style.float != .none or hasFloat(ch)) return true;
    }
    return false;
}

/// Prepares a measuring layout for container queries: an innermost
/// inline-size container's width doesn't depend on its contents
/// (containment), and when no float, aspect ratio, unsized replaced
/// element, wrapping column flexbox, vertical writing mode or block-size
/// container is involved, no block size (which the contents do change)
/// feeds back into any width either. Then the contents of the innermost
/// containers are left out: the containers measure the same.
const Trim = enum { trimmed, nothing, unsafe };

/// What a measuring layout leaves out (LayoutResult.sealed, .dropped and
/// .drops) and the boxes dropUnmeasured() looked at.
pub const LeftOut = struct {
    arena: Allocator,
    sealed: std.ArrayList(*Node) = .empty,
    dropped: std.ArrayList(*Node) = .empty,
    drops: std.ArrayList(Drop) = .empty,
    visited: std.AutoHashMapUnmanaged(*const Box, void) = .empty,

    pub fn deinit(lo: *LeftOut) void {
        lo.sealed.deinit(lo.arena);
        lo.dropped.deinit(lo.arena);
        lo.drops.deinit(lo.arena);
        lo.visited.deinit(lo.arena);
    }
};

fn trimForMeasure(root: *Box, sc: *MeasureScan, lo: *LeftOut) !Trim {
    const arena = lo.arena;
    const scan = try sc.visit(root, false);
    if (sc.leaves.items.len == 0) return .nothing;
    if (!scan.safe) return .unsafe;
    for (sc.leaves.items) |l| {
        l.first_child = null;
        l.last_child = null;
        l.marker = null;
        l.children_inline = false;
        // (Not a formatting context root: floats inside could reach out,
        // so it counts as left out, where none may appear.)
        if (l.node) |n| try (if (l.establishesBfc()) &lo.sealed else &lo.dropped).append(arena, n);
    }
    // What is a first line depends on the boxes before it.
    if (!sc.first_line) try dropUnmeasured(lo, root);
    return .trimmed;
}

/// In a block container whose width follows from its containing block,
/// block-level children without size containers only change block
/// positions (no floats: measureSafe), so they are left out of the
/// measuring layout, and so are out-of-flow ones; such children whose own
/// width follows from the container are trimmed the same way.
/// (`visited`: the boxes it looked at; `drops`: the ones it left children
/// out of.)
fn dropUnmeasured(lo: *LeftOut, b: *Box) Allocator.Error!void {
    const arena = lo.arena;
    if (b.kind == .block_flow and b.style.display.isGrid() and !b.hidden_content) return dropGridContents(lo, b);
    if (b.kind != .block_flow or b.children_inline or b.isFlexOrGridContainer() or b.hidden_content) return;
    const s = b.style;
    if (s.rare.column_count != null or s.rare.column_width != null) return;
    if (b.node) |n| if (n.isHtml(.fieldset) or n.isHtml(.legend) or n.isHtml(.button) or n.isHtml(.details)) return;
    try lo.visited.put(arena, b, {});
    var mine: std.ArrayList(*Node) = .empty;
    errdefer mine.deinit(arena);
    var mine_boxes: std.ArrayList(*Box) = .empty;
    errdefer mine_boxes.deinit(arena);
    var any = false;
    var c = b.first_child;
    while (c) |ch| {
        const next = ch.next_sibling;
        if (!ch.measure_containers) {
            if (ch.isOutOfFlow() or (!ch.inline_level and ch.style.float == .none)) {
                unlinkChild(b, ch);
                any = true;
                if (ch.node) |n| if (n.isElement() and !ch.anonymous) {
                    try lo.dropped.append(arena, n);
                    try mine.append(arena, n);
                    try mine_boxes.append(arena, ch);
                };
            }
        } else if (widthFromContainingBlock(ch)) try dropUnmeasured(lo, ch);
        c = next;
    }
    if (any) try lo.drops.append(arena, .{ .parent = b, .nodes = mine.items, .boxes = mine_boxes.items });
}

/// dropUnmeasured() for a grid container: its items keep their places,
/// and those in columns whose sizes don't follow from contents
/// (stretchedInFixedColumns()) without size containers inside lose their
/// contents (only row heights follow from them); they are formatting
/// context roots, sealed like innermost containers.
fn dropGridContents(lo: *LeftOut, b: *Box) Allocator.Error!void {
    const arena = lo.arena;
    if (b.style.rare.column_count != null or b.style.rare.column_width != null) return;
    try lo.visited.put(arena, b, {});
    var c = b.first_child;
    while (c) |item| : (c = item.next_sibling) {
        if (item.isOutOfFlow() or item.kind != .block_flow or !stretchedInFixedColumns(item, b)) continue;
        if (item.measure_containers) {
            try dropUnmeasured(lo, item);
            continue;
        }
        try lo.visited.put(arena, item, {});
        if (item.node) |n| if (n.isElement() and !item.anonymous) try lo.sealed.append(arena, n);
        if (item.first_child == null and item.marker == null) continue;
        var mine: std.ArrayList(*Node) = .empty;
        var mine_boxes: std.ArrayList(*Box) = .empty;
        var x = item.first_child;
        while (x) |ch| : (x = ch.next_sibling) if (ch.node) |n| if (n.isElement() and !ch.anonymous) {
            try lo.dropped.append(arena, n);
            try mine.append(arena, n);
            try mine_boxes.append(arena, ch);
        };
        item.first_child = null;
        item.last_child = null;
        item.marker = null;
        item.children_inline = false;
        try lo.drops.append(arena, .{ .parent = item, .nodes = mine.items, .boxes = mine_boxes.items });
    }
}

/// An in-flow block-level block container whose width is its containing
/// block's (less margins) or specified, not from its contents.
/// Whether no change of a box's contents can change its width: it and
/// its block ancestors get theirs from their containing blocks (inline
/// boxes between them don't matter). For measuring layouts that were
/// trimmed (no block size feeds back into a width there).
pub fn widthIndependentOfContents(b: *const Box) bool {
    var x: ?*const Box = b;
    while (x) |bx| : (x = bx.parent) {
        const p = bx.parent orelse return true;
        if (bx.kind == .inline_box or bx.kind == .text) continue;
        if (!widthFromContainingBlock(bx)) return false;
        if (p.isFlexOrGridContainer() and !(p.style.display.isGrid() and stretchedInFixedColumns(bx, p))) return false;
        const s = bx.style;
        const plain_min = s.min_width == .auto or s.min_width.isLength();
        const plain_max = s.max_width == .none or s.max_width.isLength();
        if (!plain_min or !plain_max) return false;
    }
    return true;
}

/// A grid item whose width is that of its grid area, in explicit columns
/// whose sizes don't depend on contents (a fixed minimum, a fixed or
/// flexible maximum) of a grid that creates no columns for its items
/// (row flow, no named lines or areas).
fn stretchedInFixedColumns(item: *const Box, grid: *const Box) bool {
    const gs = grid.style;
    const s = item.style;
    if (gs.grid_auto_flow.column or gs.rare.grid_template_areas != null) return false;
    if (s.margin_left == .auto or s.margin_right == .auto) return false;
    const js = if (s.justify_self.kw == .auto) gs.justify_items.kw else s.justify_self.kw;
    if (js != .normal and js != .stretch) return false;
    const list = switch (gs.rare.grid_template_columns) {
        .list => |l| l,
        else => return false,
    };
    // Explicit lines without repetitions (lines past them would make
    // implicit columns).
    var lines: i32 = 1;
    var auto_repeat = false;
    for (list) |e| switch (e) {
        .names => {},
        .size => |ts| {
            if (!fixedTrack(ts)) return false;
            lines += 1;
        },
        .repeat => |r| {
            for (r.entries) |re| switch (re) {
                .size => |ts| if (!fixedTrack(ts)) return false,
                else => {},
            };
            if (r.count <= 0) auto_repeat = true;
        },
    };
    const a = s.grid_column_start;
    const b = s.grid_column_end;
    if (a.name != null or b.name != null) return false;
    // Auto-placed in one column, or from the first line to the last.
    if (a.auto and (b.auto or (b.span and b.int <= 1))) return true;
    if (!a.auto and !a.span and a.int == 1 and !b.auto and !b.span and b.int == -1) return true;
    // Numbered lines within the explicit grid.
    if (auto_repeat or a.auto or a.span or b.auto or b.span) return false;
    return a.int >= 1 and a.int <= lines and b.int >= 1 and b.int <= lines;
}

fn fixedTrack(ts: v.TrackSizeT(v.computed)) bool {
    return switch (ts) {
        .breadth => |br| br == .lp,
        .minmax => |mm| mm[0] == .lp and (mm[1] == .lp or mm[1] == .fr),
        .fit_content => false,
    };
}

fn widthFromContainingBlock(b: *const Box) bool {
    if (b.kind != .block_flow or b.inline_level or b.isOutOfFlow() or b.style.float != .none) return false;
    return b.style.width == .auto or b.style.width.isLength();
}

fn unlinkChild(parent: *Box, ch: *Box) void {
    if (ch.prev_sibling) |p| p.next_sibling = ch.next_sibling else parent.first_child = ch.next_sibling;
    if (ch.next_sibling) |n| n.prev_sibling = ch.prev_sibling else parent.last_child = ch.prev_sibling;
    ch.next_sibling = null;
    ch.prev_sibling = null;
}
