//! A live document: the DOM, its style sheets, styles, layout and display
//! list, kept up to date as the document changes. Changes (DOM mutations,
//! attributes, the hover/active/focus state, the viewport) are batched and
//! applied by frame(), which updates only what they affect (incremental
//! restyle, relayout reusing unchanged boxes, the display list repainted in
//! place) and reports the display list and what changed in it (damage).
//!
//! The View never draws: renderers draw the display list (see
//! docs/renderer.md). Text is measured through the text backend given at
//! creation; image sizes come from the image backend.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("dom.zig");
const utf8 = @import("utf8.zig");
const Node = dom.Node;
const Document = dom.Document;
const html_parser = @import("html/parser.zig");
const stylesheet = @import("style/stylesheet.zig");
const Stylesheet = stylesheet.Stylesheet;
const cascade = @import("style/cascade.zig");
const bind = @import("bind.zig");
const control_mod = @import("layout/control.zig");
const containers = @import("style/containers.zig");
const selector = @import("css/selector.zig");
const layout = @import("layout/layout.zig");
const restyle = @import("layout/restyle.zig");
const Box = @import("layout/box.zig").Box;
const paint = @import("paint/display_list.zig");
const bounds = @import("paint/bounds.zig");
const text_mod = @import("text.zig");
const ChunkArena = @import("chunk_arena.zig").ChunkArena;
const hit = @import("interact/hit.zig");
pub const Hit = hit.Hit;
const engine = @import("interact/engine.zig");
const focus_mod = @import("interact/focus.zig");
const editing = @import("interact/editing.zig");
const scroll_mod = @import("interact/scroll.zig");
const bounds_mod = @import("paint/bounds.zig");
const timeline_mod = @import("style/timeline.zig");
pub const input = @import("interact/input.zig");
pub const event = @import("interact/event.zig");
pub const Input = input.Input;
pub const ReplaceText = input.ReplaceText;
pub const TextInputState = input.TextInputState;
pub const Event = event.Event;
/// A touch text menu's commands (View.editCommand).
pub const EditCommand = editing.Command;

pub const Rect = paint.RectF;
pub const State = selector.State;

pub const Options = struct {
    /// Viewport size in CSS px.
    width: f32,
    height: f32,
    device_pixel_ratio: f32 = 1,
    /// Measures text (fonts); required.
    text: text_mod.TextBackend,
    /// Natural sizes of images (none: images have no natural size).
    images: ?text_mod.ImageBackend = null,
    /// Fetches style sheets (<link rel=stylesheet>, @import).
    loader: ?stylesheet.Loader = null,
    base_url: []const u8 = "",
    /// Styling and layout of large documents run in parallel on its thread
    /// pool (same results); null: on the calling thread only.
    io: ?std.Io = null,
    /// A user-agent style sheet to share between views (else each view
    /// parses its own).
    ua: ?*const Stylesheet = null,
    prefers_dark: bool = false,
    prefers_reduced_motion: bool = false,
};

/// What frame() reports.
pub const Frame = struct {
    list: *const paint.DisplayList,
    /// Everything must be drawn again (the first frame, a new viewport, a
    /// display list built anew).
    full: bool,
    /// When not `full`: the areas (document coordinates) whose pixels may
    /// have changed. Empty: nothing changed.
    damage: []const Rect,
    /// When not `full`: the command ranges of the list that were replaced
    /// (for renderers that cache per command).
    replaced: []const paint.Damage,
    /// Commands outside `replaced` changed in place (scroll offsets'
    /// translations): a renderer keeping a copy of the list must take it
    /// again.
    rewritten: bool = false,
};

/// How a frame was produced (counters for tests and benchmarks).
pub const Stats = struct {
    full_styles: u32 = 0,
    restyles: u32 = 0,
    paint_only: u32 = 0,
    relayouts: u32 = 0,
    full_layouts: u32 = 0,
    list_builds: u32 = 0,
    list_updates: u32 = 0,
    /// Animation frames' styles let go of before starting over
    /// (View.dropTickStyles).
    styles_dropped: u32 = 0,
    /// Time spent (with an Io): styles, layout, display list (ns).
    style_ns: u64 = 0,
    layout_ns: u64 = 0,
    paint_ns: u64 = 0,
};

/// Debugging: print why updates need a new layout.
pub var debug_why = false;

/// Relayouts (and restyles) chained before the memory they hold on to is
/// released by starting over: when the chains hold more than
/// `chain_growth` times what a complete computation holds (and at least
/// `min_chain_bytes`), or are `max_chain` long. Starting over costs a
/// complete computation; by memory, its cost is spread over updates in
/// proportion to what they did.
pub var max_chain: usize = 1024;
const chain_growth = 2;
/// (An app with memory to spare can have fewer of those pauses.)
pub var min_chain_bytes: usize = 4 << 20;
/// Display list updates in place before the list is built anew (its arena
/// only grows).
const max_list_updates = 256;
/// Lists built copying from the one before, at most, before one is built
/// anew (each holds on to the arenas of those it copied from).
const max_list_chain = 32;

