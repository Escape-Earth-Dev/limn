//! A small backtracking regular expression matcher for the HTML `pattern`
//! attribute (the value must match the whole pattern). Supports literals,
//! `.`, classes (`[a-z]`, `[^...]`, `\d \w \s` and their negations),
//! groups (`(...)`, `(?:...)`), alternation, anchors and the quantifiers
//! `* + ? {n} {n,} {n,m}` (greedy and lazy).

const std = @import("std");
const Allocator = std.mem.Allocator;

const Range = [2]u21;

const Class = struct {
    ranges: []const Range,
    negated: bool = false,

    fn matches(c: Class, ch: u21) bool {
        var in = false;
        for (c.ranges) |r| if (ch >= r[0] and ch <= r[1]) {
            in = true;
            break;
        };
        return in != c.negated;
    }
};

const Node = union(enum) {
    char: u21,
    any,
    class: Class,
    start,
    end,
    group: []const []const Node,
    repeat: struct { node: *const Node, min: u32, max: u32, lazy: bool },
};

/// Groups in groups, and counts of a repeat, past which a pattern isn't
/// taken; matching that recurses deeper fails. (Each costs stack: a page's
/// pattern attribute mustn't overflow it.)
const max_depth = 200;
const max_count = 1000;
const max_match_depth = 4000;

