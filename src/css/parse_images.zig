//! Parsing of images and gradients, positions, shadows, cursors, `contain`
//! and border-image slices.

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("values.zig");
const numeric = @import("numeric.zig");
const Numeric = numeric.Numeric;
const Stream = numeric.Stream;
const parser = @import("parser.zig");
const color = @import("color.zig");
const PE = Allocator.Error;
const pp = @import("parse_props.zig");
const pp_fx = @import("parse_effects.zig");
const Ctx = pp.Ctx;
const keyword = pp.keyword;
const nonNeg = pp.nonNeg;
const lengthNonNeg = pp.lengthNonNeg;
const lpNonNeg = pp.lpNonNeg;
const numberNonNeg = pp.numberNonNeg;
const parseColor = pp.parseColor;
const resolveUrl = pp.resolveUrl;
const expand4 = pp_fx.expand4;

// --- Images

pub fn parseImage(ctx: Ctx, s: *Stream) PE!?v.SpecImage {
    if (s.url()) |u| return .{ .url = resolveUrl(ctx, u) };
    const p = s.peek() orelse return null;
    if (p != .function) return null;
    const f = p.function;
    var buf: [40]u8 = undefined;
    if (f.name.len > buf.len) return null;
    const n = std.ascii.lowerString(&buf, f.name);
    var args = Stream{ .items = f.args, .ua = s.ua };
    const eq = std.mem.eql;
    var g: ?v.GradientT(v.specified) = null;
    if (eq(u8, n, "linear-gradient") or eq(u8, n, "repeating-linear-gradient")) {
        g = try parseLinearGradient(ctx, &args, false);
    } else if (eq(u8, n, "-webkit-linear-gradient") or eq(u8, n, "-webkit-repeating-linear-gradient")) {
        g = try parseLinearGradient(ctx, &args, true);
    } else if (eq(u8, n, "radial-gradient") or eq(u8, n, "repeating-radial-gradient")) {
        g = try parseRadialGradient(ctx, &args);
    } else if (eq(u8, n, "conic-gradient") or eq(u8, n, "repeating-conic-gradient")) {
        g = try parseConicGradient(ctx, &args);
    } else if (eq(u8, n, "image-set") or eq(u8, n, "-webkit-image-set")) {
        // Candidates: <image> [<resolution>]? (Blink accepts neither bare
        // strings nor type()). The one for a 1x display is chosen: the
        // smallest resolution >= 1, else the largest.
        const cands = try parser.splitCommas(ctx.arena, f.args);
        const opts = try ctx.arena.alloc(v.ImageSetOptionT(v.specified), cands.len);
        for (cands, 0..) |c, k| {
            var cs = Stream{ .items = c, .ua = s.ua };
            const im = try parseImage(ctx, &cs) orelse return null;
            if (im == .image_set) return null;
            var res: f64 = 1;
            if (!cs.atEnd()) {
                const r = cs.numericOf(ctx.arena, &.{.resolution}, false) orelse return null;
                res = numeric.evalConstant(r) orelse return null;
                if (res <= 0) return null;
            }
            if (!cs.atEnd()) return null;
            opts[k] = .{ .image = im, .res = @floatCast(res) };
        }
        if (opts.len == 0) return null;
        var chosen: usize = 0;
        for (opts, 0..) |o, k| {
            const cur = opts[chosen].res;
            const better = if (cur >= 1) (o.res >= 1 and o.res < cur) else (o.res > cur);
            if (better) chosen = k;
        }
        const set = try ctx.arena.create(v.ImageSetT(v.specified));
        set.* = .{ .options = opts, .chosen = chosen };
        s.i += 1;
        return .{ .image_set = set };
    } else return null;
    var gr = g orelse return null;
    if (!args.atEnd()) return null;
    gr.repeating = std.mem.find(u8, n, "repeating") != null;
    s.i += 1;
    const gp = try ctx.arena.create(v.GradientT(v.specified));
    gp.* = gr;
    return .{ .gradient = gp };
}

