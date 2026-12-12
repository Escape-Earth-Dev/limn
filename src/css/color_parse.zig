//! Parsing specified CSS colors: keywords, hex colors and the color
//! functions (relative colors and color-mix() included).

const std = @import("std");
const color = @import("color.zig");
const Allocator = std.mem.Allocator;
const numeric = @import("numeric.zig");
const Stream = numeric.Stream;
const parser = @import("parser.zig");
const named_colors = @import("named_colors.zig");
const Space = color.Space;
const CssColor = color.CssColor;
const legacy = color.legacy;
const System = color.System;
const Mix = color.Mix;
const HueMethod = color.HueMethod;
const Spec = color.Spec;
const normalizeHue = color.normalizeHue;
const hslToSrgb = color.hslToSrgb;
const hwbToSrgb = color.hwbToSrgb;
const convert = color.convert;
const toSrgb = color.toSrgb;

pub fn parse(arena: Allocator, s: *Stream) ?Spec {
    const p = s.peek() orelse return null;
    switch (p) {
        .token => |t| switch (t) {
            .ident => |name| {
                const r = parseKeyword(name, s.ua) orelse return null;
                s.i += 1;
                return r;
            },
            .hash => |h| {
                const c = parseHex(h.value) orelse return null;
                s.i += 1;
                return .{ .color = c };
            },
            else => return null,
        },
        .function => |f| {
            const r = parseFunction(arena, f, s.ua) orelse return null;
            s.i += 1;
            return r;
        },
        else => return null,
    }
}

fn parseKeyword(name: []const u8, ua: bool) ?Spec {
    if (std.ascii.eqlIgnoreCase(name, "currentcolor")) return .current;
    if (std.ascii.eqlIgnoreCase(name, "transparent")) return .{ .color = CssColor.transparent };
    if (named_colors.get(name)) |c| return .{ .color = CssColor.fromRgba(c) };
    if (numeric.keywordFromName(System, name)) |sys| return .{ .system = sys };
    const internal = [_]struct { []const u8, System, bool }{
        .{ "-webkit-link", ._webkit_link, false },
        .{ "-webkit-activelink", ._webkit_activelink, false },
        .{ "-webkit-focus-ring-color", ._webkit_focus_ring_color, false },
        .{ "-internal-quirk-inherit", ._internal_quirk_inherit, true },
        .{ "-internal-spelling-error-color", ._internal_spelling_error_color, true },
    };
    for (internal) |e| if (std.ascii.eqlIgnoreCase(name, e[0])) {
        if (e[2] and !ua) return null;
        return .{ .system = e[1] };
    };
    return null;
}

fn parseHex(h: []const u8) ?CssColor {
    for (h) |ch| if (!std.ascii.isHex(ch)) return null;
    const hv = struct {
        fn d(ch: u8) u8 {
            return std.fmt.charToDigit(ch, 16) catch 0;
        }
    }.d;
    return switch (h.len) {
        3, 4 => legacy(@floatFromInt(hv(h[0]) * 17), @floatFromInt(hv(h[1]) * 17), @floatFromInt(hv(h[2]) * 17), if (h.len == 4) @as(f64, @floatFromInt(hv(h[3]) * 17)) / 255 else 1),
        6, 8 => legacy(@floatFromInt(hv(h[0]) * 16 + hv(h[1])), @floatFromInt(hv(h[2]) * 16 + hv(h[3])), @floatFromInt(hv(h[4]) * 16 + hv(h[5])), if (h.len == 8) @as(f64, @floatFromInt(hv(h[6]) * 16 + hv(h[7]))) / 255 else 1),
        else => null,
    };
}

const Comp = union(enum) { none, num: f64, pct: f64 };

