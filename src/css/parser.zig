//! CSS parser (CSS Syntax Module Level 3, section 5): turns tokens into
//! component values, rules and declarations. Interpretation of preludes and
//! declaration values happens elsewhere (selectors, properties, media).

const std = @import("std");
const Allocator = std.mem.Allocator;
const tok = @import("tokenizer.zig");
const Token = tok.Token;

pub const BlockKind = enum { paren, bracket, brace };

pub const ComponentValue = union(enum) {
    token: Token,
    function: Function,
    block: Block,

    pub const Function = struct { name: []const u8, args: []const ComponentValue };
    pub const Block = struct { kind: BlockKind, items: []const ComponentValue };

    pub fn isWs(cv: ComponentValue) bool {
        return cv == .token and cv.token == .whitespace;
    }

    pub fn isDelim(cv: ComponentValue, c: u21) bool {
        return cv == .token and cv.token.isDelim(c);
    }

    pub fn isIdent(cv: ComponentValue, name: []const u8) bool {
        return cv == .token and cv.token.isIdent(name);
    }

    pub fn isFunction(cv: ComponentValue, name: []const u8) bool {
        return cv == .function and std.ascii.eqlIgnoreCase(cv.function.name, name);
    }
};

pub const Declaration = struct {
    name: []const u8,
    value: []const ComponentValue,
    important: bool,
};

pub const QualifiedRule = struct {
    prelude: []const ComponentValue,
    decls: []const Declaration,
    rules: []const Rule,
};

pub const AtRule = struct {
    name: []const u8,
    prelude: []const ComponentValue,
    /// The `{}` block (null for statement at-rules like @import).
    block: ?[]const ComponentValue,
};

pub const Rule = union(enum) {
    qualified: QualifiedRule,
    at: AtRule,
};

/// Parses a stylesheet into a list of top-level rules.
pub fn parseStylesheet(arena: Allocator, text: []const u8) ![]const Rule {
    // The tokens of a large sheet are only read while it is parsed (the
    // rules hold copies): they aren't kept in the arena.
    const tmp: Allocator = if (text.len >= 4096) std.heap.page_allocator else arena;
    var list: std.ArrayList(Token) = .empty;
    defer if (text.len >= 4096) list.deinit(tmp);
    try tok.Tokenizer.allInto(arena, tmp, &list, text);
    var p: Parser = .{ .arena = arena, .toks = list.items };
    return p.ruleList(true);
}

/// Parses the contents of a block or style attribute as declarations (and
/// nested rules).
pub fn parseDeclarationList(arena: Allocator, text: []const u8) !struct { decls: []const Declaration, rules: []const Rule } {
    const toks = try tok.Tokenizer.all(arena, text);
    var p: Parser = .{ .arena = arena, .toks = toks };
    var decls: std.ArrayList(Declaration) = .empty;
    var rules: std.ArrayList(Rule) = .empty;
    try p.blockContents(&decls, &rules);
    return .{ .decls = decls.items, .rules = rules.items };
}

/// Parses a list of component values (e.g. a property value).
pub fn parseComponentValues(arena: Allocator, text: []const u8) ![]const ComponentValue {
    const toks = try tok.Tokenizer.all(arena, text);
    var p: Parser = .{ .arena = arena, .toks = toks };
    var list: std.ArrayList(ComponentValue) = .empty;
    while (!p.atEnd()) try list.append(arena, try p.componentValue());
    return list.items;
}

/// Parses the declarations inside an already-parsed `{}` block's items.
pub fn parseBlockItems(arena: Allocator, items: []const ComponentValue) !struct { decls: []const Declaration, rules: []const Rule } {
    // Re-tokenize from component values by flattening them back to tokens.
    var flat: std.ArrayList(Token) = .empty;
    try flatten(arena, items, &flat);
    var p: Parser = .{ .arena = arena, .toks = flat.items };
    var decls: std.ArrayList(Declaration) = .empty;
    var rules: std.ArrayList(Rule) = .empty;
    try p.blockContents(&decls, &rules);
    return .{ .decls = decls.items, .rules = rules.items };
}

