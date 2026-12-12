//! CSS selectors (Selectors Level 4 + nesting): the parsed form and
//! matching. Parsing is in selector_parser.zig, the element states that
//! pseudo-classes test in element_state.zig.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const Tag = dom.Tag;
const element_state = @import("element_state.zig");
pub const isDisabledFormControl = element_state.isDisabledFormControl;
const isFormControl = element_state.isFormControl;
pub const isListBox = element_state.isListBox;
const isTextField = element_state.isTextField;
const typeIs = element_state.typeIs;
const supportsRequired = element_state.supportsRequired;
const isInvalid = element_state.isInvalid;
const textareaEmpty = element_state.textareaEmpty;
const radioGroupChecked = element_state.radioGroupChecked;
const validatable = element_state.validatable;
const rangeState = element_state.rangeState;
const isRtl = element_state.isRtl;
const isEditable = element_state.isEditable;
const elementLang = element_state.elementLang;
const langMatches = element_state.langMatches;
const isAncestorOrSelf = element_state.isAncestorOrSelf;
const isDefaultButton = element_state.isDefaultButton;

pub const Specificity = packed struct(u32) {
    c: u10 = 0, // type selectors
    b: u10 = 0, // classes, attributes, pseudo-classes
    a: u10 = 0, // ids
    _pad: u2 = 0,

    pub fn value(s: Specificity) u32 {
        return @bitCast(s);
    }

    pub fn add(x: Specificity, y: Specificity) Specificity {
        return .{ .a = x.a +| y.a, .b = x.b +| y.b, .c = x.c +| y.c };
    }

    pub fn max(x: Specificity, y: Specificity) Specificity {
        return if (y.value() > x.value()) y else x;
    }
};

pub const Combinator = enum { descendant, child, next_sibling, subsequent_sibling };

const AttrOp = enum { exists, equals, includes, dash_match, prefix, suffix, substring };

pub const AttrSelector = struct {
    name: []const u8,
    op: AttrOp,
    value: []const u8 = "",
    case_insensitive: bool = false,
    /// Namespace prefix: none given (null namespace), `*|`, `|` or a
    /// declared namespace URL.
    ns: NsMatch = .unspecified,
};

/// The namespace part of a type, universal or attribute selector.
pub const NsMatch = union(enum) {
    /// No prefix (types: any namespace unless a default namespace is declared).
    unspecified,
    /// `*|`
    any,
    /// `|`: no namespace.
    none,
    url: []const u8,
};

/// An @namespace declaration (prefix null: the default namespace).
pub const NsDecl = struct { prefix: ?[]const u8, url: []const u8 };

const NthOf = struct { nth: Nth, of: ?[]const Complex = null };

pub const PseudoClass = union(enum) {
    not: []const Complex,
    is: []const Complex,
    where: []const Complex,
    /// :has(<relative-selector-list>): each complex selector's last
    /// combinator is relative to the anchor.
    has: []const Relative,
    first_child,
    last_child,
    only_child,
    first_of_type,
    last_of_type,
    only_of_type,
    nth_child: NthOf,
    nth_last_child: NthOf,
    nth_of_type: Nth,
    nth_last_of_type: Nth,
    root,
    empty,
    any_link,
    link,
    local_link,
    visited,
    target,
    scope,
    hover,
    active,
    focus,
    focus_visible,
    focus_within,
    checked,
    indeterminate,
    default,
    disabled,
    enabled,
    read_write,
    read_only,
    placeholder_shown,
    required,
    optional,
    valid,
    invalid,
    user_valid,
    user_invalid,
    in_range,
    out_of_range,
    open,
    /// A dialog in the top layer as modal.
    modal,
    /// A popover showing.
    popover_open,
    defined,
    lang: []const []const u8,
    dir: enum { ltr, rtl },
    /// select element rendered as a list box (multiple or size > 1).
    internal_list_box,
    /// Element is in the HTML namespace.
    internal_is_html,
    /// Dynamic or unsupported states that never match in a static render.
    never,
};