/// Reads a color component: number, percentage, angle (as degrees, for
/// hues) or `none`.
fn component(arena: Allocator, s: *Stream, rel: ?*const RelCtx) ?Comp {
    if (s.eatIdent("none")) return .none;
    if (rel) |r| {
        if (s.peek()) |p| if (p == .token and p.token == .ident) {
            if (r.lookup(p.token.ident)) |v| {
                s.i += 1;
                return .{ .num = v };
            }
        };
    }
    // Channel keywords inside math functions become their numbers.
    if (rel) |r| if (s.peek()) |p| if (p == .function) {
        const sub = substChannels(arena, &.{p}, r) orelse return null;
        var ts = Stream{ .items = sub, .ua = s.ua };
        const n = ts.numeric(arena) orelse return null;
        s.i += 1;
        return compFromNumeric(n);
    };
    const n = s.numeric(arena) orelse return null;
    return compFromNumeric(n);
}

/// A copy of `items` with relative-color channel keywords replaced by
/// number tokens.
fn substChannels(arena: Allocator, items: []const parser.ComponentValue, r: *const RelCtx) ?[]const parser.ComponentValue {
    const out = arena.alloc(parser.ComponentValue, items.len) catch return null;
    for (items, 0..) |cv, i| {
        out[i] = switch (cv) {
            .token => |t| blk: {
                if (t == .ident) if (r.lookup(t.ident)) |v| break :blk .{ .token = .{ .number = .{ .value = v, .int = false } } };
                break :blk cv;
            },
            .function => |fun| .{ .function = .{ .name = fun.name, .args = substChannels(arena, fun.args, r) orelse return null } },
            .block => |blk| .{ .block = .{ .kind = blk.kind, .items = substChannels(arena, blk.items, r) orelse return null } },
        };
    }
    return out;
}

fn compFromNumeric(n: numeric.Numeric) ?Comp {
    switch (n) {
        .dim => |d| return switch (d.unit.category()) {
            .number => .{ .num = d.value },
            .percent => .{ .pct = d.value },
            .angle => .{ .num = d.value * d.unit.canonicalFactor().? },
            .length, .time, .frequency, .resolution, .flex => null,
        },
        .calc => |c| {
            const l = numeric.evalNode(c.*, null, null);
            const v = l orelse return null;
            if (v.has_pct and !v.has_value) return .{ .pct = v.pct };
            if (v.has_pct) return null;
            return .{ .num = v.value };
        },
    }
}

/// Channel keywords of relative color syntax.
const RelCtx = struct {
    names: [4][]const u8,
    vals: [4]f64,

    fn lookup(r: *const RelCtx, name: []const u8) ?f64 {
        for (r.names, r.vals) |n, v| if (n.len > 0 and std.ascii.eqlIgnoreCase(n, name)) return v;
        return null;
    }

    fn resolver(r: *const RelCtx) numeric.Resolver {
        return .{ .ctx = r, .lengthUnit = struct {
            fn f(_: *const anyopaque, _: numeric.Unit) f64 {
                return 0;
            }
        }.f };
    }
};

fn compValue(c: Comp, pct_scale: f64) f64 {
    return switch (c) {
        .none => 0,
        .num => |v| v,
        .pct => |v| v * pct_scale / 100,
    };
}