/// Parses an already-parsed `{}` block's items as a rule list (for
/// conditional group rules like @media).
pub fn parseRuleListItems(arena: Allocator, items: []const ComponentValue) ![]const Rule {
    var flat: std.ArrayList(Token) = .empty;
    try flatten(arena, items, &flat);
    var p: Parser = .{ .arena = arena, .toks = flat.items };
    return p.ruleList(false);
}

pub fn flatten(arena: Allocator, items: []const ComponentValue, out: *std.ArrayList(Token)) !void {
    for (items) |cv| switch (cv) {
        .token => |t| try out.append(arena, t),
        .function => |f| {
            try out.append(arena, .{ .function = f.name });
            try flatten(arena, f.args, out);
            try out.append(arena, .rparen);
        },
        .block => |b| {
            try out.append(arena, switch (b.kind) {
                .paren => .lparen,
                .bracket => .lbracket,
                .brace => .lbrace,
            });
            try flatten(arena, b.items, out);
            try out.append(arena, switch (b.kind) {
                .paren => .rparen,
                .bracket => .rbracket,
                .brace => .rbrace,
            });
        },
    };
}

/// Blocks in blocks past which what's inside is left out (each level costs
/// stack, here and wherever the values are read).
const max_depth = 128;

const Parser = struct {
    arena: Allocator,
    toks: []const Token,
    i: usize = 0,
    depth: usize = 0,

    fn atEnd(p: *const Parser) bool {
        return p.i >= p.toks.len;
    }

    fn peek(p: *const Parser) Token {
        return if (p.i < p.toks.len) p.toks[p.i] else .eof;
    }

    fn take(p: *Parser) Token {
        const t = p.peek();
        if (p.i < p.toks.len) p.i += 1;
        return t;
    }

    fn ruleList(p: *Parser, top_level: bool) Allocator.Error![]const Rule {
        var rules: std.ArrayList(Rule) = .empty;
        while (!p.atEnd()) {
            const t = p.peek();
            switch (t) {
                .whitespace => _ = p.take(),
                .cdo, .cdc => {
                    if (top_level) {
                        _ = p.take();
                        continue;
                    }
                    if (try p.qualifiedRule(false)) |r| try rules.append(p.arena, .{ .qualified = r });
                },
                .at_keyword => try rules.append(p.arena, .{ .at = try p.atRule() }),
                else => {
                    if (try p.qualifiedRule(false)) |r| try rules.append(p.arena, .{ .qualified = r });
                },
            }
        }
        return rules.items;
    }

    fn atRule(p: *Parser) Allocator.Error!AtRule {
        const name = p.take().at_keyword;
        var prelude: std.ArrayList(ComponentValue) = .empty;
        while (true) {
            const t = p.peek();
            switch (t) {
                .eof => return .{ .name = name, .prelude = prelude.items, .block = null },
                .semicolon => {
                    _ = p.take();
                    return .{ .name = name, .prelude = prelude.items, .block = null };
                },
                .lbrace => {
                    _ = p.take();
                    const items = try p.blockItems(.rbrace);
                    return .{ .name = name, .prelude = trimWs(prelude.items), .block = items };
                },
                else => try prelude.append(p.arena, try p.componentValue()),
            }
        }
    }

    /// Consumes a qualified rule. `nested`: inside a declaration block, where
    /// a `;` ends the (invalid) rule.
    fn qualifiedRule(p: *Parser, nested: bool) Allocator.Error!?QualifiedRule {
        var prelude: std.ArrayList(ComponentValue) = .empty;
        try prelude.ensureTotalCapacityPrecise(p.arena, p.countUntil(.lbrace, if (nested) .semicolon else .lbrace));
        while (true) {
            const t = p.peek();
            switch (t) {
                .eof => return null,
                .semicolon => if (nested) {
                    _ = p.take();
                    return null;
                } else {
                    try prelude.append(p.arena, try p.componentValue());
                },
                .rbrace => if (nested) {
                    // (A stray "}" in a declaration list: taken, or the list
                    // would ask for a rule here again and again.)
                    _ = p.take();
                    return null;
                } else {
                    try prelude.append(p.arena, try p.componentValue());
                },
                .lbrace => {
                    _ = p.take();
                    var decls: std.ArrayList(Declaration) = .empty;
                    var rules: std.ArrayList(Rule) = .empty;
                    // The block's tokens are read as declarations and rules
                    // where they are (not made into component values and
                    // back into tokens first, which gives the same tokens).
                    if (p.blockEnd()) |end| {
                        var sub: Parser = .{ .arena = p.arena, .toks = p.toks[p.i..end] };
                        try sub.blockContents(&decls, &rules);
                        p.i = @min(end + 1, p.toks.len);
                        return .{ .prelude = trimWs(prelude.items), .decls = decls.items, .rules = rules.items };
                    }
                    const items = try p.blockItems(.rbrace);
                    var flat: std.ArrayList(Token) = .empty;
                    try flatten(p.arena, items, &flat);
                    var sub: Parser = .{ .arena = p.arena, .toks = flat.items };
                    try sub.blockContents(&decls, &rules);
                    return .{ .prelude = trimWs(prelude.items), .decls = decls.items, .rules = rules.items };
                },
                else => try prelude.append(p.arena, try p.componentValue()),
            }
        }
    }

    /// Items of a simple block up to the matching close token.
    /// Past the end of the block just opened (and the blocks in it), with
    /// no recursion.
    fn skipBlock(p: *Parser) void {
        var open: usize = 1;
        while (open > 0) switch (p.take()) {
            .eof => return,
            .lbrace, .lbracket, .lparen, .function => open += 1,
            .rbrace, .rbracket, .rparen => open -= 1,
            else => {},
        };
    }

    /// The index of the `}` that closes the `{}` block just opened (the
    /// number of tokens when nothing does), paired as blockItems() pairs
    /// them: a closing token closes the innermost open block or function
    /// when it is of its kind, and is a plain token otherwise. Null when
    /// blocks are nested deep in it (blockItems() leaves out what is past
    /// max_depth).
    fn blockEnd(p: *const Parser) ?usize {
        const Tag = std.meta.Tag(Token);
        var stack: [32]Tag = undefined;
        stack[0] = .rbrace;
        var n: usize = 1;
        var j = p.i;
        while (j < p.toks.len) : (j += 1) {
            const tag: Tag = p.toks[j];
            const close: Tag = switch (tag) {
                .lbrace => .rbrace,
                .lbracket => .rbracket,
                .lparen, .function => .rparen,
                .rbrace, .rbracket, .rparen => {
                    if (tag == stack[n - 1]) {
                        n -= 1;
                        if (n == 0) return j;
                    }
                    continue;
                },
                else => continue,
            };
            if (n == stack.len) return null;
            stack[n] = close;
            n += 1;
        }
        return p.toks.len;
    }

    /// How many component values follow up to a `stop` token outside blocks
    /// and functions (or the end): the room a list of them needs (a list
    /// grown one by one is copied again and again). An estimate past deep
    /// nesting.
    fn countUntil(p: *const Parser, stop: std.meta.Tag(Token), or_stop: std.meta.Tag(Token)) usize {
        const Tag = std.meta.Tag(Token);
        var stack: [32]Tag = undefined;
        var n: usize = 0;
        var count: usize = 0;
        var j = p.i;
        while (j < p.toks.len) : (j += 1) {
            const tag: Tag = p.toks[j];
            if (n == 0) {
                if (tag == stop or tag == or_stop) break;
                count += 1;
            }
            const close: Tag = switch (tag) {
                .lbrace => .rbrace,
                .lbracket => .rbracket,
                .lparen, .function => .rparen,
                .rbrace, .rbracket, .rparen => {
                    if (n > 0 and tag == stack[n - 1]) n -= 1;
                    continue;
                },
                else => continue,
            };
            if (n == stack.len) break;
            stack[n] = close;
            n += 1;
        }
        return count;
    }

    fn blockItems(p: *Parser, close: std.meta.Tag(Token)) Allocator.Error![]const ComponentValue {
        var items: std.ArrayList(ComponentValue) = .empty;
        while (true) {
            const t = p.peek();
            if (t == .eof) break;
            if (std.meta.activeTag(t) == close) {
                _ = p.take();
                break;
            }
            try items.append(p.arena, try p.componentValue());
        }
        return items.items;
    }

    fn componentValue(p: *Parser) Allocator.Error!ComponentValue {
        const t = p.take();
        switch (t) {
            .lbrace, .lbracket, .lparen, .function => if (p.depth >= max_depth) {
                p.skipBlock();
                return switch (t) {
                    .function => |name| .{ .function = .{ .name = name, .args = &.{} } },
                    .lbrace => .{ .block = .{ .kind = .brace, .items = &.{} } },
                    .lbracket => .{ .block = .{ .kind = .bracket, .items = &.{} } },
                    else => .{ .block = .{ .kind = .paren, .items = &.{} } },
                };
            },
            else => {},
        }
        p.depth += 1;
        defer p.depth -= 1;
        switch (t) {
            .lbrace => return .{ .block = .{ .kind = .brace, .items = try p.blockItems(.rbrace) } },
            .lbracket => return .{ .block = .{ .kind = .bracket, .items = try p.blockItems(.rbracket) } },
            .lparen => return .{ .block = .{ .kind = .paren, .items = try p.blockItems(.rparen) } },
            .function => |name| return .{ .function = .{ .name = name, .args = try p.blockItems(.rparen) } },
            else => return .{ .token = t },
        }
    }

    /// Declaration block contents (with CSS nesting): declarations and
    /// nested rules, in order.
    fn blockContents(p: *Parser, decls: *std.ArrayList(Declaration), rules: *std.ArrayList(Rule)) Allocator.Error!void {
        while (!p.atEnd()) {
            const t = p.peek();
            switch (t) {
                .whitespace, .semicolon => _ = p.take(),
                .at_keyword => try rules.append(p.arena, .{ .at = try p.atRule() }),
                .ident => {
                    // Try a declaration; if it fails, it may be a nested rule
                    // (e.g. `div:hover {}`).
                    const save = p.i;
                    if (try p.declaration()) |d| {
                        try decls.append(p.arena, d);
                    } else {
                        p.i = save;
                        if (try p.looksLikeRule()) {
                            if (try p.qualifiedRule(true)) |r| try rules.append(p.arena, .{ .qualified = r });
                        } else p.skipToSemicolon();
                    }
                },
                else => {
                    if (try p.qualifiedRule(true)) |r| try rules.append(p.arena, .{ .qualified = r });
                },
            }
        }
    }

    /// Whether a `{` block starts before the next `;` at this level.
    fn looksLikeRule(p: *Parser) !bool {
        var j = p.i;
        var depth: usize = 0;
        while (j < p.toks.len) : (j += 1) {
            switch (p.toks[j]) {
                .function, .lparen, .lbracket => depth += 1,
                .rparen, .rbracket => if (depth > 0) {
                    depth -= 1;
                },
                .lbrace => if (depth == 0) return true,
                .semicolon => if (depth == 0) return false,
                else => {},
            }
        }
        return false;
    }

    fn skipToSemicolon(p: *Parser) void {
        while (!p.atEnd()) {
            const t = p.peek();
            if (t == .semicolon) {
                _ = p.take();
                return;
            }
            _ = p.componentValue() catch return;
        }
    }

    /// Consumes a declaration ending at `;` or the end. Returns null (with
    /// the position unspecified) if it is not a valid declaration.
    fn declaration(p: *Parser) Allocator.Error!?Declaration {
        const name = p.take().ident;
        while (p.peek() == .whitespace) _ = p.take();
        if (p.peek() != .colon) return null;
        _ = p.take();
        var value: std.ArrayList(ComponentValue) = .empty;
        // (A `{` ends what a property that isn't a custom one can hold.)
        try value.ensureTotalCapacityPrecise(p.arena, p.countUntil(.semicolon, if (std.mem.startsWith(u8, name, "--")) .semicolon else .lbrace));
        while (!p.atEnd() and p.peek() != .semicolon) {
            // A `{}` block in a normal property's value means this is
            // actually a nested rule (custom properties may hold blocks).
            if (p.peek() == .lbrace and !std.mem.startsWith(u8, name, "--")) return null;
            try value.append(p.arena, try p.componentValue());
        }
        if (!p.atEnd()) _ = p.take(); // ;
        var items: []const ComponentValue = value.items;
        // Trailing whitespace and !important.
        items = trimWsEnd(items);
        var important = false;
        if (items.len >= 2) {
            const last = items[items.len - 1];
            var k = items.len - 2;
            while (k > 0 and items[k].isWs()) k -= 1;
            if (last.isIdent("important") and items[k].isDelim('!')) {
                important = true;
                items = trimWsEnd(items[0..k]);
            }
        }
        if (!std.mem.startsWith(u8, name, "--")) items = trimWs(items) else items = trimWsStart(items);
        return .{ .name = name, .value = items, .important = important };
    }
};

