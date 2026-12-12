//! View: the incremental update (what changed since the last frame,
//! restyled, laid out and painted again as little as it can be).

const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.view);
const dom = @import("../dom.zig");
const Node = dom.Node;
const cascade = @import("../style/cascade.zig");
const containers = @import("../style/containers.zig");
const selector = @import("../css/selector.zig");
const layout = @import("../layout/layout.zig");
const restyle = @import("../layout/restyle.zig");
const Box = @import("../layout/box.zig").Box;
const paint = @import("../paint/display_list.zig");
const timeline_mod = @import("../style/timeline.zig");
const frames = @import("frames.zig");
const view_mod = @import("../view.zig");
const View = view_mod.View;

/// Display list updates in place before the list is built anew (its arena
/// only grows).
const max_list_updates = 256;

/// Adds a restyle's changed elements to `changed` (which becomes
/// unknown when they are).
fn noteChanged(v: *View, changed: *?std.ArrayList(*Node), list: ?[]const *Node) !void {
    if (changed.*) |*c| {
        if (list) |l| return c.appendSlice(v.gpa, l);
        c.deinit(v.gpa);
        changed.* = null;
    }
}

/// Attributes whose changes only matter through style (selectors,
/// declarations), not to layout directly.
fn styleOnlyAttr(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, "data-") or std.mem.startsWith(u8, name, "aria-")) return true;
    for ([_][]const u8{ "class", "style", "id", "title", "lang", "role", "tabindex" }) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

/// What update() has found out so far, step by step.
const UpdateScan = struct {
    /// Elements whose styles changed (null: unknown).
    changed: ?std.ArrayList(*Node) = .empty,
    touched: std.ArrayList(*Node) = .empty,
    paint_only: bool = true,
    /// Nodes came or went, or attributes changed that decide more than
    /// styles: which boxes there are may differ.
    structural: bool = false,
    /// Whether a list built anew can copy from the one there is: not
    /// when images changed (backgrounds are tiled by their sizes) or
    /// attributes painted from the DOM (disabled controls...).
    copy_ok: bool,
    tick_styles: bool = false,

    fn deinit(u: *UpdateScan, gpa: Allocator) void {
        if (u.changed) |*c| c.deinit(gpa);
        u.touched.deinit(gpa);
    }
};

/// The incremental update. Returns whether the frame is full (the
/// display list was built anew).
pub fn update(v: *View) !bool {
    const gpa = v.gpa;
    defer {
        v.muts.clearRetainingCapacity();
        v.attrs.clearRetainingCapacity();
        v.value_changes.clearRetainingCapacity();
        v.repaints.clearRetainingCapacity();
        v.state_changed = false;
        v.images_changed = false;
        v.tick = false;
    }
    var mark = frames.now(v);
    // (A restyle that fails leaves the animation cache pointing into its
    // styles.)
    errdefer v.anim_cache.clear();
    // Transitions that ended: their elements show their targets.
    v.timeline.now = v.time;
    var ended: std.ArrayList(*Node) = .empty;
    defer ended.deinit(gpa);
    try v.timeline.expire(&ended, gpa);
    // Nothing but the time changed (an animation frame): see
    // dropTickStyles().
    const only_time = ended.items.len == 0 and v.muts.items.len == 0 and v.attrs.items.len == 0 and v.value_changes.items.len == 0 and !v.state_changed and !v.images_changed;
    var u: UpdateScan = .{ .copy_ok = !v.images_changed };
    defer u.deinit(gpa);
    // They take their targets before anything else restyles them: a
    // change now transitions from those, not from the value the last
    // frame had (a transition can end with no frame since it began).
    if (ended.items.len > 0) {
        var cx = v.ctx();
        cx.state = v.kept.?.state;
        const k = try containers.restyleChange(.{ .gpa = gpa, .scratch = v.scratch.allocator(), .doc = v.doc, .sheets = v.sheets, .text = v.text, .images = v.images }, frames.liveCtx(v, cx), v.kept.?, .{ .roots = ended.items });
        try noteChanged(v, &u.changed, k.changed);
        try frames.pushKept(v, k);
        v.stats.restyles += 1;
    }
    // (The styles before this update, for the transitions it starts.)
    const old_styles = &v.kept.?.styles;
    const base_ctx = blk: {
        var cx = v.ctx();
        // Mutations and attributes restyle in the previous state.
        cx.state = v.kept.?.state;
        break :blk cx;
    };
    try updateMutations(v, &u, base_ctx);
    try updateAttrs(v, &u, base_ctx);
    try updateValuesAndState(v, &u, base_ctx);
    try updateTransitions(v, &u, old_styles);
    try updateTime(v, &u, only_time);
    const new_styles = &v.kept.?.styles;
    frames.lap(v, &mark, &v.stats.style_ns);
    if (u.paint_only) if (try updatePaintOnly(v, &u, new_styles, &mark)) |full| return full;
    if (view_mod.debug_why) logWhy(v, &u, new_styles);
    return updateRelayout(v, &u, new_styles, &mark);
}

