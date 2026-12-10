//! CSS colors (CSS Color 4/5): parsing, color space conversion, mixing and
//! serialization as Blink's getComputedStyle prints them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const numeric = @import("numeric.zig");
const Stream = numeric.Stream;
const parser = @import("parser.zig");
const named_colors = @import("named_colors.zig");
const Rgba = @import("values.zig").Color;

pub const Space = enum {
    /// rgb()/hsl()/hwb()/hex/named colors: serialized as rgb()/rgba() with
    /// 8-bit components.
    legacy,
    srgb,
    srgb_linear,
    display_p3,
    a98_rgb,
    prophoto_rgb,
    rec2020,
    xyz_d50,
    xyz_d65,
    lab,
    lch,
    oklab,
    oklch,
    /// Only used as interpolation spaces.
    hsl,
    hwb,

    pub fn isRectangularRgb(s: Space) bool {
        return switch (s) {
            .legacy, .srgb, .srgb_linear, .display_p3, .a98_rgb, .prophoto_rgb, .rec2020 => true,
            else => false,
        };
    }

    pub fn isPolar(s: Space) bool {
        return s == .lch or s == .oklch or s == .hsl or s == .hwb;
    }
};

/// A computed color. Legacy colors keep sRGB components in 0..255 and an
/// 8-bit alpha (like Blink); other spaces keep their own components.
pub const CssColor = struct {
    space: Space = .legacy,
    c: [3]f32 = .{ 0, 0, 0 },
    alpha: f32 = 1,
    /// Bit k set: component k is `none` (bit 3: alpha).
    none: u4 = 0,

    pub const transparent: CssColor = .{ .alpha = 0 };
    pub const black: CssColor = .{};
    pub const white: CssColor = .{ .c = .{ 255, 255, 255 } };

    pub fn rgb(r: u8, g: u8, b: u8) CssColor {
        return .{ .c = .{ @floatFromInt(r), @floatFromInt(g), @floatFromInt(b) } };
    }

    pub fn fromRgba(x: Rgba) CssColor {
        return .{ .c = .{ @floatFromInt(x.r), @floatFromInt(x.g), @floatFromInt(x.b) }, .alpha = @as(f32, @floatFromInt(x.a)) / 255 };
    }

    pub fn isTransparent(c: CssColor) bool {
        return c.alpha <= 0;
    }

    pub fn isOpaque(c: CssColor) bool {
        return c.alpha >= 1;
    }

    pub fn eql(a: CssColor, b: CssColor) bool {
        return a.space == b.space and a.alpha == b.alpha and a.none == b.none and a.c[0] == b.c[0] and a.c[1] == b.c[1] and a.c[2] == b.c[2];
    }

    /// The color as 8-bit sRGB for drawing (out-of-gamut colors clipped).
    pub fn toRgba(c: CssColor) Rgba {
        const s = toSrgb(c);
        return .{
            .r = to8(s[0]),
            .g = to8(s[1]),
            .b = to8(s[2]),
            .a = to8(c.alpha),
        };
    }

    /// Multiplies alpha (opacity, disabled control colors).
    pub fn withAlpha(c: CssColor, a: f32) CssColor {
        var r = c;
        r.alpha = a;
        return r;
    }
};

fn to8(x: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(x, 0, 1) * 255));
}

/// Makes an 8-bit legacy color (alpha quantized to 8 bits like Blink).
pub fn legacy(r: f64, g: f64, b: f64, a: f64) CssColor {
    const a8 = @round(std.math.clamp(a, 0, 1) * 255);
    return .{ .space = .legacy, .c = .{ @floatCast(std.math.clamp(r, 0, 255)), @floatCast(std.math.clamp(g, 0, 255)), @floatCast(std.math.clamp(b, 0, 255)) }, .alpha = @floatCast(a8 / 255) };
}

// ----------------------------------------------------------------------
// System colors (light scheme, Chromium on Windows)