pub fn trimWs(items: []const ComponentValue) []const ComponentValue {
    return trimWsEnd(trimWsStart(items));
}

fn trimWsStart(items: []const ComponentValue) []const ComponentValue {
    var a: usize = 0;
    while (a < items.len and items[a].isWs()) a += 1;
    return items[a..];
}

fn trimWsEnd(items: []const ComponentValue) []const ComponentValue {
    var e = items.len;
    while (e > 0 and items[e - 1].isWs()) e -= 1;
    return items[0..e];
}

/// Splits component values at top-level commas.
pub fn splitCommas(arena: Allocator, items: []const ComponentValue) ![]const []const ComponentValue {
    var out: std.ArrayList([]const ComponentValue) = .empty;
    var start: usize = 0;
    for (items, 0..) |cv, i| {
        if (cv == .token and cv.token == .comma) {
            try out.append(arena, trimWs(items[start..i]));
            start = i + 1;
        }
    }
    try out.append(arena, trimWs(items[start..]));
    return out.items;
}

/// Serializes component values back to CSS text (for selectors, custom
/// properties and unparsed values).
pub fn serialize(w: *std.Io.Writer, items: []const ComponentValue) std.Io.Writer.Error!void {
    for (items) |cv| try serializeOne(w, cv);
}

pub fn serializeOne(w: *std.Io.Writer, cv: ComponentValue) std.Io.Writer.Error!void {
    switch (cv) {
        .token => |t| try serializeToken(w, t),
        .function => |f| {
            try tok.writeIdent(w, f.name);
            try w.writeByte('(');
            try serialize(w, f.args);
            try w.writeByte(')');
        },
        .block => |b| {
            try w.writeByte(switch (b.kind) {
                .paren => '(',
                .bracket => '[',
                .brace => '{',
            });
            try serialize(w, b.items);
            try w.writeByte(switch (b.kind) {
                .paren => ')',
                .bracket => ']',
                .brace => '}',
            });
        },
    }
}