pub const Relative = struct {
    /// The selector, stored right-to-left; `anchor_comb` joins its leftmost
    /// compound to the :has() anchor.
    sel: Complex,
    anchor_comb: Combinator,
};

pub const Nth = struct { a: i32, b: i32 };

pub const PseudoElement = enum {
    none,
    before,
    after,
    marker,
    first_line,
    first_letter,
    placeholder,
    selection,
    file_selector_button,
    backdrop,
    details_content,
    other,
};

pub const Compound = struct {
    /// Lowercase local name, or null for `*` / no type selector.
    tag_name: ?[]const u8 = null,
    tag: Tag = .unknown,
    ids: []const []const u8 = &.{},
    classes: []const []const u8 = &.{},
    attrs: []const AttrSelector = &.{},
    pseudos: []const PseudoClass = &.{},
    pseudo_element: PseudoElement = .none,
    /// Pseudo-classes after the pseudo-element (::before:hover etc.).
    element_pseudos: []const PseudoClass = &.{},
    /// Namespace of the type or universal selector.
    ns: NsMatch = .unspecified,
};

/// A complex selector, stored right-to-left: `compounds[0]` is the subject,
/// `combinators[i]` joins `compounds[i]` to `compounds[i + 1]` (its left side).
pub const Complex = struct {
    compounds: []const Compound,
    combinators: []const Combinator,
    specificity: Specificity,

    pub fn pseudoElement(c: Complex) PseudoElement {
        return c.compounds[0].pseudo_element;
    }
};

// ----------------------------------------------------------------------
// Parsing

pub const ParseError = error{InvalidSelector} || Allocator.Error;

pub const Options = struct {
    /// The selector list `&` stands for (CSS nesting); null at top level.
    nest_parent: ?[]const Complex = null,
    /// Allow UA-only pseudo-classes (`:-internal-*`).
    ua: bool = true,
    quirks: bool = false,
    /// @namespace declarations of the style sheet.
    namespaces: []const NsDecl = &.{},
    /// Style rules directly inside @scope: `&` and the implicit prefix are
    /// `:where(:scope)` (no specificity) and a selector containing
    /// `:scope` gets no implicit prefix.
    scope_mode: bool = false,
};

pub const parseListOpts = @import("selector_parser.zig").parseListOpts;

pub fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

// ----------------------------------------------------------------------
// Matching

/// Dynamic document state that selectors can depend on.
pub const State = struct {
    hover: ?*Node = null,
    active: ?*Node = null,
    /// The control of a hovered (active) label, hovered (active) too.
    hover_control: ?*Node = null,
    active_control: ?*Node = null,
    focus: ?*Node = null,
    /// The focused element shows a focus ring (keyboard focus / text field).
    focus_visible: bool = false,
    target: ?*Node = null,
    /// Quirks mode: class and id selectors match case-insensitively.
    quirks: bool = false,
    /// The scoping root `:scope` matches inside @scope rules.
    scope_root: ?*Node = null,
};

/// The state used by matching (set by the cascade for its duration).
// zlinter-disable-next-line no_global_vars - per-thread matching state the cascade sets for a pass; an argument would ride every matches() call of the hot matching path
pub threadlocal var state: State = .{};

fn parentElement(n: *Node) ?*Node {
    const p = n.parent orelse return null;
    return if (p.isElement()) p else null;
}

fn prevElement(n: *Node) ?*Node {
    var c = n.prev_sibling;
    while (c) |s| : (c = s.prev_sibling) if (s.isElement()) return s;
    return null;
}

fn nextElement(n: *Node) ?*Node {
    var c = n.next_sibling;
    while (c) |s| : (c = s.next_sibling) if (s.isElement()) return s;
    return null;
}

fn matchesList(list: []const Complex, el: *Node) bool {
    for (list) |c| if (matches(c, el)) return true;
    return false;
}

pub fn matches(sel: Complex, el: *Node) bool {
    return matchFrom(sel, 0, el);
}

