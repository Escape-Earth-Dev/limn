//! View: frames, the computations behind them (styles, layout, display
//! list) and the memory their chains hold on to.

const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.view);
const dom = @import("../dom.zig");
const Node = dom.Node;
const stylesheet = @import("../style/stylesheet.zig");
const Stylesheet = stylesheet.Stylesheet;
const cascade = @import("../style/cascade.zig");
const containers = @import("../style/containers.zig");
const layout = @import("../layout/layout.zig");
const paint = @import("../paint/display_list.zig");
const ChunkArena = @import("../chunk_arena.zig").ChunkArena;
const hit = @import("../interact/hit.zig");
const Hit = hit.Hit;
const engine = @import("../interact/engine.zig");
const Frame = view_mod.Frame;
const Rect = view_mod.Rect;
const scrolling = @import("scrolling.zig");
const updates = @import("updates.zig");
const view_mod = @import("../view.zig");
const View = view_mod.View;

/// Lists built copying from the one before, at most, before one is built
/// anew (each holds on to the arenas of those it copied from).
const max_list_chain = 32;
/// See view.max_chain.
const chain_growth = 2;

/// Applies the changes since the last frame and reports the display
/// list and what changed in it since the last frame. The frame is valid
/// until the next call (or a change of the document).
pub fn frame(v: *View) !Frame {
    // (Events queued as tasks by default actions are dispatched at the
    // rendering opportunity.)
    try engine.runTasks(v);
    try v.flush();
    v.damage.clearRetainingCapacity();
    v.replaced.clearRetainingCapacity();
    std.mem.swap(std.ArrayList(Rect), &v.damage, &v.acc_damage);
    std.mem.swap(std.ArrayList(paint.Damage), &v.replaced, &v.acc_replaced);
    // (Command ranges of several updates don't compose: only the
    // rectangles are reported then.)
    if (v.acc_updates > 1) v.replaced.clearRetainingCapacity();
    const full = v.acc_full;
    v.acc_full = false;
    v.acc_updates = 0;
    v.rewritten = v.acc_rewritten;
    v.acc_rewritten = false;
    return if (full) fullFrame(v) else partialFrame(v);
}

/// Applies the changes made so far (styles, layout and display list up
/// to date), keeping what changed for the next frame.
pub fn flush(v: *View) !void {
    try v.flushLayout();
    try ensureList(v);
}

/// The display list built anew if it is behind the layout.
fn ensureList(v: *View) !void {
    if (!v.list_stale) return;
    var mark = now(v);
    try buildListFrom(v, v.list_copy);
    lap(v, &mark, &v.stats.paint_ns);
}

/// Applies the changes made so far to the styles and the layout (what
/// focus, focusability, scrolling and geometry read); a display list
/// that has to be built anew waits for the frame or a hit test. (As in
/// Blink, where script and focus bring the document to a clean layout,
/// hit tests to before painting, LocalFrameView::
/// UpdateAllLifecyclePhasesExceptPaint, and only the frame's lifecycle
/// update paints.) Opening a dialog, then focusing in it, builds the
/// list once.
pub fn flushLayout(v: *View) !void {
    const flushed = flushChanges(v);
    // (Scroll offsets are in the list as translations: rewritten after
    // any update that didn't paint them anew.)
    try scrolling.clampScrolls(v);
    try scrolling.applyScrolls(v);
    return flushed;
}

/// flushLayout() but for the scroll offsets.
fn flushChanges(v: *View) !void {
    if (v.needs_sheets) {
        try loadSheets(v);
        v.needs_full = true;
    }
    // (Images changed where containers are measured: their sizes read
    // the images', and the styles follow them.)
    if (v.images_changed) if (v.kept) |k| {
        if (k.first != null) v.needs_full = true;
    };
    if (v.needs_full or v.list == null) {
        try rebuild(v);
        v.acc_full = true;
        return;
    }
    if (v.muts.items.len == 0 and v.attrs.items.len == 0 and v.value_changes.items.len == 0 and v.repaints.items.len == 0 and !v.state_changed and !v.tick and !v.images_changed) return;
    if (chainFull(v)) {
        // Start over (releases what the chains hold on to).
        try rebuild(v);
        v.acc_full = true;
        return;
    }
    if (try updates.update(v)) v.acc_full = true;
    v.acc_updates += 1;
}

