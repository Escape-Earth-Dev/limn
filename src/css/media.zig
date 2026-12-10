//! Media queries (Media Queries 4/5), container size queries and @supports
//! conditions.

const std = @import("std");
const Allocator = std.mem.Allocator;
const parser = @import("parser.zig");
const CV = parser.ComponentValue;
const numeric = @import("numeric.zig");
const Stream = numeric.Stream;

/// The environment media queries are evaluated against.
pub const Env = struct {
    width: f32,
    height: f32,
    /// Device pixel ratio.
    resolution: f32 = 1,
    dark: bool = false,
    reduced_motion: bool = false,
    /// Primary input can hover / is a fine pointer (desktop mouse).
    hover: bool = true,
    fine_pointer: bool = true,
    print: bool = false,
    /// Font size for em/rem units in queries (the initial font size).
    font_size: f32 = 16,
};

pub const Cmp = enum { lt, le, eq, ge, gt };

pub const Value = union(enum) {
    /// A length (px), resolution (dppx), number or ratio.
    num: f64,
    ratio: [2]f64,
    ident: []const u8,
    /// Font-relative length to resolve against Env.font_size.
    em: f64,
};

pub const Feature = struct {
    name: []const u8,
    /// Boolean context when null.
    value: ?Value = null,
    cmp: Cmp = .eq,
    /// Second comparison of a range `a < width < b` (applied as feature cmp2 value2).
    value2: ?Value = null,
    cmp2: Cmp = .eq,
};

pub const Node = union(enum) {
    always: bool,
    /// <general-enclosed> or an unknown feature: "unknown" in the
    /// three-valued logic of Media Queries 4 (false at the top level).
    unknown,
    feature: Feature,
    not: *const Node,
    @"and": []const Node,
    @"or": []const Node,
    media_type: struct { name: []const u8, only: bool },
};

pub const MediaList = struct {
    queries: []const Node,

    pub fn matches(m: MediaList, env: Env) bool {
        if (m.queries.len == 0) return true;
        for (m.queries) |q| if (eval(q, env)) return true;
        return false;
    }
};

pub fn parseMediaList(arena: Allocator, items: []const CV) !MediaList {
    const parts = try parser.splitCommas(arena, items);
    if (parts.len == 1 and parts[0].len == 0) return .{ .queries = &.{} };
    var list: std.ArrayList(Node) = .empty;
    for (parts) |p| {
        var s = Stream.init(p);
        // An invalid query is "not all".
        const q = (try parseQuery(arena, &s)) orelse Node{ .always = false };
        try list.append(arena, if (s.atEnd()) q else Node{ .always = false });
    }
    return .{ .queries = list.items };
}

fn parseQuery(a: Allocator, s: *Stream) Allocator.Error!?Node {
    const m = s.mark();
    // [not|only]? <type> [and <condition-without-or>]?
    var negate = false;
    var only = false;
    if (s.eatIdent("not")) negate = true else if (s.eatIdent("only")) only = true;
    if (s.peek()) |p| if (p == .token and p.token == .ident) {
        const t = p.token.ident;
        if (!std.ascii.eqlIgnoreCase(t, "and") and !std.ascii.eqlIgnoreCase(t, "or") and !std.ascii.eqlIgnoreCase(t, "not")) {
            s.i += 1;
            var node: Node = .{ .media_type = .{ .name = t, .only = only } };
            if (s.eatIdent("and")) {
                const cond = try parseCondition(a, s, false) orelse return null;
                const both = try a.alloc(Node, 2);
                both[0] = node;
                both[1] = cond;
                node = .{ .@"and" = both };
            }
            if (negate) {
                const inner = try a.create(Node);
                inner.* = node;
                return .{ .not = inner };
            }
            return node;
        }
    };
    s.reset(m);
    return parseCondition(a, s, true);
}