/// update(): images that came or changed, and step 1, DOM mutations.
fn updateMutations(v: *View, u: *UpdateScan, base_ctx: cascade.Context) !void {
    const gpa = v.gpa;
    // Images that came or changed: the elements laid out with a size
    // an image doesn't have any more are built and laid out again (as
    // when their content changes), and the list is built anew (an image
    // can be painted anywhere). No style follows an image (flush()
    // starts over where containers are measured).
    if (v.images_changed) {
        var with: std.ArrayList(*Node) = .empty;
        defer with.deinit(gpa);
        try layout.imageSizesChanged(gpa, &v.layout.?, v.images, &with);
        // (Not the ones taken out of the document since the layout.)
        for (with.items) |n| if (v.contains(n)) try u.touched.append(gpa, n);
        u.paint_only = false;
        u.structural = true;
    }
    // 1. DOM mutations. (Nodes inserted, then taken out again before
    // this frame, aren't styled: they'd animate, detached, for ever.)
    var live: usize = 0;
    for (v.muts.items) |m| {
        if (m == .inserted and !v.contains(m.inserted)) continue;
        v.muts.items[live] = m;
        live += 1;
    }
    v.muts.shrinkRetainingCapacity(live);
    if (v.muts.items.len == 0) return;
    for (v.muts.items) |m| switch (m) {
        .inserted => |n| {
            u.structural = true;
            if (n.parent) |p| try u.touched.append(gpa, p);
        },
        .removed => |p| {
            u.structural = true;
            try u.touched.append(gpa, p);
        },
        .text => |t| try u.touched.append(gpa, t),
    };
    const k = try containers.restyleMutations(.{ .gpa = gpa, .scratch = v.scratch.allocator(), .doc = v.doc, .sheets = v.sheets, .text = v.text, .images = v.images }, frames.liveCtx(v, base_ctx), v.kept.?, v.muts.items);
    // (Elements restyled here can have changed attributes too, the
    // new values applied already: step 4 must see them.)
    try noteChanged(v, &u.changed, k.changed);
    try frames.pushKept(v, k);
    v.stats.restyles += 1;
    u.paint_only = false;
    // The animations of the elements inserted start (they're styled
    // at their start already).
    var inserted: std.ArrayList(*Node) = .empty;
    defer inserted.deinit(gpa);
    for (v.muts.items) |m| if (m == .inserted) if (m.inserted.isElement()) {
        const n = m.inserted;
        try inserted.append(gpa, n);
        var it = n.first_child;
        while (it) |x| : (it = x.nextInTree(n)) if (x.isElement()) try inserted.append(gpa, x);
    };
    try v.timeline.syncInserted(&v.kept.?.styles, inserted.items);
}

