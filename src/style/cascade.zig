//! The cascade: matches rules against elements, orders declarations
//! (origin, importance, layers, specificity, order), substitutes custom
//! properties and computes the final `ComputedStyle` for every element.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ChunkArena = @import("../chunk_arena.zig").ChunkArena;
const dom = @import("../dom.zig");
const Node = dom.Node;
const selector = @import("../css/selector.zig");
const props = @import("../css/properties.zig");
const computed = @import("computed.zig");
const stylesheet = @import("stylesheet.zig");
const text_mod = @import("../text.zig");
const ComputedStyle = computed.ComputedStyle;
const NodeMap = @import("node_map.zig").NodeMap;
const anim_cache = @import("anim_cache.zig");
pub const AnimCache = anim_cache.AnimCache;

pub const Origin = stylesheet.Origin;
pub const Stylesheet = stylesheet.Stylesheet;

const Cascader = @import("cascader.zig").Cascader;
const AncestorFilter = @import("cascade_index.zig").AncestorFilter;
const SheetIndex = @import("cascade_index.zig").SheetIndex;
const buildSheetIndex = @import("cascade_index.zig").buildSheetIndex;
const ShareCache = @import("cascade_share.zig").ShareCache;
const ShareTable = @import("cascade_share.zig").ShareTable;
const Interner = @import("cascade_share.zig").Interner;
const bodyLinkColor = @import("cascade_hints.zig").bodyLinkColor;
const StateMask = @import("cascade_dependents.zig").StateMask;
const Dependents = @import("cascade_dependents.zig").Dependents;
const featureDependents = @import("cascade_dependents.zig").featureDependents;

// Declared with the code that uses them.
pub const subtree_flags = @import("cascade_match.zig").subtree_flags;
pub const top_layer_attr = @import("cascade_dependents.zig").top_layer_attr;
pub const Seed = @import("cascade_restyle.zig").Seed;
pub const RestyleInputs = @import("cascade_restyle.zig").RestyleInputs;
pub const Mutation = @import("cascade_restyle.zig").Mutation;
pub const AttrChange = @import("cascade_restyle.zig").AttrChange;
pub const restyleState = @import("cascade_restyle.zig").restyleState;
pub const restyleFormState = @import("cascade_restyle.zig").restyleFormState;
pub const restyleSeeds = @import("cascade_restyle.zig").restyleSeeds;
pub const restyleMutations = @import("cascade_restyle.zig").restyleMutations;
pub const restyleAttribute = @import("cascade_restyle.zig").restyleAttribute;
pub const restyleAttributeFrom = @import("cascade_restyle.zig").restyleAttributeFrom;
pub const restyleAttributes = @import("cascade_restyle.zig").restyleAttributes;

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

    pub fn matches(ri: *const RuleIndex, sheets: []const *const Stylesheet) bool {
        return ri.sheets.ptr == sheets.ptr and ri.sheets.len == sheets.len;
    }

    pub fn attrDeps(ri: *RuleIndex, attr: []const u8) !Dependents {
        if (ri.attr_deps.get(attr)) |d| return d;
        const a = ri.arena.allocator();
        const d = try featureDependents(a, ri.sheets, .{ .attr = attr });
        try ri.attr_deps.put(a, try a.dupe(u8, attr), d);
        return d;
    }

    /// The dependents of one class name (kept for the names an application
    /// toggles; computed into `tmp` once there are very many).
    pub fn classDeps(ri: *RuleIndex, name: []const u8, tmp: Allocator) !Dependents {
        if (ri.class_deps.get(name)) |d| return d;
        if (ri.class_deps.count() >= 4096) return featureDependents(tmp, ri.sheets, .{ .class = name });
        const a = ri.arena.allocator();
        const d = try featureDependents(a, ri.sheets, .{ .class = name });
        try ri.class_deps.put(a, try a.dupe(u8, name), d);
        return d;
    }

    pub fn attrSelDeps(ri: *RuleIndex, attr: []const u8) !Dependents {
        if (ri.attr_sel_deps.get(attr)) |d| return d;
        const a = ri.arena.allocator();
        const d = try featureDependents(a, ri.sheets, .{ .attr_sel = attr });
        try ri.attr_sel_deps.put(a, try a.dupe(u8, attr), d);
        return d;
    }

    pub fn structureDeps(ri: *RuleIndex) !Dependents {
        if (ri.structure_deps) |d| return d;
        const d = try featureDependents(ri.arena.allocator(), ri.sheets, .structure);
        ri.structure_deps = d;
        return d;
    }

    pub fn stateDeps(ri: *RuleIndex, mask: StateMask) !Dependents {
        const k: u5 = @bitCast(mask);
        if (ri.state_deps[k]) |d| return d;
        const d = try featureDependents(ri.arena.allocator(), ri.sheets, .{ .state = mask });
        ri.state_deps[k] = d;
        return d;
    }
};

const ContainerSizes = struct {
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
    /// layout's builder skips (subtree_flags; shared with restyles, which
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

pub const initial_style: ComputedStyle = .{};

pub const Band = enum(u8) {
    ua_normal = 0,
    hints = 1,
    author_normal = 2,
    animation = 3,
    author_important = 4,
    ua_important = 5,
};

pub const Matched = struct {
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
pub const Slot = struct {
    m: u32,
    important: bool,
    band: Band,
    layer: u32,
};

pub const Winner = struct {
    decl: *const props.Declaration,
    slot: u32,
};

/// Debugging: wraps the allocator full computations allocate styles with.
// zlinter-disable-next-line no_global_vars - memory-profiling hook the harness sets around a computation (limn memstat)
pub var debugWrap: ?*const fn (Allocator) Allocator = null;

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
        .arena = if (debugWrap) |w| w(styles.arena.allocator()) else styles.arena.allocator(),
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

fn hasToken(list: []const u8, tok: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, list, " \t\n\r\x0C");
    while (it.next()) |t| if (std.ascii.eqlIgnoreCase(t, tok)) return true;
    return false;
}
