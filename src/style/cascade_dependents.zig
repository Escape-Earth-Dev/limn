//! What selectors depend on: how far a change of an attribute, class, state
//! or the document's structure can change matching (invalidation sets).

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const selector = @import("../css/selector.zig");
const stylesheet = @import("stylesheet.zig");
const Stylesheet = stylesheet.Stylesheet;
const IndexKey = @import("cascade_index.zig").IndexKey;
const indexKeys = @import("cascade_index.zig").indexKeys;
const compoundKeys = @import("cascade_index.zig").compoundKeys;
const all_siblings = @import("cascade_restyle.zig").all_siblings;

/// Whether :hover or :active is used inside a :has() argument (then a
/// hover change can restyle ancestors and earlier siblings).
pub fn ancestorOrSelf(a: *Node, of: ?*Node) bool {
    var x = of;
    while (x) |n| : (x = n.parent) if (n == a) return true;
    return false;
}

/// What a selector input (an attribute, the :hover state) can change when
/// it changes on an element, from least to most.
const Reach = enum(u8) {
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

pub const Feature = union(enum) {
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
pub fn anyHolder(sel: selector.Complex, f: Feature) bool {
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

pub fn usesWithin(sel: selector.Complex, f: Feature) bool {
    for (sel.compounds) |cp| for ([2][]const selector.PseudoClass{ cp.pseudos, cp.element_pseudos }) |list| for (list) |pc| switch (pc) {
        .not, .is, .where => |l| sels: for (l) |c| {
            if (selectorReach(c, f) == .none) continue :sels;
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
pub fn selectorReach(sel: selector.Complex, f: Feature) Reach {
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
    for ([2][]const selector.PseudoClass{ cp.pseudos, cp.element_pseudos }) |list| pcs: for (list) |pc| switch (pc) {
        // :has() depends on the descendants or siblings of its anchor.
        .has => |l| {
            // Structure: see hasUsage(); tracked features: has_entries.
            if (f == .structure) continue :pcs;
            rels: for (l) |rel| if (selectorReach(rel.sel, f) != .none) {
                if (hasTracked(f) and hasFollowed(rel, f)) continue :rels;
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
    subj_tags: std.EnumSet(dom.Tag) = .empty,
    subj_any: bool = false,

    pub fn subjectAffects(d: *const Dependents, n: *Node) bool {
        if (d.subj_any) return true;
        const e = n.asElement() orelse return false;
        if (e.namespace == .html and e.tag != .unknown and d.subj_tags.contains(e.tag)) return true;
        for (d.subj_keys) |k| if (elementHasKey(n, k)) return true;
        return false;
    }

    pub fn affects(d: *const Dependents, n: *Node) bool {
        if (d.any) return true;
        for (d.keys) |k| if (elementHasKey(n, k)) return true;
        return false;
    }

    /// Whether the descendants of `n` can match differently when its
    /// position among its siblings changes.
    pub fn relationalAffects(d: *const Dependents, n: *Node) bool {
        if (d.rel_any) return true;
        for (d.rel_keys) |k| if (elementHasKey(n, k)) return true;
        return false;
    }

    /// Whether the matching of `n` itself can change when its state flips.
    pub fn ownAffects(d: *const Dependents, n: *Node) bool {
        if (!d.own_known or d.own_any) return true;
        for (d.own_keys) |k| if (elementHasKey(n, k)) return true;
        return false;
    }

    pub fn positionAffects(d: *const Dependents, n: *Node) bool {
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

    pub fn anchors(e: *const HasEntry, n: *Node) bool {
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

pub fn hasUsage(sel: selector.Complex) HasUsage {
    var u: HasUsage = .{};
    for (sel.compounds, 0..) |cp, i| {
        for ([2][]const selector.PseudoClass{ cp.pseudos, cp.element_pseudos }) |list| for (list) |pc| switch (pc) {
            .has => |l| for (l) |rel| {
                if (rel.anchor_comb == .next_sibling or rel.anchor_comb == .subsequent_sibling) return .{ .reach = .outside };
                if (hasUsage(rel.sel).reach != .none) return .{ .reach = .outside };
                u.reach = reachMax(u.reach, if (i == 0) .subject else .relational);
            },
            .not, .is, .where => |l| sels: for (l) |c| {
                const x = hasUsage(c);
                if (x.reach == .outside) return x;
                if (x.reach == .none) continue :sels;
                u.reach = reachMax(u.reach, if (i == 0 and x.reach == .subject) .subject else .relational);
                u.nested = true;
                u.siblings = u.siblings or x.siblings;
            },
            .nth_child, .nth_last_child => |n| if (n.of) |l| sels: for (l) |c| {
                const x = hasUsage(c);
                if (x.reach == .outside) return x;
                if (x.reach == .none) continue :sels;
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

pub fn featureDependents(a: Allocator, sheets: []const *const Stylesheet, f: Feature) !Dependents {
    var d: Dependents = .{ .reach = featureReach(sheets, f) };
    var keys: std.ArrayList(IndexKey) = .empty;
    errdefer keys.deinit(a);
    var entries: std.ArrayList(HasEntry) = .empty;
    errdefer entries.deinit(a);
    if (f == .structure and d.reach != .outside) {
        if (try structureHasEntries(a, sheets, &d, &keys, &entries)) return .{ .reach = .outside };
    }
    if (hasTracked(f) and d.reach != .outside) try trackedHasEntries(a, sheets, f, &d, &keys, &entries);
    d.has_entries = entries.items;
    if (f == .structure) {
        try subjectPositionalKeys(a, sheets, &d);
        noteEmptyUsed(sheets, &d);
    }
    if (f == .structure and d.reach == .relational) try positionKeys(a, sheets, &d);
    if (f == .state and d.reach != .outside) try stateOwnKeys(a, sheets, f, &d);
    if (f == .state and d.reach == .relational) try stateRelationalKeys(a, sheets, f, &d);
    if (d.reach != .relational) {
        d.keys = keys.items;
        return d;
    }
    try relationalKeys(a, sheets, f, &d, &keys);
    d.keys = keys.items;
    return d;
}

/// featureDependents() for structure: the compounds holding :has() (in
/// `entries`) and the keys of the selectors using it relationally. True:
/// a use reaches outside (the dependents are unknown).
fn structureHasEntries(a: Allocator, sheets: []const *const Stylesheet, d: *Dependents, keys: *std.ArrayList(IndexKey), entries: *std.ArrayList(HasEntry)) !bool {
    for (sheets) |sh| for (sh.rules) |rule| {
        sels: for (rule.selectors) |sel| {
            const hu = hasUsage(sel);
            const h = hu.reach;
            if (h == .outside) return true;
            if (h == .none) continue :sels;
            d.has = reachMax(d.has, h);
            if (h == .relational) {
                const mark = keys.items.len;
                if (!try indexKeys(sel, keys, a)) {
                    keys.shrinkRetainingCapacity(mark);
                    d.any = true;
                }
            }
            // The compounds holding :has().
            compounds: for (sel.compounds, 0..) |cp, i| {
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
                if (!holds) continue :compounds;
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
            for (sc.root) |sel| if (hasUsage(sel).reach != .none) return true;
            for (sc.limit) |sel| if (hasUsage(sel).reach != .none) return true;
        }
    };
    return false;
}

/// featureDependents() for a feature :has() is followed for (see
/// hasTracked()): the compounds holding a :has() using it.
fn trackedHasEntries(a: Allocator, sheets: []const *const Stylesheet, f: Feature, d: *Dependents, keys: *std.ArrayList(IndexKey), entries: *std.ArrayList(HasEntry)) !void {
    for (sheets) |sh| for (sh.rules) |rule| for (rule.selectors) |sel| {
        compounds: for (sel.compounds, 0..) |cp, i| {
            if (!holdsHasUsing(cp, f)) continue :compounds;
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
                if (!try indexKeys(sel, keys, a)) {
                    keys.shrinkRetainingCapacity(mark);
                    d.any = true;
                }
            }
        }
    };
}

/// featureDependents() for structure: the keys of the subject compounds
/// whose matching depends on the element's position (Dependents.subj_keys).
fn subjectPositionalKeys(a: Allocator, sheets: []const *const Stylesheet, d: *Dependents) !void {
    var subj: std.ArrayList(IndexKey) = .empty;
    errdefer subj.deinit(a);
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

/// featureDependents() for structure: whether a selector uses :empty.
fn noteEmptyUsed(sheets: []const *const Stylesheet, d: *Dependents) void {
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

/// featureDependents() for relational structure: the keys of the
/// compounds whose matching depends on their position (Dependents.pos_keys).
fn positionKeys(a: Allocator, sheets: []const *const Stylesheet, d: *Dependents) !void {
    // (Compounds are stored subject first; combinators[j] is between
    // compounds[j] and compounds[j + 1].)
    var pos: std.ArrayList(IndexKey) = .empty;
    errdefer pos.deinit(a);
    for (sheets) |sh| for (sh.rules) |rule| for (rule.selectors) |sel| {
        compounds: for (sel.compounds, 0..) |cp, i| {
            if (i == 0) continue :compounds;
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

/// featureDependents() for state: the keys of the subject compounds using
/// it, directly or nested (:has() using it is followed to the anchors).
fn stateOwnKeys(a: Allocator, sheets: []const *const Stylesheet, f: Feature, d: *Dependents) !void {
    var own: std.ArrayList(IndexKey) = .empty;
    errdefer own.deinit(a);
    for (sheets) |sh| for (sh.rules) |rule| sels: for (rule.selectors) |sel| {
        const cp = sel.compounds[0];
        if (compoundReach(cp, f) == .none) continue :sels;
        // (:focus and :focus-visible match the focused element alone,
        // which restyleState() always restyles: not the elements
        // `:focus-visible` in the UA sheet would make every one.)
        if (focusedOnly(cp, f.state)) continue :sels;
        const mark = own.items.len;
        if (!try compoundKeys(cp, &own, a)) {
            own.shrinkRetainingCapacity(mark);
            d.own_any = true;
        }
    };
    d.own_keys = own.items;
    d.own_known = true;
}

/// featureDependents() for relational state: the keys of the compounds
/// left of the subject using it (Dependents.rel_keys).
fn stateRelationalKeys(a: Allocator, sheets: []const *const Stylesheet, f: Feature, d: *Dependents) !void {
    var rel: std.ArrayList(IndexKey) = .empty;
    errdefer rel.deinit(a);
    for (sheets) |sh| for (sh.rules) |rule| for (rule.selectors) |sel| {
        compounds: for (sel.compounds, 0..) |cp, i| {
            if (i == 0) continue :compounds;
            // (Directly, or in the subjects of the selectors nested in
            // it: `.card:not(:hover) .meta` depends on the hover state
            // of `.card` elements only, as `.card:hover .meta` does.
            // Nested deeper, `:is(:hover *)`, the state of others: any.)
            switch (compoundReach(cp, f)) {
                .none => continue :compounds,
                .subject => {},
                .relational, .outside => {
                    d.rel_any = true;
                    continue :compounds;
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

/// featureDependents() when the feature reaches other elements: the keys
/// of the selectors using it relationally (in `keys`), and how far among
/// the siblings it reaches.
fn relationalKeys(a: Allocator, sheets: []const *const Stylesheet, f: Feature, d: *Dependents, keys: *std.ArrayList(IndexKey)) !void {
    for (sheets) |sh| for (sh.rules) |rule| sels: for (rule.selectors) |sel| {
        if (selectorReach(sel, f) != .relational) continue :sels;
        // Where the input is used: a compound left of the subject (an
        // ancestor, or with a sibling combinator on the way a sibling or
        // its ancestor), or nested (unknown: assume anything).
        compounds: for (sel.compounds, 0..) |cp, i| {
            const here = compoundReach(cp, f);
            if (here == .none) continue :compounds;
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
                    .descendant, .child => break,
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
        if (!try indexKeys(sel, keys, a)) {
            keys.shrinkRetainingCapacity(mark);
            d.any = true;
        }
    };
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