pub const View = struct {
    gpa: Allocator,
    io: ?std.Io,
    /// Style and lay out on the calling thread only, although `io` is set
    /// (benchmarks: the stage timers need `io`).
    serial: bool = false,
    doc: *Document,
    text: text_mod.TextBackend,
    images: ?text_mod.ImageBackend,
    loader: ?stylesheet.Loader,
    base_url: []const u8,
    ua: *const Stylesheet,
    owned_ua: ?*Stylesheet = null,
    author: []Stylesheet = &.{},
    sheets: []*const Stylesheet = &.{},
    rule_index: ?*cascade.RuleIndex = null,
    /// Container sizes of container-query passes.
    scratch: std.heap.ArenaAllocator,

    width: f32,
    height: f32,
    device_pixel_ratio: f32,
    prefers_dark: bool,
    prefers_reduced_motion: bool,
    time: f64 = 0,
    /// The time the current styles were computed for.
    kept_time: f64 = 0,
    state: State = .{},

    /// The current styles, and the earlier ones they (or the layout) still
    /// point into.
    kept: ?*containers.Kept = null,
    kept_chain: std.ArrayList(*containers.Kept) = .empty,
    /// The styles the layout's boxes use.
    layout_styles: ?*const cascade.Styles = null,
    /// The layout, and the arenas of the layouts it reuses boxes from.
    layout: ?layout.LayoutResult = null,
    layout_arenas: std.ArrayList(ChunkArena) = .empty,
    arena_pool: std.ArrayList(ChunkArena) = .empty,
    /// The display list (in its own arena; it points into the layout).
    list: ?paint.DisplayList = null,
    list_arena: ChunkArena,
    /// The arenas of the lists it copied parts from (paint.buildWith()),
    /// which their commands point into.
    list_chain: std.ArrayList(ChunkArena) = .empty,
    /// The display list builds' growing lists (capacity kept).
    list_bufs: paint.BuildBuffers = .{},
    /// The list is behind the layout and is built anew when next needed
    /// (the frame, a hit test): updates between frames (input handling,
    /// dialogs, focus) bring the styles and the layout up to date only.
    list_stale: bool = false,
    /// The stale list is to be built copying from the list there is: one
    /// relayout since it was built, and nothing else that keeps it from
    /// copying (see relayout).
    list_copy: bool = false,
    /// The layout the list was built from (LayoutResult.gen); 0 when the
    /// list there is no longer paints that layout's styles.
    list_gen: u32 = 0,
    chain_checks: u32 = 0,
    /// Commands were rewritten in place (Frame.rewritten).
    acc_rewritten: bool = false,
    rewritten: bool = false,
    /// Where the display list's runs are on the canvas (for hit testing).
    hit_cache: hit.Cache = .{},
    /// What the last relayout reused (for updating the list in place).
    track: layout.Track,
    /// The indices of the list's scroll and sticky translations
    /// (applyScrolls), for the list with this id after so many updates.
    scroll_cmds: std.ArrayList(u32) = .empty,
    scroll_cmds_list: u32 = 0,
    scroll_cmds_updates: u32 = 0,
    scroll_cmds_len: usize = 0,
    list_updates: u32 = 0,

    /// Changes since the last frame.
    muts: std.ArrayList(cascade.Mutation) = .empty,
    attrs: std.ArrayList(AttrChange) = .empty,
    /// Form controls whose value or checkedness changed (restyled for what
    /// depends on them; repainted) and elements to repaint (caret,
    /// selection).
    value_changes: std.ArrayList(*Node) = .empty,
    repaints: std.ArrayList(*Node) = .empty,
    /// Elements whose scroll offset changed (the root element: the
    /// viewport's): their translations in the display list are rewritten.
    scroll_changes: std.ArrayList(*Node) = .empty,
    /// Elements scrolled away from their start (kept within what they can
    /// scroll as their content changes: clampScrolls).
    scrolled: std.ArrayList(*Node) = .empty,
    state_changed: bool = false,
    /// Images came or changed since the last frame (imageChanged()).
    images_changed: bool = false,
    /// Everything is computed anew at the next frame.
    needs_full: bool = true,
    /// The style sheets are collected from the document again.
    needs_sheets: bool = false,

    /// What the last frame() reported.
    damage: std.ArrayList(Rect) = .empty,
    /// Elements lately found by id (elementById).
    id_cache: [32]?*Node = @splat(null),
    replaced: std.ArrayList(paint.Damage) = .empty,
    /// What changed since then (updates can happen between frames: input
    /// needs the layout up to date).
    acc_full: bool = false,
    acc_damage: std.ArrayList(Rect) = .empty,
    acc_replaced: std.ArrayList(paint.Damage) = .empty,
    acc_updates: u32 = 0,
    stats: Stats = .{},
    /// Input handling: pointers, focus, events (interact/engine.zig).
    ix: engine.Interaction = .{},
    /// CSS animations and transitions over time.
    timeline: timeline_mod.Timeline,
    /// The animated elements' styles before their animations, kept between
    /// frames (style/anim_cache.zig): they point into the styles.
    anim_cache: cascade.AnimCache,
    /// The time moved with something moving: those elements are restyled.
    tick: bool = false,
    /// The document's bindings (bind.scan()), and whether they are out of
    /// date (attributes or elements changed).
    binds: std.ArrayList(bind.Binding) = .empty,
    binds_stale: bool = true,
    /// The bindings by key: indices into `binds`, those of a key together
    /// (in document order), and where each key's are (start, count). A
    /// model with thousands of keys sets one without looking at the rest.
    bind_order: std.ArrayList(u32) = .empty,
    bind_groups: std.StringHashMapUnmanaged(BindGroup) = .empty,
    /// Where the focus goes back to when the modal dialog closes.
    dialog_return_focus: ?*Node = null,

    const AttrChange = struct { node: *Node, name: []const u8, old: ?[]const u8 = null };
    const BindGroup = struct { start: u32, count: u32 };

    /// A view of the HTML document `html` (parsed into a document the view
    /// owns).
    pub fn initHtml(gpa: Allocator, html: []const u8, opts: Options) !*View {
        const doc = try html_parser.parse(gpa, html, .{});
        errdefer doc.destroy();
        return init(gpa, doc, opts);
    }

    /// A view of `doc`, which the view takes over (destroyed with it).
    pub fn init(gpa: Allocator, doc: *Document, opts: Options) !*View {
        const v = try gpa.create(View);
        errdefer gpa.destroy(v);
        v.* = .{
            .gpa = gpa,
            .io = opts.io,
            .doc = doc,
            .text = opts.text,
            .images = opts.images,
            .loader = opts.loader,
            .base_url = opts.base_url,
            .ua = undefined,
            .scratch = .init(gpa),
            .width = opts.width,
            .height = opts.height,
            .device_pixel_ratio = opts.device_pixel_ratio,
            .prefers_dark = opts.prefers_dark,
            .prefers_reduced_motion = opts.prefers_reduced_motion,
            .list_arena = .init(gpa),
            .timeline = .init(gpa),
            .anim_cache = .init(gpa),
            .track = .{ .gpa = gpa },
        };
        if (opts.ua) |ua| v.ua = ua else {
            const ua = try gpa.create(Stylesheet);
            errdefer gpa.destroy(ua);
            ua.* = try Stylesheet.userAgent(gpa);
            v.owned_ua = ua;
            v.ua = ua;
        }
        errdefer if (v.owned_ua) |ua| {
            ua.deinit();
            gpa.destroy(ua);
        };
        try v.loadSheets();
        return v;
    }

    pub fn deinit(v: *View) void {
        const gpa = v.gpa;
        // (Styles, layout and list go with the sheets.)
        v.freeSheets();
        for (v.arena_pool.items) |*a| a.deinit();
        v.arena_pool.deinit(gpa);
        v.layout_arenas.deinit(gpa);
        v.kept_chain.deinit(gpa);
        v.list_arena.deinit();
        for (v.list_chain.items) |*a| a.deinit();
        v.list_chain.deinit(gpa);
        v.list_bufs.deinit();
        if (v.owned_ua) |ua| {
            ua.deinit();
            gpa.destroy(ua);
        }
        v.scratch.deinit();
        v.muts.deinit(gpa);
        v.attrs.deinit(gpa);
        v.value_changes.deinit(gpa);
        v.repaints.deinit(gpa);
        v.scroll_changes.deinit(gpa);
        v.scrolled.deinit(gpa);
        v.damage.deinit(gpa);
        v.replaced.deinit(gpa);
        v.acc_damage.deinit(gpa);
        v.acc_replaced.deinit(gpa);
        v.ix.deinit(gpa);
        v.binds.deinit(gpa);
        v.bind_order.deinit(gpa);
        v.track.deinit();
        v.scroll_cmds.deinit(gpa);
        v.bind_groups.deinit(gpa);
        v.hit_cache.deinit(gpa);
        v.timeline.deinit();
        v.anim_cache.deinit();
        v.doc.destroy();
        gpa.destroy(v);
    }

    // ------------------------------------------------------------------
    // Inputs

    /// A new viewport size (or pixel ratio): restyled and laid out anew.
    pub fn resize(v: *View, width: f32, height: f32, device_pixel_ratio: f32) void {
        if (width == v.width and height == v.height and device_pixel_ratio == v.device_pixel_ratio) return;
        v.width = width;
        v.height = height;
        v.device_pixel_ratio = device_pixel_ratio;
        v.needs_full = true;
    }

    /// The user's preferences (prefers-color-scheme, prefers-reduced-motion
    /// and the color schemes they select): restyled and laid out anew.
    pub fn setPreferences(v: *View, dark: bool, reduced_motion: bool) void {
        if (dark == v.prefers_dark and reduced_motion == v.prefers_reduced_motion) return;
        v.prefers_dark = dark;
        v.prefers_reduced_motion = reduced_motion;
        v.needs_full = true;
    }

    /// The dynamic state (:hover, :active, :focus, :target ...).
    pub fn setState(v: *View, st: State) void {
        if (std.meta.eql(st, v.state)) return;
        v.state = st;
        v.state_changed = true;
    }

    /// The time (seconds, the host's clock): CSS animations, scroll
    /// animations and the caret's blinking follow it.
    pub fn setTime(v: *View, t: f64) void {
        if (t == v.time) return;
        v.time = t;
        v.timeline.now = t;
        // (Only what animates or transitions changes with time.)
        if (v.timeline.active()) v.tick = true;
        // (The touch caret handle's time is up.)
        if (v.ix.handle_hide_at) |at| if (t >= at) editing.hideHandle(v) catch {};
    }

    /// Whether something is animating (the host should keep making frames).
    pub fn animating(v: *const View) bool {
        return v.ix.scroll_anims.items.len > 0 or v.timeline.active();
    }

    /// When nothing animates now: the time (seconds, the host's clock) at
    /// which something starts to (a delayed animation), for the host to
    /// wake up then. Null: nothing will by itself.
    pub fn nextWake(v: *const View) ?f64 {
        const timeline = v.timeline.nextWake();
        const handle = v.ix.handle_hide_at orelse return timeline;
        return if (timeline) |x| @min(x, handle) else handle;
    }

    /// Lets go of the memory that updates have held on to (see max_chain), by
    /// working everything out afresh: for when the app isn't on screen, and
    /// the time it takes doesn't show. The next frame is a full one.
    pub fn compact(v: *View) !void {
        if (v.list == null) return;
        v.needs_full = true;
        try v.flush();
        // (Starting over only sets the layouts' arenas aside for the next
        // updates, chunks and all, and keeps the spare chunks of the ones in
        // use: as much memory again as the chains held. That goes too.)
        for (v.arena_pool.items) |*a| a.deinit();
        v.arena_pool.clearAndFree(v.gpa);
        for (v.layout_arenas.items) |*a| a.trimSpare(0);
        v.list_arena.trimSpare(0);
    }

    /// Something about an image changed (it loaded, or its size): what is
    /// laid out with an image whose size is another now is laid out again,
    /// and everything is painted again. (The styles stay: none depends on
    /// an image, but where container queries have containers measured, and
    /// there everything is computed anew.)
    pub fn imageChanged(v: *View) void {
        v.images_changed = true;
    }

    // ------------------------------------------------------------------
    // DOM changes (applied at the next frame)

    pub fn createElement(v: *View, name: []const u8) !*Node {
        var buf: [64]u8 = undefined;
        const lower = if (name.len <= buf.len) std.ascii.lowerString(&buf, name) else name;
        return v.doc.createElement(dom.Tag.fromName(lower), .html, lower);
    }

    pub fn createText(v: *View, s: []const u8) !*Node {
        return v.doc.createText(s);
    }

    /// Replaces the data of a text node.
    pub fn setText(v: *View, text_node: *Node, s: []const u8) !void {
        std.debug.assert(text_node.data == .text);
        if (std.mem.eql(u8, text_node.data.text.items, s)) return;
        try v.doc.setText(text_node, s);
        try v.noteText(text_node);
    }

    /// Replaces the children of `el` with one text node (none for "").
    pub fn setTextContent(v: *View, el: *Node, s: []const u8) !void {
        // One text child already: its data changes.
        if (el.first_child) |fc| if (fc == el.last_child and fc.data == .text) {
            if (s.len == 0) return v.remove(fc);
            return v.setText(fc, s);
        };
        while (el.first_child) |c| try v.remove(c);
        if (s.len > 0) try v.appendChild(el, try v.createText(s));
    }

    pub fn setAttribute(v: *View, el: *Node, name: []const u8, value: []const u8) !void {
        const e = el.asElement() orelse return error.NotAnElement;
        const old = e.getAttribute(name);
        if (old) |o| if (std.mem.eql(u8, o, value)) return;
        try e.setAttribute(v.doc, name, value);
        // (The value before stays in the document's memory.)
        try v.noteAttrFrom(el, name, old orelse "");
    }

    pub fn removeAttribute(v: *View, el: *Node, name: []const u8) !void {
        const e = el.asElement() orelse return error.NotAnElement;
        const old = e.getAttribute(name);
        if (!e.removeAttribute(name)) return;
        try v.noteAttrFrom(el, name, old orelse "");
    }

    /// Inserts `child` (moved from where it is) into `parent` before `ref`
    /// (null: at the end).
    pub fn insertBefore(v: *View, parent: *Node, child: *Node, ref: ?*Node) !void {
        // (As the DOM's pre-insert: before itself is before its next
        // sibling; a ref elsewhere, or a parent inside the child, is an
        // error, not a broken tree.)
        const before = if (ref == child) child.next_sibling else ref;
        if (before) |r| if (r.parent != parent) return error.NotFound;
        if (child.isInclusiveAncestorOf(parent)) return error.HierarchyRequest;
        if (child.parent != null) try v.remove(child);
        parent.insertBefore(child, before);
        try v.muts.append(v.gpa, .{ .inserted = child });
        if (affectsSheets(child)) v.needs_sheets = true;
        v.binds_stale = true;
    }

    pub fn appendChild(v: *View, parent: *Node, child: *Node) !void {
        return v.insertBefore(parent, child, null);
    }

    /// Removes a node (and its subtree) from the document.
    pub fn remove(v: *View, n: *Node) !void {
        const p = n.parent orelse return;
        // The hover/active/focus/target state can't stay inside it.
        v.dropStateIn(n);
        v.ix.nodeRemoved(n);
        // (Elements leave the top layer with the document.)
        var k = v.doc.top_layer.items.len;
        while (k > 0) {
            k -= 1;
            if (n.isInclusiveAncestorOf(v.doc.top_layer.items[k].node)) _ = v.doc.top_layer.orderedRemove(k);
        }
        if (v.dialog_return_focus) |f| if (n.isInclusiveAncestorOf(f)) {
            v.dialog_return_focus = null;
        };
        // (Its animations and transitions end with it.)
        v.timeline.dropSubtree(n);
        v.anim_cache.dropSubtree(n);
        n.remove();
        try v.muts.append(v.gpa, .{ .removed = p });
        v.binds_stale = true;
        if (affectsSheets(n)) v.needs_sheets = true;
    }

    fn noteText(v: *View, t: *Node) !void {
        try v.muts.append(v.gpa, .{ .text = t });
        if (t.parent) |p| if (p.isHtml(.style)) {
            v.needs_sheets = true;
        };
    }

    fn noteAttr(v: *View, el: *Node, name: []const u8) !void {
        return v.noteAttrFrom(el, name, null);
    }

    /// An attribute changed (`old`: its value before, "" for none, when
    /// known; it must stay valid until the next frame).
    fn noteAttrFrom(v: *View, el: *Node, name: []const u8, old: ?[]const u8) !void {
        // (The binding attributes: the others change no binding.)
        if (std.mem.startsWith(u8, name, "data-")) {
            inline for (std.meta.fields(bind.Kind)) |f| {
                if (std.mem.eql(u8, name, comptime bind.Kind.attribute(@enumFromInt(f.value)))) v.binds_stale = true;
            }
        }
        // (The usual names aren't copied for every change.)
        const usual = [_][]const u8{ "class", "style", "id", "hidden", "disabled", "open", "value", "checked" };
        const n: []const u8 = for (usual) |known| {
            if (std.mem.eql(u8, name, known)) break known;
        } else try v.doc.allocator().dupe(u8, name);
        try v.attrs.append(v.gpa, .{ .node = el, .name = n, .old = old });
        if ((el.isHtml(.link) and (std.mem.eql(u8, name, "href") or std.mem.eql(u8, name, "rel") or std.mem.eql(u8, name, "media"))) or
            (el.isHtml(.style) and std.mem.eql(u8, name, "media"))) v.needs_sheets = true;
    }

    fn affectsSheets(n: *Node) bool {
        var it: ?*Node = n;
        while (it) |x| : (it = x.nextInTree(n)) {
            if (x.isHtml(.style) or x.isHtml(.link)) return true;
        }
        return false;
    }

    fn dropStateIn(v: *View, n: *Node) void {
        var st = v.state;
        inline for (.{ "hover", "active", "focus", "target", "hover_control", "active_control" }) |f| {
            if (@field(st, f)) |x| if (n.isInclusiveAncestorOf(x)) {
                @field(st, f) = if (comptime std.mem.eql(u8, f, "hover") or std.mem.eql(u8, f, "active")) n.parent else null;
            };
        }
        if (st.focus == null) st.focus_visible = false;
        v.setState(st);
    }

    // ------------------------------------------------------------------
    // Frames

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
        return if (full) v.fullFrame() else v.partialFrame();
    }

    /// Applies the changes made so far (styles, layout and display list up
    /// to date), keeping what changed for the next frame.
    pub fn flush(v: *View) !void {
        try v.flushLayout();
        try v.ensureList();
    }

    /// The display list built anew if it is behind the layout.
    fn ensureList(v: *View) !void {
        if (!v.list_stale) return;
        var mark = v.now();
        try v.buildListFrom(v.list_copy);
        v.lap(&mark, &v.stats.paint_ns);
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
        bounds_mod.viewport_h = v.height;
        // (Scroll offsets are in the list as translations: rewritten after
        // any update that didn't paint them anew.)
        defer v.applyScrolls() catch {};
        defer v.clampScrolls() catch {};
        if (v.needs_sheets) {
            try v.loadSheets();
            v.needs_full = true;
        }
        // (Images changed where containers are measured: their sizes read
        // the images', and the styles follow them.)
        if (v.images_changed) if (v.kept) |k| {
            if (k.first != null) v.needs_full = true;
        };
        if (v.needs_full or v.list == null) {
            try v.rebuild();
            v.acc_full = true;
            return;
        }
        if (v.muts.items.len == 0 and v.attrs.items.len == 0 and v.value_changes.items.len == 0 and v.repaints.items.len == 0 and !v.state_changed and !v.tick and !v.images_changed) return;
        if (v.chainFull()) {
            // Start over (releases what the chains hold on to).
            try v.rebuild();
            v.acc_full = true;
            return;
        }
        if (try v.update()) v.acc_full = true;
        v.acc_updates += 1;
    }

    /// Scroll offsets past what their elements can scroll now (content
    /// went, or the scrollport grew) come back to the end, as browsers keep
    /// them. (One whose element isn't a scroll container now, as when it's
    /// hidden, is kept for when it is.)
    fn clampScrolls(v: *View) !void {
        const res = if (v.layout) |*x| x else return;
        var k: usize = 0;
        while (k < v.scrolled.items.len) {
            const n = v.scrolled.items[k];
            const e = n.asElement().?;
            if ((e.scroll_x == 0 and e.scroll_y == 0) or !v.contains(n)) {
                _ = v.scrolled.swapRemove(k);
                continue;
            }
            k += 1;
            const b = v.scrollBox(n) orelse continue;
            const max = scroll_mod.maxScroll(res, b);
            const nx = @min(e.scroll_x, @max(0, max[0]));
            const ny = @min(e.scroll_y, @max(0, max[1]));
            if (nx == e.scroll_x and ny == e.scroll_y) continue;
            const dx = nx - e.scroll_x;
            const dy = ny - e.scroll_y;
            e.scroll_x = nx;
            e.scroll_y = ny;
            try v.noteScroll(n, b, dx, dy);
        }
    }

    /// Rewrites the display list's scroll translations for the elements
    /// whose scroll offsets changed, with their damage (the scrollport; the
    /// whole canvas for the viewport).
    fn applyScrolls(v: *View) !void {
        if (v.scroll_changes.items.len == 0) return;
        defer v.scroll_changes.clearRetainingCapacity();
        // (A list built anew paints them as they are, and the frame is full;
        // not copying the old list's translations, which aren't rewritten.)
        if (v.list_stale) {
            v.list_copy = false;
            return;
        }
        const l = if (v.list) |*x| x else return;
        v.acc_rewritten = true;
        // (Where the list's scroll and sticky translations are: found once
        // for the list as it is, not by reading every command at every
        // scroll.)
        if (v.scroll_cmds_list != l.id or v.scroll_cmds_updates != v.list_updates or v.scroll_cmds_len != l.commands.len) {
            v.scroll_cmds.clearRetainingCapacity();
            for (l.commands, 0..) |c, i| switch (c) {
                .push_transform => |t| if (t.scroller != null or t.sticky != null) try v.scroll_cmds.append(v.gpa, @intCast(i)),
                else => {},
            };
            v.scroll_cmds_list = l.id;
            v.scroll_cmds_updates = v.list_updates;
            v.scroll_cmds_len = l.commands.len;
        }
        for (v.scroll_cmds.items) |ci| switch (l.commands[ci]) {
            .push_transform => |*t| if (t.scroller) |sn| {
                const e = sn.asElementConst().?;
                t.m = if (t.fixed) paint.translation(e.scroll_x, e.scroll_y) else paint.translation(-e.scroll_x, -e.scroll_y);
            } else if (t.sticky) |sb| {
                const sh = bounds_mod.stickyShift(sb, v.width, v.height);
                const m = paint.translation(sh[0], sh[1]);
                if (!std.mem.eql(f32, &m, &t.m)) {
                    t.m = m;
                    // (Where it was and is now.)
                    try v.acc_damage.append(v.gpa, .{ .x = 0, .y = 0, .w = v.width, .h = v.height });
                }
            },
            else => {},
        };
        const res = if (v.layout) |*x| x else return;
        const root_el = v.doc.documentElement();
        for (v.scroll_changes.items) |n| {
            if (n == root_el) {
                v.acc_full = true;
                continue;
            }
            const b = res.boxes.get(n) orelse continue;
            const m = bounds_mod.paintMatrix(b, true, false);
            try v.acc_damage.append(v.gpa, bounds_mod.mapRect(m, paint.geometry.overflowClip(b).rect));
        }
    }

    /// The box whose scrolling an element's scroll offset is (null or the
    /// root element: the viewport's, the root box).
    /// Whether a node is in the document. (A removed one's box stays in
    /// the layout's map until its parent is laid out again.)
    pub fn contains(v: *View, n: *Node) bool {
        var x = n;
        while (x.parent) |p| x = p;
        return x == v.doc.root();
    }

    fn scrollBox(v: *View, el: ?*Node) ?*const Box {
        const res = if (v.layout) |*x| x else return null;
        const n = el orelse return res.root;
        if (n == v.doc.documentElement()) return res.root;
        if (!v.contains(n)) return null;
        const b = res.boxes.get(n) orelse return null;
        return if (paint.geometry.isScrollContainer(b)) b else null;
    }

    /// An element's scroll offset (null: the viewport's).
    pub fn scrollOffset(v: *View, el: ?*Node) [2]f32 {
        const n = el orelse v.doc.documentElement() orelse return .{ 0, 0 };
        const e = n.asElement() orelse return .{ 0, 0 };
        return .{ e.scroll_x, e.scroll_y };
    }

    /// How far an element (null: the viewport) can scroll.
    pub fn maxScroll(v: *View, el: ?*Node) [2]f32 {
        const res = if (v.layout) |*x| x else return .{ 0, 0 };
        const b = v.scrollBox(el) orelse return .{ 0, 0 };
        return scroll_mod.maxScroll(res, b);
    }

    /// Scrolls an element (null: the viewport) to (x, y), clamped to what it
    /// can scroll; a scroll event follows at the next frame. As in
    /// browsers, a smooth scroll or fling it's in the middle of stops (it
    /// would take it back).
    pub fn scrollTo(v: *View, el: ?*Node, x: f32, y: f32) !void {
        const n = el orelse v.doc.documentElement() orelse return;
        engine.stopAnim(v, n);
        return v.setScroll(n, x, y);
    }

    /// Moves a scroll offset by (dx, dy), and a smooth scroll or fling it's
    /// in the middle of with it: for what came in or went above what's
    /// shown, which then stays where it is on the screen, still moving.
    pub fn shiftScroll(v: *View, el: ?*Node, dx: f32, dy: f32) !void {
        const n = el orelse v.doc.documentElement() orelse return;
        for (v.ix.scroll_anims.items) |*a| if (a.node == n) {
            a.from[0] += dx;
            a.from[1] += dy;
            // (A fling's `to` is its velocity.)
            if (!a.fling) {
                a.to[0] += dx;
                a.to[1] += dy;
            }
        };
        const o = v.scrollOffset(n);
        try v.setScroll(n, o[0] + dx, o[1] + dy);
    }

    /// Sets a scroll offset (clamped), leaving its animation be (the
    /// animation's own steps).
    pub fn setScroll(v: *View, n: *Node, x: f32, y: f32) !void {
        try v.flushLayout();
        const b = v.scrollBox(n) orelse return;
        const res = &v.layout.?;
        const max = scroll_mod.maxScroll(res, b);
        const e = n.asElement() orelse return;
        const nx = std.math.clamp(@round(x * 64) / 64, 0, max[0]);
        const ny = std.math.clamp(@round(y * 64) / 64, 0, max[1]);
        if (nx == e.scroll_x and ny == e.scroll_y) return;
        const dx = nx - e.scroll_x;
        const dy = ny - e.scroll_y;
        e.scroll_x = nx;
        e.scroll_y = ny;
        for (v.scrolled.items) |s| {
            if (s == n) break;
        } else try v.scrolled.append(v.gpa, n);
        try v.noteScroll(n, b, dx, dy);
    }

    /// Scrolls by (dx, dy); returns how far it moved.
    pub fn scrollBy(v: *View, el: ?*Node, dx: f32, dy: f32) ![2]f32 {
        const before = v.scrollOffset(el);
        try v.scrollTo(el, before[0] + dx, before[1] + dy);
        const after = v.scrollOffset(el);
        return .{ after[0] - before[0], after[1] - before[1] };
    }

    /// The scroll offset of `n` (whose scrolling box is `b`) moved by
    /// (`dx`, `dy`).
    fn noteScroll(v: *View, n: *Node, b: *const Box, dx: f32, dy: f32) !void {
        const was = bounds_mod.scroll_epoch;
        bounds_mod.scroll_epoch +%= 1;
        // (Where the runs are, for hit testing: moved along.)
        if (v.list) |*l| if (!v.list_stale) v.hit_cache.scrolled(l, b, dx, dy, was);
        for (v.scroll_changes.items) |x| {
            if (x == n) break;
        } else try v.scroll_changes.append(v.gpa, n);
        try engine.noteScrolled(v, n);
    }

    /// The display list of the last frame (null before the first).
    pub fn displayList(v: *const View) ?*const paint.DisplayList {
        return if (v.list) |*l| l else null;
    }

    // ------------------------------------------------------------------
    // Interaction

    /// Handles input from the host (pointer, keyboard, text...): hover and
    /// focus change, events are queued (events()), default actions run.
    /// The layout is brought up to date first (flush()) so hit testing sees
    /// what the last changes did.
    pub fn input(v: *View, in: Input) !void {
        try engine.handle(v, in);
    }

    /// The events since clearEvents(), in dispatch order.
    pub fn events(v: *const View) []const Event {
        return v.ix.events.items;
    }

    /// Forgets the queued events (their strings are freed).
    pub fn clearEvents(v: *View) void {
        v.ix.clear(v.gpa);
    }

    /// A listener called as each event is dispatched (it can cancel default
    /// actions); null: none.
    pub fn setListener(v: *View, l: ?event.Listener) void {
        v.ix.listener = l;
    }

    /// The focused element (null: the document).
    pub fn focused(v: *const View) ?*Node {
        return v.ix.focus;
    }

    /// The focused text field as the platform's input method should have
    /// it (null: no text field has the focus). It changes with Limn's own
    /// edits, keys, clicks, setControlValue and focus moves: hosts compare
    /// it with what they last told the input method after each frame, and
    /// tell it again when it differs (see "Text input" in
    /// docs/interaction.md).
    pub fn textInputState(v: *View) ?TextInputState {
        const n = v.ix.focus orelse return null;
        if (!editing.isField(n)) return null;
        const f = n.asElement().?.form orelse return .{ .field = n, .value = v.controlValue(n), .selection_start = 0, .selection_end = 0 };
        const value = v.controlValue(n);
        // (The value attribute or a textarea's text can change under a
        // selection the user never made.)
        return .{ .field = n, .value = value, .selection_start = @intCast(utf8.charStart(value, f.selection_start)), .selection_end = @intCast(utf8.charStart(value, f.selection_end)) };
    }

    /// Focuses an element (like element.focus(); null blurs), with focus
    /// events. False when it can't be focused.
    pub fn focusElement(v: *View, el: ?*Node) !bool {
        try v.flushLayout();
        if (el) |e| {
            if (!v.contains(e)) return false;
            const r = v.rendering() orelse return false;
            if (!focus_mod.isFocusable(e, r)) return false;
        }
        try engine.setFocus(v, el, .script);
        return true;
    }

    /// Clicks an element as an application would (element.click()):
    /// the click event and the element's activation behavior.
    pub fn click(v: *View, el: *Node) !void {
        try v.flushLayout();
        try engine.syntheticClick(v, el);
    }

    /// The cursor to show for the element under the mouse.
    pub fn cursor(v: *View) @import("css/values.zig").CursorKeyword {
        const h = v.hitTest(v.ix.x, v.ix.y) orelse return .default;
        return h.cursor;
    }

    /// What focusability depends on (null before the first frame).
    pub fn rendering(v: *View) ?focus_mod.Rendering {
        const k = v.kept orelse return null;
        const l = if (v.layout) |*x| x else return null;
        return .{ .styles = &k.styles, .layout = l };
    }

    /// The element with id `id` (document order), or null.
    pub fn elementById(v: *View, id: []const u8) ?*Node {
        // (Asked many times a frame by apps, of the same few elements: the
        // last found is looked at first. Nodes live as long as the document,
        // so what's kept here can always be looked at.)
        const slot = &v.id_cache[std.hash.Wyhash.hash(0, id) % v.id_cache.len];
        if (slot.*) |n| if (n.asElement().?.getAttribute("id")) |x| {
            if (std.mem.eql(u8, x, id) and v.contains(n)) return n;
        };
        const root = v.doc.root();
        var it: ?*Node = root.first_child;
        while (it) |n| : (it = n.nextInTree(root)) {
            const e = n.asElement() orelse continue;
            if (e.getAttribute("id")) |x| if (std.mem.eql(u8, x, id)) {
                slot.* = n;
                return n;
            };
        }
        return null;
    }

    /// A checkbox's or radio button's checkedness (unchecking the other
    /// buttons of a radio group when checked).
    pub fn setChecked(v: *View, el: *Node, checked: bool) !void {
        const e = el.asElement() orelse return error.NotAnElement;
        if (e.isChecked() == checked and e.form != null and e.form.?.checked != null) return;
        const f = try v.doc.formState(el);
        f.checked = checked;
        try v.noteFormChange(el);
        if (!checked) return;
        const t = e.getAttribute("type") orelse return;
        if (!std.ascii.eqlIgnoreCase(t, "radio")) return;
        const name = e.getAttribute("name") orelse return;
        const owner = engine.formOwner(el);
        const root = owner orelse v.doc.root();
        var it: ?*Node = root.first_child;
        while (it) |n| : (it = n.nextInTree(root)) {
            if (n == el or !n.isHtml(.input)) continue;
            const ne = n.asElement().?;
            const nt = ne.getAttribute("type") orelse continue;
            if (!std.ascii.eqlIgnoreCase(nt, "radio")) continue;
            const nn = ne.getAttribute("name") orelse continue;
            if (!std.mem.eql(u8, nn, name) or engine.formOwner(n) != owner) continue;
            if (ne.isChecked()) {
                const nf = try v.doc.formState(n);
                nf.checked = false;
                try v.noteFormChange(n);
            }
        }
    }

    /// A text menu's command (cut, copy, paste, select all) on the focused
    /// text field; the host runs it for its menu (shown at contextmenu
    /// from a touch on a field, by selectionRect).
    pub fn editCommand(v: *View, cmd: editing.Command) !void {
        const n = v.ix.focus orelse return;
        if (!editing.isField(n)) return;
        try editing.command(v, n, cmd);
    }

    /// The focused text field's selection (or caret) in the viewport: x,
    /// y, width, height (null: no text field has the focus).
    pub fn selectionRect(v: *View) !?[4]f32 {
        const n = v.ix.focus orelse return null;
        if (!editing.isField(n)) return null;
        var r = try editing.selectionRect(v, n) orelse return null;
        // (In the document: less the viewport's scroll.)
        const s = v.scrollOffset(null);
        r[0] -= s[0];
        r[1] -= s[1];
        return r;
    }

    /// An element's (first) box in the viewport, scrolled and transformed
    /// as it's painted: x, y, width, height (to put a menu by); null when
    /// it isn't laid out.
    pub fn clientRect(v: *View, el: *Node) ?[4]f32 {
        if (!v.contains(el)) return null;
        const res = v.layoutResult() orelse return null;
        layout.resolvePositions(res);
        const b = res.boxes.get(el) orelse return null;
        const px = @import("layout/unit.zig").toPx;
        const p0 = hit.toViewport(b, px(b.abs_x), px(b.abs_y));
        const p1 = hit.toViewport(b, px(b.abs_x + b.width), px(b.abs_y + b.height));
        // (In the document: less the viewport's scroll, as selectionRect.)
        const s = v.scrollOffset(null);
        return .{ @min(p0[0], p1[0]) - s[0], @min(p0[1], p1[1]) - s[1], @abs(p1[0] - p0[0]), @abs(p1[1] - p0[1]) };
    }

    /// How many lines a <textarea>'s text takes, wrapped at its width in
    /// the last layout (null: not laid out): for sizing one to its text.
    pub fn fieldLines(v: *View, el: *Node) !?usize {
        return editing.lineCount(v, el);
    }

    /// The value of an <input> or <textarea> (what is shown and submitted).
    pub fn controlValue(v: *View, el: *Node) []const u8 {
        const e = el.asElement() orelse return "";
        if (el.isHtml(.select)) {
            const o = control_mod.selectedOption(el) orelse return "";
            return v.optionValue(o);
        }
        if (e.form) |f| if (f.value) |val| return val.items;
        if (el.isHtml(.textarea)) {
            if (el.first_child) |c| if (c.data == .text and c.next_sibling == null) return c.data.text.items;
            return "";
        }
        return e.getAttribute("value") orelse "";
    }

    /// Sets a form control's value (as the value property does: the caret
    /// goes to the end when it changes; a <select> selects its first option
    /// with that value, and is left as it is when none has it). No events.
    pub fn setControlValue(v: *View, el: *Node, value: []const u8) !void {
        if (el.isHtml(.select)) return v.selectValue(el, value);
        const changed = !std.mem.eql(u8, v.controlValue(el), value);
        try v.setValueKeepSelection(el, value);
        if (changed) {
            const f = el.asElement().?.form.?;
            const len: u32 = @intCast(f.value.?.items.len);
            f.selection_start = len;
            f.selection_end = len;
            f.selection_backward = false;
            // (Not scrolled to where the old text was: a cleared field
            // shows its start.)
            f.scroll_x = 0;
            f.scroll_y = 0;
        }
    }

    /// Sets a form control's value (made valid UTF-8), keeping the
    /// selection where it can be (editing sets it after).
    pub fn setValueKeepSelection(v: *View, el: *Node, value: []const u8) !void {
        const f = try v.doc.formState(el);
        if (f.value == null) f.value = .empty;
        f.value.?.clearRetainingCapacity();
        try utf8.appendValid(&f.value.?, v.doc.heap(), value);
        const stored = f.value.?.items;
        f.selection_start = @intCast(utf8.charStart(stored, f.selection_start));
        f.selection_end = @intCast(utf8.charStart(stored, f.selection_end));
        try v.noteValueChange(el);
    }

    /// An option's value: its value attribute, else its text (whitespace
    /// stripped and collapsed).
    pub fn optionValue(v: *View, o: *Node) []const u8 {
        const e = o.asElement() orelse return "";
        if (e.getAttribute("value")) |val| return val;
        // (One text node without runs of spaces: a slice of it.)
        if (o.first_child) |t| if (t.next_sibling == null and t.data == .text) {
            const trimmed = std.mem.trim(u8, t.data.text.items, " \t\n\r\x0C");
            if (std.mem.indexOfAny(u8, trimmed, "\t\n\r\x0C") == null and std.mem.indexOf(u8, trimmed, "  ") == null) return trimmed;
        };
        return control_mod.optionLabel(v.doc.allocator(), o) catch "";
    }

    /// The options of a <select>, in order (optgroups' included).
    pub fn selectOptions(v: *View, select: *Node, out: *std.ArrayList(*Node)) !void {
        var it: ?*Node = select.first_child;
        while (it) |n| : (it = n.nextInTree(select)) if (n.isHtml(.option)) try out.append(v.gpa, n);
    }

    /// Selects an option of a <select> as the user would through its list
    /// (no events; see the picker event).
    pub fn selectOption(v: *View, select: *Node, option: *Node) !void {
        if (!select.isHtml(.select) or !option.isHtml(.option) or !select.isInclusiveAncestorOf(option)) return error.WrongKind;
        const multiple = select.asElement().?.hasAttribute("multiple");
        var opts: std.ArrayList(*Node) = .empty;
        defer opts.deinit(v.gpa);
        try v.selectOptions(select, &opts);
        for (opts.items) |o| {
            const e = o.asElement().?;
            const want = o == option or (multiple and e.selected);
            if (e.selected == want) continue;
            e.selected = want;
            try v.noteValueChange(o);
        }
        try v.noteValueChange(select);
        // (The displayed text is laid out.)
        try v.noteAttr(select, "\x00selected");
    }

    fn selectValue(v: *View, select: *Node, value: []const u8) !void {
        var opts: std.ArrayList(*Node) = .empty;
        defer opts.deinit(v.gpa);
        try v.selectOptions(select, &opts);
        for (opts.items) |o| if (std.mem.eql(u8, v.optionValue(o), value)) return v.selectOption(select, o);
    }

    /// Puts a form control back to its default state (form reset).
    pub fn resetControl(v: *View, el: *Node) !void {
        const e = el.asElement() orelse return;
        const f = e.form orelse return;
        if (f.checked == null and f.value == null) return;
        f.checked = null;
        if (f.value) |*val| val.deinit(v.doc.heap());
        f.value = null;
        f.selection_start = 0;
        f.selection_end = 0;
        try v.noteFormChange(el);
    }

    // ------------------------------------------------------------------
    // Data binding (see bind.zig)

    /// The document's bindings, in document order.
    pub fn bindings(v: *View) ![]const bind.Binding {
        if (v.binds_stale) {
            v.binds.deinit(v.gpa);
            v.binds = .empty;
            v.bind_groups.clearRetainingCapacity();
            v.bind_order.clearRetainingCapacity();
            v.binds = try bind.scan(v.gpa, v.doc);
            try v.indexBindings();
            v.binds_stale = false;
        }
        return v.binds.items;
    }

    /// Groups the bindings by key (bind_order, bind_groups). (The keys
    /// point into the attributes, as the bindings' do.)
    fn indexBindings(v: *View) !void {
        const list = v.binds.items;
        errdefer {
            v.bind_groups.clearRetainingCapacity();
            v.bind_order.clearRetainingCapacity();
            v.binds_stale = true;
        }
        // Counts, then each key's start (keys in the order they first
        // appear), then the indices in document order.
        const unset = std.math.maxInt(u32);
        for (list) |b| {
            const g = try v.bind_groups.getOrPut(v.gpa, b.key);
            if (!g.found_existing) g.value_ptr.* = .{ .start = unset, .count = 0 };
            g.value_ptr.count += 1;
        }
        try v.bind_order.resize(v.gpa, list.len);
        var next: u32 = 0;
        for (list) |b| {
            const g = v.bind_groups.getPtr(b.key).?;
            if (g.start != unset) continue;
            g.start = next;
            next += g.count;
            g.count = 0;
        }
        // (The counts, zeroed above, count the ones filled in.)
        for (list, 0..) |b, i| {
            const g = v.bind_groups.getPtr(b.key).?;
            v.bind_order.items[g.start + g.count] = @intCast(i);
            g.count += 1;
        }
    }

    /// Sets a model value: every element bound to `key` follows (text,
    /// control values, visibility, enabled state, classes). Returns how
    /// many bindings use the key.
    pub fn setBinding(v: *View, key: []const u8, value: bind.Value) !usize {
        _ = try v.bindings();
        const group = v.bind_groups.get(key) orelse return 0;
        // (Applying bindings changes attributes, which marks the table
        // stale: the key's bindings are walked from a copy.)
        var few: [16]bind.Binding = undefined;
        const list = if (group.count <= few.len) few[0..group.count] else try v.gpa.alloc(bind.Binding, group.count);
        defer if (group.count > few.len) v.gpa.free(list);
        for (list, v.bind_order.items[group.start..][0..group.count]) |*b, i| b.* = v.binds.items[i];
        var buf: [64]u8 = undefined;
        var n: usize = 0;
        for (list) |b| {
            n += 1;
            const on = value.truthy() != b.negate;
            switch (b.kind) {
                .text => {
                    const s = value.format(&buf);
                    const cur = b.element.first_child;
                    const same = cur != null and cur.?.next_sibling == null and cur.?.data == .text and std.mem.eql(u8, cur.?.textData(), s);
                    if (!same) try v.setTextContent(b.element, s);
                },
                .model => {
                    const e = b.element.asElement().?;
                    const t = e.getAttribute("type") orelse "";
                    if (b.element.isHtml(.input) and (std.ascii.eqlIgnoreCase(t, "checkbox") or std.ascii.eqlIgnoreCase(t, "radio"))) {
                        if (e.isChecked() != on) try v.setChecked(b.element, on);
                    } else {
                        const s = value.format(&buf);
                        if (!std.mem.eql(u8, v.controlValue(b.element), s)) try v.setControlValue(b.element, s);
                    }
                },
                .visible => {
                    const hidden = b.element.asElement().?.hasAttribute("hidden");
                    if (on and hidden) try v.removeAttribute(b.element, "hidden");
                    if (!on and !hidden) try v.setAttribute(b.element, "hidden", "");
                },
                .enabled => {
                    const disabled = b.element.asElement().?.hasAttribute("disabled");
                    if (on and disabled) try v.removeAttribute(b.element, "disabled");
                    if (!on and !disabled) try v.setAttribute(b.element, "disabled", "");
                },
                .class => {
                    const cur = b.element.asElement().?.getAttribute("class") orelse "";
                    var tmp = std.heap.ArenaAllocator.init(v.gpa);
                    defer tmp.deinit();
                    if (try bind.toggledClass(tmp.allocator(), cur, b.class, on)) |nc| try v.setAttribute(b.element, "class", nc);
                },
                .action => {},
            }
        }
        return n;
    }

    // ------------------------------------------------------------------
    // The top layer: dialogs and popovers

    fn enterTopLayer(v: *View, el: *Node, kind: dom.TopLayerKind) !void {
        if (v.doc.topLayerKind(el) != null) leaveTopLayerQuiet(v, el);
        try v.doc.top_layer.append(v.doc.heap(), .{ .node = el, .kind = kind, .return_focus = v.ix.focus });
        try v.noteAttr(el, cascade.top_layer_attr);
        v.ix.rehover = true;
    }

    fn leaveTopLayerQuiet(v: *View, el: *Node) void {
        for (v.doc.top_layer.items, 0..) |e, k| if (e.node == el) {
            _ = v.doc.top_layer.orderedRemove(k);
            return;
        };
    }

    fn leaveTopLayer(v: *View, el: *Node) !void {
        if (v.doc.topLayerKind(el) == null) return;
        leaveTopLayerQuiet(v, el);
        try v.noteAttr(el, cascade.top_layer_attr);
        v.ix.rehover = true;
    }

    /// Opens a dialog as modal (dialog.showModal()): in the top layer with
    /// its ::backdrop, the rest of the document inert, the focus inside.
    pub fn showModal(v: *View, dialog: *Node) !void {
        if (!dialog.isHtml(.dialog)) return error.NotADialog;
        if (v.doc.topLayerKind(dialog) == .modal) return;
        if (try engine.dispatch(v, .{ .type = .beforetoggle, .target = dialog, .value = "open" })) return;
        try engine.queueTask(v, .{ .type = .toggle, .target = dialog, .value = "open" });
        v.dialog_return_focus = v.ix.focus;
        try v.setAttribute(dialog, "open", "");
        try v.enterTopLayer(dialog, .modal);
        try v.flushLayout();
        try engine.dialogFocus(v, dialog);
    }

    /// Opens a dialog, not modal (dialog.show()).
    pub fn showDialog(v: *View, dialog: *Node) !void {
        if (!dialog.isHtml(.dialog)) return error.NotADialog;
        if (dialog.asElement().?.hasAttribute("open")) return;
        if (try engine.dispatch(v, .{ .type = .beforetoggle, .target = dialog, .value = "open" })) return;
        try engine.queueTask(v, .{ .type = .toggle, .target = dialog, .value = "open" });
        v.dialog_return_focus = v.ix.focus;
        try v.setAttribute(dialog, "open", "");
    }

    /// Closes a dialog (dialog.close(value)): the close event follows at
    /// the next frame; a modal one gives the focus back.
    pub fn closeDialog(v: *View, dialog: *Node, return_value: ?[]const u8) !void {
        const e = dialog.asElement() orelse return;
        if (!e.hasAttribute("open")) return;
        const was_modal = v.doc.topLayerKind(dialog) == .modal or (if (v.ix.focus) |f| dialog.isInclusiveAncestorOf(f) else false);
        _ = try engine.dispatch(v, .{ .type = .beforetoggle, .target = dialog, .value = "closed" });
        try v.removeAttribute(dialog, "open");
        try v.leaveTopLayer(dialog);
        if (return_value) |rv| try v.setAttribute(dialog, "data-return-value", rv);
        try engine.queueTask(v, .{ .type = .close, .target = dialog });
        try engine.queueTask(v, .{ .type = .toggle, .target = dialog, .value = "closed" });
        if (was_modal) {
            try v.flushLayout();
            const back = v.dialog_return_focus;
            v.dialog_return_focus = null;
            const live = if (back) |b| v.doc.root().isInclusiveAncestorOf(b) else false;
            _ = try v.focusElement(if (live) back else null);
        }
    }

    /// A close request (Escape, dialog.requestClose()): the cancel event,
    /// then (unless prevented) the dialog closes.
    pub fn requestClose(v: *View, dialog: *Node) !void {
        if (try engine.dispatch(v, .{ .type = .cancel, .target = dialog })) return;
        try v.closeDialog(dialog, null);
    }

    /// Shows a popover (element.showPopover()), with beforetoggle (it can
    /// be cancelled) and toggle events.
    pub fn showPopover(v: *View, el: *Node) !void {
        const e = el.asElement() orelse return;
        if (!e.hasAttribute("popover")) return error.NotAPopover;
        if (v.doc.topLayerKind(el) != null) return;
        if (try engine.dispatch(v, .{ .type = .beforetoggle, .target = el, .value = "open" })) return;
        // (An auto popover hides the other auto popovers outside it.)
        if (isAutoPopover(e)) try v.hideAutoPopoversOutside(el);
        try v.enterTopLayer(el, .popover);
        try engine.queueTask(v, .{ .type = .toggle, .target = el, .value = "open" });
        try v.flushLayout();
        try engine.popoverFocus(v, el);
    }

    /// Hides a popover (element.hidePopover()); the focus, if in it, goes
    /// back to where it was when it showed.
    pub fn hidePopover(v: *View, el: *Node) !void {
        return v.hidePopoverFocus(el, true);
    }

    /// hidePopover(), giving the focus back or not (light dismiss doesn't).
    pub fn hidePopoverFocus(v: *View, el: *Node, focus_back: bool) !void {
        if (v.doc.topLayerKind(el) != .popover) return;
        var back: ?*Node = null;
        for (v.doc.top_layer.items) |entry| if (entry.node == el) {
            back = entry.return_focus;
        };
        _ = try engine.dispatch(v, .{ .type = .beforetoggle, .target = el, .value = "closed" });
        const had_focus = if (v.ix.focus) |f| el.isInclusiveAncestorOf(f) else false;
        try v.leaveTopLayer(el);
        if (focus_back and had_focus) if (back) |b| if (v.doc.root().isInclusiveAncestorOf(b)) {
            try v.flushLayout();
            _ = try v.focusElement(b);
        };
        try engine.queueTask(v, .{ .type = .toggle, .target = el, .value = "closed" });
    }

    pub fn togglePopover(v: *View, el: *Node) !void {
        if (v.doc.topLayerKind(el) == .popover) try v.hidePopover(el) else try v.showPopover(el);
    }

    fn isAutoPopover(e: *const dom.Element) bool {
        const p = e.getAttribute("popover") orelse return false;
        return p.len == 0 or std.ascii.eqlIgnoreCase(p, "auto");
    }

    /// Hides the auto popovers that don't contain `n` (light dismiss, or
    /// another auto popover showing).
    pub fn hideAutoPopoversOutside(v: *View, n: ?*Node) !void {
        var i = v.doc.top_layer.items.len;
        while (i > 0) {
            i -= 1;
            if (i >= v.doc.top_layer.items.len) continue;
            const entry = v.doc.top_layer.items[i];
            if (entry.kind != .popover) continue;
            const e = entry.node.asElement().?;
            if (!isAutoPopover(e)) continue;
            if (n) |x| if (entry.node.isInclusiveAncestorOf(x)) continue;
            try v.hidePopoverFocus(entry.node, false);
        }
    }

    /// A form control's state changed: :checked and the like elsewhere may
    /// match differently, and its rendering changes (not its size).
    fn noteFormChange(v: *View, el: *Node) !void {
        try v.noteValueChange(el);
    }

    /// A text field's value changed (no layout change: restyled for
    /// :placeholder-shown and validity, repainted).
    pub fn noteValueChange(v: *View, el: *Node) !void {
        for (v.value_changes.items) |x| if (x == el) return;
        try v.value_changes.append(v.gpa, el);
    }

    /// An element's rendering changed without its style changing (a text
    /// field's caret or selection): painted again at the next frame.
    pub fn repaint(v: *View, el: *Node) !void {
        for (v.repaints.items) |x| if (x == el) return;
        try v.repaints.append(v.gpa, el);
    }

    /// The element at (x, y) (viewport coordinates) in the last frame, like
    /// document.elementFromPoint(). Null before the first frame or outside
    /// the viewport.
    pub fn hitTest(v: *View, x: f32, y: f32) ?Hit {
        // (Hit testing reads the list's runs: one behind the layout is
        // built now.)
        v.ensureList() catch return null;
        const l = v.list orelse return null;
        const res = v.layout orelse return null;
        bounds_mod.viewport_h = v.height;
        return hit.hitTestCached(&l, res.root, x, y, v.width, v.height, &v.hit_cache, v.gpa);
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

    fn now(v: *const View) i96 {
        const io = v.io orelse return 0;
        return std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
    }

    fn lap(v: *const View, mark: *i96, acc: *u64) void {
        if (v.io == null) return;
        const t = v.now();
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
    fn liveCtx(v: *View, cx: cascade.Context) cascade.Context {
        var out = cx;
        out.anim_cache = if (v.kept.?.first == null) &v.anim_cache else null;
        return out;
    }

    fn viewport(v: *const View) layout.Viewport {
        return .{ .width = v.width, .height = v.height, .io = if (v.serial) null else v.io };
    }

    fn loadSheets(v: *View) !void {
        v.freeSheets();
        v.author = try cascade.documentStylesheets(v.gpa, v.doc, v.loader, v.base_url);
        v.sheets = try v.gpa.alloc(*const Stylesheet, v.author.len + 1);
        v.sheets[0] = v.ua;
        for (v.author, 0..) |*s, i| v.sheets[i + 1] = s;
        v.rule_index = try cascade.RuleIndex.build(v.gpa, v.sheets);
        v.needs_sheets = false;
    }

    fn freeSheets(v: *View) void {
        // (Styles point into the sheets: they go first.)
        v.dropStyles();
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
        v.dropLayout();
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
        v.releaseListChain();
        v.layout = null;
        for (v.layout_arenas.items) |*a| {
            a.reset();
            v.arena_pool.append(v.gpa, a.*) catch a.deinit();
        }
        v.layout_arenas.clearRetainingCapacity();
    }

    fn newLayoutArena(v: *View) !Allocator {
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
        v.dropStyles();
        const k = try v.gpa.create(containers.Kept);
        errdefer v.gpa.destroy(k);
        // (The animated elements are entered in the animation cache as they
        // are styled; not with container queries, see liveCtx().)
        var cx = v.ctx();
        cx.anim_cache = &v.anim_cache;
        errdefer v.anim_cache.clear();
        k.* = try containers.computeKept(v.gpa, v.scratch.allocator(), v.doc, v.sheets, cx, v.text, v.images);
        if (k.first != null) v.anim_cache.clear();
        v.kept = k;
        v.kept_time = v.time;
        v.stats.full_styles += 1;
        v.timeline.now = v.time;
        try v.timeline.syncAll(&k.styles);
        v.timeline.markEnded();
        v.tick = false;
        const a = try v.newLayoutArena();
        v.layout = try layout.layoutDocument(a, v.doc, &k.styles, v.viewport(), v.text, v.images);
        v.layout_styles = &k.styles;
        v.stats.full_layouts += 1;
        try v.buildList();
        v.muts.clearRetainingCapacity();
        v.attrs.clearRetainingCapacity();
        v.value_changes.clearRetainingCapacity();
        v.repaints.clearRetainingCapacity();
        v.state_changed = false;
        v.images_changed = false;
        v.needs_full = false;
    }

    fn buildList(v: *View) !void {
        return v.buildListFrom(false);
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
            v.releaseListChain();
        }
        v.list_gen = v.layout.?.gen;
        v.list_stale = false;
        v.list_copy = false;
        v.list_updates = 0;
        v.stats.list_builds += 1;
    }

    fn chainFull(v: *View) bool {
        if (v.kept_chain.items.len >= max_chain or v.layout_arenas.items.len >= max_chain) return true;
        // (Checked every 8 updates: summing the arenas walks their chunks.)
        v.chain_checks +%= 1;
        if (v.chain_checks % 8 != 0) return false;
        const b = v.chainBytes();
        return b.chain > @max(min_chain_bytes, chain_growth * b.base);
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

    fn pushKept(v: *View, k: containers.Kept) !void {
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
    fn dropTickStyles(v: *View) void {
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
            for (m.pages, m.owned) |pg, own| {
                // (A page written since the run began: the current styles'
                // own, or one of the run's.)
                var recent = own;
                for (run, 0..) |k, i| if (k.styles.arena.owns(@intFromPtr(pg))) {
                    used[i] = true;
                    recent = true;
                };
                if (!recent) continue;
                for (pg) |slot| {
                    if (slot.node == null) continue;
                    const at = @intFromPtr(slot.value);
                    for (run, 0..) |k, i| if (!used[i] and k.styles.arena.owns(at)) {
                        used[i] = true;
                    };
                }
            }
        }
        if (debug_why) std.debug.print("tick styles: {d} at the end of the chain, in use {any}\n", .{ run.len, used[0..run.len] });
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

    /// The incremental update. Returns whether the frame is full (the
    /// display list was built anew).
    fn update(v: *View) !bool {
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
        var mark = v.now();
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
        // Whether a list built anew can copy from the one there is: not
        // when images changed (backgrounds are tiled by their sizes) or
        // attributes painted from the DOM (disabled controls...).
        var copy_ok = !v.images_changed;
        var tick_styles = false;
        // Elements whose styles changed (null: unknown).
        var changed: ?std.ArrayList(*Node) = .empty;
        defer if (changed) |*c| c.deinit(gpa);
        // They take their targets before anything else restyles them: a
        // change now transitions from those, not from the value the last
        // frame had (a transition can end with no frame since it began).
        if (ended.items.len > 0) {
            var cx = v.ctx();
            cx.state = v.kept.?.state;
            const k = try containers.restyleChange(gpa, v.scratch.allocator(), v.doc, v.sheets, v.liveCtx(cx), v.kept.?, .{ .roots = ended.items }, v.text, v.images);
            try v.noteChanged(&changed, k.changed);
            try v.pushKept(k);
            v.stats.restyles += 1;
        }
        // (The styles before this update, for the transitions it starts.)
        const old_styles = &v.kept.?.styles;
        var touched: std.ArrayList(*Node) = .empty;
        defer touched.deinit(gpa);
        var paint_only = true;
        // Nodes came or went, or attributes changed that decide more than
        // styles: which boxes there are may differ.
        var structural = false;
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
            for (with.items) |n| if (v.contains(n)) try touched.append(gpa, n);
            paint_only = false;
            structural = true;
        }
        const base_ctx = blk: {
            var cx = v.ctx();
            // Mutations and attributes restyle in the previous state.
            cx.state = v.kept.?.state;
            break :blk cx;
        };
        // 1. DOM mutations. (Nodes inserted, then taken out again before
        // this frame, aren't styled: they'd animate, detached, for ever.)
        var live: usize = 0;
        for (v.muts.items) |m| {
            if (m == .inserted and !v.contains(m.inserted)) continue;
            v.muts.items[live] = m;
            live += 1;
        }
        v.muts.shrinkRetainingCapacity(live);
        if (v.muts.items.len > 0) {
            for (v.muts.items) |m| switch (m) {
                .inserted => |n| {
                    structural = true;
                    if (n.parent) |p| try touched.append(gpa, p);
                },
                .removed => |p| {
                    structural = true;
                    try touched.append(gpa, p);
                },
                .text => |t| try touched.append(gpa, t),
            };
            const k = try containers.restyleMutations(gpa, v.scratch.allocator(), v.doc, v.sheets, v.liveCtx(base_ctx), v.kept.?, v.muts.items, v.text, v.images);
            // (Elements restyled here can have changed attributes too, the
            // new values applied already: step 4 must see them.)
            try v.noteChanged(&changed, k.changed);
            try v.pushKept(k);
            v.stats.restyles += 1;
            paint_only = false;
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
        // 2. Attributes. Those that only matter through styles: together,
        // in one restyle (a frame's class changes are many).
        // (hidden is a presentational hint, display: none: through styles
        // alone too, but for where container queries are in play, whose
        // containers are measured again as for other attributes.)
        const hidden_by_style = v.kept.?.first == null;
        const ByStyle = struct {
            fn is(name: []const u8, hidden: bool) bool {
                return styleOnlyAttr(name) or (hidden and std.mem.eql(u8, name, "hidden"));
            }
        };
        {
            var batch: std.ArrayList(cascade.AttrChange) = .empty;
            defer batch.deinit(gpa);
            for (v.attrs.items) |a| if (ByStyle.is(a.name, hidden_by_style)) try batch.append(gpa, .{ .element = a.node, .name = a.name, .old = a.old });
            if (batch.items.len > 0) {
                const k = try containers.restyleChange(gpa, v.scratch.allocator(), v.doc, v.sheets, v.liveCtx(base_ctx), v.kept.?, .{ .attrs = batch.items }, v.text, v.images);
                try v.noteChanged(&changed, k.changed);
                try v.pushKept(k);
                v.stats.restyles += 1;
            }
        }
        for (v.attrs.items) |a| {
            if (ByStyle.is(a.name, hidden_by_style)) continue;
            copy_ok = false;
            const change: containers.Change = blk: {
                // Anything else can also matter to layout directly (form
                // control values, image sizes...), and to selectors through
                // pseudo-classes (:checked, :disabled, :lang()...) elsewhere
                // in the document.
                try touched.append(gpa, a.node);
                paint_only = false;
                structural = true;
                if (std.mem.eql(u8, a.name, "lang") or std.mem.eql(u8, a.name, "dir")) break :blk .{ .roots = &.{a.node} };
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
                    const k = try containers.restyleChange(gpa, v.scratch.allocator(), v.doc, v.sheets, v.liveCtx(base_ctx), v.kept.?, .{ .attr = .{ .element = a.node, .name = a.name } }, v.text, v.images);
                    try v.noteChanged(&changed, k.changed);
                    try v.pushKept(k);
                    v.stats.restyles += 1;
                    break :blk .{ .roots = &.{a.node} };
                }
                // A control (or a fieldset, with the controls in it)
                // enabled or disabled: what selectors relate to the
                // attribute and to :disabled, :enabled and the like on the
                // element; the validity of the forms and fieldsets around it
                // (a disabled control isn't validated); then the element and
                // what's in it.
                if (std.mem.eql(u8, a.name, "disabled")) {
                    const k = try containers.restyleChange(gpa, v.scratch.allocator(), v.doc, v.sheets, v.liveCtx(base_ctx), v.kept.?, .{ .attr = .{ .element = a.node, .name = a.name } }, v.text, v.images);
                    try v.noteChanged(&changed, k.changed);
                    try v.pushKept(k);
                    var els: std.ArrayList(*Node) = .empty;
                    defer els.deinit(gpa);
                    try els.append(gpa, a.node);
                    var anc = a.node.parent;
                    while (anc) |p| : (anc = p.parent) if (p.isHtml(.form) or p.isHtml(.fieldset)) try els.append(gpa, p);
                    const kf = try containers.restyleChange(gpa, v.scratch.allocator(), v.doc, v.sheets, v.liveCtx(base_ctx), v.kept.?, .{ .form = els.items }, v.text, v.images);
                    try v.noteChanged(&changed, kf.changed);
                    try v.pushKept(kf);
                    v.stats.restyles += 2;
                    break :blk .{ .roots = &.{a.node} };
                }
                break :blk .{ .roots = &.{v.doc.documentElement() orelse a.node} };
            };
            const k = try containers.restyleChange(gpa, v.scratch.allocator(), v.doc, v.sheets, v.liveCtx(base_ctx), v.kept.?, change, v.text, v.images);
            try v.noteChanged(&changed, k.changed);
            try v.pushKept(k);
            v.stats.restyles += 1;
        }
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
            const k = try containers.restyleChange(gpa, v.scratch.allocator(), v.doc, v.sheets, v.liveCtx(base_ctx), v.kept.?, .{ .form = els.items }, v.text, v.images);
            try v.noteChanged(&changed, k.changed);
            try v.pushKept(k);
            v.stats.restyles += 1;
        }
        // 3. The state.
        if (v.state_changed) {
            const cx = v.ctx();
            const k = try containers.restyleChange(gpa, v.scratch.allocator(), v.doc, v.sheets, v.liveCtx(cx), v.kept.?, .{ .state = v.kept.?.state }, v.text, v.images);
            v.stats.restyles += 1;
            try v.noteChanged(&changed, k.changed);
            try v.pushKept(k);
            v.kept_time = cx.time;
        }
        // 4. Transitions the changes start (from the styles before them),
        // and the animations they add or remove.
        if (changed) |c| if (c.items.len > 0) {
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
                const k = try containers.restyleChange(gpa, v.scratch.allocator(), v.doc, v.sheets, v.liveCtx(v.ctx()), v.kept.?, .{ .moving = started.items }, v.text, v.images);
                try v.noteChanged(&changed, k.changed);
                try v.pushKept(k);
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
        if (changed == null) try v.timeline.syncAll(&v.kept.?.styles);
        // 5. Time: what animates or transitions (and what stopped).
        if (v.tick) {
            var moving: std.ArrayList(*Node) = .empty;
            defer moving.deinit(gpa);
            try v.timeline.moving(&moving, gpa);
            if (moving.items.len > 0) {
                // (Only time moved on for them: styled from the animation
                // cache.)
                v.anim_cache.tick = true;
                defer v.anim_cache.tick = false;
                const misses = v.anim_cache.misses;
                const k = try containers.restyleChange(gpa, v.scratch.allocator(), v.doc, v.sheets, v.liveCtx(v.ctx()), v.kept.?, .{ .moving = moving.items }, v.text, v.images);
                try v.noteChanged(&changed, k.changed);
                try v.pushKept(k);
                v.stats.restyles += 1;
                // (Every style it made came from the animation cache.)
                tick_styles = only_time and k.changed != null and k.first == null and v.anim_cache.misses == misses;
                if (debug_why and !tick_styles) std.debug.print("tick styles kept: only time {}, changed known {}, one pass {}, computed in full {d}\n", .{ only_time, k.changed != null, k.first == null, v.anim_cache.misses - misses });
            }
        }
        const new_styles = &v.kept.?.styles;
        v.lap(&mark, &v.stats.style_ns);
        // Paint-only: the boxes take the new styles, the list is repainted
        // where they are painted.
        if (paint_only) {
            var boxes: std.ArrayList(*Box) = .empty;
            defer boxes.deinit(gpa);
            const changed_list: ?[]const *Node = if (changed) |c| c.items else null;
            if (try restyle.applyPaintOnlyBoxes(gpa, &v.layout.?, v.layout_styles.?, new_styles, changed_list, &boxes)) |_| {
                v.layout_styles = new_styles;
                v.stats.paint_only += 1;
                v.lap(&mark, &v.stats.layout_ns);
                defer v.lap(&mark, &v.stats.paint_ns);
                // (Once the list is up to date: nothing reads the styles
                // before these again.)
                defer if (tick_styles) v.dropTickStyles();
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
        }
        if (debug_why) {
            std.debug.print("relayout: paint_only {}, touched {d}, changed {?d}\n", .{ paint_only, touched.items.len, if (changed) |c| c.items.len else null });
            if (changed) |c| for (c.items) |n| {
                const os = v.layout_styles.?.get(n) orelse continue;
                const ns = new_styles.get(n) orelse continue;
                if (os == ns) continue;
                const e = n.asElement() orelse continue;
                @setEvalBranchQuota(1000000);
                inline for (std.meta.fields(@import("style/computed.zig").ComputedStyle)) |fld| {
                    if (!@import("style/diff.zig").deepEql(fld.type, @field(os.*, fld.name), @field(ns.*, fld.name))) std.debug.print("  <{s} id={s}> {s}\n", .{ e.local_name, e.getAttribute("id") orelse "", fld.name });
                }
            };
        }
        // A new layout, reusing the unchanged boxes.
        // (The previous result as it is: its index of boxes is read below.)
        const prev = v.layout.?;
        // Text changed (or styles in ways that decide no layout by
        // themselves) and no node came or went: when the layout comes out
        // with everything where it was, the list is updated in place.
        const in_place = !structural and !v.list_stale and v.list_updates < max_list_updates and
            (if (changed) |c| restyle.paintOnlyChanges(v.layout_styles.?, new_styles, c.items) else false);
        const a = try v.newLayoutArena();
        v.layout = try layout.relayoutDocument(a, v.doc, new_styles, v.viewport(), v.text, v.images, .{ .prev = &prev, .prev_styles = v.layout_styles.?, .touched = touched.items, .track = if (in_place) &v.track else null });
        v.layout_styles = new_styles;
        v.stats.relayouts += 1;
        v.lap(&mark, &v.stats.layout_ns);
        defer v.lap(&mark, &v.stats.paint_ns);
        if (in_place) {
            var boxes: std.ArrayList(*Box) = .empty;
            defer boxes.deinit(gpa);
            for (v.repaints.items) |n| if (v.layout.?.boxes.get(n)) |b| try boxes.append(gpa, b);
            // (updateDamage grows its list in the list's arena.)
            var dmg: std.ArrayList(paint.Damage) = .empty;
            if (try paint.updateRelayout(v.list_arena.allocator(), gpa, &v.list.?, &v.layout.?, &prev.boxes, prev.root, &v.track, v.text, boxes.items, &dmg)) {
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
        const copy = copy_ok and !v.list_stale and v.list_gen == prev.gen;
        if (copy) for (v.repaints.items) |n| if (v.layout.?.boxes.get(n)) |b| {
            var x: ?*Box = b;
            while (x) |y| : (x = y.parent) y.span_list = 0;
        };
        v.list_stale = true;
        v.list_copy = copy;
        return true;
    }
};

// ----------------------------------------------------------------------
// Tests

const testing = std.testing;

fn testView(html: []const u8) !*View {
    const S = struct {
        var fixed: text_mod.FixedText = .{};
    };
    return View.initHtml(testing.allocator, html, .{ .width = 400, .height = 300, .text = S.fixed.backend() });
}

/// The display list of a view equals one built from scratch.
fn expectFresh(v: *View) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    var k = try containers.computeKept(testing.allocator, scratch.allocator(), v.doc, v.sheets, v.ctx(), v.text, v.images);
    defer k.deinit();
    const res = try layout.layoutDocument(a, v.doc, &k.styles, v.viewport(), v.text, v.images);
    const fresh = try paint.build(a, &res, v.text);
    const cur = v.list.?;
    try testing.expectEqual(fresh.commands.len, cur.commands.len);
    for (fresh.commands, cur.commands) |x, y| try testing.expect(paint.sameCommand(x, y));
}

test "a view's frames follow DOM changes" {
    const v = try testView("<style>p{margin:4px} .big{font-size:30px} .red{color:red}</style><p id=a>Hello</p><p id=b>World</p>");
    defer v.deinit();
    const f0 = try v.frame();
    try testing.expect(f0.full);
    const body = v.doc.body().?;
    const pa = body.first_child.?;
    // Nothing changed: an empty frame.
    const f1 = try v.frame();
    try testing.expect(!f1.full and f1.damage.len == 0);
    // Text.
    try v.setText(pa.first_child.?, "Hello there, a longer text");
    _ = try v.frame();
    try expectFresh(v);
    // A class that only recolors: painted in place.
    try v.setAttribute(pa, "class", "red");
    const f2 = try v.frame();
    try testing.expect(!f2.full);
    try testing.expect(f2.damage.len > 0);
    try expectFresh(v);
    // A class that changes layout.
    try v.setAttribute(pa, "class", "big");
    _ = try v.frame();
    try expectFresh(v);
    // Insert and remove.
    const p = try v.createElement("p");
    try v.appendChild(p, try v.createText("New"));
    try v.appendChild(body, p);
    _ = try v.frame();
    try expectFresh(v);
    try v.remove(pa);
    _ = try v.frame();
    try expectFresh(v);
    // A new style sheet text.
    const style = v.doc.documentElement().?.first_child.?.first_child.?;
    try testing.expect(style.isHtml(.style));
    try v.setText(style.first_child.?, "p{margin:10px;color:blue}");
    _ = try v.frame();
    try expectFresh(v);
}

test "a view's hover state recolors in place" {
    const v = try testView("<style>a:hover{color:red} div{padding:2px}</style><div><a id=x>link</a></div><div>other</div>");
    defer v.deinit();
    _ = try v.frame();
    const a = v.doc.body().?.first_child.?.first_child.?;
    v.setState(.{ .hover = a });
    const f = try v.frame();
    try testing.expect(!f.full);
    try testing.expect(f.damage.len > 0);
    try testing.expect(v.stats.paint_only == 1);
    try expectFresh(v);
    v.setState(.{});
    _ = try v.frame();
    try expectFresh(v);
}

test "hit testing finds the topmost element" {
    const v = try testView("<style>body{margin:0} #a{width:100px;height:50px;background:red} #b{position:absolute;left:20px;top:10px;width:30px;height:20px;background:blue} #c{pointer-events:none;position:absolute;left:60px;top:0;width:40px;height:40px} #d{width:100px;height:40px;border-radius:20px;background:green}</style><div id=a></div><div id=b></div><div id=c></div><div id=d></div>");
    defer v.deinit();
    _ = try v.frame();
    const id = struct {
        fn of(h: ?Hit) []const u8 {
            const x = h orelse return "none";
            return x.element.asElement().?.getAttribute("id") orelse x.element.asElement().?.local_name;
        }
    }.of;
    try testing.expectEqualStrings("a", id(v.hitTest(5, 5)));
    try testing.expectEqualStrings("b", id(v.hitTest(25, 15)));
    // pointer-events: none lets the point through.
    try testing.expectEqualStrings("a", id(v.hitTest(70, 5)));
    // Rounded corners.
    try testing.expectEqualStrings("d", id(v.hitTest(50, 70)));
    try testing.expectEqualStrings("body", id(v.hitTest(2, 52)));
}

test "long chains of changes start over" {
    const v = try testView("<p>x</p>");
    defer v.deinit();
    _ = try v.frame();
    const t = v.doc.body().?.first_child.?.first_child.?;
    var buf: [32]u8 = undefined;
    for (0..200) |i| {
        try v.setText(t, try std.fmt.bufPrint(&buf, "text {d}", .{i}));
        _ = try v.frame();
    }
    try testing.expect(v.kept_chain.items.len < max_chain + 1);
    try expectFresh(v);
}

test "modal dialogs and popovers enter the top layer" {
    const v = try testView("<style>body{margin:0} #b{width:100px;height:30px}</style><button id=b>open</button><dialog id=d><button id=x>x</button></dialog><div id=p popover>pop</div>");
    defer v.deinit();
    _ = try v.frame();
    const b = v.elementById("b").?;
    const d = v.elementById("d").?;
    _ = try v.focusElement(b);
    try v.showModal(d);
    _ = try v.frame();
    try expectFresh(v);
    // The focus moved in; the rest is inert; the backdrop covers the page.
    try testing.expectEqual(v.elementById("x").?, v.focused().?);
    try testing.expectEqual(d, v.hitTest(5, 5).?.element);
    try testing.expect(v.hitTest(5, 5).?.backdrop);
    try testing.expect(!try v.focusElement(b));
    try v.closeDialog(d, "done");
    _ = try v.frame();
    try expectFresh(v);
    try testing.expectEqual(b, v.focused().?);
    try testing.expectEqual(b, v.hitTest(5, 5).?.element);
    var saw_close = false;
    for (v.events()) |e| if (e.type == .close and e.target == d) {
        saw_close = true;
    };
    try testing.expect(saw_close);
    const p = v.elementById("p").?;
    try v.showPopover(p);
    _ = try v.frame();
    try expectFresh(v);
    try testing.expect(v.doc.topLayerKind(p) == .popover);
    try v.togglePopover(p);
    _ = try v.frame();
    try testing.expect(v.doc.topLayerKind(p) == null);
    try expectFresh(v);
}

test "bindings follow the model and report edits" {
    const v = try testView("<style>body{margin:0} .on{color:red}</style><p id=t data-text=user.name>x</p><input id=i data-model=user.email><input id=c type=checkbox data-model=prefs.news><div id=d data-visible=cart.open data-class=\"on:cart.open, off:!cart.open\">cart</div><button id=b data-enabled=form.valid data-action=save>Save</button>");
    defer v.deinit();
    _ = try v.frame();
    const list = try v.bindings();
    try testing.expectEqual(@as(usize, 8), list.len);
    try testing.expectEqual(@as(usize, 1), try v.setBinding("user.name", .{ .text = "Ann" }));
    try testing.expectEqual(@as(usize, 1), try v.setBinding("user.email", .{ .text = "ann@example.com" }));
    try testing.expectEqual(@as(usize, 1), try v.setBinding("prefs.news", .{ .boolean = true }));
    try testing.expectEqual(@as(usize, 3), try v.setBinding("cart.open", .{ .boolean = false }));
    try testing.expectEqual(@as(usize, 1), try v.setBinding("form.valid", .{ .number = 0 }));
    _ = try v.frame();
    try expectFresh(v);
    const t = v.elementById("t").?;
    try testing.expectEqualStrings("Ann", t.first_child.?.textData());
    try testing.expectEqualStrings("ann@example.com", v.controlValue(v.elementById("i").?));
    try testing.expect(v.elementById("c").?.asElement().?.isChecked());
    const d = v.elementById("d").?.asElement().?;
    try testing.expect(d.hasAttribute("hidden"));
    try testing.expectEqualStrings("off", d.getAttribute("class").?);
    try testing.expect(v.elementById("b").?.asElement().?.hasAttribute("disabled"));
    // The user types: a model event with the key and the value.
    _ = try v.focusElement(v.elementById("i").?);
    try v.input(.{ .text = "!" });
    _ = try v.frame();
    var saw = false;
    for (v.events()) |e| if (e.type == .model) {
        try testing.expectEqualStrings("user.email", e.value);
        try testing.expectEqualStrings("ann@example.com!", e.data.?);
        saw = true;
    };
    try testing.expect(saw);
    // Mistakes are reported.
    var problems = try bind.validate(testing.allocator, try v.bindings());
    defer problems.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), problems.items.len);
}

test "a button the author gave a background or border is drawn as its CSS box" {
    // Untouched buttons, input buttons and disabled buttons keep the native look.
    const v = try testView("<button>native</button><input type=button value=native><button disabled>native</button><button style=\"background:#123456\">filled</button><button style=\"border:1px solid #654321\">bordered</button>");
    defer v.deinit();
    const f = try v.frame();
    var native: usize = 0;
    var filled = false;
    var bordered = false;
    for (f.list.commands) |c| switch (c) {
        .control => |ctl| if (ctl.kind == .button) {
            native += 1;
        },
        .rect => |r| if (r.color.r == 0x12 and r.color.g == 0x34 and r.color.b == 0x56) {
            filled = true;
        },
        .border => |b| if (b.sides[0].color.r == 0x65 and b.sides[0].color.g == 0x43 and b.sides[0].color.b == 0x21) {
            bordered = true;
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 3), native);
    try testing.expect(filled);
    try testing.expect(bordered);
}

test "a bound select shows the option with the model's value" {
    const v = try testView("<select id=s data-model=prefs.size><option value=s>Small</option><option value=m>Medium</option><option>Large</option></select>");
    defer v.deinit();
    _ = try v.frame();
    const s = v.elementById("s").?;
    try testing.expectEqualStrings("s", v.controlValue(s));
    _ = try v.setBinding("prefs.size", .{ .text = "m" });
    _ = try v.frame();
    try expectFresh(v);
    try testing.expectEqualStrings("m", v.controlValue(s));
    // An option without a value attribute is matched by its text.
    _ = try v.setBinding("prefs.size", .{ .text = "Large" });
    try testing.expectEqualStrings("Large", v.controlValue(s));
}

test "input method edits replace what changed" {
    const v = try testView("<input id=i value=\"teh cat\"><input id=m maxlength=4><button id=b>b</button>");
    defer v.deinit();
    _ = try v.frame();
    try testing.expect(v.textInputState() == null);
    const i = v.elementById("i").?;
    _ = try v.focusElement(i);
    var st = v.textInputState().?;
    try testing.expectEqual(i, st.field);
    try testing.expectEqualStrings("teh cat", st.value);
    // A click puts the caret after "teh"; the state follows.
    const f = try v.doc.formState(i);
    f.selection_start = 3;
    f.selection_end = 3;
    st = v.textInputState().?;
    try testing.expectEqual(@as(u32, 3), st.selection_start);
    // Autocorrect: "teh" becomes "the", the caret after it.
    try v.input(.{ .replace_text = .{ .start = 0, .end = 3, .text = "the", .selection_start = 3, .selection_end = 3 } });
    _ = try v.frame();
    try testing.expectEqualStrings("the cat", v.controlValue(i));
    try testing.expectEqual(@as(u32, 3), f.selection_start);
    var saw = false;
    for (v.events()) |e| if (e.type == .input) {
        try testing.expectEqual(.insertReplacementText, e.input_type);
        try testing.expectEqualStrings("the", e.data.?);
        saw = true;
    };
    try testing.expect(saw);
    // Deleting; a selection alone; multi-byte text (offsets inside a code
    // point go back to its start).
    try v.input(.{ .replace_text = .{ .start = 1, .end = 2, .text = "", .selection_start = 1, .selection_end = 1 } });
    try testing.expectEqualStrings("te cat", v.controlValue(i));
    try v.input(.{ .replace_text = .{ .start = 0, .end = 0, .text = "", .selection_start = 0, .selection_end = 6 } });
    try testing.expectEqual(@as(u32, 0), f.selection_start);
    try testing.expectEqual(@as(u32, 6), f.selection_end);
    try v.input(.{ .replace_text = .{ .start = 5, .end = 6, .text = "f\u{e9}", .selection_start = 7, .selection_end = 7 } });
    try testing.expectEqualStrings("te caf\u{e9}", v.controlValue(i));
    try testing.expectEqual(@as(u32, 6), f.selection_start);
    // A whole-text report, as Android's keyboards make.
    st = v.textInputState().?;
    const r = ReplaceText.between(st.value, st.selection_start, "te caf\u{e9}s", 9, 9);
    try v.input(.{ .replace_text = r });
    try testing.expectEqualStrings("te caf\u{e9}s", v.controlValue(i));
    try testing.expectEqual(@as(u32, 9), f.selection_start);
    // What the field refuses (maxlength) leaves the caret after what went
    // in, for the host to read back.
    const m = v.elementById("m").?;
    _ = try v.focusElement(m);
    try v.input(.{ .replace_text = .{ .start = 0, .end = 0, .text = "abcdef", .selection_start = 6, .selection_end = 6 } });
    st = v.textInputState().?;
    try testing.expectEqualStrings("abcd", st.value);
    try testing.expectEqual(@as(u32, 4), st.selection_start);
    // Not a text field.
    _ = try v.focusElement(v.elementById("b").?);
    try testing.expect(v.textInputState() == null);
}

test "hover and press under :has() restyle what they change, paint-only" {
    const v = try testView("<style>.card{border:1px solid #ccc;padding:2px} .card:hover{border-color:blue} .card:has(.star:hover){background:#ffe}" ++
        " .cards:has(.card:hover) .card:not(:hover) .meta{color:gray} .cards:not(:has(.card:hover)) h3{color:green} .cards:has(> .card:hover) p{color:red}" ++
        " .star{border:0;background:#eee} .star:hover{background:#fd8} .star:active{background:#fa0} button:active{color:red}</style>" ++
        "<div class=cards><div class=card id=a><div class=meta>m <button class=star id=sa>s</button></div><h3>A</h3><p>p</p></div>" ++
        "<div class=card id=b><div class=meta>m <button class=star id=sb>s</button></div><h3>B</h3></div><div class=card id=c><button id=n>n</button></div></div><p id=out>x</p>");
    defer v.deinit();
    _ = try v.frame();
    const relayouts = v.stats.relayouts;
    for ([_]?[]const u8{ "sa", "sb", "b", "c", "sa", null, "sb", "out", "a" }) |id| {
        v.setState(.{ .hover = if (id) |i| v.elementById(i) else null });
        _ = try v.frame();
        try expectFresh(v);
    }
    // Pressed and released: the buttons' backgrounds (styled, native) change
    // without a layout.
    for ([_][]const u8{ "sb", "n" }) |id| {
        const el = v.elementById(id).?;
        v.setState(.{ .hover = el, .active = el });
        _ = try v.frame();
        try expectFresh(v);
        v.setState(.{ .hover = el });
        _ = try v.frame();
        try expectFresh(v);
    }
    try testing.expectEqual(relayouts, v.stats.relayouts);
}

test "replaced ranges turn the previous list into the new one" {
    const v = try testView("<style>a:hover{color:red} b:hover{color:blue} div{padding:2px} div:hover{background:#eee}</style><div><a id=x>link</a> <b id=y>bold</b></div><div>other</div>");
    defer v.deinit();
    _ = try v.frame();
    var copy: std.ArrayList(paint.Command) = .empty;
    defer copy.deinit(testing.allocator);
    try copy.appendSlice(testing.allocator, v.displayList().?.commands);
    for ([_]?[]const u8{ "x", "y", null, "x" }) |id| {
        v.setState(.{ .hover = if (id) |i| v.elementById(i) else null });
        const f = try v.frame();
        try testing.expect(!f.full and !f.rewritten);
        try testing.expect(f.replaced.len > 0);
        // (Applied from the last part, so earlier indices stay valid.)
        var k = f.replaced.len;
        while (k > 0) {
            k -= 1;
            const r = f.replaced[k];
            try copy.replaceRange(testing.allocator, r.old_start, r.old_end - r.old_start, f.list.commands[r.new_start..r.new_end]);
        }
        try testing.expectEqual(f.list.commands.len, copy.items.len);
        for (copy.items, f.list.commands) |a, b| try testing.expect(paint.sameCommand(a, b));
    }
}

test "text that fits where the text was is painted again in place" {
    const v = try testView("<style>body{margin:0} .row{display:flex;height:20px} .c{width:100px;height:20px} .pill{color:green} .late{color:red} .k{width:120px} .k small{display:block}</style>" ++
        "<div class=row><div class=c id=a>12.50</div><div class=c><span id=p class=pill>ok</span></div><div class=c>kept</div></div>" ++
        "<div class=row><div class=c>other</div></div><div class=k><small>label</small><b id=n>100</b> <i>up</i></div><p id=w>wraps</p>");
    defer v.deinit();
    _ = try v.frame();
    var copy: std.ArrayList(paint.Command) = .empty;
    defer copy.deinit(testing.allocator);
    try copy.appendSlice(testing.allocator, v.displayList().?.commands);
    const a = v.elementById("a").?;
    const p = v.elementById("p").?;
    const n = v.elementById("n").?;
    // A cell's text, a pill's text with its class (paint-only), and text
    // in an anonymous block beside a block: the layout comes out with
    // every box where it was.
    const Step = struct { el: *Node, text: []const u8, class: ?[]const u8 = null };
    for ([_]Step{ .{ .el = a, .text = "99.75" }, .{ .el = p, .text = "late", .class = "pill late" }, .{ .el = n, .text = "250" }, .{ .el = a, .text = "1.00" } }) |s| {
        const builds = v.stats.list_builds;
        try v.setTextContent(s.el, s.text);
        if (s.class) |c| try v.setAttribute(s.el, "class", c);
        const f = try v.frame();
        try testing.expect(!f.full and !f.rewritten);
        try testing.expect(f.damage.len > 0 and f.replaced.len > 0);
        try testing.expectEqual(builds, v.stats.list_builds);
        try expectFresh(v);
        // (The replaced ranges turn the list before into this one.)
        var k = f.replaced.len;
        while (k > 0) {
            k -= 1;
            const r = f.replaced[k];
            try copy.replaceRange(testing.allocator, r.old_start, r.old_end - r.old_start, f.list.commands[r.new_start..r.new_end]);
        }
        try testing.expectEqual(f.list.commands.len, copy.items.len);
        for (copy.items, f.list.commands) |x, y| try testing.expect(paint.sameCommand(x, y));
    }
    // Hover still finds the boxes built since (their runs follow them).
    v.setState(.{ .hover = p });
    _ = try v.frame();
    try expectFresh(v);
    v.setState(.{});
    // Text that changes the height of its block moves what follows: the
    // list is built again.
    const builds = v.stats.list_builds;
    try v.setTextContent(v.elementById("w").?, "a much longer text that wraps onto several lines in a viewport this narrow, and so makes the paragraph taller than it was");
    const f = try v.frame();
    try testing.expect(f.full);
    try testing.expectEqual(builds + 1, v.stats.list_builds);
    try expectFresh(v);
}

test "class changes restyle what their selectors reach" {
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(testing.allocator);
    try html.appendSlice(testing.allocator, "<style>.box:has(.x){color:red} .box:has(.x) .t{background:blue} .box:not(:has(.y)) .u{color:green} " ++
        ".on + .row{border-top:2px solid red} .on .d{color:red} .sel ~ .row .d{font-weight:bold} .panel{display:none} .panel.show{display:block} .a .b{color:#333} [class~=tok]{outline:1px solid red}</style>" ++
        "<div class=box id=b1><span id=s1>one</span><span class=t>t</span><span class=u>u</span></div><div class=box><span class=x>x</span><span class=t>t</span></div>" ++
        "<div class='panel a' id=pn>");
    for (0..200) |_| try html.appendSlice(testing.allocator, "<div class=row><span class='d b'>cell</span></div>");
    try html.appendSlice(testing.allocator, "</div><div id=rows>");
    for (0..50) |i| {
        var buf: [64]u8 = undefined;
        try html.appendSlice(testing.allocator, try std.fmt.bufPrint(&buf, "<div class=row id=r{d}><span class=d>cell</span></div>", .{i}));
    }
    try html.appendSlice(testing.allocator, "</div>");
    const v = try testView(html.items);
    defer v.deinit();
    _ = try v.frame();
    const Step = struct { id: []const u8, class: []const u8 };
    for ([_]Step{
        // Inside :has() (and :not(:has())): the anchors above.
        .{ .id = "s1", .class = "x" },   .{ .id = "s1", .class = "y" },        .{ .id = "s1", .class = "" },
        // The next sibling; descendants; every later sibling.
        .{ .id = "r3", .class = "row on" }, .{ .id = "r3", .class = "row" },   .{ .id = "r7", .class = "row sel" },
        .{ .id = "r7", .class = "row" },
        // A class only in subject compounds on an element with much below
        // it; an attribute selector on class; a class no selector names.
        .{ .id = "pn", .class = "panel a show" }, .{ .id = "pn", .class = "panel a show tok" }, .{ .id = "pn", .class = "panel a show nothing" },
        .{ .id = "pn", .class = "panel show" },   .{ .id = "pn", .class = "panel a" },
    }) |s| {
        try v.setAttribute(v.elementById(s.id).?, "class", s.class);
        _ = try v.frame();
        try expectFresh(v);
    }
    // Never by computing everything again.
    try testing.expectEqual(@as(u32, 1), v.stats.full_styles);
}

test "a state inside :not() or :is() restyles what it reaches" {
    const v = try testView("<style>.card:not(:hover) .meta{color:gray} .card:not(:focus-within) .hint{color:blue} " ++
        ".wrap:is(.x, :hover) .m{font-weight:bold} :is(:hover > *) > .deep{color:red} .card:not(:hover) + .card .meta{background:#eee}</style>" ++
        "<div id=top><div class=card id=c1><span class=meta id=m1>m</span><input id=i1><span class=hint>h</span></div>" ++
        "<div class=card id=c2><span class=meta>m</span><span class=hint>h</span></div></div>" ++
        "<div class=wrap id=w><p id=p><span class=deep>d</span><span class=m>m</span></p></div>");
    defer v.deinit();
    _ = try v.frame();
    const id = struct {
        fn of(view: *View, s: []const u8) *Node {
            return view.elementById(s).?;
        }
    }.of;
    const states = [_]State{
        .{ .hover = id(v, "m1") },
        .{ .hover = id(v, "c2") },
        .{ .hover = id(v, "top") },
        .{ .hover = id(v, "p") },
        .{ .hover = id(v, "w") },
        .{ .hover = id(v, "i1"), .focus = id(v, "i1") },
        .{ .focus = id(v, "i1") },
        .{},
    };
    for (states) |s| {
        v.setState(s);
        _ = try v.frame();
        try expectFresh(v);
    }
    try testing.expectEqual(@as(u32, 1), v.stats.full_styles);
}

test "hidden and disabled restyle what depends on them" {
    const v = try testView("<style>[hidden] + p{color:red} form:has(:disabled) .any{color:blue} input:disabled + span{color:gray} fieldset:disabled .q{color:red} form:invalid .sub{color:red} :enabled + .en{color:green}</style>" ++
        "<p id=h>hidden</p><p>next</p><form><fieldset id=fs><input id=i required value=''><span class=q>q</span><span class=en>en</span></fieldset><button id=b type=button>b</button><span class=en>en</span><span class=sub>sub</span><span class=any>any</span></form>");
    defer v.deinit();
    _ = try v.frame();
    const Step = struct { id: []const u8, name: []const u8, on: bool };
    for ([_]Step{
        .{ .id = "h", .name = "hidden", .on = true },    .{ .id = "h", .name = "hidden", .on = false },
        .{ .id = "i", .name = "disabled", .on = true },  .{ .id = "i", .name = "disabled", .on = false },
        .{ .id = "fs", .name = "disabled", .on = true }, .{ .id = "b", .name = "disabled", .on = true },
        .{ .id = "fs", .name = "disabled", .on = false }, .{ .id = "b", .name = "disabled", .on = false },
    }) |s| {
        const el = v.elementById(s.id).?;
        if (s.on) try v.setAttribute(el, s.name, "") else try v.removeAttribute(el, s.name);
        _ = try v.frame();
        try expectFresh(v);
    }
    try testing.expectEqual(@as(u32, 1), v.stats.full_styles);
}

test "a model with many keys sets one without the others" {
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(testing.allocator);
    for (0..300) |i| {
        var buf: [128]u8 = undefined;
        try html.appendSlice(testing.allocator, try std.fmt.bufPrint(&buf, "<p><b data-text='row{d}.name'>n</b> <i data-text='row{d}.qty' data-class='low:row{d}.low, high:!row{d}.low'>0</i></p>", .{ i, i, i, i }));
    }
    try html.appendSlice(testing.allocator, "<p data-text='row7.name' id=again>n</p>");
    const v = try testView(html.items);
    defer v.deinit();
    _ = try v.frame();
    try testing.expectEqual(@as(usize, 2), try v.setBinding("row7.name", .{ .text = "Seven" }));
    try testing.expectEqual(@as(usize, 1), try v.setBinding("row299.qty", .{ .number = 12 }));
    try testing.expectEqual(@as(usize, 2), try v.setBinding("row299.low", .{ .boolean = true }));
    try testing.expectEqual(@as(usize, 0), try v.setBinding("row300.name", .{ .text = "none" }));
    _ = try v.frame();
    try expectFresh(v);
    try testing.expectEqualStrings("Seven", v.elementById("again").?.first_child.?.textData());
    // A binding attribute that changes: the keys follow.
    try v.setAttribute(v.elementById("again").?, "data-text", "other.key");
    try testing.expectEqual(@as(usize, 1), try v.setBinding("row7.name", .{ .text = "7" }));
    try testing.expectEqual(@as(usize, 1), try v.setBinding("other.key", .{ .text = "moved" }));
    try testing.expectEqualStrings("moved", v.elementById("again").?.first_child.?.textData());
}

test "a select opens its picker and takes the host's choice" {
    const v = try testView("<style>body{margin:0} select{width:120px;height:24px}</style><select id=s><option>One</option><option value=2>Two</option></select>");
    defer v.deinit();
    _ = try v.frame();
    const s = v.elementById("s").?;
    try v.input(.{ .pointer_down = .{ .x = 20, .y = 10 } });
    try v.input(.{ .pointer_up = .{ .x = 20, .y = 10 } });
    _ = try v.frame();
    var saw = false;
    for (v.events()) |e| if (e.type == .picker and e.target == s) {
        saw = true;
    };
    try testing.expect(saw);
    try testing.expectEqualStrings("One", v.controlValue(s));
    try v.selectOption(s, s.first_child.?.next_sibling.?);
    _ = try v.frame();
    try expectFresh(v);
    try testing.expectEqualStrings("2", v.controlValue(s));
}

/// The opacity of the first group with opacity between 0 and 1 (exclusive)
/// in the view's list, or null.
fn groupOpacity(v: *View) ?f32 {
    for (v.list.?.commands) |cmd| switch (cmd) {
        .push_layer => |l| if (l.opacity > 0 and l.opacity < 1) return l.opacity,
        else => {},
    };
    return null;
}

test "finished animations stop the clock" {
    const v = try testView("<style>@keyframes a{from{opacity:0}} div{height:10px;background:red;animation:a 0.3s linear}</style><div></div>");
    defer v.deinit();
    v.setTime(1);
    _ = try v.frame();
    try testing.expect(v.animating());
    v.setTime(1.15);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.5), groupOpacity(v).?, 0.01);
    // Past its end: one more frame shows the element as it is, then
    // nothing changes with time.
    v.setTime(1.5);
    _ = try v.frame();
    try testing.expect(groupOpacity(v) == null);
    try testing.expect(!v.animating());
    v.setTime(2);
    const f = try v.frame();
    try testing.expect(!f.full and f.damage.len == 0);
    try testing.expect(v.nextWake() == null);
}