pub fn serializeToken(w: *std.Io.Writer, t: Token) std.Io.Writer.Error!void {
    switch (t) {
        .ident => |s| try tok.writeIdent(w, s),
        .function => |s| {
            try tok.writeIdent(w, s);
            try w.writeByte('(');
        },
        .at_keyword => |s| {
            try w.writeByte('@');
            try tok.writeIdent(w, s);
        },
        .hash => |h| {
            try w.writeByte('#');
            try tok.writeIdent(w, h.value);
        },
        .string => |s| try tok.writeString(w, s),
        .bad_string => {},
        .url => |s| {
            try w.writeAll("url(");
            try tok.writeString(w, s);
            try w.writeByte(')');
        },
        .bad_url => {},
        .delim => |c| {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(c, &buf) catch 0;
            try w.writeAll(buf[0..n]);
        },
        .number => |n| try writeNumber(w, n.value),
        .percentage => |n| {
            try writeNumber(w, n.value);
            try w.writeByte('%');
        },
        .dimension => |d| {
            try writeNumber(w, d.num.value);
            try tok.writeIdent(w, d.unit);
        },
        .whitespace => try w.writeByte(' '),
        .cdo => try w.writeAll("<!--"),
        .cdc => try w.writeAll("-->"),
        .colon => try w.writeByte(':'),
        .semicolon => try w.writeByte(';'),
        .comma => try w.writeByte(','),
        .lbracket => try w.writeByte('['),
        .rbracket => try w.writeByte(']'),
        .lparen => try w.writeByte('('),
        .rparen => try w.writeByte(')'),
        .lbrace => try w.writeByte('{'),
        .rbrace => try w.writeByte('}'),
        .eof => {},
    }
}

