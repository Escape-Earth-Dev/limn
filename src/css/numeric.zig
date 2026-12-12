//! Numeric CSS values: units, dimensions and math functions (calc() and
//! friends, CSS Values 4), plus a cursor over component values used by all
//! value parsers.

const std = @import("std");
const Allocator = std.mem.Allocator;
const parser = @import("parser.zig");
const CV = parser.ComponentValue;
const Token = @import("tokenizer.zig").Token;

pub const Unit = enum {
    number,
    percent,
    // Absolute lengths.
    px,
    cm,
    mm,
    q,
    in,
    pt,
    pc,
    // Font-relative lengths.
    em,
    rem,
    ex,
    rex,
    ch,
    rch,
    cap,
    rcap,
    ic,
    ric,
    lh,
    rlh,
    /// Chromium's quirky em (UA sheet only).
    qem,
    // Viewport lengths.
    vw,
    vh,
    vmin,
    vmax,
    vi,
    vb,
    // Container query lengths.
    cqw,
    cqh,
    cqi,
    cqb,
    cqmin,
    cqmax,
    // Angles.
    deg,
    grad,
    rad,
    turn,
    // Time.
    s,
    ms,
    // Frequency.
    hz,
    khz,
    // Resolution.
    dppx,
    dpi,
    dpcm,
    // Flex.
    fr,

    pub const Category = enum { number, percent, length, angle, time, frequency, resolution, flex };

    pub fn category(u: Unit) Category {
        return switch (u) {
            .number => .number,
            .percent => .percent,
            .deg, .grad, .rad, .turn => .angle,
            .s, .ms => .time,
            .hz, .khz => .frequency,
            .dppx, .dpi, .dpcm => .resolution,
            .fr => .flex,
            .px, .cm, .mm, .q, .in, .pt, .pc => .length,
            .em, .rem, .ex, .rex, .ch, .rch, .cap, .rcap, .ic, .ric, .lh, .rlh, .qem => .length,
            .vw, .vh, .vmin, .vmax, .vi, .vb => .length,
            .cqw, .cqh, .cqi, .cqb, .cqmin, .cqmax => .length,
        };
    }

    pub fn fromName(name: []const u8, ua: bool) ?Unit {
        var buf: [8]u8 = undefined;
        if (name.len > buf.len) return null;
        const l = std.ascii.lowerString(&buf, name);
        const map = std.StaticStringMap(Unit).initComptime(.{
            .{ "px", .px },      .{ "cm", .cm },     .{ "mm", .mm },       .{ "q", .q },         .{ "in", .in },
            .{ "pt", .pt },      .{ "pc", .pc },     .{ "em", .em },       .{ "rem", .rem },     .{ "ex", .ex },
            .{ "rex", .rex },    .{ "ch", .ch },     .{ "rch", .rch },     .{ "cap", .cap },     .{ "rcap", .rcap },
            .{ "ic", .ic },      .{ "ric", .ric },   .{ "lh", .lh },       .{ "rlh", .rlh },     .{ "vw", .vw },
            .{ "vh", .vh },      .{ "vmin", .vmin }, .{ "vmax", .vmax },   .{ "vi", .vi },       .{ "vb", .vb },
            .{ "svw", .vw },     .{ "svh", .vh },    .{ "svmin", .vmin },  .{ "svmax", .vmax },  .{ "svi", .vi },
            .{ "svb", .vb },     .{ "lvw", .vw },    .{ "lvh", .vh },      .{ "lvmin", .vmin },  .{ "lvmax", .vmax },
            .{ "lvi", .vi },     .{ "lvb", .vb },    .{ "dvw", .vw },      .{ "dvh", .vh },      .{ "dvmin", .vmin },
            .{ "dvmax", .vmax }, .{ "dvi", .vi },    .{ "dvb", .vb },      .{ "cqw", .cqw },     .{ "cqh", .cqh },
            .{ "cqi", .cqi },    .{ "cqb", .cqb },   .{ "cqmin", .cqmin }, .{ "cqmax", .cqmax }, .{ "deg", .deg },
            .{ "grad", .grad },  .{ "rad", .rad },   .{ "turn", .turn },   .{ "s", .s },         .{ "ms", .ms },
            .{ "hz", .hz },      .{ "khz", .khz },   .{ "dppx", .dppx },   .{ "x", .dppx },      .{ "dpi", .dpi },
            .{ "dpcm", .dpcm },  .{ "fr", .fr },
        });
        if (ua and std.mem.eql(u8, l, "__qem")) return .qem;
        return map.get(l);
    }

    /// Factor to the canonical unit of the category (px, deg, s, Hz, dppx).
    pub fn canonicalFactor(u: Unit) ?f64 {
        return switch (u) {
            .px => 1,
            .cm => 96.0 / 2.54,
            .mm => 96.0 / 25.4,
            .q => 96.0 / 101.6,
            .in => 96,
            .pt => 96.0 / 72.0,
            .pc => 16,
            .deg => 1,
            .grad => 0.9,
            .rad => 180.0 / std.math.pi,
            .turn => 360,
            .s => 1,
            .ms => 0.001,
            .hz => 1,
            .khz => 1000,
            .dppx => 1,
            .dpi => 1.0 / 96.0,
            .dpcm => 2.54 / 96.0,
            .number, .percent, .fr => 1,
            // Relative lengths: resolved against a context.
            .em, .rem, .ex, .rex, .ch, .rch, .cap, .rcap, .ic, .ric, .lh, .rlh, .qem => null,
            .vw, .vh, .vmin, .vmax, .vi, .vb => null,
            .cqw, .cqh, .cqi, .cqb, .cqmin, .cqmax => null,
        };
    }
};

