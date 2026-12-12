//! Updating a display list in place: painting again the parts of the
//! boxes that changed (paint-only style changes, relayouts that moved
//! nothing).

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const diff = @import("../style/diff.zig");
const text_mod = @import("../text.zig");
const unit = @import("../layout/unit.zig");
const box_mod = @import("../layout/box.zig");
const Box = box_mod.Box;
const layout = @import("../layout/layout.zig");
const bounds = @import("bounds.zig");
const dl = @import("display_list.zig");
const painter = @import("painter.zig");
const Command = dl.Command;
const Damage = dl.Damage;
const DisplayList = dl.DisplayList;
const Matrix = dl.Matrix;
const Painter = painter.Painter;
const Run = dl.Run;
const sameGeometry = dl.sameGeometry;

/// Updates `list` (built from `res`) after the styles of the boxes
/// `changed` changed in paint-only ways (layout.restyle.applyPaintOnly):
/// the parts of the list painting them, and what depends on them
/// (decorations of descendants' text, legends' backdrop), are painted
/// again in place: the boxes' own runs (decorations, inline content,
/// outlines...) or the units (stacking contexts, positioned boxes, floats,
/// atomic inlines) painting them. False (list unchanged or partly updated)
/// when that isn't possible: build the list again.
pub fn update(arena: Allocator, list: *DisplayList, res: *const layout.LayoutResult, text: text_mod.TextBackend, changed: []const *Box) !bool {
    return updateDamage(arena, list, res, text, changed, null);
}

/// update(), appending the parts replaced to `damage` (for redrawing only
/// what changed).
pub fn updateDamage(arena: Allocator, list: *DisplayList, res: *const layout.LayoutResult, text: text_mod.TextBackend, changed: []const *Box, damage: ?*std.ArrayList(Damage)) !bool {
    layout.resolvePositions(res);
    var parts: std.ArrayList(UpdatePart) = .empty;
    errdefer parts.deinit(arena);
    if (!try collectUpdateParts(arena, list, changed, &parts)) return false;
    // In painting order; a part nested in another is painted with it.
    std.mem.sort(UpdatePart, parts.items, {}, struct {
        fn lt(_: void, a: UpdatePart, b: UpdatePart) bool {
            return a.seq[0] < b.seq[0];
        }
    }.lt);
    var top: std.ArrayList(UpdatePart) = .empty;
    errdefer top.deinit(arena);
    for (parts.items) |part| {
        if (top.items.len > 0 and part.seq[1] <= top.items[top.items.len - 1].seq[1]) continue;
        try top.append(arena, part);
    }
    // Paint them again (at their new positions: earlier parts can change
    // the number of commands), with the runs inside them recorded anew.
    list.modified = true;
    const done = try arena.alloc(UpdateDone, top.items.len);
    errdefer arena.free(done);
    const first_new_run: u32 = @intCast(list.runs.items.len);
    const shift = try repaintParts(arena, list, res, text, top.items, done) orelse return false;
    if (damage) |out| try appendPartDamage(arena, list, done, out, res.viewport.height);
    try replaceParts(arena, list, top.items, done, shift, first_new_run);
    return true;
}

/// A part of a list that update() paints again: a run or a unit.
const UpdatePart = struct { start: u32, end: u32, seq: [2]u64, run: ?u32, unit: ?*Box };

/// A part painted again: its new commands, how many more (or fewer)
/// there are than before, and where they start.
const UpdateDone = struct { part: UpdatePart, cmds: []Command, delta: i64, new_start: u32 };