test "fading an element in doesn't style what's below it again each frame" {
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(testing.allocator);
    try html.appendSlice(testing.allocator, "<style>@keyframes a{from{opacity:0;transform:translateY(16px)}} #p{animation:a 1s linear} span{color:red}</style><div id=p>");
    for (0..500) |_| try html.appendSlice(testing.allocator, "<div><span>text</span></div>");
    try html.appendSlice(testing.allocator, "</div>");
    const v = try testView(html.items);
    defer v.deinit();
    v.setTime(1);
    _ = try v.frame();
    const before = v.chainBytes().chain;
    for (0..20) |i| {
        v.setTime(1.1 + @as(f64, @floatFromInt(i)) * 0.01);
        _ = try v.frame();
    }
    try testing.expectApproxEqAbs(@as(f32, 0.29), groupOpacity(v).?, 0.01);
    // (Each frame's own table of styles, and little more: a style for each
    // of the 1000 elements would be about a megabyte a frame.)
    try testing.expect(v.chainBytes().chain - before < 4 << 20);
}

test "what says opacity: inherit follows an animation above it" {
    const v = try testView("<style>@keyframes a{from{opacity:0}} #p{animation:a 1s linear} #c{opacity:inherit}</style><div id=p><div id=c>x</div></div>");
    defer v.deinit();
    v.setTime(1);
    _ = try v.frame();
    v.setTime(1.5);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.5), v.styles().?.get(v.elementById("c").?).?.opacity, 0.01);
}

