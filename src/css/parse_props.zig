//! Parsing of declaration values into specified values, for every supported
//! longhand and shorthand.

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("values.zig");
const numeric = @import("numeric.zig");
const Numeric = numeric.Numeric;
const Stream = numeric.Stream;
const parser = @import("parser.zig");
const CV = parser.ComponentValue;
const color = @import("color.zig");
const props = @import("properties.zig");
const Id = props.Id;
const Specified = props.Specified;
const Declaration = props.Declaration;
const url_mod = @import("url.zig");

const pp_long = @import("parse_longhands.zig");
const pp_sh = @import("parse_shorthands.zig");
const parseLonghand = pp_long.parseLonghand;
pub const parseShorthand = pp_sh.parseShorthand;

pub const Ctx = struct {
    arena: Allocator,
    /// Allows UA-only syntax.
    ua: bool = false,
    /// URL the stylesheet was loaded from (for relative url()s).
    base_url: []const u8 = "",
};

const Output = struct {
    decls: *std.ArrayList(Declaration),
    customs: *std.ArrayList(props.CustomDeclaration),
};

const PE = Allocator.Error;

/// Parses one declaration and appends the resulting longhand declarations.
/// Invalid declarations are dropped.
pub fn parseDeclaration(ctx: Ctx, decl: parser.Declaration, out: Output) PE!void {
    const a = ctx.arena;
    if (std.mem.startsWith(u8, decl.name, "--")) {
        try out.customs.append(a, .{ .name = decl.name, .important = decl.important, .tokens = decl.value, .wide = cssWide(decl.value) });
        return;
    }
    var buf: [64]u8 = undefined;
    if (decl.name.len > buf.len) return;
    const name = std.ascii.lowerString(&buf, decl.name);
    if (cssWide(decl.value)) |w| {
        if (props.fromName(name) orelse props.logicalAlias(name)) |id| {
            try out.decls.append(a, .{ .id = id, .important = decl.important, .value = .{ .wide = w } });
        } else if (props.shorthandFromName(name)) |sh| {
            for (props.longhands(sh)) |id| try out.decls.append(a, .{ .id = id, .important = decl.important, .value = .{ .wide = w } });
        }
        return;
    }
    if (decl.value.len == 0) return;
    const id_opt = props.fromName(name) orelse props.logicalAlias(name);
    const sh_opt: ?props.Shorthand = if (id_opt == null) props.shorthandFromName(name) else null;
    if (id_opt == null and sh_opt == null) return;
    if (containsSubstitution(decl.value)) {
        const u = try a.create(props.Unparsed);
        u.* = .{ .shorthand = sh_opt, .tokens = decl.value, .base_url = ctx.base_url };
        if (id_opt) |id| {
            try out.decls.append(a, .{ .id = id, .important = decl.important, .value = .{ .unparsed = u } });
        } else for (props.longhands(sh_opt.?)) |id| {
            try out.decls.append(a, .{ .id = id, .important = decl.important, .value = .{ .unparsed = u } });
        }
        return;
    }
    if (id_opt) |id| {
        if (try parseLonghandFull(ctx, id, decl.value)) |sv| {
            try out.decls.append(a, .{ .id = id, .important = decl.important, .value = .{ .specified = sv } });
        }
    } else {
        const start = out.decls.items.len;
        if (!try parseShorthand(ctx, sh_opt.?, decl.value, out.decls)) {
            out.decls.shrinkRetainingCapacity(start);
            return;
        }
        for (out.decls.items[start..]) |*d| d.important = decl.important;
    }
}

pub fn cssWide(items: []const CV) ?props.CssWide {
    const t = parser.trimWs(items);
    if (t.len != 1 or !(t[0] == .token and t[0].token == .ident)) return null;
    const s = t[0].token.ident;
    if (std.ascii.eqlIgnoreCase(s, "initial")) return .initial;
    if (std.ascii.eqlIgnoreCase(s, "inherit")) return .inherit;
    if (std.ascii.eqlIgnoreCase(s, "unset")) return .unset;
    if (std.ascii.eqlIgnoreCase(s, "revert")) return .revert;
    if (std.ascii.eqlIgnoreCase(s, "revert-layer")) return .revert_layer;
    return null;
}

pub fn containsSubstitution(items: []const CV) bool {
    for (items) |cv| switch (cv) {
        .function => |f| {
            if (std.ascii.eqlIgnoreCase(f.name, "var") or std.ascii.eqlIgnoreCase(f.name, "env")) return true;
            if (containsSubstitution(f.args)) return true;
        },
        .block => |b| if (containsSubstitution(b.items)) return true,
        else => {},
    };
    return false;
}

/// Parses a complete longhand value (all input must be consumed).
pub fn parseLonghandFull(ctx: Ctx, id: Id, items: []const CV) PE!?Specified {
    var s = Stream{ .items = items, .ua = ctx.ua };
    const r = try parseLonghand(ctx, id, &s) orelse return null;
    if (!s.atEnd()) return null;
    return r;
}

pub fn spec(comptime id: Id, x: props.Spec(id)) Specified {
    if (comptime props.boxedSpec(id)) @compileError("specA() for " ++ @tagName(id));
    return @unionInit(Specified, @tagName(id), x);
}

/// spec() for any property (boxed values go in `a`).
pub fn specA(a: Allocator, comptime id: Id, x: props.Spec(id)) PE!Specified {
    if (comptime !props.boxedSpec(id)) return spec(id, x);
    const p = try a.create(props.Spec(id));
    p.* = x;
    return @unionInit(Specified, @tagName(id), p);
}

pub fn kwOf(comptime id: Id, s: *Stream) ?Specified {
    const T = props.Spec(id);
    const k = keyword(T, s) orelse return null;
    return spec(id, k);
}