fn matchFrom(sel: Complex, index: usize, el: *Node) bool {
    if (!matchCompound(sel.compounds[index], el)) return false;
    if (index + 1 == sel.compounds.len) return true;
    switch (sel.combinators[index]) {
        .child => {
            const p = parentElement(el) orelse return false;
            return matchFrom(sel, index + 1, p);
        },
        .descendant => {
            var p = parentElement(el);
            while (p) |a| : (p = parentElement(a)) {
                if (matchFrom(sel, index + 1, a)) return true;
            }
            return false;
        },
        .next_sibling => {
            const s = prevElement(el) orelse return false;
            return matchFrom(sel, index + 1, s);
        },
        .subsequent_sibling => {
            var s = prevElement(el);
            while (s) |x| : (s = prevElement(x)) {
                if (matchFrom(sel, index + 1, x)) return true;
            }
            return false;
        },
    }
}

fn matchCompound(c: Compound, node: *Node) bool {
    const e = node.asElement() orelse return false;
    switch (c.ns) {
        .unspecified, .any => {},
        .none => return false,
        .url => |u| if (!eq(e.namespace.uri(), u)) return false,
    }
    if (c.tag_name) |name| {
        if (c.tag != .unknown and e.namespace == .html) {
            if (e.tag != c.tag) return false;
        } else if (e.namespace == .html) {
            if (!std.ascii.eqlIgnoreCase(e.local_name, name)) return false;
        } else if (!eq(e.local_name, name) and !std.ascii.eqlIgnoreCase(e.local_name, name)) return false;
    }
    const ci = state.quirks;
    for (c.ids) |id| {
        const v = e.getAttribute("id") orelse return false;
        if (!strEql(v, id, ci)) return false;
    }
    for (c.classes) |cls| {
        const v = e.getAttribute("class") orelse return false;
        var it = std.mem.tokenizeAny(u8, v, " \t\n\r\x0C");
        var found = false;
        while (it.next()) |tok| if (strEql(tok, cls, ci)) {
            found = true;
            break;
        };
        if (!found) return false;
    }
    for (c.attrs) |a| if (!matchAttr(a, e)) return false;
    for (c.pseudos) |pc| if (!matchPseudo(pc, node)) return false;
    return true;
}

fn strEql(a: []const u8, b: []const u8, ci: bool) bool {
    return if (ci) std.ascii.eqlIgnoreCase(a, b) else eq(a, b);
}

/// HTML attributes whose values match case-insensitively in [attr=value]
/// selectors (HTML spec list).
fn caseInsensitiveAttr(name: []const u8) bool {
    // (Looked up for every attribute selector an element is matched
    // against: by length, then by content.)
    const names = std.StaticStringMap(void).initComptime(.{
        .{"accept"},  .{"accept-charset"}, .{"align"},     .{"alink"},      .{"axis"},     .{"bgcolor"},
        .{"charset"}, .{"checked"},        .{"clear"},     .{"codetype"},   .{"color"},    .{"compact"},
        .{"declare"}, .{"defer"},          .{"dir"},       .{"direction"},  .{"disabled"}, .{"enctype"},
        .{"face"},    .{"frame"},          .{"hreflang"},  .{"http-equiv"}, .{"lang"},     .{"language"},
        .{"link"},    .{"media"},          .{"method"},    .{"multiple"},   .{"nohref"},   .{"noresize"},
        .{"noshade"}, .{"nowrap"},         .{"readonly"},  .{"rel"},        .{"rev"},      .{"rules"},
        .{"scope"},   .{"scrolling"},      .{"selected"},  .{"shape"},      .{"target"},   .{"text"},
        .{"type"},    .{"valign"},         .{"valuetype"}, .{"vlink"},
    });
    return names.has(name);
}