/// Finding the parts of a list that paint a box (see collectUpdateParts()).
const part_walk = struct {
    fn unitOf(b: *Box, lid: u32) ?*Box {
        var u: ?*Box = b;
        while (u) |y| : (u = y.parent) if (y.paint_list == lid) return y;
        return null;
    }
    fn addUnit(ps: *std.ArrayList(UpdatePart), a: Allocator, u: *Box) !bool {
        if (u.parent == null) return false;
        try ps.append(a, .{ .start = u.paint_start, .end = u.paint_end, .seq = u.paint_seq, .run = null, .unit = u });
        return true;
    }
    fn addRun(ps: *std.ArrayList(UpdatePart), a: Allocator, l: *const DisplayList, ri: u32) !void {
        const run = l.runs.items[ri];
        if (run.dead) return;
        try ps.append(a, .{ .start = run.start, .end = run.end, .seq = run.seq, .run = ri, .unit = null });
    }
    fn addRuns(ps: *std.ArrayList(UpdatePart), a: Allocator, l: *const DisplayList, b: *Box) !usize {
        if (b.run_list != l.id) return 0;
        var n: usize = 0;
        // (Dead runs are unlinked on the way: a box painted again by
        // every update would walk all its earlier runs each time.)
        var link: *u32 = &b.run_head;
        while (link.* != 0) {
            const run = &l.runs.items[link.* - 1];
            if (run.dead) {
                link.* = run.next;
                continue;
            }
            try addRun(ps, a, l, link.* - 1);
            n += 1;
            link = &run.next;
        }
        return n;
    }
    /// Everything painted for the subtree of `b` (runs and units).
    fn addSubtree(ps: *std.ArrayList(UpdatePart), a: Allocator, l: *const DisplayList, b: *Box) !void {
        var c = b.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            if (ch.paint_list == l.id) _ = try addUnit(ps, a, ch);
            _ = try addRuns(ps, a, l, ch);
            try addSubtree(ps, a, l, ch);
        }
        if (b.marker) |m| _ = try addRuns(ps, a, l, m);
    }
    /// The runs of the cells of `table` with a border from `src`.
    fn addCells(ps: *std.ArrayList(UpdatePart), a: Allocator, l: *const DisplayList, b: *Box, src: *const Box) !void {
        var c = b.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            if (ch.kind == .table_cell) {
                const sides = ch.collapsed orelse continue;
                const uses = for (sides) |sd| {
                    if (sd.src == src) break true;
                } else false;
                if (!uses) continue;
                if (ch.paint_list == l.id) _ = try addUnit(ps, a, ch);
                _ = try addRuns(ps, a, l, ch);
            } else if (ch.kind != .table) try addCells(ps, a, l, ch, src);
        }
    }
    fn isDescendant(d: *const Box, anc: *const Box) bool {
        var x: ?*const Box = d.parent;
        while (x) |y| : (x = y.parent) if (y == anc) return true;
        return false;
    }
};

/// Damage of the parts painted again, appended to `out`.
fn appendPartDamage(arena: Allocator, list: *const DisplayList, done: []const UpdateDone, out: *std.ArrayList(Damage), viewport_h: f32) !void {
    for (done) |d| {
        const same = d.cmds.len == d.part.end - d.part.start and for (d.cmds, list.commands[d.part.start..d.part.end]) |x, y| {
            if (!sameGeometry(x, y)) break false;
        } else true;
        // (The old commands are still in the list.)
        const sm: ?Matrix = if (d.part.unit) |u| bounds.unitMatrix(u, viewport_h) else bounds.runMatrix(list.runs.items[d.part.run.?], viewport_h);
        var acc: bounds.Acc = .{};
        if (bounds.ofCommands(list.commands[d.part.start..d.part.end], sm)) |r| acc.add(r);
        if (!same) if (bounds.ofCommands(d.cmds, sm)) |r| acc.add(r);
        // Inside a filtered box (its layer is pushed outside the part): a
        // blur or a shadow spreads what changed past its bounds, in the
        // layer's own way. Everything, then.
        var filtered = false;
        var fb: ?*const Box = if (d.part.unit) |u| u.parent else list.runs.items[d.part.run.?].box;
        while (fb) |x| : (fb = x.parent) if (x.style.rare.filter.len > 0) {
            filtered = true;
            break;
        };
        if (filtered) acc.add(.{ .x = 0, .y = 0, .w = list.width, .h = list.height });
        try out.append(arena, .{ .old_start = d.part.start, .old_end = d.part.end, .new_start = d.new_start, .new_end = d.new_start + @as(u32, @intCast(d.cmds.len)), .same_geometry = same, .rect = acc.rect() });
    }
}