const Dim = struct {
    value: f64,
    unit: Unit,
};

pub const Op = enum {
    add,
    sub,
    mul,
    div,
    min,
    max,
    clamp,
    round_nearest,
    round_up,
    round_down,
    round_zero,
    mod,
    rem,
    abs,
    sign,
    sin,
    cos,
    tan,
    asin,
    acos,
    atan,
    atan2,
    pow,
    sqrt,
    hypot,
    log,
    exp,
    /// The calc() wrapper itself (one argument).
    calc,
};

pub const Node = union(enum) {
    leaf: Dim,
    op: struct { op: Op, args: []const Node },

    fn isLeaf(n: Node) bool {
        return n == .leaf;
    }
};

/// A specified numeric value: a plain dimension or a math expression.
pub const Numeric = union(enum) {
    dim: Dim,
    calc: *const Node,

    pub fn px(v: f64) Numeric {
        return .{ .dim = .{ .value = v, .unit = .px } };
    }

    /// The value, when it isn't a calc() (one needing what it's resolved
    /// against).
    pub fn fixed(n: Numeric) ?f64 {
        return switch (n) {
            .dim => |d| d.value,
            .calc => null,
        };
    }

    pub fn category(n: Numeric) Unit.Category {
        return switch (n) {
            .dim => |d| d.unit.category(),
            .calc => |c| nodeCategory(c.*) orelse .number,
        };
    }

    /// True for a literal 0 number (allowed as a length).
    pub fn isZero(n: Numeric) bool {
        return n == .dim and n.dim.value == 0;
    }
};

/// The type of an expression (CSS Values 4 typed arithmetic): exponents
/// of the base types. A percentage may stand in for one other base type
/// (it resolves against a length, angle, ...).
const Ty = struct {
    /// length, angle, time, frequency, resolution, flex, percent
    e: [7]i8 = @splat(0),

    fn of(c: Unit.Category) Ty {
        var t: Ty = .{};
        switch (c) {
            .number => {},
            .length => t.e[0] = 1,
            .angle => t.e[1] = 1,
            .time => t.e[2] = 1,
            .frequency => t.e[3] = 1,
            .resolution => t.e[4] = 1,
            .flex => t.e[5] = 1,
            .percent => t.e[6] = 1,
        }
        return t;
    }

    fn eql(a: Ty, b: Ty) bool {
        return std.mem.eql(i8, &a.e, &b.e);
    }

    fn isPercentOnly(a: Ty) bool {
        return a.e[6] == 1 and std.mem.allEqual(i8, a.e[0..6], 0);
    }

    /// The type of a sum: equal types, or a percentage with one other type.
    fn add(a: Ty, b: Ty) ?Ty {
        if (a.eql(b)) return a;
        if (a.isPercentOnly() and !b.isNumber()) return b;
        if (b.isPercentOnly() and !a.isNumber()) return a;
        return null;
    }

    fn isNumber(a: Ty) bool {
        return std.mem.allEqual(i8, &a.e, 0);
    }

    fn category(a: Ty) ?Unit.Category {
        if (a.isNumber()) return .number;
        var which: ?usize = null;
        for (a.e, 0..) |x, i| {
            if (x == 0) continue;
            if (x != 1 or which != null) return null;
            which = i;
        }
        return switch (which.?) {
            0 => .length,
            1 => .angle,
            2 => .time,
            3 => .frequency,
            4 => .resolution,
            5 => .flex,
            else => .percent,
        };
    }
};