test "what's inherited from an animated element still follows it" {
    const v = try testView("<style>@keyframes a{from{color:rgb(0,0,0)}to{color:rgb(200,0,0)}} #p{animation:a 1s linear}</style><div id=p><div id=c>x</div></div>");
    defer v.deinit();
    v.setTime(1);
    _ = try v.frame();
    v.setTime(1.5);
    _ = try v.frame();
    try testing.expect(v.styles().?.get(v.elementById("c").?).?.color.c[0] > 50);
}

test "elementById finds what's there now" {
    const v = try testView("<div id=a></div><div id=b></div>");
    defer v.deinit();
    _ = try v.frame();
    const a = v.elementById("a").?;
    try testing.expectEqual(a, v.elementById("a").?);
    // Taken out: not found.
    try v.remove(a);
    try testing.expect(v.elementById("a") == null);
    // Its id goes to another: that one.
    const b = v.elementById("b").?;
    try v.setAttribute(b, "id", "a");
    try testing.expectEqual(b, v.elementById("a").?);
    try testing.expect(v.elementById("b") == null);
}

test "a delayed animation wakes the host when it starts" {
    const v = try testView("<style>@keyframes a{from{opacity:0}} div{height:10px;background:red;animation:a 1s linear 2s}</style><div></div>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try testing.expect(!v.animating());
    try testing.expectApproxEqAbs(@as(f64, 2), v.nextWake().?, 1e-9);
    v.setTime(2.5);
    _ = try v.frame();
    try testing.expect(v.animating());
    try testing.expectApproxEqAbs(@as(f32, 0.5), groupOpacity(v).?, 0.01);
}

test "animations in display:none subtrees don't run, and restart when shown" {
    const v = try testView("<style>@keyframes a{from{opacity:0}} .hide{display:none} p{height:10px;background:red;animation:a 1s linear}</style><div id=d class=hide><p></p></div>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try testing.expect(!v.animating());
    v.setTime(5);
    _ = try v.frame();
    try testing.expect(!v.animating());
    // Shown: the animation starts now.
    try v.setAttribute(v.elementById("d").?, "class", "");
    _ = try v.frame();
    try testing.expect(v.animating());
    v.setTime(5.5);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.5), groupOpacity(v).?, 0.01);
    // Hidden again: it stops.
    try v.setAttribute(v.elementById("d").?, "class", "hide");
    _ = try v.frame();
    try testing.expect(!v.animating());
}