/// update(), step 2: attributes.
fn updateAttrs(v: *View, u: *UpdateScan, base_ctx: cascade.Context) !void {
    const gpa = v.gpa;
    // Those that only matter through styles: together, in one restyle
    // (a frame's class changes are many).
    // (hidden is a presentational hint, display: none: through styles
    // alone too, but for where container queries are in play, whose
    // containers are measured again as for other attributes.)
    const hidden_by_style = v.kept.?.first == null;
    const by_style = struct {
        fn is(name: []const u8, hidden: bool) bool {
            return styleOnlyAttr(name) or (hidden and std.mem.eql(u8, name, "hidden"));
        }
    };
    {
        var batch: std.ArrayList(cascade.AttrChange) = .empty;
        defer batch.deinit(gpa);
        for (v.attrs.items) |a| if (by_style.is(a.name, hidden_by_style)) try batch.append(gpa, .{ .element = a.node, .name = a.name, .old = a.old });
        if (batch.items.len > 0) {
            const k = try containers.restyleChange(.{ .gpa = gpa, .scratch = v.scratch.allocator(), .doc = v.doc, .sheets = v.sheets, .text = v.text, .images = v.images }, frames.liveCtx(v, base_ctx), v.kept.?, .{ .attrs = batch.items });
            try noteChanged(v, &u.changed, k.changed);
            try frames.pushKept(v, k);
            v.stats.restyles += 1;
        }
    }
    for (v.attrs.items) |a| {
        if (by_style.is(a.name, hidden_by_style)) continue;
        u.copy_ok = false;
        // Anything else can also matter to layout directly (form
        // control values, image sizes...), and to selectors through
        // pseudo-classes (:checked, :disabled, :lang()...) elsewhere
        // in the document.
        try u.touched.append(gpa, a.node);
        u.paint_only = false;
        u.structural = true;
        const roots = [_]*Node{try attrRestyles(v, u, base_ctx, a)};
        const k = try containers.restyleChange(.{ .gpa = gpa, .scratch = v.scratch.allocator(), .doc = v.doc, .sheets = v.sheets, .text = v.text, .images = v.images }, frames.liveCtx(v, base_ctx), v.kept.?, .{ .roots = &roots });
        try noteChanged(v, &u.changed, k.changed);
        try frames.pushKept(v, k);
        v.stats.restyles += 1;
    }
}

/// The element whose subtree an attribute that matters beyond styles
/// restyles (after the restyles it needs first).
fn attrRestyles(v: *View, u: *UpdateScan, base_ctx: cascade.Context, a: View.AttrChange) !*Node {
    const gpa = v.gpa;
    if (std.mem.eql(u8, a.name, "lang") or std.mem.eql(u8, a.name, "dir")) return a.node;
    // An element opening or closing, entering or leaving the top
    // layer: what depends on the attribute (selectors with
    // [open], :open, :modal, :popover-open), then the element
    // itself (its ::backdrop, UA styles of open elements).
    // (A text area's rows and columns too: they size its own box,
    // which is laid out again; nothing else follows them but
    // selectors with the attribute. Typing a line more into one
    // doesn't style the document again.)
    const own_size = a.node.isHtml(.textarea) and (std.mem.eql(u8, a.name, "rows") or std.mem.eql(u8, a.name, "cols"));
    if (own_size or std.mem.eql(u8, a.name, "open") or (a.name.len > 0 and a.name[0] == 0)) {
        const k = try containers.restyleChange(.{ .gpa = gpa, .scratch = v.scratch.allocator(), .doc = v.doc, .sheets = v.sheets, .text = v.text, .images = v.images }, frames.liveCtx(v, base_ctx), v.kept.?, .{ .attr = .{ .element = a.node, .name = a.name } });
        try noteChanged(v, &u.changed, k.changed);
        try frames.pushKept(v, k);
        v.stats.restyles += 1;
        return a.node;
    }
    // A control (or a fieldset, with the controls in it)
    // enabled or disabled: what selectors relate to the
    // attribute and to :disabled, :enabled and the like on the
    // element; the validity of the forms and fieldsets around it
    // (a disabled control isn't validated); then the element and
    // what's in it.
    if (std.mem.eql(u8, a.name, "disabled")) {
        const k = try containers.restyleChange(.{ .gpa = gpa, .scratch = v.scratch.allocator(), .doc = v.doc, .sheets = v.sheets, .text = v.text, .images = v.images }, frames.liveCtx(v, base_ctx), v.kept.?, .{ .attr = .{ .element = a.node, .name = a.name } });
        try noteChanged(v, &u.changed, k.changed);
        try frames.pushKept(v, k);
        var els: std.ArrayList(*Node) = .empty;
        defer els.deinit(gpa);
        try els.append(gpa, a.node);
        var anc = a.node.parent;
        while (anc) |p| : (anc = p.parent) if (p.isHtml(.form) or p.isHtml(.fieldset)) try els.append(gpa, p);
        const kf = try containers.restyleChange(.{ .gpa = gpa, .scratch = v.scratch.allocator(), .doc = v.doc, .sheets = v.sheets, .text = v.text, .images = v.images }, frames.liveCtx(v, base_ctx), v.kept.?, .{ .form = els.items });
        try noteChanged(v, &u.changed, kf.changed);
        try frames.pushKept(v, kf);
        v.stats.restyles += 2;
        return a.node;
    }
    return v.doc.documentElement() orelse a.node;
}