/// Writes a number the way CSSOM serializes it (shortest form, up to 6
/// significant digits like Blink).
pub fn writeNumber(w: *std.Io.Writer, v: f64) std.Io.Writer.Error!void {
    // (As CSSOM writes calc()'s constants.)
    if (std.math.isNan(v)) return w.writeAll("NaN");
    if (std.math.isInf(v)) return w.writeAll(if (v > 0) "infinity" else "-infinity");
    if (v == @round(v) and @abs(v) < 1e15) return w.print("{d}", .{@as(i64, @intFromFloat(v))});
    var buf: [64]u8 = undefined;
    const s = formatSig(&buf, v, 6);
    try w.writeAll(s);
}

/// Formats with `sig` significant digits, trimming trailing zeros (like
/// printf("%.6g") without exponent for normal ranges).
pub fn formatSig(buf: []u8, v: f64, sig: u32) []const u8 {
    if (v == 0 or !std.math.isFinite(v)) return "0";
    const mag = @floor(std.math.log10(@abs(v)));
    var decimals_i: i32 = @as(i32, @intCast(sig)) - 1 - @as(i32, @intFromFloat(mag));
    if (decimals_i < 0) decimals_i = 0;
    if (decimals_i > 20) decimals_i = 20;
    const decimals: usize = @intCast(decimals_i);
    const s = switch (decimals) {
        inline 0...20 => |d| std.fmt.bufPrint(buf, "{d:." ++ std.fmt.comptimePrint("{d}", .{d}) ++ "}", .{v}) catch return "0",
        else => unreachable,
    };
    var end = s.len;
    if (std.mem.indexOfScalar(u8, s, '.') != null) {
        while (end > 0 and s[end - 1] == '0') end -= 1;
        if (end > 0 and s[end - 1] == '.') end -= 1;
    }
    if (std.mem.eql(u8, s[0..end], "-0")) return "0";
    return s[0..end];
}

test "parse stylesheet" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rules = try parseStylesheet(a,
        \\@import "x.css";
        \\a, b > c { color: red !important; margin: 0 auto; &:hover { color: blue } }
        \\@media (min-width: 100px) { p { x: y } }
        \\--x { }
    );
    try std.testing.expectEqual(@as(usize, 4), rules.len);
    try std.testing.expectEqualStrings("import", rules[0].at.name);
    const q = rules[1].qualified;
    try std.testing.expectEqual(@as(usize, 2), q.decls.len);
    try std.testing.expect(q.decls[0].important);
    try std.testing.expectEqualStrings("margin", q.decls[1].name);
    try std.testing.expectEqual(@as(usize, 1), q.rules.len);
    try std.testing.expect(rules[2].at.block != null);
    var aw: std.Io.Writer.Allocating = .init(a);
    try serialize(&aw.writer, q.decls[1].value);
    try std.testing.expectEqualStrings("0 auto", aw.written());
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("0.333333", formatSig(&buf, 1.0 / 3.0, 6));
    try std.testing.expectEqualStrings("12.5", formatSig(&buf, 12.5, 6));
}