fn parseInterpolation(s: *Stream, g: *v.GradientT(v.specified)) bool {
    if (!s.eatIdent("in")) return false;
    const n = s.ident() orelse return false;
    const map = std.StaticStringMap(color.Space).initComptime(.{
        .{ "srgb", .srgb },                 .{ "srgb-linear", .srgb_linear }, .{ "display-p3", .display_p3 }, .{ "a98-rgb", .a98_rgb },
        .{ "prophoto-rgb", .prophoto_rgb }, .{ "rec2020", .rec2020 },         .{ "xyz", .xyz_d65 },           .{ "xyz-d50", .xyz_d50 },
        .{ "xyz-d65", .xyz_d65 },           .{ "lab", .lab },                 .{ "lch", .lch },               .{ "oklab", .oklab },
        .{ "oklch", .oklch },               .{ "hsl", .hsl },                 .{ "hwb", .hwb },
    });
    var buf: [16]u8 = undefined;
    if (n.len > buf.len) return false;
    g.interpolation = map.get(std.ascii.lowerString(&buf, n)) orelse return false;
    g.has_interpolation = true;
    if (g.interpolation.isPolar()) {
        if (keyword(color.HueMethod, s)) |h| {
            if (!s.eatIdent("hue")) return false;
            g.hue = h;
        }
    }
    return true;
}

fn parseLinearGradient(ctx: Ctx, s: *Stream, webkit: bool) PE!?v.GradientT(v.specified) {
    var g: v.GradientT(v.specified) = .{ .kind = .linear, .stops = &.{} };
    var had = false;
    // Direction and interpolation, in either order.
    for (0..2) |_| {
        if (!g.has_interpolation and s.peek() != null and s.peek().?.isIdent("in")) {
            if (!parseInterpolation(s, &g)) return null;
            had = true;
            continue;
        }
        if (!g.has_direction) {
            if (s.angle(ctx.arena, true)) |ang| {
                g.angle = @floatCast(if (webkit) 90 - ang else ang);
                g.has_direction = true;
                had = true;
                continue;
            }
            if (webkit or s.eatIdent("to")) {
                var h: ?v.PosEdge = null;
                var vv: ?v.PosEdge = null;
                for (0..2) |_| {
                    if (keyword(enum { left, right, top, bottom }, s)) |k| switch (k) {
                        .left, .right => {
                            if (h != null) return null;
                            h = if (k == .left) .left else .right;
                        },
                        .top, .bottom => {
                            if (vv != null) return null;
                            vv = if (k == .top) .top else .bottom;
                        },
                    };
                }
                if (h == null and vv == null) {
                    if (webkit) continue;
                    return null;
                }
                if (webkit) {
                    // -webkit- syntax names the starting side.
                    if (h) |x| h = if (x == .left) .right else .left;
                    if (vv) |x| vv = if (x == .top) .bottom else .top;
                }
                g.has_direction = true;
                if (h != null and vv != null) {
                    g.to_corner = .{ h.?, vv.? };
                } else {
                    g.to_side = true;
                    g.angle = if (vv) |x| (if (x == .top) 0 else 180) else if (h.? == .right) 90 else 270;
                }
                had = true;
                continue;
            }
        }
        break;
    }
    if (had and !s.eatComma()) return null;
    g.stops = try parseStops(ctx, s, false) orelse return null;
    return g;
}

fn parseRadialGradient(ctx: Ctx, s: *Stream) PE!?v.GradientT(v.specified) {
    var g: v.GradientT(v.specified) = .{ .kind = .radial, .stops = &.{} };
    var had = false;
    var shape: ?v.RadialShape = null;
    var extent: ?v.RadialExtent = null;
    var sizes: [2]?Numeric = .{ null, null };
    while (true) {
        if (shape == null) if (keyword(v.RadialShape, s)) |sh| {
            shape = sh;
            had = true;
            continue;
        };
        if (extent == null and sizes[0] == null) {
            if (keyword(v.RadialExtent, s)) |e| {
                extent = e;
                had = true;
                continue;
            }
            if (s.eatIdent("contain")) {
                extent = .closest_side;
                had = true;
                continue;
            }
            if (s.eatIdent("cover")) {
                extent = .farthest_corner;
                had = true;
                continue;
            }
            if (lpNonNeg(ctx, s)) |l| {
                sizes[0] = l;
                sizes[1] = lpNonNeg(ctx, s);
                had = true;
                continue;
            }
        }
        break;
    }
    if (shape) |sh| g.radial_shape = sh else if (sizes[0] != null and sizes[1] == null) g.radial_shape = .circle;
    g.shape_explicit = shape != null;
    if (extent) |e| g.radial_extent = e;
    if (sizes[0]) |r0| {
        if (g.radial_shape == .circle) {
            if (sizes[1] != null) return null;
            if (r0 == .dim and r0.dim.unit == .percent) return null;
            g.radial_size = .{ r0, r0 };
        } else {
            g.radial_size = .{ r0, sizes[1] orelse return null };
        }
    }
    if (s.eatIdent("at")) {
        g.position = parsePosition(ctx, s) orelse return null;
        had = true;
    }
    if (s.peek() != null and s.peek().?.isIdent("in")) {
        if (!parseInterpolation(s, &g)) return null;
        had = true;
    }
    if (had and !s.eatComma()) return null;
    g.stops = try parseStops(ctx, s, false) orelse return null;
    return g;
}