fn matchAttr(a: AttrSelector, e: *const dom.Element) bool {
    // Attributes of HTML documents are in no namespace (except xlink/xml
    // ones on foreign elements).
    if (a.ns == .url) {
        var found: ?[]const u8 = null;
        for (e.attributes.items) |at| if (at.namespace != .none and eq(at.name, a.name)) {
            const uri: []const u8 = switch (at.namespace) {
                .xlink => "http://www.w3.org/1999/xlink",
                .xml => "http://www.w3.org/XML/1998/namespace",
                .xmlns => "http://www.w3.org/2000/xmlns/",
                .none => "",
            };
            if (eq(uri, a.ns.url)) found = at.value;
        };
        if (found == null) return false;
    }
    const v = e.getAttribute(a.name) orelse return false;
    const ci = a.case_insensitive or (e.namespace == .html and caseInsensitiveAttr(a.name));
    return switch (a.op) {
        .exists => true,
        .equals => strEql(v, a.value, ci),
        .includes => blk: {
            if (a.value.len == 0) break :blk false;
            var it = std.mem.tokenizeAny(u8, v, " \t\n\r\x0C");
            while (it.next()) |tok| if (strEql(tok, a.value, ci)) break :blk true;
            break :blk false;
        },
        .dash_match => strEql(v, a.value, ci) or (v.len > a.value.len and v[a.value.len] == '-' and strEql(v[0..a.value.len], a.value, ci)),
        .prefix => a.value.len > 0 and v.len >= a.value.len and strEql(v[0..a.value.len], a.value, ci),
        .suffix => a.value.len > 0 and v.len >= a.value.len and strEql(v[v.len - a.value.len ..], a.value, ci),
        .substring => a.value.len > 0 and (if (ci) std.ascii.findIgnoreCase(v, a.value) != null else std.mem.find(u8, v, a.value) != null),
    };
}

fn nthMatches(nth: Nth, pos: i32) bool {
    // pos is 1-based. Matches if pos = a*n + b for some n >= 0.
    // (In i64: an+b at the ends of i32 overflows it.)
    if (nth.a == 0) return pos == nth.b;
    const diff = @as(i64, pos) - nth.b;
    if (@rem(diff, nth.a) != 0) return false;
    return @divTrunc(diff, nth.a) >= 0;
}

fn sameType(a: *Node, b: *Node) bool {
    const ea = &a.data.element;
    const eb = &b.data.element;
    return ea.namespace == eb.namespace and eq(ea.local_name, eb.local_name);
}

fn indexAmongSiblings(node: *Node, of_type: bool, from_end: bool) i32 {
    var i: i32 = 1;
    var s = if (from_end) nextElement(node) else prevElement(node);
    while (s) |x| : (s = if (from_end) nextElement(x) else prevElement(x)) {
        if (!of_type or sameType(x, node)) i += 1;
    }
    return i;
}

fn indexAmongMatching(node: *Node, list: []const Complex, from_end: bool) ?i32 {
    if (!matchesList(list, node)) return null;
    var i: i32 = 1;
    var s = if (from_end) nextElement(node) else prevElement(node);
    while (s) |x| : (s = if (from_end) nextElement(x) else prevElement(x)) {
        if (matchesList(list, x)) i += 1;
    }
    return i;
}

/// The results of :has() for a style pass over an unchanging document and
/// state (a restyle): a selector with :has() left of its subject asks the
/// same of the same anchor for every element under it, each time a walk of
/// the anchor's subtree. Direct-mapped by anchor and argument list.
pub const HasCache = struct {
    slots: [256]Slot = @splat(.{}),

    const Slot = struct { anchor: ?*const Node = null, list: ?[*]const Relative = null, result: bool = false };
};

/// Set (per thread) for the time of such a pass; null: every :has() is
/// worked out anew.
// zlinter-disable-next-line no_global_vars - per-thread cache the cascade installs for a pass; matching reaches :has() deep in the hot matching path, with no context argument
pub threadlocal var has_cache: ?*HasCache = null;

fn matchHas(list: []const Relative, anchor: *Node) bool {
    const hc = has_cache orelse return matchHasAnew(list, anchor);
    const h: u8 = @truncate(((@intFromPtr(anchor) ^ (@intFromPtr(list.ptr) >> 3)) *% 0x9E3779B97F4A7C15) >> 56);
    const slot = &hc.slots[h];
    if (slot.anchor == anchor and slot.list == list.ptr) return slot.result;
    const result = matchHasAnew(list, anchor);
    slot.* = .{ .anchor = anchor, .list = list.ptr, .result = result };
    return result;
}