fn parseFunction(arena: Allocator, f: parser.ComponentValue.Function, ua: bool) ?Spec {
    var buf: [16]u8 = undefined;
    if (f.name.len > buf.len) return null;
    const name = std.ascii.lowerString(&buf, f.name);
    var s = Stream{ .items = f.args, .ua = ua };
    if (std.mem.eql(u8, name, "light-dark")) {
        const a = parse(arena, &s) orelse return null;
        if (!s.eatComma()) return null;
        const b = parse(arena, &s) orelse return null;
        if (!s.atEnd()) return null;
        const pair = arena.create([2]Spec) catch return null;
        pair.* = .{ a, b };
        return .{ .light_dark = pair }; // (even of two colors: it depends on the scheme)
    }
    if (std.mem.eql(u8, name, "color-mix")) return parseMix(arena, &s);
    // Relative color syntax: `from <color>`.
    var rel: ?RelCtx = null;
    if (s.eatIdent("from")) {
        const origin = parse(arena, &s) orelse return null;
        if (origin != .color) return null; // depends on currentColor: unsupported
        rel = relContext(name, origin.color) orelse return null;
    }
    const relp: ?*const RelCtx = if (rel) |*r| r else null;
    if (std.mem.eql(u8, name, "rgb") or std.mem.eql(u8, name, "rgba")) return parseRgb(arena, &s, relp);
    if (std.mem.eql(u8, name, "hsl") or std.mem.eql(u8, name, "hsla")) return parseHslHwb(arena, &s, relp, true);
    if (std.mem.eql(u8, name, "hwb")) return parseHslHwb(arena, &s, relp, false);
    if (std.mem.eql(u8, name, "lab")) return parseLabLike(arena, &s, relp, .lab);
    if (std.mem.eql(u8, name, "lch")) return parseLabLike(arena, &s, relp, .lch);
    if (std.mem.eql(u8, name, "oklab")) return parseLabLike(arena, &s, relp, .oklab);
    if (std.mem.eql(u8, name, "oklch")) return parseLabLike(arena, &s, relp, .oklch);
    if (std.mem.eql(u8, name, "color")) return parseColorFn(arena, &s, relp);
    return null;
}

fn relContext(fn_name: []const u8, origin: CssColor) ?RelCtx {
    var r: RelCtx = .{ .names = .{ "", "", "", "alpha" }, .vals = .{ 0, 0, 0, origin.alpha } };
    if (std.mem.eql(u8, fn_name, "rgb") or std.mem.eql(u8, fn_name, "rgba")) {
        const s = toSrgb(origin);
        r.names[0] = "r";
        r.names[1] = "g";
        r.names[2] = "b";
        r.vals[0] = s[0] * 255;
        r.vals[1] = s[1] * 255;
        r.vals[2] = s[2] * 255;
        return r;
    }
    const target: Space = if (std.mem.eql(u8, fn_name, "hsl") or std.mem.eql(u8, fn_name, "hsla")) .hsl else if (std.mem.eql(u8, fn_name, "hwb")) .hwb else if (std.mem.eql(u8, fn_name, "lab")) .lab else if (std.mem.eql(u8, fn_name, "lch")) .lch else if (std.mem.eql(u8, fn_name, "oklab")) .oklab else if (std.mem.eql(u8, fn_name, "oklch")) .oklch else .srgb;
    const v = convert(origin, target);
    const names: [3][]const u8 = switch (target) {
        .hsl => .{ "h", "s", "l" },
        .hwb => .{ "h", "w", "b" },
        .lab, .oklab => .{ "l", "a", "b" },
        .lch, .oklch => .{ "l", "c", "h" },
        .legacy, .srgb, .srgb_linear, .display_p3, .a98_rgb, .prophoto_rgb, .rec2020, .xyz_d50, .xyz_d65 => .{ "r", "g", "b" },
    };
    for (0..3) |k| {
        r.names[k] = names[k];
        r.vals[k] = v[k];
    }
    if (target == .hsl or target == .hwb) {
        r.vals[1] *= 100;
        r.vals[2] *= 100;
    }
    return r;
}

fn parseAlpha(arena: Allocator, s: *Stream, rel: ?*const RelCtx) ?f64 {
    const c = component(arena, s, rel) orelse return null;
    return std.math.clamp(switch (c) {
        .none => 0,
        .num => |v| v,
        .pct => |v| v / 100,
    }, 0, 1);
}