fn parseConicGradient(ctx: Ctx, s: *Stream) PE!?v.GradientT(v.specified) {
    var g: v.GradientT(v.specified) = .{ .kind = .conic, .stops = &.{} };
    var had = false;
    if (s.eatIdent("from")) {
        g.conic_from = @floatCast(s.angle(ctx.arena, true) orelse return null);
        had = true;
    }
    if (s.eatIdent("at")) {
        g.position = parsePosition(ctx, s) orelse return null;
        had = true;
    }
    if (s.peek() != null and s.peek().?.isIdent("in")) {
        if (!parseInterpolation(s, &g)) return null;
        had = true;
    }
    if (had and !s.eatComma()) return null;
    g.stops = try parseStops(ctx, s, true) orelse return null;
    return g;
}

fn parseStopPos(ctx: Ctx, s: *Stream, conic: bool) ?Numeric {
    if (conic) {
        if (s.numericOf(ctx.arena, &.{ .angle, .percent }, false)) |n| return n;
        if (s.peek()) |p| if (p == .token and p.token == .number and p.token.number.value == 0) {
            s.i += 1;
            return .{ .dim = .{ .value = 0, .unit = .deg } };
        };
        return null;
    }
    return s.lengthPercent(ctx.arena);
}

fn parseStops(ctx: Ctx, s: *Stream, conic: bool) PE!?[]const v.ColorStopT(v.specified) {
    var list: std.ArrayList(v.ColorStopT(v.specified)) = .empty;
    errdefer list.deinit(ctx.arena);
    var last_was_hint = true;
    while (true) {
        var stop: v.ColorStopT(v.specified) = .{ .color = null };
        if (parseColor(ctx, s)) |c| {
            stop.color = c;
            stop.pos = parseStopPos(ctx, s, conic);
            if (stop.pos != null) stop.pos2 = parseStopPos(ctx, s, conic);
            last_was_hint = false;
        } else if (parseStopPos(ctx, s, conic)) |p| {
            // Hint, or `position color`.
            if (parseColor(ctx, s)) |c| {
                stop.color = c;
                stop.pos = p;
                last_was_hint = false;
            } else {
                if (last_was_hint) return null;
                stop.pos = p;
                last_was_hint = true;
            }
        } else return null;
        try list.append(ctx.arena, stop);
        if (!s.eatComma()) break;
    }
    if (last_was_hint) return null;
    var colors: usize = 0;
    for (list.items) |st| if (st.color != null) {
        colors += 1;
    };
    if (colors < 1) return null;
    return list.items;
}

pub fn parseImageList(ctx: Ctx, s: *Stream) PE!?[]const v.SpecImage {
    var list: std.ArrayList(v.SpecImage) = .empty;
    errdefer list.deinit(ctx.arena);
    while (true) {
        if (s.eatIdent("none")) try list.append(ctx.arena, .none) else {
            const img = try parseImage(ctx, s) orelse return null;
            try list.append(ctx.arena, img);
        }
        if (!s.eatComma()) break;
    }
    return list.items;
}

// --- Positions