fn nodeType(n: Node) ?Ty {
    switch (n) {
        .leaf => |d| return Ty.of(d.unit.category()),
        .op => |o| switch (o.op) {
            .mul, .div => {
                const a = nodeType(o.args[0]) orelse return null;
                const b = nodeType(o.args[1]) orelse return null;
                var t: Ty = .{};
                // (No real expression has px^128.)
                for (0..7) |i| t.e[i] = (if (o.op == .mul) std.math.add(i8, a.e[i], b.e[i]) else std.math.sub(i8, a.e[i], b.e[i])) catch return null;
                return t;
            },
            .sign, .sin, .cos, .tan, .pow, .sqrt, .log, .exp => return .{},
            .asin, .acos, .atan, .atan2 => return Ty.of(.angle),
            .add, .sub, .min, .max, .clamp, .round_nearest, .round_up, .round_down, .round_zero, .mod, .rem, .abs, .hypot, .calc => {
                var result: ?Ty = null;
                for (o.args) |a| {
                    const t = nodeType(a) orelse return null;
                    result = if (result) |r| (r.add(t) orelse return null) else t;
                }
                return result;
            },
        },
    }
}

/// The category of an expression (null when its type is invalid).
pub fn nodeCategory(n: Node) ?Unit.Category {
    return (nodeType(n) orelse return null).category();
}

