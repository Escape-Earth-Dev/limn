//! The cascade's per-computation state (Cascader): its methods live in the
//! cascade_*.zig files by concern.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const v = @import("../css/values.zig");
const parser = @import("../css/parser.zig");
const CV = parser.ComponentValue;
const props = @import("../css/properties.zig");
const media = @import("../css/media.zig");
const computed = @import("computed.zig");
const stylesheet = @import("stylesheet.zig");
const ComputedStyle = computed.ComputedStyle;
const RareStyle = computed.RareStyle;
const Stylesheet = stylesheet.Stylesheet;
const Context = @import("cascade.zig").Context;
const Styles = @import("cascade.zig").Styles;
const Matched = @import("cascade.zig").Matched;
const Slot = @import("cascade.zig").Slot;
const AncestorFilter = @import("cascade_index.zig").AncestorFilter;
const Entry = @import("cascade_index.zig").Entry;
const SheetIndex = @import("cascade_index.zig").SheetIndex;
const ShareSlot = @import("cascade_share.zig").ShareSlot;
const ShareEntry = @import("cascade_share.zig").ShareEntry;
const ShareCache = @import("cascade_share.zig").ShareCache;
const ShareTable = @import("cascade_share.zig").ShareTable;
const Interner = @import("cascade_share.zig").Interner;
const SubstKey = @import("cascade_custom.zig").SubstKey;
const Cascaded = @import("cascade_custom.zig").Cascaded;

pub const Cascader = struct {
    gpa: Allocator,
    arena: Allocator,
    /// Full computations: styles interned by content (see Interner)...
    interner: ?*Interner = null,
    /// ... resolved here first (per worker).
    // zlinter-disable-next-line no_undefined - scratch: the cascade writes it whole before each read
    tmp_buf: ComputedStyle = undefined,
    /// The rare part of the style being resolved (or animated): see
    /// ComputedStyle.ownRare(). Kept by keepRare().
    // zlinter-disable-next-line no_undefined - scratch: written whole before each read (see ComputedStyle.ownRare)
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
    // zlinter-disable-next-line no_undefined - set together with cell_hint_table, read only while that is set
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

    // The methods by concern, in the cascade_*.zig files.
    pub const computeParallel = @import("cascade_parallel.zig").computeParallel;
    pub const computeChildren = @import("cascade_parallel.zig").computeChildren;
    pub const mediaOk = @import("cascade_match.zig").mediaOk;
    pub const containerOk = @import("cascade_match.zig").containerOk;
    pub const collect = @import("cascade_match.zig").collect;
    pub const buildIndex = @import("cascade_match.zig").buildIndex;
    pub const matchedDeclares = @import("cascade_match.zig").matchedDeclares;
    pub const buildSlots = @import("cascade_match.zig").buildSlots;
    pub const computeElement = @import("cascade_match.zig").computeElement;
    pub const noteSubtree = @import("cascade_match.zig").noteSubtree;
    pub const findWinner = @import("cascade_match.zig").findWinner;
    pub const winners = @import("cascade_match.zig").winners;
    pub const computeCustoms = @import("cascade_custom.zig").computeCustoms;
    pub const resolveCustom = @import("cascade_custom.zig").resolveCustom;
    pub const cascaded = @import("cascade_custom.zig").cascaded;
    pub const substituteValue = @import("cascade_custom.zig").substituteValue;
    pub const substituteValueUncached = @import("cascade_custom.zig").substituteValueUncached;
    pub const containerSize = @import("cascade_custom.zig").containerSize;
    pub const shareFlags = @import("cascade_share.zig").shareFlags;
    pub const shareKey = @import("cascade_share.zig").shareKey;
    pub const shareKeyFlags = @import("cascade_share.zig").shareKeyFlags;
    pub const sharedPseudo = @import("cascade_share.zig").sharedPseudo;
    pub const sharedStyle = @import("cascade_share.zig").sharedStyle;
    pub const findShared = @import("cascade_share.zig").findShared;
    pub const rememberShared = @import("cascade_share.zig").rememberShared;
    pub const shareInputs = @import("cascade_share.zig").shareInputs;
    pub const keepShares = @import("cascade_share.zig").keepShares;
    pub const resolveInterned = @import("cascade_share.zig").resolveInterned;
    pub const keepRare = @import("cascade_share.zig").keepRare;
    pub const resolve = @import("cascade_resolve.zig").resolve;
    pub const fixUps = @import("cascade_resolve.zig").fixUps;
    pub const findKeyframes = @import("cascade_animation.zig").findKeyframes;
    pub const applyAnimations = @import("cascade_animation.zig").applyAnimations;
    pub const cacheAnimated = @import("cascade_animation.zig").cacheAnimated;
    pub const cacheTrack = @import("cascade_animation.zig").cacheTrack;
    pub const tickAnimated = @import("cascade_animation.zig").tickAnimated;
    pub const animateProperty = @import("cascade_animation.zig").animateProperty;
    pub const keyframeValue = @import("cascade_animation.zig").keyframeValue;
    pub const computeOne = @import("cascade_resolve.zig").computeOne;

    pub fn markDependent(c: *Cascader, node: *Node) !void {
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
    pub fn registeredInitial(c: *const Cascader, name: []const u8) ?[]const CV {
        const r = c.findRegistered(name) orelse return null;
        const init = r.initial orelse return null;
        return parser.trimWs(init);
    }

    pub fn nonInheriting(c: *const Cascader, name: []const u8) bool {
        const r = c.findRegistered(name) orelse return false;
        return !r.inherits;
    }

    pub fn deinit(c: *Cascader) void {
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
    pub fn prepare(c: *Cascader) !void {
        var names: std.ArrayList([]const u8) = .empty;
        errdefer names.deinit(c.arena);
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
        const rec = struct {
            fn visit(all: []const []const u8, r: []u32, nx: *u32, prefix: []const u8) void {
                for (all, 0..) |n, i| {
                    const parent_end = std.mem.findScalarLast(u8, n, '.');
                    const parent = if (parent_end) |e| n[0..e] else "";
                    if (!std.mem.eql(u8, parent, prefix)) continue;
                    visit(all, r, nx, n);
                    r[i] = nx.*;
                    nx.* += 1;
                }
            }
        };
        rec.visit(names.items, ranks, &next, "");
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
        errdefer kf.deinit(c.arena);
        var ff: std.ArrayList(stylesheet.FontFace) = .empty;
        errdefer ff.deinit(c.arena);
        var cs: std.ArrayList(stylesheet.CounterStyle) = .empty;
        errdefer cs.deinit(c.arena);
        var reg: std.ArrayList(stylesheet.RegisteredProperty) = .empty;
        errdefer reg.deinit(c.arena);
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
    pub fn styleOf(c: *const Cascader, n: *Node) ?*ComputedStyle {
        if (c.styles.get(n)) |st| return st;
        if (c.shared) |sh| return sh.get(n);
        return null;
    }
};