pub fn parsePosComponent(ctx: Ctx, s: *Stream, horizontal: bool) ?v.PosComponentT(v.specified) {
    if (s.eatIdent("center")) return .{ .edge = .left, .offset = .{ .dim = .{ .value = 50, .unit = .percent } } };
    const start_kw: []const u8 = if (horizontal) "left" else "top";
    const end_kw: []const u8 = if (horizontal) "right" else "bottom";
    const start_edge: v.PosEdge = if (horizontal) .left else .top;
    const end_edge: v.PosEdge = if (horizontal) .right else .bottom;
    for ([_][]const u8{ start_kw, end_kw }, [_]v.PosEdge{ start_edge, end_edge }) |kw, edge| {
        if (s.eatIdent(kw)) {
            if (s.lengthPercent(ctx.arena)) |off| return .{ .edge = edge, .offset = off, .explicit_edge = true };
            return .{ .edge = start_edge, .offset = .{ .dim = .{ .value = if (edge == start_edge) 0 else 100, .unit = .percent } } };
        }
    }
    if (s.lengthPercent(ctx.arena)) |off| return .{ .edge = start_edge, .offset = off };
    return null;
}

const PosTok = union(enum) { kw: v.PosEdge, lp: Numeric };

/// <position> (background-position syntax with 1 to 4 values).
pub fn parsePosition(ctx: Ctx, s: *Stream) ?v.PositionT(v.specified) {
    var toks: [4]PosTok = @splat(.{ .kw = .center });
    var n: usize = 0;
    const m = s.mark();
    while (n < 4) {
        if (keyword(v.PosEdge, s)) |k| {
            toks[n] = .{ .kw = k };
        } else if (s.lengthPercent(ctx.arena)) |l| {
            toks[n] = .{ .lp = l };
        } else break;
        n += 1;
    }
    if (n == 0) return null;
    // Try the longest valid prefix.
    var k = n;
    while (k > 0) : (k -= 1) {
        if (positionFrom(toks[0..k])) |p| {
            // Rewind the unused tokens.
            s.reset(m);
            for (0..k) |_| _ = s.next();
            return p;
        }
    }
    s.reset(m);
    return null;
}

pub fn pctNum(p: f64) Numeric {
    return .{ .dim = .{ .value = p, .unit = .percent } };
}

fn kwComponent(k: v.PosEdge) v.PosComponentT(v.specified) {
    return switch (k) {
        .left => .{ .edge = .left, .offset = pctNum(0) },
        .right => .{ .edge = .left, .offset = pctNum(100) },
        .top => .{ .edge = .top, .offset = pctNum(0) },
        .bottom => .{ .edge = .top, .offset = pctNum(100) },
        .center => .{ .edge = .left, .offset = pctNum(50) },
    };
}

fn isH(k: v.PosEdge) bool {
    return k == .left or k == .right;
}
fn isV(k: v.PosEdge) bool {
    return k == .top or k == .bottom;
}

fn positionFrom(t: []const PosTok) ?v.PositionT(v.specified) {
    const center_y: v.PosComponentT(v.specified) = .{ .edge = .top, .offset = pctNum(50) };
    switch (t.len) {
        1 => switch (t[0]) {
            .lp => |l| return .{ .x = .{ .edge = .left, .offset = l }, .y = center_y },
            .kw => |k| {
                if (isV(k)) return .{ .x = kwComponent(.center), .y = kwComponent(k) };
                var y = center_y;
                y.edge = .top;
                return .{ .x = kwComponent(k), .y = y };
            },
        },
        2 => {
            const a = t[0];
            const b = t[1];
            // Keyword pair in either order.
            if (a == .kw and b == .kw) {
                const ka = a.kw;
                const kb = b.kw;
                if ((isH(ka) or ka == .center) and (isV(kb) or kb == .center)) return .{ .x = kwComponent(ka), .y = vertical(kb) };
                if ((isV(ka) or ka == .center) and (isH(kb) or kb == .center)) return .{ .x = kwComponent(kb), .y = vertical(ka) };
                return null;
            }
            const x: v.PosComponentT(v.specified) = switch (a) {
                .lp => |l| .{ .edge = .left, .offset = l },
                .kw => |k| if (isV(k)) return null else kwComponent(k),
            };
            const y: v.PosComponentT(v.specified) = switch (b) {
                .lp => |l| .{ .edge = .top, .offset = l },
                .kw => |k| if (isH(k)) return null else vertical(k),
            };
            return .{ .x = x, .y = y };
        },
        3, 4 => {
            // Keyword [offset] keyword [offset]; with 3 values one offset is missing.
            var comps: [2]struct { kw: v.PosEdge, off: ?Numeric } = @splat(.{ .kw = .center, .off = null });
            var ci: usize = 0;
            var i: usize = 0;
            while (i < t.len) {
                if (t[i] != .kw or ci >= 2) return null;
                comps[ci] = .{ .kw = t[i].kw, .off = null };
                i += 1;
                if (i < t.len and t[i] == .lp) {
                    comps[ci].off = t[i].lp;
                    i += 1;
                }
                ci += 1;
            }
            if (ci != 2) return null;
            var hx: ?usize = null;
            var vy: ?usize = null;
            for (comps, 0..) |c, k| {
                if (isH(c.kw)) {
                    if (hx != null) return null;
                    hx = k;
                } else if (isV(c.kw)) {
                    if (vy != null) return null;
                    vy = k;
                } else if (c.off != null) return null; // center can't take an offset
            }
            if (hx == null) hx = if (vy.? == 0) 1 else 0;
            if (vy == null) vy = if (hx.? == 0) 1 else 0;
            if (hx.? == vy.?) return null;
            const ch = comps[hx.?];
            const cv = comps[vy.?];
            const x: v.PosComponentT(v.specified) = if (ch.off) |o| .{ .edge = ch.kw, .offset = o, .explicit_edge = true } else kwComponent(ch.kw);
            const y: v.PosComponentT(v.specified) = if (cv.off) |o| .{ .edge = cv.kw, .offset = o, .explicit_edge = true } else vertical(cv.kw);
            return .{ .x = x, .y = y };
        },
        else => return null,
    }
}