/// A cursor over component values, skipping whitespace between items.
pub const Stream = struct {
    items: []const CV,
    i: usize = 0,
    /// Allows UA-only syntax (`__qem`, `-internal-*` keywords).
    ua: bool = false,

    pub fn init(items: []const CV) Stream {
        return .{ .items = items };
    }

    pub fn skipWs(s: *Stream) void {
        while (s.i < s.items.len and s.items[s.i].isWs()) s.i += 1;
    }

    pub fn atEnd(s: *Stream) bool {
        s.skipWs();
        return s.i >= s.items.len;
    }

    pub fn peek(s: *Stream) ?CV {
        s.skipWs();
        return if (s.i < s.items.len) s.items[s.i] else null;
    }

    pub fn next(s: *Stream) ?CV {
        s.skipWs();
        if (s.i >= s.items.len) return null;
        s.i += 1;
        return s.items[s.i - 1];
    }

    /// Consumes an identifier (case-insensitively equal to `name`).
    pub fn eatIdent(s: *Stream, name: []const u8) bool {
        const p = s.peek() orelse return false;
        if (p.isIdent(name)) {
            s.i += 1;
            return true;
        }
        return false;
    }

    pub fn ident(s: *Stream) ?[]const u8 {
        const p = s.peek() orelse return null;
        if (p == .token and p.token == .ident) {
            s.i += 1;
            return p.token.ident;
        }
        return null;
    }

    pub fn eatComma(s: *Stream) bool {
        const p = s.peek() orelse return false;
        if (p == .token and p.token == .comma) {
            s.i += 1;
            return true;
        }
        return false;
    }

    pub fn eatDelim(s: *Stream, c: u21) bool {
        const p = s.peek() orelse return false;
        if (p.isDelim(c)) {
            s.i += 1;
            return true;
        }
        return false;
    }

    /// Consumes a keyword from an enum whose field names are the keywords
    /// with '-' written as '_'.
    pub fn keyword(s: *Stream, comptime E: type) ?E {
        const p = s.peek() orelse return null;
        if (!(p == .token and p.token == .ident)) return null;
        const e = keywordFromName(E, p.token.ident) orelse return null;
        s.i += 1;
        return e;
    }

    pub fn mark(s: *Stream) usize {
        return s.i;
    }

    pub fn reset(s: *Stream, m: usize) void {
        s.i = m;
    }

    /// Parses a numeric value (number, percentage, dimension or math
    /// function) without type checking.
    pub fn numeric(s: *Stream, arena: Allocator) ?Numeric {
        const p = s.peek() orelse return null;
        switch (p) {
            .token => |t| {
                const d = tokenDim(t, s.ua) orelse return null;
                s.i += 1;
                return .{ .dim = d };
            },
            .function => |f| {
                const node = parseMathFunction(arena, f, s.ua) orelse return null;
                s.i += 1;
                const n = arena.create(Node) catch return null;
                n.* = node;
                return .{ .calc = n };
            },
            else => return null,
        }
    }

    /// A numeric value whose category is one of `cats` (a literal 0 is
    /// accepted as a length when `zero_length`).
    pub fn numericOf(s: *Stream, arena: Allocator, cats: []const Unit.Category, zero_length: bool) ?Numeric {
        const m = s.i;
        const n = s.numeric(arena) orelse return null;
        const c = n.category();
        for (cats) |x| if (x == c) return n;
        if (zero_length and n.isZero() and n == .dim and n.dim.unit == .number) {
            for (cats) |x| if (x == .length) return .{ .dim = .{ .value = 0, .unit = .px } };
        }
        // percent mixed with a length in calc: category reports the
        // non-percent one, already handled above.
        s.i = m;
        return null;
    }

    pub fn length(s: *Stream, arena: Allocator) ?Numeric {
        return s.numericOf(arena, &.{.length}, true);
    }

    pub fn lengthPercent(s: *Stream, arena: Allocator) ?Numeric {
        return s.numericOf(arena, &.{ .length, .percent }, true);
    }

    pub fn number(s: *Stream, arena: Allocator) ?f64 {
        const m = s.i;
        const n = s.numericOf(arena, &.{.number}, false) orelse return null;
        return evalConstant(n) orelse {
            s.i = m;
            return null;
        };
    }

    pub fn integer(s: *Stream, arena: Allocator) ?i64 {
        const p = s.peek() orelse return null;
        if (p == .token and p.token == .number) {
            if (!p.token.number.int) return null;
            s.i += 1;
            return clampInt(p.token.number.value);
        }
        const v = s.number(arena) orelse return null;
        if (std.math.isNan(v)) return null;
        return clampInt(@round(v));
    }

    /// (Integers are used as i32s: a bigger one, as an infinite calc(), is
    /// the biggest.)
    fn clampInt(v: f64) i64 {
        return @intFromFloat(std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32)));
    }

    pub fn numberOrPercent(s: *Stream, arena: Allocator) ?Numeric {
        return s.numericOf(arena, &.{ .number, .percent }, false);
    }

    pub fn angle(s: *Stream, arena: Allocator, allow_zero: bool) ?f64 {
        const m = s.i;
        const n = s.numericOf(arena, &.{.angle}, false) orelse {
            if (allow_zero) {
                if (s.peek()) |p| if (p == .token and p.token == .number and p.token.number.value == 0) {
                    s.i += 1;
                    return 0;
                };
            }
            return null;
        };
        return evalConstant(n) orelse {
            s.i = m;
            return null;
        };
    }

    /// Time in seconds.
    pub fn time(s: *Stream, arena: Allocator) ?f64 {
        const m = s.i;
        const n = s.numericOf(arena, &.{.time}, false) orelse return null;
        return evalConstant(n) orelse {
            s.i = m;
            return null;
        };
    }

    pub fn string(s: *Stream) ?[]const u8 {
        const p = s.peek() orelse return null;
        if (p == .token and p.token == .string) {
            s.i += 1;
            return p.token.string;
        }
        return null;
    }

    pub fn url(s: *Stream) ?[]const u8 {
        const p = s.peek() orelse return null;
        if (p == .token and p.token == .url) {
            s.i += 1;
            return p.token.url;
        }
        if (p == .function and (std.ascii.eqlIgnoreCase(p.function.name, "url") or std.ascii.eqlIgnoreCase(p.function.name, "src"))) {
            var sub = Stream.init(p.function.args);
            const v = sub.string() orelse return null;
            if (!sub.atEnd()) return null;
            s.i += 1;
            return v;
        }
        return null;
    }

    /// Consumes a function with the given name and returns a stream over its arguments.
    pub fn function(s: *Stream, name: []const u8) ?Stream {
        const p = s.peek() orelse return null;
        if (p.isFunction(name)) {
            s.i += 1;
            return .{ .items = p.function.args, .ua = s.ua };
        }
        return null;
    }
};