fn parseRgb(arena: Allocator, s: *Stream, rel: ?*const RelCtx) ?Spec {
    const first = component(arena, s, rel) orelse return null;
    var comps: [3]Comp = .{ first, .none, .none };
    var alpha: f64 = if (rel) |r| r.vals[3] else 1;
    if (s.eatComma()) {
        // Legacy comma syntax: all numbers or all percentages, no `none`.
        if (first == .none) return null;
        for (1..3) |k| {
            if (k > 1 and !s.eatComma()) return null;
            comps[k] = component(arena, s, rel) orelse return null;
            if (comps[k] == .none or std.meta.activeTag(comps[k]) != std.meta.activeTag(first)) return null;
        }
        if (s.eatComma()) alpha = parseAlpha(arena, s, rel) orelse return null;
    } else {
        for (1..3) |k| comps[k] = component(arena, s, rel) orelse return null;
        if (s.eatDelim('/')) alpha = parseAlpha(arena, s, rel) orelse return null;
    }
    if (!s.atEnd()) return null;
    if (rel != null) {
        return .{ .color = .{ .space = .srgb, .c = .{ @floatCast(compValue(comps[0], 255) / 255), @floatCast(compValue(comps[1], 255) / 255), @floatCast(compValue(comps[2], 255) / 255) }, .alpha = @floatCast(alpha) } };
    }
    return .{ .color = legacy(compValue(comps[0], 255), compValue(comps[1], 255), compValue(comps[2], 255), alpha) };
}

fn parseHslHwb(arena: Allocator, s: *Stream, rel: ?*const RelCtx, is_hsl: bool) ?Spec {
    const h = component(arena, s, rel) orelse return null;
    if (h == .pct) return null;
    var alpha: f64 = if (rel) |r| r.vals[3] else 1;
    // Legacy syntax: hsl() with commas.
    const commas = is_hsl and s.eatComma();
    const c1 = component(arena, s, rel) orelse return null;
    if (commas and !s.eatComma()) return null;
    const c2 = component(arena, s, rel) orelse return null;
    if (commas) {
        if (c1 != .pct or c2 != .pct) return null;
        if (s.eatComma()) alpha = parseAlpha(arena, s, rel) orelse return null;
    } else {
        if (s.eatDelim('/')) alpha = parseAlpha(arena, s, rel) orelse return null;
    }
    if (!s.atEnd()) return null;
    const hue = compValue(h, 0);
    const x = compValue(c1, 100) / 100;
    const y = compValue(c2, 100) / 100;
    const rgbv = if (is_hsl) hslToSrgb(hue, x, y) else hwbToSrgb(hue, x, y);
    if (rel != null) return .{ .color = .{ .space = .srgb, .c = .{ @floatCast(rgbv[0]), @floatCast(rgbv[1]), @floatCast(rgbv[2]) }, .alpha = @floatCast(alpha) } };
    return .{ .color = legacy(rgbv[0] * 255, rgbv[1] * 255, rgbv[2] * 255, alpha) };
}

fn parseLabLike(arena: Allocator, s: *Stream, rel: ?*const RelCtx, space: Space) ?Spec {
    var comps: [3]Comp = @splat(.none);
    for (0..3) |k| comps[k] = component(arena, s, rel) orelse return null;
    var alpha: f64 = if (rel) |r| r.vals[3] else 1;
    var alpha_none = false;
    if (s.eatDelim('/')) {
        if (s.eatIdent("none")) {
            alpha_none = true;
            alpha = 0;
        } else alpha = parseAlpha(arena, s, rel) orelse return null;
    }
    if (!s.atEnd()) return null;
    var out: CssColor = .{ .space = space, .alpha = @floatCast(alpha) };
    // Percentage references: L 100 (lab/lch) or 1 (ok*); a/b 125 (lab) or
    // 0.4 (oklab); chroma 150 (lch) or 0.4 (oklch).
    const l_ref: f64 = if (space == .lab or space == .lch) 100 else 1;
    const ab_ref: f64 = switch (space) {
        .lab => 125,
        .oklab => 0.4,
        .lch => 150,
        .oklch => 0.4,
        .legacy, .srgb, .srgb_linear, .display_p3, .a98_rgb, .prophoto_rgb, .rec2020, .xyz_d50, .xyz_d65, .hsl, .hwb => 0.4,
    };
    for (comps, 0..) |c, k| {
        if (c == .none) out.none |= @as(u4, 1) << @intCast(k);
        var v = compValue(c, if (k == 0) l_ref else ab_ref);
        if (k == 0) v = std.math.clamp(v, 0, l_ref);
        if (k == 1 and (space == .lch or space == .oklch)) v = @max(v, 0);
        if (k == 2 and (space == .lch or space == .oklch)) v = normalizeHue(v);
        out.c[k] = @floatCast(v);
    }
    if (alpha_none) out.none |= 8;
    return .{ .color = out };
}