test "an element's own animation restarts each time it's shown again" {
    const v = try testView("<style>@keyframes a{from{opacity:0}} p{display:none;height:10px;background:red;animation:a 1s linear} p.on{display:block}</style><p id=p></p>");
    defer v.deinit();
    const p = v.elementById("p").?;
    v.setTime(0);
    _ = try v.frame();
    try testing.expect(!v.animating());
    try v.setAttribute(p, "class", "on");
    _ = try v.frame();
    try testing.expect(v.animating());
    v.setTime(2);
    _ = try v.frame();
    try testing.expect(!v.animating());
    try v.setAttribute(p, "class", "");
    _ = try v.frame();
    v.setTime(5);
    _ = try v.frame();
    // Shown again: it starts again, from the start.
    try v.setAttribute(p, "class", "on");
    _ = try v.frame();
    try testing.expect(v.animating());
    v.setTime(5.5);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.5), groupOpacity(v).?, 0.01);
}

test "an element shown in a frame that also inserts beside it: the animations below it start" {
    const v = try testView("<style>@keyframes pulse{50%{opacity:.5}} .bar{display:none} .bar.on{display:flex} .bar.on .mic{animation:pulse 1s infinite}</style><div id=w><div class=bar id=b><span class=mic>m</span></div></div>");
    defer v.deinit();
    const b = v.elementById("b").?;
    v.setTime(0);
    _ = try v.frame();
    try testing.expect(!v.animating());
    // (Inserting restyles the parent's children with the new class
    // already: the change must still be seen.)
    try v.setAttribute(b, "class", "bar on");
    try v.appendChild(v.elementById("w").?, try v.createElement("i"));
    _ = try v.frame();
    try testing.expect(v.animating());
    try v.setAttribute(b, "class", "bar");
    _ = try v.frame();
    try testing.expect(!v.animating());
    v.setTime(3);
    try v.setAttribute(b, "class", "bar on");
    try v.appendChild(v.elementById("w").?, try v.createElement("i"));
    _ = try v.frame();
    try testing.expect(v.animating());
}