/// <media-condition>; `allow_or` false for <media-condition-without-or>.
pub fn parseCondition(a: Allocator, s: *Stream, allow_or: bool) Allocator.Error!?Node {
    if (s.eatIdent("not")) {
        const inner = try parseInParens(a, s) orelse return null;
        const p = try a.create(Node);
        p.* = inner;
        return .{ .not = p };
    }
    const first = try parseInParens(a, s) orelse return null;
    var list: std.ArrayList(Node) = .empty;
    try list.append(a, first);
    var kind: ?bool = null; // true = and, false = or
    while (true) {
        if (s.eatIdent("and")) {
            if (kind == false) return null;
            kind = true;
        } else if (allow_or and s.eatIdent("or")) {
            if (kind == true) return null;
            kind = false;
        } else break;
        try list.append(a, try parseInParens(a, s) orelse return null);
    }
    if (list.items.len == 1) return first;
    return if (kind.?) .{ .@"and" = list.items } else .{ .@"or" = list.items };
}

fn parseInParens(a: Allocator, s: *Stream) Allocator.Error!?Node {
    const p = s.peek() orelse return null;
    if (p == .function) {
        // <general-enclosed>: unknown.
        s.i += 1;
        return .unknown;
    }
    if (!(p == .block and p.block.kind == .paren)) return null;
    s.i += 1;
    var inner = Stream{ .items = p.block.items };
    // Nested condition?
    const m = inner.mark();
    if (try parseCondition(a, &inner, true)) |c| {
        if (inner.atEnd()) return c;
    }
    inner.reset(m);
    if (parseFeature(a, &inner)) |f| {
        if (inner.atEnd()) return .{ .feature = f };
    }
    return .unknown;
}

fn parseCmp(s: *Stream) ?Cmp {
    const p = s.peek() orelse return null;
    if (p.isDelim('=')) {
        s.i += 1;
        return .eq;
    }
    if (p.isDelim('<') or p.isDelim('>')) {
        const lt = p.isDelim('<');
        s.i += 1;
        // `<=` must not have whitespace between.
        if (s.i < s.items.len and s.items[s.i].isDelim('=')) {
            s.i += 1;
            return if (lt) .le else .ge;
        }
        return if (lt) .lt else .gt;
    }
    return null;
}

fn flip(c: Cmp) Cmp {
    return switch (c) {
        .lt => .gt,
        .le => .ge,
        .gt => .lt,
        .ge => .le,
        .eq => .eq,
    };
}

fn parseValue(a: Allocator, s: *Stream) ?Value {
    _ = a;
    const p = s.peek() orelse return null;
    switch (p) {
        .token => |t| switch (t) {
            .ident => |id| {
                s.i += 1;
                return .{ .ident = id };
            },
            .number => |n| {
                s.i += 1;
                // <ratio>: number / number
                const m = s.mark();
                if (s.eatDelim('/')) {
                    if (s.peek()) |q| if (q == .token and q.token == .number) {
                        s.i += 1;
                        return .{ .ratio = .{ n.value, q.token.number.value } };
                    };
                    s.reset(m);
                }
                return .{ .num = n.value };
            },
            .dimension => |d| {
                s.i += 1;
                const u = numeric.Unit.fromName(d.unit, false) orelse return null;
                if (u == .em or u == .rem) return .{ .em = d.num.value };
                if (u == .vw or u == .vh or u == .vmin or u == .vmax) return null;
                const f = u.canonicalFactor() orelse return null;
                return .{ .num = d.num.value * f };
            },
            else => return null,
        },
        .function => {
            var arena_buf: [4096]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&arena_buf);
            const n = s.numeric(fba.allocator()) orelse return null;
            const val = numeric.evalConstant(n) orelse return null;
            return .{ .num = val };
        },
        else => return null,
    }
}

