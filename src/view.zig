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
//!
//! Most of the View's methods are in view/: frames.zig (frames and what they
//! compute), updates.zig (the incremental update), scrolling.zig,
//! controls.zig (input, form controls, bindings) and top_layer.zig.

const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.view);
const dom = @import("dom.zig");
const Node = dom.Node;
const Document = dom.Document;
const html_parser = @import("html/parser.zig");
const stylesheet = @import("style/stylesheet.zig");
const Stylesheet = stylesheet.Stylesheet;
const cascade = @import("style/cascade.zig");
const bind = @import("bind.zig");
const containers = @import("style/containers.zig");
const selector = @import("css/selector.zig");
const layout = @import("layout/layout.zig");
const paint = @import("paint/display_list.zig");
const text_mod = @import("text.zig");
const ChunkArena = @import("chunk_arena.zig").ChunkArena;
const hit = @import("interact/hit.zig");
pub const Hit = hit.Hit;
const engine = @import("interact/engine.zig");
const editing = @import("interact/editing.zig");
const timeline_mod = @import("style/timeline.zig");
const frames = @import("view/frames.zig");
const scrolling = @import("view/scrolling.zig");
const controls = @import("view/controls.zig");
const top_layer = @import("view/top_layer.zig");
pub const input = @import("interact/input.zig");
pub const event = @import("interact/event.zig");
pub const Input = input.Input;
pub const ReplaceText = input.ReplaceText;
pub const TextInputState = input.TextInputState;
pub const Event = event.Event;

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

/// Debugging: log why updates need a new layout.
// zlinter-disable-next-line no_global_vars - debugging switch the benchmark harness turns on (interbench --why)
pub var debug_why = false;

/// Relayouts (and restyles) chained before the memory they hold on to is
/// released by starting over: when the chains hold more than
/// `chain_growth` times what a complete computation holds (and at least
/// `min_chain_bytes`), or are `max_chain` long. Starting over costs a
/// complete computation; by memory, its cost is spread over updates in
/// proportion to what they did.
// zlinter-disable-next-line no_global_vars - process-wide tuning knob the benchmark harness sets (interbench --chain)
pub var max_chain: usize = 1024;

/// (An app with memory to spare can have fewer of those pauses.)
// zlinter-disable-next-line no_global_vars - process-wide tuning knob the benchmark harness sets (animbench --chain-mb)
pub var min_chain_bytes: usize = 4 << 20;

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
    /// Changes whenever a scroll offset changes (what was mapped to the
    /// canvas may have moved).
    scroll_epoch: u64 = 0,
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

    pub const AttrChange = struct { node: *Node, name: []const u8, old: ?[]const u8 = null };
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
        var owned_ua: ?*Stylesheet = null;
        const ua: *const Stylesheet = opts.ua orelse blk: {
            const sheet = try gpa.create(Stylesheet);
            errdefer gpa.destroy(sheet);
            sheet.* = try Stylesheet.userAgent(gpa);
            owned_ua = sheet;
            break :blk sheet;
        };
        errdefer if (owned_ua) |sheet| {
            sheet.deinit();
            gpa.destroy(sheet);
        };
        v.* = .{
            .gpa = gpa,
            .io = opts.io,
            .doc = doc,
            .text = opts.text,
            .images = opts.images,
            .loader = opts.loader,
            .base_url = opts.base_url,
            .ua = ua,
            .owned_ua = owned_ua,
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
        try frames.loadSheets(v);
        return v;
    }

    pub fn deinit(v: *View) void {
        const gpa = v.gpa;
        // (Styles, layout and list go with the sheets.)
        frames.freeSheets(v);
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
    // house-rules: allow HR012 View API for host applications (the host follows its system settings); none is in this repository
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
        if (v.ix.handle_hide_at) |at| if (t >= at) editing.hideHandle(v) catch |err| log.warn("hiding the caret handle: {t}", .{err});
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
    // house-rules: allow HR012 View API for host applications (the host calls it when it goes to the background); none is in this repository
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
    // house-rules: allow HR012 View API for host applications (the host loads images); none is in this repository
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

    pub fn noteAttr(v: *View, el: *Node, name: []const u8) !void {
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
    // Frames (view/frames.zig)

    pub const frame = frames.frame;
    pub const flush = frames.flush;
    pub const flushLayout = frames.flushLayout;
    pub const displayList = frames.displayList;
    pub const hitTest = frames.hitTest;
    pub const layoutResult = frames.layoutResult;
    pub const styles = frames.styles;
    pub const ctx = frames.ctx;
    pub const chainBytes = frames.chainBytes;

    // ------------------------------------------------------------------
    // Scrolling (view/scrolling.zig)

    pub const contains = scrolling.contains;
    pub const scrollOffset = scrolling.scrollOffset;
    pub const maxScroll = scrolling.maxScroll;
    pub const scrollTo = scrolling.scrollTo;
    pub const shiftScroll = scrolling.shiftScroll;
    pub const setScroll = scrolling.setScroll;
    pub const scrollBy = scrolling.scrollBy;

    // ------------------------------------------------------------------
    // Interaction, form controls and data binding (view/controls.zig)

    pub const input = controls.input;
    pub const events = controls.events;
    pub const clearEvents = controls.clearEvents;
    pub const setListener = controls.setListener;
    pub const focused = controls.focused;
    pub const textInputState = controls.textInputState;
    pub const focusElement = controls.focusElement;
    pub const click = controls.click;
    pub const cursor = controls.cursor;
    pub const rendering = controls.rendering;
    pub const elementById = controls.elementById;
    pub const setChecked = controls.setChecked;
    pub const editCommand = controls.editCommand;
    pub const selectionRect = controls.selectionRect;
    pub const clientRect = controls.clientRect;
    pub const fieldLines = controls.fieldLines;
    pub const controlValue = controls.controlValue;
    pub const setControlValue = controls.setControlValue;
    pub const setValueKeepSelection = controls.setValueKeepSelection;
    pub const optionValue = controls.optionValue;
    pub const selectOptions = controls.selectOptions;
    pub const selectOption = controls.selectOption;
    pub const resetControl = controls.resetControl;
    pub const bindings = controls.bindings;
    pub const setBinding = controls.setBinding;
    pub const noteValueChange = controls.noteValueChange;
    pub const repaint = controls.repaint;

    // ------------------------------------------------------------------
    // The top layer: dialogs and popovers (view/top_layer.zig)

    pub const showModal = top_layer.showModal;
    pub const showDialog = top_layer.showDialog;
    pub const closeDialog = top_layer.closeDialog;
    pub const requestClose = top_layer.requestClose;
    pub const showPopover = top_layer.showPopover;
    pub const hidePopover = top_layer.hidePopover;
    pub const hidePopoverFocus = top_layer.hidePopoverFocus;
    pub const togglePopover = top_layer.togglePopover;
    pub const hideAutoPopoversOutside = top_layer.hideAutoPopoversOutside;
};
