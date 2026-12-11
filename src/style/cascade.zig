//! The cascade: matches rules against elements, orders declarations
//! (origin, importance, layers, specificity, order), substitutes custom
//! properties and computes the final `ComputedStyle` for every element.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ChunkArena = @import("../chunk_arena.zig").ChunkArena;
const dom = @import("../dom.zig");
const Node = dom.Node;
const v = @import("../css/values.zig");
const numeric = @import("../css/numeric.zig");
const Numeric = numeric.Numeric;
const named_colors = @import("../css/named_colors.zig");
const selector = @import("../css/selector.zig");
const parser = @import("../css/parser.zig");
const CV = parser.ComponentValue;
const props = @import("../css/properties.zig");
const Id = props.Id;
const parse_props = @import("../css/parse_props.zig");
const media = @import("../css/media.zig");
const color = @import("../css/color.zig");
const computed = @import("computed.zig");
const compute = @import("compute.zig");
const stylesheet = @import("stylesheet.zig");
const text_mod = @import("../text.zig");
const ComputedStyle = computed.ComputedStyle;
const RareStyle = computed.RareStyle;
const animate = @import("animate.zig");
const NodeMap = @import("node_map.zig").NodeMap;
const anim_cache = @import("anim_cache.zig");
pub const AnimCache = anim_cache.AnimCache;

pub const Origin = stylesheet.Origin;
pub const Stylesheet = stylesheet.Stylesheet;

pub const Context = struct {
    viewport_width: f32,
    viewport_height: f32,
    settings: computed.FontSettings = .{},
    /// Font metrics for ex/ch/cap/lh units (approximated without it).
    text: ?text_mod.TextBackend = null,
    /// Dynamic state (hover, focus, active, target).
    state: selector.State = .{},
    /// The user prefers a dark color scheme.
    prefers_dark: bool = false,
    /// The user prefers less motion (prefers-reduced-motion).
    prefers_reduced_motion: bool = false,
    print: bool = false,
    device_pixel_ratio: f32 = 1,
    /// Base URL of the document (for url()s in style attributes).
    base_url: []const u8 = "",
    /// Time in seconds since the document was loaded (CSS animations).
    time: f64 = 0,
    /// Container sizes (content box) from a previous layout, for container
    /// queries and cq units.
    containers: ?ContainerSizes = null,
    /// When set, subtrees of large documents are styled in parallel on its
    /// thread pool (same results).
    io: ?std.Io = null,
    /// The selector index of `sheets`, when kept between style passes
    /// (built per pass otherwise).
    rule_index: ?*RuleIndex = null,
    /// Restyles with container sizes: the first-pass styles of the same
    /// document (computed without them). Elements that don't depend on
    /// containers whose parent has its first-pass style get theirs.
    first_pass: ?*const Styles = null,
    /// Animations and transitions over time (a live document's timeline;
    /// null: animations at `time`, no transitions).
    effects: ?Effects = null,
    /// Incremental restyles of a live document: the animated elements'
    /// styles before their animations, kept between frames (see
    /// anim_cache.zig). Every incremental restyle of the document must be
    /// given it once one is (they drop the entries they outdate).
    anim_cache: ?*AnimCache = null,
};

/// The timeline of a live document, as the cascade consults it. Called
/// from styling threads at once: read-only during a style pass.
pub const Effects = struct {
    ptr: *const anyopaque,
    /// The local time (seconds) of animation `index` (named `name`) of an
    /// element or one of its pseudo-elements (pseudoKey()); null: the
    /// context's time.
    animationTime: *const fn (ptr: *const anyopaque, node: *Node, pseudo: u8, index: usize, name: []const u8) ?f64,
    /// Whether the element (or a pseudo-element of it) has animations or
    /// transitions of its own (its style isn't shared with others').
    affects: *const fn (ptr: *const anyopaque, node: *Node) bool,
    /// Applies the running transitions of an element or one of its
    /// pseudo-elements to its computed style.
    applyTransitions: *const fn (ptr: *const anyopaque, node: *Node, pseudo: u8, style: *ComputedStyle, arena: Allocator) Allocator.Error!void,
};

/// How Effects name the box of an element whose style is computed: 0 for
/// the element itself, otherwise a pseudo-element.
pub fn pseudoKey(pe: selector.PseudoElement) u8 {
    return @intFromEnum(pe);
}

/// The selector index of a list of style sheets, kept between style passes
/// over them (state changes, container queries), with what selectors
/// depend on.
pub const RuleIndex = struct {
    arena: std.heap.ArenaAllocator,
    sheets: []const *const Stylesheet,
    index: []SheetIndex,
    /// featureDependents() per attribute name, and of the state
    /// pseudo-classes (:hover, :focus ...).
    attr_deps: std.StringHashMapUnmanaged(Dependents) = .empty,
    /// ... per class name, and of the attribute selectors on an attribute.
    class_deps: std.StringHashMapUnmanaged(Dependents) = .empty,
    attr_sel_deps: std.StringHashMapUnmanaged(Dependents) = .empty,
    /// By StateMask: the dependents of those state pseudo-classes.
    state_deps: [32]?Dependents = @splat(null),
    structure_deps: ?Dependents = null,

    pub fn build(gpa: Allocator, sheets: []const *const Stylesheet) !*RuleIndex {
        const ri = try gpa.create(RuleIndex);
        errdefer gpa.destroy(ri);
        ri.* = .{ .arena = .init(gpa), .sheets = sheets, .index = &.{} };
        errdefer ri.arena.deinit();
        ri.index = try buildSheetIndex(ri.arena.allocator(), sheets);
        return ri;
    }

    pub fn deinit(ri: *RuleIndex) void {
        const gpa = ri.arena.child_allocator;
        ri.arena.deinit();
        gpa.destroy(ri);
    }

    fn matches(ri: *const RuleIndex, sheets: []const *const Stylesheet) bool {
        return ri.sheets.ptr == sheets.ptr and ri.sheets.len == sheets.len;
    }

    fn attrDeps(ri: *RuleIndex, attr: []const u8) !Dependents {
        if (ri.attr_deps.get(attr)) |d| return d;
        const a = ri.arena.allocator();
        const d = try featureDependents(a, ri.sheets, .{ .attr = attr });
        try ri.attr_deps.put(a, try a.dupe(u8, attr), d);
        return d;
    }

    /// The dependents of one class name (kept for the names an application
    /// toggles; computed into `tmp` once there are very many).
    fn classDeps(ri: *RuleIndex, name: []const u8, tmp: Allocator) !Dependents {
        if (ri.class_deps.get(name)) |d| return d;
        if (ri.class_deps.count() >= 4096) return featureDependents(tmp, ri.sheets, .{ .class = name });
        const a = ri.arena.allocator();
        const d = try featureDependents(a, ri.sheets, .{ .class = name });
        try ri.class_deps.put(a, try a.dupe(u8, name), d);
        return d;
    }

    fn attrSelDeps(ri: *RuleIndex, attr: []const u8) !Dependents {
        if (ri.attr_sel_deps.get(attr)) |d| return d;
        const a = ri.arena.allocator();
        const d = try featureDependents(a, ri.sheets, .{ .attr_sel = attr });
        try ri.attr_sel_deps.put(a, try a.dupe(u8, attr), d);
        return d;
    }

    fn structureDeps(ri: *RuleIndex) !Dependents {
        if (ri.structure_deps) |d| return d;
        const d = try featureDependents(ri.arena.allocator(), ri.sheets, .structure);
        ri.structure_deps = d;
        return d;
    }

    fn stateDeps(ri: *RuleIndex, mask: StateMask) !Dependents {
        const k: u5 = @bitCast(mask);
        if (ri.state_deps[k]) |d| return d;
        const d = try featureDependents(ri.arena.allocator(), ri.sheets, .{ .state = mask });
        ri.state_deps[k] = d;
        return d;
    }
};

pub const ContainerSizes = struct {
    ptr: *const anyopaque,
    /// Content-box size of `node` if it has been laid out.
    size: *const fn (ptr: *const anyopaque, node: *Node) ?[2]f32,
};

pub const PseudoStyles = struct {
    before: ?*ComputedStyle = null,
    after: ?*ComputedStyle = null,
    marker: ?*ComputedStyle = null,
    placeholder: ?*ComputedStyle = null,
    first_line: ?*ComputedStyle = null,
    first_letter: ?*ComputedStyle = null,
    selection: ?*ComputedStyle = null,
    file_selector_button: ?*ComputedStyle = null,
    details_content: ?*ComputedStyle = null,
    /// Elements in the top layer.
    backdrop: ?*ComputedStyle = null,
};

/// Computed styles for all elements of a document.
pub const Styles = struct {
    arena: ChunkArena,
    /// Arenas of parallel styling workers (their styles live in them).
    worker_arenas: std.ArrayList(ChunkArena) = .empty,
    map: NodeMap(*ComputedStyle) = .empty,
    pseudo: NodeMap(*const PseudoStyles) = .empty,
    root_font_size: f32 = 16,
    /// @keyframes and @font-face rules of all sheets (for animations and fonts).
    keyframes: []const stylesheet.Keyframes = &.{},
    font_faces: []const stylesheet.FontFace = &.{},
    counter_styles: []const stylesheet.CounterStyle = &.{},
    /// Set by computeDocument: the elements whose styles (or pseudo-element
    /// styles) can depend on container sizes: a rule conditional on a
    /// container query matches them, or they use cq* units.
    container_dependent: ?[]const *Node = null,
    /// The style sharing entries (owned by the complete computation's
    /// styles, shared with restyles from them).
    share: ?*ShareCache = null,
    /// By node id: what the node and its descendants do that a measuring
    /// layout's builder skips (SubtreeFlags; shared with restyles, which
    /// only add flags: they may be set needlessly, never missing).
    subtree: []u16 = &.{},
    owns_share: bool = false,
    /// Something's opacity or transform is `inherit`: a change of these
    /// matters below the element too (see Restyler.visit). Only ever set.
    inherits_own: bool = false,

    pub fn deinit(s: *Styles) void {
        if (s.owns_share) if (s.share) |sc| {
            sc.deinit(s.arena.child);
            s.arena.child.destroy(sc);
        };
        for (s.worker_arenas.items) |*a| a.deinit();
        s.worker_arenas.deinit(s.arena.child);
        s.arena.deinit();
    }

    pub fn get(s: *const Styles, node: *Node) ?*ComputedStyle {
        return s.map.get(node);
    }

    pub fn pseudoOf(s: *const Styles, node: *Node) PseudoStyles {
        const p = s.pseudo.get(node) orelse return .{};
        return p.*;
    }
};

const initial_style: ComputedStyle = .{};

const Band = enum(u8) {
    ua_normal = 0,
    hints = 1,
    author_normal = 2,
    animation = 3,
    author_important = 4,
    ua_important = 5,
};

const Matched = struct {
    block: *const props.Block,
    origin: Origin,
    /// Global layer rank (higher wins for normal declarations).
    layer: u32,
    specificity: u32,
    order: u32,
    is_hint: bool = false,
    style_attr: bool = false,
    /// @scope proximity: generations between the scoping root and the
    /// element (closer wins after specificity).
    proximity: u32 = std.math.maxInt(u32),
};

/// A cascade "slot": a matched block in one importance pass.
const Slot = struct {
    m: u32,
    important: bool,
    band: Band,
    layer: u32,
};

const Winner = struct {
    decl: *const props.Declaration,
    slot: u32,
};

const CustomWinner = struct {
    decl: *const props.CustomDeclaration,
};

/// Debugging: wraps the allocator full computations allocate styles with.
pub var debug_wrap: ?*const fn (Allocator) Allocator = null;

pub fn computeDocument(gpa: Allocator, doc: *dom.Document, sheets: []const *const Stylesheet, ctx: Context) !Styles {
    var styles: Styles = .{ .arena = .init(gpa) };
    errdefer styles.deinit();
    const root_el = doc.documentElement() orelse return styles;
    styles.map = try .init(styles.arena.allocator(), doc);
    styles.pseudo = try .init(styles.arena.allocator(), doc);
    styles.subtree = try styles.arena.allocator().alloc(u16, doc.next_id);
    @memset(styles.subtree, 0);
    const saved_state = selector.state;
    selector.state = ctx.state;
    selector.state.quirks = doc.mode == .quirks;
    defer selector.state = saved_state;

    var c: Cascader = .{
        .gpa = gpa,
        .arena = if (debug_wrap) |w| w(styles.arena.allocator()) else styles.arena.allocator(),
        .styles = &styles,
        .sheets = sheets,
        .ctx = ctx,
        .quirks = doc.mode == .quirks,
        .link_color = bodyLinkColor(doc),
        .env = .{
            .width = ctx.viewport_width,
            .height = ctx.viewport_height,
            .resolution = ctx.device_pixel_ratio,
            .dark = ctx.prefers_dark,
            .reduced_motion = ctx.prefers_reduced_motion,
            .print = ctx.print,
            .font_size = ctx.settings.default_size,
        },
    };
    defer c.deinit();
    var interner = try Interner.init(gpa, doc.next_id * 2);
    defer interner.deinit(gpa);
    c.interner = &interner;
    c.cache_full = ctx.anim_cache != null;
    // (Parallel styling: one sharing table for all workers.)
    var share_table: ShareTable = if (ctx.io != null) try ShareTable.init(gpa, doc.next_id) else .{ .slots = &.{} };
    defer if (share_table.slots.len > 0) share_table.deinit(gpa);
    if (share_table.slots.len > 0) c.share_table = &share_table;
    try c.prepare();
    try c.buildIndex();
    const root_style = try c.computeElement(root_el, null);
    styles.root_font_size = root_style.font_size;
    c.root_style = root_style;
    if (ctx.io) |io| if (try c.computeParallel(io, root_el, root_style)) {
        styles.container_dependent = try styles.arena.allocator().dupe(*Node, c.dependent.items);
        try c.keepShares();
        return styles;
    };
    const filter = try gpa.create(AncestorFilter);
    defer gpa.destroy(filter);
    filter.* = .{};
    c.filter = filter;
    try c.computeChildren(root_el, root_style);
    styles.container_dependent = try styles.arena.allocator().dupe(*Node, c.dependent.items);
    try c.keepShares();
    return styles;
}

/// A counting Bloom filter of the tags, ids and classes of the ancestors
/// of the element being styled: a selector whose ancestor compounds need
/// a name no ancestor has can't match (as in browsers' selector filters).
/// Names are hashed lowercased, so it never rejects a match (quirks mode
/// included).
const AncestorFilter = struct {
    counts: [1 << 12]u8 = @splat(0),

    fn bump(f: *AncestorFilter, h: u32, up: bool) void {
        for ([2]u32{ h & 0xFFF, (h >> 12) & 0xFFF }) |i| {
            const x = &f.counts[i];
            // Saturated counters stay set.
            if (x.* == 255) continue;
            if (up) x.* += 1 else x.* -= 1;
        }
    }

    fn has(f: *const AncestorFilter, h: u32) bool {
        return f.counts[h & 0xFFF] != 0 and f.counts[(h >> 12) & 0xFFF] != 0;
    }

    /// Adds (or removes) an element's names.
    fn element(f: *AncestorFilter, n: *Node, up: bool) void {
        const e = n.asElement() orelse return;
        f.bump(nameHash('t', e.local_name), up);
        for (e.attributes.items) |at| {
            if (at.namespace != .none) continue;
            if (std.mem.eql(u8, at.name, "id")) {
                f.bump(nameHash('#', at.value), up);
            } else if (std.mem.eql(u8, at.name, "class")) {
                var it = std.mem.tokenizeAny(u8, at.value, " \t\n\r\x0C");
                while (it.next()) |tok| f.bump(nameHash('.', tok), up);
            }
        }
    }

    /// Adds (or removes) the ancestors of `n`.
    fn ancestors(f: *AncestorFilter, n: *Node, up: bool) void {
        var p = n.parent;
        while (p) |x| : (p = x.parent) f.element(x, up);
    }

    fn mayMatch(f: *const AncestorFilter, hashes: *const [4]u32) bool {
        for (hashes) |h| {
            if (h == 0) return true;
            if (!f.has(h)) return false;
        }
        return true;
    }
};

fn nameHash(kind: u8, name: []const u8) u32 {
    var h: u32 = 2166136261 ^ @as(u32, kind);
    for (name) |ch| {
        h ^= std.ascii.toLower(ch);
        h *%= 16777619;
    }
    return h | 1;
}

/// Up to four names (ids, classes, then types, nearest first) that
/// ancestors must have for `sel` to match: those of the compounds joined to
/// the subject by child and descendant combinators.
fn ancestorHashes(sel: selector.Complex) [4]u32 {
    var out: [4]u32 = @splat(0);
    var n: usize = 0;
    for (sel.combinators, 0..) |comb, i| {
        if (comb != .child and comb != .descendant) break;
        const cp = sel.compounds[i + 1];
        for (cp.ids) |id| if (n < 4) {
            out[n] = nameHash('#', id);
            n += 1;
        };
        for (cp.classes) |cl| if (n < 4) {
            out[n] = nameHash('.', cl);
            n += 1;
        };
        if (cp.tag_name) |t| if (n < 4) {
            out[n] = nameHash('t', t);
            n += 1;
        };
        if (n == 4) break;
    }
    return out;
}