fn parseFeature(a: Allocator, s: *Stream) ?Feature {
    // (name), (name: value), (name op value), (value op name), (v1 op name op v2)
    const m = s.mark();
    if (s.ident()) |name| {
        if (s.atEnd()) return .{ .name = name };
        if (s.peek()) |p| if (p == .token and p.token == .colon) {
            s.i += 1;
            const val = parseValue(a, s) orelse return null;
            return .{ .name = name, .value = val };
        };
        if (parseCmp(s)) |c| {
            const val = parseValue(a, s) orelse return null;
            return .{ .name = name, .value = val, .cmp = c };
        }
        s.reset(m);
    }
    const v1 = parseValue(a, s) orelse return null;
    const c1 = parseCmp(s) orelse return null;
    const name = s.ident() orelse return null;
    var f: Feature = .{ .name = name, .value = v1, .cmp = flip(c1) };
    if (parseCmp(s)) |c2| {
        f.value2 = parseValue(a, s) orelse return null;
        f.cmp2 = c2;
    }
    return f;
}

pub fn eval(n: Node, env: Env) bool {
    return evalK(n, env) orelse false;
}

/// Kleene three-valued evaluation (null = unknown).
fn evalK(n: Node, env: Env) ?bool {
    return switch (n) {
        .always => |b| b,
        .unknown => null,
        .not => |x| if (evalK(x.*, env)) |r| !r else null,
        .@"and" => |l| blk: {
            var unknown = false;
            for (l) |x| {
                const r = evalK(x, env) orelse {
                    unknown = true;
                    continue;
                };
                if (!r) break :blk false;
            }
            break :blk if (unknown) null else true;
        },
        .@"or" => |l| blk: {
            var unknown = false;
            for (l) |x| {
                const r = evalK(x, env) orelse {
                    unknown = true;
                    continue;
                };
                if (r) break :blk true;
            }
            break :blk if (unknown) null else false;
        },
        .media_type => |t| blk: {
            if (std.ascii.eqlIgnoreCase(t.name, "all")) break :blk true;
            if (std.ascii.eqlIgnoreCase(t.name, "screen")) break :blk !env.print;
            if (std.ascii.eqlIgnoreCase(t.name, "print")) break :blk env.print;
            break :blk false;
        },
        .feature => |f| evalFeature(f, env),
    };
}

fn cmpNum(c: Cmp, actual: f64, val: f64) bool {
    const eps = 1e-6;
    return switch (c) {
        .lt => actual < val - eps,
        .le => actual <= val + eps,
        .eq => @abs(actual - val) <= eps,
        .ge => actual >= val - eps,
        .gt => actual > val + eps,
    };
}

fn numOf(v: Value, env: Env) ?f64 {
    return switch (v) {
        .num => |x| x,
        .em => |x| x * env.font_size,
        .ratio => |r| if (r[1] == 0) std.math.inf(f64) else r[0] / r[1],
        .ident => null,
    };
}