pub fn keywordFromName(comptime E: type, name: []const u8) ?E {
    var buf: [48]u8 = undefined;
    if (name.len > buf.len) return null;
    for (name, 0..) |c, k| buf[k] = if (c == '-') '_' else std.ascii.toLower(c);
    const l = buf[0..name.len];
    inline for (@typeInfo(E).@"enum".fields) |f| {
        if (f.name[0] != '_' and std.mem.eql(u8, f.name, l)) return @enumFromInt(f.value);
    }
    return null;
}

pub fn kebab(comptime s: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100000);
        var out_buf: [s.len]u8 = undefined;
        for (s, 0..) |c, k| out_buf[k] = if (c == '_') '-' else c;
        const final = out_buf;
        return &final;
    }
}

fn tokenDim(t: Token, ua: bool) ?Dim {
    return switch (t) {
        .number => |n| .{ .value = n.value, .unit = .number },
        .percentage => |n| .{ .value = n.value, .unit = .percent },
        .dimension => |d| .{ .value = d.num.value, .unit = Unit.fromName(d.unit, ua) orelse return null },
        else => null,
    };
}

const math_functions = std.StaticStringMap(Op).initComptime(.{
    .{ "calc", .calc },   .{ "min", .min },           .{ "max", .max },   .{ "clamp", .clamp }, .{ "round", .round_nearest },
    .{ "mod", .mod },     .{ "rem", .rem },           .{ "abs", .abs },   .{ "sign", .sign },   .{ "sin", .sin },
    .{ "cos", .cos },     .{ "tan", .tan },           .{ "asin", .asin }, .{ "acos", .acos },   .{ "atan", .atan },
    .{ "atan2", .atan2 }, .{ "pow", .pow },           .{ "sqrt", .sqrt }, .{ "hypot", .hypot }, .{ "log", .log },
    .{ "exp", .exp },     .{ "-webkit-calc", .calc },
});

fn parseMathFunction(arena: Allocator, f: CV.Function, ua: bool) ?Node {
    var buf: [16]u8 = undefined;
    if (f.name.len > buf.len) return null;
    const op = math_functions.get(std.ascii.lowerString(&buf, f.name)) orelse return null;
    const args = parser.splitCommas(arena, f.args) catch return null;
    var nodes: std.ArrayList(Node) = .empty;
    var round_op = op;
    for (args, 0..) |arg, k| {
        if (op == .round_nearest and k == 0 and args.len >= 2) {
            // Optional rounding strategy.
            var st = Stream{ .items = arg, .ua = ua };
            if (st.ident()) |id| {
                if (st.atEnd()) {
                    if (std.ascii.eqlIgnoreCase(id, "nearest")) round_op = .round_nearest else if (std.ascii.eqlIgnoreCase(id, "up")) round_op = .round_up else if (std.ascii.eqlIgnoreCase(id, "down")) round_op = .round_down else if (std.ascii.eqlIgnoreCase(id, "to-zero")) round_op = .round_zero else return null;
                    continue;
                }
            }
        }
        const n = parseSum(arena, arg, ua) orelse return null;
        nodes.append(arena, n) catch return null;
    }
    const want: ?usize = switch (op) {
        .calc, .abs, .sign, .sin, .cos, .tan, .asin, .acos, .atan, .sqrt, .exp => 1,
        .clamp => 3,
        .mod, .rem, .atan2, .pow => 2,
        .add, .sub, .mul, .div, .min, .max, .round_nearest, .round_up, .round_down, .round_zero, .hypot, .log => null,
    };
    if (want) |w| if (nodes.items.len != w) return null;
    if (nodes.items.len == 0) return null;
    if (op == .round_nearest and nodes.items.len > 2) return null;
    if (op == .log and nodes.items.len > 2) return null;
    if (op == .calc) return nodes.items[0];
    return .{ .op = .{ .op = round_op, .args = nodes.items } };
}