/// A text backend whose calls are serialized (styling workers resolve
/// fonts for font-relative units; backends need not be thread-safe).
const LockedText = struct {
    inner: text_mod.TextBackend,
    busy: std.atomic.Value(bool) = .init(false),

    fn backend(l: *LockedText) text_mod.TextBackend {
        return .{ .ptr = l, .vtable = &vtable };
    }

    const vtable: text_mod.TextBackend.VTable = .{ .resolveFont = resolveFont, .metrics = metrics, .shape = shape, .hasFeature = hasFeature };

    fn acquire(l: *LockedText) void {
        while (l.busy.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn release(l: *LockedText) void {
        l.busy.store(false, .release);
    }

    fn resolveFont(ptr: *anyopaque, q: text_mod.FontQuery) text_mod.FontId {
        const l: *LockedText = @ptrCast(@alignCast(ptr));
        l.acquire();
        defer l.release();
        return l.inner.resolveFont(q);
    }

    fn metrics(ptr: *anyopaque, font: text_mod.FontId, size: f32) text_mod.FontMetrics {
        const l: *LockedText = @ptrCast(@alignCast(ptr));
        l.acquire();
        defer l.release();
        return l.inner.metrics(font, size);
    }

    fn shape(ptr: *anyopaque, font: text_mod.FontId, size: f32, t: []const u21, adv: []f32, fonts: ?[]text_mod.FontId, opts: text_mod.ShapeOptions) void {
        const l: *LockedText = @ptrCast(@alignCast(ptr));
        l.acquire();
        defer l.release();
        l.inner.vtable.shape(l.inner.ptr, font, size, t, adv, fonts, opts);
    }

    fn hasFeature(ptr: *anyopaque, font: text_mod.FontId, tag: [4]u8) bool {
        const l: *LockedText = @ptrCast(@alignCast(ptr));
        l.acquire();
        defer l.release();
        return l.inner.hasFeature(font, tag);
    }
};

/// Elements in the subtree of `n` (`n` included), counting no further
/// than `limit`.
fn countElements(n: *Node, limit: usize) usize {
    var total: usize = 1;
    var ch = n.first_child;
    while (ch) |x| : (ch = x.next_sibling) {
        if (total > limit) break;
        if (x.isElement()) total += countElements(x, limit - total);
    }
    return total;
}

/// ASCII case-insensitive string keys.
const CaseInsensitive = struct {
    pub fn hash(_: CaseInsensitive, key: []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        var buf: [64]u8 = undefined;
        var i: usize = 0;
        while (i < key.len) {
            const n = @min(buf.len, key.len - i);
            for (buf[0..n], key[i .. i + n]) |*d, ch| d.* = std.ascii.toLower(ch);
            h.update(buf[0..n]);
            i += n;
        }
        return h.final();
    }
    pub fn eql(_: CaseInsensitive, a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

/// A selector of a sheet: its rule's index (high half) and its index in
/// the rule's list (low half), so entries sort in cascade order.
const Entry = u64;
const EntryList = std.ArrayList(Entry);
const KeyMap = std.HashMapUnmanaged([]const u8, EntryList, CaseInsensitive, std.hash_map.default_max_load_percentage);

const SheetIndex = struct {
    /// Selectors without pseudo-element, by the id, else class, else type
    /// of their subject compound, or none (universal).
    ids: KeyMap = .empty,
    classes: KeyMap = .empty,
    tags: KeyMap = .empty,
    /// ... else by an attribute the subject needs, or :root.
    attrs: KeyMap = .empty,
    root: EntryList = .empty,
    universal: EntryList = .empty,
    /// Selectors of each pseudo-element.
    pseudo: [@typeInfo(selector.PseudoElement).@"enum".fields.len]EntryList = @splat(.empty),
    /// Per rule, per selector: ancestorHashes().
    ancestors: []const []const [4]u32 = &.{},
};

const ShareSlot = struct { block: *const props.Block, important: bool };

const ShareEntry = struct {
    parent: *const ComputedStyle,
    flags: Flags,
    slots: []const ShareSlot,
    style: *ComputedStyle,
    next: ?u32,
    hash: u64,

    const Flags = struct {
        cell: bool = false,
        in_element: bool = false,
        check_or_radio: bool = false,
        has_cw: bool = false,
        has_ch: bool = false,
        cw: u32 = 0,
        ch: u32 = 0,
        /// Pseudo-element styles: the pseudo-element (+ 1).
        pseudo: u8 = 0,
    };
};

/// The style sharing entries of a complete computation (Styles.share),
/// looked up by restyles from it computing with the same inputs (they add
/// none: their styles may not outlive them).
pub const ShareCache = struct {
    heads: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    entries: std.ArrayList(ShareEntry) = .empty,
    inputs: ShareInputs,

    fn deinit(sc: *ShareCache, gpa: Allocator) void {
        sc.heads.deinit(gpa);
        sc.entries.deinit(gpa);
    }

    fn find(sc: *const ShareCache, hash: u64, parent: *const ComputedStyle, flags: ShareEntry.Flags, slots: []const ShareSlot) ?*ComputedStyle {
        var next = sc.heads.get(hash);
        while (next) |i| {
            const e = &sc.entries.items[i];
            next = e.next;
            if (e.parent != parent or !std.meta.eql(e.flags, flags) or e.slots.len != slots.len) continue;
            const same = for (e.slots, slots) |a, b| {
                if (a.block != b.block or a.important != b.important) break false;
            } else true;
            if (same) return e.style;
        }
        return null;
    }

    fn add(sc: *ShareCache, gpa: Allocator, e: ShareEntry) !void {
        const gop = try sc.heads.getOrPut(gpa, e.hash);
        var x = e;
        x.next = if (gop.found_existing) gop.value_ptr.* else null;
        try sc.entries.append(gpa, x);
        gop.value_ptr.* = @intCast(sc.entries.items.len - 1);
    }
};

/// Styles.subtree: the node's own (low byte) and its descendants' (high
/// byte) size containers, counter changes (increments, sets, quotes),
/// floats, list items whose list-item counter can reach outside (not under
/// a list-item reset) and pseudo-element effects (counters, quotes,
/// floats).
pub const SubtreeFlags = struct {
    pub const container: u16 = 1;
    pub const counters: u16 = 2;
    pub const floats: u16 = 4;
    pub const list_item: u16 = 8;
    pub const pseudo: u16 = 16;
    pub fn below(f: u16) u16 {
        return f << 8;
    }
};

/// The quote depth changes of a content value: whether there are any,
/// the net change and the lowest point (from 0).
fn quoteDelta(c: v.Content) struct { any: bool, net: i32, min: i32 } {
    var r: @TypeOf(quoteDelta(c)) = .{ .any = false, .net = 0, .min = 0 };
    if (c != .list) return r;
    for (c.list.items) |it| switch (it) {
        .open_quote, .no_open_quote => {
            r.any = true;
            r.net += 1;
        },
        .close_quote, .no_close_quote => {
            r.any = true;
            r.net -= 1;
            r.min = @min(r.min, r.net);
        },
        else => {},
    };
    return r;
}

/// Style sharing entries of a parallel computation, shared by its workers
/// (lock-free open addressing; entries are never removed).
const ShareTable = struct {
    slots: []TSlot,
    used: std.atomic.Value(usize) = .init(0),

    const TSlot = struct {
        hash: std.atomic.Value(u64) = .init(0),
        entry: std.atomic.Value(?*const ShareEntry) = .init(null),
    };

    fn init(gpa: Allocator, min_slots: usize) !ShareTable {
        const n = std.math.ceilPowerOfTwo(usize, @max(64, min_slots)) catch return error.OutOfMemory;
        const slots = try gpa.alloc(TSlot, n);
        @memset(slots, .{});
        return .{ .slots = slots };
    }

    fn deinit(t: *ShareTable, gpa: Allocator) void {
        gpa.free(t.slots);
    }

    fn key(h: u64) u64 {
        return if (h == 0) 1 else h;
    }

    fn find(t: *const ShareTable, hash: u64, parent: *const ComputedStyle, flags: ShareEntry.Flags, slots: []const ShareSlot) ?*ComputedStyle {
        const h = key(hash);
        const mask = t.slots.len - 1;
        var i: usize = @intCast(h & mask);
        var probes: usize = 0;
        while (probes < t.slots.len) : (probes += 1) {
            const sl = &t.slots[i];
            const sh = sl.hash.load(.acquire);
            if (sh == 0) return null;
            if (sh == h) {
                var p = sl.entry.load(.acquire);
                while (p == null) : (p = sl.entry.load(.acquire)) std.atomic.spinLoopHint();
                const e = p.?;
                if (e.parent == parent and std.meta.eql(e.flags, flags) and e.slots.len == slots.len) {
                    const same = for (e.slots, slots) |a, b| {
                        if (a.block != b.block or a.important != b.important) break false;
                    } else true;
                    if (same) return e.style;
                }
            }
            i = (i + 1) & mask;
        }
        return null;
    }

    fn add(t: *ShareTable, e: *const ShareEntry) void {
        if (t.used.load(.monotonic) >= t.slots.len / 4 * 3) return;
        const h = key(e.hash);
        const mask = t.slots.len - 1;
        var i: usize = @intCast(h & mask);
        while (true) {
            const sl = &t.slots[i];
            if (sl.hash.load(.acquire) == 0 and sl.hash.cmpxchgStrong(0, h, .acq_rel, .acquire) == null) {
                _ = t.used.fetchAdd(1, .monotonic);
                sl.entry.store(e, .release);
                return;
            }
            i = (i + 1) & mask;
        }
    }
};

/// What resolve() depends on besides an entry's key.
const ShareInputs = struct {
    sheets: [*]const *const Stylesheet,
    n_sheets: usize,
    vw: f32,
    vh: f32,
    dpr: f32,
    dark: bool,
    reduced_motion: bool,
    print: bool,
    time: f64,
    quirks: bool,
    default_size: f32,
    fixed_size: f32,
    family: []const u8,
    root_style: ?*const ComputedStyle,
    root_font_size: f32,
    link_color: ?v.CssColor,
};

const SubstKey = struct { u: *const props.Unparsed, custom: ?*const computed.CustomProps, id: Id };

const IndexKey = struct { kind: enum { id, class, tag, attr, root }, name: []const u8 = "" };

/// The buckets of a selector (an element it matches has one of their
/// keys): its subject's first id, else first class, else type, else an
/// attribute (without namespace prefix) it needs, else :root, else each
/// alternative of an :is()/:where() whose alternatives all have one. False
/// for anything else (universal).
fn indexKeys(sel: selector.Complex, out: *std.ArrayList(IndexKey), a: Allocator) !bool {
    return compoundKeys(sel.compounds[0], out, a);
}

fn compoundKeys(cp: selector.Compound, out: *std.ArrayList(IndexKey), a: Allocator) Allocator.Error!bool {
    if (cp.ids.len > 0) return add(out, a, .{ .kind = .id, .name = cp.ids[0] });
    if (cp.classes.len > 0) return add(out, a, .{ .kind = .class, .name = cp.classes[0] });
    if (cp.tag_name) |t| return add(out, a, .{ .kind = .tag, .name = t });
    for (cp.attrs) |at| if (at.ns == .unspecified) return add(out, a, .{ .kind = .attr, .name = at.name });
    for (cp.pseudos) |pc| if (pc == .root) return add(out, a, .{ .kind = .root });
    for (cp.pseudos) |pc| switch (pc) {
        .is, .where => |list| {
            const mark = out.items.len;
            const all = for (list) |alt| {
                if (!try compoundKeys(alt.compounds[0], out, a)) break false;
            } else true;
            if (all) return true;
            out.shrinkRetainingCapacity(mark);
        },
        else => {},
    };
    return false;
}

fn add(out: *std.ArrayList(IndexKey), a: Allocator, k: IndexKey) !bool {
    try out.append(a, k);
    return true;
}

/// Buckets each sheet's selectors by the key of their subject compound
/// (see SheetIndex). Keys compare ASCII case-insensitively, so the
/// candidates are a superset of the matches in quirks mode too.
/// Builds the selector index of a sheet into it (kept with the sheet).
pub fn indexSheet(sheet: *Stylesheet) !void {
    const one = [_]*const Stylesheet{sheet};
    const ix = try buildSheetIndex(sheet.arena.allocator(), &one);
    sheet.index = &ix[0];
}

fn buildSheetIndex(a: Allocator, sheets: []const *const Stylesheet) ![]SheetIndex {
    const index = try a.alloc(SheetIndex, sheets.len);
    var keys: std.ArrayList(IndexKey) = .empty;
    for (sheets, index) |sh, *ix| {
        if (sh.index) |p| {
            ix.* = @as(*const SheetIndex, @ptrCast(@alignCast(p))).*;
            continue;
        }
        ix.* = .{};
        const anc = try a.alloc([]const [4]u32, sh.rules.len);
        ix.ancestors = anc;
        for (sh.rules, 0..) |*r, i| {
            const hs = try a.alloc([4]u32, r.selectors.len);
            for (r.selectors, hs) |sel, *h| h.* = ancestorHashes(sel);
            anc[i] = hs;
            for (r.selectors, 0..) |sel, k| {
                const en: Entry = (@as(u64, i) << 32) | k;
                const pe = sel.pseudoElement();
                if (pe != .none) {
                    try ix.pseudo[@intFromEnum(pe)].append(a, en);
                    continue;
                }
                keys.clearRetainingCapacity();
                if (!try indexKeys(sel, &keys, a)) {
                    try ix.universal.append(a, en);
                    continue;
                }
                for (keys.items) |key| {
                    const list = switch (key.kind) {
                        .root => &ix.root,
                        else => blk: {
                            const map = switch (key.kind) {
                                .id => &ix.ids,
                                .class => &ix.classes,
                                .tag => &ix.tags,
                                else => &ix.attrs,
                            };
                            const gop = try map.getOrPut(a, key.name);
                            if (!gop.found_existing) gop.value_ptr.* = .empty;
                            break :blk gop.value_ptr;
                        },
                    };
                    // An entry once per bucket.
                    if (list.items.len == 0 or list.items[list.items.len - 1] != en) try list.append(a, en);
                }
            }
        }
    }
    return index;
}

/// Computed styles by value (diff.deepEql), shared by the workers of one
/// computation: elements (styled by any worker) whose styles come out
/// equal get one object. A lock-free open-addressing table.
const diff_mod = @import("diff.zig");

const Interner = struct {
    slots: []ISlot,
    /// Slots taken (no new entries past three quarters).
    used: std.atomic.Value(usize) = .init(0),
    /// The rare parts of the styles (ComputedStyle.rare), interned the
    /// same way: styles differing only in common properties share theirs.
    rares: InternTable(RareStyle) = .{ .slots = &.{} },

    const ISlot = struct {
        hash: std.atomic.Value(u64) = .init(0),
        style: std.atomic.Value(?*ComputedStyle) = .init(null),
    };

    fn init(gpa: Allocator, min_slots: usize) !Interner {
        const n = std.math.ceilPowerOfTwo(usize, @max(64, min_slots)) catch return error.OutOfMemory;
        const slots = try gpa.alloc(ISlot, n);
        @memset(slots, .{});
        errdefer gpa.free(slots);
        // (Rare parts are far fewer than styles: most are a parent's or
        // the initial one, which keepRare() finds without the table. A
        // large table costs more to set up than it saves.)
        return .{ .slots = slots, .rares = try .init(gpa, @min(min_slots / 32, 512)) };
    }

    fn deinit(it: *Interner, gpa: Allocator) void {
        gpa.free(it.slots);
        it.rares.deinit(gpa);
    }

    /// The style equal to `tmp` (a copy in `arena` when there is none yet).
    /// Its rare part must be interned (rares.intern()): it is compared by
    /// pointer.
    fn intern(it: *Interner, arena: Allocator, tmp: *const ComputedStyle) !*ComputedStyle {
        @setEvalBranchQuota(100000);
        var h = diff_mod.shallowHash(ComputedStyle, tmp.*);
        h = (h ^ @intFromPtr(tmp.rare)) *% 0xff51afd7ed558ccd;
        if (h == 0) h = 1;
        const mask = it.slots.len - 1;
        var i: usize = @intCast(h & mask);
        var probes: usize = 0;
        while (probes < it.slots.len) {
            const sl = &it.slots[i];
            const sh = sl.hash.load(.acquire);
            if (sh == 0) {
                if (it.used.load(.monotonic) >= it.slots.len / 4 * 3) break;
                if (sl.hash.cmpxchgStrong(0, h, .acq_rel, .acquire) == null) {
                    _ = it.used.fetchAdd(1, .monotonic);
                    const st = try arena.create(ComputedStyle);
                    st.* = tmp.*;
                    sl.style.store(st, .release);
                    return st;
                }
                // Taken meanwhile: look at it again.
                continue;
            }
            if (sh == h) {
                var p = sl.style.load(.acquire);
                while (p == null) : (p = sl.style.load(.acquire)) std.atomic.spinLoopHint();
                if (diff_mod.deepEql(ComputedStyle, p.?.*, tmp.*)) return p.?;
            }
            i = (i + 1) & mask;
            probes += 1;
        }
        const st = try arena.create(ComputedStyle);
        st.* = tmp.*;
        return st;
    }
};

/// Values of type T by content (diff.deepEql), lock-free (as Interner).
fn InternTable(comptime T: type) type {
    return struct {
        const Self = @This();
        slots: []TSlot,
        used: std.atomic.Value(usize) = .init(0),

        const TSlot = struct {
            hash: std.atomic.Value(u64) = .init(0),
            value: std.atomic.Value(?*const T) = .init(null),
        };

        fn init(gpa: Allocator, min_slots: usize) !Self {
            const n = std.math.ceilPowerOfTwo(usize, @max(64, min_slots)) catch return error.OutOfMemory;
            const slots = try gpa.alloc(TSlot, n);
            @memset(slots, .{});
            return .{ .slots = slots };
        }

        fn deinit(t: *Self, gpa: Allocator) void {
            gpa.free(t.slots);
        }

        /// The value equal to `tmp` (a copy in `arena` when there is none
        /// yet).
        fn intern(t: *Self, arena: Allocator, tmp: *const T) !*const T {
            @setEvalBranchQuota(100000);
            var h = diff_mod.shallowHash(T, tmp.*);
            if (h == 0) h = 1;
            const mask = t.slots.len - 1;
            var i: usize = @intCast(h & mask);
            var probes: usize = 0;
            while (probes < t.slots.len) {
                const sl = &t.slots[i];
                const sh = sl.hash.load(.acquire);
                if (sh == 0) {
                    if (t.used.load(.monotonic) >= t.slots.len / 4 * 3) break;
                    if (sl.hash.cmpxchgStrong(0, h, .acq_rel, .acquire) == null) {
                        _ = t.used.fetchAdd(1, .monotonic);
                        const x = try arena.create(T);
                        x.* = tmp.*;
                        sl.value.store(x, .release);
                        return x;
                    }
                    continue;
                }
                if (sh == h) {
                    var p = sl.value.load(.acquire);
                    while (p == null) : (p = sl.value.load(.acquire)) std.atomic.spinLoopHint();
                    if (diff_mod.deepEql(T, p.?.*, tmp.*)) return p.?;
                }
                i = (i + 1) & mask;
                probes += 1;
            }
            const x = try arena.create(T);
            x.* = tmp.*;
            return x;
        }
    };
}

const Cascader = struct {
    gpa: Allocator,
    arena: Allocator,
    /// Full computations: styles interned by content (see Interner)...
    interner: ?*Interner = null,
    /// ... resolved here first (per worker).
    tmp_buf: ComputedStyle = undefined,
    /// The rare part of the style being resolved (or animated): see
    /// ComputedStyle.ownRare(). Kept by keepRare().
    rare_buf: RareStyle = undefined,
    /// Restyles: an interner started after `lazy_after` styles resolved.
    lazy_interner: ?*Interner = null,
    lazy_interner_slots: usize = 0,
    resolved: usize = 0,
    styles: *Styles,
    sheets: []const *const Stylesheet,
    ctx: Context,
    env: media.Env,
    quirks: bool = false,
    /// From `<body link>`: the color of unvisited links.
    link_color: ?v.CssColor = null,
    matched: std.ArrayList(Matched) = .empty,
    slots: std.ArrayList(Slot) = .empty,
    hint_blocks: std.ArrayList(*const props.Block) = .empty,
    /// Presentational hint blocks by content (elements with the same
    /// hints share one, and can share styles).
    hint_cache: std.AutoHashMapUnmanaged(u64, *const props.Block) = .empty,
    hint_decls: std.ArrayList(props.Declaration) = .empty,
    /// The hint block of the cells of `cell_hint_table` that have no hint
    /// attributes of their own (see presentationalHints).
    cell_hint_table: ?*Node = null,
    cell_hint_block: *const props.Block = undefined,
    media_cache: std.AutoHashMapUnmanaged(*const media.MediaList, bool) = .empty,
    /// Global layer rank for each (sheet, layer index).
    layer_ranks: [][]u32 = &.{},
    max_layer: u32 = 0,
    root_line_height: f32 = 0,
    /// The element whose pseudo-elements are being computed.
    pseudo_origin: ?*Node = null,
    /// The pseudo-element being computed (pseudoKey()).
    pseudo_kind: u8 = 0,
    /// The element whose style, as computed now, is entered in the
    /// context's animation cache (Restyler.visit sets it).
    cache_node: ?*Node = null,
    /// A complete computation with an animation cache: every element
    /// with animations or transitions is entered (by the workers too).
    cache_full: bool = false,
    root_style: ?*const ComputedStyle = null,
    /// Custom properties registered with @property (last one wins).
    registered: []const stylesheet.RegisteredProperty = &.{},
    /// Per sheet: its rules bucketed by the subject compound's id, class or
    /// type, so an element is only matched against candidate rules.
    index: []SheetIndex = &.{},
    index_arena: ?std.heap.ArenaAllocator = null,
    candidates: std.ArrayList(Entry) = .empty,
    /// collect() scratch: the candidate buckets of an element.
    lists: std.ArrayList([]const Entry) = .empty,
    /// Parallel styling workers: the main styles (computed ancestors).
    shared: ?*const Styles = null,
    /// var() substitution results: they depend only on the declaration and
    /// the element's custom properties (shared by pointer between elements
    /// that inherit them), so each pair is substituted and parsed once.
    subst_cache: std.AutoHashMapUnmanaged(SubstKey, Cascaded) = .empty,
    /// Style sharing: elements with the same parent style, the same
    /// matched declaration blocks (in cascade order, with importance) and
    /// the same element-specific inputs of resolve() get the same computed
    /// style object.
    share_heads: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    share_entries: std.ArrayList(ShareEntry) = .empty,
    share_slots: std.ArrayList(ShareSlot) = .empty,
    share_hash: ?u64 = null,
    share_flags: ShareEntry.Flags = .{},
    share_parent: ?*const ComputedStyle = null,
    /// Restyles: the entries of the complete computation (same inputs).
    base_share: ?*const ShareCache = null,
    /// Parallel computations: the entries of all workers (instead of
    /// share_heads/share_entries).
    share_table: ?*ShareTable = null,
    /// Elements whose styles can depend on container sizes (see
    /// Styles.container_dependent).
    dependent: std.ArrayList(*Node) = .empty,
    /// Set while resolving a style that uses cq* units.
    cq_hit: bool = false,
    /// Parsed style attributes by their text: elements with the same
    /// style attribute get the same block (and can share styles).
    style_attrs: std.StringHashMapUnmanaged(*const props.Block) = .empty,
    /// The ancestors of the element being styled (in tree-order styling;
    /// null where elements are styled out of order).
    filter: ?*AncestorFilter = null,

    fn markDependent(c: *Cascader, node: *Node) !void {
        const items = c.dependent.items;
        if (items.len > 0 and items[items.len - 1] == node) return;
        try c.dependent.append(c.gpa, node);
    }

    fn findRegistered(c: *const Cascader, name: []const u8) ?*const stylesheet.RegisteredProperty {
        var i = c.registered.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, c.registered[i].name, name)) return &c.registered[i];
        }
        return null;
    }

    /// The initial value of a registered custom property (null when it
    /// is unregistered or has the guaranteed-invalid initial value).
    fn registeredInitial(c: *const Cascader, name: []const u8) ?[]const CV {
        const r = c.findRegistered(name) orelse return null;
        const init = r.initial orelse return null;
        return parser.trimWs(init);
    }

    fn nonInheriting(c: *const Cascader, name: []const u8) bool {
        const r = c.findRegistered(name) orelse return false;
        return !r.inherits;
    }

    fn deinit(c: *Cascader) void {
        if (c.index_arena) |*a| a.deinit();
        c.candidates.deinit(c.gpa);
        c.lists.deinit(c.gpa);
        c.subst_cache.deinit(c.gpa);
        c.share_heads.deinit(c.gpa);
        c.share_entries.deinit(c.gpa);
        c.share_slots.deinit(c.gpa);
        c.matched.deinit(c.gpa);
        c.dependent.deinit(c.gpa);
        c.style_attrs.deinit(c.gpa);
        c.slots.deinit(c.gpa);
        c.hint_blocks.deinit(c.gpa);
        c.hint_cache.deinit(c.gpa);
        c.hint_decls.deinit(c.gpa);
        c.media_cache.deinit(c.gpa);
    }

    /// Orders cascade layers across all author sheets: layers in order of
    /// first appearance, sub-layers before their parent's own rules
    /// (post-order), unlayered rules last.
    fn prepare(c: *Cascader) !void {
        var names: std.ArrayList([]const u8) = .empty;
        for (c.sheets) |sh| {
            for (sh.layers) |ln| {
                var found = false;
                for (names.items) |n| if (std.mem.eql(u8, n, ln)) {
                    found = true;
                };
                if (!found) try names.append(c.arena, ln);
            }
        }
        // Post-order rank: a layer ranks after all its descendants.
        const ranks = try c.arena.alloc(u32, names.items.len);
        var next: u32 = 0;
        const Rec = struct {
            fn visit(all: []const []const u8, r: []u32, nx: *u32, prefix: []const u8) void {
                for (all, 0..) |n, i| {
                    const parent_end = std.mem.lastIndexOfScalar(u8, n, '.');
                    const parent = if (parent_end) |e| n[0..e] else "";
                    if (!std.mem.eql(u8, parent, prefix)) continue;
                    visit(all, r, nx, n);
                    r[i] = nx.*;
                    nx.* += 1;
                }
            }
        };
        Rec.visit(names.items, ranks, &next, "");
        c.max_layer = next;
        c.layer_ranks = try c.arena.alloc([]u32, c.sheets.len);
        for (c.sheets, 0..) |sh, si| {
            c.layer_ranks[si] = try c.arena.alloc(u32, sh.layers.len);
            for (sh.layers, 0..) |ln, li| {
                for (names.items, 0..) |n, ni| if (std.mem.eql(u8, n, ln)) {
                    c.layer_ranks[si][li] = ranks[ni];
                };
            }
        }
        for (c.sheets) |sh| {
            c.styles.keyframes = sh.keyframes;
        }
        var kf: std.ArrayList(stylesheet.Keyframes) = .empty;
        var ff: std.ArrayList(stylesheet.FontFace) = .empty;
        var cs: std.ArrayList(stylesheet.CounterStyle) = .empty;
        var reg: std.ArrayList(stylesheet.RegisteredProperty) = .empty;
        for (c.sheets) |sh| {
            try reg.appendSlice(c.arena, sh.properties);
            try kf.appendSlice(c.arena, sh.keyframes);
            try ff.appendSlice(c.arena, sh.font_faces);
            try cs.appendSlice(c.arena, sh.counter_styles);
        }
        c.styles.keyframes = kf.items;
        c.styles.font_faces = ff.items;
        c.styles.counter_styles = cs.items;
        c.registered = reg.items;
    }

    /// The computed style of an already styled element (a worker's own or,
    /// for ancestors of its subtrees, the main ones).
    fn styleOf(c: *const Cascader, n: *Node) ?*ComputedStyle {
        if (c.styles.get(n)) |st| return st;
        if (c.shared) |sh| return sh.get(n);
        return null;
    }

    /// Styles the document below the root in parallel: runs of sibling
    /// subtrees are tasks of a shared queue; a worker styling a large
    /// subtree styles its root, queues runs of its children and carries on
    /// with the first. Workers set themselves up on their own threads and
    /// have their own caches and arenas; the results are merged. False if
    /// the document is too small to bother.
    fn computeParallel(c: *Cascader, io: std.Io, root: *Node, root_style: *const ComputedStyle) !bool {
        const threads = std.Thread.getCpuCount() catch 1;
        if (threads < 2) return false;
        const total = countElements(root, std.math.maxInt(usize));
        if (total < 300) return false;
        // A run of `count` sibling elements from `node`, with their
        // subtrees (see Runs).
        const Task = struct { node: *Node, parent: *const ComputedStyle, count: u32 };
        const Queue = struct {
            busy: std.atomic.Value(bool) = .init(false),
            tasks: std.ArrayList(Task) = .empty,
            /// tasks.items.len, read without the lock.
            queued: std.atomic.Value(usize) = .init(0),
            /// Tasks queued or being styled.
            pending: std.atomic.Value(usize) = .init(0),
            failed: std.atomic.Value(bool) = .init(false),
            grain: usize,
            gpa: Allocator,

            fn acquire(q: *@This()) void {
                // (Waiting workers read the flag, not write it: the
                // worker holding the lock keeps its cache line.)
                while (q.busy.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
                    while (q.busy.load(.monotonic)) std.atomic.spinLoopHint();
                }
            }
            fn release(q: *@This()) void {
                q.busy.store(false, .release);
            }
            fn take(q: *@This()) ?Task {
                var spins: usize = 0;
                while (true) {
                    if (q.queued.load(.acquire) > 0) {
                        q.acquire();
                        const t = q.tasks.pop();
                        q.queued.store(q.tasks.items.len, .release);
                        q.release();
                        if (t) |x| return x;
                    } else if (q.pending.load(.acquire) == 0 or q.failed.load(.acquire)) return null;
                    spins += 1;
                    if (spins % 64 == 0) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
                }
            }
            /// A task is done, having queued `children` (and kept one more
            /// for its worker when `kept`).
            fn finish(q: *@This(), children: []const Task, kept: bool) void {
                if (children.len > 0) {
                    q.acquire();
                    defer q.release();
                    q.tasks.appendSlice(q.gpa, children) catch {
                        q.failed.store(true, .release);
                        return;
                    };
                    q.queued.store(q.tasks.items.len, .release);
                    _ = q.pending.fetchAdd(children.len, .release);
                }
                if (!kept) _ = q.pending.fetchSub(1, .acq_rel);
            }
            fn fail(q: *@This()) void {
                q.failed.store(true, .release);
            }
        };
        var queue: Queue = .{ .grain = @max(16, total / (threads * 8)), .gpa = c.gpa };
        defer queue.tasks.deinit(c.gpa);
        // Siblings are handed out in runs of about 16 elements (with their
        // subtrees), not one by one: a long list of small siblings would
        // otherwise be a task per element, and the workers would spend
        // their time on the queue's lock and on each other's cache lines
        // (Stylo hands out work units of up to 16 nodes the same way,
        // style_traversal.rs WORK_UNIT_MAX).
        const Runs = struct {
            const elements = 16;
            /// Appends the children of `parent` as runs of siblings of
            /// about `elements` elements (with their descendants, counted
            /// up to `elements`), last run first (the queue pops the
            /// first).
            fn split(out: *std.ArrayList(Task), gpa: Allocator, parent: *Node, style: *const ComputedStyle) !void {
                var first: ?*Node = null;
                var count: u32 = 0;
                var size: usize = 0;
                var ch = parent.last_child;
                while (ch) |x| : (ch = x.prev_sibling) {
                    if (!x.isElement()) continue;
                    const n = countElements(x, elements);
                    if (count > 0 and size + n > elements) {
                        try out.append(gpa, .{ .node = first.?, .parent = style, .count = count });
                        count = 0;
                        size = 0;
                    }
                    first = x;
                    count += 1;
                    size += n;
                }
                if (count > 0) try out.append(gpa, .{ .node = first.?, .parent = style, .count = count });
            }
        };
        try Runs.split(&queue.tasks, c.gpa, root, root_style);
        queue.queued.raw = queue.tasks.items.len;
        queue.pending.raw = queue.tasks.items.len;
        var locked: LockedText = undefined;
        const text: ?text_mod.TextBackend = if (c.ctx.text) |tb| blk: {
            locked = .{ .inner = tb };
            break :blk locked.backend();
        } else null;
        const n_workers = @min(threads, 32);
        const Worker = struct {
            c: Cascader,
            styles: Styles,
            arena: ChunkArena,
            filter: AncestorFilter,
            children: std.ArrayList(Task),
            err: ?anyerror,
            /// Set up (each worker sets itself up on its own thread).
            ready: bool,
        };
        const workers = try c.gpa.alloc(Worker, n_workers);
        defer c.gpa.free(workers);
        for (workers) |*w| w.ready = false;
        var merged = false;
        defer for (workers) |*w| if (w.ready) {
            w.c.deinit();
            w.children.deinit(c.gpa);
            if (!merged) w.arena.deinit();
        };
        const base_len = c.styles.map.len;
        const base_pseudo_len = c.styles.pseudo.len;
        const Setup = struct {
            main: *const Cascader,
            text: ?text_mod.TextBackend,
            state: selector.State,
            q: *Queue,
        };
        const setup: Setup = .{ .main = c, .text = text, .state = selector.state, .q = &queue };
        const Run = struct {
            fn init(w: *Worker, s: *const Setup) void {
                const m = s.main;
                w.* = .{ .c = m.*, .styles = .{ .arena = undefined }, .arena = .init(m.gpa), .filter = .{}, .children = .empty, .err = null, .ready = true };
                w.styles.root_font_size = m.styles.root_font_size;
                w.styles.keyframes = m.styles.keyframes;
                w.styles.font_faces = m.styles.font_faces;
                w.styles.counter_styles = m.styles.counter_styles;
                // The tables are shared: workers fill disjoint entries.
                w.styles.map = m.styles.map;
                w.styles.pseudo = m.styles.pseudo;
                w.styles.subtree = m.styles.subtree;
                const wc = &w.c;
                wc.arena = w.arena.allocator();
                wc.styles = &w.styles;
                wc.filter = &w.filter;
                wc.shared = m.styles;
                wc.ctx.text = s.text;
                wc.matched = .empty;
                wc.slots = .empty;
                wc.hint_blocks = .empty;
                wc.hint_cache = .empty;
                wc.hint_decls = .empty;
                wc.cell_hint_table = null;
                wc.media_cache = .empty;
                wc.candidates = .empty;
                wc.lists = .empty;
                wc.dependent = .empty;
                wc.style_attrs = .empty;
                wc.subst_cache = .empty;
                wc.share_heads = .empty;
                wc.share_entries = .empty;
                wc.share_slots = .empty;
                wc.index_arena = null;
                wc.pseudo_origin = null;
            }
            fn run(w: *Worker, s: *const Setup) void {
                init(w, s);
                const saved = selector.state;
                selector.state = s.state;
                defer selector.state = saved;
                var next: ?Task = null;
                while (next orelse s.q.take()) |t| {
                    next = step(w, s.q, t) catch |e| {
                        w.err = e;
                        s.q.fail();
                        return;
                    };
                }
            }
            /// Styles a task; returns the task to style next (the first run
            /// of children it splits off: the worker carries on down the
            /// tree, as Stylo's tail-call dispatch does).
            fn step(w: *Worker, q: *Queue, t: Task) !?Task {
                // (The siblings have the same ancestors.)
                w.filter.ancestors(t.node, true);
                defer w.filter.ancestors(t.node, false);
                w.children.clearRetainingCapacity();
                var left = t.count;
                var it: ?*Node = t.node;
                while (it) |x| : (it = x.next_sibling) {
                    if (left == 0) break;
                    if (!x.isElement()) continue;
                    left -= 1;
                    const s_ = try w.c.computeElement(x, t.parent);
                    if (countElements(x, q.grain) > q.grain) {
                        // Large: its children become tasks.
                        try Runs.split(&w.children, q.gpa, x, s_);
                        continue;
                    }
                    try w.c.computeChildren(x, s_);
                }
                const keep = w.children.pop();
                q.finish(w.children.items, keep != null);
                return keep;
            }
        };
        var g: std.Io.Group = .init;
        for (workers[1..]) |*w| g.async(io, Run.run, .{ w, &setup });
        Run.run(&workers[0], &setup);
        g.await(io) catch {};
        for (workers) |*w| if (w.err) |e| return e;
        if (queue.failed.raw) return error.OutOfMemory;
        // Merge: the styles and their arenas move to the main result.
        for (workers) |*w| try c.dependent.appendSlice(c.gpa, w.c.dependent.items);
        {
            var sc: ShareCache = .{ .heads = c.share_heads, .entries = c.share_entries, .inputs = undefined };
            defer {
                c.share_heads = sc.heads;
                c.share_entries = sc.entries;
            }
            for (workers) |*w| for (w.c.share_entries.items) |e| try sc.add(c.gpa, e);
        }
        for (workers) |*w| {
            c.styles.map.len += w.styles.map.len - base_len;
            c.styles.pseudo.len += w.styles.pseudo.len - base_pseudo_len;
        }
        try c.styles.worker_arenas.ensureUnusedCapacity(c.styles.arena.child, workers.len);
        for (workers) |*w| c.styles.worker_arenas.appendAssumeCapacity(w.arena);
        merged = true;
        return true;
    }

    fn computeChildren(c: *Cascader, parent: *Node, parent_style: *const ComputedStyle) Allocator.Error!void {
        if (c.filter) |f| f.element(parent, true);
        defer if (c.filter) |f| f.element(parent, false);
        var child = parent.first_child;
        while (child) |n| : (child = n.next_sibling) {
            if (!n.isElement()) continue;
            const s = try c.computeElement(n, parent_style);
            try c.computeChildren(n, s);
        }
    }

    fn mediaOk(c: *Cascader, list: []const *const media.MediaList) bool {
        for (list) |m| {
            const gop = c.media_cache.getOrPut(c.gpa, m) catch return m.matches(c.env);
            if (!gop.found_existing) gop.value_ptr.* = m.matches(c.env);
            if (!gop.value_ptr.*) return false;
        }
        return true;
    }

    fn containerOk(c: *Cascader, list: []const *const media.ContainerQuery, node: *Node) bool {
        const sizes = c.ctx.containers orelse return false;
        for (list) |q| {
            // The nearest ancestor size container (with a matching name).
            var anc = node.parent;
            var ok = false;
            while (anc) |a| : (anc = a.parent) {
                const st = c.styleOf(a) orelse continue;
                if (st.container_type == .normal) continue;
                if (q.name) |n| {
                    var named = false;
                    for (st.rare.container_name) |cn| if (std.mem.eql(u8, cn, n)) {
                        named = true;
                    };
                    if (!named) continue;
                }
                const sz = sizes.size(sizes.ptr, a) orelse break;
                const h: ?f32 = if (st.container_type == .size) sz[1] else null;
                ok = media.evalContainer(q.condition, sz[0], h, st.font_size);
                break;
            }
            if (!ok) return false;
        }
        return true;
    }

    /// Collects the rules matching `node` (for pseudo-element `pe`).
    fn collect(c: *Cascader, node: *Node, pe: selector.PseudoElement) !void {
        c.matched.clearRetainingCapacity();
        const e = node.asElement().?;
        for (c.sheets, c.index, 0..) |sheet, *ix, si| {
            // The candidate selectors in cascade order (repeats adjacent).
            var cands: []const Entry = undefined;
            if (pe != .none) {
                cands = ix.pseudo[@intFromEnum(pe)].items;
            } else {
                const lists = &c.lists;
                lists.clearRetainingCapacity();
                if (ix.universal.items.len > 0) try lists.append(c.gpa, ix.universal.items);
                if (e.getAttribute("id")) |id| if (ix.ids.get(id)) |l| try lists.append(c.gpa, l.items);
                if (e.getAttribute("class")) |cl| {
                    var it = std.mem.tokenizeAny(u8, cl, " \t\n\r\x0C");
                    while (it.next()) |tok| if (ix.classes.get(tok)) |l| try lists.append(c.gpa, l.items);
                }
                if (ix.tags.get(e.local_name)) |l| try lists.append(c.gpa, l.items);
                if (ix.attrs.count() > 0) for (e.attributes.items) |at| {
                    if (ix.attrs.get(at.name)) |l| try lists.append(c.gpa, l.items);
                };
                if (ix.root.items.len > 0 and node.parent != null and node.parent.?.nodeType() == .document) try lists.append(c.gpa, ix.root.items);
                const ls = lists.items;
                if (ls.len == 0) continue;
                if (ls.len == 1) {
                    cands = ls[0];
                } else if (ls.len > 8) {
                    // Many buckets: concatenate and sort.
                    c.candidates.clearRetainingCapacity();
                    for (ls) |l| try c.candidates.appendSlice(c.gpa, l);
                    std.mem.sort(Entry, c.candidates.items, {}, std.sort.asc(Entry));
                    cands = c.candidates.items;
                } else {
                    c.candidates.clearRetainingCapacity();
                    while (true) {
                        var best: ?usize = null;
                        for (ls, 0..) |l, k| {
                            if (l.len > 0 and (best == null or l[0] < ls[best.?][0])) best = k;
                        }
                        const k = best orelse break;
                        try c.candidates.append(c.gpa, ls[k][0]);
                        ls[k] = ls[k][1..];
                    }
                    cands = c.candidates.items;
                }
            }
            const anc_hashes = ix.ancestors;
            var next: usize = 0;
            while (next < cands.len) {
                // The run of candidate selectors of one rule.
                const ri: usize = @intCast(cands[next] >> 32);
                var end = next + 1;
                while (end < cands.len and (cands[end] >> 32) == ri) end += 1;
                const run = cands[next..end];
                next = end;
                const r = &sheet.rules[ri];
                if (r.quirks_only and !c.quirks) continue;
                if (r.starting_style) continue;
                if (pe != .none and !r.has_pseudo) continue;
                var best: ?u32 = null;
                var proximity: u32 = std.math.maxInt(u32);
                if (r.scope) |sc| {
                    // The nearest scoping root (ancestor-or-self) for which
                    // the element is in scope and the rule matches.
                    var hops: u32 = 0;
                    var anc: ?*Node = node;
                    roots: while (anc) |root_el| : ({
                        anc = if (root_el.parent) |p| (if (p.isElement()) p else null) else null;
                        hops += 1;
                    }) {
                        if (!scopeRootMatches(sc, root_el)) continue;
                        const saved = selector.state.scope_root;
                        selector.state.scope_root = root_el;
                        defer selector.state.scope_root = saved;
                        // Elements matching the limit (below the root) and
                        // their descendants are out of scope.
                        if (sc.limit.len > 0) {
                            var x: ?*Node = node;
                            while (x) |xe| : (x = xe.parent) {
                                if (xe == root_el) break;
                                for (sc.limit) |ls| if (selector.matches(ls, xe)) continue :roots;
                            }
                        }
                        for (run, 0..) |en, x| {
                            if (x > 0 and run[x - 1] == en) continue;
                            const sel = r.selectors[@as(u32, @truncate(en))];
                            if (selector.matches(sel, node)) {
                                const sp = sel.specificity.value();
                                if (best == null or sp > best.?) best = sp;
                            }
                        }
                        if (best != null) {
                            proximity = hops;
                            break;
                        }
                    }
                } else for (run, 0..) |en, x| {
                    if (x > 0 and run[x - 1] == en) continue;
                    const k: u32 = @truncate(en);
                    const sel = r.selectors[k];
                    if (c.filter) |f| if (!f.mayMatch(&anc_hashes[ri][k])) continue;
                    if (selector.matches(sel, node)) {
                        const sp = sel.specificity.value();
                        if (best == null or sp > best.?) best = sp;
                    }
                }
                const sp = best orelse continue;
                if (r.media.len > 0 and !c.mediaOk(r.media)) continue;
                // (A rule parses its declarations when it first matches;
                // one without valid declarations adds nothing.)
                r.block.ensure();
                if (r.block.lazy != null and r.block.isEmpty()) continue;
                if (r.containers.len > 0) {
                    try c.markDependent(node);
                    if (!c.containerOk(r.containers, node)) continue;
                }
                const layer: u32 = if (r.layer) |l| c.layer_ranks[si][l] else c.max_layer;
                try c.matched.append(c.gpa, .{ .block = r.block, .origin = r.origin, .layer = layer, .specificity = sp, .order = r.order + @as(u32, @intCast(si)) * 1_000_000, .proximity = proximity });
            }
        }
    }

    /// The index of the sheets: the context's, or one built for this pass.
    fn buildIndex(c: *Cascader) !void {
        if (c.ctx.rule_index) |ri| if (ri.matches(c.sheets)) {
            c.index = ri.index;
            return;
        };
        c.index_arena = .init(c.gpa);
        c.index = try buildSheetIndex(c.index_arena.?.allocator(), c.sheets);
    }

    /// Whether a matched block declares one of `ids`.
    fn matchedDeclares(c: *const Cascader, ids: []const Id) bool {
        for (c.matched.items) |m| for (m.block.decls) |d| {
            for (ids) |id| if (d.id == id) return true;
        };
        return false;
    }

    fn scopeRootMatches(sc: *const stylesheet.Scope, el: *Node) bool {
        if (sc.root.len == 0) return el.parent != null and el.parent.?.data == .document;
        for (sc.root) |rs| if (selector.matches(rs, el)) return true;
        return false;
    }

    fn bandOf(m: Matched, important: bool) Band {
        if (m.is_hint) return .hints;
        return switch (m.origin) {
            .user_agent => if (important) .ua_important else .ua_normal,
            .author => if (important) .author_important else .author_normal,
        };
    }

    /// Builds the ordered slot list (increasing precedence).
    fn buildSlots(c: *Cascader) !void {
        c.slots.clearRetainingCapacity();
        for (c.matched.items, 0..) |m, i| {
            for ([_]bool{ false, true }) |imp| {
                // An important pass of a block without !important
                // declarations would contribute nothing.
                if (imp and (m.is_hint or !m.block.any_important)) continue;
                var layer = m.layer;
                if (m.style_attr) layer = c.max_layer + 1;
                // Important declarations: earlier layers win; unlayered lose.
                if (imp and m.origin == .author and !m.style_attr) layer = c.max_layer - m.layer;
                try c.slots.append(c.gpa, .{ .m = @intCast(i), .important = imp, .band = bandOf(m, imp), .layer = layer });
            }
        }
        const Sorter = struct {
            matched: []const Matched,
            fn lt(self: @This(), a: Slot, b: Slot) bool {
                if (a.band != b.band) return @intFromEnum(a.band) < @intFromEnum(b.band);
                if (a.layer != b.layer) return a.layer < b.layer;
                const ma = self.matched[a.m];
                const mb = self.matched[b.m];
                if (ma.specificity != mb.specificity) return ma.specificity < mb.specificity;
                if (ma.proximity != mb.proximity) return ma.proximity > mb.proximity;
                return ma.order < mb.order;
            }
        };
        // Stable (as std.mem.sort): equal slots keep their order.
        if (c.slots.items.len <= 32) {
            std.sort.insertion(Slot, c.slots.items, Sorter{ .matched = c.matched.items }, Sorter.lt);
        } else std.mem.sort(Slot, c.slots.items, Sorter{ .matched = c.matched.items }, Sorter.lt);
    }

    fn computeElement(c: *Cascader, node: *Node, parent: ?*const ComputedStyle) !*ComputedStyle {
        try c.collect(node, .none);
        // Presentational hints act as author-level declarations that precede
        // all other author rules.
        c.hint_blocks.clearRetainingCapacity();
        try presentationalHints(c, node);
        for (c.hint_blocks.items) |h| {
            try c.matched.append(c.gpa, .{ .block = h, .origin = .author, .layer = 0, .specificity = 0, .order = 0, .is_hint = true });
        }
        // A style attribute parsed now (not seen before in this computation)
        // has a block of its own: no other style can be shared with this
        // one, and an entry for it would never be found.
        var own_block = false;
        if (node.asElement()) |e| if (e.getAttribute("style")) |st| {
            const gop = try c.style_attrs.getOrPut(c.gpa, st);
            if (!gop.found_existing) {
                gop.value_ptr.* = try Stylesheet.parseStyleAttribute(c.arena, st, c.ctx.base_url);
                own_block = true;
            }
            const blk = gop.value_ptr.*;
            try c.matched.append(c.gpa, .{ .block = blk, .origin = .author, .layer = c.max_layer + 1, .specificity = std.math.maxInt(u32), .order = std.math.maxInt(u32), .style_attr = true });
        };
        try c.buildSlots();

        // (Elements with animations or transitions of their own aren't
        // shared: their styles depend on their timelines.)
        const own_effects = if (c.ctx.effects) |ef| ef.affects(ef.ptr, node) else false;
        // (Only styles with animations or transitions are cached.)
        if (!own_effects) c.cache_node = null else if (c.cache_full and parent != null) c.cache_node = node;
        const shared_style = if (!own_effects and !own_block) (if (try c.sharedStyle(node, parent)) |shared| shared else null) else null;
        const style = shared_style orelse blk: {
            c.cq_hit = false;
            const st = try c.resolveInterned(node, parent);
            // (Not with cq units: the element is noted as depending on
            // containers each time it is computed.)
            if (c.cq_hit and c.cache_node == node) {
                c.ctx.anim_cache.?.drop(node);
                c.cache_node = null;
            }
            // Styles using cq* units are not shared, so each element using
            // them is resolved (and recorded) itself.
            if (c.cq_hit) try c.markDependent(node) else if (!own_effects and !own_block) try c.rememberShared(st);
            break :blk st;
        };
        try c.styles.map.put(c.arena, node, style);

        // Pseudo-elements.
        c.pseudo_origin = node;
        var pseudos: PseudoStyles = .{};
        var any = false;
        const e = node.asElement().?;
        inline for (.{ .before, .after, .marker, .placeholder, .first_line, .first_letter, .selection, .file_selector_button, .details_content, .backdrop }) |pe_tag| {
            const pe: selector.PseudoElement = pe_tag;
            const applies = switch (pe) {
                .marker => style.display.isListItem() or e.tag == .summary,
                .placeholder => e.tag == .input or e.tag == .textarea,
                .file_selector_button => e.tag == .input,
                .details_content => e.tag == .details,
                .backdrop => node.document.topLayerKind(node) != null,
                else => true,
            };
            if (applies) {
                try c.collect(node, pe);
                // ::before/::after only exist with a `content` value (its
                // initial value is `normal` and it doesn't inherit), so
                // matches that never declare it (`*::before { box-sizing:
                // border-box }`) are not resolved.
                const skip = (pe == .before or pe == .after) and !c.matchedDeclares(&.{ .content, .animation_name });
                if (c.matched.items.len > 0 and !skip) {
                    try c.buildSlots();
                    c.cq_hit = false;
                    c.pseudo_kind = pseudoKey(pe);
                    defer c.pseudo_kind = 0;
                    // (Pseudo-elements of elements with animations or
                    // transitions aren't shared either.)
                    const shared_ps = if (!own_effects) try c.sharedPseudo(node, style, pe) else null;
                    const ps = shared_ps orelse blk: {
                        const r = try c.resolveInterned(null, style);
                        if (c.cq_hit) try c.markDependent(node) else if (!own_effects) try c.rememberShared(r);
                        break :blk r;
                    };
                    const keep = switch (pe) {
                        .before, .after => ps.rare.content != .normal and ps.rare.content != .none and ps.display != .none,
                        else => true,
                    };
                    if (keep) {
                        @field(pseudos, @tagName(pe_tag)) = ps;
                        any = true;
                    }
                }
            }
        }
        if (any) {
            const p = try c.arena.create(PseudoStyles);
            p.* = pseudos;
            try c.styles.pseudo.put(c.arena, node, p);
            // (Pseudo-element styles follow the element's: computed in
            // full each frame.)
            if (c.cache_node == node) c.ctx.anim_cache.?.drop(node);
        }
        c.cache_node = null;
        c.noteSubtree(node, style, &pseudos);
        return style;
    }

    /// Enters the flags of `node` into Styles.subtree, and below-flags
    /// into its ancestors (list items only up to a list-item reset).
    fn noteSubtree(c: *const Cascader, node: *Node, style: *const ComputedStyle, ps: *const PseudoStyles) void {
        const F = SubtreeFlags;
        const flags = c.styles.subtree;
        var self: u16 = 0;
        if (style.container_type != .normal) self |= F.container;
        // (Increments by 0 change nothing; one of list-item replaces the
        // list item's own.)
        var increments_list_item = false;
        for (style.rare.counter_increment) |e| {
            if (std.mem.eql(u8, e.name, "list-item")) increments_list_item = true;
            if (e.value != 0) self |= F.counters;
        }
        if (style.rare.counter_set.len > 0) self |= F.counters;
        if (style.float != .none) self |= F.floats;
        if (style.display.isListItem() and !increments_list_item) self |= F.list_item;
        inline for (.{ ps.before, ps.after, ps.marker }) |p| if (p) |x| {
            if (x.rare.counter_reset.len > 0 or x.rare.counter_increment.len > 0 or x.rare.counter_set.len > 0 or x.float != .none) self |= F.pseudo;
        };
        // (Quotes opened and closed in the element's own ::before and
        // ::after leave the depth as it was.)
        {
            const before = quoteDelta(if (ps.before) |x| x.rare.content else .normal);
            const after = quoteDelta(if (ps.after) |x| x.rare.content else .normal);
            const marker = quoteDelta(if (ps.marker) |x| x.rare.content else .normal);
            if (before.any or after.any or marker.any) {
                if (marker.any or before.min < 0 or before.net + after.min < 0 or before.net + after.net != 0) self |= F.pseudo;
            }
        }
        if (ps.first_letter) |fl| if (fl.float != .none) {
            self |= F.pseudo;
        };
        if (self == 0) return;
        if (node.id < flags.len) _ = @atomicRmw(u16, &flags[node.id], .Or, self, .monotonic);
        var up = self;
        var p = node.parent;
        while (p) |x| : (p = x.parent) {
            if (!x.isElement() or x.id >= flags.len) break;
            const old = @atomicRmw(u16, &flags[x.id], .Or, F.below(up), .monotonic);
            // (A list-item reset holds the items below: ol, ul and menu
            // have one of their own, see box.zig applyCounters.)
            if (up & F.list_item != 0) {
                if (x.isHtml(.ol) or x.isHtml(.ul) or x.isHtml(.menu)) up &= ~F.list_item;
                if (c.styleOf(x)) |xs| for (xs.rare.counter_reset) |r| {
                    if (std.mem.eql(u8, r.name, "list-item")) up &= ~F.list_item;
                };
            }
            if (up == 0 or old & F.below(up) == F.below(up)) break;
        }
    }

    // ------------------------------------------------------------------
    // Winners

    /// The winning declaration of `id` among slots up to `limit` (exclusive),
    /// skipping slots rejected by `skip`.
    fn findWinner(c: *Cascader, id: Id, limit: usize, skip: ?struct { origin: Origin, layer: ?u32, important: bool }) ?Winner {
        var k = limit;
        while (k > 0) {
            k -= 1;
            const slot = c.slots.items[k];
            const m = c.matched.items[slot.m];
            if (skip) |sk| {
                const origin: Origin = if (m.is_hint) .author else m.origin;
                if (origin == sk.origin) {
                    // revert: the whole origin; revert-layer: the same layer.
                    if (sk.layer == null) continue;
                    if (slot.layer == sk.layer.? and slot.important == sk.important) continue;
                }
            }
            const decls = m.block.decls;
            var j = decls.len;
            while (j > 0) {
                j -= 1;
                const d = &decls[j];
                if (d.id == id and d.important == slot.important) return .{ .decl = d, .slot = @intCast(k) };
            }
        }
        return null;
    }

    /// Winners for all longhands (one pass over the slots).
    fn winners(c: *Cascader, out: *[props.count]?Winner) void {
        @memset(out, null);
        for (c.slots.items, 0..) |slot, k| {
            const m = c.matched.items[slot.m];
            for (m.block.decls) |*d| {
                if (d.important != slot.important) continue;
                out[@intFromEnum(d.id)] = .{ .decl = d, .slot = @intCast(k) };
            }
        }
    }

    // ------------------------------------------------------------------
    // Custom properties

    fn computeCustoms(c: *Cascader, s: *ComputedStyle, parent: *const ComputedStyle) !void {
        const parent_custom = parent.custom;
        var names: std.ArrayList([]const u8) = .empty;
        var values: std.ArrayList(?[]const CV) = .empty;
        var any = false;
        // Registered non-inheriting properties do not inherit.
        var drop_inherited = false;
        if (parent_custom) |pc| for (pc.names) |n| {
            if (c.nonInheriting(n)) drop_inherited = true;
        };
        for (c.slots.items) |slot| {
            const m = c.matched.items[slot.m];
            for (m.block.customs) |*d| {
                if (d.important != slot.important) continue;
                if (!any) {
                    any = true;
                    if (parent_custom) |pc| for (pc.names, pc.values) |pn, val| {
                        if (c.nonInheriting(pn)) continue;
                        try names.append(c.arena, pn);
                        try values.append(c.arena, val);
                    };
                }
                var idx: ?usize = null;
                for (names.items, 0..) |n, i| if (std.mem.eql(u8, n, d.name)) {
                    idx = i;
                };
                var val: ?[]const CV = d.tokens;
                if (d.wide) |w| switch (w) {
                    .initial => val = null,
                    .inherit, .unset, .revert, .revert_layer => val = if (parent_custom) |pc| pc.get(d.name) else null,
                };
                if (idx) |i| values.items[i] = val else {
                    try names.append(c.arena, d.name);
                    try values.append(c.arena, val);
                }
            }
        }
        if (!any and drop_inherited) {
            any = true;
            if (parent_custom) |pc| for (pc.names, pc.values) |pn, val| {
                if (c.nonInheriting(pn)) continue;
                try names.append(c.arena, pn);
                try values.append(c.arena, val);
            };
        }
        if (!any) {
            s.custom = parent_custom;
            return;
        }
        // Resolve var() references among the custom properties.
        const n = names.items.len;
        const resolved = try c.arena.alloc(?[]const CV, n);
        const stat = try c.arena.alloc(u8, n); // 0 = todo, 1 = in progress, 2 = done
        @memset(stat, 0);
        for (0..n) |i| _ = try c.resolveCustom(i, names.items, values.items, resolved, stat);
        var out_names: std.ArrayList([]const u8) = .empty;
        var out_values: std.ArrayList([]const CV) = .empty;
        for (0..n) |i| if (resolved[i]) |val| {
            try out_names.append(c.arena, names.items[i]);
            try out_values.append(c.arena, val);
        };
        const cp = try c.arena.create(computed.CustomProps);
        cp.* = .{ .names = out_names.items, .values = out_values.items };
        s.custom = cp;
    }

    fn resolveCustom(c: *Cascader, i: usize, names: []const []const u8, values: []const ?[]const CV, resolved: []?[]const CV, stat: []u8) Allocator.Error!?[]const CV {
        if (stat[i] == 2) return resolved[i];
        if (stat[i] == 1) {
            // Cycle: invalid.
            resolved[i] = null;
            return null;
        }
        stat[i] = 1;
        const raw = values[i] orelse {
            stat[i] = 2;
            resolved[i] = null;
            return null;
        };
        const Lookup = struct {
            c: *Cascader,
            names: []const []const u8,
            values: []const ?[]const CV,
            resolved: []?[]const CV,
            stat: []u8,
            fn get(self: *const @This(), name: []const u8) Allocator.Error!?[]const CV {
                for (self.names, 0..) |n, k| if (std.mem.eql(u8, n, name)) {
                    if (try self.c.resolveCustom(k, self.names, self.values, self.resolved, self.stat)) |r| return r;
                    return self.c.registeredInitial(name);
                };
                return self.c.registeredInitial(name);
            }
        };
        const lk: Lookup = .{ .c = c, .names = names, .values = values, .resolved = resolved, .stat = stat };
        var out: std.ArrayList(CV) = .empty;
        const ok = try substitute(c.arena, raw, &lk, Lookup.get, &out);
        if (stat[i] == 2) return resolved[i]; // marked invalid by a cycle
        resolved[i] = if (ok) out.items else null;
        stat[i] = 2;
        return resolved[i];
    }

    // ------------------------------------------------------------------
    // Resolution

    const Cascaded = union(enum) {
        none,
        wide: props.CssWide,
        specified: props.Specified,
    };

    /// The cascaded value of a property for this element, with var()
    /// substitution and revert applied.
    fn cascaded(c: *Cascader, id: Id, w_in: ?Winner, s: *const ComputedStyle) !Cascaded {
        var w = w_in orelse return .none;
        var guard: usize = 0;
        while (guard < 8) : (guard += 1) {
            switch (w.decl.value) {
                .specified => |sp| return .{ .specified = sp },
                .unparsed => |u| return try c.substituteValue(id, u, s),
                .wide => |wide| switch (wide) {
                    .revert, .revert_layer => {
                        const slot = c.slots.items[w.slot];
                        const m = c.matched.items[slot.m];
                        const origin: Origin = if (m.is_hint) .author else m.origin;
                        if (origin == .user_agent and wide == .revert) return .{ .wide = .unset };
                        const next = c.findWinner(id, w.slot, .{ .origin = origin, .layer = if (wide == .revert_layer) slot.layer else null, .important = slot.important }) orelse return .{ .wide = .unset };
                        w = next;
                    },
                    else => return .{ .wide = wide },
                },
            }
        }
        return .{ .wide = .unset };
    }

    fn substituteValue(c: *Cascader, id: Id, u: *const props.Unparsed, s: *const ComputedStyle) !Cascaded {
        const key: SubstKey = .{ .u = u, .custom = s.custom, .id = id };
        if (c.subst_cache.get(key)) |hit| return hit;
        const res = try c.substituteValueUncached(id, u, s);
        try c.subst_cache.put(c.gpa, key, res);
        return res;
    }

    fn substituteValueUncached(c: *Cascader, id: Id, u: *const props.Unparsed, s: *const ComputedStyle) !Cascaded {
        const Lookup = struct {
            c: *const Cascader,
            custom: ?*const computed.CustomProps,
            fn get(self: *const @This(), name: []const u8) Allocator.Error!?[]const CV {
                if (self.custom) |cp| if (cp.get(name)) |val| return val;
                return self.c.registeredInitial(name);
            }
        };
        const lk: Lookup = .{ .c = c, .custom = s.custom };
        var out: std.ArrayList(CV) = .empty;
        if (!try substitute(c.arena, u.tokens, &lk, Lookup.get, &out)) return .{ .wide = .unset };
        const items = parser.trimWs(out.items);
        if (parse_props.cssWide(items)) |w| return .{ .wide = w };
        const pctx: parse_props.Ctx = .{ .arena = c.arena, .base_url = u.base_url };
        if (u.shorthand) |sh| {
            var decls: std.ArrayList(props.Declaration) = .empty;
            if (!try parse_props.parseShorthand(pctx, sh, items, &decls)) return .{ .wide = .unset };
            var found: Cascaded = .{ .wide = .unset };
            for (decls.items) |d| {
                const r: Cascaded = switch (d.value) {
                    .specified => |sp| .{ .specified = sp },
                    .wide => |ww| .{ .wide = ww },
                    .unparsed => .{ .wide = .unset },
                };
                if (d.id == id) {
                    found = r;
                } else {
                    // The other longhands of this shorthand declaration.
                    const gop = try c.subst_cache.getOrPut(c.gpa, .{ .u = u, .custom = s.custom, .id = d.id });
                    if (!gop.found_existing) gop.value_ptr.* = r;
                }
            }
            return found;
        }
        const sp = try parse_props.parseLonghandFull(pctx, id, items) orelse return .{ .wide = .unset };
        return .{ .specified = sp };
    }

    /// Content-box width and height of the nearest ancestor (from `start`
    /// up) size containers, for cq* units.
    fn containerSize(c: *const Cascader, start: ?*Node) [2]?f32 {
        var out: [2]?f32 = .{ null, null };
        const sizes = c.ctx.containers orelse return out;
        var anc = start;
        while (anc) |a| : (anc = a.parent) {
            const st = c.styleOf(a) orelse continue;
            if (st.container_type == .normal) continue;
            const sz = sizes.size(sizes.ptr, a) orelse continue;
            if (out[0] == null) out[0] = sz[0];
            if (out[1] == null and st.container_type == .size) out[1] = sz[1];
            if (out[0] != null and out[1] != null) break;
        }
        return out;
    }

    /// The element-specific inputs of resolve() besides the matched blocks
    /// and the parent style.
    fn shareFlags(c: *const Cascader, node: *Node) ShareEntry.Flags {
        const csz = c.containerSize(node.parent);
        var flags: ShareEntry.Flags = .{
            .cell = node.isHtml(.th) or node.isHtml(.td),
            .in_element = node.parent != null and node.parent.?.isElement(),
            .cw = if (csz[0]) |x| @bitCast(x) else 0,
            .ch = if (csz[1]) |x| @bitCast(x) else 0,
            .has_cw = csz[0] != null,
            .has_ch = csz[1] != null,
        };
        if (node.isHtml(.input)) {
            const t = node.data.element.getAttribute("type") orelse "";
            flags.check_or_radio = std.ascii.eqlIgnoreCase(t, "checkbox") or std.ascii.eqlIgnoreCase(t, "radio");
        }
        return flags;
    }

    /// Builds the sharing key of the current slots in `share_slots`; null
    /// when the element can't share (root or presentational hints: their
    /// blocks are per element).
    fn shareKey(c: *Cascader, node: *Node, parent: ?*const ComputedStyle) !?u64 {
        const p = parent orelse return null;
        return try c.shareKeyFlags(p, c.shareFlags(node));
    }

    fn shareKeyFlags(c: *Cascader, p: *const ComputedStyle, flags: ShareEntry.Flags) !u64 {
        c.share_slots.clearRetainingCapacity();
        for (c.slots.items) |slot| {
            const m = c.matched.items[slot.m];
            // Hint blocks and style attribute blocks are shared by equal
            // contents (hint_cache, style_attrs).
            try c.share_slots.append(c.gpa, .{ .block = m.block, .important = slot.important });
        }
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&p));
        h.update(std.mem.asBytes(&flags));
        for (c.share_slots.items) |sl| {
            h.update(std.mem.asBytes(&sl.block));
            h.update(&.{@intFromBool(sl.important)});
        }
        c.share_flags = flags;
        return h.final();
    }

    /// sharedStyle() for a pseudo-element of `origin` (resolved without
    /// a node: only the matches, the element's style and container sizes
    /// count).
    fn sharedPseudo(c: *Cascader, origin: *Node, parent: *const ComputedStyle, pe: selector.PseudoElement) !?*ComputedStyle {
        const csz = c.containerSize(origin);
        const flags: ShareEntry.Flags = .{
            .in_element = true,
            .pseudo = @as(u8, @intFromEnum(pe)) + 1,
            .cw = if (csz[0]) |x| @bitCast(x) else 0,
            .ch = if (csz[1]) |x| @bitCast(x) else 0,
            .has_cw = csz[0] != null,
            .has_ch = csz[1] != null,
        };
        c.share_hash = try c.shareKeyFlags(parent, flags);
        c.share_parent = parent;
        return c.findShared(parent);
    }

    fn sharedStyle(c: *Cascader, node: *Node, parent: ?*const ComputedStyle) !?*ComputedStyle {
        c.share_hash = try c.shareKey(node, parent);
        c.share_parent = parent;
        return c.findShared(parent);
    }

    fn findShared(c: *Cascader, parent: ?*const ComputedStyle) ?*ComputedStyle {
        const hash = c.share_hash orelse return null;
        if (c.base_share) |bs| if (bs.find(hash, parent.?, c.share_flags, c.share_slots.items)) |st| return st;
        if (c.share_table) |t| return t.find(hash, parent.?, c.share_flags, c.share_slots.items);
        var next = c.share_heads.get(hash);
        while (next) |i| {
            const e = &c.share_entries.items[i];
            next = e.next;
            if (e.parent != parent.? or !std.meta.eql(e.flags, c.share_flags) or e.slots.len != c.share_slots.items.len) continue;
            const same = for (e.slots, c.share_slots.items) |a, b| {
                if (a.block != b.block or a.important != b.important) break false;
            } else true;
            if (same) return e.style;
        }
        return null;
    }

    fn rememberShared(c: *Cascader, style: *ComputedStyle) !void {
        const hash = c.share_hash orelse return;
        const a = c.arena;
        if (c.share_table) |t| {
            const e = try a.create(ShareEntry);
            e.* = .{ .parent = c.share_parent.?, .flags = c.share_flags, .slots = try a.dupe(ShareSlot, c.share_slots.items), .style = style, .next = null, .hash = hash };
            t.add(e);
            return;
        }
        const gop = try c.share_heads.getOrPut(c.gpa, hash);
        try c.share_entries.append(c.gpa, .{
            .parent = c.share_parent.?,
            .flags = c.share_flags,
            .slots = try a.dupe(ShareSlot, c.share_slots.items),
            .style = style,
            .next = if (gop.found_existing) gop.value_ptr.* else null,
            .hash = hash,
        });
        gop.value_ptr.* = @intCast(c.share_entries.items.len - 1);
    }

    fn shareInputs(c: *const Cascader) ShareInputs {
        return .{
            .sheets = c.sheets.ptr,
            .n_sheets = c.sheets.len,
            .vw = c.ctx.viewport_width,
            .vh = c.ctx.viewport_height,
            .dpr = c.ctx.device_pixel_ratio,
            .dark = c.ctx.prefers_dark,
            .reduced_motion = c.ctx.prefers_reduced_motion,
            .print = c.ctx.print,
            .time = c.ctx.time,
            .quirks = c.quirks,
            .default_size = c.ctx.settings.default_size,
            .fixed_size = c.ctx.settings.default_fixed_size,
            .family = c.ctx.settings.standard_family,
            .root_style = c.root_style,
            .root_font_size = c.styles.root_font_size,
            .link_color = c.link_color,
        };
    }

    /// Moves the sharing entries to the result (computeDocument).
    fn keepShares(c: *Cascader) !void {
        const sc = try c.gpa.create(ShareCache);
        sc.* = .{ .heads = c.share_heads, .entries = c.share_entries, .inputs = c.shareInputs() };
        c.share_heads = .empty;
        c.share_entries = .empty;
        if (c.share_table) |t| for (t.slots) |*sl| if (sl.entry.load(.acquire)) |e| try sc.add(c.gpa, e.*);
        c.styles.share = sc;
        c.styles.owns_share = true;
    }

    /// Computes the style of `node` (or of the pseudo-element being
    /// collected, `node` null) into `s`.
    /// resolve() into a new style, or with an interner the one equal to it.
    fn resolveInterned(c: *Cascader, node: ?*Node, parent: ?*const ComputedStyle) !*ComputedStyle {
        c.resolved += 1;
        if (c.interner == null) if (c.lazy_interner) |li| if (c.resolved > 64) {
            li.* = try Interner.init(c.gpa, c.lazy_interner_slots);
            c.interner = li;
        };
        const in = c.interner orelse {
            const st = try c.arena.create(ComputedStyle);
            try c.resolve(st, node, parent);
            st.rare = try c.keepRare(st.rare, parent);
            return st;
        };
        try c.resolve(&c.tmp_buf, node, parent);
        c.tmp_buf.rare = try c.keepRare(c.tmp_buf.rare, parent);
        return in.intern(c.arena, &c.tmp_buf);
    }

    /// A lasting rare part equal to `r` (the parent's, the initial one, an
    /// interned one or a copy): `r` may be rare_buf.
    fn keepRare(c: *Cascader, r: *const RareStyle, parent: ?*const ComputedStyle) !*const RareStyle {
        if (r != &c.rare_buf) return r;
        @setEvalBranchQuota(100000);
        // (Most elements have their parent's rare values, or the initial ones.)
        if (parent) |p| if (diff_mod.deepEql(RareStyle, p.rare.*, r.*)) return p.rare;
        if (diff_mod.deepEql(RareStyle, computed.initial_rare, r.*)) return &computed.initial_rare;
        if (c.interner) |in| return in.rares.intern(c.arena, r);
        const x = try c.arena.create(RareStyle);
        x.* = r.*;
        return x;
    }

    fn resolve(c: *Cascader, s: *ComputedStyle, node: ?*Node, parent_opt: ?*const ComputedStyle) !void {
        var win: [props.count]?Winner = undefined;
        c.winners(&win);
        const parent = parent_opt orelse &initial_style;
        const is_root = parent_opt == null;
        s.* = .{};
        c.rare_buf = .{};
        s.rare = &c.rare_buf;
        try c.computeCustoms(s, parent);

        var cx: compute.Cx = .{
            .arena = c.arena,
            .style = s,
            .parent = parent,
            .is_root = is_root,
            .root_font_size = if (is_root) c.ctx.settings.default_size else c.styles.root_font_size,
            .root_style = if (is_root) null else c.root_style,
            .root_line_height = c.root_line_height,
            .viewport_w = c.ctx.viewport_width,
            .viewport_h = c.ctx.viewport_height,
            .text = c.ctx.text,
            .settings = c.ctx.settings,
            .cq_used = &c.cq_hit,
        };
        // cq* units: the nearest ancestor size container per axis (a
        // pseudo-element's originating element counts).
        const csz = c.containerSize(if (node) |n| n.parent else c.pseudo_origin);
        if (csz[0]) |cw| cx.container_w = cw;
        if (csz[1]) |ch| cx.container_h = ch;

        // Color scheme first (light-dark() and system colors depend on it).
        try c.computeOne(.color_scheme, &cx, &win, parent);
        s.dark = if (s.color_scheme.isNormal()) c.ctx.prefers_dark else (s.color_scheme.dark and (!s.color_scheme.light or c.ctx.prefers_dark));
        // zoom: font-size is computed with the parent's zoom and then scaled
        // by this element's own zoom; other lengths use the effective zoom.
        try c.computeOne(.zoom, &cx, &win, parent);
        s.effective_zoom = parent.effective_zoom * s.zoom;
        cx.zoom = parent.effective_zoom;
        // Fonts: other lengths depend on font-size.
        inline for (.{ .font_family, .font_style, .font_weight, .font_stretch }) |id| try c.computeOne(id, &cx, &win, parent);
        {
            const fdecl: compute.FontSizeDecl = switch (try c.cascaded(.font_size, win[@intFromEnum(Id.font_size)], s)) {
                .none => .none,
                .wide => |w| switch (w) {
                    .initial => .initial,
                    else => .inherit,
                },
                .specified => |sp| .{ .value = sp.font_size },
            };
            compute.computeFontSize(&cx, fdecl);
            s.font_size *= s.zoom;
            cx.zoom = s.effective_zoom;
        }
        inline for (.{ .font_size_adjust, .line_height }) |id| try c.computeOne(id, &cx, &win, parent);
        // Color (currentColor for everything else).
        switch (try c.cascaded(.color, win[@intFromEnum(Id.color)], s)) {
            .none => s.color = if (is_root) color.System.canvastext.color(s.dark) else parent.color,
            .wide => |w| s.color = if (w == .initial or (is_root and w != .inherit)) color.System.canvastext.color(s.dark) else parent.color,
            .specified => |sp| {
                const spec = sp.color;
                s.color = switch (spec) {
                    .current => parent.color,
                    .system => |sys| if (sys == ._internal_quirk_inherit) parent.color else spec.resolve(parent.color, s.dark),
                    else => spec.resolve(parent.color, s.dark),
                };
            },
        }
        // Everything else.
        inline for (@typeInfo(Id).@"enum".fields) |f| {
            const id: Id = @enumFromInt(f.value);
            switch (id) {
                .color_scheme, .zoom, .font_family, .font_style, .font_weight, .font_stretch, .font_size, .font_size_adjust, .line_height, .color => {},
                else => try c.computeOne(id, &cx, &win, parent),
            }
        }

        // --- Fix-ups.
        inline for (.{ "top", "right", "bottom", "left" }) |side| {
            if (!@field(s, "border_" ++ side ++ "_style").isVisible()) @field(s, "border_" ++ side ++ "_width") = 0;
        }
        s.margin_top_quirk = isQuirkyMargin(win[@intFromEnum(Id.margin_top)]);
        s.margin_bottom_quirk = isQuirkyMargin(win[@intFromEnum(Id.margin_bottom)]);
        s.white_space = ComputedStyle.derivedWhiteSpace(s.white_space_collapse, s.text_wrap_mode);
        // content-visibility: auto implies `auto` remembered intrinsic sizes.
        if (s.content_visibility == .auto) {
            inline for (.{ "contain_intrinsic_width", "contain_intrinsic_height" }) |f| {
                switch (s.get(f)) {
                    .length => |l| s.ptr(f).* = .{ .auto_length = l },
                    .none => s.ptr(f).* = .auto_none,
                    else => {},
                }
            }
        }
        // justify-items: the initial `legacy` takes a parent's legacy value.
        if (win[@intFromEnum(Id.justify_items)] == null and parent.justify_items.kw == .legacy and parent.justify_items.legacy != null) s.justify_items = parent.justify_items;
        // overflow: if one axis scrolls, visible becomes auto and clip hidden.
        {
            const scrolls = struct {
                fn f(o: v.Overflow) bool {
                    return o == .hidden or o == .scroll or o == .auto;
                }
            }.f;
            if (scrolls(s.overflow_x) or scrolls(s.overflow_y)) {
                inline for (.{ "overflow_x", "overflow_y" }) |f| {
                    if (@field(s, f) == .visible) @field(s, f) = .auto;
                    if (@field(s, f) == .clip) @field(s, f) = .hidden;
                }
            }
        }
        // text-align with match-parent / -internal-center handling.
        {
            const ta: ?v.TextAlign = switch (try c.cascaded(.text_align, win[@intFromEnum(Id.text_align)], s)) {
                .specified => |sp| sp.text_align,
                .wide => |w| if (w == .initial) .start else null,
                .none => null,
            };
            const is_cell = if (node) |n| n.isHtml(.th) or n.isHtml(.td) else false;
            s.text_align = compute.computeTextAlign(ta, parent, is_cell);
        }
        // Display adjustments (CSS 2.1 9.7 / blockification).
        s.original_display = s.display;
        if (is_root or s.isOutOfFlowPositioned() or s.float != .none) s.display = s.display.blockify();
        if (s.isOutOfFlowPositioned()) s.float = .none;
        // Flex and grid items (including ::before/::after of a flex or grid
        // container) are blockified.
        if (!is_root and parent_opt != null and (parent.display.isFlex() or parent.display.isGrid()) and parent.display != .contents) {
            const in_element = if (node) |n| n.parent != null and n.parent.?.isElement() else true;
            if (in_element) s.display = s.display.blockify();
        }
        // Blink's LayoutTheme::AdjustStyle: native checkboxes and radios
        // have no border.
        if (node) |n| if (s.appearance != .none and n.isHtml(.input)) {
            const t = n.data.element.getAttribute("type") orelse "";
            if (std.ascii.eqlIgnoreCase(t, "checkbox") or std.ascii.eqlIgnoreCase(t, "radio")) {
                s.border_top_width = 0;
                s.border_right_width = 0;
                s.border_bottom_width = 0;
                s.border_left_width = 0;
                s.border_top_style = .none;
                s.border_right_style = .none;
                s.border_bottom_style = .none;
                s.border_left_style = .none;
                s.border_top_color = s.color;
                s.border_right_color = s.color;
                s.border_bottom_color = s.color;
                s.border_left_color = s.color;
            }
        };
        if (is_root) {
            c.root_line_height = switch (s.line_height) {
                .normal => s.font_size * 1.15,
                .number => |x| x * s.font_size,
                .px => |p| p,
            };
        }
        // (The style so far doesn't change with time: kept for the next
        // animation frames, with the keyframes' values.)
        if (node) |n| if (c.cache_node == n) try c.cacheAnimated(n, s, &cx, &win, parent);
        // CSS animations at the context's time.
        var has_anim = false;
        for (s.rare.animation_name) |n| {
            if (n != null) has_anim = true;
        }
        if (has_anim) try c.applyAnimations(node, s, &cx, &win, parent);
        if (c.ctx.effects) |ef| if (node orelse c.pseudo_origin) |n| try ef.applyTransitions(ef.ptr, n, if (node != null) 0 else c.pseudo_kind, s, c.arena);
    }

    // ------------------------------------------------------------------
    // Animations

    const Frame = struct { offset: f64, block: *const props.Block };

    fn findKeyframes(c: *Cascader, name: []const u8) ?*const stylesheet.Keyframes {
        var found: ?*const stylesheet.Keyframes = null;
        for (c.sheets) |sh| for (sh.keyframes) |*k| {
            if (std.mem.eql(u8, k.name, name)) found = k;
        };
        return found;
    }

    fn animatable(comptime id: Id) bool {
        @setEvalBranchQuota(100000);
        const name = @tagName(id);
        if (std.mem.startsWith(u8, name, "animation_") or std.mem.startsWith(u8, name, "transition_")) return false;
        return switch (id) {
            .display, .will_change, .direction, .unicode_bidi, .writing_mode, .content, .color_scheme, .font_size => false,
            else => true,
        };
    }

    fn applyAnimations(c: *Cascader, node: ?*Node, s: *ComputedStyle, cx: *compute.Cx, win: *const [props.count]?Winner, parent: *const ComputedStyle) !void {
        // (The values before the animations: the rare ones too, which are
        // written in place.)
        var base = s.*;
        const base_rare = s.rare.*;
        base.rare = &base_rare;
        for (base.rare.animation_name, 0..) |name_opt, i| {
            const name = name_opt orelse continue;
            const kf = c.findKeyframes(name) orelse continue;
            // (The animation's own time on a live document's timeline.)
            const origin = node orelse c.pseudo_origin;
            const pseudo: u8 = if (node != null) 0 else c.pseudo_kind;
            const t = if (c.ctx.effects) |ef| (if (origin) |o| ef.animationTime(ef.ptr, o, pseudo, i, name) orelse c.ctx.time else c.ctx.time) else c.ctx.time;
            const pr = animate.progress(&base, i, t) orelse continue;
            const easing = base.rare.animation_timing_function[i % base.rare.animation_timing_function.len];
            const composite = base.rare.animation_composition[i % base.rare.animation_composition.len];
            var frames: std.ArrayList(Frame) = .empty;
            for (kf.frames) |fr| for (fr.offsets) |o| try frames.append(c.arena, .{ .offset = o, .block = fr.block });
            std.mem.sort(Frame, frames.items, {}, struct {
                fn lt(_: void, a: Frame, b: Frame) bool {
                    return a.offset < b.offset;
                }
            }.lt);
            var present = std.StaticBitSet(props.count).initEmpty();
            for (frames.items) |fr| for (fr.block.decls) |d| present.set(@intFromEnum(d.id));
            inline for (@typeInfo(Id).@"enum".fields) |f| {
                const id: Id = @enumFromInt(f.value);
                if (comptime animatable(id)) {
                    if (present.isSet(f.value)) try c.animateProperty(id, s, &base, cx, win, parent, frames.items, pr, easing, composite);
                }
            }
        }
        cx.style = s;
    }

    /// Enters `s`, the style of `node` before its animations and
    /// transitions apply, in the animation cache, with the computed values
    /// of its animations' keyframes (what applyAnimations() computes from
    /// them at any time).
    fn cacheAnimated(c: *Cascader, node: *Node, s: *const ComputedStyle, cx: *compute.Cx, win: *const [props.count]?Winner, parent: *const ComputedStyle) !void {
        const ac = c.ctx.anim_cache orelse return;
        // (Complete computations run on several threads: each enters its
        // elements from its own styles' memory.)
        const a = if (c.cache_full) c.arena else ac.arena.allocator();
        const e = try ac.begin(node);
        e.base = s.*;
        // (`s` is being resolved: its rare part is rare_buf.)
        const base_rare = try a.create(RareStyle);
        base_rare.* = s.rare.*;
        e.base.rare = base_rare;
        // (Computing every keyframe's values, not only the current ones,
        // must leave no trace a computation in full wouldn't: such
        // elements aren't cached.)
        const cq_before = c.cq_hit;
        const inherits_before = @atomicLoad(bool, &c.styles.inherits_own, .monotonic);
        c.cq_hit = false;
        defer c.cq_hit = cq_before;
        var anims: std.ArrayList(anim_cache.Anim) = .empty;
        var frames: std.ArrayList(Frame) = .empty;
        defer frames.deinit(c.gpa);
        for (e.base.rare.animation_name, 0..) |name_opt, i| {
            const name = name_opt orelse continue;
            const kf = c.findKeyframes(name) orelse continue;
            frames.clearRetainingCapacity();
            for (kf.frames) |fr| for (fr.offsets) |o| try frames.append(c.gpa, .{ .offset = o, .block = fr.block });
            std.mem.sort(Frame, frames.items, {}, struct {
                fn lt(_: void, x: Frame, y: Frame) bool {
                    return x.offset < y.offset;
                }
            }.lt);
            var present = std.StaticBitSet(props.count).initEmpty();
            for (frames.items) |fr| for (fr.block.decls) |d| present.set(@intFromEnum(d.id));
            var tracks: std.ArrayList(anim_cache.Track) = .empty;
            inline for (@typeInfo(Id).@"enum".fields) |f| {
                const id: Id = @enumFromInt(f.value);
                if (comptime animatable(id)) {
                    if (present.isSet(f.value)) if (try c.cacheTrack(id, a, &e.base, cx, win, parent, frames.items)) |t| try tracks.append(a, t);
                }
            }
            try anims.append(a, .{ .index = @intCast(i), .name = name, .tracks = tracks.items });
        }
        if (c.cq_hit) return;
        if (!inherits_before and @atomicLoad(bool, &c.styles.inherits_own, .monotonic)) {
            @atomicStore(bool, &c.styles.inherits_own, false, .monotonic);
            return;
        }
        e.anims = anims.items;
        e.valid = true;
    }

    /// The keyframes of property `id` in an animation's `frames`, as
    /// animateProperty() lays them out, with their computed values.
    fn cacheTrack(c: *Cascader, comptime id: Id, a: Allocator, base: *const ComputedStyle, cx: *compute.Cx, win: *const [props.count]?Winner, parent: *const ComputedStyle, frames: []const Frame) !?anim_cache.Track {
        const T = computed.Computed(id);
        var offs: [64]f64 = undefined;
        var decls: [64]?*const props.Declaration = undefined;
        var blocks: [64]?*const props.Block = undefined;
        var n: usize = 0;
        for (frames) |fr| {
            for (fr.block.decls) |*d| if (d.id == id and n < 62) {
                if (n == 0 and fr.offset > 0) {
                    offs[0] = 0;
                    decls[0] = null;
                    blocks[0] = null;
                    n = 1;
                }
                offs[n] = fr.offset;
                decls[n] = d;
                blocks[n] = fr.block;
                n += 1;
            };
        }
        if (n == 0) return null;
        if (offs[n - 1] < 1) {
            offs[n] = 1;
            decls[n] = null;
            blocks[n] = null;
            n += 1;
        }
        if (n == 1) {
            offs[1] = offs[0];
            decls[1] = decls[0];
            blocks[1] = blocks[0];
            n = 2;
        }
        const offs_out = try a.dupe(f64, offs[0..n]);
        const easings = try a.alloc(?v.Easing, n - 1);
        const vals = try a.alloc(T, n);
        for (0..n - 1) |k| {
            // The keyframe's own timing function.
            var own: ?v.Easing = null;
            if (blocks[k]) |blk| for (blk.decls) |d| {
                if (d.id == .animation_timing_function and d.value == .specified) {
                    const list = try compute.computeValue(.animation_timing_function, cx, d.value.specified.animation_timing_function);
                    if (list.len > 0) own = list[0];
                }
            };
            easings[k] = own;
        }
        for (0..n) |k| vals[k] = try c.keyframeValue(id, base, cx, win, parent, decls[k]);
        return .{ .id = id, .n = @intCast(n), .offs = offs_out.ptr, .easings = easings.ptr, .vals = @ptrCast(vals.ptr) };
    }

    /// The style of `node` at the context's time from its cache entry: its
    /// base with the animations and transitions applied, as resolve()
    /// would (applyAnimations() and animateProperty() on the entry's
    /// values), entered in the styles. Only for an element itself whose
    /// matching, parent's style and context are what the entry was made
    /// with. A style equal to `old` (the element's previous one) is `old`
    /// itself: an animation that holds still takes no memory.
    fn tickAnimated(c: *Cascader, e: *const anim_cache.Entry, node: *Node, old: *ComputedStyle) !*ComputedStyle {
        c.resolved += 1;
        if (c.ctx.anim_cache) |ac| ac.hits += 1;
        const s = &c.tmp_buf;
        s.* = e.base;
        s.ownRare(&c.rare_buf);
        const base = &e.base;
        for (e.anims) |an| {
            const i: usize = an.index;
            const t = if (c.ctx.effects) |ef| (ef.animationTime(ef.ptr, node, 0, i, an.name) orelse c.ctx.time) else c.ctx.time;
            const pr = animate.progress(base, i, t) orelse continue;
            const default_easing = base.rare.animation_timing_function[i % base.rare.animation_timing_function.len];
            const composite = base.rare.animation_composition[i % base.rare.animation_composition.len];
            for (an.tracks) |tr| {
                const n: usize = tr.n;
                // The interval containing the progress.
                const p = pr.p;
                var k: usize = 0;
                while (k + 2 < n and p >= tr.offs[k + 1]) k += 1;
                const span = tr.offs[k + 1] - tr.offs[k];
                const local = if (span > 0) (p - tr.offs[k]) / span else 1;
                const easing = tr.easings[k] orelse default_easing;
                const eased = easing.apply(local, pr.before);
                switch (tr.id) {
                    inline else => |id| if (comptime animatable(id)) {
                        const name = @tagName(id);
                        const T = computed.FieldType(name);
                        const vals: [*]const T = @ptrCast(@alignCast(tr.vals));
                        var out: T = try animate.interp(T, vals[k], vals[k + 1], eased, c.arena);
                        out = try animate.compose(T, base.get(name), out, composite, c.arena);
                        s.ptr(name).* = out;
                    } else unreachable,
                }
            }
        }
        if (c.ctx.effects) |ef| try ef.applyTransitions(ef.ptr, node, 0, s, c.arena);
        const st = if (styleEql(old, s)) old else blk: {
            const new = try c.arena.create(ComputedStyle);
            new.* = s.*;
            new.rare = if (diff_mod.deepEql(RareStyle, old.rare.*, s.rare.*)) old.rare else if (diff_mod.deepEql(RareStyle, base.rare.*, s.rare.*)) base.rare else try c.keepRare(s.rare, null);
            break :blk new;
        };
        try c.styles.map.put(c.arena, node, st);
        c.noteSubtree(node, st, &.{});
        return st;
    }

    fn animateProperty(c: *Cascader, comptime id: Id, s: *ComputedStyle, base: *const ComputedStyle, cx: *compute.Cx, win: *const [props.count]?Winner, parent: *const ComputedStyle, frames: []const Frame, pr: animate.Progress, default_easing: v.Easing, composite: v.AnimationComposition) !void {
        const name = @tagName(id);
        const T = computed.FieldType(name);
        // Keyframes specifying the property (null: the underlying value).
        var offs: [64]f64 = undefined;
        var decls: [64]?*const props.Declaration = undefined;
        var blocks: [64]?*const props.Block = undefined;
        var n: usize = 0;
        for (frames) |fr| {
            for (fr.block.decls) |*d| if (d.id == id and n < 62) {
                if (n == 0 and fr.offset > 0) {
                    offs[0] = 0;
                    decls[0] = null;
                    blocks[0] = null;
                    n = 1;
                }
                offs[n] = fr.offset;
                decls[n] = d;
                blocks[n] = fr.block;
                n += 1;
            };
        }
        if (n == 0) return;
        if (offs[n - 1] < 1) {
            offs[n] = 1;
            decls[n] = null;
            blocks[n] = null;
            n += 1;
        }
        if (n == 1) {
            offs[1] = offs[0];
            decls[1] = decls[0];
            blocks[1] = blocks[0];
            n = 2;
        }
        // The interval containing the progress.
        const p = pr.p;
        var k: usize = 0;
        while (k + 2 < n and p >= offs[k + 1]) k += 1;
        const span = offs[k + 1] - offs[k];
        const local = if (span > 0) (p - offs[k]) / span else 1;
        // The keyframe's own timing function, else the animation's.
        var easing = default_easing;
        if (blocks[k]) |blk| for (blk.decls) |d| {
            if (d.id == .animation_timing_function and d.value == .specified) {
                const list = try compute.computeValue(.animation_timing_function, cx, d.value.specified.animation_timing_function);
                if (list.len > 0) easing = list[0];
            }
        };
        const eased = easing.apply(local, pr.before);
        const va = try c.keyframeValue(id, base, cx, win, parent, decls[k]);
        const vb = try c.keyframeValue(id, base, cx, win, parent, decls[k + 1]);
        var out: T = try animate.interp(T, va, vb, eased, c.arena);
        out = try animate.compose(T, base.get(name), out, composite, c.arena);
        s.ptr(name).* = out;
    }

    /// The computed value of `id` with a keyframe declaration applied over
    /// the element's own cascade (null: the underlying value).
    fn keyframeValue(c: *Cascader, comptime id: Id, base: *const ComputedStyle, cx: *compute.Cx, win: *const [props.count]?Winner, parent: *const ComputedStyle, decl: ?*const props.Declaration) !computed.Computed(id) {
        const d = decl orelse return base.get(@tagName(id));
        if (d.value == .wide and (d.value.wide == .revert or d.value.wide == .revert_layer)) return base.get(@tagName(id));
        var tmp = base.*;
        // (A rare value goes in a rare part of its own.)
        var tmp_rare: RareStyle = undefined;
        if (comptime computed.isRare(@tagName(id))) tmp.ownRare(&tmp_rare);
        const saved = cx.style;
        cx.style = &tmp;
        defer cx.style = saved;
        var w2 = win.*;
        w2[@intFromEnum(id)] = .{ .decl = d, .slot = 0 };
        if (id == .color) {
            return switch (try c.cascaded(.color, w2[@intFromEnum(Id.color)], &tmp)) {
                .specified => |sp| switch (sp.color) {
                    .current => parent.color,
                    else => sp.color.resolve(parent.color, tmp.dark),
                },
                .wide => |w| if (w == .initial) color.System.canvastext.color(tmp.dark) else parent.color,
                .none => base.color,
            };
        }
        try c.computeOne(id, cx, &w2, parent);
        return tmp.get(@tagName(id));
    }

    fn computeOne(c: *Cascader, comptime id: Id, cx: *compute.Cx, win: *const [props.count]?Winner, parent: *const ComputedStyle) !void {
        const name = @tagName(id);
        const s = cx.style;
        const inherited = props.isInherited(id);
        // Fast paths: not declared, or declared with a specified value (what
        // cascaded() returns for them).
        const wd = win[@intFromEnum(id)] orelse {
            s.ptr(name).* = if (inherited) parent.get(name) else initialOf(id, s);
            return;
        };
        switch (wd.decl.value) {
            .specified => |*sp| {
                s.ptr(name).* = try compute.computeValue(id, cx, props.specValue(id, sp));
                return;
            },
            else => {},
        }
        const val = try c.cascaded(id, wd, s);
        switch (val) {
            .specified => |*sp| s.ptr(name).* = try compute.computeValue(id, cx, props.specValue(id, sp)),
            .none => s.ptr(name).* = if (inherited) parent.get(name) else initialOf(id, s),
            .wide => |w| switch (w) {
                .inherit => {
                    s.ptr(name).* = parent.get(name);
                    if (comptime diff_mod.affectsOnlyOwn(name)) @atomicStore(bool, &c.styles.inherits_own, true, .monotonic);
                },
                .initial => s.ptr(name).* = initialOf(id, s),
                .unset, .revert, .revert_layer => s.ptr(name).* = if (inherited) parent.get(name) else initialOf(id, s),
            },
        }
    }
};