/// The display list of the last frame (null before the first).
pub fn displayList(v: *const View) ?*const paint.DisplayList {
    return if (v.list) |*l| l else null;
}

/// The element at (x, y) (viewport coordinates) in the last frame, like
/// document.elementFromPoint(). Null before the first frame or outside
/// the viewport.
pub fn hitTest(v: *View, x: f32, y: f32) ?Hit {
    // (Hit testing reads the list's runs: one behind the layout is
    // built now.)
    ensureList(v) catch return null;
    const l = v.list orelse return null;
    const res = v.layout orelse return null;
    return hit.hitTestCached(&l, res.root, x, y, .{ v.width, v.height }, .{ .cache = &v.hit_cache, .gpa = v.gpa, .epoch = v.scroll_epoch, .viewport_h = v.height });
}

/// The layout of the last frame.
pub fn layoutResult(v: *View) ?*layout.LayoutResult {
    return if (v.layout) |*l| l else null;
}

/// The styles of the last frame.
pub fn styles(v: *const View) ?*const cascade.Styles {
    return if (v.kept) |k| &k.styles else null;
}

fn fullFrame(v: *View) Frame {
    return .{ .list = &v.list.?, .full = true, .damage = &.{}, .replaced = &.{}, .rewritten = true };
}

fn partialFrame(v: *View) Frame {
    return .{ .list = &v.list.?, .full = false, .damage = v.damage.items, .replaced = v.replaced.items, .rewritten = v.rewritten };
}

pub fn now(v: *const View) i96 {
    const io = v.io orelse return 0;
    return std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
}

pub fn lap(v: *const View, mark: *i96, acc: *u64) void {
    if (v.io == null) return;
    const t = now(v);
    acc.* += @intCast(@max(0, t - mark.*));
    mark.* = t;
}

/// The style context of the document now (state, time, timeline).
pub fn ctx(v: *View) cascade.Context {
    var st = v.state;
    st.quirks = false;
    return .{
        .viewport_width = v.width,
        .viewport_height = v.height,
        .text = v.text,
        .state = st,
        .prefers_dark = v.prefers_dark,
        .prefers_reduced_motion = v.prefers_reduced_motion,
        .device_pixel_ratio = v.device_pixel_ratio,
        .base_url = v.base_url,
        .time = v.time,
        .io = if (v.serial) null else v.io,
        .rule_index = v.rule_index,
        .effects = v.timeline.effects(),
    };
}

/// `cx` for the incremental restyles of update(): with the animation
/// cache (not with container queries: their styles are computed twice,
/// from different styles).
pub fn liveCtx(v: *View, cx: cascade.Context) cascade.Context {
    var out = cx;
    out.anim_cache = if (v.kept.?.first == null) &v.anim_cache else null;
    return out;
}

pub fn viewport(v: *const View) layout.Viewport {
    return .{ .width = v.width, .height = v.height, .io = if (v.serial) null else v.io };
}

pub fn loadSheets(v: *View) !void {
    freeSheets(v);
    v.author = try cascade.documentStylesheets(v.gpa, v.doc, v.loader, v.base_url);
    v.sheets = try v.gpa.alloc(*const Stylesheet, v.author.len + 1);
    v.sheets[0] = v.ua;
    for (v.author, 0..) |*s, i| v.sheets[i + 1] = s;
    v.rule_index = try cascade.RuleIndex.build(v.gpa, v.sheets);
    v.needs_sheets = false;
}

pub fn freeSheets(v: *View) void {
    // (Styles point into the sheets: they go first.)
    dropStyles(v);
    if (v.rule_index) |ri| ri.deinit();
    v.rule_index = null;
    for (v.author) |*s| s.deinit();
    v.gpa.free(v.author);
    v.gpa.free(v.sheets);
    v.author = &.{};
    v.sheets = &.{};
}

fn dropStyles(v: *View) void {
    // (The animation cache points into the styles.)
    v.anim_cache.clear();
    // (The layout and list point into the styles.)
    dropLayout(v);
    for (v.kept_chain.items) |k| {
        k.deinit();
        v.gpa.destroy(k);
    }
    v.kept_chain.clearRetainingCapacity();
    if (v.kept) |k| {
        k.deinit();
        v.gpa.destroy(k);
    }
    v.kept = null;
    v.layout_styles = null;
    _ = v.scratch.reset(.retain_capacity);
}