const Parser = struct {
    a: Allocator,
    s: []const u21,
    i: usize = 0,
    depth: usize = 0,

    fn peek(p: *Parser) ?u21 {
        return if (p.i < p.s.len) p.s[p.i] else null;
    }

    fn alternatives(p: *Parser) error{ Invalid, OutOfMemory }![]const []const Node {
        var alts: std.ArrayList([]const Node) = .empty;
        while (true) {
            try alts.append(p.a, try p.sequence());
            if (p.peek() == '|') {
                p.i += 1;
                continue;
            }
            break;
        }
        return alts.items;
    }

    fn sequence(p: *Parser) error{ Invalid, OutOfMemory }![]const Node {
        var seq: std.ArrayList(Node) = .empty;
        while (p.peek()) |c| {
            if (c == '|' or c == ')') break;
            var item = try p.atom();
            // Quantifiers.
            while (p.peek()) |q| {
                var min: u32 = 0;
                var max: u32 = std.math.maxInt(u32);
                switch (q) {
                    '*' => p.i += 1,
                    '+' => {
                        p.i += 1;
                        min = 1;
                    },
                    '?' => {
                        p.i += 1;
                        max = 1;
                    },
                    '{' => {
                        const save = p.i;
                        p.i += 1;
                        const lo = p.number() orelse {
                            p.i = save;
                            break;
                        };
                        min = lo;
                        max = lo;
                        if (p.peek() == ',') {
                            p.i += 1;
                            max = p.number() orelse std.math.maxInt(u32);
                        }
                        if (p.peek() != '}') return error.Invalid;
                        if (min > max_count or (max != std.math.maxInt(u32) and max > max_count)) return error.Invalid;
                        p.i += 1;
                    },
                    else => break,
                }
                var lazy = false;
                if (p.peek() == '?') {
                    p.i += 1;
                    lazy = true;
                }
                const inner = try p.a.create(Node);
                inner.* = item;
                item = .{ .repeat = .{ .node = inner, .min = min, .max = max, .lazy = lazy } };
                // (One quantifier: a second has nothing to repeat, as in
                // JavaScript; the next atom refuses it.)
                break;
            }
            try seq.append(p.a, item);
        }
        return seq.items;
    }

    fn number(p: *Parser) ?u32 {
        var n: u32 = 0;
        var any = false;
        while (p.peek()) |c| {
            if (c < '0' or c > '9') break;
            n = n *| 10 +| (c - '0');
            any = true;
            p.i += 1;
        }
        return if (any) n else null;
    }

    fn atom(p: *Parser) error{ Invalid, OutOfMemory }!Node {
        const c = p.peek() orelse return error.Invalid;
        p.i += 1;
        switch (c) {
            '.' => return .any,
            '^' => return .start,
            '$' => return .end,
            '(' => {
                if (p.peek() == '?') {
                    // Only non-capturing groups.
                    if (p.i + 1 < p.s.len and p.s[p.i + 1] == ':') p.i += 2 else return error.Invalid;
                }
                if (p.depth >= max_depth) return error.Invalid;
                p.depth += 1;
                defer p.depth -= 1;
                const alts = try p.alternatives();
                if (p.peek() != ')') return error.Invalid;
                p.i += 1;
                return .{ .group = alts };
            },
            '[' => return .{ .class = try p.class() },
            '\\' => return p.escape(false),
            '*', '+', '?', ')' => return error.Invalid,
            else => return .{ .char = c },
        }
    }

    const digit = [_]Range{.{ '0', '9' }};
    const word = [_]Range{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ '_', '_' }, .{ 'a', 'z' } };
    const space = [_]Range{ .{ 9, 13 }, .{ ' ', ' ' }, .{ 0xA0, 0xA0 }, .{ 0x1680, 0x1680 }, .{ 0x2000, 0x200A }, .{ 0x2028, 0x2029 }, .{ 0x202F, 0x202F }, .{ 0x205F, 0x205F }, .{ 0x3000, 0x3000 }, .{ 0xFEFF, 0xFEFF } };

    fn escape(p: *Parser, in_class: bool) error{ Invalid, OutOfMemory }!Node {
        _ = in_class;
        const c = p.peek() orelse return error.Invalid;
        p.i += 1;
        return switch (c) {
            'd' => .{ .class = .{ .ranges = &digit } },
            'D' => .{ .class = .{ .ranges = &digit, .negated = true } },
            'w' => .{ .class = .{ .ranges = &word } },
            'W' => .{ .class = .{ .ranges = &word, .negated = true } },
            's' => .{ .class = .{ .ranges = &space } },
            'S' => .{ .class = .{ .ranges = &space, .negated = true } },
            'n' => .{ .char = '\n' },
            't' => .{ .char = '\t' },
            'r' => .{ .char = '\r' },
            else => .{ .char = c },
        };
    }

    fn class(p: *Parser) error{ Invalid, OutOfMemory }!Class {
        var ranges: std.ArrayList(Range) = .empty;
        var negated = false;
        if (p.peek() == '^') {
            p.i += 1;
            negated = true;
        }
        var first = true;
        while (true) {
            const c = p.peek() orelse return error.Invalid;
            if (c == ']' and !first) {
                p.i += 1;
                break;
            }
            first = false;
            p.i += 1;
            var lo: u21 = c;
            if (c == '\\') {
                const e = try p.escape(true);
                switch (e) {
                    .char => |ch| lo = ch,
                    .class => |cl| {
                        if (cl.negated) return error.Invalid;
                        try ranges.appendSlice(p.a, cl.ranges);
                        continue;
                    },
                    else => return error.Invalid,
                }
            }
            if (p.peek() == '-' and p.i + 1 < p.s.len and p.s[p.i + 1] != ']') {
                p.i += 1;
                var hi = p.peek() orelse return error.Invalid;
                p.i += 1;
                if (hi == '\\') {
                    const e = try p.escape(true);
                    if (e != .char) return error.Invalid;
                    hi = e.char;
                }
                if (hi < lo) return error.Invalid;
                try ranges.append(p.a, .{ lo, hi });
            } else try ranges.append(p.a, .{ lo, lo });
        }
        return .{ .ranges = ranges.items, .negated = negated };
    }
};

/// What to match after the current sequence finishes.
const Cont = struct {
    kind: union(enum) {
        seq: struct { seq: []const Node, idx: usize },
        rep: struct { node: *const Node, min: u32, max: u32, lazy: bool, count: u32, start: usize, seq: []const Node, idx: usize },
    },
    next: ?*const Cont,
};