fn vertical(k: v.PosEdge) v.PosComponentT(v.specified) {
    return switch (k) {
        .center => .{ .edge = .top, .offset = pctNum(50) },
        .left, .right, .top, .bottom => kwComponent(k),
    };
}

pub fn parseBgSize(ctx: Ctx, s: *Stream) ?v.BgSizeT(v.specified) {
    if (s.eatIdent("cover")) return .cover;
    if (s.eatIdent("contain")) return .contain;
    const w = autoOrLP(ctx, s) orelse return null;
    const h = autoOrLP(ctx, s) orelse v.AutoOrLP(v.specified).auto;
    return .{ .explicit = .{ w, h } };
}

fn autoOrLP(ctx: Ctx, s: *Stream) ?v.AutoOrLP(v.specified) {
    if (s.eatIdent("auto")) return .auto;
    if (lpNonNeg(ctx, s)) |l| return .{ .lp = l };
    return null;
}

pub fn parseRepeat(s: *Stream) ?[2]v.RepeatStyle {
    if (s.eatIdent("repeat-x")) return .{ .repeat, .no_repeat };
    if (s.eatIdent("repeat-y")) return .{ .no_repeat, .repeat };
    const a = keyword(v.RepeatStyle, s) orelse return null;
    const b = keyword(v.RepeatStyle, s) orelse a;
    return .{ a, b };
}

// --- Shadows

pub fn parseShadowList(ctx: Ctx, s: *Stream, box: bool) PE!?[]const v.ShadowT(v.specified) {
    var list: std.ArrayList(v.ShadowT(v.specified)) = .empty;
    errdefer list.deinit(ctx.arena);
    while (true) {
        try list.append(ctx.arena, parseShadow(ctx, s, box) orelse return null);
        if (!s.eatComma()) break;
    }
    return list.items;
}

pub fn parseShadow(ctx: Ctx, s: *Stream, box: bool) ?v.ShadowT(v.specified) {
    var sh: v.ShadowT(v.specified) = .{ .x = Numeric.px(0), .y = Numeric.px(0), .blur = Numeric.px(0), .spread = Numeric.px(0), .color = .current };
    var have_len = false;
    var have_color = false;
    while (true) {
        const p = s.peek() orelse break;
        if (p.isDelim(',') or (p == .token and p.token == .comma)) break;
        if (box and !sh.inset and s.eatIdent("inset")) {
            sh.inset = true;
            continue;
        }
        if (!have_color) if (parseColor(ctx, s)) |c| {
            sh.color = c;
            have_color = true;
            continue;
        };
        if (!have_len) {
            sh.x = s.length(ctx.arena) orelse return null;
            sh.y = s.length(ctx.arena) orelse return null;
            if (lengthNonNeg(ctx, s)) |b| {
                sh.blur = b;
                if (box) if (s.length(ctx.arena)) |sp| {
                    sh.spread = sp;
                };
            }
            have_len = true;
            continue;
        }
        return null;
    }
    if (!have_len) return null;
    return sh;
}