fn evalFeature(f: Feature, env: Env) ?bool {
    var buf: [40]u8 = undefined;
    if (f.name.len > buf.len) return null;
    var name = std.ascii.lowerString(&buf, f.name);
    var cmp = f.cmp;
    // min-/max- prefixes (also -webkit-min-device-pixel-ratio).
    var prefixed = false;
    if (std.mem.startsWith(u8, name, "-webkit-min-") or std.mem.startsWith(u8, name, "-webkit-max-")) {
        cmp = if (name[9] == 'i') .ge else .le;
        prefixed = true;
        // "-webkit-min-device-pixel-ratio" -> "-webkit-device-pixel-ratio"
        const rest = name[12..];
        std.mem.copyForwards(u8, buf[8..], rest);
        name = buf[0 .. 8 + rest.len];
    } else if (std.mem.startsWith(u8, name, "min-")) {
        name = name[4..];
        cmp = .ge;
        prefixed = true;
    } else if (std.mem.startsWith(u8, name, "max-")) {
        name = name[4..];
        cmp = .le;
        prefixed = true;
    }
    if (prefixed and f.value == null) return false;
    const eq = std.mem.eql;
    const ratio = if (env.height > 0) env.width / env.height else 0;
    const NumFeat = struct { name: []const u8, val: f64 };
    const num_feats = [_]NumFeat{
        .{ .name = "width", .val = env.width },
        .{ .name = "height", .val = env.height },
        .{ .name = "device-width", .val = env.width },
        .{ .name = "device-height", .val = env.height },
        .{ .name = "aspect-ratio", .val = ratio },
        .{ .name = "device-aspect-ratio", .val = ratio },
        .{ .name = "resolution", .val = env.resolution },
        .{ .name = "-webkit-device-pixel-ratio", .val = env.resolution },
        .{ .name = "color", .val = 8 },
        .{ .name = "color-index", .val = 0 },
        .{ .name = "monochrome", .val = 0 },
        .{ .name = "grid", .val = 0 },
    };
    for (num_feats) |nf| if (eq(u8, name, nf.name)) {
        const v1 = f.value orelse return nf.val != 0;
        var x = numOf(v1, env) orelse return false;
        // Resolutions compare at Blink's precision (37.8dpcm matches 1dppx).
        if (std.mem.indexOf(u8, nf.name, "resolution") != null or std.mem.indexOf(u8, nf.name, "pixel-ratio") != null) x = @round(x * 1000) / 1000;
        if (!cmpNum(cmp, nf.val, x)) return false;
        if (f.value2) |v2| {
            const y = numOf(v2, env) orelse return false;
            if (!cmpNum(f.cmp2, nf.val, y)) return false;
        }
        return true;
    };
    // Discrete features.
    const known = [_][]const u8{ "orientation", "prefers-color-scheme", "prefers-reduced-motion", "prefers-reduced-transparency", "prefers-reduced-data", "prefers-contrast", "forced-colors", "hover", "any-hover", "pointer", "any-pointer", "display-mode", "scripting", "update", "overflow-block", "overflow-inline", "color-gamut", "dynamic-range", "video-dynamic-range" };
    for (known) |k| {
        if (eq(u8, name, k)) break;
    } else return null;
    const val = f.value;
    const id: ?[]const u8 = if (val) |vv| (if (vv == .ident) vv.ident else null) else null;
    if (val != null and id == null) return false;
    const is = struct {
        fn m(x: ?[]const u8, want: []const u8) bool {
            return if (x) |s| std.ascii.eqlIgnoreCase(s, want) else false;
        }
    }.m;
    if (eq(u8, name, "orientation")) {
        const portrait = env.height >= env.width;
        if (id == null) return true;
        return if (portrait) is(id, "portrait") else is(id, "landscape");
    }
    if (eq(u8, name, "prefers-color-scheme")) {
        if (id == null) return true;
        return if (env.dark) is(id, "dark") else is(id, "light");
    }
    if (eq(u8, name, "prefers-reduced-motion")) return if (id == null) env.reduced_motion else (if (env.reduced_motion) is(id, "reduce") else is(id, "no-preference"));
    if (eq(u8, name, "prefers-reduced-transparency") or eq(u8, name, "prefers-reduced-data")) return if (id == null) false else is(id, "no-preference");
    if (eq(u8, name, "prefers-contrast")) return if (id == null) false else is(id, "no-preference");
    if (eq(u8, name, "forced-colors")) return if (id == null) false else is(id, "none");
    if (eq(u8, name, "hover") or eq(u8, name, "any-hover")) return if (id == null) env.hover else (if (env.hover) is(id, "hover") else is(id, "none"));
    if (eq(u8, name, "pointer") or eq(u8, name, "any-pointer")) return if (id == null) true else (if (env.fine_pointer) is(id, "fine") else is(id, "coarse"));
    if (eq(u8, name, "display-mode")) return if (id == null) true else is(id, "browser");
    if (eq(u8, name, "scripting")) return if (id == null) false else is(id, "none");
    if (eq(u8, name, "update")) return if (id == null) true else is(id, "fast");
    if (eq(u8, name, "overflow-block") or eq(u8, name, "overflow-inline")) return if (id == null) true else is(id, "scroll");
    if (eq(u8, name, "color-gamut")) return if (id == null) true else is(id, "srgb");
    if (eq(u8, name, "dynamic-range") or eq(u8, name, "video-dynamic-range")) return if (id == null) true else is(id, "standard");
    return null;
}