pub const System = enum {
    accentcolor,
    accentcolortext,
    activetext,
    buttonborder,
    buttonface,
    buttontext,
    canvas,
    canvastext,
    field,
    fieldtext,
    graytext,
    highlight,
    highlighttext,
    linktext,
    mark,
    marktext,
    selecteditem,
    selecteditemtext,
    visitedtext,
    // Deprecated system colors still accepted.
    activeborder,
    activecaption,
    appworkspace,
    background,
    buttonhighlight,
    buttonshadow,
    captiontext,
    inactiveborder,
    inactivecaption,
    inactivecaptiontext,
    infobackground,
    infotext,
    menu,
    menutext,
    scrollbar,
    threeddarkshadow,
    threedface,
    threedhighlight,
    threedlightshadow,
    threedshadow,
    window,
    windowframe,
    windowtext,
    // Chromium internal / -webkit- values.
    _internal_quirk_inherit,
    _webkit_link,
    _webkit_activelink,
    _webkit_focus_ring_color,
    _internal_spelling_error_color,

    pub fn color(s: System, dark: bool) CssColor {
        if (dark) return switch (s) {
            .canvas, .window => CssColor.rgb(18, 18, 18),
            .field => CssColor.rgb(59, 59, 59),
            .buttonface => CssColor.rgb(107, 107, 107),
            .buttonborder => CssColor.white,
            .canvastext, .fieldtext, .buttontext, .windowtext => CssColor.white,
            .linktext, ._webkit_link => CssColor.rgb(158, 158, 255),
            .visitedtext => CssColor.rgb(208, 173, 240),
            else => s.color(false),
        };
        return switch (s) {
            .canvas, .field, .window, .infobackground, .threedhighlight, .buttonhighlight, .background => CssColor.white,
            .canvastext, .fieldtext, .windowtext, .menutext, .captiontext, .infotext, .inactivecaptiontext, .buttontext, .marktext, .threeddarkshadow, .windowframe => CssColor.black,
            .buttonface, .threedface, .buttonshadow, .threedlightshadow, .menu, .scrollbar, .inactivecaption, .inactiveborder, .activecaption, .activeborder, .appworkspace => CssColor.rgb(240, 240, 240),
            .threedshadow => CssColor.rgb(118, 118, 118),
            .buttonborder => CssColor.black,
            .graytext => CssColor.rgb(109, 109, 109),
            .highlight => CssColor.rgb(0, 120, 215),
            .selecteditem => CssColor.rgb(25, 103, 210),
            .highlighttext, .selecteditemtext => CssColor.white,
            // LinkText follows the Windows hot-track color; -webkit-link is Blink's.
            // (VisitedText and ActiveText too, on Windows.)
            .linktext, .visitedtext, .activetext => CssColor.rgb(0, 102, 204),
            ._webkit_link => CssColor.rgb(0, 0, 238),
            ._webkit_activelink => CssColor.rgb(255, 0, 0),
            .mark => CssColor.rgb(255, 255, 0),
            .accentcolor => CssColor.rgb(0, 117, 255),
            .accentcolortext => CssColor.white,
            ._webkit_focus_ring_color => CssColor.rgb(16, 16, 16),
            ._internal_spelling_error_color => CssColor.rgb(255, 0, 0),
            ._internal_quirk_inherit => CssColor.black,
        };
    }
};

// ----------------------------------------------------------------------
// Specified colors

pub const Mix = struct {
    space: Space,
    hue: HueMethod,
    a: Spec,
    a_pct: ?f32,
    b: Spec,
    b_pct: ?f32,
};

pub const HueMethod = enum { shorter, longer, increasing, decreasing };

/// A specified color: may depend on currentColor or the color scheme.
pub const Spec = union(enum) {
    color: CssColor,
    current,
    system: System,
    light_dark: *const [2]Spec,
    mix: *const Mix,

    pub fn resolve(s: Spec, current: CssColor, dark: bool) CssColor {
        return switch (s) {
            .color => |c| c,
            .current => current,
            .system => |x| x.color(dark),
            .light_dark => |p| p[if (dark) 1 else 0].resolve(current, dark),
            .mix => |m| mix(m.*, current, dark),
        };
    }

    pub fn dependsOnCurrent(s: Spec) bool {
        return switch (s) {
            .current => true,
            .light_dark => |p| p[0].dependsOnCurrent() or p[1].dependsOnCurrent(),
            .mix => |m| m.a.dependsOnCurrent() or m.b.dependsOnCurrent(),
            else => false,
        };
    }
};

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