/// What paints the boxes `changed` in `list`, appended to `parts`. False
/// when that isn't known (build the list again).
fn collectUpdateParts(arena: Allocator, list: *const DisplayList, changed: []const *Box, parts: *std.ArrayList(UpdatePart)) !bool {
    const id = list.id;
    for (changed) |x| {
        // The canvas background, or painted by the root context.
        // (Also <body> under the root: its background may become the
        // canvas's.)
        if (x == list.canvas_source or x.parent == null) return false;
        if (x.isTag(.body) and x.parent.?.parent == null) return false;
        if (x.paint_list == id) {
            // A unit: painted again as such (unless what it is changed).
            if (x.paint_real != Painter.isStackingContext(x)) return false;
            if (!try part_walk.addUnit(parts, arena, x)) return false;
        } else if (Painter.isStackingContext(x)) {
            // Became a stacking context.
            return false;
        } else {
            var found = try part_walk.addRuns(parts, arena, list, x);
            // Inline content is painted with its formatting context.
            if (x.kind == .text or x.kind == .inline_box or x.kind == .line_break or x.kind == .word_break or x.kind == .marker) {
                if (Painter.geometryContainer(x)) |cont| {
                    found += try part_walk.addRuns(parts, arena, list, cont);
                    // Inside a positioned inline box: painted by its unit.
                    if (part_walk.unitOf(x, id)) |u| if (part_walk.isDescendant(u, cont)) {
                        if (!try part_walk.addUnit(parts, arena, u)) return false;
                    };
                }
            }
            if (found == 0) {
                // Painted within a unit only (or not at all): the unit.
                const u = part_walk.unitOf(x, id) orelse return false;
                if (!try part_walk.addUnit(parts, arena, u)) return false;
            }
        }
        // Text decorations of descendants' text come from x.
        if (x.style.text_decoration_line.any()) try part_walk.addSubtree(parts, arena, list, x);
        // Collapsed table borders: cells paint the colors of their
        // neighbours, rows, groups and table.
        if (x.style.border_collapse == .collapse) {
            var t: ?*Box = x;
            while (t) |y| : (t = y.parent) if (y.kind == .table) break;
            if (t) |table| try part_walk.addCells(parts, arena, list, table, x);
        }
        // Legends' backdrop is an ancestor's background.
        for (list.fieldset_runs.items) |ri| {
            if (part_walk.isDescendant(list.runs.items[ri].box, x)) try part_walk.addRun(parts, arena, list, ri);
        }
    }
    return true;
}

/// Paints the parts `top` of `list` again, into `done`. Returns how many
/// more commands there are in all (fewer: negative), or null when the list
/// has to be built again.
fn repaintParts(arena: Allocator, list: *DisplayList, res: *const layout.LayoutResult, text: text_mod.TextBackend, top: []const UpdatePart, done: []UpdateDone) !?i64 {
    const id = list.id;
    var shift: i64 = 0;
    for (top, done) |part, *d| {
        var p: Painter = .{
            .arena = arena,
            .grow = arena,
            .text = text,
            .images = res.images,
            .doc_w = list.width,
            .doc_h = list.height,
            .vp_w = res.viewport.width,
            .vp_h = res.viewport.height,
            // zlinter-disable-next-line no_undefined - set below from the part's unit or run, before painting
            .sc = undefined,
            .list_id = id,
            .base = @intCast(@as(i64, part.start) + shift),
            .canvas_source = list.canvas_source,
            .runs = list.runs,
            .fieldset_runs = list.fieldset_runs,
            .seq = part.seq[0],
            .seq_inc = 1,
            .seq_limit = part.seq[1],
        };
        if (part.unit) |u| {
            p.sc = u;
            p.again_unit = u;
            try p.paintStackingContext(u, u.paint_real);
        } else {
            const run = list.runs.items[part.run.?];
            p.sc = run.sc;
            try p.clips.appendSlice(p.grow, run.clips);
            const rs = try p.beginRun();
            switch (run.kind) {
                .decorations => try p.paintDecorationsRaw(run.box),
                .ifc => try p.paintIfcRaw(run.box, run.box.ifc.?, run.box),
                .outline => {
                    try p.paintOutlineRaw(run.box);
                    try p.restoreClips(rs.clips);
                },
                .marker => try p.paintMarkerRaw(run.box, run.aux.?),
                .replaced => try p.paintReplacedRaw(run.box),
            }
            try p.endRunAt(rs, run.kind, run.box, run.aux, part.seq);
            // What it leaves of the clips pushed, for the commands after it:
            // as the commands it replaces did (what follows was painted
            // with them pushed, or without). (Outlines leave them as they
            // find them.)
            const leaves = !std.mem.eql(*Box, p.clips.items, rs.clips);
            var depth: i32 = 0;
            var low: i32 = 0;
            for (list.commands[part.start..part.end]) |c| switch (c) {
                .push_clip => depth += 1,
                .pop_clip => {
                    depth -= 1;
                    low = @min(low, depth);
                },
                else => {},
            };
            if (run.kind != .outline and leaves != (depth != 0 or low < 0)) {
                list.runs = p.runs;
                list.fieldset_runs = p.fieldset_runs;
                return null;
            }
        }
        list.runs = p.runs;
        list.fieldset_runs = p.fieldset_runs;
        // No room left in the sequence for its events, or new units: build
        // again.
        if (p.seq_overflow or p.units.items.len > 0) return null;
        d.* = .{ .part = part, .cmds = p.cmds.items, .delta = @as(i64, @intCast(p.cmds.items.len)) - @as(i64, part.end - part.start), .new_start = p.base };
        shift += d.delta;
    }
    return shift;
}