fn initialOf(comptime id: Id, s: *const ComputedStyle) computed.Computed(id) {
    return switch (id) {
        // medium (zeroed later when the style is none).
        .border_top_width, .border_right_width, .border_bottom_width, .border_left_width, .outline_width, .column_rule_width => compute.snapWidth(3 * s.effective_zoom),
        // currentcolor
        .border_top_color, .border_right_color, .border_bottom_color, .border_left_color, .outline_color, .text_decoration_color, .column_rule_color => s.color,
        else => initial_style.get(@tagName(id)),
    };
}

fn isQuirkyMargin(w: ?Winner) bool {
    const win = w orelse return false;
    return switch (win.decl.value) {
        .specified => |sp| switch (sp) {
            inline .margin_top, .margin_bottom => |size| size == .lp and size.lp == .dim and size.lp.dim.unit == .qem,
            else => false,
        },
        else => false,
    };
}

/// Substitutes var() and env() in `items`. Returns false if a reference is
/// invalid without a fallback.
fn substitute(a: Allocator, items: []const CV, lookup: anytype, comptime get: anytype, out: *std.ArrayList(CV)) Allocator.Error!bool {
    for (items) |cv| switch (cv) {
        .function => |f| {
            if (std.ascii.eqlIgnoreCase(f.name, "var")) {
                // var(--name [, fallback])
                var k: usize = 0;
                while (k < f.args.len and f.args[k].isWs()) k += 1;
                if (k >= f.args.len or !(f.args[k] == .token and f.args[k].token == .ident)) return false;
                const name = f.args[k].token.ident;
                if (!std.mem.startsWith(u8, name, "--")) return false;
                k += 1;
                while (k < f.args.len and f.args[k].isWs()) k += 1;
                var fallback: ?[]const CV = null;
                if (k < f.args.len) {
                    if (!(f.args[k] == .token and f.args[k].token == .comma)) return false;
                    fallback = f.args[k + 1 ..];
                }
                if (try get(lookup, name)) |val| {
                    try out.appendSlice(a, val);
                } else if (fallback) |fb| {
                    if (!try substitute(a, parser.trimWs(fb), lookup, get, out)) return false;
                } else return false;
                continue;
            }
            if (std.ascii.eqlIgnoreCase(f.name, "env")) {
                var s = numeric.Stream.init(f.args);
                const name = s.ident() orelse return false;
                const known = [_][]const u8{ "safe-area-inset-top", "safe-area-inset-right", "safe-area-inset-bottom", "safe-area-inset-left", "titlebar-area-x", "titlebar-area-y", "keyboard-inset-top", "keyboard-inset-left", "keyboard-inset-bottom", "keyboard-inset-right", "keyboard-inset-width", "keyboard-inset-height" };
                var is_known = false;
                for (known) |kn| if (std.ascii.eqlIgnoreCase(kn, name)) {
                    is_known = true;
                };
                if (is_known and std.mem.startsWith(u8, name, "safe-area") or (is_known and std.mem.startsWith(u8, name, "keyboard"))) {
                    try out.append(a, .{ .token = .{ .dimension = .{ .num = .{ .value = 0, .int = true }, .unit = "px" } } });
                    continue;
                }
                if (s.eatComma()) {
                    if (!try substitute(a, parser.trimWs(s.items[s.i..]), lookup, get, out)) return false;
                    continue;
                }
                return false;
            }
            var args: std.ArrayList(CV) = .empty;
            if (!try substitute(a, f.args, lookup, get, &args)) return false;
            try out.append(a, .{ .function = .{ .name = f.name, .args = args.items } });
        },
        .block => |b| {
            var items2: std.ArrayList(CV) = .empty;
            if (!try substitute(a, b.items, lookup, get, &items2)) return false;
            try out.append(a, .{ .block = .{ .kind = b.kind, .items = items2.items } });
        },
        .token => try out.append(a, cv),
    };
    return true;
}

