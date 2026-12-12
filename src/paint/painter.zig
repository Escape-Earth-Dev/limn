//! Building a display list: the painter, its runs and stacking contexts
//! (CSS 2.1 Appendix E), and the clips it pushes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const v = @import("../css/values.zig");
const Color = v.Color;
const text_mod = @import("../text.zig");
const unit = @import("../layout/unit.zig");
const box_mod = @import("../layout/box.zig");
const Box = box_mod.Box;
const layout = @import("../layout/layout.zig");
const inline_mod = @import("../layout/inline.zig");
const bounds = @import("bounds.zig");
const dl = @import("display_list.zig");
const painter_phases = @import("painter_phases.zig");
const painter_geometry = @import("painter_geometry.zig");
const painter_decorations = @import("painter_decorations.zig");
const painter_content = @import("painter_content.zig");
const Command = dl.Command;
const DisplayList = dl.DisplayList;
const Run = dl.Run;
const Span = dl.Span;
const Transform = dl.Transform;
const seq_step = dl.seq_step;
const translation = dl.translation;

/// The growing lists of a build, kept between builds (a live document's
/// lists are built again and again: their capacity is reused). The list
/// built last holds the commands, runs and spans it was built in (`held_*`);
/// the next build fills the others, and can copy from it.
pub const BuildBuffers = struct {
    cmds: std.ArrayList(Command) = .empty,
    runs: std.ArrayList(Run) = .empty,
    spans: std.ArrayList(Span) = .empty,
    fieldset_runs: std.ArrayList(u32) = .empty,
    units: std.ArrayList(*Box) = .empty,
    clips: std.ArrayList(*Box) = .empty,
    ichain: std.ArrayList(*Box) = .empty,
    held_cmds: std.ArrayList(Command) = .empty,
    held_runs: std.ArrayList(Run) = .empty,
    held_spans: std.ArrayList(Span) = .empty,

    pub fn deinit(b: *BuildBuffers) void {
        const grow = std.heap.smp_allocator;
        b.cmds.deinit(grow);
        b.runs.deinit(grow);
        b.spans.deinit(grow);
        b.fieldset_runs.deinit(grow);
        b.units.deinit(grow);
        b.clips.deinit(grow);
        b.ichain.deinit(grow);
        b.held_cmds.deinit(grow);
        b.held_runs.deinit(grow);
        b.held_spans.deinit(grow);
    }
};

pub fn build(arena: Allocator, res: *const layout.LayoutResult, text: text_mod.TextBackend) !DisplayList {
    var bufs: BuildBuffers = .{};
    defer bufs.deinit();
    var l = try buildInto(arena, res, text, &bufs, null, false);
    // (The arrays go with the buffers: copied into the arena, with some
    // room for updates.)
    const cap = l.commands.len + l.commands.len / 8 + 16;
    const cmds = try arena.alloc(Command, cap);
    errdefer arena.free(cmds);
    @memcpy(cmds[0..l.commands.len], l.commands);
    l.commands = cmds[0..l.commands.len];
    l.capacity = cap;
    var runs: std.ArrayList(Run) = .empty;
    errdefer runs.deinit(arena);
    try runs.ensureTotalCapacityPrecise(arena, l.runs.items.len + l.runs.items.len / 8 + 16);
    runs.appendSliceAssumeCapacity(l.runs.items);
    l.runs = runs;
    l.spans = &.{};
    return l;
}

/// build(), growing the lists in `bufs` (see BuildBuffers: the list holds
/// some of them until the next build), recording what subtrees painted
/// (spans); `from`: the list built last (from the layout `res` was laid
/// out again from, not updated since), whose parts for subtrees reused
/// as they were are copied instead of painted again (their commands and
/// what they point to stay where they are: the arenas of `from` and of
/// the lists it copied from must outlive the new list).
pub fn buildWith(arena: Allocator, res: *const layout.LayoutResult, text: text_mod.TextBackend, bufs: *BuildBuffers, from: ?*const DisplayList) !DisplayList {
    return buildInto(arena, res, text, bufs, if (dl.reuse_enabled) from else null, true);
}