// --- Misc

pub fn parseCursor(ctx: Ctx, s: *Stream) PE!?v.Cursor {
    const Img = @typeInfo(@FieldType(v.Cursor, "images")).pointer.child;
    var images: std.ArrayList(Img) = .empty;
    errdefer images.deinit(ctx.arena);
    while (s.url()) |u| {
        var img: Img = .{ .url = resolveUrl(ctx, u), .hotspot = null };
        if (s.number(ctx.arena)) |x| {
            const y = s.number(ctx.arena) orelse return null;
            img.hotspot = .{ @floatCast(x), @floatCast(y) };
        }
        if (!s.eatComma()) return null;
        try images.append(ctx.arena, img);
    }
    const k = keyword(v.CursorKeyword, s) orelse {
        if (s.eatIdent("hand")) return .{ .images = images.items, .keyword = .pointer };
        return null;
    };
    return .{ .images = images.items, .keyword = k };
}

pub fn parseContain(s: *Stream) ?v.Contain {
    var c: v.Contain = .{};
    if (s.eatIdent("none")) return c;
    if (s.eatIdent("strict")) return .{ .size = true, .layout = true, .style = true, .paint = true };
    if (s.eatIdent("content")) return .{ .layout = true, .style = true, .paint = true };
    var any = false;
    while (s.ident()) |n| {
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(n, "size") and !c.size and !c.inline_size) c.size = true else if (eq(n, "inline-size") and !c.size and !c.inline_size) c.inline_size = true else if (eq(n, "layout") and !c.layout) c.layout = true else if (eq(n, "style") and !c.style) c.style = true else if (eq(n, "paint") and !c.paint) c.paint = true else return null;
        any = true;
    }
    return if (any) c else null;
}

pub fn parseImageSlice(ctx: Ctx, s: *Stream) ?v.BorderImageSlice {
    var r: v.BorderImageSlice = .{};
    var vals: [4]f32 = @splat(0);
    var pcts: [4]bool = @splat(false);
    var n: usize = 0;
    while (!s.atEnd()) {
        if (!r.fill and s.eatIdent("fill")) {
            r.fill = true;
            continue;
        }
        if (n >= 4) return null;
        const x = s.numberOrPercent(ctx.arena) orelse break;
        if (!nonNeg(x)) return null;
        switch (x) {
            .dim => |d| {
                vals[n] = @floatCast(d.value);
                pcts[n] = d.unit == .percent;
            },
            .calc => {
                vals[n] = @floatCast(numeric.evalConstant(x) orelse return null);
                pcts[n] = false;
            },
        }
        n += 1;
    }
    if (n == 0) return null;
    r.v = expand4(f32, vals[0..n]);
    r.pct = expand4(bool, pcts[0..n]);
    return r;
}

pub fn parseImageWidth(ctx: Ctx, s: *Stream) ?[4]v.NumOrLP(v.specified) {
    var vals: [4]v.NumOrLP(v.specified) = @splat(.auto);
    var n: usize = 0;
    while (n < 4) {
        if (s.eatIdent("auto")) {
            vals[n] = .auto;
        } else if (numberNonNeg(ctx, s)) |num| {
            vals[n] = .{ .number = @floatCast(numeric.evalConstant(num) orelse return null) };
        } else if (lpNonNeg(ctx, s)) |l| {
            vals[n] = .{ .lp = l };
        } else break;
        n += 1;
    }
    if (n == 0) return null;
    return expand4(v.NumOrLP(v.specified), vals[0..n]);
}

pub fn parseImageOutset(ctx: Ctx, s: *Stream) ?[4]v.OutsetT(v.specified) {
    var vals: [4]v.OutsetT(v.specified) = @splat(.{ .number = 0 });
    var n: usize = 0;
    while (n < 4) {
        if (numberNonNeg(ctx, s)) |num| {
            vals[n] = .{ .number = @floatCast(numeric.evalConstant(num) orelse return null) };
        } else if (lengthNonNeg(ctx, s)) |l| {
            vals[n] = .{ .length = l };
        } else break;
        n += 1;
    }
    if (n == 0) return null;
    return expand4(v.OutsetT(v.specified), vals[0..n]);
}