// ----------------------------------------------------------------------
// Document stylesheets

/// Parses the author stylesheets of a document: `<style>` elements and
/// `<link rel=stylesheet>` (fetched with `loader`), in document order.
pub fn documentStylesheets(gpa: Allocator, doc: *dom.Document, loader: ?stylesheet.Loader, base_url: []const u8) ![]Stylesheet {
    var list: std.ArrayList(Stylesheet) = .empty;
    errdefer {
        for (list.items) |*s| s.deinit();
        list.deinit(gpa);
    }
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const root = doc.root();
    // The document knows the <style> and <link> elements made in it: with
    // at most one of them in the tree, the tree isn't walked.
    var in_tree: ?*Node = null;
    var walk = false;
    for (doc.sheet_elements.items) |n| {
        if (!root.isInclusiveAncestorOf(n)) continue;
        if (in_tree != null) {
            walk = true;
            break;
        }
        in_tree = n;
    }
    if (!walk) {
        if (in_tree) |n| try addDocumentSheet(gpa, &list, scratch.allocator(), n, loader, base_url);
        return list.toOwnedSlice(gpa);
    }
    var it: ?*Node = root.first_child;
    while (it) |n| : (it = n.nextInTree(root)) try addDocumentSheet(gpa, &list, scratch.allocator(), n, loader, base_url);
    return list.toOwnedSlice(gpa);
}