fn buildInto(arena: Allocator, res: *const layout.LayoutResult, text: text_mod.TextBackend, bufs: *BuildBuffers, from: ?*const DisplayList, record: bool) !DisplayList {
    layout.resolvePositions(res);
    const grow = std.heap.smp_allocator;
    var p: Painter = .{
        .cmds = bufs.cmds,
        .runs = bufs.runs,
        .spans = bufs.spans,
        .fieldset_runs = bufs.fieldset_runs,
        .units = bufs.units,
        .clips = bufs.clips,
        .ichain = bufs.ichain,
        .arena = arena,
        .grow = grow,
        .text = text,
        .images = res.images,
        .doc_w = unit.toPx(res.document_width),
        .doc_h = unit.toPx(res.document_height),
        .vp_w = res.viewport.width,
        .vp_h = res.viewport.height,
        // zlinter-disable-next-line no_undefined - set to the root box before painting; with no root nothing is painted
        .sc = undefined,
        .list_id = dl.next_list_id.fetchAdd(1, .monotonic),
        .record = record,
        .old = if (from) |f| (if (f.spans.len > 0 and !f.modified) f else null) else null,
        .gen = res.gen,
    };
    p.cmds.clearRetainingCapacity();
    p.runs.clearRetainingCapacity();
    p.spans.clearRetainingCapacity();
    p.fieldset_runs.clearRetainingCapacity();
    p.units.clearRetainingCapacity();
    p.clips.clearRetainingCapacity();
    p.ichain.clearRetainingCapacity();
    const held_cmds = bufs.held_cmds;
    const held_runs = bufs.held_runs;
    const held_spans = bufs.held_spans;
    bufs.* = .{};
    var done = false;
    defer {
        p.fieldset_runs.clearRetainingCapacity();
        p.units.clearRetainingCapacity();
        p.clips.clearRetainingCapacity();
        p.ichain.clearRetainingCapacity();
        if (done) {
            // The list holds the arrays it was built in; the next build
            // fills those of the list before.
            bufs.* = .{ .cmds = held_cmds, .runs = held_runs, .spans = held_spans, .held_cmds = p.cmds, .held_runs = p.runs, .held_spans = p.spans, .fieldset_runs = p.fieldset_runs, .units = p.units, .clips = p.clips, .ichain = p.ichain };
            bufs.cmds.clearRetainingCapacity();
            bufs.runs.clearRetainingCapacity();
            bufs.spans.clearRetainingCapacity();
        } else {
            p.cmds.clearRetainingCapacity();
            p.runs.clearRetainingCapacity();
            p.spans.clearRetainingCapacity();
            bufs.* = .{ .cmds = p.cmds, .runs = p.runs, .spans = p.spans, .held_cmds = held_cmds, .held_runs = held_runs, .held_spans = held_spans, .fieldset_runs = p.fieldset_runs, .units = p.units, .clips = p.clips, .ichain = p.ichain };
        }
    }
    var bg = Color.white;
    if (res.root) |root| {
        p.sc = root;
        // The viewport's scroll (the root element's scroll offset).
        const root_el: ?*const dom.Node = if (root.node) |n| (if (n.isElement()) n else null) else null;
        if (root_el) |re| try p.add(.{ .push_transform = .{ .m = translation(-re.data.element.scroll_x, -re.data.element.scroll_y), .scroller = re } });
        bg = try p.paintCanvas(root);
        try p.paintStackingContext(root, true);
        if (root_el != null) try p.add(.pop_transform);
    }
    if (p.old != null) {
        dl.reuse_stats.builds += 1;
        dl.reuse_stats.cmds += p.cmds.items.len;
    }
    // (Room for updates.)
    try p.cmds.ensureUnusedCapacity(grow, p.cmds.items.len / 8 + 16);
    try p.runs.ensureUnusedCapacity(grow, p.runs.items.len / 8 + 16);
    var fieldset_runs: std.ArrayList(u32) = .empty;
    errdefer fieldset_runs.deinit(arena);
    try fieldset_runs.appendSlice(arena, p.fieldset_runs.items);
    const l: DisplayList = .{ .commands = p.cmds.items, .capacity = p.cmds.capacity, .width = p.doc_w, .height = p.doc_h, .background = bg, .id = p.list_id, .canvas_source = p.canvas_source, .runs = p.runs, .fieldset_runs = fieldset_runs, .units = try arena.dupe(*Box, p.units.items), .spans = p.spans.items };
    done = true;
    return l;
}

