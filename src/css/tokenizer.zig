//! CSS tokenizer (CSS Syntax Module Level 3, section 4).
//!
//! Input is UTF-8. Token values that need unescaping are copied into the
//! arena; others point into the (preprocessed) input.

const std = @import("std");
const Allocator = std.mem.Allocator;
const utf8 = @import("../utf8.zig");

pub const Number = struct {
    value: f64,
    /// "integer" type flag (no fraction or exponent in the source).
    int: bool,
    /// The number had an explicit sign.
    signed: bool = false,
};

pub const Token = union(enum) {
    ident: []const u8,
    function: []const u8,
    at_keyword: []const u8,
    hash: struct { value: []const u8, id: bool },
    string: []const u8,
    bad_string,
    url: []const u8,
    bad_url,
    delim: u21,
    number: Number,
    percentage: Number,
    dimension: struct { num: Number, unit: []const u8 },
    whitespace,
    cdo,
    cdc,
    colon,
    semicolon,
    comma,
    lbracket,
    rbracket,
    lparen,
    rparen,
    lbrace,
    rbrace,
    eof,
    /// The source text of a `{}` block's contents left untokenized (between
    /// the `{` and `}` tokens around it; only from `allInto` with `lazy`,
    /// see `lazyBlockEnd`).
    lazy_block: []const u8,

    pub fn isDelim(t: Token, c: u21) bool {
        return t == .delim and t.delim == c;
    }

    pub fn isIdent(t: Token, name: []const u8) bool {
        return t == .ident and std.ascii.eqlIgnoreCase(t.ident, name);
    }
};

/// CSS input preprocessing: CR, CRLF and FF become LF; NUL becomes U+FFFD;
/// invalid UTF-8 becomes U+FFFD (so names copied from it are valid).
pub fn preprocess(arena: Allocator, raw: []const u8) ![]const u8 {
    const input = try utf8.valid(arena, raw);
    var needs = false;
    for (input) |c| {
        if (c == '\r' or c == 0x0C or c == 0) {
            needs = true;
            break;
        }
    }
    if (!needs) return input;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, input.len);
    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        const c = input[i];
        switch (c) {
            '\r' => {
                try out.append(arena, '\n');
                if (i + 1 < input.len and input[i + 1] == '\n') i += 1;
            },
            0x0C => try out.append(arena, '\n'),
            0 => try out.appendSlice(arena, "\u{FFFD}"),
            else => try out.append(arena, c),
        }
    }
    return out.items;
}