/// The sheet of `n` when it is a `<style>` or `<link rel=stylesheet>`.
fn addDocumentSheet(gpa: Allocator, list: *std.ArrayList(Stylesheet), scratch: Allocator, n: *Node, loader: ?stylesheet.Loader, base_url: []const u8) !void {
    const e = n.asElement() orelse return;
    if (e.namespace != .html) return;
    if (e.tag == .style) {
        if (e.getAttribute("media")) |m| if (!mediaAttrMatches(scratch, m)) return;
        // (One text child, as the parser makes it: its text as it is.)
        const text = if (n.first_child != null and n.first_child == n.last_child and n.first_child.?.data == .text)
            n.first_child.?.data.text.items
        else
            try n.textContent(scratch);
        try list.append(gpa, try Stylesheet.parse(gpa, text, .{ .base_url = base_url, .loader = loader, .media_text = e.getAttribute("media") }));
    } else if (e.tag == .link) {
        const rel = e.getAttribute("rel") orelse return;
        if (!hasToken(rel, "stylesheet") or hasToken(rel, "alternate")) return;
        if (e.hasAttribute("disabled")) return;
        const href = e.getAttribute("href") orelse return;
        const l = loader orelse return;
        const url = try @import("../css/url.zig").resolve(scratch, base_url, href);
        const text = l.load(l.ptr, url) orelse return;
        try list.append(gpa, try Stylesheet.parse(gpa, text, .{ .base_url = url, .loader = loader, .media_text = e.getAttribute("media") }));
    }
}

fn mediaAttrMatches(a: Allocator, m: []const u8) bool {
    _ = a;
    _ = m;
    return true;
}

fn hasToken(list: []const u8, tok: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, list, " \t\n\r\x0C");
    while (it.next()) |t| if (std.ascii.eqlIgnoreCase(t, tok)) return true;
    return false;
}

// ----------------------------------------------------------------------
// Presentational hints (HTML attributes that map to CSS)

const HintBuilder = struct {
    a: Allocator,
    decls: std.ArrayList(props.Declaration) = .empty,

    fn put(h: *HintBuilder, comptime id: Id, x: props.Spec(id)) !void {
        try h.decls.append(h.a, .{ .id = id, .value = .{ .specified = @unionInit(props.Specified, @tagName(id), x) } });
    }

    fn wide(h: *HintBuilder, id: Id, w: props.CssWide) !void {
        try h.decls.append(h.a, .{ .id = id, .value = .{ .wide = w } });
    }

    fn margins(h: *HintBuilder, top: ?v.Size, right: ?v.Size, bottom: ?v.Size, left: ?v.Size) !void {
        if (top) |x| try h.put(.margin_top, x);
        if (right) |x| try h.put(.margin_right, x);
        if (bottom) |x| try h.put(.margin_bottom, x);
        if (left) |x| try h.put(.margin_left, x);
    }

    fn borderStyle(h: *HintBuilder, st: v.BorderStyle) !void {
        try h.put(.border_top_style, st);
        try h.put(.border_right_style, st);
        try h.put(.border_bottom_style, st);
        try h.put(.border_left_style, st);
    }

    fn borderWidth(h: *HintBuilder, w: f64) !void {
        const n = Numeric.px(w);
        try h.put(.border_top_width, n);
        try h.put(.border_right_width, n);
        try h.put(.border_bottom_width, n);
        try h.put(.border_left_width, n);
    }

    fn borderColor(h: *HintBuilder, col: color.Spec) !void {
        try h.put(.border_top_color, col);
        try h.put(.border_right_color, col);
        try h.put(.border_bottom_color, col);
        try h.put(.border_left_color, col);
    }

    fn padding(h: *HintBuilder, p: v.Size) !void {
        try h.put(.padding_top, p);
        try h.put(.padding_right, p);
        try h.put(.padding_bottom, p);
        try h.put(.padding_left, p);
    }
};

fn pxSize(x: f64) v.Size {
    return .{ .lp = Numeric.px(x) };
}

fn parseDimension(s_in: []const u8) ?v.Size {
    const s = std.mem.trim(u8, s_in, " \t\n\r\x0C");
    var i: usize = 0;
    while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '.')) i += 1;
    if (i == 0) return null;
    const num = std.fmt.parseFloat(f64, s[0..i]) catch return null;
    if (i < s.len and s[i] == '%') return .{ .lp = .{ .dim = .{ .value = num, .unit = .percent } } };
    return pxSize(num);
}

/// width/height attributes map to aspect-ratio: auto w / h.
fn aspectRatioHint(h: *HintBuilder, e: *const dom.Element) !void {
    const w = parseDimension(e.getAttribute("width") orelse return) orelse return;
    const ht = parseDimension(e.getAttribute("height") orelse return) orelse return;
    if (w.lp.dim.unit != .px or ht.lp.dim.unit != .px) return;
    try h.put(.aspect_ratio, .{ .auto = true, .ratio = .{ @floatCast(w.lp.dim.value), @floatCast(ht.lp.dim.value) } });
}

fn parseNonZeroDimension(s: []const u8) ?v.Size {
    const d = parseDimension(s) orelse return null;
    if (d == .lp and d.lp.dim.value == 0) return null;
    return d;
}

fn parseInt(s: []const u8) ?i32 {
    const t = std.mem.trim(u8, s, " \t\n\r\x0C");
    var end: usize = 0;
    if (end < t.len and (t[end] == '-' or t[end] == '+')) end += 1;
    while (end < t.len and std.ascii.isDigit(t[end])) end += 1;
    return std.fmt.parseInt(i32, t[0..end], 10) catch null;
}

fn legacyColor(s: []const u8) ?color.Spec {
    const c = named_colors.parseLegacy(s) orelse return null;
    return .{ .color = v.CssColor.fromRgba(c) };
}

fn alignToPlainTextAlign(s: []const u8) ?v.TextAlign {
    if (std.ascii.eqlIgnoreCase(s, "left")) return .left;
    if (std.ascii.eqlIgnoreCase(s, "right")) return .right;
    if (std.ascii.eqlIgnoreCase(s, "center")) return .center;
    if (std.ascii.eqlIgnoreCase(s, "justify")) return .justify;
    return null;
}

fn alignToTextAlign(s: []const u8) ?v.TextAlign {
    if (std.ascii.eqlIgnoreCase(s, "left")) return ._webkit_left;
    if (std.ascii.eqlIgnoreCase(s, "right")) return ._webkit_right;
    if (std.ascii.eqlIgnoreCase(s, "center") or std.ascii.eqlIgnoreCase(s, "middle")) return ._webkit_center;
    if (std.ascii.eqlIgnoreCase(s, "justify")) return .justify;
    return null;
}

fn valignToVerticalAlign(s: []const u8) ?v.VerticalAlign {
    if (std.ascii.eqlIgnoreCase(s, "top")) return .top;
    if (std.ascii.eqlIgnoreCase(s, "middle")) return .middle;
    if (std.ascii.eqlIgnoreCase(s, "bottom")) return .bottom;
    if (std.ascii.eqlIgnoreCase(s, "baseline")) return .baseline;
    return null;
}

fn listTypeFromAttr(s: []const u8) ?v.ListStyleType {
    if (s.len == 1) switch (s[0]) {
        '1' => return .{ .keyword = .decimal },
        'a' => return .{ .keyword = .lower_alpha },
        'A' => return .{ .keyword = .upper_alpha },
        'i' => return .{ .keyword = .lower_roman },
        'I' => return .{ .keyword = .upper_roman },
        else => {},
    };
    if (std.ascii.eqlIgnoreCase(s, "disc")) return .{ .keyword = .disc };
    if (std.ascii.eqlIgnoreCase(s, "circle")) return .{ .keyword = .circle };
    if (std.ascii.eqlIgnoreCase(s, "square")) return .{ .keyword = .square };
    if (std.ascii.eqlIgnoreCase(s, "none")) return .{ .keyword = .none };
    return null;
}

fn enclosingTable(node: *Node) ?*Node {
    var p = node.parent;
    while (p) |a| : (p = a.parent) {
        if (a.isHtml(.table)) return a;
    }
    return null;
}

