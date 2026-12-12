//! Parsing CSS selectors (Selectors Level 4 + nesting) and their
//! specificity.

const std = @import("std");
const selector = @import("selector.zig");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Tag = dom.Tag;
const Specificity = selector.Specificity;
const Combinator = selector.Combinator;
const AttrSelector = selector.AttrSelector;
const NsMatch = selector.NsMatch;
const PseudoClass = selector.PseudoClass;
const Relative = selector.Relative;
const Nth = selector.Nth;
const PseudoElement = selector.PseudoElement;
const Compound = selector.Compound;
const Complex = selector.Complex;
const ParseError = selector.ParseError;
const Options = selector.Options;
const eq = selector.eq;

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
                const end = std.mem.findPos(u8, p.s, p.i + 2, "*/") orelse p.s.len - 2;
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
        errdefer list.deinit(tmp);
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
        errdefer list.deinit(p.arena);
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
        errdefer compounds.deinit(tmp);
        var combinators: std.ArrayList(Combinator) = .empty;
        errdefer combinators.deinit(tmp);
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
        errdefer ids.deinit(tmp);
        var classes: std.ArrayList([]const u8) = .empty;
        errdefer classes.deinit(tmp);
        var attrs: std.ArrayList(AttrSelector) = .empty;
        errdefer attrs.deinit(tmp);
        var pseudos: std.ArrayList(PseudoClass) = .empty;
        errdefer pseudos.deinit(tmp);
        var el_pseudos: std.ArrayList(PseudoClass) = .empty;
        errdefer el_pseudos.deinit(tmp);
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
                if (depth == 1) return;
                if (depth == 0) return error.InvalidSelector;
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
        errdefer list.deinit(p.arena);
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

    /// The argument of :nth-child() and the like (`name`), up to the ")":
    /// An+B, optionally followed by `of <selector-list>`.
    fn nthPseudo(p: *Parser, name: []const u8) ParseError!PseudoClass {
        const start = p.i;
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
        if (std.mem.find(u8, arg, " of ")) |k| {
            nth_text = arg[0..k];
            if (!(eq(name, "nth-child") or eq(name, "nth-last-child"))) return error.InvalidSelector;
            var sub: Parser = .{ .arena = p.arena, .s = arg[k + 4 ..], .opts = p.opts, .depth = p.depth };
            of_list = try sub.selectorList(false);
            sub.skipWs();
            if (sub.i != sub.s.len) return error.InvalidSelector;
        }
        p.i = end;
        const nth = try parseNth(std.mem.trim(u8, nth_text, " \t\n"));
        return if (eq(name, "nth-child"))
            .{ .nth_child = .{ .nth = nth, .of = of_list } }
        else if (eq(name, "nth-last-child"))
            .{ .nth_last_child = .{ .nth = nth, .of = of_list } }
        else if (eq(name, "nth-of-type"))
            .{ .nth_of_type = nth }
        else
            .{ .nth_last_of_type = nth };
    }

    fn pseudoClass(p: *Parser, name: []const u8) ParseError!PseudoClass {
        if (p.peek() == '(') {
            p.i += 1;
            p.skipWs();
            const result: PseudoClass = if (eq(name, "not"))
                .{ .not = try p.selectorList(false) }
            else if (eq(name, "is") or eq(name, "matches") or eq(name, "-webkit-any"))
                .{ .is = try p.forgivingList() }
            else if (eq(name, "where"))
                .{ .where = try p.forgivingList() }
            else if (eq(name, "has"))
                .{ .has = try p.relativeList() }
            else if (eq(name, "nth-child") or eq(name, "nth-last-child") or eq(name, "nth-of-type") or eq(name, "nth-last-of-type"))
                try p.nthPseudo(name)
            else if (eq(name, "lang")) lang: {
                var langs: std.ArrayList([]const u8) = .empty;
                errdefer langs.deinit(p.arena);
                // Blink accepts a single language identifier (no strings,
                // wildcards or lists).
                p.skipWs();
                try langs.append(p.arena, try p.ident());
                break :lang .{ .lang = langs.items };
            } else if (eq(name, "dir")) dir: {
                const d = try p.lowerDup(try p.ident());
                break :dir if (eq(d, "ltr")) .{ .dir = .ltr } else if (eq(d, "rtl")) .{ .dir = .rtl } else return error.InvalidSelector;
            } else {
                // Unknown functional pseudo-classes (:host(), :state() ...):
                // past their ")" (the "(" and any space after it were taken).
                try p.skipParens(1);
                if (std.mem.startsWith(u8, name, "-webkit-") or std.mem.startsWith(u8, name, "-internal-") or isKnownFunctional(name)) return .never;
                return error.InvalidSelector;
            };
            p.skipWs();
            if (p.peek() != ')') return error.InvalidSelector;
            p.i += 1;
            return result;
        }
        const map = std.StaticStringMap(PseudoClass).initComptime(.{
            .{ "first-child", .first_child },             .{ "last-child", .last_child },        .{ "only-child", .only_child },
            .{ "first-of-type", .first_of_type },         .{ "last-of-type", .last_of_type },    .{ "only-of-type", .only_of_type },
            .{ "root", .root },                           .{ "empty", .empty },                  .{ "any-link", .any_link },
            .{ "-webkit-any-link", .any_link },           .{ "link", .link },                    .{ "local-link", .local_link },
            .{ "visited", .visited },                     .{ "target", .target },                .{ "scope", .scope },
            .{ "hover", .hover },                         .{ "active", .active },                .{ "focus", .focus },
            .{ "focus-visible", .focus_visible },         .{ "focus-within", .focus_within },    .{ "checked", .checked },
            .{ "indeterminate", .indeterminate },         .{ "default", .default },              .{ "disabled", .disabled },
            .{ "enabled", .enabled },                     .{ "read-write", .read_write },        .{ "read-only", .read_only },
            .{ "placeholder-shown", .placeholder_shown }, .{ "required", .required },            .{ "optional", .optional },
            .{ "valid", .valid },                         .{ "invalid", .invalid },              .{ "user-valid", .user_valid },
            .{ "user-invalid", .user_invalid },           .{ "in-range", .in_range },            .{ "out-of-range", .out_of_range },
            .{ "open", .open },                           .{ "defined", .defined },              .{ "-internal-list-box", .internal_list_box },
            .{ "-internal-is-html", .internal_is_html },
            // States that never match without scripting or user interaction.
             .{ "modal", .modal },                  .{ "popover-open", .popover_open },
            .{ "fullscreen", .never },                    .{ "picture-in-picture", .never },     .{ "autofill", .never },
            .{ "-webkit-autofill", .never },              .{ "playing", .never },                .{ "paused", .never },
            .{ "seeking", .never },                       .{ "buffering", .never },              .{ "stalled", .never },
            .{ "muted", .never },                         .{ "volume-locked", .never },          .{ "blank", .never },
            .{ "target-within", .never },                 .{ "host", .never },                   .{ "closed", .never },
            .{ "future", .never },                        .{ "past", .never },                   .{ "current", .never },
            .{ "xr-overlay", .never },                    .{ "active-view-transition", .never }, .{ "first", .never },
            .{ "left", .never },                          .{ "right", .never },                  .{ "heading", .never },
            .{ "has-slotted", .never },                   .{ "target-current", .never },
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
        .{ "before", .before },                   .{ "after", .after },                               .{ "marker", .marker },
        .{ "first-line", .first_line },           .{ "first-letter", .first_letter },                 .{ "placeholder", .placeholder },
        .{ "selection", .selection },             .{ "file-selector-button", .file_selector_button }, .{ "backdrop", .backdrop },
        .{ "details-content", .details_content },
    });
    return map.get(name) orelse .other;
}

fn parseNth(s: []const u8) ParseError!Nth {
    if (std.ascii.eqlIgnoreCase(s, "odd")) return .{ .a = 2, .b = 1 };
    if (std.ascii.eqlIgnoreCase(s, "even")) return .{ .a = 2, .b = 0 };
    var compact_buf: [32]u8 = undefined;
    var n: usize = 0;
    for (s) |c| {
        if (c == ' ' or c == '\t' or c == '\n') continue;
        if (n == compact_buf.len) return error.InvalidSelector;
        compact_buf[n] = std.ascii.toLower(c);
        n += 1;
    }
    const t = compact_buf[0..n];
    if (t.len == 0) return error.InvalidSelector;
    if (std.mem.findScalar(u8, t, 'n')) |ni| {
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