fn matchHasAnew(list: []const Relative, anchor: *Node) bool {
    for (list) |r| {
        // Candidate subjects: the anchor's descendants (> and descendant
        // combinators) or its following siblings and their descendants
        // (+ and ~); matchRelative checks the relation to the anchor.
        switch (r.anchor_comb) {
            .child, .descendant => {
                var it: ?*Node = anchor.first_child;
                while (it) |n| : (it = n.nextInTree(anchor)) {
                    if (n.isElement() and matchRelative(r, n, anchor)) return true;
                }
            },
            .next_sibling, .subsequent_sibling => {
                var sib = nextElement(anchor);
                while (sib) |x| : (sib = if (r.anchor_comb == .next_sibling and r.sel.compounds.len == 1) null else nextElement(x)) {
                    if (matchRelative(r, x, anchor)) return true;
                    if (r.sel.compounds.len > 1) {
                        var it: ?*Node = x.first_child;
                        while (it) |n| : (it = n.nextInTree(x)) {
                            if (n.isElement() and matchRelative(r, n, anchor)) return true;
                        }
                    }
                }
            },
        }
    }
    return false;
}

/// Matches relative selector `r` with subject `el`, requiring its leftmost
/// compound to be related to `anchor` by `r.anchor_comb`.
fn matchRelative(r: Relative, el: *Node, anchor: *Node) bool {
    return matchRelFrom(r, 0, el, anchor);
}

fn matchRelFrom(r: Relative, index: usize, el: *Node, anchor: *Node) bool {
    const sel = r.sel;
    if (!matchCompound(sel.compounds[index], el)) return false;
    if (index + 1 == sel.compounds.len) {
        return switch (r.anchor_comb) {
            .child => el.parent == anchor,
            .descendant => anchor != el and anchor.isInclusiveAncestorOf(el),
            .next_sibling => prevElement(el) == anchor,
            .subsequent_sibling => blk: {
                var s = prevElement(el);
                while (s) |x| : (s = prevElement(x)) if (x == anchor) break :blk true;
                break :blk false;
            },
        };
    }
    switch (sel.combinators[index]) {
        .child => {
            const p = parentElement(el) orelse return false;
            return matchRelFrom(r, index + 1, p, anchor);
        },
        .descendant => {
            var p = parentElement(el);
            while (p) |a| : (p = parentElement(a)) {
                if (a == anchor) return false;
                if (matchRelFrom(r, index + 1, a, anchor)) return true;
            }
            return false;
        },
        .next_sibling => {
            const s = prevElement(el) orelse return false;
            return matchRelFrom(r, index + 1, s, anchor);
        },
        .subsequent_sibling => {
            var s = prevElement(el);
            while (s) |x| : (s = prevElement(x)) if (matchRelFrom(r, index + 1, x, anchor)) return true;
            return false;
        },
    }
}

