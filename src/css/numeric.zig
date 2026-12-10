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
            else => .length,
        };
    }

    pub fn fromName(name: []const u8, ua: bool) ?Unit {
        var buf: [8]u8 = undefined;
        if (name.len > buf.len) return null;
        const l = std.ascii.lowerString(&buf, name);
        const map = std.StaticStringMap(Unit).initComptime(.{
            .{ "px", .px },     .{ "cm", .cm },       .{ "mm", .mm },       .{ "q", .q },       .{ "in", .in },
            .{ "pt", .pt },     .{ "pc", .pc },       .{ "em", .em },       .{ "rem", .rem },   .{ "ex", .ex },
            .{ "rex", .rex },   .{ "ch", .ch },       .{ "rch", .rch },     .{ "cap", .cap },   .{ "rcap", .rcap },
            .{ "ic", .ic },     .{ "ric", .ric },     .{ "lh", .lh },       .{ "rlh", .rlh },   .{ "vw", .vw },
            .{ "vh", .vh },     .{ "vmin", .vmin },   .{ "vmax", .vmax },   .{ "vi", .vi },     .{ "vb", .vb },
            .{ "svw", .vw },    .{ "svh", .vh },      .{ "svmin", .vmin },  .{ "svmax", .vmax }, .{ "svi", .vi },
            .{ "svb", .vb },    .{ "lvw", .vw },      .{ "lvh", .vh },      .{ "lvmin", .vmin }, .{ "lvmax", .vmax },
            .{ "lvi", .vi },    .{ "lvb", .vb },      .{ "dvw", .vw },      .{ "dvh", .vh },    .{ "dvmin", .vmin },
            .{ "dvmax", .vmax }, .{ "dvi", .vi },     .{ "dvb", .vb },      .{ "cqw", .cqw },   .{ "cqh", .cqh },
            .{ "cqi", .cqi },   .{ "cqb", .cqb },     .{ "cqmin", .cqmin }, .{ "cqmax", .cqmax }, .{ "deg", .deg },
            .{ "grad", .grad }, .{ "rad", .rad },     .{ "turn", .turn },   .{ "s", .s },       .{ "ms", .ms },
            .{ "hz", .hz },     .{ "khz", .khz },     .{ "dppx", .dppx },   .{ "x", .dppx },    .{ "dpi", .dpi },
            .{ "dpcm", .dpcm }, .{ "fr", .fr },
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
            else => null,
        };
    }
};