fn dropLayout(v: *View) void {
    v.list = null;
    v.list_stale = false;
    v.list_arena.reset();
    releaseListChain(v);
    v.layout = null;
    for (v.layout_arenas.items) |*a| {
        a.reset();
        v.arena_pool.append(v.gpa, a.*) catch a.deinit();
    }
    v.layout_arenas.clearRetainingCapacity();
}

pub fn newLayoutArena(v: *View) !Allocator {
    try v.layout_arenas.append(v.gpa, v.arena_pool.pop() orelse ChunkArena.init(v.gpa));
    return v.layout_arenas.items[v.layout_arenas.items.len - 1].allocator();
}

/// Everything computed anew.
fn rebuild(v: *View) !void {
    // (Transitions that ended go first: their elements are styled with
    // their targets.)
    v.timeline.now = v.time;
    var ended: std.ArrayList(*Node) = .empty;
    defer ended.deinit(v.gpa);
    try v.timeline.expire(&ended, v.gpa);
    dropStyles(v);
    const k = try v.gpa.create(containers.Kept);
    errdefer v.gpa.destroy(k);
    // (The animated elements are entered in the animation cache as they
    // are styled; not with container queries, see liveCtx().)
    var cx = v.ctx();
    cx.anim_cache = &v.anim_cache;
    errdefer v.anim_cache.clear();
    k.* = try containers.computeKept(.{ .gpa = v.gpa, .scratch = v.scratch.allocator(), .doc = v.doc, .sheets = v.sheets, .text = v.text, .images = v.images }, cx);
    if (k.first != null) v.anim_cache.clear();
    v.kept = k;
    v.kept_time = v.time;
    v.stats.full_styles += 1;
    v.timeline.now = v.time;
    try v.timeline.syncAll(&k.styles);
    v.timeline.markEnded();
    v.tick = false;
    const a = try newLayoutArena(v);
    v.layout = try layout.layoutDocument(a, v.doc, &k.styles, viewport(v), v.text, v.images);
    v.layout_styles = &k.styles;
    v.stats.full_layouts += 1;
    try buildList(v);
    v.muts.clearRetainingCapacity();
    v.attrs.clearRetainingCapacity();
    v.value_changes.clearRetainingCapacity();
    v.repaints.clearRetainingCapacity();
    v.state_changed = false;
    v.images_changed = false;
    v.needs_full = false;
}

fn buildList(v: *View) !void {
    return buildListFrom(v, false);
}

/// The arenas of the lists the list copied from go back to the pool.
fn releaseListChain(v: *View) void {
    for (v.list_chain.items) |*a| {
        a.reset();
        v.arena_pool.append(v.gpa, a.*) catch a.deinit();
    }
    v.list_chain.clearRetainingCapacity();
}

/// Builds the list; `copy`: copying what subtrees reused as they were
/// painted from the list there is (built from the layout before this
/// one and not updated since), which holds on to its arena.
fn buildListFrom(v: *View, copy: bool) !void {
    const from: ?*const paint.DisplayList = if (copy and v.list != null and v.list_updates == 0 and v.list_chain.items.len < max_list_chain) &v.list.? else null;
    if (from != null) {
        try v.list_chain.append(v.gpa, v.list_arena);
        v.list_arena = v.arena_pool.pop() orelse ChunkArena.init(v.gpa);
        v.list = try paint.buildWith(v.list_arena.allocator(), &v.layout.?, v.text, &v.list_bufs, from);
    } else {
        v.list_arena.reset();
        v.list = try paint.buildWith(v.list_arena.allocator(), &v.layout.?, v.text, &v.list_bufs, null);
        releaseListChain(v);
    }
    v.list_gen = v.layout.?.gen;
    v.list_stale = false;
    v.list_copy = false;
    v.list_updates = 0;
    v.stats.list_builds += 1;
}

fn chainFull(v: *View) bool {
    if (v.kept_chain.items.len >= view_mod.max_chain or v.layout_arenas.items.len >= view_mod.max_chain) return true;
    // (Checked every 8 updates: summing the arenas walks their chunks.)
    v.chain_checks +%= 1;
    if (v.chain_checks % 8 != 0) return false;
    const b = v.chainBytes();
    return b.chain > @max(view_mod.min_chain_bytes, chain_growth * b.base);
}

