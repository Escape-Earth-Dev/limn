//! CSS selectors: parsing (Selectors Level 4 + nesting), matching and
//! specificity.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const Tag = dom.Tag;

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

pub const AttrOp = enum { exists, equals, includes, dash_match, prefix, suffix, substring };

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

pub const NthOf = struct { nth: Nth, of: ?[]const Complex = null };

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

pub fn parseList(arena: Allocator, text: []const u8) ParseError![]const Complex {
    return parseListOpts(arena, text, .{});
}

pub fn parseListOpts(arena: Allocator, text: []const u8, opts: Options) ParseError![]const Complex {
    var p: Parser = .{ .arena = arena, .s = text, .opts = opts };
    const list = try p.selectorList(opts.nest_parent != null);
    p.skipWs();
    if (p.i != p.s.len) return error.InvalidSelector;
    return list;
}

/// Selector lists in selector lists (:not(:is(...))) past which a selector
/// is invalid (each costs stack).
const max_depth = 64;

const Parser = struct {
    arena: Allocator,
    s: []const u8,
    i: usize = 0,
    opts: Options,
    depth: usize = 0,

    fn peek(p: *Parser) ?u8 {
        return if (p.i < p.s.len) p.s[p.i] else null;
    }

    fn skipWs(p: *Parser) void {
        while (p.i < p.s.len) {
            if (std.ascii.isWhitespace(p.s[p.i])) {
                p.i += 1;
            } else if (p.i + 1 < p.s.len and p.s[p.i] == '/' and p.s[p.i + 1] == '*') {
                const end = std.mem.indexOfPos(u8, p.s, p.i + 2, "*/") orelse p.s.len - 2;
                p.i = end + 2;
            } else break;
        }
    }

    fn isIdentStart(c: u8) bool {
        return std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80 or c == '\\';
    }

    fn isIdentChar(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80;
    }

    fn startsIdent(p: *Parser) bool {
        const c = p.peek() orelse return false;
        if (isIdentStart(c)) return true;
        if (c == '-' and p.i + 1 < p.s.len) {
            const d = p.s[p.i + 1];
            return isIdentStart(d) or d == '-';
        }
        return false;
    }

    /// An identifier with CSS escapes decoded.
    fn ident(p: *Parser) ParseError![]const u8 {
        const start = p.i;
        var out: ?std.ArrayList(u8) = null;
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            if (isIdentChar(c)) {
                if (out) |*o| try o.append(p.arena, c);
                p.i += 1;
            } else if (c == '\\' and p.i + 1 < p.s.len and p.s[p.i + 1] != '\n') {
                if (out == null) {
                    out = .empty;
                    try out.?.appendSlice(p.arena, p.s[start..p.i]);
                }
                p.i += 1;
                const e = p.s[p.i];
                if (std.ascii.isHex(e)) {
                    var val: u32 = 0;
                    var n: usize = 0;
                    while (n < 6 and p.i < p.s.len and std.ascii.isHex(p.s[p.i])) : (n += 1) {
                        val = val * 16 + (std.fmt.charToDigit(p.s[p.i], 16) catch 0);
                        p.i += 1;
                    }
                    if (p.i < p.s.len and std.ascii.isWhitespace(p.s[p.i])) p.i += 1;
                    const cp: u21 = if (val == 0 or val > 0x10FFFF or (val >= 0xD800 and val <= 0xDFFF)) 0xFFFD else @intCast(val);
                    var buf: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(cp, &buf) catch 0;
                    try out.?.appendSlice(p.arena, buf[0..len]);
                } else {
                    try out.?.append(p.arena, e);
                    p.i += 1;
                }
            } else break;
        }
        if (p.i == start) return error.InvalidSelector;
        return if (out) |o| o.items else p.s[start..p.i];
    }

    /// `s` in lowercase (itself when it is, as ident() returns names).
    fn lowerDup(p: *Parser, s: []const u8) ![]const u8 {
        for (s) |c| {
            if (c >= 'A' and c <= 'Z') break;
        } else return s;
        const out = try p.arena.alloc(u8, s.len);
        return std.ascii.lowerString(out, s);
    }

    fn selectorList(p: *Parser, nested: bool) ParseError![]const Complex {
        if (p.depth >= max_depth) return error.InvalidSelector;
        p.depth += 1;
        defer p.depth -= 1;
        // (Built on the stack, kept at its size: see complex().)
        var sfa = std.heap.stackFallback(512, p.arena);
        const tmp = sfa.get();
        var list: std.ArrayList(Complex) = .empty;
        while (true) {
            p.skipWs();
            try list.append(tmp, try p.complex(nested));
            p.skipWs();
            if (p.peek() == ',') {
                p.i += 1;
                continue;
            }
            break;
        }
        return p.arena.dupe(Complex, list.items);
    }

    /// Like selectorList, but invalid entries are dropped (forgiving
    /// parsing for :is() / :where()).
    fn forgivingList(p: *Parser) ParseError![]const Complex {
        var list: std.ArrayList(Complex) = .empty;
        while (true) {
            p.skipWs();
            const start = p.i;
            if (p.complex(false)) |c| {
                p.skipWs();
                if (p.peek() == ',' or p.peek() == ')') try list.append(p.arena, c) else {
                    p.i = start;
                    p.skipArg();
                }
            } else |_| {
                p.i = start;
                p.skipArg();
            }
            p.skipWs();
            if (p.peek() == ',') {
                p.i += 1;
                continue;
            }
            break;
        }
        return list.items;
    }

    /// Skips to the next top-level ',' or ')'.
    fn skipArg(p: *Parser) void {
        var depth: usize = 0;
        while (p.peek()) |c| {
            if (depth == 0 and (c == ',' or c == ')')) return;
            if (c == '(' or c == '[') depth += 1;
            if ((c == ')' or c == ']') and depth > 0) depth -= 1;
            p.i += 1;
        }
    }

    fn combinatorAt(p: *Parser) ?Combinator {
        return switch (p.peek() orelse return null) {
            '>' => .child,
            '+' => .next_sibling,
            '~' => .subsequent_sibling,
            else => null,
        };
    }

    /// Parses a complex selector. In nested rules, a selector without `&`
    /// is relative to the parent (`&` is prepended).
    fn complex(p: *Parser, nested: bool) ParseError!Complex {
        // (The lists are built on the stack and copied into the arena at
        // their size: grown in the arena they would leave each smaller
        // copy behind, a large part of a big sheet's memory.)
        var sfa = std.heap.stackFallback(2048, p.arena);
        const tmp = sfa.get();
        var compounds: std.ArrayList(Compound) = .empty;
        var combinators: std.ArrayList(Combinator) = .empty;
        p.skipWs();
        var leading: ?Combinator = null;
        if (p.combinatorAt()) |c| {
            if (!nested) return error.InvalidSelector;
            leading = c;
            p.i += 1;
            p.skipWs();
        }
        var has_nesting = false;
        try compounds.append(tmp, try p.compound(&has_nesting));
        while (true) {
            const before = p.i;
            p.skipWs();
            const c = p.peek() orelse break;
            var comb: Combinator = .descendant;
            if (p.combinatorAt()) |x| {
                comb = x;
                p.i += 1;
            } else if (c == ',' or c == ')' or c == '{') {
                p.i = before;
                break;
            } else if (p.i == before) break;
            p.skipWs();
            try combinators.append(tmp, comb);
            try compounds.append(tmp, try p.compound(&has_nesting));
        }
        if (nested and !has_nesting) {
            // Implicit `& ` (or `& >` etc.) in front.
            const parent = p.opts.nest_parent orelse &.{};
            const pc: PseudoClass = if (p.opts.scope_mode) .{ .where = parent } else .{ .is = parent };
            try compounds.insert(tmp, 0, .{ .pseudos = try p.arena.dupe(PseudoClass, &.{pc}) });
            try combinators.insert(tmp, 0, leading orelse .descendant);
        }
        std.mem.reverse(Compound, compounds.items);
        std.mem.reverse(Combinator, combinators.items);
        var spec: Specificity = .{};
        for (compounds.items) |cmp| spec = spec.add(compoundSpecificity(cmp));
        return p.flattenIs(.{ .compounds = try p.arena.dupe(Compound, compounds.items), .combinators = try p.arena.dupe(Combinator, combinators.items), .specificity = spec });
    }

    /// `:is(X)` with a single complex selector X in the leftmost compound
    /// (nesting's `&`, mostly) matches what X followed by the rest does:
    /// spliced in, the selector can be indexed by its subject and its
    /// ancestors filtered (the specificity stays the one computed).
    fn flattenIs(p: *Parser, sel: Complex) ParseError!Complex {
        var cur = sel;
        for (0..8) |_| {
            const last = cur.compounds.len - 1;
            const lc = cur.compounds[last];
            const k = for (lc.pseudos, 0..) |pc, i| {
                if (pc == .is and pc.is.len == 1) break i;
            } else return cur;
            const inner = lc.pseudos[k].is[0];
            const x0 = inner.compounds[0];
            if (x0.pseudo_element != .none or x0.element_pseudos.len > 0) return cur;
            if (lc.tag_name != null and x0.tag_name != null) return cur;
            if (lc.ns != .unspecified and !std.meta.eql(lc.ns, x0.ns)) return cur;
            var merged = x0;
            if (lc.tag_name != null) {
                merged.tag_name = lc.tag_name;
                merged.tag = lc.tag;
                merged.ns = lc.ns;
            }
            merged.ids = try std.mem.concat(p.arena, []const u8, &.{ x0.ids, lc.ids });
            merged.classes = try std.mem.concat(p.arena, []const u8, &.{ x0.classes, lc.classes });
            merged.attrs = try std.mem.concat(p.arena, AttrSelector, &.{ x0.attrs, lc.attrs });
            merged.pseudos = try std.mem.concat(p.arena, PseudoClass, &.{ x0.pseudos, lc.pseudos[0..k], lc.pseudos[k + 1 ..] });
            merged.pseudo_element = lc.pseudo_element;
            merged.element_pseudos = lc.element_pseudos;
            const compounds = try std.mem.concat(p.arena, Compound, &.{ cur.compounds[0..last], &.{merged}, inner.compounds[1..] });
            const combinators = try std.mem.concat(p.arena, Combinator, &.{ cur.combinators, inner.combinators });
            cur = .{ .compounds = compounds, .combinators = combinators, .specificity = sel.specificity };
        }
        return cur;
    }

    fn compound(p: *Parser, has_nesting: *bool) ParseError!Compound {
        var out: Compound = .{};
        // (Built on the stack, kept at their sizes: see complex().)
        var sfa = std.heap.stackFallback(512, p.arena);
        const tmp = sfa.get();
        var ids: std.ArrayList([]const u8) = .empty;
        var classes: std.ArrayList([]const u8) = .empty;
        var attrs: std.ArrayList(AttrSelector) = .empty;
        var pseudos: std.ArrayList(PseudoClass) = .empty;
        var el_pseudos: std.ArrayList(PseudoClass) = .empty;
        var any = false;

        // Namespace prefix: `ns|`, `*|` or `|`.
        var ns_given = false;
        if (try p.nsPrefix()) |ns| {
            out.ns = ns;
            ns_given = true;
            const c = p.peek() orelse return error.InvalidSelector;
            if (c != '*' and !p.startsIdent()) return error.InvalidSelector;
        }
        if (p.peek()) |c| {
            if (c == '*') {
                p.i += 1;
                any = true;
                if (!ns_given) out.ns = p.defaultNs();
            } else if (c == '&') {
                p.i += 1;
                any = true;
                has_nesting.* = true;
                try pseudos.append(tmp, .{ .is = p.opts.nest_parent orelse &.{} });
            } else if (p.startsIdent()) {
                const name = try p.lowerDup(try p.ident());
                out.tag_name = name;
                out.tag = Tag.fromName(name);
                any = true;
                if (!ns_given) out.ns = p.defaultNs();
            }
        }
        while (p.peek()) |c| {
            switch (c) {
                '#' => {
                    p.i += 1;
                    try ids.append(tmp, try p.ident());
                },
                '.' => {
                    p.i += 1;
                    try classes.append(tmp, try p.ident());
                },
                '[' => {
                    p.i += 1;
                    try attrs.append(tmp, try p.attribute());
                },
                '&' => {
                    p.i += 1;
                    has_nesting.* = true;
                    const parent = p.opts.nest_parent orelse &.{};
                    try pseudos.append(tmp, if (p.opts.scope_mode) .{ .where = parent } else .{ .is = parent });
                },
                ':' => {
                    p.i += 1;
                    if (p.peek() == ':') {
                        p.i += 1;
                        if (out.pseudo_element != .none) return error.InvalidSelector;
                        const name = try p.lowerDup(try p.ident());
                        out.pseudo_element = pseudoElementFromName(name);
                        if (p.peek() == '(') try p.skipParens(0);
                    } else {
                        const name = try p.lowerDup(try p.ident());
                        // Legacy single-colon pseudo-elements.
                        if (std.mem.eql(u8, name, "before") or std.mem.eql(u8, name, "after") or std.mem.eql(u8, name, "first-line") or std.mem.eql(u8, name, "first-letter")) {
                            if (out.pseudo_element != .none) return error.InvalidSelector;
                            out.pseudo_element = pseudoElementFromName(name);
                        } else if (out.pseudo_element != .none) {
                            try el_pseudos.append(tmp, try p.pseudoClass(name));
                        } else {
                            const pc = try p.pseudoClass(name);
                            if (pc == .scope and p.opts.scope_mode) has_nesting.* = true;
                            try pseudos.append(tmp, pc);
                        }
                    }
                },
                else => break,
            }
            any = true;
        }
        if (!any) return error.InvalidSelector;
        out.ids = try p.arena.dupe([]const u8, ids.items);
        out.classes = try p.arena.dupe([]const u8, classes.items);
        out.attrs = try p.arena.dupe(AttrSelector, attrs.items);
        out.pseudos = try p.arena.dupe(PseudoClass, pseudos.items);
        out.element_pseudos = try p.arena.dupe(PseudoClass, el_pseudos.items);
        return out;
    }

    /// Past the ")" closing the parentheses (`open` of them already open).
    fn skipParens(p: *Parser, open: usize) ParseError!void {
        var depth = open;
        while (p.peek()) |c| {
            p.i += 1;
            if (c == '(') depth += 1;
            if (c == ')') {
                if (depth <= 1) return if (depth == 1) {} else error.InvalidSelector;
                depth -= 1;
            }
        }
        return error.InvalidSelector;
    }

    /// The default namespace (`@namespace url(...)`), if declared.
    fn defaultNs(p: *const Parser) NsMatch {
        for (p.opts.namespaces) |d| if (d.prefix == null) return .{ .url = d.url };
        return .unspecified;
    }

    /// Consumes a namespace prefix (`ns|`, `*|`, `|`) if present.
    fn nsPrefix(p: *Parser) ParseError!?NsMatch {
        const bar = struct {
            fn at(q: *const Parser, i: usize) bool {
                return i < q.s.len and q.s[i] == '|' and !(i + 1 < q.s.len and q.s[i + 1] == '=');
            }
        }.at;
        if (bar(p, p.i)) {
            p.i += 1;
            return .none;
        }
        if (p.peek() == '*' and bar(p, p.i + 1)) {
            p.i += 2;
            return .any;
        }
        if (p.startsIdent()) {
            const save = p.i;
            const prefix = try p.ident();
            if (bar(p, p.i)) {
                p.i += 1;
                for (p.opts.namespaces) |d| if (d.prefix) |dp| if (std.mem.eql(u8, dp, prefix)) return .{ .url = d.url };
                return error.InvalidSelector;
            }
            p.i = save;
        }
        return null;
    }

    fn attribute(p: *Parser) ParseError!AttrSelector {
        p.skipWs();
        const ns = try p.nsPrefix() orelse NsMatch.unspecified;
        const name = try p.lowerDup(try p.ident());
        p.skipWs();
        var sel: AttrSelector = .{ .name = name, .op = .exists, .ns = ns };
        const c = p.peek() orelse return error.InvalidSelector;
        if (c == ']') {
            p.i += 1;
            return sel;
        }
        sel.op = switch (c) {
            '=' => .equals,
            '~' => .includes,
            '|' => .dash_match,
            '^' => .prefix,
            '$' => .suffix,
            '*' => .substring,
            else => return error.InvalidSelector,
        };
        if (c != '=') {
            if (p.i + 1 >= p.s.len or p.s[p.i + 1] != '=') return error.InvalidSelector;
        }
        p.i += if (c == '=') 1 else 2;
        p.skipWs();
        const q = p.peek() orelse return error.InvalidSelector;
        if (q == '"' or q == '\'') {
            p.i += 1;
            var out: std.ArrayList(u8) = .empty;
            while (p.i < p.s.len and p.s[p.i] != q) {
                if (p.s[p.i] == '\\' and p.i + 1 < p.s.len) {
                    p.i += 1;
                    if (std.ascii.isHex(p.s[p.i])) {
                        var val: u32 = 0;
                        var n: usize = 0;
                        while (n < 6 and p.i < p.s.len and std.ascii.isHex(p.s[p.i])) : (n += 1) {
                            val = val * 16 + (std.fmt.charToDigit(p.s[p.i], 16) catch 0);
                            p.i += 1;
                        }
                        if (p.i < p.s.len and std.ascii.isWhitespace(p.s[p.i])) p.i += 1;
                        var buf: [4]u8 = undefined;
                        const len = std.unicode.utf8Encode(if (val == 0 or val > 0x10FFFF) 0xFFFD else @intCast(val), &buf) catch 0;
                        try out.appendSlice(p.arena, buf[0..len]);
                        continue;
                    }
                }
                try out.append(p.arena, p.s[p.i]);
                p.i += 1;
            }
            sel.value = out.items;
            p.i += 1;
        } else {
            sel.value = try p.ident();
        }
        p.skipWs();
        if (p.peek()) |f| {
            if (f == 'i' or f == 'I') {
                sel.case_insensitive = true;
                p.i += 1;
            }
            // The "s" flag is not supported by Blink (the selector is invalid).
        }
        p.skipWs();
        if (p.peek() != ']') return error.InvalidSelector;
        p.i += 1;
        return sel;
    }

    fn relativeList(p: *Parser) ParseError![]const Relative {
        if (p.depth >= max_depth) return error.InvalidSelector;
        p.depth += 1;
        defer p.depth -= 1;
        var list: std.ArrayList(Relative) = .empty;
        while (true) {
            p.skipWs();
            var comb: Combinator = .descendant;
            if (p.combinatorAt()) |c| {
                comb = c;
                p.i += 1;
            }
            const sel = try p.complex(false);
            try list.append(p.arena, .{ .sel = sel, .anchor_comb = comb });
            p.skipWs();
            if (p.peek() == ',') {
                p.i += 1;
                continue;
            }
            break;
        }
        return list.items;
    }

    fn pseudoClass(p: *Parser, name: []const u8) ParseError!PseudoClass {
        if (p.peek() == '(') {
            p.i += 1;
            p.skipWs();
            var result: PseudoClass = undefined;
            if (eq(name, "not")) {
                result = .{ .not = try p.selectorList(false) };
            } else if (eq(name, "is") or eq(name, "matches") or eq(name, "-webkit-any")) {
                result = .{ .is = try p.forgivingList() };
            } else if (eq(name, "where")) {
                result = .{ .where = try p.forgivingList() };
            } else if (eq(name, "has")) {
                result = .{ .has = try p.relativeList() };
            } else if (eq(name, "nth-child") or eq(name, "nth-last-child") or eq(name, "nth-of-type") or eq(name, "nth-last-of-type")) {
                const start = p.i;
                // An+B, optionally followed by `of <selector-list>`.
                var end = p.i;
                var depth: usize = 0;
                while (end < p.s.len) : (end += 1) {
                    const c = p.s[end];
                    if (c == '(') depth += 1;
                    if (c == ')') {
                        if (depth == 0) break;
                        depth -= 1;
                    }
                }
                const arg = p.s[start..end];
                var of_list: ?[]const Complex = null;
                var nth_text = arg;
                if (std.mem.indexOf(u8, arg, " of ")) |k| {
                    nth_text = arg[0..k];
                    if (!(eq(name, "nth-child") or eq(name, "nth-last-child"))) return error.InvalidSelector;
                    var sub: Parser = .{ .arena = p.arena, .s = arg[k + 4 ..], .opts = p.opts, .depth = p.depth };
                    of_list = try sub.selectorList(false);
                    sub.skipWs();
                    if (sub.i != sub.s.len) return error.InvalidSelector;
                }
                p.i = end;
                const nth = try parseNth(std.mem.trim(u8, nth_text, " \t\n"));
                result = if (eq(name, "nth-child"))
                    .{ .nth_child = .{ .nth = nth, .of = of_list } }
                else if (eq(name, "nth-last-child"))
                    .{ .nth_last_child = .{ .nth = nth, .of = of_list } }
                else if (eq(name, "nth-of-type"))
                    .{ .nth_of_type = nth }
                else
                    .{ .nth_last_of_type = nth };
            } else if (eq(name, "lang")) {
                var langs: std.ArrayList([]const u8) = .empty;
                // Blink accepts a single language identifier (no strings,
                // wildcards or lists).
                p.skipWs();
                try langs.append(p.arena, try p.ident());
                result = .{ .lang = langs.items };
            } else if (eq(name, "dir")) {
                const d = try p.lowerDup(try p.ident());
                result = if (eq(d, "ltr")) .{ .dir = .ltr } else if (eq(d, "rtl")) .{ .dir = .rtl } else return error.InvalidSelector;
            } else {
                // Unknown functional pseudo-classes (:host(), :state() ...):
                // past their ")" (the "(" and any space after it were taken).
                try p.skipParens(1);
                if (std.mem.startsWith(u8, name, "-webkit-") or std.mem.startsWith(u8, name, "-internal-") or isKnownFunctional(name)) return .never;
                return error.InvalidSelector;
            }
            p.skipWs();
            if (p.peek() != ')') return error.InvalidSelector;
            p.i += 1;
            return result;
        }
        const map = std.StaticStringMap(PseudoClass).initComptime(.{
            .{ "first-child", .first_child },       .{ "last-child", .last_child },           .{ "only-child", .only_child },
            .{ "first-of-type", .first_of_type },   .{ "last-of-type", .last_of_type },       .{ "only-of-type", .only_of_type },
            .{ "root", .root },                     .{ "empty", .empty },                     .{ "any-link", .any_link },
            .{ "-webkit-any-link", .any_link },     .{ "link", .link },                       .{ "local-link", .local_link },
            .{ "visited", .visited },               .{ "target", .target },                   .{ "scope", .scope },
            .{ "hover", .hover },                   .{ "active", .active },                   .{ "focus", .focus },
            .{ "focus-visible", .focus_visible },   .{ "focus-within", .focus_within },       .{ "checked", .checked },
            .{ "indeterminate", .indeterminate },   .{ "default", .default },                 .{ "disabled", .disabled },
            .{ "enabled", .enabled },               .{ "read-write", .read_write },           .{ "read-only", .read_only },
            .{ "placeholder-shown", .placeholder_shown }, .{ "required", .required },        .{ "optional", .optional },
            .{ "valid", .valid },                   .{ "invalid", .invalid },                 .{ "user-valid", .user_valid },
            .{ "user-invalid", .user_invalid },     .{ "in-range", .in_range },               .{ "out-of-range", .out_of_range },
            .{ "open", .open },                     .{ "defined", .defined },                 .{ "-internal-list-box", .internal_list_box },
            .{ "-internal-is-html", .internal_is_html },
            // States that never match without scripting or user interaction.
            .{ "modal", .modal },                   .{ "popover-open", .popover_open },              .{ "fullscreen", .never },
            .{ "picture-in-picture", .never },      .{ "autofill", .never },                  .{ "-webkit-autofill", .never },
            .{ "playing", .never },                 .{ "paused", .never },                    .{ "seeking", .never },
            .{ "buffering", .never },               .{ "stalled", .never },                   .{ "muted", .never },
            .{ "volume-locked", .never },           .{ "blank", .never },                     .{ "target-within", .never },
            .{ "host", .never },                    .{ "closed", .never },                    .{ "future", .never },
            .{ "past", .never },                    .{ "current", .never },                   .{ "xr-overlay", .never },
            .{ "active-view-transition", .never },  .{ "first", .never },                     .{ "left", .never },
            .{ "right", .never },                   .{ "heading", .never },                   .{ "has-slotted", .never },
            .{ "target-current", .never },
        });
        if (map.get(name)) |pc| return pc;
        if (std.mem.startsWith(u8, name, "-webkit-") or std.mem.startsWith(u8, name, "-internal-") or std.mem.startsWith(u8, name, "-moz-")) return .never;
        return error.InvalidSelector;
    }
};