pub const Tokenizer = struct {
    arena: Allocator,
    s: []const u8,
    i: usize = 0,
    /// Give the contents of `{}` blocks that lazyBlockEnd() can delimit as
    /// one `lazy_block` token after the `{`.
    lazy: bool = false,
    /// The end of the lazy block that follows the `{` just returned.
    lazy_end: ?usize = null,
    /// Where the token next() returned last starts (past comments).
    start: usize = 0,

    pub fn init(arena: Allocator, preprocessed: []const u8) Tokenizer {
        return .{ .arena = arena, .s = preprocessed };
    }

    /// Tokenizes the whole input (without the final EOF token).
    pub fn all(arena: Allocator, input: []const u8) ![]Token {
        var list: std.ArrayList(Token) = .empty;
        try allInto(arena, arena, &list, input);
        return list.items;
    }

    /// Tokenizes the whole input (without the final EOF token) into `list`,
    /// which grows in `list_gpa`; what tokens point to that isn't in the
    /// input is in `arena`.
    pub fn allInto(arena: Allocator, list_gpa: Allocator, list: *std.ArrayList(Token), input: []const u8) !void {
        var t = Tokenizer.init(arena, try preprocess(arena, input));
        // (Room for the tokens of dense text at once: a list grown step by
        // step is copied again and again.)
        try list.ensureTotalCapacity(list_gpa, input.len / 2 + 1);
        while (true) {
            const tok = try t.next();
            if (tok == .eof) break;
            try list.append(list_gpa, tok);
        }
    }

    /// Tokenizes text that is already preprocessed (a lazy block's).
    pub fn allPreprocessed(arena: Allocator, list_gpa: Allocator, list: *std.ArrayList(Token), s: []const u8) !void {
        var t = Tokenizer.init(arena, s);
        try list.ensureTotalCapacity(list_gpa, s.len / 2 + 1);
        while (true) {
            const tok = try t.next();
            if (tok == .eof) break;
            try list.append(list_gpa, tok);
        }
    }

    fn peekAt(t: *const Tokenizer, k: usize) u21 {
        // (ASCII up to there: the k-th byte.)
        if (t.i + k < t.s.len) {
            const ascii = for (t.s[t.i .. t.i + k + 1]) |b| {
                if (b >= 0x80) break false;
            } else true;
            if (ascii) return t.s[t.i + k];
        }
        var j = t.i;
        var n: usize = 0;
        while (j < t.s.len) {
            const c = utf8.decode(t.s, &j);
            if (n == k) return c;
            n += 1;
        }
        return 0; // EOF
    }

    fn atEof(t: *const Tokenizer) bool {
        return t.i >= t.s.len;
    }

    fn cur(t: *const Tokenizer) u21 {
        return t.peekAt(0);
    }

    fn advance(t: *Tokenizer) u21 {
        if (t.i >= t.s.len) return 0;
        const b = t.s[t.i];
        if (b < 0x80) {
            t.i += 1;
            return b;
        }
        return utf8.decode(t.s, &t.i);
    }

    pub fn next(t: *Tokenizer) Allocator.Error!Token {
        if (t.lazy_end) |end| {
            t.lazy_end = null;
            t.start = t.i;
            const body = t.s[t.i..end];
            t.i = end;
            return .{ .lazy_block = body };
        }
        // Comments.
        while (t.i + 1 < t.s.len and t.s[t.i] == '/' and t.s[t.i + 1] == '*') {
            if (std.mem.indexOfPos(u8, t.s, t.i + 2, "*/")) |end| {
                t.i = end + 2;
            } else {
                t.i = t.s.len;
            }
        }
        t.start = t.i;
        if (t.atEof()) return .eof;
        const c = t.cur();
        switch (c) {
            '\n', '\t', ' ' => {
                while (t.i < t.s.len and isWs(t.s[t.i])) t.i += 1;
                return .whitespace;
            },
            '"', '\'' => {
                _ = t.advance();
                return t.string(c);
            },
            '#' => {
                _ = t.advance();
                if (isNameCp(t.cur()) or validEscape(t.peekAt(0), t.peekAt(1))) {
                    const id = startsIdent(t.peekAt(0), t.peekAt(1), t.peekAt(2));
                    return .{ .hash = .{ .value = try t.name(), .id = id } };
                }
                return .{ .delim = '#' };
            },
            '(' => {
                _ = t.advance();
                return .lparen;
            },
            ')' => {
                _ = t.advance();
                return .rparen;
            },
            '+', '.' => {
                if (startsNumber(t.peekAt(0), t.peekAt(1), t.peekAt(2))) return t.numeric();
                _ = t.advance();
                return .{ .delim = c };
            },
            ',' => {
                _ = t.advance();
                return .comma;
            },
            '-' => {
                if (startsNumber(t.peekAt(0), t.peekAt(1), t.peekAt(2))) return t.numeric();
                if (t.peekAt(1) == '-' and t.peekAt(2) == '>') {
                    t.i += 3;
                    return .cdc;
                }
                if (startsIdent(t.peekAt(0), t.peekAt(1), t.peekAt(2))) return t.identLike();
                _ = t.advance();
                return .{ .delim = '-' };
            },
            ':' => {
                _ = t.advance();
                return .colon;
            },
            ';' => {
                _ = t.advance();
                return .semicolon;
            },
            '<' => {
                if (t.peekAt(1) == '!' and t.peekAt(2) == '-' and t.peekAt(3) == '-') {
                    t.i += 4;
                    return .cdo;
                }
                _ = t.advance();
                return .{ .delim = '<' };
            },
            '@' => {
                _ = t.advance();
                if (startsIdent(t.peekAt(0), t.peekAt(1), t.peekAt(2))) return .{ .at_keyword = try t.name() };
                return .{ .delim = '@' };
            },
            '[' => {
                _ = t.advance();
                return .lbracket;
            },
            '\\' => {
                if (validEscape(t.peekAt(0), t.peekAt(1))) return t.identLike();
                _ = t.advance();
                return .{ .delim = '\\' };
            },
            ']' => {
                _ = t.advance();
                return .rbracket;
            },
            '{' => {
                _ = t.advance();
                if (t.lazy) t.lazy_end = lazyBlockEnd(t.s, t.i);
                return .lbrace;
            },
            '}' => {
                _ = t.advance();
                return .rbrace;
            },
            '0'...'9' => return t.numeric(),
            else => {
                if (isNameStart(c)) return t.identLike();
                _ = t.advance();
                return .{ .delim = c };
            },
        }
    }

    fn string(t: *Tokenizer, quote: u21) !Token {
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (t.atEof()) return .{ .string = out.items };
            const c = t.cur();
            if (c == quote) {
                _ = t.advance();
                return .{ .string = out.items };
            }
            if (c == '\n') return .bad_string;
            if (c == '\\') {
                const n = t.peekAt(1);
                if (n == 0) {
                    _ = t.advance();
                    continue;
                }
                if (n == '\n') {
                    _ = t.advance();
                    _ = t.advance();
                    continue;
                }
                _ = t.advance();
                try appendCp(t.arena, &out, t.escape());
                continue;
            }
            try appendCp(t.arena, &out, t.advance());
        }
    }

    /// Consumes an escape (after the backslash).
    fn escape(t: *Tokenizer) u21 {
        if (t.atEof()) return 0xFFFD;
        const c = t.advance();
        if (isHex(c)) {
            var v: u32 = hexVal(c);
            var n: usize = 1;
            while (n < 6 and !t.atEof() and isHex(t.cur())) : (n += 1) v = v * 16 + hexVal(t.advance());
            if (!t.atEof() and isWs(t.cur())) _ = t.advance();
            if (v == 0 or (v >= 0xD800 and v <= 0xDFFF) or v > 0x10FFFF) return 0xFFFD;
            return @intCast(v);
        }
        return c;
    }

    fn name(t: *Tokenizer) ![]const u8 {
        const start = t.i;
        var out: ?std.ArrayList(u8) = null;
        // (The ASCII name characters it starts with, as bytes.)
        while (t.i < t.s.len and t.s[t.i] < 0x80 and isNameCp(t.s[t.i])) t.i += 1;
        while (!t.atEof()) {
            const c = t.cur();
            if (isNameCp(c)) {
                const b = t.i;
                _ = t.advance();
                if (out) |*o| try o.appendSlice(t.arena, t.s[b..t.i]);
            } else if (validEscape(c, t.peekAt(1))) {
                if (out == null) {
                    out = .empty;
                    try out.?.appendSlice(t.arena, t.s[start..t.i]);
                }
                _ = t.advance();
                try appendCp(t.arena, &out.?, t.escape());
            } else break;
        }
        return if (out) |o| o.items else t.s[start..t.i];
    }

    fn identLike(t: *Tokenizer) !Token {
        const n = try t.name();
        if (std.ascii.eqlIgnoreCase(n, "url") and t.cur() == '(') {
            _ = t.advance();
            while (isWs(t.cur()) and isWs(t.peekAt(1))) _ = t.advance();
            const q0 = t.cur();
            const q1 = t.peekAt(1);
            if (q0 == '"' or q0 == '\'' or (isWs(q0) and (q1 == '"' or q1 == '\''))) return .{ .function = n };
            return t.url();
        }
        if (t.cur() == '(') {
            _ = t.advance();
            return .{ .function = n };
        }
        return .{ .ident = n };
    }

    fn url(t: *Tokenizer) !Token {
        var out: std.ArrayList(u8) = .empty;
        while (!t.atEof() and isWs(t.cur())) _ = t.advance();
        while (true) {
            if (t.atEof()) return .{ .url = out.items };
            const c = t.cur();
            if (c == ')') {
                _ = t.advance();
                return .{ .url = out.items };
            }
            if (isWs(c)) {
                while (!t.atEof() and isWs(t.cur())) _ = t.advance();
                if (t.atEof()) return .{ .url = out.items };
                if (t.cur() == ')') {
                    _ = t.advance();
                    return .{ .url = out.items };
                }
                t.badUrlRemnants();
                return .bad_url;
            }
            if (c == '"' or c == '\'' or c == '(' or isNonPrintable(c)) {
                t.badUrlRemnants();
                return .bad_url;
            }
            if (c == '\\') {
                if (validEscape(c, t.peekAt(1))) {
                    _ = t.advance();
                    try appendCp(t.arena, &out, t.escape());
                    continue;
                }
                t.badUrlRemnants();
                return .bad_url;
            }
            try appendCp(t.arena, &out, t.advance());
        }
    }

    fn badUrlRemnants(t: *Tokenizer) void {
        while (!t.atEof()) {
            const c = t.cur();
            if (c == ')') {
                _ = t.advance();
                return;
            }
            if (validEscape(c, t.peekAt(1))) {
                _ = t.advance();
                _ = t.escape();
                continue;
            }
            _ = t.advance();
        }
    }

    fn numeric(t: *Tokenizer) !Token {
        const num = t.number();
        if (startsIdent(t.peekAt(0), t.peekAt(1), t.peekAt(2))) {
            return .{ .dimension = .{ .num = num, .unit = try t.name() } };
        }
        if (t.cur() == '%') {
            _ = t.advance();
            return .{ .percentage = num };
        }
        return .{ .number = num };
    }

    fn number(t: *Tokenizer) Number {
        const start = t.i;
        var int = true;
        var signed = false;
        if (t.cur() == '+' or t.cur() == '-') {
            _ = t.advance();
            signed = true;
        }
        while (isDigit(t.cur())) _ = t.advance();
        if (t.cur() == '.' and isDigit(t.peekAt(1))) {
            int = false;
            _ = t.advance();
            while (isDigit(t.cur())) _ = t.advance();
        }
        if ((t.cur() == 'e' or t.cur() == 'E') and (isDigit(t.peekAt(1)) or ((t.peekAt(1) == '+' or t.peekAt(1) == '-') and isDigit(t.peekAt(2))))) {
            int = false;
            _ = t.advance();
            if (t.cur() == '+' or t.cur() == '-') _ = t.advance();
            while (isDigit(t.cur())) _ = t.advance();
        }
        const text = t.s[start..t.i];
        const v = std.fmt.parseFloat(f64, text) catch 0;
        return .{ .value = v, .int = int, .signed = signed };
    }
};