/// update(): form control state, and step 3, the state.
fn updateValuesAndState(v: *View, u: *UpdateScan, base_ctx: cascade.Context) !void {
    const gpa = v.gpa;
    // Form control state (values, checkedness): what depends on it
    // restyled (the control, and the forms and fieldsets around it for
    // validity); the controls repainted.
    if (v.value_changes.items.len > 0) {
        var els: std.ArrayList(*Node) = .empty;
        defer els.deinit(gpa);
        for (v.value_changes.items) |n| {
            try els.append(gpa, n);
            var anc = n.parent;
            while (anc) |p| : (anc = p.parent) if (p.isHtml(.form) or p.isHtml(.fieldset)) try els.append(gpa, p);
            try v.repaints.append(gpa, n);
        }
        const k = try containers.restyleChange(.{ .gpa = gpa, .scratch = v.scratch.allocator(), .doc = v.doc, .sheets = v.sheets, .text = v.text, .images = v.images }, frames.liveCtx(v, base_ctx), v.kept.?, .{ .form = els.items });
        try noteChanged(v, &u.changed, k.changed);
        try frames.pushKept(v, k);
        v.stats.restyles += 1;
    }
    // 3. The state.
    if (v.state_changed) {
        const cx = v.ctx();
        const k = try containers.restyleChange(.{ .gpa = gpa, .scratch = v.scratch.allocator(), .doc = v.doc, .sheets = v.sheets, .text = v.text, .images = v.images }, frames.liveCtx(v, cx), v.kept.?, .{ .state = v.kept.?.state });
        v.stats.restyles += 1;
        try noteChanged(v, &u.changed, k.changed);
        try frames.pushKept(v, k);
        v.kept_time = cx.time;
    }
}

/// update(), step 4: transitions the changes start (from the styles
/// before them, `old_styles`), and the animations they add or remove.
fn updateTransitions(v: *View, u: *UpdateScan, old_styles: *const cascade.Styles) !void {
    const gpa = v.gpa;
    if (u.changed) |c| if (c.items.len > 0) {
        // (A copy: noteChanged below grows or frees the list.)
        const these = try gpa.dupe(*Node, c.items);
        defer gpa.free(these);
        var started: std.ArrayList(*Node) = .empty;
        defer started.deinit(gpa);
        for (these) |n| {
            const os = old_styles.get(n) orelse continue;
            const ns = v.kept.?.styles.get(n) orelse continue;
            var any = false;
            if (os != ns and try v.timeline.startTransitions(n, timeline_mod.element, os, ns)) any = true;
            // (And its pseudo-elements'.)
            const ops = old_styles.pseudoOf(n);
            const nps = v.kept.?.styles.pseudoOf(n);
            inline for (std.meta.fields(cascade.PseudoStyles)) |f| {
                if (@field(ops, f.name)) |o| if (@field(nps, f.name)) |x| if (o != x) {
                    if (try v.timeline.startTransitions(n, cascade.pseudoKey(@field(selector.PseudoElement, f.name)), o, x)) any = true;
                };
            }
            if (any) try started.append(gpa, n);
        }
        if (started.items.len > 0) {
            const k = try containers.restyleChange(.{ .gpa = gpa, .scratch = v.scratch.allocator(), .doc = v.doc, .sheets = v.sheets, .text = v.text, .images = v.images }, frames.liveCtx(v, v.ctx()), v.kept.?, .{ .moving = started.items });
            try noteChanged(v, &u.changed, k.changed);
            try frames.pushKept(v, k);
            v.stats.restyles += 1;
        }
        try v.timeline.syncAnimations(&v.kept.?.styles, these);
        // Elements shown or hidden (display: none): the animations
        // below them start or are cancelled.
        var below: std.ArrayList(*Node) = .empty;
        defer below.deinit(gpa);
        for (these) |n| {
            const os = old_styles.get(n) orelse continue;
            const ns = v.kept.?.styles.get(n) orelse continue;
            if ((os.display == .none) == (ns.display == .none)) continue;
            var it = n.first_child;
            while (it) |x| : (it = x.nextInTree(n)) if (x.isElement()) try below.append(gpa, x);
        }
        if (below.items.len > 0) try v.timeline.syncAnimations(&v.kept.?.styles, below.items);
    };
    // (Which styles changed isn't known: every element's animations are
    // checked, so ones that start, stop or restart, as when an element
    // is shown again, do.)
    if (u.changed == null) try v.timeline.syncAll(&v.kept.?.styles);
}

