//! Incremental restyling: the styles after a change of state, attributes or
//! structure, restyling only the elements whose matching can change.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ChunkArena = @import("../chunk_arena.zig").ChunkArena;
const dom = @import("../dom.zig");
const Node = dom.Node;
const selector = @import("../css/selector.zig");
const computed = @import("computed.zig");
const stylesheet = @import("stylesheet.zig");
const ComputedStyle = computed.ComputedStyle;
const diff_mod = @import("diff.zig");
const Stylesheet = stylesheet.Stylesheet;
const Context = @import("cascade.zig").Context;
const PseudoStyles = @import("cascade.zig").PseudoStyles;
const Styles = @import("cascade.zig").Styles;
const Cascader = @import("cascader.zig").Cascader;
const IndexKey = @import("cascade_index.zig").IndexKey;
const Interner = @import("cascade_share.zig").Interner;
const bodyLinkColor = @import("cascade_hints.zig").bodyLinkColor;
const ancestorOrSelf = @import("cascade_dependents.zig").ancestorOrSelf;
const Feature = @import("cascade_dependents.zig").Feature;
const StateMask = @import("cascade_dependents.zig").StateMask;
const anyHolder = @import("cascade_dependents.zig").anyHolder;
const usesWithin = @import("cascade_dependents.zig").usesWithin;
const selectorReach = @import("cascade_dependents.zig").selectorReach;
const Dependents = @import("cascade_dependents.zig").Dependents;
const hasUsage = @import("cascade_dependents.zig").hasUsage;
const featureDependents = @import("cascade_dependents.zig").featureDependents;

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
pub const all_siblings: u32 = std.math.maxInt(u32);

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