// ----------------------------------------------------------------------
// Container queries

pub const ContainerQuery = struct {
    name: ?[]const u8,
    condition: Node,
};

pub fn parseContainerQuery(a: Allocator, items: []const CV) !?ContainerQuery {
    var s = Stream.init(items);
    var name: ?[]const u8 = null;
    if (s.peek()) |p| if (p == .token and p.token == .ident and !p.isIdent("not")) {
        name = p.token.ident;
        s.i += 1;
    };
    const cond = try parseCondition(a, &s, true) orelse return null;
    if (!s.atEnd()) return null;
    return .{ .name = name, .condition = cond };
}

/// Evaluates a container condition against a container's content box size.
pub fn evalContainer(n: Node, width: ?f32, height: ?f32, font_size: f32) bool {
    return switch (n) {
        .always => |b| b,
        .unknown => false,
        .not => |x| !evalContainer(x.*, width, height, font_size),
        .@"and" => |l| blk: {
            for (l) |x| if (!evalContainer(x, width, height, font_size)) break :blk false;
            break :blk true;
        },
        .@"or" => |l| blk: {
            for (l) |x| if (evalContainer(x, width, height, font_size)) break :blk true;
            break :blk false;
        },
        .media_type => false,
        .feature => |f| blk: {
            var env: Env = .{ .width = width orelse 0, .height = height orelse 0, .font_size = font_size };
            const name = f.name;
            const eq = std.ascii.eqlIgnoreCase;
            const strip = if (std.mem.startsWith(u8, name, "min-") or std.mem.startsWith(u8, name, "max-")) name[4..] else name;
            if ((eq(strip, "width") or eq(strip, "inline-size")) and width == null) break :blk false;
            if ((eq(strip, "height") or eq(strip, "block-size")) and height == null) break :blk false;
            if ((eq(strip, "aspect-ratio") or eq(strip, "orientation")) and (width == null or height == null)) break :blk false;
            var ff = f;
            if (eq(strip, "inline-size")) ff.name = if (std.mem.startsWith(u8, name, "min-")) "min-width" else if (std.mem.startsWith(u8, name, "max-")) "max-width" else "width";
            if (eq(strip, "block-size")) ff.name = if (std.mem.startsWith(u8, name, "min-")) "min-height" else if (std.mem.startsWith(u8, name, "max-")) "max-height" else "height";
            env.hover = true;
            break :blk evalFeature(ff, env) orelse false;
        },
    };
}

// ----------------------------------------------------------------------
// @supports

pub const DeclChecker = *const fn (ctx: *const anyopaque, name: []const u8, value: []const CV) bool;
pub const SelectorChecker = *const fn (ctx: *const anyopaque, sel: []const CV) bool;

pub const SupportsCtx = struct {
    ctx: *const anyopaque,
    decl: DeclChecker,
    selector: SelectorChecker,
};

pub fn evalSupports(items: []const CV, sc: SupportsCtx) bool {
    var s = Stream.init(items);
    if (supportsCondition(&s, sc)) |r| {
        if (s.atEnd()) return r;
    }
    // @import supports(): a bare declaration is allowed.
    var d = Stream.init(items);
    return supportsDecl(&d, sc);
}