/// The index of the `}` that closes the `{}` block whose contents start at
/// `start` in preprocessed text, found with a scan of the bytes instead of
/// the tokens (as Blink's FindLengthOfDeclarationList does), when that is
/// certain to be the `}` token that closes it: the contents hold no `{`,
/// `@` or escape, their parentheses and brackets pair up (at most 30
/// deep) and strings, comments and unquoted url()s end before it. Null
/// otherwise, and for contents that are only whitespace.
pub fn lazyBlockEnd(s: []const u8, start: usize) ?usize {
    const V = @Vector(16, u8);
    var i = start;
    // Open parentheses (bit 0) and brackets (bit 1), innermost last.
    var stack: u64 = 0;
    var depth: u6 = 0;
    var content = false;
    while (i < s.len) {
        // Past the bytes that mean nothing here, 16 at a time.
        while (i + 16 <= s.len) {
            const x: V = s[i..][0..16].*;
            const special = (x == @as(V, @splat('}'))) | (x == @as(V, @splat('{'))) |
                (x == @as(V, @splat('('))) | (x == @as(V, @splat(')'))) |
                (x == @as(V, @splat('['))) | (x == @as(V, @splat(']'))) |
                (x == @as(V, @splat('"'))) | (x == @as(V, @splat('\''))) |
                (x == @as(V, @splat('/'))) | (x == @as(V, @splat('\\'))) |
                (x == @as(V, @splat('@')));
            if (@reduce(.Or, special)) break;
            if (!content) {
                const ws = (x == @as(V, @splat(' '))) | (x == @as(V, @splat('\n'))) | (x == @as(V, @splat('\t')));
                if (!@reduce(.And, ws)) content = true;
            }
            i += 16;
        }
        if (i >= s.len) break;
        const c = s[i];
        switch (c) {
            '}' => return if (depth == 0 and content) i else null,
            '{', '@', '\\' => return null,
            '(', '[' => {
                if (depth == 30) return null;
                if (c == '(' and i >= start + 3 and std.ascii.eqlIgnoreCase(s[i - 3 .. i], "url") and
                    (i == start + 3 or !(isNameCp(s[i - 4]) or s[i - 4] == '#' or s[i - 4] == '@')))
                {
                    // url(: a url token unless a string follows.
                    var j = i + 1;
                    while (j < s.len and isWs(s[j])) j += 1;
                    if (j >= s.len) return null;
                    if (s[j] != '"' and s[j] != '\'') {
                        while (j < s.len and s[j] != ')') : (j += 1) switch (s[j]) {
                            '"', '\'', '(', '\\', '{', '}' => return null,
                            else => {},
                        };
                        if (j >= s.len) return null;
                        content = true;
                        i = j + 1;
                        continue;
                    }
                }
                stack = (stack << 1) | @intFromBool(c == '[');
                depth += 1;
            },
            ')', ']' => {
                if (depth == 0 or (stack & 1) != @intFromBool(c == ']')) return null;
                stack >>= 1;
                depth -= 1;
            },
            '"', '\'' => {
                var j = i + 1;
                while (j < s.len and s[j] != c) : (j += 1) switch (s[j]) {
                    '\n', '\\' => return null,
                    else => {},
                };
                if (j >= s.len) return null;
                i = j;
            },
            '/' => if (i + 1 < s.len and s[i + 1] == '*') {
                const end = std.mem.indexOfPos(u8, s, i + 2, "*/") orelse return null;
                i = end + 2;
                continue;
            },
            else => {},
        }
        if (!isWs(c)) content = true;
        i += 1;
    }
    return null;
}