pub fn parseHex(h: []const u8) ?CssColor {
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
        .dim => |d| return switch (d.unit) {
            .number => .{ .num = d.value },
            .percent => .{ .pct = d.value },
            .deg, .grad, .rad, .turn => .{ .num = d.value * d.unit.canonicalFactor().? },
            else => null,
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
        _ = r;
        return .{ .ctx = undefined, .lengthUnit = struct {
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
        if (a == .color and b == .color) {} // still depends on scheme
        return .{ .light_dark = pair };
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
        else => .{ "r", "g", "b" },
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
    var c1: Comp = undefined;
    var c2: Comp = undefined;
    var alpha: f64 = if (rel) |r| r.vals[3] else 1;
    if (is_hsl and s.eatComma()) {
        c1 = component(arena, s, rel) orelse return null;
        if (!s.eatComma()) return null;
        c2 = component(arena, s, rel) orelse return null;
        if (c1 != .pct or c2 != .pct) return null;
        if (s.eatComma()) alpha = parseAlpha(arena, s, rel) orelse return null;
    } else {
        c1 = component(arena, s, rel) orelse return null;
        c2 = component(arena, s, rel) orelse return null;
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
    var comps: [3]Comp = undefined;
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
        else => 0.4,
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
        .{ "srgb", .srgb },               .{ "srgb-linear", .srgb_linear }, .{ "display-p3", .display_p3 },
        .{ "a98-rgb", .a98_rgb },         .{ "prophoto-rgb", .prophoto_rgb }, .{ "rec2020", .rec2020 },
        .{ "xyz", .xyz_d65 },             .{ "xyz-d50", .xyz_d50 },         .{ "xyz-d65", .xyz_d65 },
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
        .{ "srgb", .srgb },         .{ "srgb-linear", .srgb_linear }, .{ "display-p3", .display_p3 }, .{ "a98-rgb", .a98_rgb },
        .{ "prophoto-rgb", .prophoto_rgb }, .{ "rec2020", .rec2020 }, .{ "xyz", .xyz_d65 },       .{ "xyz-d50", .xyz_d50 },
        .{ "xyz-d65", .xyz_d65 },   .{ "lab", .lab },                 .{ "lch", .lch },             .{ "oklab", .oklab },
        .{ "oklch", .oklch },       .{ "hsl", .hsl },                 .{ "hwb", .hwb },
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
    var m: Mix = .{ .space = space, .hue = hue, .a = undefined, .a_pct = null, .b = undefined, .b_pct = null };
    inline for (.{ "a", "b" }, 0..) |side, k| {
        if (k == 1 and !s.eatComma()) return null;
        var pct: ?f32 = null;
        if (s.numericOf(arena, &.{.percent}, false)) |p| pct = @floatCast(p.fixed() orelse return null);
        @field(m, side) = parse(arena, s) orelse return null;
        if (pct == null) if (s.numericOf(arena, &.{.percent}, false)) |p| {
            pct = @floatCast(p.fixed() orelse return null);
        };
        @field(m, side ++ "_pct") = pct;
    }
    if (!s.atEnd()) return null;
    const mp = arena.create(Mix) catch return null;
    mp.* = m;
    return .{ .mix = mp };
}

// ----------------------------------------------------------------------
// Conversion

fn normalizeHue(h: f64) f64 {
    var x = @mod(h, 360);
    if (x < 0) x += 360;
    return x;
}

pub fn hslToSrgb(h_in: f64, s: f64, l: f64) [3]f64 {
    const h = normalizeHue(h_in);
    const sat = std.math.clamp(s, 0, 1);
    const lig = std.math.clamp(l, 0, 1);
    const f = struct {
        fn f(n: f64, hh: f64, ss: f64, ll: f64) f64 {
            const k = @mod(n + hh / 30, 12);
            const a = ss * @min(ll, 1 - ll);
            return ll - a * @max(-1, @min(k - 3, @min(9 - k, 1)));
        }
    }.f;
    return .{ f(0, h, sat, lig), f(8, h, sat, lig), f(4, h, sat, lig) };
}

pub fn hwbToSrgb(h: f64, w_in: f64, b_in: f64) [3]f64 {
    var w = std.math.clamp(w_in, 0, 1);
    var b = std.math.clamp(b_in, 0, 1);
    if (w + b >= 1) {
        const gray = w / (w + b);
        return .{ gray, gray, gray };
    }
    const base = hslToSrgb(h, 1, 0.5);
    var out: [3]f64 = undefined;
    for (0..3) |k| out[k] = base[k] * (1 - w - b) + w;
    _ = &w;
    _ = &b;
    return out;
}

fn srgbToHsl(c: [3]f64) [3]f64 {
    const r = c[0];
    const g = c[1];
    const b = c[2];
    const mx = @max(r, @max(g, b));
    const mn = @min(r, @min(g, b));
    var h: f64 = std.math.nan(f64);
    var s: f64 = 0;
    const l = (mn + mx) / 2;
    const d = mx - mn;
    if (d != 0) {
        s = if (l == 0 or l == 1) 0 else (mx - l) / @min(l, 1 - l);
        if (mx == r) h = (g - b) / d + (if (g < b) @as(f64, 6) else 0) else if (mx == g) h = (b - r) / d + 2 else h = (r - g) / d + 4;
        h *= 60;
    }
    return .{ if (std.math.isNan(h)) 0 else h, s, l };
}

fn srgbToHwb(c: [3]f64) [3]f64 {
    const hsl = srgbToHsl(c);
    const w = @min(c[0], @min(c[1], c[2]));
    const b = 1 - @max(c[0], @max(c[1], c[2]));
    return .{ hsl[0], w, b };
}

fn gammaDecode(x: f64) f64 {
    const a = @abs(x);
    const v = if (a <= 0.04045) a / 12.92 else std.math.pow(f64, (a + 0.055) / 1.055, 2.4);
    return std.math.copysign(v, x);
}

fn gammaEncode(x: f64) f64 {
    const a = @abs(x);
    const v = if (a > 0.0031308) 1.055 * std.math.pow(f64, a, 1.0 / 2.4) - 0.055 else 12.92 * a;
    return std.math.copysign(v, x);
}

fn mulMat(m: [9]f64, v: [3]f64) [3]f64 {
    return .{
        m[0] * v[0] + m[1] * v[1] + m[2] * v[2],
        m[3] * v[0] + m[4] * v[1] + m[5] * v[2],
        m[6] * v[0] + m[7] * v[1] + m[8] * v[2],
    };
}

const lin_srgb_to_xyz65 = [9]f64{ 0.41239079926595934, 0.357584339383878, 0.1804807884018343, 0.21263900587151027, 0.715168678767756, 0.07219231536073371, 0.01933081871559182, 0.11919477979462598, 0.9505321522496607 };
const xyz65_to_lin_srgb = [9]f64{ 3.2409699419045226, -1.537383177570094, -0.4986107602930034, -0.9692436362808796, 1.8759675015077202, 0.04155505740717559, 0.05563007969699366, -0.20397695888897652, 1.0569715142428786 };
const lin_p3_to_xyz65 = [9]f64{ 0.4865709486482162, 0.26566769316909306, 0.1982172852343625, 0.2289745640697488, 0.6917385218365064, 0.079286914093745, 0.0, 0.04511338185890264, 1.043944368900976 };
const xyz65_to_lin_p3 = [9]f64{ 2.493496911941425, -0.9313836179191239, -0.40271078445071684, -0.8294889695615747, 1.7626640603183463, 0.023624685841943577, 0.03584583024378447, -0.07617238926804182, 0.9568845240076872 };
const lin_a98_to_xyz65 = [9]f64{ 0.5766690429101305, 0.1855582379065463, 0.1882286462349947, 0.29734497525053605, 0.6273635662554661, 0.0752914584939978, 0.02703136138641234, 0.07068885253582723, 0.9913375368376388 };
const xyz65_to_lin_a98 = [9]f64{ 2.0415879038107465, -0.5650069742788596, -0.34473135077832956, -0.9692436362808795, 1.8759675015077202, 0.04155505740717557, 0.013444280632031142, -0.11836239223101838, 1.0151749943912054 };
const lin_rec2020_to_xyz65 = [9]f64{ 0.6369580483012914, 0.14461690358620832, 0.1688809751641721, 0.2627002120112671, 0.6779980715188708, 0.05930171646986196, 0.000000000000000, 0.028072693049087428, 1.060985057710791 };
const xyz65_to_lin_rec2020 = [9]f64{ 1.7166511879712674, -0.35567078377639233, -0.25336628137365974, -0.6666843518324892, 1.6164812366349395, 0.01576854581391113, 0.017639857445310783, -0.042770613257808524, 0.9421031212354738 };
const lin_prophoto_to_xyz50 = [9]f64{ 0.7977604896723027, 0.13518583717574031, 0.0313493495815248, 0.2880711282292934, 0.7118432178101014, 0.00008565396060525902, 0.0, 0.0, 0.8251046025104601 };
const xyz50_to_lin_prophoto = [9]f64{ 1.3457989731028281, -0.25558010007997534, -0.05110628506753401, -0.5446224939028347, 1.5082327413132781, 0.02053603239147973, 0.0, 0.0, 1.2119675456389454 };
const d65_to_d50 = [9]f64{ 1.0479298208405488, 0.022946793341019088, -0.05019222954313557, 0.029627815688159344, 0.990434484573249, -0.01707382502938514, -0.009243058152591178, 0.015055144896577895, 0.7518742899580008 };
const d50_to_d65 = [9]f64{ 0.9554734527042182, -0.023098536874261423, 0.0632593086610217, -0.028369706963208136, 1.0099954580058226, 0.021041398966943008, 0.012314001688319899, -0.020507696433477912, 1.3303659366080753 };
const d50_white = [3]f64{ 0.3457 / 0.3585, 1.0, (1.0 - 0.3457 - 0.3585) / 0.3585 };

fn xyz50ToLab(xyz: [3]f64) [3]f64 {
    const e = 216.0 / 24389.0;
    const k = 24389.0 / 27.0;
    var f: [3]f64 = undefined;
    for (0..3) |i| {
        const v = xyz[i] / d50_white[i];
        f[i] = if (v > e) std.math.cbrt(v) else (k * v + 16) / 116;
    }
    return .{ 116 * f[1] - 16, 500 * (f[0] - f[1]), 200 * (f[1] - f[2]) };
}

fn labToXyz50(lab: [3]f64) [3]f64 {
    const k = 24389.0 / 27.0;
    const e = 216.0 / 24389.0;
    const f1 = (lab[0] + 16) / 116;
    const f0 = lab[1] / 500 + f1;
    const f2 = f1 - lab[2] / 200;
    const x = if (f0 * f0 * f0 > e) f0 * f0 * f0 else (116 * f0 - 16) / k;
    const y = if (lab[0] > k * e) std.math.pow(f64, (lab[0] + 16) / 116, 3) else lab[0] / k;
    const z = if (f2 * f2 * f2 > e) f2 * f2 * f2 else (116 * f2 - 16) / k;
    return .{ x * d50_white[0], y * d50_white[1], z * d50_white[2] };
}

fn xyz65ToOklab(xyz: [3]f64) [3]f64 {
    const m1 = [9]f64{ 0.8190224379967030, 0.3619062600528904, -0.1288737815209879, 0.0329836539323885, 0.9292868615863434, 0.0361446663506424, 0.0481771893596242, 0.2642395317527308, 0.6335478284694309 };
    const m2 = [9]f64{ 0.2104542683093140, 0.7936177747023054, -0.0040720430116193, 1.9779985324311684, -2.4285922420485799, 0.4505937096174110, 0.0259040424655478, 0.7827717124575296, -0.8086757549230774 };
    var lms = mulMat(m1, xyz);
    for (&lms) |*x| x.* = std.math.cbrt(x.*);
    return mulMat(m2, lms);
}

fn oklabToXyz65(lab: [3]f64) [3]f64 {
    const m1 = [9]f64{ 1.0000000000000000, 0.3963377773761749, 0.2158037573099136, 1.0000000000000000, -0.1055613458156586, -0.0638541728258133, 1.0000000000000000, -0.0894841775298119, -1.2914855480194092 };
    const m2 = [9]f64{ 1.2268798758459243, -0.5578149944602171, 0.2813910456659647, -0.0405757452148008, 1.1122868032803170, -0.0717110580655164, -0.0763729366746601, -0.4214933324022432, 1.5869240198367816 };
    var lms = mulMat(m1, lab);
    for (&lms) |*x| x.* = x.* * x.* * x.*;
    return mulMat(m2, lms);
}

fn polarToRect(v: [3]f64) [3]f64 {
    const h = v[2] * std.math.pi / 180;
    return .{ v[0], v[1] * @cos(h), v[1] * @sin(h) };
}

fn rectToPolar(v: [3]f64) [3]f64 {
    const c = @sqrt(v[1] * v[1] + v[2] * v[2]);
    var h = std.math.atan2(v[2], v[1]) * 180 / std.math.pi;
    if (h < 0) h += 360;
    return .{ v[0], c, h };
}

/// Converts a color to XYZ D65.
fn toXyz65(c: CssColor) [3]f64 {
    const v = [3]f64{ c.c[0], c.c[1], c.c[2] };
    return switch (c.space) {
        .legacy => mulMat(lin_srgb_to_xyz65, .{ gammaDecode(v[0] / 255), gammaDecode(v[1] / 255), gammaDecode(v[2] / 255) }),
        .srgb => mulMat(lin_srgb_to_xyz65, .{ gammaDecode(v[0]), gammaDecode(v[1]), gammaDecode(v[2]) }),
        .srgb_linear => mulMat(lin_srgb_to_xyz65, v),
        .display_p3 => mulMat(lin_p3_to_xyz65, .{ gammaDecode(v[0]), gammaDecode(v[1]), gammaDecode(v[2]) }),
        .a98_rgb => blk: {
            const g = struct {
                fn f(x: f64) f64 {
                    return std.math.copysign(std.math.pow(f64, @abs(x), 563.0 / 256.0), x);
                }
            }.f;
            break :blk mulMat(lin_a98_to_xyz65, .{ g(v[0]), g(v[1]), g(v[2]) });
        },
        .prophoto_rgb => blk: {
            const g = struct {
                fn f(x: f64) f64 {
                    const a = @abs(x);
                    return std.math.copysign(if (a <= 16.0 / 512.0) a / 16 else std.math.pow(f64, a, 1.8), x);
                }
            }.f;
            break :blk mulMat(d50_to_d65, mulMat(lin_prophoto_to_xyz50, .{ g(v[0]), g(v[1]), g(v[2]) }));
        },
        .rec2020 => blk: {
            const g = struct {
                fn f(x: f64) f64 {
                    const alpha = 1.09929682680944;
                    const beta = 0.018053968510807;
                    const a = @abs(x);
                    return std.math.copysign(if (a < beta * 4.5) a / 4.5 else std.math.pow(f64, (a + alpha - 1) / alpha, 1.0 / 0.45), x);
                }
            }.f;
            break :blk mulMat(lin_rec2020_to_xyz65, .{ g(v[0]), g(v[1]), g(v[2]) });
        },
        .xyz_d65 => v,
        .xyz_d50 => mulMat(d50_to_d65, v),
        .lab => mulMat(d50_to_d65, labToXyz50(v)),
        .lch => mulMat(d50_to_d65, labToXyz50(polarToRect(v))),
        .oklab => oklabToXyz65(v),
        .oklch => oklabToXyz65(polarToRect(v)),
        .hsl => mulMat(lin_srgb_to_xyz65, blk: {
            const s = hslToSrgb(v[0], v[1], v[2]);
            break :blk .{ gammaDecode(s[0]), gammaDecode(s[1]), gammaDecode(s[2]) };
        }),
        .hwb => mulMat(lin_srgb_to_xyz65, blk: {
            const s = hwbToSrgb(v[0], v[1], v[2]);
            break :blk .{ gammaDecode(s[0]), gammaDecode(s[1]), gammaDecode(s[2]) };
        }),
    };
}

/// Converts a color's components to `space` (sRGB-like spaces in 0..1,
/// hsl/hwb saturation etc. in 0..1).
pub fn convert(c: CssColor, space: Space) [3]f64 {
    if (c.space == space and space != .legacy) return .{ c.c[0], c.c[1], c.c[2] };
    if (space == .srgb and c.space == .legacy) return .{ c.c[0] / 255.0, c.c[1] / 255.0, c.c[2] / 255.0 };
    const xyz = toXyz65(c);
    return switch (space) {
        .legacy => blk: {
            const l = mulMat(xyz65_to_lin_srgb, xyz);
            break :blk .{ gammaEncode(l[0]) * 255, gammaEncode(l[1]) * 255, gammaEncode(l[2]) * 255 };
        },
        .srgb => blk: {
            const l = mulMat(xyz65_to_lin_srgb, xyz);
            break :blk .{ gammaEncode(l[0]), gammaEncode(l[1]), gammaEncode(l[2]) };
        },
        .srgb_linear => mulMat(xyz65_to_lin_srgb, xyz),
        .display_p3 => blk: {
            const l = mulMat(xyz65_to_lin_p3, xyz);
            break :blk .{ gammaEncode(l[0]), gammaEncode(l[1]), gammaEncode(l[2]) };
        },
        .a98_rgb => blk: {
            const l = mulMat(xyz65_to_lin_a98, xyz);
            const g = struct {
                fn f(x: f64) f64 {
                    return std.math.copysign(std.math.pow(f64, @abs(x), 256.0 / 563.0), x);
                }
            }.f;
            break :blk .{ g(l[0]), g(l[1]), g(l[2]) };
        },
        .prophoto_rgb => blk: {
            const l = mulMat(xyz50_to_lin_prophoto, mulMat(d65_to_d50, xyz));
            const g = struct {
                fn f(x: f64) f64 {
                    const a = @abs(x);
                    return std.math.copysign(if (a >= 1.0 / 512.0) std.math.pow(f64, a, 1.0 / 1.8) else 16 * a, x);
                }
            }.f;
            break :blk .{ g(l[0]), g(l[1]), g(l[2]) };
        },
        .rec2020 => blk: {
            const l = mulMat(xyz65_to_lin_rec2020, xyz);
            const g = struct {
                fn f(x: f64) f64 {
                    const alpha = 1.09929682680944;
                    const beta = 0.018053968510807;
                    const a = @abs(x);
                    return std.math.copysign(if (a > beta) alpha * std.math.pow(f64, a, 0.45) - (alpha - 1) else 4.5 * a, x);
                }
            }.f;
            break :blk .{ g(l[0]), g(l[1]), g(l[2]) };
        },
        .xyz_d65 => xyz,
        .xyz_d50 => mulMat(d65_to_d50, xyz),
        .lab => xyz50ToLab(mulMat(d65_to_d50, xyz)),
        .lch => rectToPolar(xyz50ToLab(mulMat(d65_to_d50, xyz))),
        .oklab => xyz65ToOklab(xyz),
        .oklch => rectToPolar(xyz65ToOklab(xyz)),
        .hsl, .hwb => blk: {
            const l = mulMat(xyz65_to_lin_srgb, xyz);
            const s = [3]f64{ gammaEncode(l[0]), gammaEncode(l[1]), gammaEncode(l[2]) };
            break :blk if (space == .hsl) srgbToHsl(s) else srgbToHwb(s);
        },
    };
}

/// sRGB components in 0..1 (unclipped) for drawing.
pub fn toSrgb(c: CssColor) [3]f32 {
    if (c.space == .legacy) return .{ c.c[0] / 255, c.c[1] / 255, c.c[2] / 255 };
    const v = convert(c, .srgb);
    return .{ @floatCast(v[0]), @floatCast(v[1]), @floatCast(v[2]) };
}

fn mix(m: Mix, current: CssColor, dark: bool) CssColor {
    const a = m.a.resolve(current, dark);
    const b = m.b.resolve(current, dark);
    // Percentages normalize to sum 100%.
    var p1: f64 = 50;
    var p2: f64 = 50;
    if (m.a_pct != null and m.b_pct != null) {
        p1 = m.a_pct.?;
        p2 = m.b_pct.?;
    } else if (m.a_pct) |x| {
        p1 = x;
        p2 = 100 - x;
    } else if (m.b_pct) |x| {
        p2 = x;
        p1 = 100 - x;
    }
    const sum = p1 + p2;
    var alpha_mult: f64 = 1;
    if (sum < 100) alpha_mult = sum / 100;
    if (sum <= 0) return CssColor.transparent;
    const w2 = p2 / sum;
    const w1 = 1 - w2;
    var ca = convert(a, m.space);
    var cb = convert(b, m.space);
    // Premultiply by alpha (hue not premultiplied).
    const hue_idx: ?usize = switch (m.space) {
        .hsl, .hwb => 0,
        .lch, .oklch => 2,
        else => null,
    };
    // Missing hue (achromatic) takes the other color's hue.
    if (hue_idx) |hi| {
        if (isAchromatic(a, m.space, ca)) ca[hi] = cb[hi];
        if (isAchromatic(b, m.space, cb)) cb[hi] = ca[hi];
        var h1 = ca[hi];
        var h2 = cb[hi];
        switch (m.hue) {
            .shorter => {
                if (h2 - h1 > 180) h1 += 360 else if (h2 - h1 < -180) h2 += 360;
            },
            .longer => {
                if (0 < h2 - h1 and h2 - h1 < 180) h1 += 360 else if (-180 < h2 - h1 and h2 - h1 <= 0) h2 += 360;
            },
            .increasing => if (h2 < h1) {
                h2 += 360;
            },
            .decreasing => if (h1 < h2) {
                h1 += 360;
            },
        }
        ca[hi] = h1;
        cb[hi] = h2;
    }
    const aa: f64 = a.alpha;
    const ba: f64 = b.alpha;
    const out_a = aa * w1 + ba * w2;
    var out: [3]f64 = undefined;
    for (0..3) |k| {
        if (hue_idx != null and k == hue_idx.?) {
            out[k] = normalizeHue(ca[k] * w1 + cb[k] * w2);
        } else if (out_a == 0) {
            out[k] = ca[k] * w1 + cb[k] * w2;
        } else {
            out[k] = (ca[k] * aa * w1 + cb[k] * ba * w2) / out_a;
        }
    }
    const final_alpha: f32 = @floatCast(out_a * alpha_mult);
    switch (m.space) {
        .hsl, .hwb => {
            const s = if (m.space == .hsl) hslToSrgb(out[0], out[1], out[2]) else hwbToSrgb(out[0], out[1], out[2]);
            // Blink serializes hsl/hwb mixes as color(srgb ...).
            return .{ .space = .srgb, .c = .{ @floatCast(s[0]), @floatCast(s[1]), @floatCast(s[2]) }, .alpha = final_alpha };
        },
        else => return .{ .space = m.space, .c = .{ @floatCast(out[0]), @floatCast(out[1]), @floatCast(out[2]) }, .alpha = final_alpha },
    }
}

fn isAchromatic(orig: CssColor, space: Space, v: [3]f64) bool {
    if (orig.space == space and orig.none & (if (space == .hsl or space == .hwb) @as(u4, 1) else 4) != 0) return true;
    return switch (space) {
        .hsl => v[1] < 1e-6,
        .hwb => v[1] + v[2] >= 1 - 1e-6,
        .lch => v[1] < 1e-4,
        .oklch => v[1] < 1e-6,
        else => false,
    };
}

/// Interpolates between two colors in `space` (gradients, animations):
/// premultiplied, `t` in 0..1. Returns 8-bit sRGB.
pub fn interpolate(a: CssColor, b: CssColor, t: f32, space: Space) Rgba {
    return interpolateHue(a, b, t, space, .shorter);
}

pub fn interpolateHue(a: CssColor, b: CssColor, t: f32, space: Space, hue: HueMethod) Rgba {
    const m: Mix = .{ .space = space, .hue = hue, .a = .{ .color = a }, .a_pct = (1 - t) * 100, .b = .{ .color = b }, .b_pct = t * 100 };
    return mix(m, CssColor.black, false).toRgba();
}

// ----------------------------------------------------------------------
// Serialization (Blink's getComputedStyle form)

pub fn write(w: *std.Io.Writer, c: CssColor) std.Io.Writer.Error!void {
    switch (c.space) {
        .legacy, .hsl, .hwb => {
            const r = @round(std.math.clamp(c.c[0], 0, 255));
            const g = @round(std.math.clamp(c.c[1], 0, 255));
            const b = @round(std.math.clamp(c.c[2], 0, 255));
            if (c.alpha >= 1) return w.print("rgb({d}, {d}, {d})", .{ r, g, b });
            try w.print("rgba({d}, {d}, {d}, ", .{ r, g, b });
            try writeLegacyAlpha(w, c.alpha);
            try w.writeByte(')');
        },
        .lab, .lch, .oklab, .oklch => {
            try w.writeAll(switch (c.space) {
                .lab => "lab(",
                .lch => "lch(",
                .oklab => "oklab(",
                else => "oklch(",
            });
            for (0..3) |k| {
                if (k > 0) try w.writeByte(' ');
                try writeComp(w, c, k);
            }
            try writeModernAlpha(w, c);
            try w.writeByte(')');
        },
        else => {
            try w.writeAll("color(");
            try w.writeAll(switch (c.space) {
                .srgb => "srgb",
                .srgb_linear => "srgb-linear",
                .display_p3 => "display-p3",
                .a98_rgb => "a98-rgb",
                .prophoto_rgb => "prophoto-rgb",
                .rec2020 => "rec2020",
                .xyz_d50 => "xyz-d50",
                else => "xyz-d65",
            });
            for (0..3) |k| {
                try w.writeByte(' ');
                try writeComp(w, c, k);
            }
            try writeModernAlpha(w, c);
            try w.writeByte(')');
        },
    }
}

fn writeComp(w: *std.Io.Writer, c: CssColor, k: usize) !void {
    if (c.none & (@as(u4, 1) << @intCast(k)) != 0) return w.writeAll("none");
    try parser.writeNumber(w, c.c[k]);
}

fn writeModernAlpha(w: *std.Io.Writer, c: CssColor) !void {
    if (c.none & 8 != 0) return w.writeAll(" / none");
    if (c.alpha >= 1) return;
    try w.writeAll(" / ");
    try parser.writeNumber(w, c.alpha);
}

/// Legacy alpha: two decimals if they round-trip to the same 8-bit value,
/// else three.
fn writeLegacyAlpha(w: *std.Io.Writer, alpha: f32) !void {
    const a8 = @round(@as(f64, alpha) * 255);
    var v = @round(@as(f64, alpha) * 100) / 100;
    if (@round(v * 255) != a8) v = @round(@as(f64, alpha) * 1000) / 1000;
    try parser.writeNumber(w, v);
}

test "colors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "rgba(0,0,0,.123)", "rgba(0, 0, 0, 0.12)" },
        .{ "rgb(10.4, 20.6, 30)", "rgb(10, 21, 30)" },
        .{ "hsl(120 50% 50% / 0.3)", "rgba(64, 191, 64, 0.3)" },
        .{ "oklch(70% 0.1 200)", "oklch(0.7 0.1 200)" },
        .{ "lab(50 20 30)", "lab(50 20 30)" },
        .{ "color(display-p3 1 0 0)", "color(display-p3 1 0 0)" },
        .{ "color-mix(in srgb, red, blue)", "color(srgb 0.5 0 0.5)" },
        .{ "#12345678", "rgba(18, 52, 86, 0.47)" },
        .{ "hwb(200 10% 20%)", "rgb(26, 145, 204)" },
        .{ "rgb(from red r g b / 50%)", "color(srgb 1 0 0 / 0.5)" },
    };
    for (cases) |cs| {
        const items = try parser.parseComponentValues(a, cs[0]);
        var s = Stream.init(items);
        const spec = parse(a, &s) orelse return error.ParseFailed;
        var aw: std.Io.Writer.Allocating = .init(a);
        try write(&aw.writer, spec.resolve(CssColor.black, false));
        try std.testing.expectEqualStrings(cs[1], aw.written());
    }
}