/// The memory held by the restyle chain (beyond its base: the complete
/// computation) and by the layout arenas beyond the first, and by those
/// bases.
pub fn chainBytes(v: *const View) struct { chain: usize, base: usize } {
    var chain: usize = 0;
    var base: usize = 0;
    for (v.kept_chain.items, 0..) |k, i| {
        if (i == 0) base += k.styles.arena.queryCapacity() else chain += k.styles.arena.queryCapacity();
    }
    if (v.kept) |k| {
        if (v.kept_chain.items.len == 0) base += k.styles.arena.queryCapacity() else chain += k.styles.arena.queryCapacity();
    }
    for (v.layout_arenas.items, 0..) |*a, i| {
        if (i == 0) base += a.queryCapacity() else chain += a.queryCapacity();
    }
    // (The animation cache goes with the chain.)
    chain += v.anim_cache.bytes();
    return .{ .chain = chain, .base = base };
}

pub fn pushKept(v: *View, k: containers.Kept) !void {
    const p = try v.gpa.create(containers.Kept);
    p.* = k;
    // (Computed without a restyle visiting what changed: the animation
    // cache doesn't know what it outdated.)
    if (k.changed == null) v.anim_cache.clear();
    try v.kept_chain.append(v.gpa, v.kept.?);
    v.kept = p;
}

/// The styles of animation frames are let go of as later frames
/// replace them, so that an animation going on doesn't fill the chain
/// (and bring on the pause of starting over, see max_chain, every few
/// seconds for as long as it runs).
///
/// Called at the end of an update in which only the time changed, whose
/// one restyle made every style from the animation cache
/// (Cascader.tickAnimated: the cached base with interpolated values, in
/// the new styles' own memory) and whose changes were all paint-only
/// (the boxes took the new styles, the list was updated from them). Such
/// styles (Kept.tick) are used by nothing but the style map and, through
/// it, the boxes and the list: the animation cache and the transitions
/// keep their own copies, and no layout was made from them. So one of
/// them that the current style map doesn't use any more (none of its
/// pages, none of the styles in the pages written since) is used by
/// nothing. Only those at the end of the chain are looked at: one
/// followed by other styles may be used by them (transitions start from
/// the styles before a change).
pub fn dropTickStyles(v: *View) void {
    const max_scan = 16;
    v.kept.?.tick = true;
    const cur = &v.kept.?.styles;
    const chain = v.kept_chain.items;
    var first = chain.len;
    while (first > 0 and chain.len - first < max_scan and chain[first - 1].tick) first -= 1;
    const run = chain[first..];
    if (run.len == 0) return;
    var used: [max_scan]bool = @splat(false);
    for (run, 0..) |k, i| {
        const a = &k.styles.arena;
        if (k.first != null or k.owns_index or k.owns_measure or k.styles.owns_share or k.styles.worker_arenas.items.len > 0) used[i] = true;
        if (a.owns(@intFromPtr(cur.subtree.ptr)) or a.owns(@intFromPtr(cur.keyframes.ptr)) or a.owns(@intFromPtr(cur.font_faces.ptr)) or a.owns(@intFromPtr(cur.counter_styles.ptr))) used[i] = true;
        if (cur.container_dependent) |cd| if (a.owns(@intFromPtr(cd.ptr))) {
            used[i] = true;
        };
    }
    inline for (.{ &cur.map, &cur.pseudo }) |m| {
        pages: for (m.pages, m.owned) |pg, own| {
            // (A page written since the run began: the current styles'
            // own, or one of the run's.)
            var recent = own;
            for (run, 0..) |k, i| if (k.styles.arena.owns(@intFromPtr(pg))) {
                used[i] = true;
                recent = true;
            };
            if (!recent) continue :pages;
            slots: for (pg) |slot| {
                if (slot.node == null) continue :slots;
                const at = @intFromPtr(slot.value);
                for (run, 0..) |k, i| if (!used[i] and k.styles.arena.owns(at)) {
                    used[i] = true;
                };
            }
        }
    }
    if (view_mod.debug_why) log.info("tick styles: {d} at the end of the chain, in use {any}", .{ run.len, used[0..run.len] });
    var w = first;
    for (run, 0..) |k, i| {
        if (used[i]) {
            chain[w] = k;
            w += 1;
        } else {
            k.deinit();
            v.gpa.destroy(k);
            v.stats.styles_dropped += 1;
        }
    }
    v.kept_chain.shrinkRetainingCapacity(w);
}