/// Keyword parse that also allows `-webkit-*` names and (UA only) internal ones.
pub fn keyword(comptime E: type, s: *Stream) ?E {
    const p = s.peek() orelse return null;
    if (!(p == .token and p.token == .ident)) return null;
    const n = p.token.ident;
    var buf: [48]u8 = undefined;
    if (n.len > buf.len) return null;
    for (n, 0..) |c, k| buf[k] = if (c == '-') '_' else std.ascii.toLower(c);
    const l = buf[0..n.len];
    inline for (@typeInfo(E).@"enum".fields) |f| {
        if (std.mem.eql(u8, f.name, l)) {
            const internal = std.mem.startsWith(u8, f.name, "_internal_");
            if (!internal or s.ua) {
                s.i += 1;
                return @enumFromInt(f.value);
            }
        }
    }
    return null;
}

pub fn nonNeg(n: Numeric) bool {
    return switch (n) {
        .dim => |d| d.value >= 0,
        .calc => true,
    };
}

pub const SizeOpts = struct {
    auto: bool = true,
    none: bool = false,
    keywords: bool = true,
    negative: bool = false,
    content: bool = false,
};

pub fn parseSize(ctx: Ctx, s: *Stream, o: SizeOpts) ?v.Size {
    if (o.auto and s.eatIdent("auto")) return .auto;
    if (o.none and s.eatIdent("none")) return .none;
    if (o.content and s.eatIdent("content")) return .content;
    if (o.keywords) {
        if (s.eatIdent("min-content") or s.eatIdent("-webkit-min-content")) return .min_content;
        if (s.eatIdent("max-content") or s.eatIdent("-webkit-max-content")) return .max_content;
        if (s.eatIdent("fit-content") or s.eatIdent("-webkit-fit-content")) return .fit_content;
        if (s.eatIdent("stretch") or s.eatIdent("-webkit-fill-available")) return .stretch;
        if (s.ua and s.eatIdent("-internal-calc-size-fit-content")) return .calc_size_fit_content;
    }
    const m = s.mark();
    const n = s.lengthPercent(ctx.arena) orelse return null;
    if (!o.negative and !nonNeg(n)) {
        s.reset(m);
        return null;
    }
    return .{ .lp = n };
}

pub fn lengthNonNeg(ctx: Ctx, s: *Stream) ?Numeric {
    const m = s.mark();
    const n = s.length(ctx.arena) orelse return null;
    if (!nonNeg(n)) {
        s.reset(m);
        return null;
    }
    return n;
}

pub fn lpNonNeg(ctx: Ctx, s: *Stream) ?Numeric {
    const m = s.mark();
    const n = s.lengthPercent(ctx.arena) orelse return null;
    if (!nonNeg(n)) {
        s.reset(m);
        return null;
    }
    return n;
}

pub fn numberNonNeg(ctx: Ctx, s: *Stream) ?Numeric {
    const m = s.mark();
    const n = s.numericOf(ctx.arena, &.{.number}, false) orelse return null;
    if (!nonNeg(n)) {
        s.reset(m);
        return null;
    }
    return n;
}

pub fn borderWidth(ctx: Ctx, s: *Stream) ?Numeric {
    if (s.eatIdent("thin")) return Numeric.px(1);
    if (s.eatIdent("medium")) return Numeric.px(3);
    if (s.eatIdent("thick")) return Numeric.px(5);
    return lengthNonNeg(ctx, s);
}

pub fn parseColor(ctx: Ctx, s: *Stream) ?color.Spec {
    return color.parse(ctx.arena, s);
}

pub fn resolveUrl(ctx: Ctx, u: []const u8) []const u8 {
    return url_mod.resolve(ctx.arena, ctx.base_url, u) catch u;
}

pub fn lower(a: Allocator, s: []const u8) ![]const u8 {
    const out = try a.alloc(u8, s.len);
    return std.ascii.lowerString(out, s);
}

pub fn isReservedIdent(n: []const u8) bool {
    const words = [_][]const u8{ "initial", "inherit", "unset", "revert", "revert-layer", "default" };
    for (words) |w| if (std.ascii.eqlIgnoreCase(n, w)) return true;
    return false;
}

pub fn listOfKeywords(comptime id: Id, comptime E: type, a: Allocator, s: *Stream) PE!?Specified {
    var list: std.ArrayList(E) = .empty;
    errdefer list.deinit(a);
    while (true) {
        try list.append(a, keyword(E, s) orelse return null);
        if (!s.eatComma()) break;
    }
    return spec(id, list.items);
}

pub fn percentToNumber(n: Numeric) Numeric {
    if (n == .dim and n.dim.unit == .percent) return .{ .dim = .{ .value = n.dim.value / 100, .unit = .number } };
    return n;
}

pub fn boxAllowed(id: Id, b: v.BoxEdge) bool {
    return switch (b) {
        .border_box, .padding_box, .content_box => true,
        .text => id == .background_clip or id == .mask_clip,
        .border_area => id == .background_clip,
        .fill_box, .stroke_box, .view_box => id == .mask_clip or id == .mask_origin,
        .no_clip => id == .mask_clip,
        .margin_box => false,
    };
}

pub fn parseRatio(ctx: Ctx, s: *Stream) ?[2]f32 {
    const n1 = numberNonNeg(ctx, s) orelse return null;
    const a = numeric.evalConstant(n1) orelse return null;
    var b: f64 = 1;
    if (s.eatDelim('/')) {
        const n2 = numberNonNeg(ctx, s) orelse return null;
        b = numeric.evalConstant(n2) orelse return null;
    }
    return .{ @floatCast(a), @floatCast(b) };
}