/// Puts the commands painted again (`done`, for the parts `top`) in place
/// of those they replace, and moves the positions of the runs and units
/// after them. The runs from `first_new_run` on were recorded for the
/// parts.
fn replaceParts(arena: Allocator, list: *DisplayList, top: []const UpdatePart, done: []const UpdateDone, shift: i64, first_new_run: u32) !void {
    // The commands.
    const same_sizes = for (done) |d| {
        if (d.delta != 0) break false;
    } else true;
    // (Otherwise in the pass that moves the runs' positions below: one walk
    // over the runs.)
    if (same_sizes) for (list.runs.items[0..first_new_run]) |*run| {
        if (!run.dead and insidePart(top, run)) run.dead = true;
    };
    if (same_sizes) {
        for (done) |d| @memcpy(list.commands[d.part.start..d.part.end], d.cmds);
    } else {
        const len: usize = @intCast(@as(i64, @intCast(list.commands.len)) + shift);
        // (The parts are in sequence order, their ends too: the changes
        // before a position are those of the first so many parts.)
        const sums = try arena.alloc(i64, done.len + 1);
        sums[0] = 0;
        for (done, 0..) |d, k| sums[k + 1] = sums[k] + d.delta;
        if (len <= list.capacity) {
            // In place: the commands kept between the parts move by the
            // changes before them, those that move left from the first
            // (into room already left), then those that move right from
            // the last; what doesn't move (parts whose changes cancel out:
            // a row's buttons hidden, the next row's shown) stays.
            const old_len = list.commands.len;
            const all = list.commands.ptr[0..list.capacity];
            for (0..done.len + 1) |k| {
                if (sums[k] >= 0) continue;
                const seg = keptSegment(done, k, old_len);
                const to: usize = @intCast(@as(i64, @intCast(seg[0])) + sums[k]);
                std.mem.copyForwards(Command, all[to..][0 .. seg[1] - seg[0]], all[seg[0]..seg[1]]);
            }
            var k = done.len + 1;
            while (k > 0) {
                k -= 1;
                if (sums[k] <= 0) continue;
                const seg = keptSegment(done, k, old_len);
                const to: usize = @intCast(@as(i64, @intCast(seg[0])) + sums[k]);
                std.mem.copyBackwards(Command, all[to..][0 .. seg[1] - seg[0]], all[seg[0]..seg[1]]);
            }
            for (done) |d| @memcpy(all[d.new_start..][0..d.cmds.len], d.cmds);
            list.commands = all[0..len];
        } else {
            // (With room for later growth.)
            const cap = len + len / 4 + 16;
            const all = try arena.alloc(Command, cap);
            const out = all[0..len];
            var src: usize = 0;
            var dst: usize = 0;
            for (done) |d| {
                const keep = d.part.start - src;
                @memcpy(out[dst..][0..keep], list.commands[src..d.part.start]);
                dst += keep;
                @memcpy(out[dst..][0..d.cmds.len], d.cmds);
                dst += d.cmds.len;
                src = d.part.end;
            }
            @memcpy(out[dst..], list.commands[src..]);
            list.commands = out;
            list.capacity = cap;
        }
        // Positions after (or around) the parts move: by the changes of the
        // parts that ended before (sequence order).
        // (The parts are in order of their beginnings and of their ends:
        // found by bisection, their changes summed up front.)
        const sh: PartShift = .{ .ds = done, .sums = sums };
        for (list.runs.items[0..first_new_run]) |*run| {
            if (run.dead) continue;
            if (insidePart(top, run)) {
                run.dead = true;
                continue;
            }
            run.start = @intCast(@as(i64, run.start) + sh.before(run.seq[0]));
            run.end = @intCast(@as(i64, run.end) + sh.before(run.seq[1]));
        }
        for (list.units) |u| {
            // Units painted again have their new positions.
            if (sh.inside(u.paint_seq[0])) continue;
            u.paint_start = @intCast(@as(i64, u.paint_start) + sh.before(u.paint_seq[0]));
            u.paint_end = @intCast(@as(i64, u.paint_end) + sh.before(u.paint_seq[1]));
        }
    }
}

