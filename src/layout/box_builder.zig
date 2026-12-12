//! Box tree construction: the Builder, which makes the boxes of a
//! document's elements and text from their computed styles.

const std = @import("std");
const counters_mod = @import("counters.zig");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const v = @import("../css/values.zig");
const ComputedStyle = @import("../style/computed.zig").ComputedStyle;
const computed = @import("../style/computed.zig");
const cascade = @import("../style/cascade.zig");
const props = @import("../css/properties.zig");
const AnonKey = @import("box.zig").AnonKey;
const Box = @import("box.zig").Box;
const CounterEvent = @import("box.zig").CounterEvent;
const CounterLog = @import("box.zig").CounterLog;
const Drop = @import("box.zig").Drop;
const Kind = @import("box.zig").Kind;
const MarkerKey = struct { item: *const ComputedStyle, marker: ?*const ComputedStyle };
const Track = @import("box.zig").Track;

pub const Builder = struct {
    arena: Allocator,
    styles: *const cascade.Styles,
    /// Relayouts: notes for an update of the display list (see Track).
    track: ?*Track = null,
    quote_depth: u32 = 0,
    /// CSS counters in scope during tree order construction.
    counters: counters_mod.Counters = .{},
    /// Tree depth of the sibling level being built (counter scopes).
    depth: u32 = 0,
    /// This build's generation (Box.gen).
    gen: u32 = 0,
    /// A box with position: sticky was made.
    saw_sticky: bool = false,
    /// Relayouts: the previous layout's boxes, reused for elements outside
    /// `path` (the changed elements and their ancestors).
    reuse: ?struct { boxes: *const @import("../style/node_map.zig").NodeMap(*Box), path: *const std.AutoHashMapUnmanaged(*Node, void), root: ?*const Box, drops: []const Drop = &.{} } = null,
    /// Measuring relayouts: the boxes the previous layout left out (by
    /// node; made from `reuse.drops` when first needed).
    dropped_boxes: ?std.AutoHashMapUnmanaged(*Node, *Box) = null,
    /// Relayouts: the DOM nodes looked at while building (outside reused
    /// subtrees), whose entries in the previous layout's box index may be
    /// stale.
    visited: std.ArrayList(*Node) = .empty,
    /// Counts changes to the counters and the quote depth.
    counter_ops: u32 = 0,
    /// Anonymous styles by value (sharedAnonymousStyle).
    anon_cache: std.AutoHashMapUnmanaged(u64, *const ComputedStyle) = .empty,
    /// ... and by what they are made from (kept from layout to layout:
    /// LayoutResult.anon_styles).
    anon_by_parent: std.AutoHashMapUnmanaged(AnonKey, *const ComputedStyle) = .empty,
    /// Marker styles by the list item's style and its ::marker style
    /// (list items mostly share both).
    marker_styles: std.AutoHashMapUnmanaged(MarkerKey, *const ComputedStyle) = .empty,
    /// Relayouts: for each box being built of an element, the anonymous
    /// inline wrappers of the element's previous box, which are used again
    /// when a new wrapper comes out the same (adoptWrapper)...
    old_wrappers: std.AutoHashMapUnmanaged(*Box, std.ArrayList(*Box)) = .empty,
    /// ... and the ones used again (with their subtrees).
    adopted: std.AutoHashMapUnmanaged(*Box, void) = .empty,
    wrapper_cursor: usize = 0,
    /// The changes in order (CounterEvent), and the boxes whose subtree's
    /// changes are a range of them (made into Box.counter_log at the end).
    log: std.ArrayList(CounterEvent) = .empty,
    log_boxes: std.ArrayList(struct { box: *Box, start: usize, end: usize, base: u32 }) = .empty,
    log_ok: bool = true,
    /// Ancestors with ::first-letter / ::first-line or a vertical writing
    /// mode being built (their subtrees are not reused).
    no_reuse_depth: u32 = 0,
    /// Set by quoteText() when it read counters or the quote depth.
    counter_read: bool = false,
    /// Measuring layouts (container queries): the children of innermost
    /// size containers (no container below them) are not built when they
    /// generate a block container (only their counter and quote effects
    /// are applied, see skipChildren).
    skip: bool = false,
    /// The boxes whose children were skipped (Box.skipped_floats: with
    /// floats among them).
    skipped: std.ArrayList(*Box) = .empty,
    /// ... and the block-level boxes built without their contents because
    /// the measuring layout would leave them out whole (measure.zig
    /// dropUnmeasured(), which must then have).
    skipped_blocks: std.ArrayList(*Box) = .empty,
    /// Boxes made by this build and left out of the tree (white space
    /// between blocks or items), chained by next_sibling: the next boxes
    /// made take their memory.
    spare: ?*Box = null,

    pub fn record(bld: *Builder, ev: CounterEvent) void {
        bld.counter_ops += 1;
        bld.log.append(bld.arena, ev) catch {
            bld.log_ok = false;
        };
    }

    /// Ends the counter scopes of the current depth.
    pub fn leaveScope(bld: *Builder) void {
        const items = bld.counters.list.items;
        if (items.len > 0 and items[items.len - 1].depth >= bld.depth) {
            bld.record(.{ .leave = bld.depth });
            bld.counters.leave(bld.depth);
        }
    }

    /// The counter changes of a reused box's subtree, at the current depth
    /// (only what reaches outside it: CounterLog.outer).
    fn replayCounters(bld: *Builder, cl: *const CounterLog) !void {
        for (cl.outer) |ev| switch (ev) {
            .inc => |r| if (bld.counters.find(r.name)) |inst| {
                inst.value +|= if (r.auto) (if (inst.reversed) -@as(i64, r.count) else @as(i64, r.count)) else r.delta;
                bld.record(ev);
            },
            .set => |r| if (bld.counters.find(r.name)) |inst| {
                inst.value = r.value;
                bld.record(ev);
            },
            .open_quote => {
                bld.quote_depth += 1;
                bld.record(.open_quote);
            },
            .close_quote => {
                if (bld.quote_depth > 0) bld.quote_depth -= 1;
                bld.record(.close_quote);
            },
            else => {},
        };
    }

    /// The full replay (every event; kept for reference).
    fn replayCountersFull(bld: *Builder, cl: *const CounterLog) !void {
        const base = bld.depth + 1;
        const shift = struct {
            fn f(d: u32, from: u32, to: u32) u32 {
                return d - from + to;
            }
        }.f;
        const a = bld.arena;
        for (cl.events) |ev| switch (ev) {
            .reset => |r| {
                const d = shift(r.depth, cl.base, base);
                try bld.counters.reset(a, r.name, r.value, d, r.reversed);
                bld.record(.{ .reset = .{ .name = r.name, .value = r.value, .depth = d, .reversed = r.reversed } });
            },
            .inc => |r| {
                const d = shift(r.depth, cl.base, base);
                const inst = if (r.find_only) (bld.counters.find(r.name) orelse continue) else try bld.counters.findOrCreate(a, r.name, d);
                inst.value +|= if (r.auto) (if (inst.reversed) -@as(i64, r.count) else @as(i64, r.count)) else r.delta;
                bld.record(.{ .inc = .{ .name = r.name, .delta = r.delta, .depth = d, .auto = r.auto, .find_only = r.find_only, .count = r.count } });
            },
            .set => |r| {
                const d = shift(r.depth, cl.base, base);
                const inst = if (r.find_only) (bld.counters.find(r.name) orelse continue) else try bld.counters.findOrCreate(a, r.name, d);
                inst.value = r.value;
                bld.record(.{ .set = .{ .name = r.name, .value = r.value, .depth = d, .find_only = r.find_only } });
            },
            .leave => |ld| {
                const d = shift(ld, cl.base, base);
                bld.counters.leave(d);
                bld.record(.{ .leave = d });
            },
            .open_quote => {
                bld.quote_depth += 1;
                bld.record(.open_quote);
            },
            .close_quote => {
                if (bld.quote_depth > 0) bld.quote_depth -= 1;
                bld.record(.close_quote);
            },
        };
    }

    /// A fingerprint of the counters in scope and the quote depth.
    fn counterSig(bld: *const Builder) u64 {
        var h = std.hash.Wyhash.init(bld.quote_depth);
        for (bld.counters.list.items) |inst| {
            h.update(inst.name);
            h.update(std.mem.asBytes(&inst.value));
            h.update(std.mem.asBytes(&inst.depth));
            h.update(&.{@intFromBool(inst.reversed)});
        }
        h.update(std.mem.asBytes(&bld.depth));
        return h.final();
    }

    pub fn newBox(bld: *Builder, kind: Kind, node: ?*Node, style: *const ComputedStyle) !*Box {
        const b = if (bld.spare) |sb| blk: {
            bld.spare = sb.next_sibling;
            break :blk sb;
        } else try bld.arena.create(Box);
        b.* = .{ .kind = kind, .node = node, .style = style, .gen = bld.gen };
        if (style.position == .sticky) bld.saw_sticky = true;
        return b;
    }

    /// The previous layout's box of `n`, when it can be used again: `n` and
    /// its subtree are unchanged (styles, children) and its contents don't
    /// read counters or quotes.
    /// (The counter state on entry, counterSig(), is only needed for boxes
    /// that read counters.)
    fn reusable(bld: *Builder, n: *Node, cs: *const ComputedStyle) ?*Box {
        const ru = bld.reuse orelse return null;
        if (bld.no_reuse_depth > 0 or ru.path.contains(n)) return null;
        const ob = ru.boxes.get(n) orelse return bld.reusableDropped(n, cs);
        if (ob.style != cs or ob.anonymous or ob.ordinal_marker) return null;
        // Entries of nodes that left the document are stale: the box must
        // be in the previous layout's tree.
        var top: *const Box = ob;
        while (top.parent) |p| top = p;
        if (top != ru.root) return null;
        return bld.reusableChecked(ob);
    }

    /// Measuring relayouts: a box the previous layout left out (a subtree
    /// left out whole is the same as built).
    fn reusableDropped(bld: *Builder, n: *Node, cs: *const ComputedStyle) ?*Box {
        const ru = bld.reuse.?;
        if (ru.drops.len == 0) return null;
        if (bld.dropped_boxes == null) {
            var m: std.AutoHashMapUnmanaged(*Node, *Box) = .empty;
            for (ru.drops) |d| for (d.nodes, d.boxes) |dn, db| {
                m.put(bld.arena, dn, db) catch return null;
            };
            bld.dropped_boxes = m;
        }
        const ob = bld.dropped_boxes.?.get(n) orelse return null;
        if (ob.style != cs or ob.anonymous or ob.ordinal_marker) return null;
        const r = bld.reusableChecked(ob) orelse return null;
        if (r.contents_skipped) bld.skipped_blocks.append(bld.arena, r) catch return null;
        return r;
    }

    fn reusableChecked(bld: *const Builder, ob: *Box) ?*Box {
        // Counters and quotes read inside are the same if they are on entry.
        if (ob.reads_counters and ob.counter_sig != bld.counterSig()) return null;
        switch (ob.kind) {
            .block_flow, .replaced, .control, .table, .table_cell, .table_row, .table_section, .table_caption => {},
            .inline_box, .text, .line_break, .word_break, .marker, .table_column_group, .table_column => return null,
        }
        ob.parent = null;
        ob.next_sibling = null;
        ob.prev_sibling = null;
        return ob;
    }

    /// anonymousStyle() for boxes that don't change it: equal ones are
    /// shared.
    pub fn sharedAnonymousStyle(bld: *Builder, parent: *const ComputedStyle, display: v.Display) !*const ComputedStyle {
        const gop = try bld.anon_by_parent.getOrPut(bld.arena, .{ .parent = parent, .display = display });
        if (gop.found_existing) return gop.value_ptr.*;
        // zlinter-disable-next-line no_undefined - fillAnonymousStyle assigns the whole style first
        var tmp: ComputedStyle = undefined;
        try fillAnonymousStyle(bld.arena, &tmp, parent, display);
        const st = try bld.internStyle(&tmp);
        gop.value_ptr.* = st;
        return st;
    }

    /// A style for boxes that don't change it: the one equal to `tmp`
    /// made before, or a copy.
    pub fn internStyle(bld: *Builder, tmp: *const ComputedStyle) !*const ComputedStyle {
        @setEvalBranchQuota(100000);
        const diff = @import("../style/diff.zig");
        const key = diff.shallowHash(ComputedStyle, tmp.*);
        if (bld.anon_cache.get(key)) |st| if (diff.deepEql(ComputedStyle, st.*, tmp.*)) return st;
        const st = try bld.arena.create(ComputedStyle);
        st.* = tmp.*;
        try bld.anon_cache.put(bld.arena, key, st);
        return st;
    }

    /// Creates an anonymous style that inherits from `parent` (CSS 2.1 anonymous boxes).
    pub fn anonymousStyle(bld: *Builder, parent: *const ComputedStyle, display: v.Display) !*ComputedStyle {
        const s = try bld.arena.create(ComputedStyle);
        try fillAnonymousStyle(bld.arena, s, parent, display);
        return s;
    }

    /// The style of a list item's marker box, from the item's style and its
    /// ::marker style.
    pub fn fillMarkerStyle(a: Allocator, s: *ComputedStyle, style: *const ComputedStyle, marker_ps: ?*const ComputedStyle) Allocator.Error!void {
        if (marker_ps) |mp| {
            s.* = mp.*;
            s.display = .@"inline";
        } else try fillAnonymousStyle(a, s, style, .@"inline");
        s.white_space = .pre;
    }

    pub fn fillAnonymousStyle(a: Allocator, s: *ComputedStyle, parent: *const ComputedStyle, display: v.Display) Allocator.Error!void {
        s.* = .{};
        // Inherited properties.
        inline for (@typeInfo(props.Id).@"enum".fields) |f| {
            if (comptime props.isInherited(@enumFromInt(f.value)) and !computed.isRare(f.name)) @field(s, f.name) = @field(parent, f.name);
        }
        s.rare = try computed.inheritedRare(a, parent.rare);
        s.font_size_keyword = parent.font_size_keyword;
        s.white_space = parent.white_space;
        s.custom = parent.custom;
        s.dark = parent.dark;
        s.effective_zoom = parent.effective_zoom;
        s.display = display;
        s.original_display = display;
        s.text_decoration_color = parent.color;
        s.border_top_color = parent.color;
        s.border_right_color = parent.color;
        s.border_bottom_color = parent.color;
        s.border_left_color = parent.color;
    }

    pub fn build(bld: *Builder, doc: *dom.Document) !?*Box {
        const root_el = doc.documentElement() orelse return null;
        const root_style = bld.styles.get(root_el) orelse return null;
        if (root_style.display == .none) return null;
        const root = try bld.boxForElement(root_el, root_style) orelse return null;
        try bld.snapshotWrappers(root, root_el);
        root.inline_level = false;
        try bld.applyCounters(root_el, root_style);
        try bld.buildChildren(root, root_el);
        try bld.buildTopLayer(root, doc);
        try bld.finish(root);
        if (bld.log_ok) for (bld.log_boxes.items) |lb| {
            const cl = try bld.arena.create(CounterLog);
            const events = bld.log.items[lb.start..lb.end];
            cl.* = .{ .events = events, .base = lb.base, .outer = try CounterLog.summarize(bld.arena, events) };
            lb.box.counter_log = cl;
        };
        return root;
    }

    /// The top layer's elements (with their ::backdrop boxes) as the last
    /// children of the root box.
    fn buildTopLayer(bld: *Builder, root: *Box, doc: *dom.Document) !void {
        for (doc.top_layer.items) |entry| {
            const el = entry.node;
            if (!doc.root().isInclusiveAncestorOf(el)) continue;
            const style = bld.styles.get(el) orelse continue;
            if (style.display == .none) continue;
            if (bld.styles.pseudoOf(el).backdrop) |bs| if (bs.display != .none) {
                const bd = try bld.newBox(.block_flow, el, bs);
                bd.anonymous = true;
                bd.top_layer = true;
                root.append(bd);
            };
            const before = root.last_child;
            try bld.buildElement(root, el);
            if (root.last_child != before) if (root.last_child) |b| {
                b.top_layer = true;
            };
        }
    }

    // ------------------------------------------------------------------
    // Vertical writing modes

    pub fn isVertical(wm: v.WritingMode) bool {
        return wm != .horizontal_tb;
    }

    /// Moves the children of a vertical writing mode root into an anonymous
    /// horizontal block rotated by 90 degrees (clockwise for vertical-*
    /// and sideways-rl, counter-clockwise for sideways-lr).
    pub fn wrapVertical(bld: *Builder, root: *Box) !void {
        const ws = try bld.anonymousStyle(root.style, .block);
        ws.writing_mode = .horizontal_tb;
        const rot = try bld.arena.alloc(v.TransformFnT(v.computed), 1);
        rot[0] = .{ .op = .rotate, .n_nums = 1 };
        rot[0].nums[0] = if (root.style.writing_mode == .sideways_lr) -90 else 90;
        const wr = try computed.ownRareCopy(bld.arena, ws);
        wr.transform = rot;
        wr.transform_origin = .{ .x = v.LP.zero, .y = v.LP.zero, .z = 0 };
        const w = try bld.newBox(.block_flow, null, ws);
        w.anonymous = true;
        while (root.first_child) |ch| {
            ch.remove();
            w.append(ch);
        }
        root.append(w);
        root.wm_root = root.style.writing_mode;
        // The content is laid out in the rotated (logical) space: map the
        // descendants' physical box properties to it.
        var cache: std.AutoHashMapUnmanaged(*const ComputedStyle, *const ComputedStyle) = .empty;
        defer cache.deinit(bld.arena);
        var c = w.first_child;
        while (c) |ch| : (c = ch.next_sibling) try bld.rotateStyles(ch, root.wm_root, &cache);
    }

    fn rotateStyles(bld: *Builder, b: *Box, mode: v.WritingMode, cache: *std.AutoHashMapUnmanaged(*const ComputedStyle, *const ComputedStyle)) !void {
        if (cache.get(b.style)) |rs| {
            b.style = rs;
        } else {
            const rs = try bld.arena.create(ComputedStyle);
            rs.* = b.style.*;
            rotateStyle(rs, b.style, mode);
            try cache.put(bld.arena, b.style, rs);
            b.style = rs;
        }
        if (b.marker) |m| try bld.rotateStyles(m, mode, cache);
        var c = b.first_child;
        while (c) |ch| : (c = ch.next_sibling) try bld.rotateStyles(ch, mode, cache);
    }

    /// Physical sides seen from the rotated layout: which physical side is
    /// logical top, right, bottom and left.
    fn rotateStyle(d: *ComputedStyle, s: *const ComputedStyle, mode: v.WritingMode) void {
        // Indices 0 top, 1 right, 2 bottom, 3 left.
        const map: [4]usize = switch (mode) {
            // rotate(90deg): logical top = physical right, left = top.
            .vertical_rl, .sideways_rl => .{ 1, 2, 3, 0 },
            // rotate(90deg) + block-axis flip: logical top = physical left.
            .vertical_lr => .{ 3, 2, 1, 0 },
            // rotate(-90deg): logical top = physical left, left = bottom.
            .sideways_lr => .{ 3, 0, 1, 2 },
            .horizontal_tb => return,
        };
        const sides = [4][]const u8{ "top", "right", "bottom", "left" };
        inline for (.{ "margin_", "padding_" }) |pre| {
            inline for (0..4) |k| {
                const src = map[k];
                inline for (0..4) |j| if (j == src) {
                    @field(d, pre ++ sides[k]) = @field(s, pre ++ sides[j]);
                };
            }
        }
        inline for (.{ "_width", "_style", "_color" }) |suf| {
            inline for (0..4) |k| {
                const src = map[k];
                inline for (0..4) |j| if (j == src) {
                    @field(d, "border_" ++ sides[k] ++ suf) = @field(s, "border_" ++ sides[j] ++ suf);
                };
            }
        }
        inline for (0..4) |k| {
            const src = map[k];
            inline for (0..4) |j| if (j == src) {
                @field(d, sides[k]) = @field(s, sides[j]);
            };
        }
        d.width = s.height;
        d.height = s.width;
        d.min_width = s.min_height;
        d.min_height = s.min_width;
        d.max_width = s.max_height;
        d.max_height = s.max_width;
    }

    pub fn buildListBoxItems(bld: *Builder, parent: *Box, el: *Node) Allocator.Error!void {
        var child = el.first_child;
        while (child) |n| : (child = n.next_sibling) {
            if (!n.isElement()) continue;
            const cs = bld.styles.get(n) orelse continue;
            if (cs.display == .none) continue;
            if (n.isHtml(.option)) {
                const ob = try bld.newBox(.block_flow, n, cs);
                ob.children_inline = true;
                const t = try bld.newBox(.text, null, cs);
                t.inline_level = true;
                t.generated_text = try @import("control.zig").optionLabel(bld.arena, n);
                ob.append(t);
                parent.append(ob);
            } else if (n.isHtml(.optgroup)) {
                const gb = try bld.newBox(.block_flow, n, cs);
                // ::-internal-optgroup-label { padding: 0 2px 1px 2px; min-height: 1.2em }
                const ls = try bld.anonymousStyle(cs, .block);
                ls.padding_left = .{ .px = 2 };
                ls.padding_right = .{ .px = 2 };
                ls.padding_bottom = .{ .px = 1 };
                ls.min_height = .{ .px = 1.2 * cs.font_size };
                const label = try bld.newBox(.block_flow, null, ls);
                label.anonymous = true;
                label.children_inline = true;
                const t = try bld.newBox(.text, null, cs);
                t.inline_level = true;
                t.generated_text = n.data.element.getAttribute("label") orelse "";
                label.append(t);
                gb.append(label);
                try bld.buildListBoxItems(gb, n);
                parent.append(gb);
            }
        }
    }

    /// The box of a child element of a box being built (and its subtree).
    pub fn buildElement(bld: *Builder, target: *Box, n: *Node) Allocator.Error!void {
        const cs = bld.styles.get(n) orelse return;
        if (cs.display == .none) {
            try bld.visit(n);
            return;
        }
        if (cs.display == .contents) {
            try bld.visit(n);
            try bld.buildContents(target, n, cs);
            return;
        }
        if (bld.reusable(n, cs)) |ob| {
            // Unchanged: the previous box, with the counter and quote
            // effects of its subtree (when it has any).
            if (bld.track) |t| try t.keep(ob);
            target.append(ob);
            try bld.applyCounters(n, cs);
            if (ob.counter_effects) {
                if (ob.counter_log) |cl| {
                    try bld.replayCounters(cl);
                } else {
                    if (cs.display.isListItem()) if (bld.styles.pseudoOf(n).marker) |mp| if (mp.rare.content == .list) {
                        _ = try bld.quoteText(mp, n);
                    };
                    var floats = false;
                    try bld.skipChildren(ob.kind, ob.control, n, &floats);
                }
            }
            return;
        }
        try bld.visit(n);
        const b = try bld.boxForElement(n, cs) orelse {
            try bld.visitSubtree(n);
            return;
        };
        try bld.snapshotWrappers(b, n);
        b.counter_sig = bld.counterSig();
        target.append(b);
        try bld.applyCounters(n, cs);
        const ops = bld.counter_ops;
        const log_start = bld.log.items.len;
        if (cs.display.isListItem()) try bld.addMarker(b, n, cs);
        try bld.buildOrSkipChildren(b, n);
        b.counter_effects = bld.counter_ops != ops;
        if (b.counter_effects) try bld.log_boxes.append(bld.arena, .{ .box = b, .start = log_start, .end = bld.log.items.len, .base = bld.depth + 1 });
    }

    /// Relayouts: notes the anonymous inline wrappers of the previous box of
    /// `n` (before its children are taken for the new box `b`).
    fn snapshotWrappers(bld: *Builder, b: *Box, n: *Node) !void {
        const ru = bld.reuse orelse return;
        if (bld.no_reuse_depth > 0) return;
        const ob = ru.boxes.get(n) orelse return;
        var top: *const Box = ob;
        while (top.parent) |p| top = p;
        if (top != ru.root) return;
        var list: std.ArrayList(*Box) = .empty;
        errdefer list.deinit(bld.arena);
        var c = ob.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            if (ch.anonymous and ch.node == null and ch.kind == .block_flow and ch.children_inline) try list.append(bld.arena, ch);
        }
        if (list.items.len > 0) try bld.old_wrappers.put(bld.arena, b, list);
        bld.wrapper_cursor = 0;
    }

    /// Relayouts: puts a previous wrapper of `box` with the same contents
    /// (built from unchanged nodes) in the place of the new `anon`, with its
    /// layout.
    pub fn adoptWrapper(bld: *Builder, box: *Box, anon: *Box) !void {
        const list = bld.old_wrappers.getPtr(box) orelse return;
        const ord: u32 = if (bld.track) |t| try t.ordinal(box) else 0;
        // (Wrappers keep their order: the ones after the last match first.)
        const n = list.items.len;
        for (0..n) |k| {
            const i = (bld.wrapper_cursor + k) % n;
            const w = list.items[i];
            if (w.parent != null and w.parent.? == box) continue;
            if (!quickSame(anon, w) or !bld.sameTree(anon, w)) continue;
            if (bld.track) |t| {
                try t.keep(w);
                if (i != ord) t.lost_wrappers = true;
            }
            box.insertBefore(w, anon);
            anon.remove();
            bld.wrapper_cursor = i + 1;
            try bld.adopted.put(bld.arena, w, {});
            return;
        }
        // Built anew: in the place of the previous wrapper at its position.
        if (bld.track) |t| {
            if (ord < n) try t.anon.append(t.gpa, .{ .old = list.items[ord], .new = anon }) else t.lost_wrappers = true;
        }
    }

    /// The first children (nodes and kinds) match: worth comparing.
    fn quickSame(a: *const Box, o: *const Box) bool {
        const x = a.first_child orelse return o.first_child == null;
        const y = o.first_child orelse return false;
        if (x.node != y.node or x.kind != y.kind) return false;
        const lx = a.last_child.?;
        const ly = o.last_child orelse return false;
        return lx.node == ly.node and lx.kind == ly.kind;
    }

    /// Whether the new box `a` (and its subtree, all new) is the same as
    /// the previous box `o`.
    fn sameTree(bld: *const Builder, a: *const Box, o: *const Box) bool {
        const ru = bld.reuse orelse return false;
        if (a.gen != bld.gen) return false;
        if (a.node) |nd| if (ru.path.contains(nd)) return false;
        if (a.kind != o.kind or a.node != o.node or a.anonymous != o.anonymous or a.inline_level != o.inline_level or a.children_inline != o.children_inline) return false;
        // (Anonymous styles are shared within a build only.)
        if (a.style != o.style and !(a.anonymous and @import("../style/diff.zig").deepEql(ComputedStyle, a.style.*, o.style.*))) return false;
        if ((a.generated_text == null) != (o.generated_text == null)) return false;
        if (a.generated_text) |g| if (!std.mem.eql(u8, g, o.generated_text.?)) return false;
        if (a.text_start != o.text_start or a.text_end != o.text_end or a.dom_base != o.dom_base or a.control != o.control or a.hidden_content != o.hidden_content) return false;
        if (a.first_line_style != o.first_line_style or a.is_first_letter != o.is_first_letter or a.has_block_children != o.has_block_children or a.force_fragment != o.force_fragment) return false;
        if (a.wm_root != o.wm_root or a.ordinal_marker != o.ordinal_marker or a.reads_counters != o.reads_counters or a.col_span != o.col_span or a.row_span != o.row_span) return false;
        if (!@import("../style/diff.zig").deepEql(Box.Extra, a.ext().*, o.ext().*)) return false;
        if ((a.marker == null) != (o.marker == null)) return false;
        if (a.marker) |m| if (!bld.sameTree(m, o.marker.?)) return false;
        var ac = a.first_child;
        var oc = o.first_child;
        while (ac) |x| : (ac = x.next_sibling) {
            const y = oc orelse return false;
            if (y.parent != o) return false;
            if (!bld.sameTree(x, y)) return false;
            oc = y.next_sibling;
        }
        return oc == null;
    }

    /// Relayouts: records a node looked at (see `visited`).
    pub fn visit(bld: *Builder, n: *Node) !void {
        if (bld.reuse != null) try bld.visited.append(bld.arena, n);
    }

    /// ... and the descendants of one whose children generate no boxes.
    pub fn visitSubtree(bld: *Builder, el: *Node) !void {
        if (bld.reuse == null) return;
        var c = el.first_child;
        while (c) |n| : (c = n.nextInTree(el)) try bld.visited.append(bld.arena, n);
    }

    /// display: contents — children are attached to the parent box.
    fn buildContents(bld: *Builder, parent: *Box, el: *Node, style: *const ComputedStyle) !void {
        var child = el.first_child;
        while (child) |n| : (child = n.next_sibling) {
            switch (n.data) {
                .text => {
                    try bld.visit(n);
                    try bld.appendText(parent, n, style);
                },
                .element => try bld.buildElement(parent, n),
                else => {},
            }
        }
    }

    pub const addMarker = @import("box_markers.zig").addMarker;
    pub const appendContentImages = @import("box_element.zig").appendContentImages;
    pub const appendGenerated = @import("box_element.zig").appendGenerated;
    pub const appendText = @import("box_element.zig").appendText;
    pub const applyCounters = @import("box_markers.zig").applyCounters;
    pub const applyFirstLetter = @import("box_markers.zig").applyFirstLetter;
    pub const boxFlags = @import("box_fixup.zig").boxFlags;
    pub const boxForElement = @import("box_element.zig").boxForElement;
    pub const buildChildren = @import("box_element.zig").buildChildren;
    pub const buildOrSkipChildren = @import("box_element.zig").buildOrSkipChildren;
    pub const discardSpace = @import("box_fixup.zig").discardSpace;
    pub const droppedSpace = @import("box_fixup.zig").droppedSpace;
    pub const finish = @import("box_fixup.zig").finish;
    pub const fixBlockContainer = @import("box_fixup.zig").fixBlockContainer;
    pub const fixFlexContainer = @import("box_fixup.zig").fixFlexContainer;
    pub const fixRow = @import("box_fixup.zig").fixRow;
    pub const fixSection = @import("box_fixup.zig").fixSection;
    pub const fixTable = @import("box_fixup.zig").fixTable;
    pub const innermostContainer = @import("box_element.zig").innermostContainer;
    pub const leftOutWhole = @import("box_element.zig").leftOutWhole;
    pub const quoteText = @import("box_markers.zig").quoteText;
    pub const skipChildren = @import("box_element.zig").skipChildren;
    pub const skipList = @import("box_element.zig").skipList;
    pub const subtreeFlags = @import("box_element.zig").subtreeFlags;
    pub const wrapBlocksInInline = @import("box_fixup.zig").wrapBlocksInInline;
};