/// The styles after the dynamic state changes from `old` to `ctx.state`
/// (all other inputs equal to those of `prev`): only elements whose
/// :hover, :active, :focus, :focus-visible, :focus-within or :target state
/// flips can match differently (see restyleSeeds), and with one inside
/// :has() the anchors above them (seedAnchors). Null when that doesn't
/// hold (a state pseudo-class inside a :has() whose anchors aren't
/// ancestors: sibling arguments, :has() nested in :has(); see
/// hasFollowed()).
pub fn restyleState(in: RestyleInputs, prev: *const Styles, old: selector.State, changed: ?*std.ArrayList(*Node)) !?Styles {
    const gpa = in.gpa;
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const new = in.ctx.state;
    // (Only the families whose state changed.)
    const mask: StateMask = .{
        .hover = old.hover != new.hover or old.hover_control != new.hover_control,
        .active = old.active != new.active or old.active_control != new.active_control,
        .focus = old.focus != new.focus or old.focus_visible != new.focus_visible,
        .target = old.target != new.target,
    };
    const deps = try dependentsOf(in.ctx, in.sheets, .{ .state = mask }, tmp.allocator());
    if (deps.reach == .outside) return null;
    // Elements whose state flips.
    var flipped: std.ArrayList(*Node) = .empty;
    defer flipped.deinit(gpa);
    // (:hover, :active and :focus-within hold for ancestors too.)
    const chain = struct {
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
    try chain.diff(&flipped, gpa, old.hover, new.hover);
    try chain.diff(&flipped, gpa, old.active, new.active);
    if (old.hover_control != new.hover_control) {
        try chain.one(&flipped, gpa, old.hover_control);
        try chain.one(&flipped, gpa, new.hover_control);
    }
    if (old.active_control != new.active_control) {
        try chain.one(&flipped, gpa, old.active_control);
        try chain.one(&flipped, gpa, new.active_control);
    }
    if (old.focus != new.focus) {
        try chain.one(&flipped, gpa, old.focus);
        try chain.one(&flipped, gpa, new.focus);
        try chain.diff(&flipped, gpa, old.focus, new.focus);
    } else if (old.focus_visible != new.focus_visible) try chain.one(&flipped, gpa, new.focus);
    if (old.target != new.target) {
        try chain.one(&flipped, gpa, old.target);
        try chain.one(&flipped, gpa, new.target);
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
    check.old.quirks = in.doc.mode == .quirks;
    check.new.quirks = in.doc.mode == .quirks;
    for (flipped.items) |n| try seedAnchors(gpa, &seeds, n, &deps, &check);
    return restyleSeedsFiltered(in, prev, seeds.items, &deps, changed, false);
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
        .has => |l| rels: for (l) |rel| {
            if (selectorReach(rel.sel, sc.f) == .none) continue :rels;
            if (rel.sel.compounds.len != 1 or hasUsage(rel.sel).reach != .none or !usesWithin(rel.sel, sc.f)) return false;
            if (rel.anchor_comb != .child and rel.anchor_comb != .descendant) return false;
            var before = false;
            var after = false;
            flipped: for (sc.flipped) |n| {
                const below = if (rel.anchor_comb == .child) n.parent == anchor else n != anchor and anchor.isInclusiveAncestorOf(n);
                if (!below) continue :flipped;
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
        .not, .is, .where => |l| sels: for (l) |c| {
            if (!anyHolder(c, sc.f)) continue :sels;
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
        entries: for (deps.has_entries) |*he| {
            if (!he.anchors(x)) continue :entries;
            if (check) |sc| if (he.cp) |cp| if (hasStateUnchanged(cp, sc, x)) continue :entries;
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
pub fn restyleFormState(in: RestyleInputs, prev: *const Styles, elements: []const *Node, changed: ?*std.ArrayList(*Node)) !?Styles {
    const gpa = in.gpa;
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const deps = try dependentsOf(in.ctx, in.sheets, .{ .state = .{ .form = true } }, tmp.allocator());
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
    return restyleSeedsFiltered(in, prev, seeds.items, &deps, changed, false);
}

// zlinter-disable-next-line no_global_vars - this thread's restyle arena, kept between restyles (see restyleScratch)
threadlocal var restyle_arena: ?*ChunkArena = null;
// zlinter-disable-next-line no_global_vars - nesting depth of restyles on this thread using restyle_arena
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
            // zlinter-disable-next-line no_hidden_allocations - the arena outlives every caller's allocator (kept for the thread), so it takes pages directly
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

pub fn styleEql(a: *const ComputedStyle, b: *const ComputedStyle) bool {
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
pub fn restyleSeeds(in: RestyleInputs, prev: *const Styles, seeds: []const Seed, changed: ?*std.ArrayList(*Node)) !?Styles {
    return restyleSeedsFiltered(in, prev, seeds, null, changed, false);
}

/// restyleSeeds() where in seeded subtrees only the elements `deps`
/// affects can match differently (null: all).
/// (`structure_changed`: nodes may have left the document since `prev`.)
fn restyleSeedsFiltered(in: RestyleInputs, prev: *const Styles, seeds: []const Seed, deps: ?*const Dependents, changed: ?*std.ArrayList(*Node), structure_changed: bool) !?Styles {
    const gpa = in.gpa;
    const root_el = in.doc.documentElement() orelse return null;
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
        try keepDependents(gpa, in.doc, &styles, prev, &.{}, structure_changed);
        return styles;
    }
    const saved_state = selector.state;
    selector.state = in.ctx.state;
    selector.state.quirks = in.doc.mode == .quirks;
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
        .sheets = in.sheets,
        .ctx = in.ctx,
        .quirks = in.doc.mode == .quirks,
        .link_color = bodyLinkColor(in.doc),
        .env = .{
            .width = in.ctx.viewport_width,
            .height = in.ctx.viewport_height,
            .resolution = in.ctx.device_pixel_ratio,
            .dark = in.ctx.prefers_dark,
            .reduced_motion = in.ctx.prefers_reduced_motion,
            .print = in.ctx.print,
            .font_size = in.ctx.settings.default_size,
        },
    };
    defer c.deinit();
    // Interning pays off for large restyles only: started after a few
    // styles (resolveInterned).
    var interner: Interner = .{ .slots = &.{} };
    defer if (interner.slots.len > 0) interner.deinit(c.gpa);
    c.lazy_interner = &interner;
    c.lazy_interner_slots = @min(in.doc.next_id * 2, 8192);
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
    if (in.ctx.first_pass) |fp| if (fp.container_dependent) |cd| {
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
    const depth = struct {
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
    std.mem.sort(Seed, order, {}, depth.lt);
    for (order) |sd| {
        if (r.done.contains(sd.node)) continue;
        const parent: ?*const ComputedStyle = if (sd.node == root_el) null else if (sd.node.parent) |p| styles.get(p) else null;
        try r.visit(sd.node, parent, false, false, false);
    }
    try keepDependents(gpa, in.doc, &styles, prev, c.dependent.items, structure_changed);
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
    errdefer kept_deps.deinit(a);
    try kept_deps.ensureTotalCapacity(a, old.len + found.len);
    const root = doc.root();
    for (old) |n| if (!structure_changed or root.isInclusiveAncestorOf(n)) kept_deps.appendAssumeCapacity(n);
    const base = kept_deps.items.len;
    if (found.len <= 16) {
        for (found) |n| if (std.mem.findScalar(*Node, kept_deps.items, n) == null) kept_deps.appendAssumeCapacity(n);
    } else {
        var seen: std.AutoHashMapUnmanaged(*Node, void) = .empty;
        defer seen.deinit(gpa);
        for (kept_deps.items[0..base]) |n| try seen.put(gpa, n, {});
        for (found) |n| if (!(try seen.getOrPut(gpa, n)).found_existing) kept_deps.appendAssumeCapacity(n);
    }
    styles.container_dependent = kept_deps.items;
}

/// What a restyle reads besides the previous styles.
pub const RestyleInputs = struct {
    gpa: Allocator,
    doc: *dom.Document,
    sheets: []const *const Stylesheet,
    ctx: Context,
};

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
pub fn restyleMutations(in: RestyleInputs, prev: *const Styles, muts: []const Mutation, changed: ?*std.ArrayList(*Node)) !?Styles {
    const gpa = in.gpa;
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const deps = try dependentsOf(in.ctx, in.sheets, .structure, tmp.allocator());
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
    errdefer parents.deinit(tmp.allocator());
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
                entries: for (deps.has_entries) |*he| {
                    if (!he.anchors(x)) continue :entries;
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
    return restyleSeedsFiltered(in, prev, seeds.items, &deps, changed, structure_changed);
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
pub fn restyleAttribute(in: RestyleInputs, prev: *const Styles, element: *Node, attr: []const u8, changed: ?*std.ArrayList(*Node)) !?Styles {
    return restyleAttributeFrom(in, prev, element, attr, null, changed);
}

fn hasClassToken(value: []const u8, name: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, value, " \t\n\r\x0C");
    while (it.next()) |tok| if (std.mem.eql(u8, tok, name)) return true;
    return false;
}

/// restyleAttribute() knowing the attribute's value before the change
/// (`old`; null: unknown): see restyleAttributes().
pub fn restyleAttributeFrom(in: RestyleInputs, prev: *const Styles, element: *Node, attr: []const u8, old: ?[]const u8, changed: ?*std.ArrayList(*Node)) !?Styles {
    return restyleAttributes(in, prev, &.{.{ .element = element, .name = attr, .old = old }}, changed);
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
pub fn restyleAttributes(in: RestyleInputs, prev: *const Styles, changes: []const AttrChange, changed: ?*std.ArrayList(*Node)) !?Styles {
    const gpa = in.gpa;
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const ta = tmp.allocator();
    var seeds: std.ArrayList(Seed) = .empty;
    defer seeds.deinit(gpa);
    // In forced subtrees: the elements any of the selectors found can match
    // (their subject keys together; each set of keys once).
    var filter: Dependents = .{ .reach = .relational };
    var keys: std.ArrayList(IndexKey) = .empty;
    errdefer keys.deinit(ta);
    var seen: std.ArrayList([*]const IndexKey) = .empty;
    errdefer seen.deinit(ta);
    var parts: std.ArrayList(Dependents) = .empty;
    errdefer parts.deinit(ta);
    for (changes) |ch| {
        parts.clearRetainingCapacity();
        const class_from: ?[]const u8 = if (std.mem.eql(u8, ch.name, "class")) ch.old else null;
        if (class_from) |was| {
            const now: []const u8 = if (ch.element.asElement()) |e| e.getAttribute("class") orelse "" else "";
            try parts.append(ta, try dependentsOf(in.ctx, in.sheets, .{ .attr_sel = "class" }, ta));
            for ([2][2][]const u8{ .{ was, now }, .{ now, was } }) |pair| {
                var it = std.mem.tokenizeAny(u8, pair[0], " \t\n\r\x0C");
                tokens: while (it.next()) |tok| {
                    if (hasClassToken(pair[1], tok)) continue :tokens;
                    try parts.append(ta, try dependentsOf(in.ctx, in.sheets, .{ .class = tok }, ta));
                }
            }
        } else try parts.append(ta, try dependentsOf(in.ctx, in.sheets, .{ .attr = ch.name }, ta));
        found: for (parts.items) |*d| {
            if (d.reach == .outside) return null;
            // (The element itself: its own declarations can follow from the
            // attribute, as the style attribute's do. A class name no
            // selector uses changes nothing: classes only matter through
            // selectors.)
            if (class_from == null or d.reach != .none) try seedsFor(gpa, &seeds, &.{ch.element}, d.*);
            // The attribute inside :has(): the anchors above the element.
            try seedAnchors(gpa, &seeds, ch.element, d, null);
            if (d.any) filter.any = true;
            if (d.keys.len == 0 or std.mem.findScalar([*]const IndexKey, seen.items, d.keys.ptr) != null) continue :found;
            try seen.append(ta, d.keys.ptr);
            try keys.appendSlice(ta, d.keys);
        }
    }
    filter.keys = keys.items;
    return restyleSeedsFiltered(in, prev, seeds.items, &filter, changed, false);
}