/// Whether `run` is inside one of the parts `ps` (in sequence order, apart).
fn insidePart(ps: []const UpdatePart, run: *const Run) bool {
    if (ps.len <= 4) {
        // (A part or two, as for a hover or a keystroke: the run
        // against each.)
        for (ps) |p| if (p.seq[0] <= run.seq[0] and run.seq[1] <= p.seq[1]) return true;
        return false;
    }
    var lo: usize = 0;
    var hi: usize = ps.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (ps[mid].seq[0] <= run.seq[0]) lo = mid + 1 else hi = mid;
    }
    return lo > 0 and run.seq[1] <= ps[lo - 1].seq[1];
}

/// The commands kept between the parts painted again: before part `k`
/// (after part `k - 1`); `end`: the end of the list.
fn keptSegment(ds: []const UpdateDone, k: usize, end: usize) [2]usize {
    return .{ if (k == 0) 0 else ds[k - 1].part.end, if (k == ds.len) end else ds[k].part.start };
}

/// How far positions move after update() painted parts again (`ds`, with
/// their changes summed up front in `sums`).
const PartShift = struct {
    ds: []const UpdateDone,
    sums: []const i64,
    /// The changes of the parts that ended at or before `seq`.
    fn before(s: @This(), seq: u64) i64 {
        var lo: usize = 0;
        var hi: usize = s.ds.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (s.ds[mid].part.seq[1] <= seq) lo = mid + 1 else hi = mid;
        }
        return s.sums[lo];
    }
    /// Whether `seq` is inside a part.
    fn inside(s: @This(), seq: u64) bool {
        var lo: usize = 0;
        var hi: usize = s.ds.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (s.ds[mid].part.seq[0] <= seq) lo = mid + 1 else hi = mid;
        }
        return lo > 0 and seq <= s.ds[lo - 1].part.seq[1];
    }
};
fn no(line: u32) bool {
    if (dl.debug_why) std.log.info("list update after relayout: gave up at list_update.zig:{d}", .{line});
    return false;
}