test "inserted elements' animations run, and removed ones' stop" {
    const v = try testView("<style>@keyframes a{from{opacity:0}} @keyframes spin{to{opacity:0.5}} p{height:10px;background:red;animation:a 1s linear} i{display:block;height:10px;animation:spin 1s infinite}</style><div id=d></div>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try testing.expect(!v.animating());
    // (Inserted while nothing else changes.)
    const p = try v.createElement("p");
    try v.appendChild(v.elementById("d").?, p);
    const i = try v.createElement("i");
    try v.appendChild(p, i);
    v.setTime(1);
    _ = try v.frame();
    try testing.expect(v.animating());
    v.setTime(1.5);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.5), groupOpacity(v).?, 0.01);
    // Removed: nothing moves (the inner one would forever).
    try v.remove(p);
    v.setTime(1.6);
    _ = try v.frame();
    try testing.expect(!v.animating());
    try testing.expect(v.nextWake() == null);
}

test "preferences change what media queries match" {
    const v = try testView("<style>@keyframes a{from{opacity:0}} p{height:10px;background:red;animation:a 1s linear} @media (prefers-reduced-motion: reduce){p{animation:none}} @media (prefers-color-scheme: dark){p{background:blue}}</style><p id=p></p>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try testing.expect(v.animating());
    v.setPreferences(true, true);
    v.setTime(0.1);
    _ = try v.frame();
    try testing.expect(!v.animating());
    const s = v.kept.?.styles.get(v.elementById("p").?).?;
    try testing.expectEqual(@as(f32, 255), s.background_color.c[2]);
}

test "pseudo-element animations run" {
    const v = try testView("<style>@keyframes a{from{opacity:0}} div::before{content:'';display:block;height:10px;background:red;animation:a 1s linear}</style><div></div>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try testing.expect(v.animating());
    v.setTime(0.5);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.5), groupOpacity(v).?, 0.01);
    v.setTime(0.75);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.75), groupOpacity(v).?, 0.01);
    try expectFresh(v);
    v.setTime(2);
    _ = try v.frame();
    try testing.expect(groupOpacity(v) == null);
    try testing.expect(!v.animating());
}