fn appendCp(a: Allocator, out: *std.ArrayList(u8), c: u21) !void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(c, &buf) catch {
        try out.appendSlice(a, "\u{FFFD}");
        return;
    };
    try out.appendSlice(a, buf[0..n]);
}

pub fn isWs(c: u21) bool {
    return c == '\n' or c == '\t' or c == ' ';
}
fn isDigit(c: u21) bool {
    return c >= '0' and c <= '9';
}
fn isHex(c: u21) bool {
    return isDigit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}
fn hexVal(c: u21) u32 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => 0,
    };
}
pub fn isNameStart(c: u21) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c >= 0x80;
}
pub fn isNameCp(c: u21) bool {
    return isNameStart(c) or isDigit(c) or c == '-';
}
fn isNonPrintable(c: u21) bool {
    return (c <= 8) or c == 0x0B or (c >= 0x0E and c <= 0x1F) or c == 0x7F;
}
fn validEscape(a: u21, b: u21) bool {
    return a == '\\' and b != '\n' and b != 0;
}
fn startsIdent(a: u21, b: u21, c: u21) bool {
    if (a == '-') return isNameStart(b) or b == '-' or validEscape(b, c);
    if (isNameStart(a)) return true;
    if (a == '\\') return validEscape(a, b);
    return false;
}
fn startsNumber(a: u21, b: u21, c: u21) bool {
    if (a == '+' or a == '-') {
        if (isDigit(b)) return true;
        return b == '.' and isDigit(c);
    }
    if (a == '.') return isDigit(b);
    return isDigit(a);
}