/// The walk of updateRelayout() over the boxes built anew, pairing each
/// with the previous box in its place.
const RelayoutWalk = struct {
    scratch: Allocator,
    g: u32,
    /// The list's id.
    id: u32,
    prev: *const @FieldType(layout.LayoutResult, "boxes"),
    /// Anonymous wrapper built anew -> the previous one in its place.
    anon: std.AutoHashMapUnmanaged(*Box, *Box) = .empty,
    /// Previous box -> the box built in its place.
    pairs: std.AutoHashMapUnmanaged(*Box, *Box) = .empty,
    changed: std.ArrayList(*Box) = .empty,

    fn sameEdges(a: unit.Edges, b: unit.Edges) bool {
        return a.top == b.top and a.right == b.right and a.bottom == b.bottom and a.left == b.left;
    }

    /// A box built anew: false when it doesn't stand for a previous one.
    fn visit(w: *@This(), b: *Box, old_given: ?*Box) Allocator.Error!bool {
        switch (b.kind) {
            // (Painted with their container's inline content.)
            .text, .line_break, .word_break => return true,
            .marker, .table, .table_section, .table_row, .table_cell, .table_caption, .table_column_group, .table_column => return no(@src().line),
            .block_flow, .inline_box, .replaced, .control => {},
        }
        // The previous box: of the same node, or for an anonymous
        // wrapper of inline content the wrapper that was in its place.
        const o = old_given orelse blk: {
            if (b.anonymous) {
                if (b.node != null or b.kind != .block_flow) return no(@src().line);
                break :blk w.anon.get(b) orelse return no(@src().line);
            }
            const n = b.node orelse return no(@src().line);
            break :blk w.prev.get(n) orelse return no(@src().line);
        };
        if (o == b or o.gen == w.g or o.node != b.node or o.anonymous != b.anonymous or o.kind != b.kind) return no(@src().line);
        // (In the same place in the tree: its parent's previous box
        // was the previous box's parent.)
        if (o.parent) |op| {
            const np = w.pairs.get(op) orelse return no(@src().line);
            if (np != b.parent) return no(@src().line);
        } else if (b.parent != null) return no(@src().line);
        if (b.marker != null or o.marker != null or b.collapsed != null or o.collapsed != null) return no(@src().line);
        // (The list's translation for a sticky box names the box.)
        if (b.style.position == .sticky or o.style.position == .sticky) return no(@src().line);
        if (b.first_line_style != null or o.first_line_style != null or b.is_first_letter or o.is_first_letter) return no(@src().line);
        if (b.inline_level != o.inline_level or b.laid_out != o.laid_out or b.hidden_content != o.hidden_content or b.top_layer != o.top_layer) return no(@src().line);
        if (b.children_inline != o.children_inline or (b.ifc == null) != (o.ifc == null) or b.control != o.control or b.has_block_children != o.has_block_children or b.wm_root != o.wm_root) return no(@src().line);
        // Where it was, as large as it was. (Inline boxes and atomic
        // inlines, an inline-block sized by its text: laid out with their
        // container's inline content, which is painted again with them;
        // the container is where and as large as it was, and what was
        // reused beside or inside them hasn't moved.)
        if (b.kind != .inline_box and !b.inline_level) {
            if (b.abs_x != o.abs_x or b.abs_y != o.abs_y or b.width != o.width or b.height != o.height or b.rel_x != o.rel_x or b.rel_y != o.rel_y) return no(@src().line);
            if (!sameEdges(b.margin, o.margin) or !sameEdges(b.border, o.border) or !sameEdges(b.padding, o.padding)) return no(@src().line);
            if (b.gutter != o.gutter or b.fieldset_border_offset != o.fieldset_border_offset or b.content_shift != o.content_shift) return no(@src().line);
            if (b.natural_width != o.natural_width or b.natural_height != o.natural_height) return no(@src().line);
        }
        const gop = try w.pairs.getOrPut(w.scratch, o);
        // (Two boxes of one node: which was which isn't known.)
        if (gop.found_existing) return no(@src().line);
        gop.value_ptr.* = b;
        var again = b.ifc != null or b.kind != .block_flow or b.extra != null or o.extra != null;
        if (b.style != o.style) {
            switch (diff.classify(o.style, b.style, if (b.node) |n| isControlNode(n) else false)) {
                .layout => return no(@src().line),
                .paint => again = true,
                .none => {},
            }
            // (Text decoration lines that came or went are drawn with
            // the text of boxes below that weren't built anew.)
            if (@as(u8, @bitCast(o.style.text_decoration_line)) != @as(u8, @bitCast(b.style.text_decoration_line))) return no(@src().line);
            // (Outlines and visibility: as for paint-only changes.)
            const restyle = @import("../layout/restyle.zig");
            if (restyle.linesOrVisibilityDiffer(o.style, b.style) and !restyle.repaintsExactly(b)) return no(@src().line);
        }
        // (Nothing in the list for the previous box: it wasn't painted,
        // inside hidden content, and this one isn't either.)
        if (again and (o.run_list == w.id or o.paint_list == w.id)) try w.changed.append(w.scratch, b);
        var c = b.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            if (ch.gen == w.g and !try w.visit(ch, null)) return no(@src().line);
        }
        return true;
    }

    fn isControlNode(n: *const dom.Node) bool {
        return n.isHtml(.input) or n.isHtml(.button) or n.isHtml(.select) or n.isHtml(.textarea) or n.isHtml(.meter) or n.isHtml(.progress) or n.isHtml(.option) or n.isHtml(.optgroup);
    }
};

/// A set of boxes (the previous boxes of updateRelayout()) as a bit filter
/// of their addresses: false positives, no false negatives.
const box_filter = struct {
    fn slot(p: *const Box) u12 {
        return @truncate((@intFromPtr(p) *% 0x9E3779B97F4A7C15) >> 52);
    }
    fn set(f: *[64]u64, p: *const Box) void {
        const s = slot(p);
        f[s >> 6] |= @as(u64, 1) << @as(u6, @truncate(s));
    }
    fn has(f: *const [64]u64, p: *const Box) bool {
        const s = slot(p);
        return f[s >> 6] & (@as(u64, 1) << @as(u6, @truncate(s))) != 0;
    }
};