fn parseColorFn(arena: Allocator, s: *Stream, rel: ?*const RelCtx) ?Spec {
    const sp_name = s.ident() orelse return null;
    const map = std.StaticStringMap(Space).initComptime(.{
        .{ "srgb", .srgb },       .{ "srgb-linear", .srgb_linear },   .{ "display-p3", .display_p3 },
        .{ "a98-rgb", .a98_rgb }, .{ "prophoto-rgb", .prophoto_rgb }, .{ "rec2020", .rec2020 },
        .{ "xyz", .xyz_d65 },     .{ "xyz-d50", .xyz_d50 },           .{ "xyz-d65", .xyz_d65 },
    });
    var buf: [16]u8 = undefined;
    if (sp_name.len > buf.len) return null;
    const space = map.get(std.ascii.lowerString(&buf, sp_name)) orelse return null;
    var out: CssColor = .{ .space = space };
    for (0..3) |k| {
        const c = component(arena, s, rel) orelse return null;
        if (c == .none) out.none |= @as(u4, 1) << @intCast(k);
        out.c[k] = @floatCast(compValue(c, 1));
    }
    if (s.eatDelim('/')) out.alpha = @floatCast(parseAlpha(arena, s, rel) orelse return null);
    if (!s.atEnd()) return null;
    return .{ .color = out };
}

fn parseMix(arena: Allocator, s: *Stream) ?Spec {
    if (!s.eatIdent("in")) return null;
    const sp_name = s.ident() orelse return null;
    const map = std.StaticStringMap(Space).initComptime(.{
        .{ "srgb", .srgb },                 .{ "srgb-linear", .srgb_linear }, .{ "display-p3", .display_p3 }, .{ "a98-rgb", .a98_rgb },
        .{ "prophoto-rgb", .prophoto_rgb }, .{ "rec2020", .rec2020 },         .{ "xyz", .xyz_d65 },           .{ "xyz-d50", .xyz_d50 },
        .{ "xyz-d65", .xyz_d65 },           .{ "lab", .lab },                 .{ "lch", .lch },               .{ "oklab", .oklab },
        .{ "oklch", .oklch },               .{ "hsl", .hsl },                 .{ "hwb", .hwb },
    });
    var buf: [16]u8 = undefined;
    if (sp_name.len > buf.len) return null;
    const space = map.get(std.ascii.lowerString(&buf, sp_name)) orelse return null;
    var hue: HueMethod = .shorter;
    if (space.isPolar()) {
        if (s.keyword(HueMethod)) |h| {
            if (!s.eatIdent("hue")) return null;
            hue = h;
        }
    }
    if (!s.eatComma()) return null;
    const a = parseMixSide(arena, s) orelse return null;
    if (!s.eatComma()) return null;
    const b = parseMixSide(arena, s) orelse return null;
    if (!s.atEnd()) return null;
    const mp = arena.create(Mix) catch return null;
    mp.* = .{ .space = space, .hue = hue, .a = a.spec, .a_pct = a.pct, .b = b.spec, .b_pct = b.pct };
    return .{ .mix = mp };
}

/// A color of color-mix() with its percentage (before or after it).
fn parseMixSide(arena: Allocator, s: *Stream) ?struct { spec: Spec, pct: ?f32 } {
    var pct: ?f32 = null;
    if (s.numericOf(arena, &.{.percent}, false)) |p| pct = @floatCast(p.fixed() orelse return null);
    const spec = parse(arena, s) orelse return null;
    if (pct == null) if (s.numericOf(arena, &.{.percent}, false)) |p| {
        pct = @floatCast(p.fixed() orelse return null);
    };
    return .{ .spec = spec, .pct = pct };
}