pub const Dim = struct {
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

    pub fn isLeaf(n: Node) bool {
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
            else => {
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
fn nodeCategory(n: Node) ?Unit.Category {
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
        const m = s.i;
        const p = s.peek() orelse return null;
        if (p == .token and p.token == .number) {
            if (!p.token.number.int) return null;
            s.i += 1;
            return clampInt(p.token.number.value);
        }
        const v = s.number(arena) orelse return null;
        _ = m;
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

/// The CSS keyword of an enum value (field name with '_' as '-').
pub fn keywordName(comptime E: type, e: E) []const u8 {
    switch (e) {
        inline else => |x| return comptime kebab(@tagName(x)),
    }
}

pub fn kebab(comptime s: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100000);
        var out: [s.len]u8 = undefined;
        for (s, 0..) |c, k| out[k] = if (c == '_') '-' else c;
        const final = out;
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
    .{ "calc", .calc },   .{ "min", .min },     .{ "max", .max },   .{ "clamp", .clamp }, .{ "round", .round_nearest },
    .{ "mod", .mod },     .{ "rem", .rem },     .{ "abs", .abs },   .{ "sign", .sign },   .{ "sin", .sin },
    .{ "cos", .cos },     .{ "tan", .tan },     .{ "asin", .asin }, .{ "acos", .acos },   .{ "atan", .atan },
    .{ "atan2", .atan2 }, .{ "pow", .pow },     .{ "sqrt", .sqrt }, .{ "hypot", .hypot }, .{ "log", .log },
    .{ "exp", .exp },     .{ "-webkit-calc", .calc },
});

pub fn isMathFunction(name: []const u8) bool {
    var buf: [16]u8 = undefined;
    if (name.len > buf.len) return false;
    return math_functions.get(std.ascii.lowerString(&buf, name)) != null;
}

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
        else => null,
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
        var op: Op = undefined;
        // `+`/`-` must be surrounded by whitespace; the tokenizer may also
        // produce a signed number (e.g. "1px -2px" is invalid in calc).
        if (t.isDelim('+')) op = .add else if (t.isDelim('-')) op = .sub else return null;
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
        var op: Op = undefined;
        if (t.isDelim('*')) op = .mul else if (t.isDelim('/')) op = .div else {
            s.i = m;
            break;
        }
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

// ----------------------------------------------------------------------
// Evaluation

/// Resolves non-canonical units of a category (lengths to px etc.).
pub const Resolver = struct {
    ctx: *const anyopaque,
    /// Returns px for a length unit (font, viewport, container relative).
    lengthUnit: *const fn (ctx: *const anyopaque, unit: Unit) f64,
    /// Effective zoom applied to absolute lengths (px, cm, in, ...).
    zoom: f64 = 1,
};

/// The factor of an absolute unit, zoomed for lengths.
fn absFactor(u: Unit, f: f64, res: ?Resolver) f64 {
    const r = res orelse return f;
    if (r.zoom != 1 and u.category() == .length) return f * r.zoom;
    return f;
}

/// A resolved linear value: px (or deg/s/number) plus a percentage part.
pub const Linear = struct {
    value: f64 = 0,
    pct: f64 = 0,
    has_pct: bool = false,
    has_value: bool = false,
};

/// Evaluates a math expression to a single canonical value (no percentages,
/// no relative units). Returns null if it can't.
pub fn evalConstant(n: Numeric) ?f64 {
    switch (n) {
        .dim => |d| {
            const f = d.unit.canonicalFactor() orelse return null;
            if (d.unit == .percent) return null;
            return d.value * f;
        },
        .calc => |c| {
            const r = evalNode(c.*, null, null) orelse return null;
            if (r.has_pct) return null;
            return r.value;
        },
    }
}

/// Evaluates to a linear combination; `pct_basis` resolves percentages to
/// absolute values when given. Non-linear expressions involving unresolved
/// percentages return null.
pub fn evalNode(n: Node, res: ?Resolver, pct_basis: ?f64) ?Linear {
    switch (n) {
        .leaf => |d| {
            if (d.unit == .percent) {
                if (pct_basis) |b| return .{ .value = d.value * b / 100, .has_value = true };
                return .{ .pct = d.value, .has_pct = true };
            }
            if (d.unit.canonicalFactor()) |f| return .{ .value = d.value * absFactor(d.unit, f, res), .has_value = true };
            const r = res orelse return null;
            return .{ .value = d.value * r.lengthUnit(r.ctx, d.unit), .has_value = true };
        },
        .op => |o| {
            switch (o.op) {
                .add, .sub => {
                    const a = evalNode(o.args[0], res, pct_basis) orelse return null;
                    var b = evalNode(o.args[1], res, pct_basis) orelse return null;
                    if (o.op == .sub) {
                        b.value = -b.value;
                        b.pct = -b.pct;
                    }
                    return .{ .value = a.value + b.value, .pct = a.pct + b.pct, .has_pct = a.has_pct or b.has_pct, .has_value = a.has_value or b.has_value };
                },
                .mul => {
                    const a = evalNode(o.args[0], res, pct_basis) orelse return null;
                    const b = evalNode(o.args[1], res, pct_basis) orelse return null;
                    // One side must be a plain number.
                    if (!a.has_pct and isPlainNumber(o.args[0])) return scale(b, a.value);
                    if (!b.has_pct and isPlainNumber(o.args[1])) return scale(a, b.value);
                    if (!a.has_pct and !b.has_pct) return .{ .value = a.value * b.value, .has_value = true };
                    return null;
                },
                .div => {
                    const a = evalNode(o.args[0], res, pct_basis) orelse return null;
                    const b = evalNode(o.args[1], res, pct_basis) orelse return null;
                    if (b.has_pct) return null;
                    if (isPlainNumber(o.args[1])) return scale(a, 1 / b.value);
                    if (a.has_pct) return null;
                    return .{ .value = a.value / b.value, .has_value = true };
                },
                else => {
                    // Non-linear functions need concrete values.
                    var vals: [8]f64 = undefined;
                    if (o.args.len > vals.len) return null;
                    for (o.args, 0..) |a, k| {
                        const r = evalNode(a, res, pct_basis) orelse return null;
                        if (r.has_pct) return null;
                        vals[k] = r.value;
                    }
                    const v = applyOp(o.op, vals[0..o.args.len], o.args);
                    return .{ .value = v, .has_value = true };
                },
            }
        },
    }
}

fn scale(l: Linear, f: f64) Linear {
    return .{ .value = l.value * f, .pct = l.pct * f, .has_pct = l.has_pct, .has_value = l.has_value };
}

fn isPlainNumber(n: Node) bool {
    return (nodeCategory(n) orelse return false) == .number;
}

fn applyOp(op: Op, v: []const f64, args: []const Node) f64 {
    // Angle arguments are in degrees; plain numbers are radians.
    const deg2rad: f64 = if (args.len > 0 and (op == .sin or op == .cos or op == .tan) and isPlainNumber(args[0])) 1 else std.math.pi / 180.0;
    return switch (op) {
        .min => blk: {
            var m = v[0];
            for (v[1..]) |x| m = @min(m, x);
            break :blk m;
        },
        .max => blk: {
            var m = v[0];
            for (v[1..]) |x| m = @max(m, x);
            break :blk m;
        },
        .clamp => @max(v[0], @min(v[1], v[2])),
        .round_nearest, .round_up, .round_down, .round_zero => blk: {
            const step = if (v.len > 1) v[1] else 1;
            if (step == 0) break :blk std.math.nan(f64);
            const q = v[0] / step;
            const r = switch (op) {
                .round_up => @ceil(q),
                .round_down => @floor(q),
                .round_zero => @trunc(q),
                else => @floor(q + 0.5),
            };
            break :blk r * step;
        },
        .mod => v[0] - v[1] * @floor(v[0] / v[1]),
        .rem => v[0] - v[1] * @trunc(v[0] / v[1]),
        .abs => @abs(v[0]),
        .sign => if (v[0] > 0) 1 else if (v[0] < 0) -1 else 0,
        // Angles are in degrees; numbers are radians.
        .sin => @sin(v[0] * deg2rad),
        .cos => @cos(v[0] * deg2rad),
        .tan => @tan(v[0] * deg2rad),
        .asin => std.math.asin(v[0]) / deg2rad,
        .acos => std.math.acos(v[0]) / deg2rad,
        .atan => std.math.atan(v[0]) / deg2rad,
        .atan2 => std.math.atan2(v[0], v[1]) / deg2rad,
        .pow => std.math.pow(f64, v[0], v[1]),
        .sqrt => @sqrt(v[0]),
        .hypot => blk: {
            var sum: f64 = 0;
            for (v) |x| sum += x * x;
            break :blk @sqrt(sum);
        },
        .log => if (v.len > 1) @log(v[0]) / @log(v[1]) else @log(v[0]),
        .exp => @exp(v[0]),
        else => v[0],
    };
}

/// Like evalNode but trig functions treat number arguments as radians.
pub fn evalNumber(n: Numeric, res: ?Resolver) ?f64 {
    switch (n) {
        .dim => |d| {
            if (d.unit.canonicalFactor()) |f| return if (d.unit == .percent) null else d.value * absFactor(d.unit, f, res);
            const r = res orelse return null;
            return d.value * r.lengthUnit(r.ctx, d.unit);
        },
        .calc => |c| {
            const l = evalNode(c.*, res, null) orelse return null;
            if (l.has_pct) return null;
            return l.value;
        },
    }
}

/// Converts a numeric expression into a computed form: absolute units
/// resolved, percentages kept. Returns a simplified node tree.
pub fn computeNode(arena: Allocator, n: Node, res: Resolver) Allocator.Error!Node {
    switch (n) {
        .leaf => |d| {
            if (d.unit == .percent or d.unit == .number) return n;
            if (d.unit.canonicalFactor()) |f| return .{ .leaf = .{ .value = d.value * absFactor(d.unit, f, res), .unit = canonicalUnit(d.unit) } };
            return .{ .leaf = .{ .value = d.value * res.lengthUnit(res.ctx, d.unit), .unit = .px } };
        },
        .op => |o| {
            // Fully resolvable subtrees collapse to a leaf.
            if (evalNode(n, res, null)) |l| {
                if (!l.has_pct) {
                    const cat = nodeCategory(n) orelse .number;
                    return .{ .leaf = .{ .value = l.value, .unit = categoryUnit(cat) } };
                }
            }
            const args = try arena.alloc(Node, o.args.len);
            for (o.args, 0..) |a, k| args[k] = try computeNode(arena, a, res);
            return .{ .op = .{ .op = o.op, .args = args } };
        },
    }
}

pub fn canonicalUnit(u: Unit) Unit {
    return categoryUnit(u.category());
}

fn categoryUnit(c: Unit.Category) Unit {
    return switch (c) {
        .number => .number,
        .percent => .percent,
        .length => .px,
        .angle => .deg,
        .time => .s,
        .frequency => .hz,
        .resolution => .dppx,
        .flex => .fr,
    };
}

/// Evaluates a computed node (px and % leaves) against a percentage basis.
pub fn evalComputed(n: Node, basis: f64) f64 {
    const l = evalNode(n, null, basis) orelse return 0;
    return l.value;
}

/// Serializes a computed expression the way Blink prints computed calc()
/// values: `calc(10% + 5px)`, `min(10%, 50px)`.
pub fn writeComputed(w: *std.Io.Writer, n: Node) std.Io.Writer.Error!void {
    if (n == .op and (n.op.op == .add or n.op.op == .sub or n.op.op == .mul or n.op.op == .div)) {
        // A linear sum: Blink prints percentages first, then lengths.
        if (evalNode(n, null, null)) |l| {
            try w.writeAll("calc(");
            try writeLinear(w, l);
            try w.writeByte(')');
            return;
        }
        try w.writeAll("calc(");
        try writeInner(w, n);
        try w.writeByte(')');
        return;
    }
    try writeInner(w, n);
}

fn writeLinear(w: *std.Io.Writer, l: Linear) !void {
    if (l.has_pct) {
        try parser.writeNumber(w, l.pct);
        try w.writeByte('%');
        if (l.value != 0 or !l.has_value) {
            if (l.value < 0) {
                try w.writeAll(" - ");
                try parser.writeNumber(w, -l.value);
            } else {
                try w.writeAll(" + ");
                try parser.writeNumber(w, l.value);
            }
            try w.writeAll("px");
        }
    } else {
        try parser.writeNumber(w, l.value);
        try w.writeAll("px");
    }
}

fn writeInner(w: *std.Io.Writer, n: Node) std.Io.Writer.Error!void {
    switch (n) {
        .leaf => |d| {
            try parser.writeNumber(w, d.value);
            try w.writeAll(switch (d.unit) {
                .number => "",
                .percent => "%",
                .px => "px",
                .deg => "deg",
                .s => "s",
                else => "",
            });
        },
        .op => |o| {
            const name: ?[]const u8 = switch (o.op) {
                .min => "min",
                .max => "max",
                .clamp => "clamp",
                .round_nearest, .round_up, .round_down, .round_zero => "round",
                .mod => "mod",
                .rem => "rem",
                .abs => "abs",
                .sign => "sign",
                .hypot => "hypot",
                else => null,
            };
            if (name) |nm| {
                try w.writeAll(nm);
                try w.writeByte('(');
                switch (o.op) {
                    .round_up => try w.writeAll("up, "),
                    .round_down => try w.writeAll("down, "),
                    .round_zero => try w.writeAll("to-zero, "),
                    else => {},
                }
                for (o.args, 0..) |a, k| {
                    if (k > 0) try w.writeAll(", ");
                    try writeInner(w, a);
                }
                try w.writeByte(')');
                return;
            }
            if (evalNode(n, null, null)) |l| return writeLinear(w, l);
            try writeInner(w, o.args[0]);
            try w.writeAll(switch (o.op) {
                .add => " + ",
                .sub => " - ",
                .mul => " * ",
                .div => " / ",
                else => " ? ",
            });
            try writeInner(w, o.args[1]);
        },
    }
}

test "calc" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = try parser.parseComponentValues(a, "calc(10% + 2 * 5px) min(1px, 2px)");
    var s = Stream.init(items);
    const n = s.lengthPercent(a).?;
    const l = evalNode(n.calc.*, null, null).?;
    try std.testing.expectEqual(@as(f64, 10), l.pct);
    try std.testing.expectEqual(@as(f64, 10), l.value);
    const m = s.length(a).?;
    try std.testing.expectEqual(@as(f64, 1), evalConstant(m).?);
}