/// update(), step 5: time, what animates or transitions (and what
/// stopped).
fn updateTime(v: *View, u: *UpdateScan, only_time: bool) !void {
    if (!v.tick) return;
    const gpa = v.gpa;
    var moving: std.ArrayList(*Node) = .empty;
    defer moving.deinit(gpa);
    try v.timeline.moving(&moving, gpa);
    if (moving.items.len == 0) return;
    // (Only time moved on for them: styled from the animation
    // cache.)
    v.anim_cache.tick = true;
    defer v.anim_cache.tick = false;
    const misses = v.anim_cache.misses;
    const k = try containers.restyleChange(.{ .gpa = gpa, .scratch = v.scratch.allocator(), .doc = v.doc, .sheets = v.sheets, .text = v.text, .images = v.images }, frames.liveCtx(v, v.ctx()), v.kept.?, .{ .moving = moving.items });
    try noteChanged(v, &u.changed, k.changed);
    try frames.pushKept(v, k);
    v.stats.restyles += 1;
    // (Every style it made came from the animation cache.)
    u.tick_styles = only_time and k.changed != null and k.first == null and v.anim_cache.misses == misses;
    if (view_mod.debug_why and !u.tick_styles) log.info("tick styles kept: only time {}, changed known {}, one pass {}, computed in full {d}", .{ only_time, k.changed != null, k.first == null, v.anim_cache.misses - misses });
}

/// update(), paint-only: the boxes take the new styles, the list is
/// repainted where they are painted. Returns whether the frame is full,
/// or null when the boxes can't simply take the styles.
fn updatePaintOnly(v: *View, u: *UpdateScan, new_styles: *const cascade.Styles, mark: *i96) !?bool {
    const gpa = v.gpa;
    var boxes: std.ArrayList(*Box) = .empty;
    defer boxes.deinit(gpa);
    const changed_list: ?[]const *Node = if (u.changed) |c| c.items else null;
    _ = try restyle.applyPaintOnlyBoxes(gpa, &v.layout.?, v.layout_styles.?, new_styles, changed_list, &boxes) orelse return null;
    v.layout_styles = new_styles;
    v.stats.paint_only += 1;
    frames.lap(v, mark, &v.stats.layout_ns);
    defer frames.lap(v, mark, &v.stats.paint_ns);
    // (Once the list is up to date: nothing reads the styles
    // before these again.)
    defer if (u.tick_styles) frames.dropTickStyles(v);
    // Elements to repaint (their rendering changed without a
    // style change: caret, selection, value).
    for (v.repaints.items) |n| if (v.layout.?.boxes.get(n)) |b| {
        for (boxes.items) |x| {
            if (x == b) break;
        } else try boxes.append(gpa, b);
    };
    // (A list to be built anew: nothing to update in it; but
    // not copying what these boxes painted in the old one.)
    if (v.list_stale) {
        if (boxes.items.len != 0) {
            v.list_copy = false;
            v.list_gen = 0;
        }
        return true;
    }
    if (boxes.items.len == 0) return false;
    // (updateDamage grows its list in the list's arena.)
    // zlinter-disable-next-line require_errdefer_dealloc - dmg is in the list's arena, which frees it with the list
    var dmg: std.ArrayList(paint.Damage) = .empty;
    if (v.list_updates < max_list_updates and try paint.updateDamage(v.list_arena.allocator(), &v.list.?, &v.layout.?, v.text, boxes.items, &dmg)) {
        v.list_updates += 1;
        v.stats.list_updates += 1;
        try v.acc_replaced.appendSlice(gpa, dmg.items);
        for (dmg.items) |d| if (d.rect) |r| try v.acc_damage.append(gpa, r);
        return false;
    }
    // (Painting styles the list doesn't: no copying from it.)
    v.list_stale = true;
    v.list_copy = false;
    v.list_gen = 0;
    return true;
}