test "a modal dialog's backdrop animates" {
    const v = try testView("<style>@keyframes fade{from{opacity:0}} dialog::backdrop{background:rgba(0,0,0,.5);animation:fade 1s linear}</style><dialog id=d>hi</dialog>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try v.showModal(v.elementById("d").?);
    _ = try v.frame();
    try testing.expect(v.animating());
    v.setTime(0.5);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.5), groupOpacity(v).?, 0.01);
    v.setTime(1.5);
    _ = try v.frame();
    try testing.expect(groupOpacity(v) == null);
    try testing.expect(!v.animating());
}

test "pseudo-element transitions run" {
    const v = try testView("<style>div::after{content:'';display:block;height:10px;background:red;transition:opacity 1s linear} .o::after{opacity:0}</style><div id=d></div>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try v.setAttribute(v.elementById("d").?, "class", "o");
    _ = try v.frame();
    try testing.expect(v.animating());
    v.setTime(0.25);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.75), groupOpacity(v).?, 0.01);
    v.setTime(2);
    _ = try v.frame();
    try testing.expect(!v.animating());
}

test "transform and opacity animations repaint without a new list" {
    const v = try testView("<style>@keyframes a{from{opacity:0;transform:translateY(10px)}} body{margin:0} div{height:10px;background:red;animation:a 1s linear} p{height:10px}</style><div></div><p>text</p>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    for (1..5) |i| {
        v.setTime(@as(f64, @floatFromInt(i)) * 0.1);
        const f = try v.frame();
        try testing.expect(!f.full);
        try testing.expect(f.damage.len > 0);
    }
    try expectFresh(v);
}

test "animations keep their timing when transitions end" {
    const v = try testView("<style>@keyframes spin{from{opacity:0}} #a{height:10px;background:red;animation:spin 10s linear} #b{height:10px;background:blue;transition:opacity 0.1s linear,transform 0.1s linear} .o{opacity:0.5;transform:translateX(5px)}</style><div id=a></div><div id=b></div>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    // Transitions start and end (their values go), others start after.
    for (0..4) |k| {
        try v.setAttribute(v.elementById("b").?, "class", if (k % 2 == 0) "o" else "");
        v.setTime(@as(f64, @floatFromInt(k)) + 0.05);
        _ = try v.frame();
        v.setTime(@as(f64, @floatFromInt(k)) + 0.5);
        _ = try v.frame();
    }
    try expectFresh(v);
    // The animation is where its own clock says (not started over).
    v.setTime(5);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.5), groupOpacity(v).?, 0.01);
}

test "a fling glides on (diagonal flicks, frames several at a time)" {
    const v = try testView("<style>body{margin:0} #s{height:200px;overflow:auto} #c{height:5000px}</style><div id=s><div id=c></div></div>");
    defer v.deinit();
    v.setTime(1);
    _ = try v.frame();
    const s = v.elementById("s").?;
    // (Diagonally, as fingers flick: the scroller only scrolls down.)
    var x: f32 = 50;
    var y: f32 = 180;
    var t: f64 = 1;
    try v.input(.{ .pointer_down = .{ .id = 2, .kind = .touch, .x = x, .y = y, .time = t } });
    for (0..6) |_| {
        t += 1.0 / 120.0;
        y -= 20;
        x += 8;
        try v.input(.{ .pointer_move = .{ .id = 2, .kind = .touch, .x = x, .y = y, .time = t } });
    }
    try v.input(.{ .pointer_up = .{ .id = 2, .kind = .touch, .x = x, .y = y, .time = t } });
    const released = v.scrollOffset(s)[1];
    // Frames at the same time (a host making one per round of events),
    // then later ones: it keeps going.
    for (0..10) |k| {
        v.setTime(t + 0.05 * @as(f64, @floatFromInt(k)));
        _ = try v.frame();
        _ = try v.frame();
    }
    try testing.expect(v.animating());
    try testing.expect(v.scrollOffset(s)[1] > released + 200);
}

// ----------------------------------------------------------------------
// Robustness: what once crashed or hung an app

fn touchInput(v: *View, comptime what: enum { down, move, up }, id: u32, x: f32, y: f32, t: f64) !void {
    const p: input.Pointer = .{ .id = id, .kind = .touch, .x = x, .y = y, .time = t };
    try v.input(switch (what) {
        .down => .{ .pointer_down = p },
        .move => .{ .pointer_move = p },
        .up => .{ .pointer_up = p },
    });
}

test "invalid UTF-8 from a clipboard or the app is made valid, not a crash" {
    const v = try testView("<textarea id=t></textarea><p id=p>x</p>");
    defer v.deinit();
    _ = try v.frame();
    const t = v.elementById("t").?;
    _ = try v.focusElement(t);
    // A character cut short; U+1F600 as Android's JNI gives it.
    try v.input(.{ .paste = "price \xE2\x82 \xED\xA0\xBD\xED\xB8\x80" });
    _ = try v.frame();
    try testing.expectEqualStrings("price \u{FFFD} \u{1F600}", v.controlValue(t));
    try v.setControlValue(t, "\xff");
    try v.setTextContent(v.elementById("p").?, "caf\xC3");
    _ = try v.frame();
    try testing.expectEqualStrings("\u{FFFD}", v.controlValue(t));
}

test "a node inserted before itself stays where it is" {
    const v = try testView("<div id=d><p id=a></p><p id=b></p></div>");
    defer v.deinit();
    _ = try v.frame();
    const a = v.elementById("a").?;
    try v.insertBefore(v.elementById("d").?, a, a);
    try testing.expect(a.next_sibling == v.elementById("b").?);
    try testing.expectError(error.NotFound, v.insertBefore(v.elementById("d").?, try v.createElement("p"), v.doc.body().?));
    try testing.expectError(error.HierarchyRequest, v.insertBefore(a, v.elementById("d").?, null));
    _ = try v.frame();
}

test "compact lets go of the arenas updates set aside" {
    const v = try testView("<style>p{margin:2px}</style><p id=a>x</p><p>y</p>");
    defer v.deinit();
    _ = try v.frame();
    const t = v.elementById("a").?.first_child.?;
    var buf: [48]u8 = undefined;
    // (Relayouts, each in an arena of its own; starting over sets them aside.)
    for (0..6) |i| {
        try v.setText(t, try std.fmt.bufPrint(&buf, "a longer text, number {d}", .{i}));
        _ = try v.frame();
    }
    try testing.expect(v.layout_arenas.items.len > 1);
    try v.compact();
    try testing.expectEqual(@as(usize, 1), v.layout_arenas.items.len);
    try testing.expectEqual(@as(usize, 0), v.arena_pool.items.len);
    try testing.expect(v.list_arena.spare == null);
    const f = try v.frame();
    try testing.expect(f.full);
    try expectFresh(v);
    // (And it goes on as before.)
    try v.setText(t, "after");
    _ = try v.frame();
    try expectFresh(v);
}