/// Updates `list` (built from the layout before `res`) after a relayout
/// that changed no geometry outside inline content and nothing about which
/// boxes there are: a text change that fits where the text was, with
/// paint-only style changes or without. The boxes built anew take the
/// place of the previous ones in the list's records (the runs and units of
/// the boxes they replace, by node), and the inline content they hold is
/// painted again in place, as update() paints changed boxes; `repaint`:
/// more boxes to paint again (form controls whose values changed).
///
/// False (the list unchanged, or partly updated: build it again) when it
/// can't tell that a new list would be the same elsewhere: a box built
/// anew that has no previous box or isn't where and what the previous one
/// was, a reused box (`track.kept`) that moved, changed size or was laid
/// out again, anonymous boxes or markers built anew, table parts, a
/// different document size. The caller has checked that no element's style
/// changed in more than paint-only ways and that no node was inserted or
/// removed. `prev_boxes`, `prev_root`: the previous layout's (its boxes
/// are as they were painted: a relayout builds new ones beside them).
/// What updateRelayout() reads besides the list: the new layout and what it
/// replaced, and where it may allocate.
pub const RelayoutInputs = struct {
    arena: Allocator,
    scratch: Allocator,
    res: *const layout.LayoutResult,
    prev_boxes: *const @FieldType(layout.LayoutResult, "boxes"),
    prev_root: ?*const Box,
    track: *const layout.Track,
    text: text_mod.TextBackend,
};

pub fn updateRelayout(list: *DisplayList, in: RelayoutInputs, repaint: []const *Box, damage: ?*std.ArrayList(Damage)) !bool {
    const arena = in.arena;
    const scratch = in.scratch;
    const res = in.res;
    const prev_boxes = in.prev_boxes;
    const prev_root = in.prev_root;
    const track = in.track;
    const text = in.text;
    if (!track.tracked or track.lost_wrappers or track.oof_changed or track.sticky_moved) return no(@src().line);
    const root = res.root orelse return no(@src().line);
    const old_root = prev_root orelse return no(@src().line);
    layout.resolvePositions(res);
    if (list.width != unit.toPx(res.document_width) or list.height != unit.toPx(res.document_height)) return no(@src().line);
    const g = res.gen;
    // What was reused is where and as large as it was, its contents as
    // they were laid out.
    for (track.kept.items) |k| {
        const b = k.box;
        if (b.abs_x != k.abs_x or b.abs_y != k.abs_y or b.width != k.width or b.height != k.height or b.laid_out != k.laid_out) return no(@src().line);
        if (b.clean_gen == g or !b.laid_out) continue;
        // (Leaves are laid out anew: to the same size, the same.)
        if ((b.kind == .replaced or b.kind == .control) and b.first_child == null and b.ifc == null and b.marker == null) continue;
        return no(@src().line);
    }
    if (track.in_place) return updateInPlace(.{ .arena = arena, .scratch = scratch, .list = list, .res = res, .track = track, .text = text, .repaint = repaint, .damage = damage });
    var w: RelayoutWalk = .{ .scratch = scratch, .g = g, .id = list.id, .prev = prev_boxes };
    defer w.pairs.deinit(scratch);
    defer w.changed.deinit(scratch);
    defer w.anon.deinit(scratch);
    for (track.anon.items) |p| try w.anon.put(scratch, p.new, p.old);
    if (root.gen != g) return no(@src().line);
    if (!try w.visit(root, @constCast(old_root))) return no(@src().line);
    for (repaint) |b| {
        for (w.changed.items) |x| {
            if (x == b) break;
        } else try w.changed.append(scratch, b);
    }

    // The new boxes take over the previous ones' places in the list.
    list.modified = true;
    const id = list.id;
    var pit = w.pairs.iterator();
    while (pit.next()) |e| {
        const o = e.key_ptr.*;
        const b = e.value_ptr.*;
        if (o.paint_list == id) {
            b.paint_list = id;
            b.paint_start = o.paint_start;
            b.paint_end = o.paint_end;
            b.paint_real = o.paint_real;
            b.paint_seq = o.paint_seq;
        }
        if (o.run_list == id) {
            b.run_list = id;
            b.run_head = o.run_head;
        }
    }
    // (Pointers that aren't previous boxes are passed by quickly: a filter
    // of the previous boxes' addresses.)
    var filter: [64]u64 = @splat(0);
    var kit = w.pairs.keyIterator();
    while (kit.next()) |o| box_filter.set(&filter, o.*);
    if (list.canvas_source) |cs| if (box_filter.has(&filter, cs)) if (w.pairs.get(cs)) |nb| {
        list.canvas_source = nb;
    };
    for (@constCast(list.units)) |*u| if (box_filter.has(&filter, u.*)) if (w.pairs.get(u.*)) |nb| {
        u.* = nb;
    };
    for (list.runs.items) |*run| {
        if (run.dead) continue;
        if (box_filter.has(&filter, run.box)) if (w.pairs.get(run.box)) |nb| {
            run.box = nb;
        };
        if (box_filter.has(&filter, run.sc)) if (w.pairs.get(run.sc)) |nb| {
            run.sc = nb;
        };
        if (run.aux) |x| if (box_filter.has(&filter, x)) if (w.pairs.get(x)) |nb| {
            run.aux = nb;
        };
        // (Each run has its own copy of its clips.)
        for (@constCast(run.clips)) |*cb| if (box_filter.has(&filter, cb.*)) if (w.pairs.get(cb.*)) |nb| {
            cb.* = nb;
        };
    }
    if (w.changed.items.len == 0) return true;
    return updateDamage(arena, list, res, text, w.changed.items, damage);
}