/// Debugging (debug_why): why update() lays out again.
fn logWhy(v: *View, u: *const UpdateScan, new_styles: *const cascade.Styles) void {
    log.info("relayout: paint_only {}, touched {d}, changed {?d}", .{ u.paint_only, u.touched.items.len, if (u.changed) |c| c.items.len else null });
    const c = u.changed orelse return;
    for (c.items) |n| {
        const os = v.layout_styles.?.get(n) orelse continue;
        const ns = new_styles.get(n) orelse continue;
        if (os == ns) continue;
        const e = n.asElement() orelse continue;
        @setEvalBranchQuota(1000000);
        inline for (std.meta.fields(@import("../style/computed.zig").ComputedStyle)) |fld| {
            if (!@import("../style/diff.zig").deepEql(fld.type, @field(os.*, fld.name), @field(ns.*, fld.name))) log.info("  <{s} id={s}> {s}", .{ e.local_name, e.getAttribute("id") orelse "", fld.name });
        }
    }
}

/// update(): a new layout, reusing the unchanged boxes. Returns whether
/// the frame is full.
fn updateRelayout(v: *View, u: *UpdateScan, new_styles: *const cascade.Styles, mark: *i96) !bool {
    const gpa = v.gpa;
    // (The previous result as it is: its index of boxes is read below.)
    const prev = v.layout.?;
    // Text changed (or styles in ways that decide no layout by
    // themselves) and no node came or went: when the layout comes out
    // with everything where it was, the list is updated in place.
    const in_place = !u.structural and !v.list_stale and v.list_updates < max_list_updates and
        (if (u.changed) |c| restyle.paintOnlyChanges(v.layout_styles.?, new_styles, c.items) else false);
    const a = try frames.newLayoutArena(v);
    v.layout = try layout.relayoutDocument(a, .{ .doc = v.doc, .styles = new_styles, .viewport = frames.viewport(v), .text = v.text, .images = v.images }, .{ .prev = &prev, .prev_styles = v.layout_styles.?, .touched = u.touched.items, .track = if (in_place) &v.track else null });
    v.layout_styles = new_styles;
    v.stats.relayouts += 1;
    frames.lap(v, mark, &v.stats.layout_ns);
    defer frames.lap(v, mark, &v.stats.paint_ns);
    if (in_place) {
        var boxes: std.ArrayList(*Box) = .empty;
        defer boxes.deinit(gpa);
        for (v.repaints.items) |n| if (v.layout.?.boxes.get(n)) |b| try boxes.append(gpa, b);
        // (updateDamage grows its list in the list's arena.)
        var dmg: std.ArrayList(paint.Damage) = .empty;
        if (try paint.updateRelayout(&v.list.?, .{ .arena = v.list_arena.allocator(), .scratch = gpa, .res = &v.layout.?, .prev_boxes = &prev.boxes, .prev_root = prev.root, .track = &v.track, .text = v.text }, boxes.items, &dmg)) {
            v.list_updates += 1;
            v.stats.list_updates += 1;
            try v.acc_replaced.appendSlice(gpa, dmg.items);
            for (dmg.items) |d| if (d.rect) |r| try v.acc_damage.append(gpa, r);
            return false;
        }
    }
    // Built when next needed (flush(), the frame or a hit test), copying
    // what subtrees painted in the list there is when they were reused
    // as they were laid out (if it was built from the layout before:
    // one relayout since), but for what is repainted (form controls'
    // states, carets): the spans around them are forgotten.
    const copy = u.copy_ok and !v.list_stale and v.list_gen == prev.gen;
    if (copy) for (v.repaints.items) |n| if (v.layout.?.boxes.get(n)) |b| {
        var x: ?*Box = b;
        while (x) |y| : (x = y.parent) y.span_list = 0;
    };
    v.list_stale = true;
    v.list_copy = copy;
    return true;
}