fn isKnownFunctional(name: []const u8) bool {
    const names = [_][]const u8{ "host", "host-context", "state", "active-view-transition-type", "heading", "current" };
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn pseudoElementFromName(name: []const u8) PseudoElement {
    const map = std.StaticStringMap(PseudoElement).initComptime(.{
        .{ "before", .before },                 .{ "after", .after },               .{ "marker", .marker },
        .{ "first-line", .first_line },         .{ "first-letter", .first_letter }, .{ "placeholder", .placeholder },
        .{ "selection", .selection },           .{ "file-selector-button", .file_selector_button }, .{ "backdrop", .backdrop },
        .{ "details-content", .details_content },
    });
    return map.get(name) orelse .other;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn parseNth(s: []const u8) ParseError!Nth {
    if (std.ascii.eqlIgnoreCase(s, "odd")) return .{ .a = 2, .b = 1 };
    if (std.ascii.eqlIgnoreCase(s, "even")) return .{ .a = 2, .b = 0 };
    var compact: [32]u8 = undefined;
    var n: usize = 0;
    for (s) |c| {
        if (c == ' ' or c == '\t' or c == '\n') continue;
        if (n == compact.len) return error.InvalidSelector;
        compact[n] = std.ascii.toLower(c);
        n += 1;
    }
    const t = compact[0..n];
    if (t.len == 0) return error.InvalidSelector;
    if (std.mem.indexOfScalar(u8, t, 'n')) |ni| {
        const a_str = t[0..ni];
        const a: i32 = if (a_str.len == 0 or eq(a_str, "+")) 1 else if (eq(a_str, "-")) -1 else std.fmt.parseInt(i32, a_str, 10) catch return error.InvalidSelector;
        const b_str = t[ni + 1 ..];
        const b: i32 = if (b_str.len == 0) 0 else std.fmt.parseInt(i32, b_str, 10) catch return error.InvalidSelector;
        return .{ .a = a, .b = b };
    }
    return .{ .a = 0, .b = std.fmt.parseInt(i32, t, 10) catch return error.InvalidSelector };
}

fn listMax(list: []const Complex) Specificity {
    var m: Specificity = .{};
    for (list) |cx| m = m.max(cx.specificity);
    return m;
}

fn compoundSpecificity(c: Compound) Specificity {
    var s: Specificity = .{};
    if (c.tag_name != null) s.c += 1;
    if (c.pseudo_element != .none) s.c += 1;
    s.a +|= @intCast(c.ids.len);
    s.b +|= @intCast(c.classes.len + c.attrs.len);
    for ([_][]const PseudoClass{ c.pseudos, c.element_pseudos }) |list| for (list) |pc| {
        switch (pc) {
            .not, .is => |l| s = s.add(listMax(l)),
            .has => |l| {
                var m: Specificity = .{};
                for (l) |r| m = m.max(r.sel.specificity);
                s = s.add(m);
            },
            .nth_child, .nth_last_child => |n| {
                s.b +|= 1;
                if (n.of) |l| s = s.add(listMax(l));
            },
            .where => {},
            else => s.b +|= 1,
        }
    };
    return s;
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

pub fn matchesList(list: []const Complex, el: *Node) bool {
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
        .{"accept"},   .{"accept-charset"}, .{"align"},    .{"alink"},    .{"axis"},     .{"bgcolor"},
        .{"charset"},  .{"checked"},        .{"clear"},    .{"codetype"}, .{"color"},    .{"compact"},
        .{"declare"},  .{"defer"},          .{"dir"},      .{"direction"}, .{"disabled"}, .{"enctype"},
        .{"face"},     .{"frame"},          .{"hreflang"}, .{"http-equiv"}, .{"lang"},    .{"language"},
        .{"link"},     .{"media"},          .{"method"},   .{"multiple"}, .{"nohref"},   .{"noresize"},
        .{"noshade"},  .{"nowrap"},         .{"readonly"}, .{"rel"},      .{"rev"},      .{"rules"},
        .{"scope"},    .{"scrolling"},      .{"selected"}, .{"shape"},    .{"target"},   .{"text"},
        .{"type"},     .{"valign"},         .{"valuetype"}, .{"vlink"},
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
        .substring => a.value.len > 0 and (if (ci) std.ascii.indexOfIgnoreCase(v, a.value) != null else std.mem.indexOf(u8, v, a.value) != null),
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

pub fn isDisabledFormControl(node: *Node) bool {
    const e = &node.data.element;
    if (e.namespace != .html) return false;
    switch (e.tag) {
        .button, .input, .select, .textarea, .fieldset, .optgroup => {},
        .option => {
            if (e.hasAttribute("disabled")) return true;
            if (node.parent) |p| if (p.isHtml(.optgroup) and p.data.element.hasAttribute("disabled")) return true;
            // An option of a disabled select is disabled too.
            var anc = node.parent;
            while (anc) |x| : (anc = x.parent) if (x.isHtml(.select)) return isDisabledFormControl(x);
            return false;
        },
        else => return false,
    }
    if (e.hasAttribute("disabled")) return true;
    if (e.tag == .optgroup) return false;
    // Inside a disabled fieldset, but not inside its first legend.
    var child = node;
    var p = node.parent;
    while (p) |anc| : ({
        child = anc;
        p = anc.parent;
    }) {
        if (anc.isHtml(.fieldset) and anc.data.element.hasAttribute("disabled")) {
            var first_legend: ?*Node = null;
            var c = anc.first_child;
            while (c) |x| : (c = x.next_sibling) if (x.isHtml(.legend)) {
                first_legend = x;
                break;
            };
            if (first_legend == null or first_legend.? != child) return true;
        }
    }
    return false;
}

fn isFormControl(node: *Node) bool {
    return switch (node.data.element.tag) {
        .button, .input, .select, .textarea, .fieldset, .optgroup, .option => node.data.element.namespace == .html,
        else => false,
    };
}

pub fn isListBox(node: *Node) bool {
    const e = &node.data.element;
    if (!node.isHtml(.select)) return false;
    if (e.hasAttribute("multiple")) return true;
    if (e.getAttribute("size")) |s| {
        const v = std.fmt.parseInt(u32, std.mem.trim(u8, s, " \t\n"), 10) catch return false;
        return v > 1;
    }
    return false;
}

fn inputType(e: *const dom.Element) []const u8 {
    return e.getAttribute("type") orelse "text";
}

fn isTextField(e: *const dom.Element) bool {
    if (e.tag == .textarea) return true;
    if (e.tag != .input) return false;
    const t = e.getAttribute("type") orelse return true;
    const text_types = [_][]const u8{ "text", "search", "url", "tel", "email", "password", "number", "date", "month", "week", "time", "datetime-local" };
    for (text_types) |tt| if (std.ascii.eqlIgnoreCase(t, tt)) return true;
    // Unknown types behave as text.
    const known = [_][]const u8{ "hidden", "checkbox", "radio", "file", "submit", "image", "reset", "button", "range", "color" };
    for (known) |k| if (std.ascii.eqlIgnoreCase(t, k)) return false;
    return true;
}

fn typeIs(e: *const dom.Element, t: []const u8) bool {
    return std.ascii.eqlIgnoreCase(inputType(e), t);
}

/// Elements that :required / :optional apply to.
fn supportsRequired(e: *const dom.Element) bool {
    if (e.namespace != .html) return false;
    return switch (e.tag) {
        .select, .textarea => true,
        .input => !(typeIs(e, "hidden") or typeIs(e, "range") or typeIs(e, "color") or typeIs(e, "submit") or typeIs(e, "reset") or typeIs(e, "button") or typeIs(e, "image")),
        else => false,
    };
}

/// Constraint validation (subset): required, pattern-free type checks, ranges and lengths.
pub fn isInvalid(node: *Node) bool {
    const e = &node.data.element;
    if (e.namespace != .html or isDisabledFormControl(node)) return false;
    switch (e.tag) {
        .input => {
            if (e.hasAttribute("readonly")) return false;
            if (typeIs(e, "hidden") or typeIs(e, "submit") or typeIs(e, "reset") or typeIs(e, "button") or typeIs(e, "image")) return false;
            const val = e.currentValue() orelse "";
            if (typeIs(e, "checkbox") or typeIs(e, "radio")) {
                if (!e.hasAttribute("required")) return false;
                if (typeIs(e, "checkbox")) return !e.isChecked();
                // A radio group is valid if any member is checked.
                return !radioGroupChecked(node);
            }
            if (e.hasAttribute("required") and val.len == 0) return true;
            if (val.len == 0) return false;
            if (typeIs(e, "email")) {
                const at = std.mem.indexOfScalar(u8, val, '@') orelse return true;
                if (at == 0 or at == val.len - 1) return true;
            }
            if (typeIs(e, "url")) {
                if (std.mem.indexOf(u8, val, ":") == null) return true;
            }
            // pattern: the whole value must match (text-like types).
            if (e.getAttribute("pattern")) |pat| {
                const t = e.getAttribute("type") orelse "text";
                const text_like = [_][]const u8{ "text", "search", "url", "tel", "email", "password" };
                for (text_like) |tl| if (std.ascii.eqlIgnoreCase(t, tl)) {
                    if (@import("regex.zig").fullMatch(std.heap.page_allocator, pat, val)) |ok| if (!ok) return true;
                };
            }
            if (typeIs(e, "number") or typeIs(e, "range")) {
                const x = std.fmt.parseFloat(f64, std.mem.trim(u8, val, " ")) catch return typeIs(e, "number");
                if (e.getAttribute("min")) |m| if (std.fmt.parseFloat(f64, m) catch null) |mn| if (x < mn) return true;
                if (e.getAttribute("max")) |m| if (std.fmt.parseFloat(f64, m) catch null) |mx| if (x > mx) return true;
            }
            if (e.getAttribute("minlength")) |ml| if (std.fmt.parseInt(usize, ml, 10) catch null) |n| {
                if (val.len > 0 and val.len < n and e.hasAttribute("value")) {
                    // minlength only applies to user edits.
                }
            };
            return false;
        },
        .textarea => {
            if (e.hasAttribute("readonly")) return false;
            return e.hasAttribute("required") and node.first_child == null;
        },
        .select => {
            if (!e.hasAttribute("required")) return false;
            // Invalid when the selected option is a placeholder (empty value).
            var it: ?*Node = node.first_child;
            var selected: ?*Node = null;
            var first: ?*Node = null;
            while (it) |n| : (it = n.nextInTree(node)) {
                if (!n.isHtml(.option)) continue;
                if (first == null) first = n;
                if (n.data.element.selected) selected = n;
            }
            const opt = selected orelse first orelse return true;
            if (opt.data.element.getAttribute("value")) |v| return v.len == 0;
            const txt = opt.textContent(std.heap.page_allocator) catch return false;
            defer std.heap.page_allocator.free(txt);
            return std.mem.trim(u8, txt, " \t\n\r").len == 0 and opt == first and !isListBox(node);
        },
        .form, .fieldset => {
            var it: ?*Node = node.first_child;
            while (it) |n| : (it = n.nextInTree(node)) {
                if (n.isElement() and (n.isHtml(.input) or n.isHtml(.select) or n.isHtml(.textarea)) and isInvalid(n)) return true;
            }
            return false;
        },
        else => return false,
    }
}

/// A <textarea>'s value is empty (its edited value, else its text).
fn textareaEmpty(node: *Node) bool {
    const e = &node.data.element;
    if (e.form) |f| if (f.value) |val| return val.items.len == 0;
    return node.first_child == null;
}

fn radioGroupChecked(node: *Node) bool {
    const e = &node.data.element;
    const name = e.getAttribute("name") orelse return e.isChecked();
    // Search the form owner (or document) for checked radios with the same name.
    var root = node;
    while (root.parent) |p| : (root = p) {
        if (p.isHtml(.form)) {
            root = p;
            break;
        }
    }
    var it: ?*Node = root;
    while (it) |n| : (it = n.nextInTree(root)) {
        if (!n.isHtml(.input)) continue;
        const ne = &n.data.element;
        if (!typeIs(ne, "radio")) continue;
        if (ne.getAttribute("name")) |nn| if (eq(nn, name) and ne.isChecked()) return true;
    }
    return false;
}

fn validatable(node: *Node) bool {
    const e = &node.data.element;
    if (e.namespace != .html) return false;
    return switch (e.tag) {
        .input => !(typeIs(e, "hidden") or typeIs(e, "reset") or typeIs(e, "button") or e.hasAttribute("readonly")) and !isDisabledFormControl(node),
        .select, .textarea, .button => !isDisabledFormControl(node),
        .form, .fieldset => true,
        else => false,
    };
}

fn rangeState(node: *Node) ?bool {
    const e = &node.data.element;
    if (!node.isHtml(.input)) return null;
    const ranged = typeIs(e, "number") or typeIs(e, "range") or typeIs(e, "date") or typeIs(e, "month") or typeIs(e, "week") or typeIs(e, "time") or typeIs(e, "datetime-local");
    if (!ranged) return null;
    // Blink treats every number/date/time input as range-limited.
    const val = e.currentValue() orelse return true;
    const x = std.fmt.parseFloat(f64, std.mem.trim(u8, val, " ")) catch return true;
    if (e.getAttribute("min")) |m| if (std.fmt.parseFloat(f64, m) catch null) |mn| if (x < mn) return false;
    if (e.getAttribute("max")) |m| if (std.fmt.parseFloat(f64, m) catch null) |mx| if (x > mx) return false;
    return true;
}

/// The directionality of an element (HTML: the dir attribute, inherited;
/// `auto` and <bdi> take the first strong character of the text).
fn isRtl(el: *Node) bool {
    var p: ?*Node = el;
    while (p) |n| : (p = n.parent) {
        const e = n.asElement() orelse continue;
        if (e.getAttribute("dir")) |d| {
            if (std.ascii.eqlIgnoreCase(d, "rtl")) return true;
            if (std.ascii.eqlIgnoreCase(d, "ltr")) return false;
            if (std.ascii.eqlIgnoreCase(d, "auto")) return firstStrongRtl(n) orelse false;
        }
        if (e.tag == .bdi and e.namespace == .html) return firstStrongRtl(n) orelse false;
    }
    return false;
}

/// Whether the first strong character of an element's text is RTL (null
/// when there is none).
fn firstStrongRtl(root: *Node) ?bool {
    var it: ?*Node = root.first_child;
    while (it) |n| : (it = n.nextInTree(root)) {
        if (n.data != .text) continue;
        var u = std.unicode.Utf8View.initUnchecked(n.textData()).iterator();
        while (u.nextCodepoint()) |c| {
            if ((c >= 0x0590 and c <= 0x08FF) or (c >= 0xFB1D and c <= 0xFDFF) or (c >= 0xFE70 and c <= 0xFEFF)) return true;
            if ((c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or (c >= 0xC0 and c <= 0x24F) or (c >= 0x370 and c <= 0x58F) or (c >= 0x3040 and c <= 0x9FFF)) return false;
        }
    }
    return null;
}

/// Inside an editing host (contenteditable="" / true / plaintext-only).
fn isEditable(el: *Node) bool {
    var p: ?*Node = el;
    while (p) |n| : (p = n.parent) {
        const e = n.asElement() orelse continue;
        const ce = e.getAttribute("contenteditable") orelse continue;
        if (std.ascii.eqlIgnoreCase(ce, "false")) return false;
        if (ce.len == 0 or std.ascii.eqlIgnoreCase(ce, "true") or std.ascii.eqlIgnoreCase(ce, "plaintext-only")) return true;
    }
    return false;
}

fn elementLang(el: *Node) []const u8 {
    var p: ?*Node = el;
    while (p) |n| : (p = n.parent) {
        const e = n.asElement() orelse continue;
        if (e.getAttribute("lang")) |l| return l;
        for (e.attributes.items) |a| if (a.namespace == .xml and eq(a.name, "lang")) return a.value;
    }
    return "";
}

fn langMatches(lang: []const u8, range: []const u8) bool {
    if (range.len == 0) return lang.len == 0;
    if (eq(range, "*")) return lang.len > 0;
    if (std.ascii.startsWithIgnoreCase(range, "*-")) {
        return std.ascii.indexOfIgnoreCase(lang, range[1..]) != null;
    }
    if (lang.len < range.len) return false;
    if (!std.ascii.eqlIgnoreCase(lang[0..range.len], range)) return false;
    return lang.len == range.len or lang[range.len] == '-';
}

fn isAncestorOrSelf(anc: *Node, n: *Node) bool {
    return anc.isInclusiveAncestorOf(n);
}

fn isDefaultButton(node: *Node) bool {
    // The first submit button of its form.
    var form: ?*Node = node.parent;
    while (form) |f| : (form = f.parent) if (f.isHtml(.form)) break;
    const root = form orelse return false;
    var it: ?*Node = root;
    while (it) |n| : (it = n.nextInTree(root)) {
        const e = n.asElement() orelse continue;
        const submit = (e.tag == .button and (e.getAttribute("type") == null or std.ascii.eqlIgnoreCase(e.getAttribute("type").?, "submit"))) or
            (e.tag == .input and (typeIs(e, "submit") or typeIs(e, "image")));
        if (submit and e.namespace == .html) return n == node;
    }
    return false;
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
        .defined => e.namespace != .html or std.mem.indexOfScalar(u8, e.local_name, '-') == null,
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

test "parse and match" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const list = try parseList(arena.allocator(), ":is(ol, ul) ul, input[type=\"hidden\" i]");
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqual(@as(u10, 2), list[0].specificity.c);
    try std.testing.expectEqual(@as(u10, 1), list[1].specificity.b);

    const parser = @import("../html/parser.zig");
    const doc = try parser.parse(gpa, "<ol><li><ul id=x></ul></ol><input type=HIDDEN id=y><p class=a><b></b></p>", .{});
    defer doc.destroy();
    const body = doc.body().?;
    const ul = body.first_child.?.first_child.?.first_child.?;
    try std.testing.expect(matches(list[0], ul));
    try std.testing.expect(matches(list[1], body.first_child.?.next_sibling.?));
    const has = try parseList(arena.allocator(), "p:has(> b), .\\61 ");
    try std.testing.expect(matches(has[0], body.last_child.?));
    try std.testing.expect(matches(has[1], body.last_child.?));
    const parent = try parseList(arena.allocator(), "p");
    const nested = try parseListOpts(arena.allocator(), "> b, &.a", .{ .nest_parent = parent });
    try std.testing.expect(matches(nested[0], body.last_child.?.first_child.?));
    try std.testing.expect(matches(nested[1], body.last_child.?));
}