const Matcher = struct {
    text: []const u21,
    steps: usize = 0,
    depth: usize = 0,

    fn cont(m: *Matcher, k: ?*const Cont, pos: usize) bool {
        const c = k orelse return pos == m.text.len;
        switch (c.kind) {
            .seq => |s| return m.seqAt(s.seq, s.idx, pos, c.next),
            .rep => |r| return m.repeat(r.node, r.min, r.max, r.lazy, r.count, r.start, pos, r.seq, r.idx, c.next),
        }
    }

    fn seqAt(m: *Matcher, seq: []const Node, idx: usize, pos: usize, k: ?*const Cont) bool {
        m.steps += 1;
        if (m.steps > 200_000 or m.depth >= max_match_depth) return false;
        m.depth += 1;
        defer m.depth -= 1;
        if (idx == seq.len) return m.cont(k, pos);
        switch (seq[idx]) {
            .char, .any, .class => {
                if (pos >= m.text.len or !atomMatches(seq[idx], m.text[pos])) return false;
                return m.seqAt(seq, idx + 1, pos + 1, k);
            },
            .start => return pos == 0 and m.seqAt(seq, idx + 1, pos, k),
            .end => return pos == m.text.len and m.seqAt(seq, idx + 1, pos, k),
            .group => |alts| {
                const after: Cont = .{ .kind = .{ .seq = .{ .seq = seq, .idx = idx + 1 } }, .next = k };
                for (alts) |alt| if (m.seqAt(alt, 0, pos, &after)) return true;
                return false;
            },
            .repeat => |r| return m.repeat(r.node, r.min, r.max, r.lazy, 0, std.math.maxInt(usize), pos, seq, idx, k),
        }
    }

    /// The repeated node has matched `count` times; `start` is where the
    /// last iteration began (an empty iteration stops the loop).
    fn repeat(m: *Matcher, node: *const Node, min: u32, max: u32, lazy: bool, count: u32, start: usize, pos: usize, seq: []const Node, idx: usize, k: ?*const Cont) bool {
        if (count > 0 and start == pos and count >= min) return false;
        const again: Cont = .{ .kind = .{ .rep = .{ .node = node, .min = min, .max = max, .lazy = lazy, .count = count + 1, .start = pos, .seq = seq, .idx = idx } }, .next = k };
        const one = [_]Node{node.*};
        if (lazy) {
            if (count >= min and m.seqAt(seq, idx + 1, pos, k)) return true;
            return count < max and m.seqAt(&one, 0, pos, &again);
        }
        if (count < max and m.seqAt(&one, 0, pos, &again)) return true;
        return count >= min and m.seqAt(seq, idx + 1, pos, k);
    }

    fn atomMatches(n: Node, ch: u21) bool {
        return switch (n) {
            .char => |c| c == ch,
            .any => ch != '\n' and ch != '\r' and ch != 0x2028 and ch != 0x2029,
            .class => |c| c.matches(ch),
            else => false,
        };
    }
};

/// Whether `value` matches all of `pattern` (null if the pattern is invalid).
pub fn fullMatch(gpa: Allocator, pattern: []const u8, value: []const u8) ?bool {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const pat = decode(a, pattern) catch return null;
    const txt = decode(a, value) catch return null;
    var p: Parser = .{ .a = a, .s = pat };
    const alts = p.alternatives() catch return null;
    if (p.i != pat.len) return null;
    var m: Matcher = .{ .text = txt };
    const top = [_]Node{.{ .group = alts }};
    return m.seqAt(&top, 0, 0, null);
}

fn decode(a: Allocator, s: []const u8) ![]const u21 {
    var out: std.ArrayList(u21) = .empty;
    var it = (try std.unicode.Utf8View.init(s)).iterator();
    while (it.nextCodepoint()) |c| try out.append(a, c);
    return out.items;
}

test "pattern" {
    const t = std.testing;
    const g = t.allocator;
    try t.expect(fullMatch(g, "[0-9]+", "123").?);
    try t.expect(!fullMatch(g, "[0-9]+", "12a").?);
    try t.expect(fullMatch(g, "a|bc", "bc").?);
    try t.expect(!fullMatch(g, "a|bc", "abc").?);
    try t.expect(fullMatch(g, "\\d{3}-\\d{4}", "555-1234").?);
    try t.expect(fullMatch(g, "(?:ab)*c", "ababc").?);
    try t.expect(fullMatch(g, "[A-Za-z]{2,}", "Hello").?);
    try t.expect(!fullMatch(g, "[A-Za-z]{2,}", "H").?);
    try t.expect(fullMatch(g, ".*@.*", "a@b").?);
    try t.expect(fullMatch(g, "a.*?b", "axxb").?);
    try t.expect(fullMatch(g, "[^x]+", "abc").?);
    try t.expect(fullMatch(g, "(", "x") == null);
}