/// Writes `s` as a CSS identifier, escaping as needed (CSSOM serialize an identifier).
pub fn writeIdent(w: *std.Io.Writer, s: []const u8) !void {
    var i: usize = 0;
    var idx: usize = 0;
    var first: u21 = 0;
    while (i < s.len) : (idx += 1) {
        const c = utf8.decode(s, &i);
        if (idx == 0) first = c;
        if (c == 0) {
            try w.writeAll("\u{FFFD}");
        } else if ((c >= 1 and c <= 0x1F) or c == 0x7F or (idx == 0 and isDigit(c)) or (idx == 1 and isDigit(c) and first == '-')) {
            try w.print("\\{x} ", .{c});
        } else if (idx == 0 and c == '-' and s.len == 1) {
            try w.writeAll("\\-");
        } else if (c >= 0x80 or c == '-' or c == '_' or isDigit(c) or (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z')) {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(c, &buf) catch 0;
            try w.writeAll(buf[0..n]);
        } else {
            try w.writeByte('\\');
            try w.writeByte(@intCast(c));
        }
    }
}

/// Writes `s` as a CSS string ("..." with escapes).
pub fn writeString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            0x01...0x1F, 0x7F => try w.print("\\{x} ", .{c}),
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

test "tokenize" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const toks = try Tokenizer.all(arena.allocator(), "a{color:#f00;width:calc(10px + 5%)} /* c */ @media url(x.png) -1.5e2em \\31 23");
    try std.testing.expectEqualStrings("a", toks[0].ident);
    try std.testing.expect(toks[1] == .lbrace);
    try std.testing.expect(toks[4] == .hash);
    try std.testing.expectEqualStrings("calc", toks[8].function);
    var found_url = false;
    for (toks) |t| if (t == .url) {
        found_url = true;
        try std.testing.expectEqualStrings("x.png", t.url);
    };
    try std.testing.expect(found_url);
    const last = toks[toks.len - 1];
    try std.testing.expectEqualStrings("123", last.ident);
    var dim_ok = false;
    for (toks) |t| if (t == .dimension and std.mem.eql(u8, t.dimension.unit, "em")) {
        try std.testing.expectEqual(@as(f64, -150), t.dimension.num.value);
        dim_ok = true;
    };
    try std.testing.expect(dim_ok);
}