fn presentationalHints(c: *Cascader, node: *Node) !void {
    const e = node.asElement() orelse return;
    if (e.namespace != .html) return;
    // A table cell with none of the attributes below gets the hints of its
    // table (cellpadding, border): the block the last such cell of that
    // table got (the one the hints made again would be found to equal).
    var plain_cell_of: ?*Node = null;
    if (e.tag == .td or e.tag == .th) {
        const plain = for (e.attributes.items) |at| {
            if (cellHintAttribute(at.name)) break false;
        } else true;
        if (plain) if (enclosingTable(node)) |table| {
            if (c.cell_hint_table == table) {
                try c.hint_blocks.append(c.gpa, c.cell_hint_block);
                return;
            }
            plain_cell_of = table;
        };
    }
    c.hint_decls.clearRetainingCapacity();
    var h: HintBuilder = .{ .a = c.gpa, .decls = c.hint_decls };
    defer c.hint_decls = h.decls;

    if (e.getAttribute("hidden")) |hv| {
        if (!std.ascii.eqlIgnoreCase(hv, "until-found")) try h.put(.display, .none);
    }

    switch (e.tag) {
        .img, .video, .iframe, .embed, .object => {
            if (e.tag == .img or e.tag == .object or e.tag == .embed or e.tag == .iframe) if (e.getAttribute("align")) |al| {
                const va: ?v.VerticalAlign = if (std.ascii.eqlIgnoreCase(al, "middle")) .baseline_middle else if (std.ascii.eqlIgnoreCase(al, "absmiddle")) .middle else if (std.ascii.eqlIgnoreCase(al, "top")) .top else if (std.ascii.eqlIgnoreCase(al, "texttop")) .text_top else if (std.ascii.eqlIgnoreCase(al, "absbottom")) .bottom else if (std.ascii.eqlIgnoreCase(al, "bottom") or std.ascii.eqlIgnoreCase(al, "baseline")) .baseline else null;
                if (va) |x| {
                    try h.put(.vertical_align, x);
                } else if (std.ascii.eqlIgnoreCase(al, "left")) {
                    try h.put(.float, .left);
                    try h.put(.vertical_align, .top);
                } else if (std.ascii.eqlIgnoreCase(al, "right")) {
                    try h.put(.float, .right);
                    try h.put(.vertical_align, .top);
                }
            };
            if (e.tag == .img or e.tag == .object or e.tag == .embed) {
                if (e.getAttribute("hspace")) |hs| if (parseDimension(hs)) |sz| try h.margins(null, sz, null, sz);
                if (e.getAttribute("vspace")) |vs| if (parseDimension(vs)) |sz| try h.margins(sz, null, sz, null);
            }
            if (e.tag == .img or e.tag == .object) if (e.getAttribute("border")) |b| {
                try h.borderWidth(@floatFromInt(@max(0, parseInt(b) orelse 0)));
                try h.borderStyle(.solid);
            };
            if (e.tag == .iframe) if (e.getAttribute("frameborder")) |fb| {
                if ((parseInt(fb) orelse 0) == 0) try h.borderWidth(0);
            };
            if (e.getAttribute("width")) |w| if (parseDimension(w)) |sz| try h.put(.width, sz);
            if (e.getAttribute("height")) |hv| if (parseDimension(hv)) |sz| try h.put(.height, sz);
            if (e.tag == .img or e.tag == .video) try aspectRatioHint(&h, e);
        },
        .canvas => try aspectRatioHint(&h, e),
        .input => {
            const t = e.getAttribute("type") orelse "";
            if (std.ascii.eqlIgnoreCase(t, "image")) {
                if (e.getAttribute("width")) |w| if (parseDimension(w)) |sz| try h.put(.width, sz);
                if (e.getAttribute("height")) |hv| if (parseDimension(hv)) |sz| try h.put(.height, sz);
                try aspectRatioHint(&h, e);
            }
        },
        .table => {
            if (e.getAttribute("width")) |w| if (parseNonZeroDimension(w)) |sz| try h.put(.width, sz);
            if (e.getAttribute("height")) |hv| if (parseDimension(hv)) |sz| try h.put(.height, sz);
            if (e.getAttribute("cellspacing")) |cs| if (parseInt(cs)) |n| if (n >= 0) {
                const l = Numeric.px(@floatFromInt(n));
                try h.put(.border_spacing, .{ l, l });
            };
            if (e.getAttribute("border")) |b| {
                const n: i32 = if (b.len == 0) 1 else parseInt(b) orelse 1;
                if (n > 0) {
                    try h.borderWidth(@floatFromInt(n));
                    try h.borderStyle(.outset);
                }
            }
            if (e.getAttribute("bgcolor")) |cl| if (legacyColor(cl)) |col| try h.put(.background_color, col);
            if (e.getAttribute("align")) |al| {
                if (std.ascii.eqlIgnoreCase(al, "center")) {
                    try h.put(.margin_left, .auto);
                    try h.put(.margin_right, .auto);
                } else if (std.ascii.eqlIgnoreCase(al, "left")) {
                    try h.put(.float, .left);
                } else if (std.ascii.eqlIgnoreCase(al, "right")) {
                    try h.put(.float, .right);
                }
            }
        },
        .td, .th => {
            // Cell padding from the table's cellpadding attribute (default 1px).
            if (enclosingTable(node)) |table| {
                var pad: f64 = 1;
                if (table.data.element.getAttribute("cellpadding")) |cp| {
                    if (parseInt(cp)) |n| pad = @floatFromInt(@max(n, 0));
                }
                try h.padding(pxSize(pad));
                if (table.data.element.getAttribute("border")) |b| {
                    const n: i32 = if (b.len == 0) 1 else parseInt(b) orelse 1;
                    if (n > 0) {
                        try h.borderWidth(1);
                        try h.borderStyle(.inset);
                        try h.wide(.border_top_color, .inherit);
                        try h.wide(.border_right_color, .inherit);
                        try h.wide(.border_bottom_color, .inherit);
                        try h.wide(.border_left_color, .inherit);
                    }
                }
            }
            if (e.getAttribute("width")) |w| if (parseNonZeroDimension(w)) |sz| try h.put(.width, sz);
            if (e.getAttribute("height")) |hv| if (parseNonZeroDimension(hv)) |sz| try h.put(.height, sz);
            if (e.hasAttribute("nowrap")) {
                try h.put(.white_space_collapse, .collapse);
                try h.put(.text_wrap_mode, .nowrap);
            }
        },
        .col, .colgroup => {
            if (e.getAttribute("width")) |w| if (parseNonZeroDimension(w)) |sz| try h.put(.width, sz);
        },
        .ol, .ul, .li => {
            if (e.getAttribute("type")) |t| if (listTypeFromAttr(t)) |lt| try h.put(.list_style_type, lt);
        },
        .hr => {
            if (e.getAttribute("align")) |al| {
                const zero = pxSize(0);
                if (std.ascii.eqlIgnoreCase(al, "left")) {
                    try h.margins(null, .auto, null, zero);
                } else if (std.ascii.eqlIgnoreCase(al, "right")) {
                    try h.margins(null, zero, null, .auto);
                } else {
                    try h.margins(null, .auto, null, .auto);
                }
            }
            if (e.getAttribute("width")) |w| {
                if (std.mem.eql(u8, std.mem.trim(u8, w, " \t\n\r\x0C"), "0")) {
                    try h.put(.width, pxSize(1));
                } else if (parseNonZeroDimension(w)) |sz| try h.put(.width, sz);
            }
            if (e.getAttribute("color")) |cl| if (legacyColor(cl)) |col| {
                try h.borderStyle(.solid);
                try h.borderColor(col);
                try h.put(.background_color, col);
            };
            if (e.hasAttribute("noshade") and !e.hasAttribute("color")) {
                const gray: color.Spec = .{ .color = v.CssColor.rgb(128, 128, 128) };
                try h.borderStyle(.solid);
                try h.borderColor(gray);
                try h.put(.background_color, gray);
            }
            if (e.getAttribute("size")) |sz| if (parseInt(sz)) |n| {
                if (n <= 1) {
                    try h.put(.border_bottom_width, Numeric.px(0));
                } else {
                    try h.put(.height, pxSize(@floatFromInt(n - 2)));
                }
            };
        },
        .body => {
            if (e.getAttribute("bgcolor")) |cl| if (legacyColor(cl)) |col| try h.put(.background_color, col);
            if (e.getAttribute("text")) |cl| if (legacyColor(cl)) |col| try h.put(.color, col);
            const mw = e.getAttribute("marginwidth") orelse e.getAttribute("leftmargin");
            if (mw) |m| if (parseDimension(m)) |sz| try h.margins(null, sz, null, sz);
            const mh = e.getAttribute("marginheight") orelse e.getAttribute("topmargin");
            if (mh) |m| if (parseDimension(m)) |sz| try h.margins(sz, null, sz, null);
        },
        .a, .area => {
            if (c.link_color) |col| if (e.hasAttribute("href")) try h.put(.color, .{ .color = col });
        },
        .br => {
            if (e.getAttribute("clear")) |cl| {
                const x: ?v.Clear = if (std.ascii.eqlIgnoreCase(cl, "all") or std.ascii.eqlIgnoreCase(cl, "both")) .both else if (std.ascii.eqlIgnoreCase(cl, "left")) .left else if (std.ascii.eqlIgnoreCase(cl, "right")) .right else null;
                if (x) |y| try h.put(.clear, y);
            }
        },
        .textarea => {
            if (e.getAttribute("wrap")) |w| if (std.ascii.eqlIgnoreCase(w, "off")) {
                try h.put(.white_space_collapse, .preserve);
                try h.put(.text_wrap_mode, .nowrap);
                try h.put(.overflow_wrap, .normal);
            };
        },
        .caption => {
            if (e.getAttribute("align")) |al| {
                if (std.ascii.eqlIgnoreCase(al, "top")) try h.put(.caption_side, .top) else if (std.ascii.eqlIgnoreCase(al, "bottom")) try h.put(.caption_side, .bottom);
            }
        },
        else => {},
    }

    switch (e.tag) {
        .td, .th, .tr, .thead, .tbody, .tfoot, .col, .colgroup => {
            if (e.getAttribute("align")) |al| if (alignToTextAlign(al)) |ta| try h.put(.text_align, ta);
            if (e.getAttribute("valign")) |va| if (valignToVerticalAlign(va)) |x| try h.put(.vertical_align, x);
            if (e.getAttribute("bgcolor")) |cl| if (legacyColor(cl)) |col| try h.put(.background_color, col);
        },
        .p, .div => {
            if (e.getAttribute("align")) |al| if (alignToTextAlign(al)) |ta| try h.put(.text_align, ta);
        },
        .h1, .h2, .h3, .h4, .h5, .h6, .legend => {
            if (e.getAttribute("align")) |al| if (alignToPlainTextAlign(al)) |ta| try h.put(.text_align, ta);
        },
        else => {},
    }
    if (h.decls.items.len == 0) return;
    @setEvalBranchQuota(1000000);
    var hasher = std.hash.Wyhash.init(0);
    diff_mod.deepHash([]const props.Declaration, &hasher, h.decls.items);
    const key = hasher.final();
    if (c.hint_cache.get(key)) |blk| if (diff_mod.deepEql([]const props.Declaration, blk.decls, h.decls.items)) {
        try c.hint_blocks.append(c.gpa, blk);
        if (plain_cell_of) |table| {
            c.cell_hint_table = table;
            c.cell_hint_block = blk;
        }
        return;
    };
    const blk = try c.arena.create(props.Block);
    blk.* = .{ .decls = try c.arena.dupe(props.Declaration, h.decls.items) };
    try c.hint_cache.put(c.gpa, key, blk);
    try c.hint_blocks.append(c.gpa, blk);
    if (plain_cell_of) |table| {
        c.cell_hint_table = table;
        c.cell_hint_block = blk;
    }
}

/// The attributes of a table cell that presentational hints come from.
fn cellHintAttribute(name: []const u8) bool {
    inline for (.{ "hidden", "width", "height", "nowrap", "align", "valign", "bgcolor" }) |n| {
        if (std.ascii.eqlIgnoreCase(name, n)) return true;
    }
    return false;
}

/// The unvisited link color set by `<body link>`, if any.
fn bodyLinkColor(doc: *dom.Document) ?v.CssColor {
    const b = doc.body() orelse return null;
    const e = b.asElement() orelse return null;
    if (e.tag != .body) return null;
    const cl = named_colors.parseLegacy(e.getAttribute("link") orelse return null) orelse return null;
    return v.CssColor.fromRgba(cl);
}

/// Whether :hover or :active is used inside a :has() argument (then a
/// hover change can restyle ancestors and earlier siblings).
fn ancestorOrSelf(a: *Node, of: ?*Node) bool {
    var x = of;
    while (x) |n| : (x = n.parent) if (n == a) return true;
    return false;
}

// ----------------------------------------------------------------------
// Incremental restyling

/// What a selector input (an attribute, the :hover state) can change when
/// it changes on an element, from least to most.
pub const Reach = enum(u8) {
    /// No selector uses it.
    none,
    /// Only the matching of the element itself (its subject compounds).
    subject,
    /// Also descendants' and later siblings' matching (other compounds,
    /// :nth-child(of)).
    relational,
    /// Elsewhere too (:has(), :nth-last-child(of), @scope bounds).
    outside,
};

const Feature = union(enum) {
    attr: []const u8,
    /// One class name (a class attribute that gained or lost it): the
    /// class selectors naming it.
    class: []const u8,
    /// The attribute selectors on an attribute alone ([class~=x]), not the
    /// class or id selectors its value feeds: with `class` for each name,
    /// what `attr` "class" is.
    attr_sel: []const u8,
    /// The state pseudo-classes of these families (StateMask).
    state: StateMask,
    /// The children of elements (structural pseudo-classes, sibling
    /// combinators).
    structure,
};

/// Families of state pseudo-classes, restyled separately (a :focus-within
/// inside :has() shouldn't make hovering restyle everything).
pub const StateMask = packed struct(u5) {
    hover: bool = false,
    active: bool = false,
    focus: bool = false,
    target: bool = false,
    /// Form control state: checkedness, value (validity, ranges,
    /// placeholders). :has() using these is followed to its anchors.
    form: bool = false,
};

/// The pseudo-classes of the dynamic state (selector.State) in a family.
fn isStatePseudo(pc: selector.PseudoClass, mask: StateMask) bool {
    return switch (pc) {
        .hover => mask.hover,
        .active => mask.active,
        .focus, .focus_visible, .focus_within => mask.focus,
        .target => mask.target,
        .checked, .indeterminate, .default, .placeholder_shown, .valid, .invalid, .user_valid, .user_invalid, .in_range, .out_of_range => mask.form,
        else => false,
    };
}

/// Whether a compound holds a :has() whose argument uses `f`: its own, or
/// one of a compound nested in it (:not(:has(...)): the element is still
/// the anchor; selectors of several compounds nested there, whose anchors
/// are other elements, are .outside in compoundReach()).
fn holdsHasUsing(cp: selector.Compound, f: Feature) bool {
    for ([2][]const selector.PseudoClass{ cp.pseudos, cp.element_pseudos }) |list| for (list) |pc| switch (pc) {
        .has => |l| for (l) |rel| if (selectorReach(rel.sel, f) != .none) return true,
        .not, .is, .where => |l| for (l) |c| if (anyHolder(c, f)) return true,
        .nth_child, .nth_last_child => |n| if (n.of) |l| for (l) |c| if (anyHolder(c, f)) return true,
        else => {},
    };
    return false;
}

/// Whether a compound of `sel` holds a :has() whose argument uses `f`.
fn anyHolder(sel: selector.Complex, f: Feature) bool {
    for (sel.compounds) |cp| if (holdsHasUsing(cp, f)) return true;
    return false;
}

/// Features whose uses in :has() are followed to the anchors (has_entries)
/// rather than making everything depend on them: attributes and the
/// dynamic state. (Structure: see hasUsage().)
fn hasTracked(f: Feature) bool {
    return f != .structure;
}

/// Whether a change of `f` on an element can change the matching of this
/// :has() argument only for anchors among the element's ancestors: a
/// descendant or child argument without :has() inside, using `f` in its own
/// compounds (every one of them matches below the anchor) or in single
/// compounds nested in them, not in nested selectors of several compounds
/// (whose other compounds match anywhere, above the anchor too).
fn hasFollowed(rel: anytype, f: Feature) bool {
    if (rel.anchor_comb == .next_sibling or rel.anchor_comb == .subsequent_sibling) return false;
    if (hasUsage(rel.sel).reach != .none) return false;
    return usesWithin(rel.sel, f);
}

fn usesWithin(sel: selector.Complex, f: Feature) bool {
    for (sel.compounds) |cp| for ([2][]const selector.PseudoClass{ cp.pseudos, cp.element_pseudos }) |list| for (list) |pc| switch (pc) {
        .not, .is, .where => |l| for (l) |c| {
            if (selectorReach(c, f) == .none) continue;
            if (c.compounds.len != 1 or !usesWithin(c, f)) return false;
        },
        .nth_child, .nth_last_child => |n| if (n.of) |l| for (l) |c| if (selectorReach(c, f) != .none) return false,
        else => {},
    };
    return true;
}

fn isStructural(pc: selector.PseudoClass) bool {
    return switch (pc) {
        .first_child, .last_child, .only_child, .first_of_type, .last_of_type, .only_of_type, .nth_child, .nth_last_child, .nth_of_type, .nth_last_of_type, .empty => true,
        else => false,
    };
}

/// Whether an element's matching of `sel` as its subject can change when
/// its siblings change: a structural pseudo-class (or one that depends on
/// other elements of a form or group) in the subject compound, or a
/// sibling combinator right of it.
fn subjectPositional(sel: selector.Complex) bool {
    if (sel.combinators.len > 0 and (sel.combinators[0] == .next_sibling or sel.combinators[0] == .subsequent_sibling)) return true;
    return compoundPositional(sel.compounds[0]);
}

fn compoundPositional(cp: selector.Compound) bool {
    for ([2][]const selector.PseudoClass{ cp.pseudos, cp.element_pseudos }) |list| for (list) |pc| {
        if (isStructural(pc)) return true;
        switch (pc) {
            .default, .indeterminate, .checked, .valid, .invalid, .user_valid, .user_invalid, .dir => return true,
            .not, .is, .where => |l| for (l) |c| if (anyPositional(c)) return true,
            else => {},
        }
    };
    return false;
}

fn anyPositional(sel: selector.Complex) bool {
    for (sel.combinators) |comb| if (comb == .next_sibling or comb == .subsequent_sibling) return true;
    for (sel.compounds) |cp| if (compoundPositional(cp)) return true;
    return false;
}

/// The attribute name a change of an element's top layer membership is
/// noted as (for :modal and :popover-open).
pub const top_layer_attr = "\x00toplayer";

fn compoundHas(cp: selector.Compound, f: Feature) bool {
    switch (f) {
        .attr => |attr| {
            if (std.mem.eql(u8, attr, "class") and cp.classes.len > 0) return true;
            if (std.mem.eql(u8, attr, "id") and cp.ids.len > 0) return true;
            for (cp.attrs) |at| if (std.ascii.eqlIgnoreCase(at.name, attr)) return true;
            // Pseudo-classes of attributes: :open (the open attribute),
            // :modal and :popover-open (top layer membership, noted as the
            // attribute top_layer_attr).
            for ([2][]const selector.PseudoClass{ cp.pseudos, cp.element_pseudos }) |list| for (list) |pc| switch (pc) {
                .open => if (std.mem.eql(u8, attr, "open")) return true,
                .modal, .popover_open => if (std.mem.eql(u8, attr, top_layer_attr)) return true,
                // (The element's own: what a disabled fieldset does to the
                // controls in it is restyled as its subtree.)
                .disabled, .enabled, .read_only, .read_write => if (std.mem.eql(u8, attr, "disabled")) return true,
                else => {},
            };
        },
        // (Names compare without case: more than match, in no-quirks mode.)
        .class => |name| for (cp.classes) |c| if (std.ascii.eqlIgnoreCase(c, name)) return true,
        .attr_sel => |attr| for (cp.attrs) |at| if (std.ascii.eqlIgnoreCase(at.name, attr)) return true,
        .state => |mask| {
            for (cp.pseudos) |pc| if (isStatePseudo(pc, mask)) return true;
            for (cp.element_pseudos) |pc| if (isStatePseudo(pc, mask)) return true;
        },
        .structure => {
            for (cp.pseudos) |pc| if (isStructural(pc)) return true;
            for (cp.element_pseudos) |pc| if (isStructural(pc)) return true;
        },
    }
    return false;
}

fn reachMax(a: Reach, b: Reach) Reach {
    return @enumFromInt(@max(@intFromEnum(a), @intFromEnum(b)));
}

/// How `sel` depends on `f`.
fn selectorReach(sel: selector.Complex, f: Feature) Reach {
    var r: Reach = .none;
    if (f == .structure) {
        // Sibling combinators: elements' matching depends on their
        // previous siblings.
        for (sel.combinators) |comb| if (comb == .next_sibling or comb == .subsequent_sibling) {
            r = .relational;
        };
    }
    for (sel.compounds, 0..) |cp, i| {
        const here = compoundReach(cp, f);
        if (here == .outside) return .outside;
        if (here == .none) continue;
        r = reachMax(r, if (i > 0) .relational else here);
    }
    return r;
}

fn compoundReach(cp: selector.Compound, f: Feature) Reach {
    var r: Reach = if (compoundHas(cp, f)) .subject else .none;
    for ([2][]const selector.PseudoClass{ cp.pseudos, cp.element_pseudos }) |list| for (list) |pc| switch (pc) {
        // :has() depends on the descendants or siblings of its anchor.
        .has => |l| {
            // Structure: see hasUsage(); tracked features: has_entries.
            if (f == .structure) continue;
            for (l) |rel| if (selectorReach(rel.sel, f) != .none) {
                if (hasTracked(f) and hasFollowed(rel, f)) continue;
                return .outside;
            };
        },
        .nth_last_child => |n| if (n.of) |l| for (l) |c| if (selectorReach(c, f) != .none or (hasTracked(f) and anyHolder(c, f))) return .outside,
        // The position among siblings matching the argument: later
        // siblings' positions change.
        .nth_child => |n| if (n.of) |l| for (l) |c| {
            // (A :has() using `f` in the argument: the siblings of its
            // anchors can match differently.)
            if (hasTracked(f) and anyHolder(c, f)) return .outside;
            const x = selectorReach(c, f);
            if (x == .outside) return .outside;
            if (x != .none) r = .relational;
        },
        .not, .is, .where => |l| for (l) |c| {
            // (A :has() using `f` held by a compound of a nested selector of
            // several: its anchors are elements elsewhere.)
            if (hasTracked(f) and c.compounds.len > 1 and anyHolder(c, f)) return .outside;
            const x = selectorReach(c, f);
            if (x == .outside) return .outside;
            r = reachMax(r, x);
        },
        else => {},
    };
    return r;
}

fn featureReach(sheets: []const *const Stylesheet, f: Feature) Reach {
    var r: Reach = .none;
    for (sheets) |sh| for (sh.rules) |rule| {
        for (rule.selectors) |sel| {
            r = reachMax(r, selectorReach(sel, f));
            if (r == .outside) return .outside;
        }
        if (rule.scope) |sc| {
            for (sc.root) |sel| if (selectorReach(sel, f) != .none) return .outside;
            for (sc.limit) |sel| if (selectorReach(sel, f) != .none) return .outside;
        }
    };
    return r;
}

/// What a change of a selector input on an element can restyle (as a
/// browser's invalidation sets): the element itself, and with relational
/// selectors (`reach` relational) its descendants, with `siblings` also its
/// later siblings and their descendants, of which only the elements with
/// one of `keys` (the subjects of those selectors) can match differently,
/// unless `any`.
pub const Dependents = struct {
    reach: Reach = .none,
    siblings: bool = false,
    /// With `siblings`: how many of the later siblings (the element
    /// siblings next after it) can match differently, they or their
    /// descendants: 1 when every selector reaches them through one `+`
    /// (`.on + .x`), all of them (all_siblings) through `~` or when it
    /// isn't known.
    span: u32 = 0,
    any: bool = false,
    keys: []const IndexKey = &.{},
    /// Structure: :has() (with descendant or child arguments) in subject
    /// compounds only, or in others too: the ancestors of a change can
    /// match differently (and then their descendants with `keys`).
    has: Reach = .none,
    /// Structure: the compounds holding :has() (directly or nested): an
    /// ancestor of a change matching one can match differently.
    has_entries: []const HasEntry = &.{},
    /// Structure: the keys of the compounds left of the subject whose
    /// matching depends on the element's siblings (structural
    /// pseudo-classes, the compound right of a sibling combinator): only
    /// the siblings of a change with one can change their descendants'
    /// matching (pos_any: unknown).
    pos_keys: []const IndexKey = &.{},
    pos_any: bool = false,
    /// State: the keys of the compounds left of the subject holding the
    /// input: only an element with one changes its descendants' (and later
    /// siblings') matching (rel_any: unknown).
    rel_keys: []const IndexKey = &.{},
    rel_any: bool = false,
    /// State: the keys of the subject compounds using the input: only an
    /// element with one can match differently itself when its state flips
    /// (own_any: unknown; not own_known: not worked out, any element), as
    /// Blink restyles only elements whose last matching reached the
    /// pseudo-class (ComputedStyle::AffectedByHover/Active and the like).
    own_keys: []const IndexKey = &.{},
    own_any: bool = false,
    own_known: bool = false,
    /// Structure: :empty in a compound left of a sibling combinator: the
    /// later siblings of a parent whose children change (and their
    /// descendants) can match differently.
    empty_siblings: bool = false,
    /// Structure: some selector uses :empty (only through it can text
    /// changes change matching).
    empty_used: bool = false,
    /// Structure: the keys of subject compounds whose matching depends on
    /// the element's position or its siblings (subjectPositional()): only
    /// such siblings of a change can match differently (subj_any:
    /// unknown).
    /// (Known HTML tags: as a set.)
    subj_keys: []const IndexKey = &.{},
    subj_tags: std.EnumSet(dom.Tag) = .initEmpty(),
    subj_any: bool = false,

    fn subjectAffects(d: *const Dependents, n: *Node) bool {
        if (d.subj_any) return true;
        const e = n.asElement() orelse return false;
        if (e.namespace == .html and e.tag != .unknown and d.subj_tags.contains(e.tag)) return true;
        for (d.subj_keys) |k| if (elementHasKey(n, k)) return true;
        return false;
    }

    fn affects(d: *const Dependents, n: *Node) bool {
        if (d.any) return true;
        for (d.keys) |k| if (elementHasKey(n, k)) return true;
        return false;
    }

    /// Whether the descendants of `n` can match differently when its
    /// position among its siblings changes.
    fn relationalAffects(d: *const Dependents, n: *Node) bool {
        if (d.rel_any) return true;
        for (d.rel_keys) |k| if (elementHasKey(n, k)) return true;
        return false;
    }

    /// Whether the matching of `n` itself can change when its state flips.
    fn ownAffects(d: *const Dependents, n: *Node) bool {
        if (!d.own_known or d.own_any) return true;
        for (d.own_keys) |k| if (elementHasKey(n, k)) return true;
        return false;
    }

    fn positionAffects(d: *const Dependents, n: *Node) bool {
        if (d.pos_any) return true;
        for (d.pos_keys) |k| if (elementHasKey(n, k)) return true;
        return false;
    }
};