fn matchPseudo(pc: PseudoClass, node: *Node) bool {
    const e = &node.data.element;
    return switch (pc) {
        .not => |list| !matchesList(list, node),
        .is, .where => |list| matchesList(list, node),
        .has => |list| matchHas(list, node),
        .first_child => prevElement(node) == null,
        .last_child => nextElement(node) == null,
        .only_child => prevElement(node) == null and nextElement(node) == null,
        .first_of_type => indexAmongSiblings(node, true, false) == 1,
        .last_of_type => indexAmongSiblings(node, true, true) == 1,
        .only_of_type => indexAmongSiblings(node, true, false) == 1 and indexAmongSiblings(node, true, true) == 1,
        .nth_child => |n| if (n.of) |l| (if (indexAmongMatching(node, l, false)) |i| nthMatches(n.nth, i) else false) else nthMatches(n.nth, indexAmongSiblings(node, false, false)),
        .nth_last_child => |n| if (n.of) |l| (if (indexAmongMatching(node, l, true)) |i| nthMatches(n.nth, i) else false) else nthMatches(n.nth, indexAmongSiblings(node, false, true)),
        .nth_of_type => |n| nthMatches(n, indexAmongSiblings(node, true, false)),
        .nth_last_of_type => |n| nthMatches(n, indexAmongSiblings(node, true, true)),
        .root => node.parent != null and node.parent.?.data == .document,
        .scope => if (state.scope_root) |r| node == r else node.parent != null and node.parent.?.data == .document,
        .empty => blk: {
            var c = node.first_child;
            while (c) |x| : (c = x.next_sibling) {
                switch (x.data) {
                    .element => break :blk false,
                    .text => |t| if (t.items.len > 0) break :blk false,
                    else => {},
                }
            }
            break :blk true;
        },
        .any_link, .link => (node.isHtml(.a) or node.isHtml(.area)) and e.hasAttribute("href"),
        .local_link => (node.isHtml(.a) or node.isHtml(.area)) and if (e.getAttribute("href")) |h| (h.len > 0 and h[0] == '#') else false,
        .visited => false,
        .target => state.target == node,
        .hover => if (state.hover) |h| isAncestorOrSelf(node, h) or state.hover_control == node else false,
        .active => if (state.active) |h| isAncestorOrSelf(node, h) or state.active_control == node else false,
        .focus => state.focus == node,
        .focus_visible => state.focus == node and (state.focus_visible or isTextField(e)),
        .focus_within => if (state.focus) |f| isAncestorOrSelf(node, f) else false,
        .checked => blk: {
            if (node.isHtml(.input)) {
                if (typeIs(e, "checkbox") or typeIs(e, "radio")) break :blk e.isChecked();
                break :blk false;
            }
            if (node.isHtml(.option)) break :blk e.selected;
            break :blk false;
        },
        .indeterminate => blk: {
            if (node.isHtml(.progress)) break :blk e.getAttribute("value") == null;
            if (node.isHtml(.input) and typeIs(e, "radio")) break :blk !radioGroupChecked(node);
            break :blk false;
        },
        .default => blk: {
            if (node.isHtml(.input) and (typeIs(e, "checkbox") or typeIs(e, "radio"))) break :blk e.hasAttribute("checked");
            if (node.isHtml(.option)) break :blk e.hasAttribute("selected");
            if (node.isHtml(.button) or node.isHtml(.input)) break :blk isDefaultButton(node);
            break :blk false;
        },
        .disabled => isFormControl(node) and isDisabledFormControl(node),
        .enabled => isFormControl(node) and !isDisabledFormControl(node),
        .read_write => (e.namespace == .html and isTextField(e) and !e.hasAttribute("readonly") and !isDisabledFormControl(node)) or isEditable(node),
        .read_only => !((e.namespace == .html and isTextField(e) and !e.hasAttribute("readonly") and !isDisabledFormControl(node)) or isEditable(node)),
        .placeholder_shown => e.namespace == .html and isTextField(e) and e.hasAttribute("placeholder") and
            (if (e.tag == .textarea) textareaEmpty(node) else (e.currentValue() orelse @as([]const u8, "")).len == 0),
        .required => supportsRequired(e) and e.hasAttribute("required"),
        .optional => supportsRequired(e) and !e.hasAttribute("required"),
        .valid => validatable(node) and !isInvalid(node),
        .invalid => validatable(node) and isInvalid(node),
        .user_valid, .user_invalid => false,
        .in_range => if (rangeState(node)) |r| r and !isDisabledFormControl(node) or (r and true) else false,
        .out_of_range => if (rangeState(node)) |r| !r else false,
        .open => blk: {
            if (node.isHtml(.details) or node.isHtml(.dialog)) break :blk e.hasAttribute("open");
            break :blk false;
        },
        .defined => e.namespace != .html or std.mem.findScalar(u8, e.local_name, '-') == null,
        .lang => |ranges| blk: {
            const lang = elementLang(node);
            for (ranges) |r| if (langMatches(lang, r)) break :blk true;
            break :blk false;
        },
        .dir => |d| (d == .rtl) == isRtl(node),
        .internal_list_box => isListBox(node),
        .internal_is_html => e.namespace == .html,
        .modal => node.document.topLayerKind(node) == .modal,
        .popover_open => e.hasAttribute("popover") and node.document.topLayerKind(node) != null,
        .never => false,
    };
}