test "lazy block end" {
    const end = struct {
        fn f(s: []const u8) ?usize {
            return lazyBlockEnd(s, 0);
        }
    }.f;
    try std.testing.expectEqual(@as(?usize, 10), end("color: red} x"));
    try std.testing.expectEqual(@as(?usize, 30), end("b: url(a.b) c(d) [e] \"}\" /*}*/}"));
    try std.testing.expectEqual(@as(?usize, null), end("b: url(a}b) }"));
    try std.testing.expectEqual(@as(?usize, 21), end("background:url(a.png)}"));
    try std.testing.expectEqual(@as(?usize, null), end("  \n }"));
    try std.testing.expectEqual(@as(?usize, null), end("a { b } }"));
    try std.testing.expectEqual(@as(?usize, null), end("content: \"\\}\" }"));
    try std.testing.expectEqual(@as(?usize, null), end("a: (b } c) }"));
    try std.testing.expectEqual(@as(?usize, null), end("a: [b) }"));
    try std.testing.expectEqual(@as(?usize, null), end("@media x }"));
    try std.testing.expectEqual(@as(?usize, null), end("a: b /* } "));
    // `x-url(` is a function: its parentheses pair as usual.
    try std.testing.expectEqual(@as(?usize, 11), end("a: x-url(b)}"));
    // Long runs (the 16-byte scan).
    try std.testing.expectEqual(@as(?usize, 39), end("padding:0 0 0 0;margin:1px 2px 3px 4px;}"));
}