pub const Painter = struct {
    arena: Allocator,
    /// The growing lists (cmds, runs, clips...): the arena, or when
    /// building a general allocator (copied into the arena at the end).
    grow: Allocator,
    text: text_mod.TextBackend,
    images: ?text_mod.ImageBackend,
    doc_w: f32,
    doc_h: f32,
    vp_w: f32,
    vp_h: f32,
    cmds: std.ArrayList(Command) = .empty,
    /// The stacking context (or atomically painted box) being painted.
    sc: *Box,
    /// Boxes whose overflow clip is currently pushed within `sc` (innermost last).
    clips: std.ArrayList(*Box) = .empty,
    /// The box whose background was propagated to the canvas.
    canvas_source: ?*Box = null,
    /// The color scheme of the control being painted is dark.
    current_dark: bool = false,
    /// The list's id and the index of its first command produced here
    /// (for the boxes' paint ranges).
    list_id: u32 = 0,
    base: u32 = 0,
    /// Runs recorded, and units painted (when building).
    runs: std.ArrayList(Run) = .empty,
    fieldset_runs: std.ArrayList(u32) = .empty,
    units: std.ArrayList(*Box) = .empty,
    /// Painting event sequence: the last value, the increment and (when
    /// painting a part again) the part's end, which must not be reached.
    seq: u64 = 0,
    seq_inc: u64 = seq_step,
    seq_limit: u64 = std.math.maxInt(u64),
    seq_overflow: bool = false,
    /// The unit being painted again (update()).
    again_unit: ?*Box = null,
    /// Builds: what subtrees paint is recorded (spans)...
    record: bool = false,
    spans: std.ArrayList(Span) = .empty,
    /// ... and copied from this list when they are the same.
    old: ?*const DisplayList = null,
    /// The layout's generation (Box.gen: built anew by it).
    gen: u32 = 0,
    /// Painted so far that depends on more than the subtree painting it
    /// (on its ancestors, the viewport, the focus): a part painting any
    /// isn't recorded as one to copy.
    taint: u32 = 0,
    /// The inline phase: the clipping boxes of the containing block chain
    /// of the box whose children are being painted (`ichain_ok`: known).
    ichain: std.ArrayList(*Box) = .empty,
    ichain_base: u32 = 0,
    ichain_ok: bool = false,
    /// The last clips recorded for a run (runs share them), and the last
    /// ones copied runs were given in place of others.
    last_clips: []const *Box = &.{},
    remap_from: []const *Box = &.{},
    remap_to: []const *Box = &.{},

    fn nextSeq(p: *Painter) u64 {
        p.seq += p.seq_inc;
        if (p.seq >= p.seq_limit) p.seq_overflow = true;
        return p.seq;
    }

    pub fn index(p: *const Painter) u32 {
        return p.base + @as(u32, @intCast(p.cmds.items.len));
    }

    /// The state a run starts in.
    const RunStart = struct { start: u32, clips: []const *Box, seq: u64 };

    pub fn beginRun(p: *Painter) !RunStart {
        return .{ .start = p.index(), .clips = try p.clipsNow(), .seq = p.nextSeq() };
    }

    /// The clips pushed, as a run keeps them (shared with the run before
    /// when the same).
    fn clipsNow(p: *Painter) ![]const *Box {
        if (!std.mem.eql(*Box, p.last_clips, p.clips.items)) p.last_clips = try p.arena.dupe(*Box, p.clips.items);
        return p.last_clips;
    }

    fn endRun(p: *Painter, rs: RunStart, kind: @FieldType(Run, "kind"), b: *Box, aux: ?*Box) !void {
        try p.endRunAt(rs, kind, b, aux, .{ rs.seq, p.nextSeq() });
    }

    pub fn endRunAt(p: *Painter, rs: RunStart, kind: @FieldType(Run, "kind"), b: *Box, aux: ?*Box, seq: [2]u64) !void {
        const next: u32 = if (b.run_list == p.list_id) b.run_head else 0;
        try p.runs.append(p.grow, .{ .kind = kind, .box = b, .aux = aux, .start = rs.start, .end = p.index(), .sc = p.sc, .clips = rs.clips, .next = next, .seq = seq });
        b.run_list = p.list_id;
        b.run_head = @intCast(p.runs.items.len);
        if (kind == .decorations and b.isTag(.fieldset)) try p.fieldset_runs.append(p.grow, @intCast(p.runs.items.len - 1));
    }

    pub fn paintDecorations(p: *Painter, b: *Box) Allocator.Error!void {
        const rs = try p.beginRun();
        try p.paintDecorationsRaw(b);
        try p.endRun(rs, .decorations, b, null);
    }

    pub fn paintOutline(p: *Painter, b: *Box) !void {
        const rs = try p.beginRun();
        try p.paintOutlineRaw(b);
        // The clips pushed for it are left as they were found: an outline
        // that comes or goes (a focus ring) changes nothing for what is
        // painted after it, so its run can be painted again by itself
        // (updateDamage()).
        try p.restoreClips(rs.clips);
        try p.endRun(rs, .outline, b, null);
    }

    /// Pops and pushes clips until the ones pushed are `want` (as they
    /// were at some point of this stacking context's painting).
    pub fn restoreClips(p: *Painter, want: []const *Box) !void {
        var k: usize = 0;
        while (k < p.clips.items.len and k < want.len and p.clips.items[k] == want[k]) k += 1;
        if (k == p.clips.items.len and k == want.len) return;
        try p.popClipsTo(k);
        for (want[k..]) |cb| {
            try p.add(.{ .push_clip = .{ .rrect = overflowClipRect(cb) } });
            if (scrollerNode(cb)) |sn| try p.add(.{ .push_transform = scrollTransform(sn) });
            try p.clips.append(p.grow, cb);
        }
    }

    pub fn paintMarker(p: *Painter, m: *Box, li: *Box) !void {
        const rs = try p.beginRun();
        try p.paintMarkerRaw(m, li);
        try p.endRun(rs, .marker, m, li);
    }

    pub fn paintReplaced(p: *Painter, b: *Box) !void {
        const rs = try p.beginRun();
        try p.paintReplacedRaw(b);
        try p.endRun(rs, .replaced, b, null);
    }

    pub fn paintIfc(p: *Painter, container: *Box, ifc: *inline_mod.InlineLayout, root: *Box) Allocator.Error!void {
        if (root != container) return p.paintIfcRaw(container, ifc, root);
        const rs = try p.beginRun();
        try p.paintIfcRaw(container, ifc, root);
        try p.endRun(rs, .ifc, container, null);
    }

    pub fn add(p: *Painter, c: Command) !void {
        var cmd = c;
        if (cmd == .control) cmd.control.dark = p.current_dark;
        try p.cmds.append(p.grow, cmd);
    }

    // ------------------------------------------------------------------
    // Stacking contexts

    fn isFlexOrGridItem(b: *const Box) bool {
        const parent = b.parent orelse return false;
        return parent.style.display.isFlex() or parent.style.display.isGrid();
    }

    pub fn isStackingContext(b: *const Box) bool {
        if (b.kind == .text or b.kind == .marker or b.kind == .line_break or b.kind == .word_break) return false;
        return b.parent == null or b.top_layer or b.style.isStackingContext(false, isFlexOrGridItem(b));
    }

    pub fn isPositioned(b: *const Box) bool {
        if (b.kind == .text or b.kind == .marker or b.kind == .line_break or b.kind == .word_break) return false;
        return b.style.position != .static;
    }

    fn zIndex(b: *const Box) i32 {
        if (b.style.position == .static and !isFlexOrGridItem(b)) return 0;
        return b.style.z_index orelse 0;
    }

    pub fn isAtomicInline(b: *const Box) bool {
        return b.inline_level and b.kind != .inline_box and b.kind != .text;
    }

    const Lists = struct {
        neg: std.ArrayList(*Box) = .empty,
        zero: std.ArrayList(*Box) = .empty,
        pos: std.ArrayList(*Box) = .empty,
    };

    /// Collects the child stacking contexts and positioned boxes that the
    /// stacking context being painted is responsible for.
    fn collect(p: *Painter, b: *Box, lists: *Lists) Allocator.Error!void {
        if (skipsContents(b)) return;
        var c = b.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            if (ch.hidden_content or ch.kind == .text or ch.kind == .line_break or ch.kind == .word_break or ch.kind == .marker) continue;
            // (Painted after everything: see paintStackingContext.)
            if (ch.top_layer) continue;
            if (isStackingContext(ch)) {
                const z = zIndex(ch);
                const list = if (z < 0) &lists.neg else if (z > 0) &lists.pos else &lists.zero;
                try list.append(p.arena, ch);
                continue;
            }
            if (isPositioned(ch)) try lists.zero.append(p.arena, ch);
            if (p.record and spanWorthy(ch)) {
                // (A subtree reused by the layout holds the same.)
                if (p.oldSpan(ch)) |s| if (s.has_collected and ch.gen != p.gen) {
                    try lists.neg.appendSlice(p.arena, s.collected[0]);
                    try lists.zero.appendSlice(p.arena, s.collected[1]);
                    try lists.pos.appendSlice(p.arena, s.collected[2]);
                    const ns_idx = try p.spanOf(ch);
                    const ns = &p.spans.items[ns_idx];
                    ns.collected = s.collected;
                    ns.has_collected = true;
                    continue;
                };
                const n0 = [3]usize{ lists.neg.items.len, lists.zero.items.len, lists.pos.items.len };
                try p.collect(ch, lists);
                const got: [3][]const *Box = .{ try p.dupeBoxes(lists.neg.items[n0[0]..]), try p.dupeBoxes(lists.zero.items[n0[1]..]), try p.dupeBoxes(lists.pos.items[n0[2]..]) };
                const ns_idx = try p.spanOf(ch);
                const ns = &p.spans.items[ns_idx];
                ns.collected = got;
                ns.has_collected = true;
                continue;
            }
            try p.collect(ch, lists);
        }
    }

    fn sortByZ(list: []*Box) void {
        std.mem.sort(*Box, list, {}, struct {
            fn lt(_: void, a: *Box, b: *Box) bool {
                return zIndex(a) < zIndex(b);
            }
        }.lt);
    }

    /// Paints a stacking context (`real`), or an element painted atomically
    /// as if it were one (floats, inline-blocks, positioned boxes without
    /// z-index), whose positioned descendants belong to the parent context.
    pub fn paintStackingContext(p: *Painter, b: *Box, real: bool) Allocator.Error!void {
        const start = p.index();
        // A unit painted again keeps its place in the sequence.
        const again = p.again_unit == b;
        p.again_unit = null;
        const seq0 = if (again) p.seq else p.nextSeq();
        if (!again and b.paint_list != p.list_id) try p.units.append(p.grow, b);
        defer {
            b.paint_list = p.list_id;
            b.paint_start = start;
            b.paint_end = p.index();
            b.paint_real = real;
            b.paint_seq = .{ seq0, if (again) p.seq_limit else p.nextSeq() };
        }
        // backface-visibility: hidden and turned away: not painted.
        if (b.style.rare.backface_visibility == .hidden and @import("../layout/geometry.zig").facesBackwards(b)) return;
        const saved_clips = p.clips;
        const saved_sc = p.sc;
        p.clips = .empty;
        p.sc = b;
        defer {
            p.clips = saved_clips;
            p.sc = saved_sc;
        }
        const s = b.style;
        var pushed_transform = false;
        var pushed_layer = false;
        var pushed_clip_path = false;
        if (b.parent != null and !(b.kind == .inline_box and !real)) {
            if (s.hasTransform()) {
                try p.add(.{ .push_transform = .{ .m = transformMatrix(b) } });
                pushed_transform = true;
            }
            if (try p.clipPathShape(b)) |shape| {
                try p.add(.{ .push_clip = shape });
                pushed_clip_path = true;
            }
            const has_mask = s.rare.mask_image.len > 1 or s.rare.mask_image[0] != .none;
            if (s.opacity < 1 or s.mix_blend_mode != .normal or s.rare.filter.len > 0 or s.rare.backdrop_filter.len > 0 or has_mask) {
                try p.add(.{ .push_layer = .{
                    .opacity = s.opacity,
                    .blend = s.mix_blend_mode,
                    .filters = try p.filters(s.rare.filter),
                    .backdrop = try p.filters(s.rare.backdrop_filter),
                    .backdrop_shape = if (s.rare.backdrop_filter.len > 0) borderRRect(b) else null,
                    .masks = if (has_mask) try p.maskLayers(b) else &.{},
                } });
                pushed_layer = true;
            }
        }

        if (b.kind == .inline_box) {
            try p.paintInlineBoxContext(b, real);
        } else {
            // 1. The element's own background and border.
            try p.paintDecorations(b);
            if (b.kind == .replaced) {
                try p.applyClipChain(b);
                try p.paintReplaced(b);
            }
            if (b.kind != .control and b.kind != .replaced) {
                var lists: Lists = .{};
                if (real) {
                    try p.collect(b, &lists);
                    sortByZ(lists.neg.items);
                    sortByZ(lists.pos.items);
                }
                // 2. Negative z-index stacking contexts.
                for (lists.neg.items) |c| try p.paintChildContext(c);
                // 3. In-flow block-level descendants.
                var floats: std.ArrayList(*Box) = .empty;
                try p.paintBlocks(b, &floats);
                // 4. Floats.
                for (floats.items) |f| try p.paintAtomic(f);
                // 5. Inline content (the clipping boxes of the containing
                // block chain followed down: this context's own).
                const saved_base = p.ichain_base;
                const saved_ok = p.ichain_ok;
                p.ichain_base = @intCast(p.ichain.items.len);
                p.ichain_ok = true;
                if (clipsContent(b)) try p.ichain.append(p.grow, b);
                try p.paintInline(b);
                p.ichain.shrinkRetainingCapacity(p.ichain_base);
                p.ichain_base = saved_base;
                p.ichain_ok = saved_ok;
                // 6. Positioned descendants with z-index auto/0, in tree order.
                for (lists.zero.items) |c| try p.paintChildContext(c);
                // 7. Positive z-index stacking contexts.
                for (lists.pos.items) |c| try p.paintChildContext(c);
            }
            // 8. Outlines.
            try p.paintOutlines(b);
            // The top layer, above everything (the root's last children).
            if (b.parent == null) {
                var tl = b.first_child;
                while (tl) |t| : (tl = t.next_sibling) if (t.top_layer) try p.paintChildContext(t);
            }
        }

        try p.popClipsTo(0);
        if (pushed_layer) try p.add(.pop_layer);
        if (pushed_clip_path) try p.add(.pop_clip);
        if (pushed_transform) try p.add(.pop_transform);
    }

    /// A positioned (or stacking-context) inline box: its fragments, the
    /// text inside it and its outline.
    fn paintInlineBoxContext(p: *Painter, b: *Box, _: bool) !void {
        const container = geometryContainer(b) orelse return;
        const ifc = container.ifc orelse return;
        try p.paintIfc(container, ifc, b);
        try p.paintOutlines(b);
    }

    fn paintChildContext(p: *Painter, c: *Box) Allocator.Error!void {
        try p.applyClipChain(cbParent(c));
        // Fixed to the viewport: the viewport's scroll undone.
        const fixed = viewportFixed(c);
        if (fixed) |root| {
            const e = &root.data.element;
            try p.add(.{ .push_transform = .{ .m = translation(e.scroll_x, e.scroll_y), .scroller = root, .fixed = true } });
        }
        // Sticky: moved with the scroll position.
        const sticky = c.style.position == .sticky and c.kind != .text and c.kind != .marker and c.parent != null;
        if (sticky) {
            const sh = bounds.stickyShift(c, p.vp_w, p.vp_h);
            try p.add(.{ .push_transform = .{ .m = translation(sh[0], sh[1]), .sticky = c } });
        }
        try p.paintStackingContext(c, isStackingContext(c));
        if (sticky) try p.add(.pop_transform);
        if (fixed != null) try p.add(.pop_transform);
    }

    /// The root element, for a box positioned relative to the viewport.
    fn viewportFixed(c: *const Box) ?*const dom.Node {
        if (c.style.position != .fixed or c.kind == .text or c.kind == .marker) return null;
        if (cbParent(@constCast(c)) != null) return null;
        var r: *const Box = c;
        while (r.parent) |x| r = x;
        const n = r.node orelse return null;
        return if (n.isElement()) n else null;
    }

    /// Paints a float or atomic inline atomically within the current context.
    pub fn paintAtomic(p: *Painter, b: *Box) Allocator.Error!void {
        try p.applyClipChain(cbParent(b));
        try p.paintStackingContext(b, false);
    }

    // ------------------------------------------------------------------
    // Clips

    /// The parent on the containing block chain.
    pub fn cbParent(b: *Box) ?*Box {
        if (b.style.position == .absolute or b.style.position == .fixed) {
            if (b.kind != .text and b.kind != .marker) {
                var a = b.parent;
                while (a) |x| : (a = x.parent) {
                    const st = x.style;
                    const fixed_cb = st.hasTransform() or st.rare.filter.len > 0 or st.contain.paint or st.contain.layout or st.rare.perspective != null;
                    if (b.style.position == .fixed) {
                        if (fixed_cb) return x;
                    } else if ((st.position != .static and x.kind != .text) or fixed_cb) return x;
                }
                return null;
            }
        }
        return b.parent;
    }

    pub fn clipsContent(b: *const Box) bool {
        if (b.kind == .inline_box or b.kind == .text) return false;
        const s = b.style;
        return s.overflow_x != .visible or s.overflow_y != .visible or s.contain.paint;
    }

    /// A box whose content scrolls (overflow auto, scroll or hidden),
    /// other than the root's (the viewport scrolls) and a body whose
    /// overflow goes to the viewport.
    pub fn isScrollContainer(b: *const Box) bool {
        if (b.kind == .inline_box or b.kind == .text or b.kind == .replaced or b.kind == .control) return false;
        const parent = b.parent orelse return false;
        const s = b.style;
        const scrolls = struct {
            fn f(o: v.Overflow) bool {
                return o == .auto or o == .scroll or o == .hidden;
            }
        }.f;
        if (!scrolls(s.overflow_x) and !scrolls(s.overflow_y)) return false;
        // (The body's overflow is the viewport's when the root's is visible.)
        if (b.isTag(.body) and parent.parent == null and parent.style.overflow_x == .visible and parent.style.overflow_y == .visible) return false;
        return true;
    }

    /// Makes the pushed clips match the clipping boxes on the containing
    /// block chain from `start` up to (and including) the current context.
    pub fn applyClipChain(p: *Painter, start: ?*Box) !void {
        var chain_buf: [64]*Box = undefined;
        var n: usize = 0;
        var cur = start;
        while (cur) |x| : (cur = cbParent(x)) {
            if (!isDescendantOrSelf(x, p.sc)) break;
            if (clipsContent(x) and n < chain_buf.len) {
                chain_buf[n] = x;
                n += 1;
            }
            if (x == p.sc) break;
        }
        std.mem.reverse(*Box, chain_buf[0..n]);
        var k: usize = 0;
        while (k < p.clips.items.len and k < n and p.clips.items[k] == chain_buf[k]) k += 1;
        try p.popClipsTo(k);
        for (chain_buf[k..n]) |cb| {
            try p.add(.{ .push_clip = .{ .rrect = overflowClipRect(cb) } });
            if (scrollerNode(cb)) |sn| try p.add(.{ .push_transform = scrollTransform(sn) });
            try p.clips.append(p.grow, cb);
        }
    }

    fn popClipsTo(p: *Painter, n: usize) !void {
        while (p.clips.items.len > n) {
            const cb = p.clips.pop().?;
            if (scrollerNode(cb) != null) try p.add(.pop_transform);
            try p.add(.pop_clip);
        }
    }

    /// The element whose box scrolls its content (a scroll container
    /// other than the root's, which the viewport's scroll covers).
    fn scrollerNode(b: *const Box) ?*const dom.Node {
        if (!isScrollContainer(b)) return null;
        return b.node;
    }

    fn scrollTransform(n: *const dom.Node) Transform {
        const e = &n.data.element;
        return .{ .m = translation(-e.scroll_x, -e.scroll_y), .scroller = n };
    }

    // (painter_phases.zig)
    pub const copyPart = painter_phases.copyPart;
    pub const dupeBoxes = painter_phases.dupeBoxes;
    pub const endPart = painter_phases.endPart;
    pub const mark = painter_phases.mark;
    pub const oldSpan = painter_phases.oldSpan;
    pub const paintBlocks = painter_phases.paintBlocks;
    pub const paintChildOutlines = painter_phases.paintChildOutlines;
    pub const paintIfcRaw = painter_phases.paintIfcRaw;
    pub const paintInline = painter_phases.paintInline;
    pub const paintInlineChild = painter_phases.paintInlineChild;
    pub const paintOutlines = painter_phases.paintOutlines;
    pub const remapClips = painter_phases.remapClips;
    pub const sameSubtree = painter_phases.sameSubtree;
    pub const skipsContents = painter_phases.skipsContents;
    pub const spanOf = painter_phases.spanOf;
    pub const spanWorthy = painter_phases.spanWorthy;

    // (painter_geometry.zig)
    pub const borderRRect = painter_geometry.borderRRect;
    pub const borderRect = painter_geometry.borderRect;
    pub const boxRRect = painter_geometry.boxRRect;
    pub const clipPathShape = painter_geometry.clipPathShape;
    pub const contentRRect = painter_geometry.contentRRect;
    pub const filters = painter_geometry.filters;
    pub const insetRRect = painter_geometry.insetRRect;
    pub const isDescendantOrSelf = painter_geometry.isDescendantOrSelf;
    pub const outerRadii = painter_geometry.outerRadii;
    pub const overflowClipRect = painter_geometry.overflowClipRect;
    pub const paddingRRect = painter_geometry.paddingRRect;
    pub const posOffset = painter_geometry.posOffset;
    pub const posPoint = painter_geometry.posPoint;
    pub const transformMatrix = painter_geometry.transformMatrix;

    // (painter_decorations.zig)
    pub const geometryContainer = painter_decorations.geometryContainer;
    pub const gradientStops = painter_decorations.gradientStops;
    pub const imageSize = painter_decorations.imageSize;
    pub const maskLayers = painter_decorations.maskLayers;
    pub const paintBackground = painter_decorations.paintBackground;
    pub const paintBorder = painter_decorations.paintBorder;
    pub const paintBorderImage = painter_decorations.paintBorderImage;
    pub const paintCanvas = painter_decorations.paintCanvas;
    pub const paintCollapsed = painter_decorations.paintCollapsed;
    pub const paintColumnRules = painter_decorations.paintColumnRules;
    pub const paintDecorationsRaw = painter_decorations.paintDecorationsRaw;
    pub const paintInlineDecorations = painter_decorations.paintInlineDecorations;
    pub const paintLayer = painter_decorations.paintLayer;
    pub const paintOutlineRaw = painter_decorations.paintOutlineRaw;
    pub const paintShadows = painter_decorations.paintShadows;
    pub const resolveGradient = painter_decorations.resolveGradient;
    pub const tilingFor = painter_decorations.tilingFor;
    pub const visible = painter_decorations.visible;

    // (painter_content.zig)
    pub const collectTextRuns = painter_content.collectTextRuns;
    pub const controlText = painter_content.controlText;
    pub const paintControl = painter_content.paintControl;
    pub const paintFieldText = painter_content.paintFieldText;
    pub const paintFileButton = painter_content.paintFileButton;
    pub const paintListBoxOptions = painter_content.paintListBoxOptions;
    pub const paintMarkerRaw = painter_content.paintMarkerRaw;
    pub const paintReplacedRaw = painter_content.paintReplacedRaw;
    pub const paintText = painter_content.paintText;
    pub const textRuns = painter_content.textRuns;
    pub const textareaText = painter_content.textareaText;
};