fn elementHasKey(n: *Node, k: IndexKey) bool {
    const e = n.asElement() orelse return false;
    switch (k.kind) {
        .id => if (e.getAttribute("id")) |id| return std.ascii.eqlIgnoreCase(id, k.name),
        .class => if (e.getAttribute("class")) |cl| {
            var it = std.mem.tokenizeAny(u8, cl, " \t\n\r\x0C");
            while (it.next()) |tok| if (std.ascii.eqlIgnoreCase(tok, k.name)) return true;
        },
        .tag => return std.ascii.eqlIgnoreCase(e.local_name, k.name),
        .attr => for (e.attributes.items) |at| {
            if (std.ascii.eqlIgnoreCase(at.name, k.name)) return true;
        },
        .root => return n.parent != null and n.parent.?.nodeType() == .document,
    }
    return false;
}

/// A compound of a selector holding :has() (see Dependents.has_entries).
const HasEntry = struct {
    /// The compound's keys (an element holding it has one; any: unknown).
    any: bool,
    keys: []const IndexKey,
    /// Not the subject: the anchor's descendants (with the selector's
    /// subject keys) can match differently.
    relational: bool,
    /// Inside :nth-*(of): the anchor's siblings can match differently.
    siblings: bool,
    /// A sibling combinator between it and the subject: the anchor's later
    /// siblings (and their descendants) can match differently.
    after: bool,
    /// The compound (for the dynamic state: see hasStateUnchanged()).
    cp: ?selector.Compound = null,

    fn anchors(e: *const HasEntry, n: *Node) bool {
        if (e.any) return true;
        for (e.keys) |k| if (elementHasKey(n, k)) return true;
        return false;
    }
};

/// How a selector uses :has() for structure changes.
const HasUsage = struct {
    /// In its subject compound only (.subject), elsewhere (.relational),
    /// or with sibling arguments or :has() nested in :has() (.outside).
    reach: Reach = .none,
    /// Inside :nth-child(of) / :nth-last-child(of): an anchor's siblings
    /// can match differently too.
    siblings: bool = false,
    /// Inside :not() / :is() / :where() / :nth-*(of): the anchors aren't
    /// known by compound keys.
    nested: bool = false,
};

fn hasUsage(sel: selector.Complex) HasUsage {
    var u: HasUsage = .{};
    for (sel.compounds, 0..) |cp, i| {
        for ([2][]const selector.PseudoClass{ cp.pseudos, cp.element_pseudos }) |list| for (list) |pc| switch (pc) {
            .has => |l| for (l) |rel| {
                if (rel.anchor_comb == .next_sibling or rel.anchor_comb == .subsequent_sibling) return .{ .reach = .outside };
                if (hasUsage(rel.sel).reach != .none) return .{ .reach = .outside };
                u.reach = reachMax(u.reach, if (i == 0) .subject else .relational);
            },
            .not, .is, .where => |l| for (l) |c| {
                const x = hasUsage(c);
                if (x.reach == .outside) return x;
                if (x.reach == .none) continue;
                u.reach = reachMax(u.reach, if (i == 0 and x.reach == .subject) .subject else .relational);
                u.nested = true;
                u.siblings = u.siblings or x.siblings;
            },
            .nth_child, .nth_last_child => |n| if (n.of) |l| for (l) |c| {
                const x = hasUsage(c);
                if (x.reach == .outside) return x;
                if (x.reach == .none) continue;
                // The anchor's position among its siblings changes theirs.
                u.reach = .relational;
                u.nested = true;
                u.siblings = true;
            },
            else => {},
        };
    }
    return u;
}

/// Whether the state pseudo-classes of the families in `mask` that compound
/// `cp` uses are :focus and :focus-visible only, none nested.
fn focusedOnly(cp: selector.Compound, mask: StateMask) bool {
    for ([2][]const selector.PseudoClass{ cp.pseudos, cp.element_pseudos }) |list| for (list) |pc| switch (pc) {
        .focus, .focus_visible => {},
        .not, .is, .where => |l| for (l) |c| if (selectorReach(c, .{ .state = mask }) != .none) return false,
        .nth_child, .nth_last_child => |n| if (n.of) |l| for (l) |c| if (selectorReach(c, .{ .state = mask }) != .none) return false,
        else => if (isStatePseudo(pc, mask)) return false,
    };
    return true;
}

fn featureDependents(a: Allocator, sheets: []const *const Stylesheet, f: Feature) !Dependents {
    var d: Dependents = .{ .reach = featureReach(sheets, f) };
    var keys: std.ArrayList(IndexKey) = .empty;
    var entries: std.ArrayList(HasEntry) = .empty;
    if (f == .structure and d.reach != .outside) {
        for (sheets) |sh| for (sh.rules) |rule| {
            for (rule.selectors) |sel| {
                const hu = hasUsage(sel);
                const h = hu.reach;
                if (h == .outside) return .{ .reach = .outside };
                if (h == .none) continue;
                d.has = reachMax(d.has, h);
                if (h == .relational) {
                    const mark = keys.items.len;
                    if (!try indexKeys(sel, &keys, a)) {
                        keys.shrinkRetainingCapacity(mark);
                        d.any = true;
                    }
                }
                // The compounds holding :has().
                for (sel.compounds, 0..) |cp, i| {
                    var holds = false;
                    var in_nth = false;
                    for ([2][]const selector.PseudoClass{ cp.pseudos, cp.element_pseudos }) |list| for (list) |pc| switch (pc) {
                        .has => holds = true,
                        .not, .is, .where => |l| for (l) |c| {
                            const x = hasUsage(c);
                            if (x.reach != .none) holds = true;
                            if (x.siblings) in_nth = true;
                        },
                        .nth_child, .nth_last_child => |n| if (n.of) |l| for (l) |c| {
                            if (hasUsage(c).reach != .none) {
                                holds = true;
                                in_nth = true;
                            }
                        },
                        else => {},
                    };
                    if (!holds) continue;
                    var ck: std.ArrayList(IndexKey) = .empty;
                    const known = try compoundKeys(cp, &ck, a);
                    var after = false;
                    for (sel.combinators[0..i]) |comb| {
                        if (comb == .next_sibling or comb == .subsequent_sibling) after = true;
                    }
                    try entries.append(a, .{ .any = !known, .keys = ck.items, .relational = i > 0, .siblings = in_nth, .after = after });
                }
            }
            if (rule.scope) |sc| {
                for (sc.root) |sel| if (hasUsage(sel).reach != .none) return .{ .reach = .outside };
                for (sc.limit) |sel| if (hasUsage(sel).reach != .none) return .{ .reach = .outside };
            }
        };
    }
    if (hasTracked(f) and d.reach != .outside) {
        for (sheets) |sh| for (sh.rules) |rule| for (rule.selectors) |sel| {
            for (sel.compounds, 0..) |cp, i| {
                if (!holdsHasUsing(cp, f)) continue;
                d.has = reachMax(d.has, if (i == 0) .subject else .relational);
                var ck: std.ArrayList(IndexKey) = .empty;
                const known = try compoundKeys(cp, &ck, a);
                var after = false;
                for (sel.combinators[0..i]) |comb| {
                    if (comb == .next_sibling or comb == .subsequent_sibling) after = true;
                }
                try entries.append(a, .{ .any = !known, .keys = ck.items, .relational = i > 0, .siblings = false, .after = after, .cp = cp });
                if (i > 0) {
                    // (Descendants of an anchor matching the subject.)
                    const mark = keys.items.len;
                    if (!try indexKeys(sel, &keys, a)) {
                        keys.shrinkRetainingCapacity(mark);
                        d.any = true;
                    }
                }
            }
        };
    }
    d.has_entries = entries.items;
    if (f == .structure) {
        var subj: std.ArrayList(IndexKey) = .empty;
        for (sheets) |sh| for (sh.rules) |rule| {
            for (rule.selectors) |sel| if (subjectPositional(sel)) {
                const mark = subj.items.len;
                if (!try compoundKeys(sel.compounds[0], &subj, a)) {
                    subj.shrinkRetainingCapacity(mark);
                    d.subj_any = true;
                }
                // Known tags go to the set.
                var k = mark;
                while (k < subj.items.len) {
                    const key = subj.items[k];
                    const t = if (key.kind == .tag) dom.Tag.fromName(key.name) else .unknown;
                    if (t != .unknown and std.mem.eql(u8, @tagName(t), key.name)) {
                        d.subj_tags.insert(t);
                        _ = subj.swapRemove(k);
                    } else k += 1;
                }
            };
            if (rule.scope) |sc| {
                for (sc.root) |sel| if (anyPositional(sel)) {
                    d.subj_any = true;
                };
                for (sc.limit) |sel| if (anyPositional(sel)) {
                    d.subj_any = true;
                };
            }
        };
        d.subj_keys = subj.items;
    }
    if (f == .structure) {
        for (sheets) |sh| for (sh.rules) |rule| {
            for (rule.selectors) |sel| if (usesEmpty(sel)) {
                d.empty_used = true;
            };
            if (rule.scope) |sc| {
                for (sc.root) |sel| if (usesEmpty(sel)) {
                    d.empty_used = true;
                };
                for (sc.limit) |sel| if (usesEmpty(sel)) {
                    d.empty_used = true;
                };
            }
        };
    }
    if (f == .structure and d.reach == .relational) {
        // (Compounds are stored subject first; combinators[j] is between
        // compounds[j] and compounds[j + 1].)
        var pos: std.ArrayList(IndexKey) = .empty;
        for (sheets) |sh| for (sh.rules) |rule| for (rule.selectors) |sel| {
            for (sel.compounds, 0..) |cp, i| {
                if (i == 0) continue;
                const after_sibling = sel.combinators[i - 1] == .next_sibling or sel.combinators[i - 1] == .subsequent_sibling;
                const direct = compoundHas(cp, .structure);
                const nested = !direct and compoundReach(cp, .structure) != .none;
                if (nested) d.pos_any = true;
                if (direct or nested) if (after_sibling) {
                    var empty = nested;
                    for ([2][]const selector.PseudoClass{ cp.pseudos, cp.element_pseudos }) |list| for (list) |pc| {
                        if (pc == .empty) empty = true;
                    };
                    if (empty) d.empty_siblings = true;
                };
                // Position-dependent: structural pseudo-classes, or right
                // of a sibling combinator.
                const right_of_sibling = i < sel.combinators.len and (sel.combinators[i] == .next_sibling or sel.combinators[i] == .subsequent_sibling);
                if (direct or right_of_sibling) {
                    const mark = pos.items.len;
                    if (!try compoundKeys(cp, &pos, a)) {
                        pos.shrinkRetainingCapacity(mark);
                        d.pos_any = true;
                    }
                }
            }
        };
        d.pos_keys = pos.items;
    }
    if (f == .state and d.reach != .outside) {
        // (The subject compounds using it, directly or nested; :has() using
        // it is followed to the anchors.)
        var own: std.ArrayList(IndexKey) = .empty;
        for (sheets) |sh| for (sh.rules) |rule| for (rule.selectors) |sel| {
            const cp = sel.compounds[0];
            if (compoundReach(cp, f) == .none) continue;
            // (:focus and :focus-visible match the focused element alone,
            // which restyleState() always restyles: not the elements
            // `:focus-visible` in the UA sheet would make every one.)
            if (focusedOnly(cp, f.state)) continue;
            const mark = own.items.len;
            if (!try compoundKeys(cp, &own, a)) {
                own.shrinkRetainingCapacity(mark);
                d.own_any = true;
            }
        };
        d.own_keys = own.items;
        d.own_known = true;
    }
    if (f == .state and d.reach == .relational) {
        var rel: std.ArrayList(IndexKey) = .empty;
        for (sheets) |sh| for (sh.rules) |rule| for (rule.selectors) |sel| {
            for (sel.compounds, 0..) |cp, i| {
                if (i == 0) continue;
                // (Directly, or in the subjects of the selectors nested in
                // it: `.card:not(:hover) .meta` depends on the hover state
                // of `.card` elements only, as `.card:hover .meta` does.
                // Nested deeper, `:is(:hover *)`, the state of others: any.)
                switch (compoundReach(cp, f)) {
                    .none => continue,
                    .subject => {},
                    else => {
                        d.rel_any = true;
                        continue;
                    },
                }
                const mark = rel.items.len;
                if (!try compoundKeys(cp, &rel, a)) {
                    rel.shrinkRetainingCapacity(mark);
                    d.rel_any = true;
                }
            }
        };
        d.rel_keys = rel.items;
    }
    if (d.reach != .relational) {
        d.keys = keys.items;
        return d;
    }
    for (sheets) |sh| for (sh.rules) |rule| for (rule.selectors) |sel| {
        if (selectorReach(sel, f) != .relational) continue;
        // Where the input is used: a compound left of the subject (an
        // ancestor, or with a sibling combinator on the way a sibling or
        // its ancestor), or nested (unknown: assume anything).
        for (sel.compounds, 0..) |cp, i| {
            const here = compoundReach(cp, f);
            if (here == .none) continue;
            if (here == .relational) {
                d.any = true;
                d.siblings = true;
                d.span = all_siblings;
            }
            if (i > 0) {
                // (Compounds are stored subject first: combinators[i - 1]
                // is the one right of this compound.) The sibling
                // combinators right after it lead to its later siblings,
                // one for each `+`; past a descendant or child combinator
                // the selector stays inside the subtree it reached.
                var k = i;
                var far: u32 = 0;
                while (k > 0) : (k -= 1) switch (sel.combinators[k - 1]) {
                    .next_sibling => far +|= 1,
                    .subsequent_sibling => {
                        far = all_siblings;
                        break;
                    },
                    else => break,
                };
                if (far > 0) d.siblings = true;
                d.span = @max(d.span, far);
            }
        }
        if (f == .structure) for (sel.combinators) |comb| {
            if (comb == .next_sibling or comb == .subsequent_sibling) {
                d.siblings = true;
                d.span = all_siblings;
            }
        };
        const mark = keys.items.len;
        if (!try indexKeys(sel, &keys, a)) {
            keys.shrinkRetainingCapacity(mark);
            d.any = true;
        }
    };
    d.keys = keys.items;
    return d;
}

/// Whether a selector uses :empty (nested ones included).
fn usesEmpty(sel: selector.Complex) bool {
    for (sel.compounds) |cp| {
        for ([2][]const selector.PseudoClass{ cp.pseudos, cp.element_pseudos }) |list| for (list) |pc| switch (pc) {
            .empty => return true,
            .not, .is, .where => |l| for (l) |c| if (usesEmpty(c)) return true,
            .has => |l| for (l) |rel| if (usesEmpty(rel.sel)) return true,
            .nth_child, .nth_last_child => |n| if (n.of) |l| for (l) |c| if (usesEmpty(c)) return true,
            else => {},
        };
    }
    return false;
}

/// An element to restyle; `subtree`: its descendants' matching can have
/// changed too (otherwise they are restyled only as far as their parents'
/// styles change).
pub const Seed = struct {
    node: *Node,
    subtree: bool,
    /// New elements: the whole subtree is styled (not only what can match
    /// differently).
    all: bool = false,
};

/// Seed flags in Restyler.seeds.
const SeedFlags = packed struct { subtree: bool, all: bool };

/// The seeds for a change of an input with dependents `d` on the elements
/// `changed`: themselves, with relational selectors their subtrees and,
/// with sibling combinators, their later siblings' subtrees.
fn seedsFor(gpa: Allocator, out: *std.ArrayList(Seed), changed: []const *Node, d: Dependents) !void {
    for (changed) |n| {
        try out.append(gpa, .{ .node = n, .subtree = d.reach == .relational });
        if (d.reach != .relational or !d.siblings) continue;
        try seedSiblings(gpa, out, n, d.span);
    }
}

/// Dependents.span: every later sibling.
const all_siblings: u32 = std.math.maxInt(u32);

/// Seeds the subtrees of the `span` element siblings next after `n`.
fn seedSiblings(gpa: Allocator, out: *std.ArrayList(Seed), n: *Node, span: u32) !void {
    var left = span;
    var s: ?*Node = n.next_sibling;
    while (s) |x| : (s = x.next_sibling) {
        if (!x.isElement()) continue;
        if (left == 0) break;
        if (left != all_siblings) left -= 1;
        try out.append(gpa, .{ .node = x, .subtree = true });
    }
}

/// The dependents of the state / an attribute, from the context's index when
/// it is the sheets' (else computed into `tmp`).
fn dependentsOf(ctx: Context, sheets: []const *const Stylesheet, f: Feature, tmp: Allocator) !Dependents {
    if (ctx.rule_index) |ri| if (ri.matches(sheets)) return switch (f) {
        .state => |mask| try ri.stateDeps(mask),
        .attr => |name| try ri.attrDeps(name),
        .class => |name| try ri.classDeps(name, tmp),
        .attr_sel => |name| try ri.attrSelDeps(name),
        .structure => try ri.structureDeps(),
    };
    return featureDependents(tmp, sheets, f);
}

/// The styles after the hovered element changes from `old_hover` to
/// `ctx.state.hover` (all other inputs equal to those of `prev`).
pub fn restyleHover(gpa: Allocator, doc: *dom.Document, sheets: []const *const Stylesheet, ctx: Context, prev: *const Styles, old_hover: ?*Node, changed: ?*std.ArrayList(*Node)) !?Styles {
    var old = ctx.state;
    old.hover = old_hover;
    return restyleState(gpa, doc, sheets, ctx, prev, old, changed);
}

/// The styles after the dynamic state changes from `old` to `ctx.state`
/// (all other inputs equal to those of `prev`): only elements whose
/// :hover, :active, :focus, :focus-visible, :focus-within or :target state
/// flips can match differently (see restyleSeeds), and with one inside
/// :has() the anchors above them (seedAnchors). Null when that doesn't
/// hold (a state pseudo-class inside a :has() whose anchors aren't
/// ancestors: sibling arguments, :has() nested in :has(); see
/// hasFollowed()).
pub fn restyleState(gpa: Allocator, doc: *dom.Document, sheets: []const *const Stylesheet, ctx: Context, prev: *const Styles, old: selector.State, changed: ?*std.ArrayList(*Node)) !?Styles {
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const new = ctx.state;
    // (Only the families whose state changed.)
    const mask: StateMask = .{
        .hover = old.hover != new.hover or old.hover_control != new.hover_control,
        .active = old.active != new.active or old.active_control != new.active_control,
        .focus = old.focus != new.focus or old.focus_visible != new.focus_visible,
        .target = old.target != new.target,
    };
    const deps = try dependentsOf(ctx, sheets, .{ .state = mask }, tmp.allocator());
    if (deps.reach == .outside) return null;
    // Elements whose state flips.
    var flipped: std.ArrayList(*Node) = .empty;
    defer flipped.deinit(gpa);
    // (:hover, :active and :focus-within hold for ancestors too.)
    const Chain = struct {
        fn diff(list: *std.ArrayList(*Node), g: Allocator, a: ?*Node, b: ?*Node) !void {
            var x = a;
            while (x) |n| : (x = n.parent) if (n.isElement() and !ancestorOrSelf(n, b)) try list.append(g, n);
            x = b;
            while (x) |n| : (x = n.parent) if (n.isElement() and !ancestorOrSelf(n, a)) try list.append(g, n);
        }
        fn one(list: *std.ArrayList(*Node), g: Allocator, n: ?*Node) !void {
            if (n) |x| if (x.isElement()) try list.append(g, x);
        }
    };
    try Chain.diff(&flipped, gpa, old.hover, new.hover);
    try Chain.diff(&flipped, gpa, old.active, new.active);
    if (old.hover_control != new.hover_control) {
        try Chain.one(&flipped, gpa, old.hover_control);
        try Chain.one(&flipped, gpa, new.hover_control);
    }
    if (old.active_control != new.active_control) {
        try Chain.one(&flipped, gpa, old.active_control);
        try Chain.one(&flipped, gpa, new.active_control);
    }
    if (old.focus != new.focus) {
        try Chain.one(&flipped, gpa, old.focus);
        try Chain.one(&flipped, gpa, new.focus);
        try Chain.diff(&flipped, gpa, old.focus, new.focus);
    } else if (old.focus_visible != new.focus_visible) try Chain.one(&flipped, gpa, new.focus);
    if (old.target != new.target) {
        try Chain.one(&flipped, gpa, old.target);
        try Chain.one(&flipped, gpa, new.target);
    }
    var seeds: std.ArrayList(Seed) = .empty;
    defer seeds.deinit(gpa);
    if (deps.reach != .none) {
        // (Descendants and siblings only from elements that can match a
        // compound holding a state pseudo-class left of a subject; the
        // element itself only when it can match a subject compound using
        // it: a press flips :active for every ancestor of the button, which
        // `.btn:active` doesn't restyle.)
        for (flipped.items) |n| {
            const rel = deps.reach == .relational and deps.relationalAffects(n);
            const focused = n == old.focus or n == new.focus;
            if (rel or focused or deps.ownAffects(n)) try seeds.append(gpa, .{ .node = n, .subtree = rel });
            if (!rel or !deps.siblings) continue;
            try seedSiblings(gpa, &seeds, n, deps.span);
        }
    }
    // The state inside :has(): the anchors above the elements it flips for,
    // when what their :has() finds changes.
    var check: StateCheck = .{ .f = .{ .state = mask }, .old = old, .new = new, .flipped = flipped.items };
    check.old.quirks = doc.mode == .quirks;
    check.new.quirks = doc.mode == .quirks;
    for (flipped.items) |n| try seedAnchors(gpa, &seeds, n, &deps, &check);
    return restyleSeedsFiltered(gpa, doc, sheets, ctx, prev, seeds.items, &deps, changed, false);
}

/// A change of the dynamic state from `old` to `new`, for which the
/// elements whose state flips are `flipped` (every other element matches
/// every state pseudo-class as before).
const StateCheck = struct {
    f: Feature,
    old: selector.State,
    new: selector.State,
    flipped: []const *Node,
};

/// Whether every :has() of compound `cp` that uses `sc.f` finds the same
/// for `anchor` in both states of `sc` (false: it may not). Blink
/// invalidates every anchor flagged as affected by a pseudo-class in :has()
/// (StyleEngine::InvalidateElementAffectedByHas, AffectedByPseudoInHas)
/// with what depends on it; this also leaves out the anchors whose :has()
/// finds the same, without walking their subtrees: for an argument of one
/// compound below the anchor (`:has(.card:hover)`), only the flipped
/// elements can match it differently, so when one of them matches it
/// before and one after, or none either time, the result is the same
/// (`.cards:has(.card:hover)` as the pointer moves from card to card).
fn hasStateUnchanged(cp: selector.Compound, sc: *const StateCheck, anchor: *Node) bool {
    for ([2][]const selector.PseudoClass{ cp.pseudos, cp.element_pseudos }) |list| for (list) |pc| switch (pc) {
        .has => |l| for (l) |rel| {
            if (selectorReach(rel.sel, sc.f) == .none) continue;
            if (rel.sel.compounds.len != 1 or hasUsage(rel.sel).reach != .none or !usesWithin(rel.sel, sc.f)) return false;
            if (rel.anchor_comb != .child and rel.anchor_comb != .descendant) return false;
            var before = false;
            var after = false;
            for (sc.flipped) |n| {
                const below = if (rel.anchor_comb == .child) n.parent == anchor else n != anchor and anchor.isInclusiveAncestorOf(n);
                if (!below) continue;
                if (!before) {
                    selector.state = sc.old;
                    before = selector.matches(rel.sel, n);
                }
                if (!after) {
                    selector.state = sc.new;
                    after = selector.matches(rel.sel, n);
                }
                if (before and after) break;
            }
            if (before != after) return false;
        },
        .not, .is, .where => |l| for (l) |c| {
            if (!anyHolder(c, sc.f)) continue;
            // (Anchored at the element only with one compound.)
            if (c.compounds.len != 1 or !hasStateUnchanged(c.compounds[0], sc, anchor)) return false;
        },
        .nth_child, .nth_last_child => |n| if (n.of) |l| for (l) |c| if (anyHolder(c, sc.f)) return false,
        else => {},
    };
    return true;
}