/// <calc-sum> = <calc-product> [ [ '+' | '-' ] <calc-product> ]*
fn parseSum(arena: Allocator, items: []const CV, ua: bool) ?Node {
    var s = Stream{ .items = items, .ua = ua };
    var left = parseProduct(arena, &s) orelse return null;
    while (true) {
        s.skipWs();
        if (s.i >= s.items.len) break;
        const t = s.items[s.i];
        // `+`/`-` must be surrounded by whitespace; the tokenizer may also
        // produce a signed number (e.g. "1px -2px" is invalid in calc).
        const op: Op = if (t.isDelim('+')) .add else if (t.isDelim('-')) .sub else return null;
        if (s.i == 0 or !s.items[s.i - 1].isWs()) return null;
        s.i += 1;
        if (s.i >= s.items.len or !s.items[s.i].isWs()) return null;
        const right = parseProduct(arena, &s) orelse return null;
        const args = arena.alloc(Node, 2) catch return null;
        args[0] = left;
        args[1] = right;
        left = .{ .op = .{ .op = op, .args = args } };
    }
    return left;
}

fn parseProduct(arena: Allocator, s: *Stream) ?Node {
    var left = parseValue(arena, s) orelse return null;
    while (true) {
        const m = s.i;
        s.skipWs();
        if (s.i >= s.items.len) break;
        const t = s.items[s.i];
        const op: Op = if (t.isDelim('*')) .mul else if (t.isDelim('/')) .div else {
            s.i = m;
            break;
        };
        s.i += 1;
        const right = parseValue(arena, s) orelse return null;
        const args = arena.alloc(Node, 2) catch return null;
        args[0] = left;
        args[1] = right;
        left = .{ .op = .{ .op = op, .args = args } };
    }
    return left;
}

fn parseValue(arena: Allocator, s: *Stream) ?Node {
    s.skipWs();
    if (s.i >= s.items.len) return null;
    const cv = s.items[s.i];
    s.i += 1;
    switch (cv) {
        .token => |t| {
            if (t == .ident) {
                const id = t.ident;
                if (std.ascii.eqlIgnoreCase(id, "e")) return .{ .leaf = .{ .value = std.math.e, .unit = .number } };
                if (std.ascii.eqlIgnoreCase(id, "pi")) return .{ .leaf = .{ .value = std.math.pi, .unit = .number } };
                if (std.ascii.eqlIgnoreCase(id, "infinity")) return .{ .leaf = .{ .value = std.math.inf(f64), .unit = .number } };
                if (std.ascii.eqlIgnoreCase(id, "-infinity")) return .{ .leaf = .{ .value = -std.math.inf(f64), .unit = .number } };
                if (std.ascii.eqlIgnoreCase(id, "nan")) return .{ .leaf = .{ .value = std.math.nan(f64), .unit = .number } };
                return null;
            }
            return .{ .leaf = tokenDim(t, s.ua) orelse return null };
        },
        .block => |b| {
            if (b.kind != .paren) return null;
            return parseSum(arena, b.items, s.ua);
        },
        .function => |f| return parseMathFunction(arena, f, s.ua),
    }
}

// Evaluation and serialization of math functions (numeric_eval.zig).
const numeric_eval = @import("numeric_eval.zig");
pub const Resolver = numeric_eval.Resolver;
pub const evalConstant = numeric_eval.evalConstant;
pub const evalNode = numeric_eval.evalNode;
pub const evalNumber = numeric_eval.evalNumber;
pub const computeNode = numeric_eval.computeNode;
pub const evalComputed = numeric_eval.evalComputed;
pub const writeComputed = numeric_eval.writeComputed;