test "many nodes coming and going in one frame are styled as from scratch" {
    const v = try testView("<style>li{height:4px;margin:1px;background:silver} li:nth-child(odd){background:red} li:nth-last-child(3){height:9px} li:first-child{margin-top:7px} li:last-child{margin-bottom:5px} li + li{border-top:1px solid blue} li.x ~ li{padding-left:3px} ul:empty{height:20px;background:green} p:empty{height:6px;background:teal} p{margin:2px} .box:has(.x){padding:11px} .box:has(li:nth-child(5)){background:yellow} b:only-child{font-size:30px}</style><div class=box id=one><ul id=u1></ul><p id=p1>text</p></div><div class=box id=two><ul id=u2><li>kept</li></ul><p id=p2><b>b</b></p></div>");
    defer v.deinit();
    _ = try v.frame();
    try expectFresh(v);
    const uls = [_]*Node{ v.elementById("u1").?, v.elementById("u2").? };
    // Lists filled a child at a time, the two in turn, with a text changed
    // and a node gone under other parents in between.
    for (0..40) |k| {
        const li = try v.createElement("li");
        if (k % 7 == 3) try v.setAttribute(li, "class", "x");
        try v.appendChild(li, try v.createText("item"));
        const ul = uls[k % 2];
        try v.insertBefore(ul, li, if (k % 3 == 0) ul.first_child else null);
        if (k == 10) try v.setText(v.elementById("p1").?.first_child.?, "");
        if (k == 20) try v.remove(v.elementById("p2").?.first_child.?);
    }
    _ = try v.frame();
    try expectFresh(v);
    // Emptied a child at a time, and filled again in the same frame.
    for (uls) |ul| while (ul.first_child) |c| try v.remove(c);
    for (0..9) |k| {
        const li = try v.createElement("li");
        if (k == 4) try v.setAttribute(li, "class", "x");
        try v.appendChild(uls[0], li);
    }
    try v.setText(v.elementById("p1").?.first_child.?, "again");
    try v.appendChild(v.elementById("p1").?, try v.createElement("b"));
    _ = try v.frame();
    try expectFresh(v);
    // Text changes and an insertion under one parent, text first.
    const p1 = v.elementById("p1").?;
    try v.setText(p1.first_child.?, "");
    try v.appendChild(p1, try v.createElement("b"));
    try v.setText(p1.first_child.?, "once more");
    while (uls[0].first_child) |c| try v.remove(c);
    _ = try v.frame();
    try expectFresh(v);
}

test "one change starting transitions on many elements" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try buf.appendSlice(testing.allocator, "<style>div{height:2px;opacity:1;transition:opacity 1s linear} .o div{opacity:0}</style><section id=s>");
    for (0..40) |_| try buf.appendSlice(testing.allocator, "<div></div>");
    try buf.appendSlice(testing.allocator, "</section>");
    const v = try testView(buf.items);
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try v.setAttribute(v.elementById("s").?, "class", "o");
    _ = try v.frame();
    v.setTime(0.5);
    _ = try v.frame();
    v.setTime(2);
    _ = try v.frame();
    try testing.expect(!v.animating());
}

test "a cancelled touch is forgotten: the next with its id doesn't jump" {
    const v = try testView("<style>body{margin:0} #s{height:200px;overflow:auto} #c{height:5000px}</style><div id=s><div id=c></div></div>");
    defer v.deinit();
    v.setTime(1);
    _ = try v.frame();
    const s = v.elementById("s").?;
    try touchInput(v, .down, 2, 50, 180, 1.0);
    try touchInput(v, .move, 2, 50, 140, 1.01);
    try touchInput(v, .move, 2, 50, 100, 1.02);
    try v.input(.{ .pointer_cancel = 2 });
    _ = try v.frame();
    const before = v.scrollOffset(s)[1];
    v.setTime(3);
    try touchInput(v, .down, 2, 50, 190, 3.0);
    try touchInput(v, .move, 2, 50, 188, 3.01);
    _ = try v.frame();
    try testing.expectEqual(before, v.scrollOffset(s)[1]);
}

test "a tap on what the app removed under the finger does nothing" {
    const v = try testView("<style>body{margin:0} input{display:block;width:200px;height:40px}</style><div id=sheet><input id=f></div>");
    defer v.deinit();
    v.setTime(1);
    _ = try v.frame();
    try touchInput(v, .down, 2, 20, 20, 1.0);
    try v.remove(v.elementById("sheet").?);
    try touchInput(v, .up, 2, 20, 20, 1.05);
    _ = try v.frame();
    try testing.expect(v.focused() == null);
    try testing.expect(v.textInputState() == null);
}

test "a scroll offset comes back within its content when the content shrinks" {
    const v = try testView("<style>body{margin:0} #s{height:200px;overflow:auto} #c{height:5000px}</style><div id=s><div id=c></div></div>");
    defer v.deinit();
    _ = try v.frame();
    const s = v.elementById("s").?;
    try v.scrollTo(s, 0, 4800);
    try v.setAttribute(v.elementById("c").?, "style", "height:300px");
    _ = try v.frame();
    try testing.expectEqual(@as(f32, 100), v.scrollOffset(s)[1]);
}

test "an endless word is laid out in linear time" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try buf.appendSlice(testing.allocator, "<p style='width:100px;overflow-wrap:anywhere'>");
    for (0..20000) |_| try buf.append(testing.allocator, 'a');
    const v = try testView(buf.items);
    defer v.deinit();
    // (Cubic before: minutes, here; now a moment.)
    _ = try v.frame();
}

/// Every element's style (and pseudo-element styles) in a view equals the
/// one of a computation from scratch.
fn expectFreshStyles(v: *View) !void {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    var k = try containers.computeKept(testing.allocator, scratch.allocator(), v.doc, v.sheets, v.ctx(), v.text, v.images);
    defer k.deinit();
    const diff = @import("style/diff.zig");
    const ComputedStyle = @import("style/computed.zig").ComputedStyle;
    const root = v.doc.root();
    var it: ?*Node = root;
    while (it) |n| : (it = n.nextInTree(root)) {
        if (!n.isElement()) continue;
        const a = v.kept.?.styles.get(n);
        const b = k.styles.get(n);
        try testing.expect((a == null) == (b == null));
        if (a) |x| try testing.expect(diff.deepEql(ComputedStyle, x.*, b.?.*));
        const pa = v.kept.?.styles.pseudoOf(n);
        const pb = k.styles.pseudoOf(n);
        inline for (std.meta.fields(cascade.PseudoStyles)) |f| {
            const x = @field(pa, f.name);
            const y = @field(pb, f.name);
            try testing.expect((x == null) == (y == null));
            if (x) |px| try testing.expect(diff.deepEql(ComputedStyle, px.*, y.?.*));
        }
    }
}

const anim_test_page =
    \\<style>
    \\@keyframes a { 0% { opacity: .2; transform: translateX(0) } 30% { opacity: 1; animation-timing-function: steps(3) } 70% { transform: translateX(20px) rotate(10deg) } 100% { opacity: .5 } }
    \\@keyframes b { from { background-color: rgb(0,0,255) } to { background-color: rgb(255,0,0); width: 80px } }
    \\@keyframes c { to { margin-left: 30px } }
    \\@keyframes d { 50% { border-left-width: 1em; color: rgb(0,90,0) } }
    \\body { margin: 0; color: rgb(10,10,10) }
    \\.hot { color: rgb(200,0,0); font-size: 20px }
    \\div { height: 10px; width: 40px }
    \\#x { animation: a 1s ease-in-out infinite alternate, b 0.7s linear -0.2s 3 both }
    \\#y { animation: c 0.5s cubic-bezier(.3,1.5,.6,1) infinite; animation-composition: add; margin-left: 5px; transition: color 0.4s linear }
    \\#z { animation: a 0.8s linear 0.3s 2 forwards, d 0.9s ease infinite; border: 2px solid currentColor }
    \\#z:hover { height: 16px }
    \\#w { transition: width 0.3s ease, opacity 0.3s }
    \\.wide { width: 90px; opacity: .5 }
    \\.alt { background: rgb(0,128,0); height: 14px; animation-duration: 0.6s, 0.9s }
    \\#q { animation: b 1s linear infinite }
    \\#q::before { content: 'q'; animation: a 1s linear infinite }
    \\#i { animation: a 1s linear infinite }
    \\#i span { opacity: inherit; color: inherit }
    \\</style>
    \\<div id=p><div id=x></div><div id=y>t</div><div id=z><div id=zz>u</div></div></div><div id=w></div><div id=q></div><div id=o></div><div id=i><span>s</span></div>
;

test "animation frames styled from the animation cache equal a computation from scratch" {
    const v = try testView(anim_test_page);
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try expectFreshStyles(v);
    const p = v.elementById("p").?;
    const x = v.elementById("x").?;
    const y = v.elementById("y").?;
    const z = v.elementById("z").?;
    const w = v.elementById("w").?;
    const o = v.elementById("o").?;
    var t: f64 = 0;
    var step: usize = 0;
    while (t < 3.2) : (step += 1) {
        t += if (step % 3 == 0) 0.016 else 0.071;
        switch (step) {
            // A parent's inherited values change under the animations.
            5 => try v.setAttribute(p, "class", "hot"),
            // Transitions start and run beside them.
            8 => try v.setAttribute(w, "class", "wide"),
            // An animated element's own cascade changes.
            12 => try v.setAttribute(x, "class", "alt"),
            15 => v.setState(.{ .hover = z }),
            // An animated element moves in the document.
            19 => {
                try v.remove(y);
                try v.appendChild(o, y);
            },
            23 => v.setState(.{}),
            26 => try v.setAttribute(p, "class", ""),
            30 => try v.setAttribute(w, "class", ""),
            33 => try v.removeAttribute(x, "class"),
            37 => {
                try v.remove(y);
                try v.insertBefore(p, y, z);
            },
            else => {},
        }
        v.setTime(t);
        _ = try v.frame();
        try expectFresh(v);
        try expectFreshStyles(v);
    }
    // (The cache was used, and not for everything: #q has a pseudo-element.)
    try testing.expect(v.anim_cache.hits > 50);
    try testing.expect(v.anim_cache.get(v.elementById("q").?) == null);
    try testing.expect(v.anim_cache.get(x) != null);
}

test "the animation cache survives starting over and follows the root" {
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(testing.allocator);
    try html.appendSlice(testing.allocator, "<style>@keyframes a{from{opacity:.1;margin-left:2rem}to{opacity:.9;margin-left:0}} @keyframes r{to{color:rgb(0,0,200)}} html{animation:r 0.3s linear 0.4s 1} .big{font-size:24px} p{margin:0;height:4px;background:currentColor;animation:a 0.5s linear infinite alternate}</style>");
    for (0..40) |_| try html.appendSlice(testing.allocator, "<p></p>");
    const v = try testView(html.items);
    defer v.deinit();
    // (Starts over every few frames.)
    const saved = max_chain;
    max_chain = 3;
    defer max_chain = saved;
    v.setTime(0);
    _ = try v.frame();
    for (1..40) |i| {
        if (i == 13) try v.setAttribute(v.doc.documentElement().?, "class", "big");
        if (i == 27) try v.removeAttribute(v.doc.documentElement().?, "class");
        v.setTime(@as(f64, @floatFromInt(i)) * 0.033);
        _ = try v.frame();
        try expectFresh(v);
        try expectFreshStyles(v);
    }
    try testing.expect(v.stats.full_styles > 3);
    try testing.expect(v.anim_cache.hits > 0);
}

test "animation frames' styles are let go of as later frames replace them" {
    // (Animations that never end, one holding still for half its cycle, and
    // a transition: 10 s of frames.)
    const v = try testView("<style>@keyframes a{from{opacity:.2;transform:translateX(0)}to{opacity:1;transform:translateX(30px)}} @keyframes h{0%,50%{opacity:.3}100%{opacity:1}} p{margin:0;height:6px;background:green;animation:a 0.7s linear infinite alternate} #h{animation:h 0.9s linear infinite} #t{animation:none;transition:translate 2s linear} #t.on{translate:40px 0}</style><p></p><p></p><p id=h></p><p id=t></p>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try v.setAttribute(v.elementById("t").?, "class", "on");
    var longest: usize = 0;
    for (1..600) |i| {
        v.setTime(@as(f64, @floatFromInt(i)) / 60.0);
        _ = try v.frame();
        longest = @max(longest, v.kept_chain.items.len);
        if (i % 7 == 0) {
            try expectFresh(v);
            try expectFreshStyles(v);
        }
    }
    // (Nothing started over, and the chain stayed short.)
    try testing.expectEqual(@as(u32, 1), v.stats.full_styles);
    try testing.expect(v.stats.styles_dropped > 500);
    try testing.expect(longest < 40);
}

test "images that come or change are laid out again without styling anything" {
    const Imgs = struct {
        sizes: [3]?text_mod.ImageSize = .{ null, null, .{ .width = 8, .height = 8 } },

        fn backend(s: *@This()) text_mod.ImageBackend {
            return .{ .ptr = s, .naturalSize = naturalSize };
        }

        fn naturalSize(ptr: *anyopaque, url: []const u8) ?text_mod.ImageSize {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (url.len != 1 or url[0] < 'a' or url[0] > 'c') return null;
            return s.sizes[url[0] - 'a'];
        }
    };
    const S = struct {
        var fixed: text_mod.FixedText = .{};
    };
    var imgs: Imgs = .{};
    // Images in a line, in flex items, with a size of their own, as markers,
    // as a background, as generated content, as an object, in a table.
    const v = try View.initHtml(testing.allocator, "<style>.row{display:flex;gap:4px} .row p{flex:1;margin:0} li{list-style-image:url(b)} .bg{height:20px;background:url(a) no-repeat} q::before{content:url(a)} .fixed{width:20px;height:10px} .half{width:50%}</style>" ++
        "<p>Text <img src=a> more</p><div class=row><p><img id=i1 src=a></p><p>Other <img src=c></p></div><img class=fixed src=a><img class=half src=a>" ++
        "<ul><li>One</li><li>Two</li></ul><div class=bg></div><p><q>quoted</q></p><object data=b type=image/png></object><table><tr><td><img src=a></td><td>x</td></tr></table><p id=last>End</p>", .{ .width = 400, .height = 300, .text = S.fixed.backend(), .images = imgs.backend() });
    defer v.deinit();
    _ = try v.frame();
    try expectFresh(v);
    const steps = [_][3]?text_mod.ImageSize{
        // One comes.
        .{ .{ .width = 40, .height = 30 }, null, .{ .width = 8, .height = 8 } },
        // The markers' and the object's.
        .{ .{ .width = 40, .height = 30 }, .{ .width = 12, .height = 12 }, .{ .width = 8, .height = 8 } },
        // Another size.
        .{ .{ .width = 10, .height = 60 }, .{ .width = 12, .height = 12 }, .{ .width = 8, .height = 8 } },
        // The same sizes (other pixels).
        .{ .{ .width = 10, .height = 60 }, .{ .width = 12, .height = 12 }, .{ .width = 8, .height = 8 } },
        // Gone again.
        .{ null, null, .{ .width = 8, .height = 8 } },
        .{ .{ .width = 25, .height = 25 }, .{ .width = 5, .height = 9 }, .{ .width = 30, .height = 4 } },
    };
    for (steps) |sizes| {
        imgs.sizes = sizes;
        v.imageChanged();
        const f = try v.frame();
        try testing.expect(f.full);
        try expectFresh(v);
    }
    // With other changes in the same frame: a node gone (an image's own),
    // one come, a text, a class.
    imgs.sizes[0] = .{ .width = 64, .height = 16 };
    v.imageChanged();
    try v.remove(v.elementById("i1").?);
    const img = try v.createElement("img");
    try v.setAttribute(img, "src", "a");
    try v.appendChild(v.elementById("last").?, img);
    try v.setText(v.elementById("last").?.first_child.?, "The end, longer");
    _ = try v.frame();
    try expectFresh(v);
    imgs.sizes[0] = .{ .width = 6, .height = 6 };
    v.imageChanged();
    try v.setAttribute(v.elementById("last").?, "class", "half");
    _ = try v.frame();
    try expectFresh(v);
    // (Nothing was computed anew but the first time.)
    try testing.expectEqual(@as(u32, 1), v.stats.full_styles);
    try testing.expectEqual(@as(u32, 1), v.stats.full_layouts);
    // Nothing changed: an empty frame.
    const f = try v.frame();
    try testing.expect(!f.full and f.damage.len == 0);
}

test "images that change where containers are measured start everything over" {
    const Imgs = struct {
        size: ?text_mod.ImageSize = null,

        fn naturalSize(ptr: *anyopaque, url: []const u8) ?text_mod.ImageSize {
            _ = url;
            const s: *@This() = @ptrCast(@alignCast(ptr));
            return s.size;
        }
    };
    const S = struct {
        var fixed: text_mod.FixedText = .{};
    };
    var imgs: Imgs = .{};
    // (The container is as wide as its image: the query follows it.)
    const v = try View.initHtml(testing.allocator, "<style>.c{container-type:inline-size;float:left} @container (min-width: 100px){p{color:red;font-size:30px}}</style><div style='float:left'><img src=a><div class=c style='width:100%'><p>Text</p></div></div>", .{ .width = 400, .height = 300, .text = S.fixed.backend(), .images = .{ .ptr = &imgs, .naturalSize = Imgs.naturalSize } });
    defer v.deinit();
    _ = try v.frame();
    imgs.size = .{ .width = 150, .height = 20 };
    v.imageChanged();
    _ = try v.frame();
    try expectFresh(v);
    try testing.expectEqual(@as(u32, 2), v.stats.full_styles);
}