/// The seeds for the anchors of the :has() selectors using an input
/// (Dependents.has_entries) that changed on `el`: its ancestors that can
/// hold one, with their subtrees when the :has() is left of the subject,
/// and their later siblings' when a sibling combinator follows it. With
/// `check` (a change of the dynamic state), not the anchors whose :has()
/// finds the same as before.
fn seedAnchors(gpa: Allocator, seeds: *std.ArrayList(Seed), el: *Node, deps: *const Dependents, check: ?*const StateCheck) !void {
    if (deps.has == .none) return;
    const saved = selector.state;
    defer selector.state = saved;
    var anc: ?*Node = el.parent;
    while (anc) |x| : (anc = x.parent) if (x.isElement()) {
        for (deps.has_entries) |*he| {
            if (!he.anchors(x)) continue;
            if (check) |sc| if (he.cp) |cp| if (hasStateUnchanged(cp, sc, x)) continue;
            try seeds.append(gpa, .{ .node = x, .subtree = he.relational });
            if (he.after) {
                var sib = x.next_sibling;
                while (sib) |y| : (sib = y.next_sibling) if (y.isElement()) try seeds.append(gpa, .{ .node = y, .subtree = true });
            }
        }
    };
}

/// The styles after the form control state of `elements` changed
/// (checkedness, value): the elements, what selectors using :checked,
/// :placeholder-shown, validity and the like relate them to (descendants,
/// later siblings), and the ancestors anchoring a :has() using those. Null
/// when elements elsewhere could be affected.
pub fn restyleFormState(gpa: Allocator, doc: *dom.Document, sheets: []const *const Stylesheet, ctx: Context, prev: *const Styles, elements: []const *Node, changed: ?*std.ArrayList(*Node)) !?Styles {
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const deps = try dependentsOf(ctx, sheets, .{ .state = .{ .form = true } }, tmp.allocator());
    if (deps.reach == .outside) return null;
    var seeds: std.ArrayList(Seed) = .empty;
    defer seeds.deinit(gpa);
    for (elements) |el| {
        // (The element's own style can change through its validity and
        // the like even without selectors: always restyled.)
        const rel = deps.reach == .relational and deps.relationalAffects(el);
        try seeds.append(gpa, .{ .node = el, .subtree = rel });
        if (rel and deps.siblings) try seedSiblings(gpa, &seeds, el, deps.span);
        try seedAnchors(gpa, &seeds, el, &deps, null);
    }
    return restyleSeedsFiltered(gpa, doc, sheets, ctx, prev, seeds.items, &deps, changed, false);
}

/// The styles of a document of which only the subtrees under `roots`
/// can have changed (with every other element keeping its previous style,
/// as pointers into `prev`, which must outlive the result).
pub fn restyleRoots(gpa: Allocator, doc: *dom.Document, sheets: []const *const Stylesheet, ctx: Context, prev: *const Styles, roots: []const *Node) !?Styles {
    var seeds: std.ArrayList(Seed) = .empty;
    defer seeds.deinit(gpa);
    for (roots) |r| try seeds.append(gpa, .{ .node = r, .subtree = true });
    return restyleSeeds(gpa, doc, sheets, ctx, prev, seeds.items, null);
}

threadlocal var restyle_arena: ?*ChunkArena = null;
threadlocal var restyle_depth: u32 = 0;

/// The allocator for a restyle's temporaries: this thread's restyle arena
/// (`gpa` when restyles nest or it can't be made).
fn restyleScratch(gpa: Allocator) struct {
    allocator: Allocator,
    arena: ?*ChunkArena,

    fn done(sc: @This()) void {
        const ar = sc.arena orelse return;
        restyle_depth -= 1;
        ar.reset();
        ar.trimSpare(1 << 20);
    }
} {
    if (restyle_depth == 0) {
        const ar = restyle_arena orelse blk: {
            const n = std.heap.page_allocator.create(ChunkArena) catch return .{ .allocator = gpa, .arena = null };
            n.* = .{ .child = std.heap.page_allocator, .min_chunk = 64 * 1024 };
            restyle_arena = n;
            break :blk n;
        };
        restyle_depth += 1;
        return .{ .allocator = ar.allocator(), .arena = ar };
    }
    return .{ .allocator = gpa, .arena = null };
}

/// restyleSeeds' traversal state.
const Restyler = struct {
    c: *Cascader,
    prev: *const Styles,
    styles: *Styles,
    root_el: *Node,
    seeds: std.AutoHashMapUnmanaged(*Node, SeedFlags) = .empty,
    done: std.AutoHashMapUnmanaged(*Node, void) = .empty,
    changed: ?*std.ArrayList(*Node),
    gpa: Allocator,
    /// In subtrees whose matching can have changed: which elements can.
    deps: ?*const Dependents = null,
    /// Context.first_pass, with its container-dependent elements.
    first: ?*const Styles = null,
    first_deps: std.AutoHashMapUnmanaged(*Node, void) = .empty,

    /// Restyles `n` (`parent`: its parent's current style) if it is a seed,
    /// its parent's style changed or, in a subtree whose matching can have
    /// changed (`force`), it can match differently.
    fn visit(r: *Restyler, n: *Node, parent: ?*const ComputedStyle, force_in: bool, all_in: bool, parent_changed: bool) Allocator.Error!void {
        const seed = r.seeds.get(n);
        const seeded: ?bool = if (seed) |f| f.subtree else null;
        const all = all_in or (if (seed) |f| f.all else false);
        const rematch = seeded != null or parent_changed or all or (force_in and (r.deps == null or r.deps.?.affects(n)));
        if (!rematch) {
            // Unchanged; only descendants can be.
            try r.done.put(r.c.gpa, n, {});
            const own = r.styles.get(n) orelse return;
            var ch = n.first_child;
            while (ch) |x| : (ch = x.next_sibling) {
                if (!x.isElement()) continue;
                const sd = r.seeds.get(x);
                if (force_in or sd != null) try r.visit(x, own, force_in or (if (sd) |f| f.subtree else false), false, false);
            }
            return;
        }
        try r.done.put(r.c.gpa, n, {});
        const c = r.c;
        const old = r.prev.get(n);
        const old_pseudo = r.prev.pseudo.get(n);
        _ = try r.styles.pseudo.remove(c.arena, n);
        // (Styled from the animation cache: an unchanged style is `old`.)
        var ticked = false;
        const st = blk: {
            if (c.ctx.anim_cache) |ac| {
                // Only time moved on for this element (a seed of its own
                // in an animation frame's restyle): its cached base with
                // the animations at the new time.
                const time_only = ac.tick and seeded != null and !seeded.? and !all and !force_in and !parent_changed;
                if (time_only and r.first == null and n != r.root_el and old != null and old_pseudo == null) {
                    if (ac.get(n)) |e| {
                        ticked = true;
                        break :blk try c.tickAnimated(e, n, old.?);
                    }
                }
                // Computed in full: what's cached for it is out of date
                // (computeElement() caches it anew).
                if (ac.tick) ac.misses += 1;
                ac.drop(n);
                c.cache_node = if (r.first == null and n != r.root_el) n else null;
            }
            defer c.cache_node = null;
            break :blk (try r.firstPassStyle(n, parent)) orelse try c.computeElement(n, parent);
        };
        if (n == r.root_el) {
            r.styles.root_font_size = st.font_size;
            c.root_style = st;
        }
        const same = if (ticked) st == old.? else if (old) |o| styleEql(o, st) else false;
        const new_pseudo = r.styles.pseudo.get(n);
        const pseudo_same = pseudoEql(old_pseudo, new_pseudo);
        if (same) try r.styles.map.put(c.arena, n, old.?);
        if (pseudo_same) {
            if (old_pseudo) |op| try r.styles.pseudo.put(c.arena, n, op) else _ = try r.styles.pseudo.remove(c.arena, n);
        }
        if (!same or !pseudo_same) if (r.changed) |ch| try ch.append(r.gpa, n);
        if (same and n == r.root_el) c.root_style = old.?;
        // A changed root changes root-relative units everywhere.
        const force = force_in or (seeded orelse false) or (!same and n == r.root_el);
        // A changed root: everything (root-relative units).
        if (!same and n == r.root_el) r.deps = null;
        const final = r.styles.get(n).?;
        // (An animation's opacity and transform change nothing below the
        // element: a page fading in isn't styled again each frame, nor do the
        // memory that takes and the rebuild it brings on go with it.)
        const below = !same and !(old != null and !r.styles.inherits_own and diff_mod.differsOnlyInOwn(old.?, st));
        var ch = n.first_child;
        while (ch) |x| : (ch = x.next_sibling) {
            if (!x.isElement()) continue;
            const sd = r.seeds.get(x);
            if (force or all or below or sd != null) try r.visit(x, final, force or (if (sd) |f| f.subtree else false), all, below);
        }
    }

    /// The first-pass style of `n` (entered with its pseudo-element
    /// styles) when it is the one computeElement() would make.
    fn firstPassStyle(r: *Restyler, n: *Node, parent: ?*const ComputedStyle) !?*ComputedStyle {
        const f = r.first orelse return null;
        if (r.first_deps.contains(n)) return null;
        const fp = n.parent orelse return null;
        if (parent == null or f.get(fp) != parent) return null;
        const st = f.get(n) orelse return null;
        try r.styles.map.put(r.c.arena, n, st);
        if (f.pseudo.get(n)) |p| try r.styles.pseudo.put(r.c.arena, n, p);
        return st;
    }
};


fn styleEql(a: *const ComputedStyle, b: *const ComputedStyle) bool {
    if (a == b) return true;
    return @import("diff.zig").deepEql(ComputedStyle, a.*, b.*);
}

fn pseudoEql(a: ?*const PseudoStyles, b: ?*const PseudoStyles) bool {
    if (a == null or b == null) return a == null and b == null;
    inline for (std.meta.fields(PseudoStyles)) |f| {
        const x = @field(a.?.*, f.name);
        const y = @field(b.?.*, f.name);
        if ((x == null) != (y == null)) return false;
        if (x) |px| if (!styleEql(px, y.?)) return false;
    }
    return true;
}

/// The styles of a document of which only the seeds (see Seed) can match
/// differently: they are restyled, and below them elements whose parent's
/// style changed; an element whose new style equals its previous one keeps
/// the previous object. Every other element keeps its previous style
/// (pointers into `prev`, which must outlive the result). `changed`
/// receives the elements whose style or pseudo-element styles changed.
pub fn restyleSeeds(gpa: Allocator, doc: *dom.Document, sheets: []const *const Stylesheet, ctx: Context, prev: *const Styles, seeds: []const Seed, changed: ?*std.ArrayList(*Node)) !?Styles {
    return restyleSeedsFiltered(gpa, doc, sheets, ctx, prev, seeds, null, changed, false);
}

/// restyleSeeds() where in seeded subtrees only the elements `deps`
/// affects can match differently (null: all).
/// (`structure_changed`: nodes may have left the document since `prev`.)
fn restyleSeedsFiltered(gpa: Allocator, doc: *dom.Document, sheets: []const *const Stylesheet, ctx: Context, prev: *const Styles, seeds: []const Seed, deps: ?*const Dependents, changed: ?*std.ArrayList(*Node), structure_changed: bool) !?Styles {
    const root_el = doc.documentElement() orelse return null;
    var styles: Styles = .{ .arena = .init(gpa) };
    errdefer styles.deinit();
    const a = styles.arena.allocator();
    styles.map = try prev.map.clone(a);
    styles.pseudo = try prev.pseudo.clone(a);
    styles.root_font_size = prev.root_font_size;
    styles.keyframes = prev.keyframes;
    styles.font_faces = prev.font_faces;
    styles.counter_styles = prev.counter_styles;
    styles.share = prev.share;
    styles.subtree = prev.subtree;
    styles.inherits_own = prev.inherits_own;
    if (seeds.len == 0) {
        try keepDependents(gpa, doc, &styles, prev, &.{}, structure_changed);
        return styles;
    }
    const saved_state = selector.state;
    selector.state = ctx.state;
    selector.state.quirks = doc.mode == .quirks;
    defer selector.state = saved_state;
    // (The document and the state stay as they are for the restyle: what
    // :has() finds for an anchor holds for every element asking.)
    var has_cache: selector.HasCache = .{};
    const saved_has = selector.has_cache;
    selector.has_cache = &has_cache;
    defer selector.has_cache = saved_has;
    // (The cascader's temporaries: a per-thread arena kept between
    // restyles, instead of many small heap allocations.)
    var scratch = restyleScratch(gpa);
    defer scratch.done();
    var c: Cascader = .{
        .gpa = scratch.allocator,
        .arena = a,
        .styles = &styles,
        .sheets = sheets,
        .ctx = ctx,
        .quirks = doc.mode == .quirks,
        .link_color = bodyLinkColor(doc),
        .env = .{
            .width = ctx.viewport_width,
            .height = ctx.viewport_height,
            .resolution = ctx.device_pixel_ratio,
            .dark = ctx.prefers_dark,
            .reduced_motion = ctx.prefers_reduced_motion,
            .print = ctx.print,
            .font_size = ctx.settings.default_size,
        },
    };
    defer c.deinit();
    // Interning pays off for large restyles only: started after a few
    // styles (resolveInterned).
    var interner: Interner = .{ .slots = &.{} };
    defer if (interner.slots.len > 0) interner.deinit(c.gpa);
    c.lazy_interner = &interner;
    c.lazy_interner_slots = @min(doc.next_id * 2, 8192);
    try c.prepare();
    try c.buildIndex();
    const root_style = styles.get(root_el) orelse return null;
    c.root_style = root_style;
    c.root_line_height = switch (root_style.line_height) {
        .normal => root_style.font_size * 1.15,
        .number => |n| n * root_style.font_size,
        .px => |p| p,
    };
    // (Restyles share styles with the complete computation, not among
    // themselves: theirs may be dropped first.)
    if (prev.share) |sc| if (std.meta.eql(sc.inputs, c.shareInputs())) {
        c.base_share = sc;
    };
    var r: Restyler = .{ .c = &c, .prev = prev, .styles = &styles, .root_el = root_el, .changed = changed, .gpa = gpa, .deps = deps };
    // (Internal tables in the restyle's temporary memory.)
    const tmp = c.gpa;
    defer r.first_deps.deinit(tmp);
    if (ctx.first_pass) |fp| if (fp.container_dependent) |cd| {
        r.first = fp;
        try r.first_deps.ensureTotalCapacity(tmp, @intCast(cd.len));
        for (cd) |d| r.first_deps.putAssumeCapacity(d, {});
    };
    defer r.seeds.deinit(tmp);
    defer r.done.deinit(tmp);
    try r.seeds.ensureTotalCapacity(tmp, @intCast(seeds.len));
    for (seeds) |sd| {
        const gop = try r.seeds.getOrPut(tmp, sd.node);
        gop.value_ptr.* = if (gop.found_existing) .{ .subtree = gop.value_ptr.subtree or sd.subtree, .all = gop.value_ptr.all or sd.all } else .{ .subtree = sd.subtree, .all = sd.all };
    }
    // Shallowest first: a seed below another one is reached from it when
    // that one's style changes, or later with its unchanged parent's style.
    const order = try tmp.alloc(Seed, seeds.len);
    defer tmp.free(order);
    @memcpy(order, seeds);
    const Depth = struct {
        fn of(n: *Node) usize {
            var d: usize = 0;
            var x = n.parent;
            while (x) |p| : (x = p.parent) d += 1;
            return d;
        }
        fn lt(_: void, x: Seed, y: Seed) bool {
            return of(x.node) < of(y.node);
        }
    };
    std.mem.sort(Seed, order, {}, Depth.lt);
    for (order) |sd| {
        if (r.done.contains(sd.node)) continue;
        const parent: ?*const ComputedStyle = if (sd.node == root_el) null else if (sd.node.parent) |p| styles.get(p) else null;
        try r.visit(sd.node, parent, false, false, false);
    }
    try keepDependents(gpa, doc, &styles, prev, c.dependent.items, structure_changed);
    return styles;
}

/// The container-dependent elements of a restyle: the previous ones still
/// in the document and the ones found restyling (`found`).
fn keepDependents(gpa: Allocator, doc: *dom.Document, styles: *Styles, prev: *const Styles, found: []const *Node, structure_changed: bool) !void {
    const old = prev.container_dependent orelse return;
    if (!structure_changed and found.len == 0) {
        styles.container_dependent = old;
        return;
    }
    const a = styles.arena.allocator();
    // (`old` has no repeats; few are found.)
    var kept_deps: std.ArrayList(*Node) = .empty;
    try kept_deps.ensureTotalCapacity(a, old.len + found.len);
    const root = doc.root();
    for (old) |n| if (!structure_changed or root.isInclusiveAncestorOf(n)) kept_deps.appendAssumeCapacity(n);
    const base = kept_deps.items.len;
    if (found.len <= 16) {
        for (found) |n| if (std.mem.indexOfScalar(*Node, kept_deps.items, n) == null) kept_deps.appendAssumeCapacity(n);
    } else {
        var seen: std.AutoHashMapUnmanaged(*Node, void) = .empty;
        defer seen.deinit(gpa);
        for (kept_deps.items[0..base]) |n| try seen.put(gpa, n, {});
        for (found) |n| if (!(try seen.getOrPut(gpa, n)).found_existing) kept_deps.appendAssumeCapacity(n);
    }
    styles.container_dependent = kept_deps.items;
}

/// A change of the document's structure, made before restyling.
pub const Mutation = union(enum) {
    /// A node was inserted (with its descendants).
    inserted: *Node,
    /// A child of `parent` was removed.
    removed: *Node,
    /// The data of a text node changed.
    text: *Node,
};

/// The styles after the mutations `muts` (everything else as for `prev`):
/// inserted elements are styled, and their parents and siblings restyled
/// when selectors depend on structure (:empty, :nth-child() and the like,
/// sibling combinators; see restyleSeeds). Null when other elements could
/// be affected (:has()).
pub fn restyleMutations(gpa: Allocator, doc: *dom.Document, sheets: []const *const Stylesheet, ctx: Context, prev: *const Styles, muts: []const Mutation, changed: ?*std.ArrayList(*Node)) !?Styles {
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const deps = try dependentsOf(ctx, sheets, .structure, tmp.allocator());
    if (deps.reach == .outside) return null;
    var seeds: std.ArrayList(Seed) = .empty;
    defer seeds.deinit(gpa);
    const structural = deps.reach != .none;
    const relational = deps.reach == .relational;
    // The parents whose seeds are in (true: those of a node coming or going,
    // which include those of a text change). What follows from a mutation
    // beyond the node itself depends on its parent alone, and the document
    // is as it is for all of them: a parent whose children all came at once
    // (a list filled) is looked at once, not once for each of them.
    var parents: std.AutoHashMapUnmanaged(*Node, bool) = .empty;
    for (muts) |m| {
        const parent = switch (m) {
            .inserted => |n| blk: {
                if (n.isElement()) try seeds.append(gpa, .{ .node = n, .subtree = true, .all = true });
                break :blk n.parent;
            },
            .removed => |p| p,
            .text => |t| t.parent,
        } orelse continue;
        // Text matters only to :empty.
        if (m == .text and !deps.empty_used) continue;
        if (muts.len > 1) {
            const gop = try parents.getOrPut(tmp.allocator(), parent);
            if (gop.found_existing and (gop.value_ptr.* or m == .text)) continue;
            gop.value_ptr.* = m != .text;
        }
        // :has(): the ancestors (and with relational uses their subtrees).
        if (deps.has != .none) {
            var anc: ?*Node = parent;
            while (anc) |x| : (anc = x.parent) if (x.isElement()) {
                for (deps.has_entries) |*he| {
                    if (!he.anchors(x)) continue;
                    try seeds.append(gpa, .{ .node = x, .subtree = he.relational });
                    if (he.siblings or he.after) if (x.parent) |xp| {
                        var sib = if (he.siblings) xp.first_child else x.next_sibling;
                        while (sib) |y| : (sib = y.next_sibling) if (y.isElement() and y != x) try seeds.append(gpa, .{ .node = y, .subtree = he.relational or he.after });
                    };
                }
            };
        }
        if (!structural or !parent.isElement()) continue;
        // :empty of the parent, positions among the siblings.
        if (deps.empty_used or deps.affects(parent) or deps.subjectAffects(parent)) try seeds.append(gpa, .{ .node = parent, .subtree = false });
        if (relational and deps.empty_siblings) {
            var sib = parent.next_sibling;
            while (sib) |y| : (sib = y.next_sibling) if (y.isElement()) try seeds.append(gpa, .{ .node = y, .subtree = true });
        }
        if (m == .text) continue;
        // (Their descendants only when a selector depends on their
        // position left of its subject.)
        // (Only those a structural selector can match, or whose
        // descendants' can.)
        var ch = parent.first_child;
        while (ch) |x| : (ch = x.next_sibling) if (x.isElement()) {
            const sub = relational and deps.positionAffects(x);
            if (sub or deps.affects(x) or deps.subjectAffects(x)) try seeds.append(gpa, .{ .node = x, .subtree = sub });
        };
    }
    // (Text changes leave every node in the document.)
    const structure_changed = for (muts) |m| {
        if (m != .text) break true;
    } else false;
    return restyleSeedsFiltered(gpa, doc, sheets, ctx, prev, seeds.items, &deps, changed, structure_changed);
}

/// The styles after element `element`'s `attr` attribute changed, where
/// `attr` is "class", "style" or a data-* attribute (everything else as for
/// `prev`): the element is restyled (its style attribute's declarations
/// and the selectors using the attribute), and with relational selectors
/// using it its subtree and later siblings' subtrees (see restyleSeeds);
/// with the attribute inside :has(), the anchors above the element
/// (seedAnchors). Null when elements elsewhere could be affected (:has()
/// with sibling arguments or nested in :has(), :nth-last-child(of) or
/// @scope bounds using the attribute).
pub fn restyleAttribute(gpa: Allocator, doc: *dom.Document, sheets: []const *const Stylesheet, ctx: Context, prev: *const Styles, element: *Node, attr: []const u8, changed: ?*std.ArrayList(*Node)) !?Styles {
    return restyleAttributeFrom(gpa, doc, sheets, ctx, prev, element, attr, null, changed);
}

fn hasClassToken(value: []const u8, name: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, value, " \t\n\r\x0C");
    while (it.next()) |tok| if (std.mem.eql(u8, tok, name)) return true;
    return false;
}

/// restyleAttribute() knowing the attribute's value before the change
/// (`old`; null: unknown): see restyleAttributes().
pub fn restyleAttributeFrom(gpa: Allocator, doc: *dom.Document, sheets: []const *const Stylesheet, ctx: Context, prev: *const Styles, element: *Node, attr: []const u8, old: ?[]const u8, changed: ?*std.ArrayList(*Node)) !?Styles {
    return restyleAttributes(gpa, doc, sheets, ctx, prev, &.{.{ .element = element, .name = attr, .old = old }}, changed);
}

/// An attribute that changed on an element; `old`: its value before ("":
/// none), when known.
pub const AttrChange = struct { element: *Node, name: []const u8, old: ?[]const u8 = null };

/// The styles after the attribute changes `changes` (each as for
/// restyleAttribute()), in one restyle of what they reach together (the
/// document has all of them already: one after another they would each see
/// the same). A class attribute whose value before is known restyles what
/// the selectors naming the classes it gained or lost reach (and the
/// attribute selectors on it), as a browser's class invalidation sets do,
/// instead of what any class selector reaches: toggling `.on` on a tab
/// doesn't match the page under it again for every `.a .b` rule, and a
/// class no selector names restyles nothing.
pub fn restyleAttributes(gpa: Allocator, doc: *dom.Document, sheets: []const *const Stylesheet, ctx: Context, prev: *const Styles, changes: []const AttrChange, changed: ?*std.ArrayList(*Node)) !?Styles {
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const ta = tmp.allocator();
    var seeds: std.ArrayList(Seed) = .empty;
    defer seeds.deinit(gpa);
    // In forced subtrees: the elements any of the selectors found can match
    // (their subject keys together; each set of keys once).
    var filter: Dependents = .{ .reach = .relational };
    var keys: std.ArrayList(IndexKey) = .empty;
    var seen: std.ArrayList([*]const IndexKey) = .empty;
    var parts: std.ArrayList(Dependents) = .empty;
    for (changes) |ch| {
        parts.clearRetainingCapacity();
        const class_from: ?[]const u8 = if (std.mem.eql(u8, ch.name, "class")) ch.old else null;
        if (class_from) |was| {
            const now: []const u8 = if (ch.element.asElement()) |e| e.getAttribute("class") orelse "" else "";
            try parts.append(ta, try dependentsOf(ctx, sheets, .{ .attr_sel = "class" }, ta));
            for ([2][2][]const u8{ .{ was, now }, .{ now, was } }) |pair| {
                var it = std.mem.tokenizeAny(u8, pair[0], " \t\n\r\x0C");
                while (it.next()) |tok| {
                    if (hasClassToken(pair[1], tok)) continue;
                    try parts.append(ta, try dependentsOf(ctx, sheets, .{ .class = tok }, ta));
                }
            }
        } else try parts.append(ta, try dependentsOf(ctx, sheets, .{ .attr = ch.name }, ta));
        for (parts.items) |*d| {
            if (d.reach == .outside) return null;
            // (The element itself: its own declarations can follow from the
            // attribute, as the style attribute's do. A class name no
            // selector uses changes nothing: classes only matter through
            // selectors.)
            if (class_from == null or d.reach != .none) try seedsFor(gpa, &seeds, &.{ch.element}, d.*);
            // The attribute inside :has(): the anchors above the element.
            try seedAnchors(gpa, &seeds, ch.element, d, null);
            if (d.any) filter.any = true;
            if (d.keys.len == 0 or std.mem.indexOfScalar([*]const IndexKey, seen.items, d.keys.ptr) != null) continue;
            try seen.append(ta, d.keys.ptr);
            try keys.appendSlice(ta, d.keys);
        }
    }
    filter.keys = keys.items;
    return restyleSeedsFiltered(gpa, doc, sheets, ctx, prev, seeds.items, &filter, changed, false);
}