/// updateRelayout() after a relayout that kept the box tree (text changes,
/// layout.textChains()): the boxes laid out again stand for themselves,
/// checked against copies of themselves from before as the boxes built
/// anew are against the previous ones; the inline boxes beside them are
/// painted again with their inline content.
fn updateInPlace(u: InPlaceUpdate) !bool {
    const scratch = u.scratch;
    const list = u.list;
    const track = u.track;
    if (track.in_place_lost) return no(@src().line);
    const id = list.id;
    var changed: std.ArrayList(*Box) = .empty;
    defer changed.deinit(scratch);
    const sameEdges = struct {
        fn f(a: unit.Edges, b: unit.Edges) bool {
            return a.top == b.top and a.right == b.right and a.bottom == b.bottom and a.left == b.left;
        }
    }.f;
    for (track.chain.items) |*sn| {
        const b = sn.box;
        const o = &sn.old;
        switch (b.kind) {
            // (Painted with their container's inline content.)
            .text, .line_break, .word_break => continue,
            .marker, .table, .table_section, .table_row, .table_cell, .table_caption, .table_column_group, .table_column => return no(@src().line),
            .block_flow, .inline_box, .replaced, .control => {},
        }
        if (b.anonymous and (b.node != null or b.kind != .block_flow)) return no(@src().line);
        if (b.marker != null or b.collapsed != null) return no(@src().line);
        if (b.style.position == .sticky) return no(@src().line);
        if (b.first_line_style != null or b.is_first_letter) return no(@src().line);
        if (b.laid_out != o.laid_out or (b.ifc == null) != (o.ifc == null)) return no(@src().line);
        // Where it was, as large as it was (see updateRelayout()).
        if (b.kind != .inline_box and !b.inline_level) {
            if (b.abs_x != o.abs_x or b.abs_y != o.abs_y or b.width != o.width or b.height != o.height or b.rel_x != o.rel_x or b.rel_y != o.rel_y) return no(@src().line);
            if (!sameEdges(b.margin, o.margin) or !sameEdges(b.border, o.border) or !sameEdges(b.padding, o.padding)) return no(@src().line);
            if (b.gutter != o.gutter or b.fieldset_border_offset != o.fieldset_border_offset or b.content_shift != o.content_shift) return no(@src().line);
            if (b.natural_width != o.natural_width or b.natural_height != o.natural_height) return no(@src().line);
        }
        const again = b.ifc != null or b.kind != .block_flow or b.extra != null;
        if (again and (b.run_list == id or b.paint_list == id)) try changed.append(scratch, b);
    }
    for (track.inline_boxes.items) |b| {
        if (b.style.position == .sticky or b.marker != null or b.collapsed != null) return no(@src().line);
        if (b.run_list == id or b.paint_list == id) try changed.append(scratch, b);
    }
    for (u.repaint) |b| {
        for (changed.items) |x| {
            if (x == b) break;
        } else try changed.append(scratch, b);
    }
    list.modified = true;
    if (changed.items.len == 0) return true;
    return updateDamage(u.arena, list, u.res, u.text, changed.items, u.damage);
}

/// The arguments of updateInPlace() (those of updateRelayout()).
const InPlaceUpdate = struct {
    arena: Allocator,
    scratch: Allocator,
    list: *DisplayList,
    res: *const layout.LayoutResult,
    track: *const layout.Track,
    text: text_mod.TextBackend,
    repaint: []const *Box,
    damage: ?*std.ArrayList(Damage),
};