fn supportsCondition(s: *Stream, sc: SupportsCtx) ?bool {
    if (s.eatIdent("not")) {
        const r = supportsInParens(s, sc) orelse return null;
        return !r;
    }
    var result = supportsInParens(s, sc) orelse return null;
    var kind: ?bool = null;
    while (true) {
        if (s.eatIdent("and")) {
            if (kind == false) return null;
            kind = true;
            const r = supportsInParens(s, sc) orelse return null;
            result = result and r;
        } else if (s.eatIdent("or")) {
            if (kind == true) return null;
            kind = false;
            const r = supportsInParens(s, sc) orelse return null;
            result = result or r;
        } else break;
    }
    return result;
}

fn supportsInParens(s: *Stream, sc: SupportsCtx) ?bool {
    const p = s.peek() orelse return null;
    if (p == .function) {
        s.i += 1;
        if (std.ascii.eqlIgnoreCase(p.function.name, "selector")) return sc.selector(sc.ctx, p.function.args);
        // font-tech(), font-format() and unknown functions.
        if (std.ascii.eqlIgnoreCase(p.function.name, "font-tech")) {
            var fs = Stream.init(p.function.args);
            const t = fs.ident() orelse return false;
            const techs = [_][]const u8{ "features-opentype", "features-aat", "color-colrv0", "color-colrv1", "color-sbix", "color-cbdt", "variations", "palettes", "incremental" };
            for (techs) |x| if (std.ascii.eqlIgnoreCase(t, x)) return true;
            return false;
        }
        if (std.ascii.eqlIgnoreCase(p.function.name, "font-format")) {
            var fs = Stream.init(p.function.args);
            const f = fs.ident() orelse return false;
            return std.ascii.eqlIgnoreCase(f, "truetype") or std.ascii.eqlIgnoreCase(f, "opentype") or std.ascii.eqlIgnoreCase(f, "woff") or std.ascii.eqlIgnoreCase(f, "woff2") or std.ascii.eqlIgnoreCase(f, "collection");
        }
        return false;
    }
    if (!(p == .block and p.block.kind == .paren)) return null;
    s.i += 1;
    var inner = Stream.init(p.block.items);
    const m = inner.mark();
    if (supportsCondition(&inner, sc)) |r| {
        if (inner.atEnd()) return r;
    }
    inner.reset(m);
    return supportsDecl(&inner, sc);
}

/// <supports-decl> contents: `name: value`.
fn supportsDecl(s: *Stream, sc: SupportsCtx) bool {
    var inner = s;
    inner.skipWs();
    const name = inner.ident() orelse return false;
    inner.skipWs();
    if (inner.i >= inner.items.len or !(inner.items[inner.i] == .token and inner.items[inner.i].token == .colon)) return false;
    inner.i += 1;
    var rest = inner.items[inner.i..];
    rest = parser.trimWs(rest);
    // Strip !important.
    if (rest.len >= 2 and rest[rest.len - 1].isIdent("important")) {
        var k = rest.len - 2;
        while (k > 0 and rest[k].isWs()) k -= 1;
        if (rest[k].isDelim('!')) rest = parser.trimWs(rest[0..k]);
    }
    return sc.decl(sc.ctx, name, rest);
}

test "media" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env: Env = .{ .width = 800, .height = 600 };
    const cases = [_]struct { []const u8, bool }{
        .{ "screen and (min-width: 600px)", true },
        .{ "(max-width: 600px)", false },
        .{ "(width >= 800px)", true },
        .{ "(400px < width < 700px)", false },
        .{ "print", false },
        .{ "not print", true },
        .{ "(orientation: landscape)", true },
        .{ "(prefers-color-scheme: dark)", false },
        .{ "(min-width: 40em) and (hover)", true },
        .{ "(foo: bar), screen", true },
        .{ "only screen and (min-aspect-ratio: 4/3)", true },
    };
    for (cases) |c| {
        const items = try parser.parseComponentValues(a, c[0]);
        const ml = try parseMediaList(a, items);
        try std.testing.expectEqual(c[1], ml.matches(env));
    }
}
