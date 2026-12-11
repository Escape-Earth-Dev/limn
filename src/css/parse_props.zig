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

const S = v.specified;

pub const Ctx = struct {
    arena: Allocator,
    /// Allows UA-only syntax.
    ua: bool = false,
    /// URL the stylesheet was loaded from (for relative url()s).
    base_url: []const u8 = "",
};

pub const Output = struct {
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

fn spec(comptime id: Id, x: props.Spec(id)) Specified {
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

fn kwOf(comptime id: Id, s: *Stream) ?Specified {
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

fn nonNeg(n: Numeric) bool {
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

fn lengthNonNeg(ctx: Ctx, s: *Stream) ?Numeric {
    const m = s.mark();
    const n = s.length(ctx.arena) orelse return null;
    if (!nonNeg(n)) {
        s.reset(m);
        return null;
    }
    return n;
}

fn lpNonNeg(ctx: Ctx, s: *Stream) ?Numeric {
    const m = s.mark();
    const n = s.lengthPercent(ctx.arena) orelse return null;
    if (!nonNeg(n)) {
        s.reset(m);
        return null;
    }
    return n;
}

fn numberNonNeg(ctx: Ctx, s: *Stream) ?Numeric {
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

fn resolveUrl(ctx: Ctx, u: []const u8) []const u8 {
    return url_mod.resolve(ctx.arena, ctx.base_url, u) catch u;
}

// ----------------------------------------------------------------------
// Longhands

pub fn parseLonghand(ctx: Ctx, id: Id, s: *Stream) PE!?Specified {
    const a = ctx.arena;
    switch (id) {
        .display => return if (parseDisplay(s)) |d| spec(.display, d) else null,
        .position => return kwOf(.position, s),
        .float => return kwOf(.float, s),
        .clear => return kwOf(.clear, s),
        .box_sizing => return kwOf(.box_sizing, s),
        .visibility => return kwOf(.visibility, s),
        inline .overflow_x, .overflow_y => |pid| {
            if (s.eatIdent("overlay")) return spec(pid, .auto);
            return kwOf(pid, s);
        },
        .overflow_clip_margin => {
            var box: ?v.VisualBox = null;
            var len: ?Numeric = null;
            while (!s.atEnd()) {
                if (box == null) if (keyword(v.VisualBox, s)) |b| {
                    box = b;
                    continue;
                };
                if (len == null) if (lengthNonNeg(ctx, s)) |l| {
                    len = l;
                    continue;
                };
                return null;
            }
            if (box == null and len == null) return null;
            return spec(.overflow_clip_margin, .{ .box = box, .len = len orelse Numeric.px(0) });
        },
        inline .top, .right, .bottom, .left => |pid| return if (parseSize(ctx, s, .{ .keywords = false, .negative = true })) |x| spec(pid, x) else null,
        .z_index => {
            if (s.eatIdent("auto")) return spec(.z_index, null);
            const n = s.integer(a) orelse return null;
            return spec(.z_index, @intCast(std.math.clamp(n, std.math.minInt(i32), std.math.maxInt(i32))));
        },
        inline .width, .height, .min_width, .min_height => |pid| return if (parseSize(ctx, s, .{})) |x| spec(pid, x) else null,
        inline .max_width, .max_height => |pid| return if (parseSize(ctx, s, .{ .auto = false, .none = true })) |x| spec(pid, x) else null,
        .aspect_ratio => {
            var r: v.AspectRatio = .{ .auto = false };
            var any = false;
            while (!s.atEnd()) {
                if (s.eatIdent("auto")) {
                    if (r.auto) return null;
                    r.auto = true;
                    any = true;
                    continue;
                }
                if (r.ratio != null) return null;
                r.ratio = parseRatio(ctx, s) orelse return null;
                any = true;
            }
            if (!any) return null;
            return spec(.aspect_ratio, r);
        },
        inline .margin_top, .margin_right, .margin_bottom, .margin_left => |pid| return if (parseSize(ctx, s, .{ .keywords = false, .negative = true })) |x| spec(pid, x) else null,
        inline .padding_top, .padding_right, .padding_bottom, .padding_left => |pid| return if (parseSize(ctx, s, .{ .auto = false, .keywords = false })) |x| spec(pid, x) else null,
        inline .border_top_width, .border_right_width, .border_bottom_width, .border_left_width, .outline_width, .column_rule_width => |pid| return if (borderWidth(ctx, s)) |x| spec(pid, x) else null,
        inline .border_top_style, .border_right_style, .border_bottom_style, .border_left_style, .column_rule_style => |pid| return kwOf(pid, s),
        .outline_style => return kwOf(.outline_style, s),
        inline .border_top_color, .border_right_color, .border_bottom_color, .border_left_color, .outline_color, .column_rule_color, .background_color, .text_decoration_color => |pid| return if (parseColor(ctx, s)) |c| spec(pid, c) else null,
        .color => return if (parseColor(ctx, s)) |c| spec(.color, c) else null,
        inline .accent_color, .caret_color => |pid| {
            if (s.eatIdent("auto")) return spec(pid, null);
            return if (parseColor(ctx, s)) |c| spec(pid, c) else null;
        },
        .outline_offset => return if (s.length(a)) |x| spec(.outline_offset, x) else null,
        inline .border_top_left_radius, .border_top_right_radius, .border_bottom_right_radius, .border_bottom_left_radius => |pid| {
            const h = lpNonNeg(ctx, s) orelse return null;
            const vv = lpNonNeg(ctx, s) orelse h;
            return spec(pid, .{ h, vv });
        },
        inline .border_image_source, .list_style_image => |pid| {
            if (s.eatIdent("none")) return spec(pid, .none);
            return if (try parseImage(ctx, s)) |img| spec(pid, img) else null;
        },
        .border_image_slice => return if (parseImageSlice(ctx, s)) |x| spec(.border_image_slice, x) else null,
        .border_image_width => return if (parseImageWidth(ctx, s)) |x| try specA(ctx.arena, .border_image_width, x) else null,
        .border_image_outset => return if (parseImageOutset(ctx, s)) |x| try specA(ctx.arena, .border_image_outset, x) else null,
        .border_image_repeat => {
            const r1 = keyword(v.ImageRepeat, s) orelse return null;
            const r2 = keyword(v.ImageRepeat, s) orelse r1;
            return spec(.border_image_repeat, .{ r1, r2 });
        },
        inline .box_shadow, .text_shadow => |pid| {
            if (s.eatIdent("none")) return spec(pid, &.{});
            return if (try parseShadowList(ctx, s, pid == .box_shadow)) |l| spec(pid, l) else null;
        },
        inline .background_image, .mask_image => |pid| return if (try parseImageList(ctx, s)) |l| spec(pid, l) else null,
        inline .background_position_x, .background_position_y => |pid| {
            const horizontal = pid == .background_position_x;
            var list: std.ArrayList(v.PosComponentT(S)) = .empty;
            while (true) {
                try list.append(a, parsePosComponent(ctx, s, horizontal) orelse return null);
                if (!s.eatComma()) break;
            }
            return spec(pid, list.items);
        },
        inline .background_size, .mask_size => |pid| {
            var list: std.ArrayList(v.BgSizeT(S)) = .empty;
            while (true) {
                try list.append(a, parseBgSize(ctx, s) orelse return null);
                if (!s.eatComma()) break;
            }
            return spec(pid, list.items);
        },
        inline .background_repeat, .mask_repeat => |pid| {
            var list: std.ArrayList([2]v.RepeatStyle) = .empty;
            while (true) {
                try list.append(a, parseRepeat(s) orelse return null);
                if (!s.eatComma()) break;
            }
            return spec(pid, list.items);
        },
        inline .background_origin, .background_clip, .mask_clip, .mask_origin => |pid| {
            var list: std.ArrayList(v.BoxEdge) = .empty;
            while (true) {
                const b = keyword(v.BoxEdge, s) orelse return null;
                if (!boxAllowed(pid, b)) return null;
                try list.append(a, b);
                if (!s.eatComma()) break;
            }
            return spec(pid, list.items);
        },
        .background_attachment => return listOfKeywords(.background_attachment, v.Attachment, a, s),
        .background_blend_mode => return listOfKeywords(.background_blend_mode, v.BlendMode, a, s),
        .mask_mode => return listOfKeywords(.mask_mode, v.MaskMode, a, s),
        .mask_composite => return listOfKeywords(.mask_composite, v.CompositeOp, a, s),
        .mask_position => {
            var list: std.ArrayList(v.PositionT(S)) = .empty;
            while (true) {
                try list.append(a, parsePosition(ctx, s) orelse return null);
                if (!s.eatComma()) break;
            }
            return spec(.mask_position, list.items);
        },
        .opacity => {
            const n = s.numberOrPercent(a) orelse return null;
            return spec(.opacity, percentToNumber(n));
        },
        .color_scheme => {
            var cs: v.ColorScheme = .{};
            if (s.eatIdent("normal")) return spec(.color_scheme, cs);
            var any = false;
            while (s.ident()) |id_| {
                if (std.ascii.eqlIgnoreCase(id_, "light")) {
                    cs.light = true;
                } else if (std.ascii.eqlIgnoreCase(id_, "dark")) {
                    if (!cs.light) cs.dark_first = true;
                    cs.dark = true;
                } else if (std.ascii.eqlIgnoreCase(id_, "only")) {
                    cs.only = true;
                } else if (std.ascii.eqlIgnoreCase(id_, "normal")) return null;
                any = true;
            }
            if (!any) return null;
            return spec(.color_scheme, cs);
        },
        .mix_blend_mode => return kwOf(.mix_blend_mode, s),
        .isolation => return kwOf(.isolation, s),
        .font_family => return if (try parseFontFamily(ctx, s)) |f| spec(.font_family, f) else null,
        .font_size => return if (parseFontSize(ctx, s)) |f| spec(.font_size, f) else null,
        .font_weight => return if (parseFontWeight(ctx, s)) |f| spec(.font_weight, f) else null,
        .font_style => return if (parseFontStyle(ctx, s)) |f| spec(.font_style, f) else null,
        .font_stretch => return if (parseFontStretch(ctx, s)) |f| spec(.font_stretch, f) else null,
        .line_height => return if (parseLineHeight(ctx, s)) |f| spec(.line_height, f) else null,
        .font_variant_caps => return kwOf(.font_variant_caps, s),
        .font_variant_numeric => return if (parseVariantNumeric(s)) |f| spec(.font_variant_numeric, f) else null,
        .font_variant_ligatures => return if (parseVariantLigatures(s)) |f| spec(.font_variant_ligatures, f) else null,
        inline .font_feature_settings, .font_variation_settings => |pid| {
            if (s.eatIdent("normal")) return spec(pid, &.{});
            return if (try parseFeatureList(ctx, s, pid == .font_variation_settings)) |l| spec(pid, l) else null;
        },
        .font_kerning => return kwOf(.font_kerning, s),
        .font_optical_sizing => return kwOf(.font_optical_sizing, s),
        inline .font_synthesis_weight, .font_synthesis_style, .font_synthesis_small_caps => |pid| return kwOf(pid, s),
        .font_size_adjust => {
            if (s.eatIdent("none")) return spec(.font_size_adjust, null);
            var fa: v.FontSizeAdjust = .{ .value = 0 };
            if (s.eatIdent("ex-height")) {
                fa.metric = .ex_height;
            } else if (s.eatIdent("cap-height")) {
                fa.metric = .cap_height;
            } else if (s.eatIdent("ch-width")) {
                fa.metric = .ch_width;
            } else if (s.eatIdent("ic-width")) {
                fa.metric = .ic_width;
            } else if (s.eatIdent("ic-height")) fa.metric = .ic_height;
            if (s.eatIdent("from-font")) {
                fa.from_font = true;
                return spec(.font_size_adjust, fa);
            }
            const n = numberNonNeg(ctx, s) orelse return null;
            fa.value = @floatCast(numeric.evalConstant(n) orelse return null);
            return spec(.font_size_adjust, fa);
        },
        .text_align => {
            if (s.eatIdent("-webkit-auto")) return spec(.text_align, .start);
            return kwOf(.text_align, s);
        },
        .text_align_last => return kwOf(.text_align_last, s),
        .text_indent => {
            var r: v.TextIndentT(S) = .{ .len = undefined };
            var have = false;
            while (!s.atEnd()) {
                if (s.eatIdent("hanging")) {
                    if (r.hanging) return null;
                    r.hanging = true;
                    continue;
                }
                if (s.eatIdent("each-line")) {
                    if (r.each_line) return null;
                    r.each_line = true;
                    continue;
                }
                if (have) return null;
                r.len = s.lengthPercent(a) orelse return null;
                have = true;
            }
            if (!have) return null;
            return spec(.text_indent, r);
        },
        .text_transform => {
            // full-width / full-size-kana are not supported by Blink.
            const r = kwOf(.text_transform, s) orelse return null;
            if (r.text_transform == .full_width or r.text_transform == .full_size_kana) return null;
            return r;
        },
        inline .letter_spacing, .word_spacing => |pid| {
            if (s.eatIdent("normal")) return spec(pid, null);
            return if (s.lengthPercent(a)) |l| spec(pid, l) else null;
        },
        .white_space_collapse => {
            // preserve-spaces is not supported by Blink.
            const r = kwOf(.white_space_collapse, s) orelse return null;
            if (r.white_space_collapse == .preserve_spaces) return null;
            return r;
        },
        .text_wrap_mode => return kwOf(.text_wrap_mode, s),
        .text_wrap_style => return kwOf(.text_wrap_style, s),
        .overflow_wrap => return kwOf(.overflow_wrap, s),
        .word_break => return kwOf(.word_break, s),
        .line_break => {
            const r = kwOf(.line_break, s);
            if (!s.ua) if (r) |x| if (x.line_break == .after_white_space) return null;
            return r;
        },
        .tab_size => {
            const m = s.mark();
            if (s.numericOf(a, &.{.number}, false)) |n| {
                if (!nonNeg(n)) {
                    s.reset(m);
                    return null;
                }
                return spec(.tab_size, n);
            }
            return if (lengthNonNeg(ctx, s)) |l| spec(.tab_size, l) else null;
        },
        .hyphens => return kwOf(.hyphens, s),
        .hyphenate_character => {
            if (s.eatIdent("auto")) return spec(.hyphenate_character, null);
            return if (s.string()) |str| spec(.hyphenate_character, str) else null;
        },
        .text_overflow => return kwOf(.text_overflow, s),
        .vertical_align => {
            if (keyword(enum { baseline, sub, super, top, text_top, middle, bottom, text_bottom, _webkit_baseline_middle }, s)) |k| {
                return spec(.vertical_align, switch (k) {
                    .baseline => .baseline,
                    .sub => .sub,
                    .super => .super,
                    .top => .top,
                    .text_top => .text_top,
                    .middle => .middle,
                    .bottom => .bottom,
                    .text_bottom => .text_bottom,
                    ._webkit_baseline_middle => .baseline_middle,
                });
            }
            return if (s.lengthPercent(a)) |l| spec(.vertical_align, .{ .length = l }) else null;
        },
        .text_decoration_line => return if (parseDecorationLine(s)) |x| spec(.text_decoration_line, x) else null,
        .text_decoration_style => return kwOf(.text_decoration_style, s),
        .text_decoration_thickness => {
            if (s.eatIdent("auto")) return spec(.text_decoration_thickness, .auto);
            if (s.eatIdent("from-font")) return spec(.text_decoration_thickness, .from_font);
            return if (s.lengthPercent(a)) |l| spec(.text_decoration_thickness, .{ .lp = l }) else null;
        },
        .text_underline_offset => {
            if (s.eatIdent("auto")) return spec(.text_underline_offset, .auto);
            return if (s.lengthPercent(a)) |l| spec(.text_underline_offset, .{ .lp = l }) else null;
        },
        .text_underline_position => {
            var p: v.UnderlinePosition = .{};
            if (s.eatIdent("auto")) return spec(.text_underline_position, p);
            var any = false;
            while (s.ident()) |id_| {
                if (std.ascii.eqlIgnoreCase(id_, "from-font") and !p.from_font and !p.under) p.from_font = true else if (std.ascii.eqlIgnoreCase(id_, "under") and !p.under and !p.from_font) p.under = true else if (std.ascii.eqlIgnoreCase(id_, "left") and !p.left and !p.right) p.left = true else if (std.ascii.eqlIgnoreCase(id_, "right") and !p.left and !p.right) p.right = true else return null;
                any = true;
            }
            if (!any) return null;
            return spec(.text_underline_position, p);
        },
        .text_decoration_skip_ink => return kwOf(.text_decoration_skip_ink, s),
        .text_rendering => return kwOf(.text_rendering, s),
        .text_box_trim => return kwOf(.text_box_trim, s),
        .text_box_edge => return if (parseTextBoxEdge(s)) |x| spec(.text_box_edge, x) else null,
        .quotes => {
            if (s.eatIdent("auto")) return spec(.quotes, .auto);
            if (s.eatIdent("none")) return spec(.quotes, .none);
            var list: std.ArrayList([2][]const u8) = .empty;
            while (s.string()) |open| {
                const close = s.string() orelse return null;
                try list.append(a, .{ open, close });
            }
            if (list.items.len == 0) return null;
            return spec(.quotes, .{ .pairs = list.items });
        },
        .user_select => {
            const r = kwOf(.user_select, s) orelse return null;
            if (r.user_select == .contain) return null;
            return r;
        },
        .content => return if (try parseContent(ctx, s)) |x| spec(.content, x) else null,
        .list_style_type => return if (parseListStyleType(s)) |x| spec(.list_style_type, x) else null,
        .list_style_position => return kwOf(.list_style_position, s),
        inline .counter_reset, .counter_increment, .counter_set => |pid| {
            if (s.eatIdent("none")) return spec(pid, &.{});
            return if (try parseCounterList(ctx, s, pid)) |l| spec(pid, l) else null;
        },
        .flex_direction => return kwOf(.flex_direction, s),
        .flex_wrap => return kwOf(.flex_wrap, s),
        inline .flex_grow, .flex_shrink => |pid| return if (numberNonNeg(ctx, s)) |n| spec(pid, n) else null,
        .flex_basis => return if (parseSize(ctx, s, .{ .content = true })) |x| spec(.flex_basis, x) else null,
        .order => return if (s.integer(a)) |n| spec(.order, @intCast(std.math.clamp(n, std.math.minInt(i32), std.math.maxInt(i32)))) else null,
        inline .justify_content, .align_content, .align_items, .align_self, .justify_items, .justify_self => |pid| return if (parseAlign(s, pid)) |x| spec(pid, x) else null,
        inline .row_gap, .column_gap => |pid| {
            if (s.eatIdent("normal")) return spec(pid, null);
            return if (lpNonNeg(ctx, s)) |l| spec(pid, l) else null;
        },
        inline .grid_template_columns, .grid_template_rows => |pid| return if (try parseTrackList(ctx, s)) |x| spec(pid, x) else null,
        .grid_template_areas => {
            if (s.eatIdent("none")) return spec(.grid_template_areas, null);
            return if (try parseAreas(ctx, s)) |x| spec(.grid_template_areas, x) else null;
        },
        inline .grid_auto_columns, .grid_auto_rows => |pid| {
            var list: std.ArrayList(v.TrackSizeT(S)) = .empty;
            while (!s.atEnd()) try list.append(a, parseTrackSize(ctx, s) orelse return null);
            if (list.items.len == 0) return null;
            return spec(pid, list.items);
        },
        .grid_auto_flow => {
            var f: v.GridAutoFlow = .{};
            var have_dir = false;
            var any = false;
            while (s.ident()) |id_| {
                if (std.ascii.eqlIgnoreCase(id_, "row") and !have_dir) {
                    have_dir = true;
                } else if (std.ascii.eqlIgnoreCase(id_, "column") and !have_dir) {
                    have_dir = true;
                    f.column = true;
                } else if (std.ascii.eqlIgnoreCase(id_, "dense") and !f.dense) f.dense = true else return null;
                any = true;
            }
            if (!any) return null;
            return spec(.grid_auto_flow, f);
        },
        inline .grid_row_start, .grid_row_end, .grid_column_start, .grid_column_end => |pid| return if (parseGridLine(ctx, s)) |x| spec(pid, x) else null,
        .column_count => {
            if (s.eatIdent("auto")) return spec(.column_count, null);
            const n = s.integer(a) orelse return null;
            if (n < 1) return null;
            return spec(.column_count, @intCast(@min(n, 1000)));
        },
        .column_width => {
            if (s.eatIdent("auto")) return spec(.column_width, null);
            return if (lengthNonNeg(ctx, s)) |l| spec(.column_width, l) else null;
        },
        .column_span => return kwOf(.column_span, s),
        .column_fill => {
            // balance-all is not supported by Blink.
            const r = kwOf(.column_fill, s) orelse return null;
            if (r.column_fill == .balance_all) return null;
            return r;
        },
        .border_collapse => return kwOf(.border_collapse, s),
        .border_spacing => {
            const h = lengthNonNeg(ctx, s) orelse return null;
            const vv = lengthNonNeg(ctx, s) orelse h;
            return spec(.border_spacing, .{ h, vv });
        },
        .caption_side => return kwOf(.caption_side, s),
        .table_layout => return kwOf(.table_layout, s),
        .empty_cells => return kwOf(.empty_cells, s),
        .object_fit => return kwOf(.object_fit, s),
        .object_position => return if (parsePosition(ctx, s)) |p| try specA(ctx.arena, .object_position, p) else null,
        .image_rendering => {
            if (s.eatIdent("optimizespeed") or s.eatIdent("-webkit-optimize-contrast")) return spec(.image_rendering, .crisp_edges);
            if (s.eatIdent("optimizequality")) return spec(.image_rendering, .auto);
            // smooth / high-quality are not supported by Blink.
            const r = kwOf(.image_rendering, s) orelse return null;
            if (r.image_rendering == .smooth or r.image_rendering == .high_quality) return null;
            return r;
        },
        .transform => {
            if (s.eatIdent("none")) return spec(.transform, &.{});
            return if (try parseTransformList(ctx, s)) |l| spec(.transform, l) else null;
        },
        .transform_origin => return if (parseOrigin(ctx, s)) |x| try specA(ctx.arena, .transform_origin, x) else null,
        .translate => {
            if (s.eatIdent("none")) return try specA(ctx.arena, .translate, null);
            const x = s.lengthPercent(a) orelse return null;
            var t: v.TranslateT(S) = .{ .x = x, .y = Numeric.px(0), .z = Numeric.px(0), .n = 1 };
            if (s.lengthPercent(a)) |y| {
                t.y = y;
                t.n = 2;
                if (s.length(a)) |z| {
                    t.z = z;
                    t.n = 3;
                }
            }
            return try specA(ctx.arena, .translate, t);
        },
        .rotate => return if (parseRotate(ctx, s)) |x| spec(.rotate, x) else null,
        .scale => {
            if (s.eatIdent("none")) return spec(.scale, null);
            var sc: v.Scale = .{ .v = .{ 1, 1, 1 }, .n = 0 };
            while (sc.n < 3) {
                const n = s.numberOrPercent(a) orelse break;
                sc.v[sc.n] = @floatCast(numeric.evalConstant(percentToNumber(n)) orelse return null);
                sc.n += 1;
            }
            if (sc.n == 0) return null;
            if (sc.n == 1) sc.v[1] = sc.v[0];
            return spec(.scale, sc);
        },
        .transform_box => return kwOf(.transform_box, s),
        .transform_style => return kwOf(.transform_style, s),
        .perspective => {
            if (s.eatIdent("none")) return spec(.perspective, null);
            return if (lengthNonNeg(ctx, s)) |l| spec(.perspective, l) else null;
        },
        .perspective_origin => {
            const p = parsePosition(ctx, s) orelse return null;
            return try specA(ctx.arena, .perspective_origin, .{ p.x, p.y });
        },
        .backface_visibility => return kwOf(.backface_visibility, s),
        inline .filter, .backdrop_filter => |pid| {
            if (s.eatIdent("none")) return spec(pid, &.{});
            return if (try parseFilterList(ctx, s)) |l| spec(pid, l) else null;
        },
        .clip_path => return if (try parseClipPath(ctx, s)) |x| spec(.clip_path, x) else null,
        .transition_property => {
            if (s.eatIdent("none")) {
                return spec(.transition_property, try a.dupe(v.TransitionProperty, &.{.none}));
            }
            var list: std.ArrayList(v.TransitionProperty) = .empty;
            while (true) {
                const n = s.ident() orelse return null;
                if (std.ascii.eqlIgnoreCase(n, "all")) try list.append(a, .all) else if (std.ascii.eqlIgnoreCase(n, "none") or std.ascii.eqlIgnoreCase(n, "initial") or std.ascii.eqlIgnoreCase(n, "inherit")) return null else try list.append(a, .{ .name = try lower(a, n) });
                if (!s.eatComma()) break;
            }
            return spec(.transition_property, list.items);
        },
        inline .transition_duration, .transition_delay, .animation_delay => |pid| {
            var list: std.ArrayList(f32) = .empty;
            while (true) {
                const t = s.time(a) orelse return null;
                if (pid == .transition_duration and t < 0) return null;
                try list.append(a, @floatCast(t));
                if (!s.eatComma()) break;
            }
            return spec(pid, list.items);
        },
        .animation_duration => {
            var list: std.ArrayList(?f32) = .empty;
            while (true) {
                if (s.eatIdent("auto")) try list.append(a, null) else {
                    const t = s.time(a) orelse return null;
                    if (t < 0) return null;
                    try list.append(a, @floatCast(t));
                }
                if (!s.eatComma()) break;
            }
            return spec(.animation_duration, list.items);
        },
        inline .transition_timing_function, .animation_timing_function => |pid| {
            var list: std.ArrayList(v.Easing) = .empty;
            while (true) {
                try list.append(a, try parseEasing(ctx, s) orelse return null);
                if (!s.eatComma()) break;
            }
            return spec(pid, list.items);
        },
        .transition_behavior => return listOfKeywords(.transition_behavior, v.TransitionBehavior, a, s),
        .animation_name => {
            var list: std.ArrayList(?[]const u8) = .empty;
            while (true) {
                if (s.eatIdent("none")) try list.append(a, null) else if (s.string()) |str| try list.append(a, str) else {
                    const n = s.ident() orelse return null;
                    try list.append(a, n);
                }
                if (!s.eatComma()) break;
            }
            return spec(.animation_name, list.items);
        },
        .animation_iteration_count => {
            var list: std.ArrayList(v.IterationCount) = .empty;
            while (true) {
                if (s.eatIdent("infinite")) try list.append(a, .infinite) else {
                    const n = numberNonNeg(ctx, s) orelse return null;
                    try list.append(a, .{ .count = @floatCast(numeric.evalConstant(n) orelse return null) });
                }
                if (!s.eatComma()) break;
            }
            return spec(.animation_iteration_count, list.items);
        },
        .animation_direction => return listOfKeywords(.animation_direction, v.AnimationDirection, a, s),
        .animation_fill_mode => return listOfKeywords(.animation_fill_mode, v.AnimationFillMode, a, s),
        .animation_play_state => return listOfKeywords(.animation_play_state, v.AnimationPlayState, a, s),
        .animation_composition => return listOfKeywords(.animation_composition, v.AnimationComposition, a, s),
        .cursor => return if (try parseCursor(ctx, s)) |x| spec(.cursor, x) else null,
        .pointer_events => return kwOf(.pointer_events, s),
        .appearance => return kwOf(.appearance, s),
        .resize => return kwOf(.resize, s),
        .scroll_behavior => return kwOf(.scroll_behavior, s),
        .scrollbar_width => return kwOf(.scrollbar_width, s),
        .scrollbar_color => {
            if (s.eatIdent("auto")) return try specA(ctx.arena, .scrollbar_color, null);
            const thumb = parseColor(ctx, s) orelse return null;
            const track = parseColor(ctx, s) orelse return null;
            return try specA(ctx.arena, .scrollbar_color, .{ thumb, track });
        },
        .scrollbar_gutter => {
            if (s.eatIdent("auto")) return spec(.scrollbar_gutter, .auto);
            var stable = false;
            var both = false;
            while (s.ident()) |id_| {
                if (std.ascii.eqlIgnoreCase(id_, "stable") and !stable) stable = true else if (std.ascii.eqlIgnoreCase(id_, "both-edges") and !both) both = true else return null;
            }
            if (!stable) return null;
            return spec(.scrollbar_gutter, if (both) .stable_both_edges else .stable);
        },
        .container_type => return kwOf(.container_type, s),
        .container_name => {
            if (s.eatIdent("none")) return spec(.container_name, &.{});
            var list: std.ArrayList([]const u8) = .empty;
            while (s.ident()) |n| {
                if (isReservedIdent(n) or std.ascii.eqlIgnoreCase(n, "and") or std.ascii.eqlIgnoreCase(n, "or") or std.ascii.eqlIgnoreCase(n, "not")) return null;
                try list.append(a, n);
            }
            if (list.items.len == 0) return null;
            return spec(.container_name, list.items);
        },
        .contain => return if (parseContain(s)) |x| spec(.contain, x) else null,
        .content_visibility => return kwOf(.content_visibility, s),
        inline .contain_intrinsic_width, .contain_intrinsic_height => |pid| {
            const T = props.Spec(pid);
            if (s.eatIdent("none")) return spec(pid, T.none);
            if (s.eatIdent("auto")) {
                if (s.eatIdent("none")) return spec(pid, T.auto_none);
                const l = lengthNonNeg(ctx, s) orelse return null;
                return spec(pid, .{ .auto_length = l });
            }
            const l = lengthNonNeg(ctx, s) orelse return null;
            return spec(pid, .{ .length = l });
        },
        .will_change => {
            if (s.eatIdent("auto")) return spec(.will_change, &.{});
            var list: std.ArrayList([]const u8) = .empty;
            while (true) {
                const n = s.ident() orelse return null;
                if (std.ascii.eqlIgnoreCase(n, "will-change") or std.ascii.eqlIgnoreCase(n, "none") or std.ascii.eqlIgnoreCase(n, "all") or std.ascii.eqlIgnoreCase(n, "auto")) return null;
                try list.append(a, try lower(a, n));
                if (!s.eatComma()) break;
            }
            return spec(.will_change, list.items);
        },
        .zoom => {
            if (s.eatIdent("normal") or s.eatIdent("reset")) return spec(.zoom, 1);
            const n = s.numberOrPercent(a) orelse return null;
            const val = numeric.evalConstant(percentToNumber(n)) orelse return null;
            if (val < 0) return null;
            return spec(.zoom, if (val == 0) 1 else @floatCast(val));
        },
        .direction => return kwOf(.direction, s),
        .unicode_bidi => {
            if (s.eatIdent("-webkit-isolate")) return spec(.unicode_bidi, .isolate);
            if (s.eatIdent("-webkit-isolate-override")) return spec(.unicode_bidi, .isolate_override);
            if (s.eatIdent("-webkit-plaintext")) return spec(.unicode_bidi, .plaintext);
            return kwOf(.unicode_bidi, s);
        },
        .writing_mode => {
            if (s.eatIdent("lr") or s.eatIdent("lr-tb") or s.eatIdent("rl") or s.eatIdent("rl-tb")) return spec(.writing_mode, .horizontal_tb);
            if (s.eatIdent("tb") or s.eatIdent("tb-rl")) return spec(.writing_mode, .vertical_rl);
            return kwOf(.writing_mode, s);
        },
    }
}

fn lower(a: Allocator, s: []const u8) ![]const u8 {
    const out = try a.alloc(u8, s.len);
    return std.ascii.lowerString(out, s);
}

fn isReservedIdent(n: []const u8) bool {
    const words = [_][]const u8{ "initial", "inherit", "unset", "revert", "revert-layer", "default" };
    for (words) |w| if (std.ascii.eqlIgnoreCase(n, w)) return true;
    return false;
}

fn listOfKeywords(comptime id: Id, comptime E: type, a: Allocator, s: *Stream) PE!?Specified {
    var list: std.ArrayList(E) = .empty;
    while (true) {
        try list.append(a, keyword(E, s) orelse return null);
        if (!s.eatComma()) break;
    }
    return spec(id, list.items);
}

fn percentToNumber(n: Numeric) Numeric {
    if (n == .dim and n.dim.unit == .percent) return .{ .dim = .{ .value = n.dim.value / 100, .unit = .number } };
    return n;
}

fn boxAllowed(id: Id, b: v.BoxEdge) bool {
    return switch (b) {
        .border_box, .padding_box, .content_box => true,
        .text => id == .background_clip or id == .mask_clip,
        .border_area => id == .background_clip,
        .fill_box, .stroke_box, .view_box => id == .mask_clip or id == .mask_origin,
        .no_clip => id == .mask_clip,
        .margin_box => false,
    };
}

fn parseRatio(ctx: Ctx, s: *Stream) ?[2]f32 {
    const n1 = numberNonNeg(ctx, s) orelse return null;
    const a = numeric.evalConstant(n1) orelse return null;
    var b: f64 = 1;
    if (s.eatDelim('/')) {
        const n2 = numberNonNeg(ctx, s) orelse return null;
        b = numeric.evalConstant(n2) orelse return null;
    }
    return .{ @floatCast(a), @floatCast(b) };
}

pub fn parseDisplay(s: *Stream) ?v.Display {
    if (keyword(enum { none, contents, block, @"inline", inline_block, flow_root, list_item, table, inline_table, table_row_group, table_header_group, table_footer_group, table_row, table_cell, table_column_group, table_column, table_caption, flex, inline_flex, grid, inline_grid, ruby, ruby_text, _webkit_box, _webkit_inline_box, flow }, s)) |k| {
        // Single keywords, possibly followed by another (two-value syntax).
        var outer: ?enum { block, @"inline", run_in } = null;
        var inner: ?enum { flow, flow_root, table, flex, grid, ruby } = null;
        var list_item = false;
        switch (k) {
            .block => outer = .block,
            .@"inline" => outer = .@"inline",
            .flow => inner = .flow,
            .flow_root => inner = .flow_root,
            .table => inner = .table,
            .flex => inner = .flex,
            .grid => inner = .grid,
            .ruby => inner = .ruby,
            .list_item => list_item = true,
            .none => return .none,
            .contents => return .contents,
            .inline_block => return .inline_block,
            .inline_table => return .inline_table,
            .inline_flex => return .inline_flex,
            ._webkit_inline_box => return ._webkit_inline_box,
            .inline_grid => return .inline_grid,
            ._webkit_box => return ._webkit_box,
            .table_row_group => return .table_row_group,
            .table_header_group => return .table_header_group,
            .table_footer_group => return .table_footer_group,
            .table_row => return .table_row,
            .table_cell => return .table_cell,
            .table_column_group => return .table_column_group,
            .table_column => return .table_column,
            .table_caption => return .table_caption,
            .ruby_text => return .ruby_text,
        }
        // Further keywords of the multi-keyword syntax.
        while (s.ident()) |n| {
            const eq = std.ascii.eqlIgnoreCase;
            if (eq(n, "block") and outer == null) outer = .block else if (eq(n, "inline") and outer == null) outer = .@"inline" else if (eq(n, "flow") and inner == null) inner = .flow else if (eq(n, "flow-root") and inner == null) inner = .flow_root else if (eq(n, "table") and inner == null) inner = .table else if (eq(n, "flex") and inner == null) inner = .flex else if (eq(n, "grid") and inner == null) inner = .grid else if (eq(n, "ruby") and inner == null) inner = .ruby else if (eq(n, "list-item") and !list_item) list_item = true else return null;
        }
        if (list_item) {
            if (inner != null and inner.? != .flow and inner.? != .flow_root) return null;
            return if (outer == .@"inline") .inline_list_item else .list_item;
        }
        const o = outer orelse (if (inner == .ruby) @as(@TypeOf(outer), .@"inline") else .block);
        const i = inner orelse .flow;
        return switch (i) {
            .flow => if (o == .@"inline") .@"inline" else .block,
            .flow_root => if (o == .@"inline") .inline_block else .flow_root,
            .table => if (o == .@"inline") .inline_table else .table,
            .flex => if (o == .@"inline") .inline_flex else .flex,
            .grid => if (o == .@"inline") .inline_grid else .grid,
            .ruby => if (o == .@"inline") .ruby else .block,
        };
    }
    return null;
}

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
    var g: ?v.GradientT(S) = null;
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
        const opts = try ctx.arena.alloc(v.ImageSetOptionT(S), cands.len);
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
        const set = try ctx.arena.create(v.ImageSetT(S));
        set.* = .{ .options = opts, .chosen = chosen };
        s.i += 1;
        return .{ .image_set = set };
    } else return null;
    var gr = g orelse return null;
    if (!args.atEnd()) return null;
    gr.repeating = std.mem.indexOf(u8, n, "repeating") != null;
    s.i += 1;
    const gp = try ctx.arena.create(v.GradientT(S));
    gp.* = gr;
    return .{ .gradient = gp };
}

fn parseInterpolation(s: *Stream, g: *v.GradientT(S)) bool {
    if (!s.eatIdent("in")) return false;
    const n = s.ident() orelse return false;
    const map = std.StaticStringMap(color.Space).initComptime(.{
        .{ "srgb", .srgb }, .{ "srgb-linear", .srgb_linear }, .{ "display-p3", .display_p3 }, .{ "a98-rgb", .a98_rgb },
        .{ "prophoto-rgb", .prophoto_rgb }, .{ "rec2020", .rec2020 }, .{ "xyz", .xyz_d65 }, .{ "xyz-d50", .xyz_d50 },
        .{ "xyz-d65", .xyz_d65 }, .{ "lab", .lab }, .{ "lch", .lch }, .{ "oklab", .oklab }, .{ "oklch", .oklch },
        .{ "hsl", .hsl }, .{ "hwb", .hwb },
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

fn parseLinearGradient(ctx: Ctx, s: *Stream, webkit: bool) PE!?v.GradientT(S) {
    var g: v.GradientT(S) = .{ .kind = .linear, .stops = &.{} };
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

fn parseRadialGradient(ctx: Ctx, s: *Stream) PE!?v.GradientT(S) {
    var g: v.GradientT(S) = .{ .kind = .radial, .stops = &.{} };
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

fn parseConicGradient(ctx: Ctx, s: *Stream) PE!?v.GradientT(S) {
    var g: v.GradientT(S) = .{ .kind = .conic, .stops = &.{} };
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

fn parseStops(ctx: Ctx, s: *Stream, conic: bool) PE!?[]const v.ColorStopT(S) {
    var list: std.ArrayList(v.ColorStopT(S)) = .empty;
    var last_was_hint = true;
    while (true) {
        var stop: v.ColorStopT(S) = .{ .color = null };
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

fn parseImageList(ctx: Ctx, s: *Stream) PE!?[]const v.SpecImage {
    var list: std.ArrayList(v.SpecImage) = .empty;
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

pub fn parsePosComponent(ctx: Ctx, s: *Stream, horizontal: bool) ?v.PosComponentT(S) {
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
pub fn parsePosition(ctx: Ctx, s: *Stream) ?v.PositionT(S) {
    var toks: [4]PosTok = undefined;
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

fn pctNum(p: f64) Numeric {
    return .{ .dim = .{ .value = p, .unit = .percent } };
}

fn kwComponent(k: v.PosEdge) v.PosComponentT(S) {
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

fn positionFrom(t: []const PosTok) ?v.PositionT(S) {
    const center_y: v.PosComponentT(S) = .{ .edge = .top, .offset = pctNum(50) };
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
            var x: v.PosComponentT(S) = undefined;
            var y: v.PosComponentT(S) = undefined;
            switch (a) {
                .lp => |l| x = .{ .edge = .left, .offset = l },
                .kw => |k| {
                    if (isV(k)) return null;
                    x = kwComponent(k);
                },
            }
            switch (b) {
                .lp => |l| y = .{ .edge = .top, .offset = l },
                .kw => |k| {
                    if (isH(k)) return null;
                    y = vertical(k);
                },
            }
            return .{ .x = x, .y = y };
        },
        3, 4 => {
            // Keyword [offset] keyword [offset]; with 3 values one offset is missing.
            var comps: [2]struct { kw: v.PosEdge, off: ?Numeric } = undefined;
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
            const x: v.PosComponentT(S) = if (ch.off) |o| .{ .edge = ch.kw, .offset = o, .explicit_edge = true } else kwComponent(ch.kw);
            const y: v.PosComponentT(S) = if (cv.off) |o| .{ .edge = cv.kw, .offset = o, .explicit_edge = true } else vertical(cv.kw);
            return .{ .x = x, .y = y };
        },
        else => return null,
    }
}

fn vertical(k: v.PosEdge) v.PosComponentT(S) {
    return switch (k) {
        .center => .{ .edge = .top, .offset = pctNum(50) },
        else => kwComponent(k),
    };
}

fn parseBgSize(ctx: Ctx, s: *Stream) ?v.BgSizeT(S) {
    if (s.eatIdent("cover")) return .cover;
    if (s.eatIdent("contain")) return .contain;
    const w = autoOrLP(ctx, s) orelse return null;
    const h = autoOrLP(ctx, s) orelse v.AutoOrLP(S).auto;
    return .{ .explicit = .{ w, h } };
}

fn autoOrLP(ctx: Ctx, s: *Stream) ?v.AutoOrLP(S) {
    if (s.eatIdent("auto")) return .auto;
    if (lpNonNeg(ctx, s)) |l| return .{ .lp = l };
    return null;
}

fn parseRepeat(s: *Stream) ?[2]v.RepeatStyle {
    if (s.eatIdent("repeat-x")) return .{ .repeat, .no_repeat };
    if (s.eatIdent("repeat-y")) return .{ .no_repeat, .repeat };
    const a = keyword(v.RepeatStyle, s) orelse return null;
    const b = keyword(v.RepeatStyle, s) orelse a;
    return .{ a, b };
}

// --- Shadows

fn parseShadowList(ctx: Ctx, s: *Stream, box: bool) PE!?[]const v.ShadowT(S) {
    var list: std.ArrayList(v.ShadowT(S)) = .empty;
    while (true) {
        try list.append(ctx.arena, parseShadow(ctx, s, box) orelse return null);
        if (!s.eatComma()) break;
    }
    return list.items;
}

pub fn parseShadow(ctx: Ctx, s: *Stream, box: bool) ?v.ShadowT(S) {
    var sh: v.ShadowT(S) = .{ .x = undefined, .y = undefined, .blur = Numeric.px(0), .spread = Numeric.px(0), .color = .current };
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

// --- Fonts

fn parseFontFamily(ctx: Ctx, s: *Stream) PE!?[]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    while (true) {
        if (s.string()) |str| {
            try list.append(ctx.arena, str);
        } else {
            // Sequence of identifiers joined by single spaces.
            var name_buf: std.ArrayList(u8) = .empty;
            var nwords: usize = 0;
            while (s.peek()) |p| {
                if (!(p == .token and p.token == .ident)) break;
                if (nwords > 0) try name_buf.append(ctx.arena, ' ');
                try name_buf.appendSlice(ctx.arena, p.token.ident);
                s.i += 1;
                nwords += 1;
            }
            if (nwords == 0) return null;
            const n = name_buf.items;
            if (nwords == 1) {
                if (isReservedIdent(n)) return null;
                // Generic families are case-insensitive keywords.
                const generics = [_][]const u8{ "serif", "sans-serif", "monospace", "cursive", "fantasy", "system-ui", "ui-serif", "ui-sans-serif", "ui-monospace", "ui-rounded", "emoji", "math", "fangsong", "-webkit-body", "-webkit-standard", "-webkit-pictograph" };
                var found = false;
                for (generics) |gname| if (std.ascii.eqlIgnoreCase(n, gname)) {
                    try list.append(ctx.arena, gname);
                    found = true;
                    break;
                };
                if (found) {
                    if (!s.eatComma()) break;
                    continue;
                }
            }
            try list.append(ctx.arena, n);
        }
        if (!s.eatComma()) break;
    }
    return list.items;
}

fn parseFontSize(ctx: Ctx, s: *Stream) ?v.FontSize {
    const kws = [_][]const u8{ "xx-small", "x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large" };
    for (kws, 1..) |k, idx| if (s.eatIdent(k)) return .{ .keyword = @intCast(idx) };
    if (s.eatIdent("smaller")) return .smaller;
    if (s.eatIdent("larger")) return .larger;
    if (s.eatIdent("math")) return .math;
    if (s.ua and s.eatIdent("-webkit-small-control")) return .small_control;
    const l = lpNonNeg(ctx, s) orelse return null;
    return .{ .length = l };
}

fn parseFontWeight(ctx: Ctx, s: *Stream) ?v.FontWeight {
    if (s.eatIdent("normal")) return .{ .absolute = 400 };
    if (s.eatIdent("bold")) return .{ .absolute = 700 };
    if (s.eatIdent("bolder")) return .bolder;
    if (s.eatIdent("lighter")) return .lighter;
    const m = s.mark();
    const n = s.numericOf(ctx.arena, &.{.number}, false) orelse return null;
    const val = numeric.evalConstant(n) orelse {
        s.reset(m);
        return null;
    };
    if (n == .dim and (val < 1 or val > 1000)) {
        s.reset(m);
        return null;
    }
    return .{ .absolute = @floatCast(std.math.clamp(val, 1, 1000)) };
}

fn parseFontStyle(ctx: Ctx, s: *Stream) ?v.FontStyle {
    if (s.eatIdent("normal")) return .{};
    if (s.eatIdent("italic")) return .{ .kind = .italic };
    if (s.eatIdent("oblique")) {
        if (s.angle(ctx.arena, false)) |ang| {
            if (ang < -90 or ang > 90) return null;
            return .{ .kind = .oblique, .angle = @floatCast(ang) };
        }
        return .{ .kind = .oblique };
    }
    return null;
}

fn parseFontStretch(ctx: Ctx, s: *Stream) ?f32 {
    const kws = [_]struct { []const u8, f32 }{
        .{ "ultra-condensed", 50 }, .{ "extra-condensed", 62.5 }, .{ "condensed", 75 }, .{ "semi-condensed", 87.5 },
        .{ "normal", 100 },         .{ "semi-expanded", 112.5 },  .{ "expanded", 125 }, .{ "extra-expanded", 150 },
        .{ "ultra-expanded", 200 },
    };
    for (kws) |k| if (s.eatIdent(k[0])) return k[1];
    const m = s.mark();
    const n = s.numericOf(ctx.arena, &.{.percent}, false) orelse return null;
    if (!nonNeg(n)) {
        s.reset(m);
        return null;
    }
    return switch (n) {
        .dim => |d| @floatCast(d.value),
        .calc => |c| blk: {
            const l = numeric.evalNode(c.*, null, null) orelse return null;
            break :blk @floatCast(l.pct);
        },
    };
}

fn parseLineHeight(ctx: Ctx, s: *Stream) ?v.LineHeight {
    if (s.eatIdent("normal")) return .normal;
    const m = s.mark();
    if (s.numericOf(ctx.arena, &.{.number}, false)) |n| {
        if (!nonNeg(n)) {
            s.reset(m);
            return null;
        }
        return .{ .number = n };
    }
    const l = lpNonNeg(ctx, s) orelse return null;
    return .{ .length = l };
}

fn parseVariantNumeric(s: *Stream) ?v.FontVariantNumeric {
    var r: v.FontVariantNumeric = .{};
    if (s.eatIdent("normal")) return r;
    var any = false;
    while (s.ident()) |n| {
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(n, "lining-nums") and !r.lining_nums and !r.oldstyle_nums) r.lining_nums = true else if (eq(n, "oldstyle-nums") and !r.lining_nums and !r.oldstyle_nums) r.oldstyle_nums = true else if (eq(n, "proportional-nums") and !r.proportional_nums and !r.tabular_nums) r.proportional_nums = true else if (eq(n, "tabular-nums") and !r.proportional_nums and !r.tabular_nums) r.tabular_nums = true else if (eq(n, "diagonal-fractions") and !r.diagonal_fractions and !r.stacked_fractions) r.diagonal_fractions = true else if (eq(n, "stacked-fractions") and !r.diagonal_fractions and !r.stacked_fractions) r.stacked_fractions = true else if (eq(n, "ordinal") and !r.ordinal) r.ordinal = true else if (eq(n, "slashed-zero") and !r.slashed_zero) r.slashed_zero = true else return null;
        any = true;
    }
    return if (any) r else null;
}

fn parseVariantLigatures(s: *Stream) ?v.FontVariantLigatures {
    var r: v.FontVariantLigatures = .{};
    if (s.eatIdent("normal")) return r;
    if (s.eatIdent("none")) return .{ .none = true };
    var any = false;
    while (s.ident()) |n| {
        const eq = std.ascii.eqlIgnoreCase;
        if ((eq(n, "common-ligatures") or eq(n, "no-common-ligatures")) and r.common == null) r.common = !eq(n, "no-common-ligatures") else if ((eq(n, "discretionary-ligatures") or eq(n, "no-discretionary-ligatures")) and r.discretionary == null) r.discretionary = !eq(n, "no-discretionary-ligatures") else if ((eq(n, "historical-ligatures") or eq(n, "no-historical-ligatures")) and r.historical == null) r.historical = !eq(n, "no-historical-ligatures") else if ((eq(n, "contextual") or eq(n, "no-contextual")) and r.contextual == null) r.contextual = !eq(n, "no-contextual") else return null;
        any = true;
    }
    return if (any) r else null;
}

fn parseFeatureList(ctx: Ctx, s: *Stream, variation: bool) PE!?[]const v.FeatureTag {
    var list: std.ArrayList(v.FeatureTag) = .empty;
    while (true) {
        const tag = s.string() orelse return null;
        if (tag.len != 4) return null;
        for (tag) |c| if (c < 0x20 or c > 0x7E) return null;
        var val: f32 = 1;
        if (variation) {
            val = @floatCast(s.number(ctx.arena) orelse return null);
        } else if (s.eatIdent("on")) {
            val = 1;
        } else if (s.eatIdent("off")) {
            val = 0;
        } else if (s.integer(ctx.arena)) |n| {
            if (n < 0) return null;
            val = @floatFromInt(n);
        }
        try list.append(ctx.arena, .{ .tag = tag[0..4].*, .value = val });
        if (!s.eatComma()) break;
    }
    return list.items;
}

fn parseDecorationLine(s: *Stream) ?v.TextDecorationLine {
    var r: v.TextDecorationLine = .{};
    if (s.eatIdent("none")) return r;
    var any = false;
    while (s.ident()) |n| {
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(n, "underline") and !r.underline) r.underline = true else if (eq(n, "overline") and !r.overline) r.overline = true else if (eq(n, "line-through") and !r.line_through) r.line_through = true else if (eq(n, "blink") and !r.blink) r.blink = true else if (eq(n, "spelling-error") and !r.spelling_error) r.spelling_error = true else if (eq(n, "grammar-error") and !r.grammar_error) r.grammar_error = true else {
            s.i -= 1;
            break;
        }
        any = true;
    }
    return if (any) r else null;
}

fn parseTextBoxEdge(s: *Stream) ?v.TextBoxEdge {
    if (s.eatIdent("auto")) return .{};
    const over = keyword(v.TextEdge, s) orelse return null;
    var r: v.TextBoxEdge = .{ .auto = false, .over = over };
    if (keyword(v.TextEdge, s)) |u| r.under = u;
    return r;
}

// --- Generated content and lists

fn parseListStyleType(s: *Stream) ?v.ListStyleType {
    if (s.string()) |str| return .{ .string = str };
    if (keyword(v.ListStyleKeyword, s)) |k| return .{ .keyword = k };
    if (s.ident()) |n| {
        if (isReservedIdent(n)) return null;
        return .{ .custom = n };
    }
    return null;
}

fn parseCounterStyle(s: *Stream) ?v.ListStyleType {
    if (keyword(v.ListStyleKeyword, s)) |k| return .{ .keyword = k };
    if (s.ident()) |n| return .{ .custom = n };
    return null;
}

fn parseContentItems(ctx: Ctx, s: *Stream, out: *std.ArrayList(v.ContentItem)) PE!bool {
    const a = ctx.arena;
    while (s.peek()) |p| {
        if (p.isDelim('/')) break;
        if (s.string()) |str| {
            try out.append(a, .{ .string = str });
            continue;
        }
        if (s.url()) |u| {
            try out.append(a, .{ .url = resolveUrl(ctx, u) });
            continue;
        }
        if (keyword(enum { open_quote, close_quote, no_open_quote, no_close_quote }, s)) |k| {
            try out.append(a, switch (k) {
                .open_quote => .open_quote,
                .close_quote => .close_quote,
                .no_open_quote => .no_open_quote,
                .no_close_quote => .no_close_quote,
            });
            continue;
        }
        if (s.function("counter")) |fs| {
            var f = fs;
            const n = f.ident() orelse return false;
            var style: v.ListStyleType = .{ .keyword = .decimal };
            if (f.eatComma()) style = parseCounterStyle(&f) orelse return false;
            if (!f.atEnd()) return false;
            try out.append(a, .{ .counter = .{ .name = n, .style = style } });
            continue;
        }
        if (s.function("counters")) |fs| {
            var f = fs;
            const n = f.ident() orelse return false;
            if (!f.eatComma()) return false;
            const sep = f.string() orelse return false;
            var style: v.ListStyleType = .{ .keyword = .decimal };
            if (f.eatComma()) style = parseCounterStyle(&f) orelse return false;
            if (!f.atEnd()) return false;
            try out.append(a, .{ .counters = .{ .name = n, .sep = sep, .style = style } });
            continue;
        }
        if (s.function("attr")) |fs| {
            var f = fs;
            const n = f.ident() orelse return false;
            if (!f.atEnd()) return false;
            try out.append(a, .{ .attr = try lower(a, n) });
            continue;
        }
        if (try parseImage(ctx, s)) |img| {
            if (img == .url) try out.append(a, .{ .url = img.url }) else try out.append(a, .{ .url = "" });
            continue;
        }
        return false;
    }
    return true;
}

fn parseContent(ctx: Ctx, s: *Stream) PE!?v.Content {
    if (s.eatIdent("normal")) return .normal;
    if (s.eatIdent("none")) return .none;
    var items: std.ArrayList(v.ContentItem) = .empty;
    if (!try parseContentItems(ctx, s, &items)) return null;
    if (items.items.len == 0) return null;
    var alt: std.ArrayList(v.ContentItem) = .empty;
    if (s.eatDelim('/')) {
        if (!try parseContentItems(ctx, s, &alt)) return null;
    }
    return .{ .list = .{ .items = items.items, .alt = alt.items } };
}

fn parseCounterList(ctx: Ctx, s: *Stream, id: Id) PE!?[]const v.CounterEntry {
    var list: std.ArrayList(v.CounterEntry) = .empty;
    const default: i32 = if (id == .counter_increment) 1 else 0;
    while (!s.atEnd()) {
        var e: v.CounterEntry = .{ .name = undefined, .value = default, .implicit = true };
        if (id == .counter_reset) if (s.function("reversed")) |fs| {
            var f = fs;
            e.name = f.ident() orelse return null;
            if (!f.atEnd()) return null;
            // Blink supports reversed() for the list-item counter only.
            if (!std.mem.eql(u8, e.name, "list-item")) return null;
            e.reversed = true;
            if (s.integer(ctx.arena)) |n| {
                e.value = @intCast(std.math.clamp(n, std.math.minInt(i32), std.math.maxInt(i32)));
                e.implicit = false;
            }
            try list.append(ctx.arena, e);
            continue;
        };
        const n = s.ident() orelse return null;
        if (isReservedIdent(n) or std.ascii.eqlIgnoreCase(n, "none")) return null;
        e.name = n;
        if (s.integer(ctx.arena)) |x| {
            e.value = @intCast(std.math.clamp(x, std.math.minInt(i32), std.math.maxInt(i32)));
            e.implicit = false;
        }
        try list.append(ctx.arena, e);
    }
    if (list.items.len == 0) return null;
    return list.items;
}

// --- Alignment

fn parseAlign(s: *Stream, id: Id) ?v.Align {
    const eq = std.ascii.eqlIgnoreCase;
    const is_content = id == .justify_content or id == .align_content;
    const is_justify = id == .justify_content or id == .justify_items or id == .justify_self;
    const n = s.ident() orelse return null;
    // Single keywords.
    if (eq(n, "normal")) return .{ .kw = .normal };
    if (eq(n, "auto") and (id == .align_self or id == .justify_self)) return .{ .kw = .auto };
    if (eq(n, "stretch") and id != .justify_content) return .{ .kw = .stretch };
    if (eq(n, "stretch") and id == .justify_content) return .{ .kw = .stretch };
    // anchor-center is only valid in align-self / justify-self.
    if (eq(n, "anchor-center") and (id == .align_self or id == .justify_self)) return .{ .kw = .anchor_center };
    if (eq(n, "baseline")) return .{ .kw = .baseline };
    if (eq(n, "first") and s.eatIdent("baseline")) return .{ .kw = .baseline };
    if (eq(n, "last") and s.eatIdent("baseline")) return .{ .kw = .last_baseline };
    if (is_content) {
        if (eq(n, "space-between")) return .{ .kw = .space_between };
        if (eq(n, "space-around")) return .{ .kw = .space_around };
        if (eq(n, "space-evenly")) return .{ .kw = .space_evenly };
    }
    if (id == .justify_items and eq(n, "legacy")) {
        if (s.keyword(enum { left, right, center })) |k| return .{ .kw = .legacy, .legacy = switch (k) {
            .left => .left,
            .right => .right,
            .center => .center,
        } };
        return .{ .kw = .legacy };
    }
    if (id == .justify_items and (eq(n, "left") or eq(n, "right") or eq(n, "center"))) {
        if (s.eatIdent("legacy")) return .{ .kw = .legacy, .legacy = if (eq(n, "left")) .left else if (eq(n, "right")) .right else .center };
    }
    var overflow: v.OverflowAlign = .default;
    var kwname = n;
    if (eq(n, "safe") or eq(n, "unsafe")) {
        overflow = if (eq(n, "safe")) .safe else .unsafe;
        kwname = s.ident() orelse return null;
    }
    const pos = numeric.keywordFromName(enum { center, start, end, self_start, self_end, flex_start, flex_end, left, right }, kwname) orelse return null;
    if ((pos == .left or pos == .right) and !is_justify) return null;
    if ((pos == .self_start or pos == .self_end) and is_content) return null;
    return .{ .overflow = overflow, .kw = switch (pos) {
        .center => .center,
        .start => .start,
        .end => .end,
        .self_start => .self_start,
        .self_end => .self_end,
        .flex_start => .flex_start,
        .flex_end => .flex_end,
        .left => .left,
        .right => .right,
    } };
}

// --- Grid

fn parseBreadth(ctx: Ctx, s: *Stream, allow_flex: bool) ?v.BreadthT(S) {
    if (s.eatIdent("auto")) return .auto;
    if (s.eatIdent("min-content")) return .min_content;
    if (s.eatIdent("max-content")) return .max_content;
    const m = s.mark();
    if (allow_flex) if (s.numericOf(ctx.arena, &.{.flex}, false)) |f| {
        const val = numeric.evalConstant(f) orelse {
            s.reset(m);
            return null;
        };
        if (val < 0) {
            s.reset(m);
            return null;
        }
        return .{ .fr = @floatCast(val) };
    };
    if (lpNonNeg(ctx, s)) |l| return .{ .lp = l };
    return null;
}

pub fn parseTrackSize(ctx: Ctx, s: *Stream) ?v.TrackSizeT(S) {
    if (s.function("minmax")) |fs| {
        var f = fs;
        const mn = parseBreadth(ctx, &f, false) orelse return null;
        if (!f.eatComma()) return null;
        const mx = parseBreadth(ctx, &f, true) orelse return null;
        if (!f.atEnd()) return null;
        return .{ .minmax = .{ mn, mx } };
    }
    if (s.function("fit-content")) |fs| {
        var f = fs;
        const l = lpNonNeg(ctx, &f) orelse return null;
        if (!f.atEnd()) return null;
        return .{ .fit_content = l };
    }
    const b = parseBreadth(ctx, s, true) orelse return null;
    return .{ .breadth = b };
}

fn parseLineNames(ctx: Ctx, s: *Stream) PE!?[]const []const u8 {
    const p = s.peek() orelse return null;
    if (!(p == .block and p.block.kind == .bracket)) return null;
    s.i += 1;
    var inner = Stream{ .items = p.block.items };
    var list: std.ArrayList([]const u8) = .empty;
    while (inner.ident()) |n| {
        if (std.ascii.eqlIgnoreCase(n, "span") or std.ascii.eqlIgnoreCase(n, "auto") or isReservedIdent(n)) return null;
        try list.append(ctx.arena, n);
    }
    if (!inner.atEnd()) return null;
    return list.items;
}

pub fn parseTrackList(ctx: Ctx, s: *Stream) PE!?v.TrackListT(S) {
    const a = ctx.arena;
    if (s.eatIdent("none")) return .none;
    if (s.eatIdent("masonry")) return .masonry;
    if (s.eatIdent("subgrid")) {
        var names: std.ArrayList([]const []const u8) = .empty;
        while (try parseLineNames(ctx, s)) |n| try names.append(a, n);
        return .{ .subgrid = names.items };
    }
    var list: std.ArrayList(v.TrackEntryT(S)) = .empty;
    var tracks: usize = 0;
    var auto_repeat = false;
    while (!s.atEnd()) {
        if (try parseLineNames(ctx, s)) |n| {
            try list.append(a, .{ .names = n });
            continue;
        }
        if (s.function("repeat")) |fs| {
            var f = fs;
            var count: i32 = 0;
            if (f.eatIdent("auto-fill")) {
                count = 0;
            } else if (f.eatIdent("auto-fit")) {
                count = -1;
            } else {
                const n = f.integer(a) orelse return null;
                if (n < 1) return null;
                count = @intCast(@min(n, 10000));
            }
            if (count <= 0) {
                if (auto_repeat) return null;
                auto_repeat = true;
            }
            if (!f.eatComma()) return null;
            var entries: std.ArrayList(v.TrackEntryNoRepeat(S)) = .empty;
            var inner_tracks: usize = 0;
            while (!f.atEnd()) {
                if (try parseLineNames(ctx, &f)) |n| {
                    try entries.append(a, .{ .names = n });
                    continue;
                }
                const ts = parseTrackSize(ctx, &f) orelse return null;
                try entries.append(a, .{ .size = ts });
                inner_tracks += 1;
            }
            if (inner_tracks == 0) return null;
            try list.append(a, .{ .repeat = .{ .count = count, .entries = entries.items } });
            tracks += 1;
            continue;
        }
        const ts = parseTrackSize(ctx, s) orelse return null;
        try list.append(a, .{ .size = ts });
        tracks += 1;
    }
    if (tracks == 0) return null;
    return .{ .list = list.items };
}

pub fn parseAreas(ctx: Ctx, s: *Stream) PE!?v.GridAreas {
    const a = ctx.arena;
    var rows: std.ArrayList([]const u8) = .empty;
    var cells: std.ArrayList([]const []const u8) = .empty;
    while (s.string()) |str| {
        var tokens: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (i < str.len) {
            const c = str[i];
            if (c == ' ' or c == '\t' or c == '\n') {
                i += 1;
                continue;
            }
            if (c == '.') {
                while (i < str.len and str[i] == '.') i += 1;
                try tokens.append(a, ".");
                continue;
            }
            const start = i;
            while (i < str.len and str[i] != ' ' and str[i] != '\t' and str[i] != '\n' and str[i] != '.') i += 1;
            if (i == start) return null;
            try tokens.append(a, str[start..i]);
        }
        if (tokens.items.len == 0) return null;
        try rows.append(a, str);
        try cells.append(a, tokens.items);
    }
    if (rows.items.len == 0) return null;
    const ncols = cells.items[0].len;
    for (cells.items) |r| if (r.len != ncols) return null;
    // Each named area must be a rectangle.
    var areas: std.ArrayList(v.GridArea) = .empty;
    for (cells.items, 0..) |r, ri| for (r, 0..) |name_, ci| {
        if (std.mem.eql(u8, name_, ".")) continue;
        var found = false;
        for (areas.items) |*ar| if (std.mem.eql(u8, ar.name, name_)) {
            found = true;
            ar.row_end = @max(ar.row_end, @as(u32, @intCast(ri + 1)));
            ar.col_end = @max(ar.col_end, @as(u32, @intCast(ci + 1)));
            ar.row_start = @min(ar.row_start, @as(u32, @intCast(ri)));
            ar.col_start = @min(ar.col_start, @as(u32, @intCast(ci)));
        };
        if (!found) try areas.append(a, .{ .name = name_, .row_start = @intCast(ri), .row_end = @intCast(ri + 1), .col_start = @intCast(ci), .col_end = @intCast(ci + 1) });
    };
    for (areas.items) |ar| {
        for (ar.row_start..ar.row_end) |ri| for (ar.col_start..ar.col_end) |ci| {
            if (!std.mem.eql(u8, cells.items[ri][ci], ar.name)) return null;
        };
    }
    // Normalize row strings to single-space separated tokens.
    var norm: std.ArrayList([]const u8) = .empty;
    for (cells.items) |r| try norm.append(a, try std.mem.join(a, " ", r));
    return .{ .rows = norm.items, .columns = @intCast(ncols), .areas = areas.items };
}

fn parseGridLine(ctx: Ctx, s: *Stream) ?v.GridLine {
    if (s.eatIdent("auto")) return .{};
    var gl: v.GridLine = .{ .auto = false };
    var any = false;
    while (!s.atEnd()) {
        const p = s.peek().?;
        if (p.isDelim('/')) break;
        if (!gl.span and s.eatIdent("span")) {
            gl.span = true;
            any = true;
            continue;
        }
        if (gl.int == 0) if (s.integer(ctx.arena)) |n| {
            if (n == 0) return null;
            gl.int = @intCast(std.math.clamp(n, -10000, 10000));
            any = true;
            continue;
        };
        if (gl.name == null) if (s.ident()) |n| {
            if (isReservedIdent(n) or std.ascii.eqlIgnoreCase(n, "auto") or std.ascii.eqlIgnoreCase(n, "span")) return null;
            gl.name = n;
            any = true;
            continue;
        };
        return null;
    }
    if (!any) return null;
    if (gl.span and gl.int < 0) return null;
    if (gl.span and gl.int == 0 and gl.name == null) return null;
    if (gl.span and gl.int == 0) gl.int = 1;
    return gl;
}

// --- Transforms

fn parseTransformList(ctx: Ctx, s: *Stream) PE!?[]const v.TransformFnT(S) {
    var list: std.ArrayList(v.TransformFnT(S)) = .empty;
    while (!s.atEnd()) {
        const p = s.next().?;
        if (p != .function) return null;
        try list.append(ctx.arena, parseTransformFn(ctx, p.function) orelse return null);
    }
    if (list.items.len == 0) return null;
    return list.items;
}

fn parseTransformFn(ctx: Ctx, f: CV.Function) ?v.TransformFnT(S) {
    const a = ctx.arena;
    const op = numeric.keywordFromName(enum { matrix, matrix3d, translate, translatex, translatey, translatez, translate3d, scale, scalex, scaley, scalez, scale3d, rotate, rotatex, rotatey, rotatez, rotate3d, skew, skewx, skewy, perspective }, f.name) orelse return null;
    var s = Stream.init(f.args);
    var t: v.TransformFnT(S) = .{ .op = undefined };
    const zeroAngle = struct {
        fn get(st: *Stream, ar: Allocator) ?f64 {
            return st.angle(ar, true);
        }
    }.get;
    switch (op) {
        .matrix, .matrix3d => {
            t.op = if (op == .matrix) .matrix else .matrix3d;
            const want: u8 = if (op == .matrix) 6 else 16;
            var k: u8 = 0;
            while (k < want) : (k += 1) {
                if (k > 0 and !s.eatComma()) return null;
                t.nums[k] = @floatCast(s.number(a) orelse return null);
            }
            t.n_nums = want;
        },
        .translate => {
            t.op = .translate;
            t.lps[0] = s.lengthPercent(a) orelse return null;
            t.n_nums = 1;
            if (s.eatComma()) {
                t.lps[1] = s.lengthPercent(a) orelse return null;
                t.n_nums = 2;
            }
        },
        .translatex, .translatey => {
            t.op = if (op == .translatex) .translate_x else .translate_y;
            t.lps[0] = s.lengthPercent(a) orelse return null;
        },
        .translatez => {
            t.op = .translate_z;
            t.lps[2] = s.length(a) orelse return null;
        },
        .translate3d => {
            t.op = .translate3d;
            t.lps[0] = s.lengthPercent(a) orelse return null;
            if (!s.eatComma()) return null;
            t.lps[1] = s.lengthPercent(a) orelse return null;
            if (!s.eatComma()) return null;
            t.lps[2] = s.length(a) orelse return null;
        },
        .scale, .scalex, .scaley, .scalez => {
            t.op = switch (op) {
                .scale => .scale,
                .scalex => .scale_x,
                .scaley => .scale_y,
                else => .scale_z,
            };
            const n1 = s.numberOrPercent(a) orelse return null;
            t.nums[0] = @floatCast(numeric.evalConstant(percentToNumber(n1)) orelse return null);
            t.nums[1] = t.nums[0];
            t.n_nums = 1;
            if (op == .scale and s.eatComma()) {
                const n2 = s.numberOrPercent(a) orelse return null;
                t.nums[1] = @floatCast(numeric.evalConstant(percentToNumber(n2)) orelse return null);
                t.n_nums = 2;
            }
        },
        .scale3d => {
            t.op = .scale3d;
            for (0..3) |k| {
                if (k > 0 and !s.eatComma()) return null;
                const n = s.numberOrPercent(a) orelse return null;
                t.nums[k] = @floatCast(numeric.evalConstant(percentToNumber(n)) orelse return null);
            }
            t.n_nums = 3;
        },
        .rotate, .rotatex, .rotatey, .rotatez => {
            t.op = switch (op) {
                .rotate => .rotate,
                .rotatex => .rotate_x,
                .rotatey => .rotate_y,
                else => .rotate_z,
            };
            t.nums[0] = @floatCast(zeroAngle(&s, a) orelse return null);
            t.n_nums = 1;
        },
        .rotate3d => {
            t.op = .rotate3d;
            for (0..3) |k| {
                t.nums[k] = @floatCast(s.number(a) orelse return null);
                if (!s.eatComma()) return null;
            }
            t.nums[3] = @floatCast(zeroAngle(&s, a) orelse return null);
            t.n_nums = 4;
        },
        .skew => {
            t.op = .skew;
            t.nums[0] = @floatCast(zeroAngle(&s, a) orelse return null);
            t.n_nums = 1;
            if (s.eatComma()) {
                t.nums[1] = @floatCast(zeroAngle(&s, a) orelse return null);
                t.n_nums = 2;
            }
        },
        .skewx, .skewy => {
            t.op = if (op == .skewx) .skew_x else .skew_y;
            t.nums[0] = @floatCast(zeroAngle(&s, a) orelse return null);
            t.n_nums = 1;
        },
        .perspective => {
            t.op = .perspective;
            if (s.eatIdent("none")) {
                t.persp = null;
            } else {
                t.persp = lengthNonNeg(ctx, &s) orelse return null;
            }
        },
    }
    if (!s.atEnd()) return null;
    return t;
}

fn parseOrigin(ctx: Ctx, s: *Stream) ?v.OriginT(S) {
    // 1-3 values: x/y keywords or lengths, then an optional z length.
    var x: ?Numeric = null;
    var y: ?Numeric = null;
        var count: usize = 0;
    const pct = struct {
        fn f(p: f64) Numeric {
            return .{ .dim = .{ .value = p, .unit = .percent } };
        }
    }.f;
    while (count < 2) {
        if (keyword(v.PosEdge, s)) |k| {
            switch (k) {
                .left, .right => {
                    if (x != null) return null;
                    x = pct(if (k == .left) 0 else 100);
                },
                .top, .bottom => {
                    if (y != null) return null;
                    y = pct(if (k == .top) 0 else 100);
                },
                .center => {
                    if (count == 0 or (x != null and y == null)) {
                        if (x == null) x = pct(50) else y = pct(50);
                    } else if (y == null) y = pct(50) else if (x == null) x = pct(50) else return null;
                },
            }
            count += 1;
            continue;
        }
        if (s.lengthPercent(ctx.arena)) |l| {
            if (count == 0) x = l else if (x != null and y == null) {
                // The second value is vertical unless the first was a vertical keyword.
                y = l;
            } else if (x == null) x = l else return null;
            count += 1;
            continue;
        }
        break;
    }
    if (count == 0) return null;
    var z: Numeric = Numeric.px(0);
    if (count == 2) if (s.length(ctx.arena)) |zz| {
        z = zz;
    };
    return .{ .x = x orelse pct(50), .y = y orelse pct(50), .z = z };
}

fn parseRotate(ctx: Ctx, s: *Stream) ?v.Rotate {
    if (s.eatIdent("none")) return null;
    var r: v.Rotate = .{ .angle = 0 };
    var have_angle = false;
    var have_axis = false;
    while (!s.atEnd()) {
        if (!have_angle) if (s.angle(ctx.arena, true)) |ang| {
            r.angle = @floatCast(ang);
            have_angle = true;
            continue;
        };
        if (!have_axis) {
            if (keyword(enum { x, y, z }, s)) |k| {
                r.axis = switch (k) {
                    .x => .{ 1, 0, 0 },
                    .y => .{ 0, 1, 0 },
                    .z => .{ 0, 0, 1 },
                };
                r.axis_kw = switch (k) {
                    .x => .x,
                    .y => .y,
                    .z => .z,
                };
                have_axis = true;
                continue;
            }
            if (s.number(ctx.arena)) |n0| {
                const n1 = s.number(ctx.arena) orelse return null;
                const n2 = s.number(ctx.arena) orelse return null;
                r.axis = .{ @floatCast(n0), @floatCast(n1), @floatCast(n2) };
                r.axis_kw = .vector;
                have_axis = true;
                continue;
            }
        }
        return null;
    }
    if (!have_angle) return null;
    return r;
}

// --- Filters

fn parseFilterList(ctx: Ctx, s: *Stream) PE!?[]const v.FilterFnT(S) {
    var list: std.ArrayList(v.FilterFnT(S)) = .empty;
    while (!s.atEnd()) {
        if (s.url()) |u| {
            try list.append(ctx.arena, .{ .op = .url, .amount = Numeric.px(0), .url = u });
            continue;
        }
        const p = s.next().?;
        if (p != .function) return null;
        try list.append(ctx.arena, parseFilterFn(ctx, p.function) orelse return null);
    }
    if (list.items.len == 0) return null;
    return list.items;
}

fn parseFilterFn(ctx: Ctx, f: CV.Function) ?v.FilterFnT(S) {
    const a = ctx.arena;
    const op = numeric.keywordFromName(v.FilterOp, f.name) orelse return null;
    var s = Stream.init(f.args);
    var r: v.FilterFnT(S) = .{ .op = op, .amount = undefined };
    switch (op) {
        .blur => r.amount = if (s.atEnd()) Numeric.px(0) else (lengthNonNeg(ctx, &s) orelse return null),
        .hue_rotate => r.amount = .{ .dim = .{ .value = if (s.atEnd()) 0 else (s.angle(a, true) orelse return null), .unit = .deg } },
        .drop_shadow => {
            r.shadow = parseShadow(ctx, &s, false) orelse return null;
            r.amount = Numeric.px(0);
        },
        .url => return null,
        else => {
            if (s.atEnd()) {
                r.amount = .{ .dim = .{ .value = 1, .unit = .number } };
            } else {
                const n = s.numberOrPercent(a) orelse return null;
                if (!nonNeg(n)) return null;
                r.amount = percentToNumber(n);
                // grayscale/invert/opacity/sepia clamp to 1.
            }
        },
    }
    if (!s.atEnd()) return null;
    return r;
}

// --- Clip path

fn parseClipPath(ctx: Ctx, s: *Stream) PE!?v.ClipPathT(S) {
    if (s.eatIdent("none")) return .none;
    if (s.url()) |u| return .{ .url = u };
    var shape: ?v.BasicShapeT(S) = null;
    var box: ?v.BoxEdge = null;
    while (!s.atEnd()) {
        if (box == null) if (keyword(v.BoxEdge, s)) |b| {
            if (b == .text or b == .border_area or b == .no_clip) return null;
            box = b;
            continue;
        };
        if (shape == null) if (try parseBasicShape(ctx, s)) |sh| {
            shape = sh;
            continue;
        };
        return null;
    }
    if (shape == null and box == null) return null;
    const sb = try ctx.arena.create(v.ClipShapeT(S));
    sb.* = .{ .shape = shape, .box = box };
    return .{ .shape = sb };
}

fn parseRadii(ctx: Ctx, s: *Stream) ?[4][2]Numeric {
    var h: [4]Numeric = undefined;
    var nh: usize = 0;
    while (nh < 4) : (nh += 1) h[nh] = lpNonNeg(ctx, s) orelse break;
    if (nh == 0) return null;
    var vv: [4]Numeric = undefined;
    var nv: usize = 0;
    if (s.eatDelim('/')) {
        while (nv < 4) : (nv += 1) vv[nv] = lpNonNeg(ctx, s) orelse break;
        if (nv == 0) return null;
    }
    const hx = expand4(Numeric, h[0..nh]);
    const vx = if (nv == 0) hx else expand4(Numeric, vv[0..nv]);
    return .{ .{ hx[0], vx[0] }, .{ hx[1], vx[1] }, .{ hx[2], vx[2] }, .{ hx[3], vx[3] } };
}

pub fn expand4(comptime T: type, x: []const T) [4]T {
    return switch (x.len) {
        1 => .{ x[0], x[0], x[0], x[0] },
        2 => .{ x[0], x[1], x[0], x[1] },
        3 => .{ x[0], x[1], x[2], x[1] },
        else => .{ x[0], x[1], x[2], x[3] },
    };
}

fn zeroRadii() [4][2]Numeric {
    return @splat(.{ Numeric.px(0), Numeric.px(0) });
}

fn parseBasicShape(ctx: Ctx, s: *Stream) PE!?v.BasicShapeT(S) {
    const p = s.peek() orelse return null;
    if (p != .function) return null;
    const f = p.function;
    var fs = Stream.init(f.args);
    const eq = std.ascii.eqlIgnoreCase;
    var result: ?v.BasicShapeT(S) = null;
    if (eq(f.name, "inset")) {
        var vals: [4]Numeric = undefined;
        var n: usize = 0;
        while (n < 4) : (n += 1) vals[n] = fs.lengthPercent(ctx.arena) orelse break;
        if (n == 0) return null;
        var radii = zeroRadii();
        if (fs.eatIdent("round")) radii = parseRadii(ctx, &fs) orelse return null;
        result = .{ .inset = .{ .offsets = expand4(Numeric, vals[0..n]), .radii = radii } };
    } else if (eq(f.name, "circle")) {
        var r: v.ShapeRadiusT(S) = .closest_side;
        if (fs.eatIdent("closest-side")) r = .closest_side else if (fs.eatIdent("farthest-side")) r = .farthest_side else if (lpNonNeg(ctx, &fs)) |l| {
            r = .{ .lp = l };
        }
        var at: ?v.PositionT(S) = null;
        if (fs.eatIdent("at")) at = parsePosition(ctx, &fs) orelse return null;
        result = .{ .circle = .{ .r = r, .at = at } };
    } else if (eq(f.name, "ellipse")) {
        var rs: [2]v.ShapeRadiusT(S) = .{ .closest_side, .closest_side };
        var k: usize = 0;
        while (k < 2) : (k += 1) {
            if (fs.eatIdent("closest-side")) rs[k] = .closest_side else if (fs.eatIdent("farthest-side")) rs[k] = .farthest_side else if (lpNonNeg(ctx, &fs)) |l| {
                rs[k] = .{ .lp = l };
            } else break;
        }
        if (k == 1) return null;
        var at: ?v.PositionT(S) = null;
        if (fs.eatIdent("at")) at = parsePosition(ctx, &fs) orelse return null;
        result = .{ .ellipse = .{ .rx = rs[0], .ry = rs[1], .at = at } };
    } else if (eq(f.name, "polygon")) {
        var fill: v.FillRule = .nonzero;
        if (keyword(v.FillRule, &fs)) |fr| {
            fill = fr;
            if (!fs.eatComma()) return null;
        }
        var pts: std.ArrayList([2]Numeric) = .empty;
        while (true) {
            const x = fs.lengthPercent(ctx.arena) orelse return null;
            const y = fs.lengthPercent(ctx.arena) orelse return null;
            try pts.append(ctx.arena, .{ x, y });
            if (!fs.eatComma()) break;
        }
        result = .{ .polygon = .{ .fill = fill, .points = pts.items } };
    } else if (eq(f.name, "path")) {
        var fill: v.FillRule = .nonzero;
        if (keyword(v.FillRule, &fs)) |fr| {
            fill = fr;
            if (!fs.eatComma()) return null;
        }
        const d = fs.string() orelse return null;
        result = .{ .path = .{ .fill = fill, .d = d } };
    } else if (eq(f.name, "rect")) {
        var edges: [4]v.AutoOrLP(S) = undefined;
        for (0..4) |k| edges[k] = autoOrLPAny(ctx, &fs) orelse return null;
        var radii = zeroRadii();
        if (fs.eatIdent("round")) radii = parseRadii(ctx, &fs) orelse return null;
        result = .{ .rect = .{ .edges = edges, .radii = radii } };
    } else if (eq(f.name, "xywh")) {
        var vals: [4]Numeric = undefined;
        for (0..4) |k| vals[k] = (if (k < 2) fs.lengthPercent(ctx.arena) else lpNonNeg(ctx, &fs)) orelse return null;
        var radii = zeroRadii();
        if (fs.eatIdent("round")) radii = parseRadii(ctx, &fs) orelse return null;
        result = .{ .xywh = .{ .v = vals, .radii = radii } };
    } else return null;
    if (!fs.atEnd()) return null;
    s.i += 1;
    return result;
}

fn autoOrLPAny(ctx: Ctx, s: *Stream) ?v.AutoOrLP(S) {
    if (s.eatIdent("auto")) return .auto;
    if (s.lengthPercent(ctx.arena)) |l| return .{ .lp = l };
    return null;
}

// --- Easing

pub fn parseEasing(ctx: Ctx, s: *Stream) PE!?v.Easing {
    const a = ctx.arena;
    if (keyword(enum { linear, ease, ease_in, ease_out, ease_in_out, step_start, step_end }, s)) |k| return switch (k) {
        .linear => .linear,
        .ease => .ease,
        .ease_in => .ease_in,
        .ease_out => .ease_out,
        .ease_in_out => .ease_in_out,
        .step_start => .step_start,
        .step_end => .step_end,
    };
    if (s.function("cubic-bezier")) |fs| {
        var f = fs;
        var c: [4]f32 = undefined;
        for (0..4) |k| {
            if (k > 0 and !f.eatComma()) return null;
            c[k] = @floatCast(f.number(a) orelse return null);
        }
        if (!f.atEnd()) return null;
        if (c[0] < 0 or c[0] > 1 or c[2] < 0 or c[2] > 1) return null;
        return .{ .cubic_bezier = c };
    }
    if (s.function("steps")) |fs| {
        var f = fs;
        const n = f.integer(a) orelse return null;
        var pos: v.StepPosition = .end;
        if (f.eatComma()) pos = keyword(v.StepPosition, &f) orelse return null;
        if (!f.atEnd()) return null;
        if (n < 1 or (pos == .jump_none and n < 2)) return null;
        return .{ .steps = .{ .n = @intCast(@min(n, std.math.maxInt(i32))), .pos = pos } };
    }
    if (s.function("linear")) |fs| {
        var f = fs;
        var pts: std.ArrayList([2]f32) = .empty;
        var inputs: std.ArrayList(?f32) = .empty;
        while (true) {
            const out = f.number(a) orelse return null;
            var in1: ?f32 = null;
            var in2: ?f32 = null;
            if (f.numericOf(a, &.{.percent}, false)) |p| {
                in1 = @floatCast((p.fixed() orelse return null) / 100);
                if (f.numericOf(a, &.{.percent}, false)) |p2| in2 = @floatCast((p2.fixed() orelse return null) / 100);
            }
            try pts.append(a, .{ @floatCast(out), 0 });
            try inputs.append(a, in1);
            if (in2) |x| {
                try pts.append(a, .{ @floatCast(out), 0 });
                try inputs.append(a, x);
            }
            if (!f.eatComma()) break;
        }
        if (!f.atEnd() or pts.items.len < 2) return null;
        // Fill in missing inputs (first 0, last 1, monotonic, interpolate gaps).
        const n = pts.items.len;
        if (inputs.items[0] == null) inputs.items[0] = 0;
        if (inputs.items[n - 1] == null) inputs.items[n - 1] = 1;
        var maxv: f32 = inputs.items[0].?;
        for (inputs.items) |*x| if (x.*) |val| {
            if (val < maxv) x.* = maxv else maxv = val;
        };
        var i: usize = 0;
        while (i < n) {
            if (inputs.items[i] != null) {
                i += 1;
                continue;
            }
            var j = i;
            while (inputs.items[j] == null) j += 1;
            const lo = inputs.items[i - 1].?;
            const hi = inputs.items[j].?;
            for (i..j) |k| inputs.items[k] = lo + (hi - lo) * @as(f32, @floatFromInt(k - i + 1)) / @as(f32, @floatFromInt(j - i + 1));
            i = j;
        }
        for (pts.items, inputs.items) |*p, x| p[1] = x.?;
        return .{ .linear_fn = pts.items };
    }
    return null;
}

// --- Misc

fn parseCursor(ctx: Ctx, s: *Stream) PE!?v.Cursor {
    const Img = @typeInfo(@FieldType(v.Cursor, "images")).pointer.child;
    var images: std.ArrayList(Img) = .empty;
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

fn parseContain(s: *Stream) ?v.Contain {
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

fn parseImageSlice(ctx: Ctx, s: *Stream) ?v.BorderImageSlice {
    var r: v.BorderImageSlice = .{};
    var vals: [4]f32 = undefined;
    var pcts: [4]bool = undefined;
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

fn parseImageWidth(ctx: Ctx, s: *Stream) ?[4]v.NumOrLP(S) {
    var vals: [4]v.NumOrLP(S) = undefined;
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
    return expand4(v.NumOrLP(S), vals[0..n]);
}

fn parseImageOutset(ctx: Ctx, s: *Stream) ?[4]v.OutsetT(S) {
    var vals: [4]v.OutsetT(S) = undefined;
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
    return expand4(v.OutsetT(S), vals[0..n]);
}

// ----------------------------------------------------------------------
// Shorthands

fn put(out: *std.ArrayList(Declaration), a: Allocator, comptime id: Id, x: props.Spec(id)) !void {
    try out.append(a, .{ .id = id, .value = .{ .specified = try specA(a, id, x) } });
}

fn putSpec(out: *std.ArrayList(Declaration), a: Allocator, id: Id, x: Specified) !void {
    try out.append(a, .{ .id = id, .value = .{ .specified = x } });
}

/// Puts the initial value of each longhand (for omitted shorthand parts).
fn putInitial(out: *std.ArrayList(Declaration), a: Allocator, ids: []const Id) !void {
    for (ids) |id| try out.append(a, .{ .id = id, .value = .{ .wide = .initial } });
}

/// Parses a shorthand into longhand declarations. Returns false if invalid.
pub fn parseShorthand(ctx: Ctx, sh: props.Shorthand, items: []const CV, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    var s = Stream{ .items = items, .ua = ctx.ua };
    switch (sh) {
        .all => return false, // only CSS-wide keywords
        inline .margin, .padding, .inset, .margin_block, .margin_inline, .padding_block, .padding_inline, .inset_block, .inset_inline => |which| {
            const ids = comptime props.longhands(which);
            const opts: SizeOpts = switch (which) {
                .padding, .padding_block, .padding_inline => .{ .auto = false, .keywords = false },
                else => .{ .keywords = false, .negative = true },
            };
            var vals: [4]v.Size = undefined;
            var n: usize = 0;
            while (n < ids.len) : (n += 1) vals[n] = parseSize(ctx, &s, opts) orelse break;
            if (n == 0 or !s.atEnd()) return false;
            if (ids.len == 4) {
                const e = expand4(v.Size, vals[0..n]);
                inline for (ids, 0..) |id, k| try put(out, a, id, e[k]);
            } else {
                const second = if (n > 1) vals[1] else vals[0];
                try put(out, a, ids[0], vals[0]);
                try put(out, a, ids[1], second);
            }
            return true;
        },
        inline .border_width, .border_block_width, .border_inline_width => |which| {
            const ids = comptime props.longhands(which);
            var vals: [4]Numeric = undefined;
            var n: usize = 0;
            while (n < ids.len) : (n += 1) vals[n] = borderWidth(ctx, &s) orelse break;
            if (n == 0 or !s.atEnd()) return false;
            if (ids.len == 4) {
                const e = expand4(Numeric, vals[0..n]);
                inline for (ids, 0..) |id, k| try put(out, a, id, e[k]);
            } else {
                inline for (ids, 0..) |id, k| try put(out, a, id, if (n > 1) vals[k] else vals[0]);
            }
            return true;
        },
        inline .border_style, .border_block_style, .border_inline_style => |which| {
            const ids = comptime props.longhands(which);
            var vals: [4]v.BorderStyle = undefined;
            var n: usize = 0;
            while (n < ids.len) : (n += 1) vals[n] = keyword(v.BorderStyle, &s) orelse break;
            if (n == 0 or !s.atEnd()) return false;
            if (ids.len == 4) {
                const e = expand4(v.BorderStyle, vals[0..n]);
                inline for (ids, 0..) |id, k| try put(out, a, id, e[k]);
            } else {
                inline for (ids, 0..) |id, k| try put(out, a, id, if (n > 1) vals[k] else vals[0]);
            }
            return true;
        },
        inline .border_color, .border_block_color, .border_inline_color => |which| {
            const ids = comptime props.longhands(which);
            var vals: [4]color.Spec = undefined;
            var n: usize = 0;
            while (n < ids.len) : (n += 1) vals[n] = parseColor(ctx, &s) orelse break;
            if (n == 0 or !s.atEnd()) return false;
            if (ids.len == 4) {
                const e = expand4(color.Spec, vals[0..n]);
                inline for (ids, 0..) |id, k| try put(out, a, id, e[k]);
            } else {
                inline for (ids, 0..) |id, k| try put(out, a, id, if (n > 1) vals[k] else vals[0]);
            }
            return true;
        },
        inline .border, .border_top, .border_right, .border_bottom, .border_left, .border_block, .border_inline, .border_block_start, .border_block_end, .border_inline_start, .border_inline_end, .outline, .column_rule => |which| {
            var w: ?Numeric = null;
            var st: ?v.BorderStyle = null;
            var ost: ?v.OutlineStyle = null;
            var c: ?color.Spec = null;
            while (!s.atEnd()) {
                if (w == null) if (borderWidth(ctx, &s)) |x| {
                    w = x;
                    continue;
                };
                if (which == .outline) {
                    if (ost == null) if (keyword(v.OutlineStyle, &s)) |x| {
                        ost = x;
                        continue;
                    };
                } else if (st == null) if (keyword(v.BorderStyle, &s)) |x| {
                    st = x;
                    continue;
                };
                if (c == null) if (parseColor(ctx, &s)) |x| {
                    c = x;
                    continue;
                };
                return false;
            }
            if (w == null and st == null and ost == null and c == null) return false;
            const width = w orelse Numeric.px(3);
            const style_ = st orelse .none;
            const col: color.Spec = c orelse .current;
            switch (which) {
                .outline => {
                    try put(out, a, .outline_width, width);
                    try put(out, a, .outline_style, ost orelse .none);
                    try put(out, a, .outline_color, col);
                },
                .column_rule => {
                    try put(out, a, .column_rule_width, width);
                    try put(out, a, .column_rule_style, style_);
                    try put(out, a, .column_rule_color, col);
                },
                else => {
                    const sides: []const v.Side = switch (which) {
                        .border => &.{ .top, .right, .bottom, .left },
                        .border_top, .border_block_start => &.{.top},
                        .border_right, .border_inline_end => &.{.right},
                        .border_bottom, .border_block_end => &.{.bottom},
                        .border_left, .border_inline_start => &.{.left},
                        .border_block => &.{ .top, .bottom },
                        .border_inline => &.{ .left, .right },
                        else => unreachable,
                    };
                    for (sides) |side| switch (side) {
                        inline else => |sd| {
                            try put(out, a, @field(Id, "border_" ++ @tagName(sd) ++ "_width"), width);
                            try put(out, a, @field(Id, "border_" ++ @tagName(sd) ++ "_style"), style_);
                            try put(out, a, @field(Id, "border_" ++ @tagName(sd) ++ "_color"), col);
                        },
                    };
                    if (which == .border) try putInitial(out, a, &.{ .border_image_source, .border_image_slice, .border_image_width, .border_image_outset, .border_image_repeat });
                },
            }
            return true;
        },
        .border_radius => {
            const r = parseRadii(ctx, &s) orelse return false;
            if (!s.atEnd()) return false;
            try put(out, a, .border_top_left_radius, r[0]);
            try put(out, a, .border_top_right_radius, r[1]);
            try put(out, a, .border_bottom_right_radius, r[2]);
            try put(out, a, .border_bottom_left_radius, r[3]);
            return true;
        },
        .border_image => {
            var src: ?v.SpecImage = null;
            var slice: ?v.BorderImageSlice = null;
            var width: ?[4]v.NumOrLP(S) = null;
            var outset: ?[4]v.OutsetT(S) = null;
            var rep: ?[2]v.ImageRepeat = null;
            while (!s.atEnd()) {
                if (src == null) {
                    if (s.eatIdent("none")) {
                        src = .none;
                        continue;
                    }
                    if (try parseImage(ctx, &s)) |img| {
                        src = img;
                        continue;
                    }
                }
                if (slice == null) if (parseImageSlice(ctx, &s)) |x| {
                    slice = x;
                    if (s.eatDelim('/')) {
                        if (parseImageWidth(ctx, &s)) |wv| width = wv;
                        if (s.eatDelim('/')) {
                            outset = parseImageOutset(ctx, &s) orelse return false;
                        } else if (width == null) return false;
                    }
                    continue;
                };
                if (rep == null) if (keyword(v.ImageRepeat, &s)) |r1| {
                    const r2 = keyword(v.ImageRepeat, &s) orelse r1;
                    rep = .{ r1, r2 };
                    continue;
                };
                return false;
            }
            if (src) |x| try put(out, a, .border_image_source, x) else try putInitial(out, a, &.{.border_image_source});
            if (slice) |x| try put(out, a, .border_image_slice, x) else try putInitial(out, a, &.{.border_image_slice});
            if (width) |x| try put(out, a, .border_image_width, x) else try putInitial(out, a, &.{.border_image_width});
            if (outset) |x| try put(out, a, .border_image_outset, x) else try putInitial(out, a, &.{.border_image_outset});
            if (rep) |x| try put(out, a, .border_image_repeat, x) else try putInitial(out, a, &.{.border_image_repeat});
            return true;
        },
        .background_position => {
            var xs: std.ArrayList(v.PosComponentT(S)) = .empty;
            var ys: std.ArrayList(v.PosComponentT(S)) = .empty;
            while (true) {
                const p = parsePosition(ctx, &s) orelse return false;
                try xs.append(a, p.x);
                try ys.append(a, p.y);
                if (!s.eatComma()) break;
            }
            if (!s.atEnd()) return false;
            try put(out, a, .background_position_x, xs.items);
            try put(out, a, .background_position_y, ys.items);
            return true;
        },
        .background, .mask => return parseBackground(ctx, &s, out, sh == .mask),
        .font => return parseFont(ctx, &s, out),
        .font_variant => {
            if (s.eatIdent("normal") or s.eatIdent("none")) {
                if (!s.atEnd()) return false;
                const none = items.len > 0 and parser.trimWs(items)[0].isIdent("none");
                try putInitial(out, a, &.{ .font_variant_caps, .font_variant_numeric });
                if (none) try put(out, a, .font_variant_ligatures, .{ .none = true }) else try putInitial(out, a, &.{.font_variant_ligatures});
                return true;
            }
            var caps: ?v.FontVariantCaps = null;
            var num: v.FontVariantNumeric = .{};
            var lig: v.FontVariantLigatures = .{};
            while (!s.atEnd()) {
                if (caps == null) if (keyword(v.FontVariantCaps, &s)) |c| {
                    caps = c;
                    continue;
                };
                const m = s.mark();
                const n = s.ident() orelse return false;
                s.reset(m);
                var one = Stream{ .items = s.items[s.i .. s.i + 1] };
                if (parseVariantNumeric(&one)) |x| {
                    num = @bitCast(@as(u16, @bitCast(num)) | @as(u16, @bitCast(x)));
                    s.i += 1;
                    continue;
                }
                one = Stream{ .items = s.items[s.i .. s.i + 1] };
                if (parseVariantLigatures(&one)) |x| {
                    if (x.common != null) lig.common = x.common;
                    if (x.discretionary != null) lig.discretionary = x.discretionary;
                    if (x.historical != null) lig.historical = x.historical;
                    if (x.contextual != null) lig.contextual = x.contextual;
                    s.i += 1;
                    continue;
                }
                // East asian / position / alternates keywords are accepted and ignored.
                const ignored = [_][]const u8{ "sub", "super", "jis78", "jis83", "jis90", "jis04", "simplified", "traditional", "full-width", "proportional-width", "ruby", "historical-forms" };
                var ok = false;
                for (ignored) |ig| if (std.ascii.eqlIgnoreCase(n, ig)) {
                    ok = true;
                };
                if (!ok) return false;
                s.i += 1;
            }
            try put(out, a, .font_variant_caps, caps orelse .normal);
            try put(out, a, .font_variant_numeric, num);
            try put(out, a, .font_variant_ligatures, lig);
            return true;
        },
        .font_synthesis => {
            var w: v.AutoNone = .none;
            var st: v.AutoNone = .none;
            var sc: v.AutoNone = .none;
            if (s.eatIdent("none")) {} else {
                var any = false;
                while (s.ident()) |n| {
                    if (std.ascii.eqlIgnoreCase(n, "weight") and w == .none) w = .auto else if (std.ascii.eqlIgnoreCase(n, "style") and st == .none) st = .auto else if (std.ascii.eqlIgnoreCase(n, "small-caps") and sc == .none) sc = .auto else if (std.ascii.eqlIgnoreCase(n, "position")) {} else return false;
                    any = true;
                }
                if (!any) return false;
            }
            if (!s.atEnd()) return false;
            try put(out, a, .font_synthesis_weight, w);
            try put(out, a, .font_synthesis_style, st);
            try put(out, a, .font_synthesis_small_caps, sc);
            return true;
        },
        .list_style => {
            var pos: ?v.ListStylePosition = null;
            var img: ?v.SpecImage = null;
            var typ: ?v.ListStyleType = null;
            var nones: usize = 0;
            while (!s.atEnd()) {
                if (s.eatIdent("none")) {
                    nones += 1;
                    continue;
                }
                if (pos == null) if (keyword(v.ListStylePosition, &s)) |p| {
                    pos = p;
                    continue;
                };
                if (img == null) if (try parseImage(ctx, &s)) |im| {
                    img = im;
                    continue;
                };
                if (typ == null) if (parseListStyleType(&s)) |t| {
                    typ = t;
                    continue;
                };
                return false;
            }
            // `none` sets whichever of image/type is not otherwise given.
            if (nones > 2) return false;
            if (nones == 2 and (img != null or typ != null)) return false;
            if (nones >= 1) {
                if (img == null) img = .none else if (typ == null) typ = .{ .keyword = .none } else return false;
                if (nones == 2 and typ == null) typ = .{ .keyword = .none };
            }
            if (nones == 1 and img != null and typ == null and img.? == .none) {
                // `list-style: none` alone: both type and image are none.
                typ = .{ .keyword = .none };
            }
            try put(out, a, .list_style_position, pos orelse .outside);
            try put(out, a, .list_style_image, img orelse .none);
            try put(out, a, .list_style_type, typ orelse v.ListStyleType.disc);
            return true;
        },
        .flex => {
            if (s.eatIdent("none")) {
                if (!s.atEnd()) return false;
                try put(out, a, .flex_grow, numVal(0));
                try put(out, a, .flex_shrink, numVal(0));
                try put(out, a, .flex_basis, .auto);
                return true;
            }
            var grow: ?Numeric = null;
            var shrink: ?Numeric = null;
            var basis: ?v.Size = null;
            while (!s.atEnd()) {
                if (grow == null) if (numberNonNeg(ctx, &s)) |g| {
                    grow = g;
                    shrink = numberNonNeg(ctx, &s);
                    continue;
                };
                if (basis == null) if (parseSize(ctx, &s, .{ .content = true })) |b| {
                    basis = b;
                    continue;
                };
                return false;
            }
            if (grow == null and basis == null) return false;
            try put(out, a, .flex_grow, grow orelse numVal(1));
            try put(out, a, .flex_shrink, shrink orelse numVal(1));
            try put(out, a, .flex_basis, basis orelse .{ .lp = .{ .dim = .{ .value = 0, .unit = .percent } } });
            return true;
        },
        .flex_flow => {
            var dir: ?v.FlexDirection = null;
            var wrap: ?v.FlexWrap = null;
            while (!s.atEnd()) {
                if (dir == null) if (keyword(v.FlexDirection, &s)) |d| {
                    dir = d;
                    continue;
                };
                if (wrap == null) if (keyword(v.FlexWrap, &s)) |w| {
                    wrap = w;
                    continue;
                };
                return false;
            }
            if (dir == null and wrap == null) return false;
            try put(out, a, .flex_direction, dir orelse .row);
            try put(out, a, .flex_wrap, wrap orelse .nowrap);
            return true;
        },
        .gap, .grid_gap => {
            const r = try parseLonghand(ctx, .row_gap, &s) orelse return false;
            const c = if (s.atEnd()) r else (try parseLonghand(ctx, .row_gap, &s) orelse return false);
            if (!s.atEnd()) return false;
            try putSpec(out, a, .row_gap, r);
            try put(out, a, .column_gap, c.row_gap);
            return true;
        },
        .grid_row_gap, .grid_column_gap => {
            const r = try parseLonghand(ctx, .row_gap, &s) orelse return false;
            if (!s.atEnd()) return false;
            if (sh == .grid_row_gap) try putSpec(out, a, .row_gap, r) else try put(out, a, .column_gap, r.row_gap);
            return true;
        },
        inline .place_content, .place_items, .place_self => |which| {
            const ids = comptime props.longhands(which);
            const first = parseAlign(&s, ids[0]) orelse return false;
            var second: v.Align = first;
            if (!s.atEnd()) {
                second = parseAlign(&s, ids[1]) orelse return false;
            } else {
                // A single value applies to both, but `baseline` maps to `start` for justify-content.
                if (which == .place_content and (first.kw == .baseline or first.kw == .last_baseline)) second = .{ .kw = .start };
                if ((first.kw == .left or first.kw == .right)) return false;
            }
            if (!s.atEnd()) return false;
            try put(out, a, ids[0], first);
            try put(out, a, ids[1], second);
            return true;
        },
        .grid_template => return parseGridTemplate(ctx, &s, out, false),
        .grid => {
            const m = s.mark();
            const start = out.items.len;
            if (try parseGridTemplate(ctx, &s, out, true)) {
                try putInitial(out, a, &.{ .grid_auto_rows, .grid_auto_columns, .grid_auto_flow });
                return true;
            }
            out.shrinkRetainingCapacity(start);
            s.reset(m);
            return parseGridAutoForm(ctx, &s, out);
        },
        inline .grid_row, .grid_column => |which| {
            const ids = comptime props.longhands(which);
            const first = parseGridLine(ctx, &s) orelse return false;
            var second: v.GridLine = if (first.name != null and first.int == 0 and !first.span) first else .{};
            if (s.eatDelim('/')) second = parseGridLine(ctx, &s) orelse return false;
            if (!s.atEnd()) return false;
            try put(out, a, ids[0], first);
            try put(out, a, ids[1], second);
            return true;
        },
        .grid_area => {
            var lines: [4]v.GridLine = undefined;
            var n: usize = 0;
            while (n < 4) {
                lines[n] = parseGridLine(ctx, &s) orelse return false;
                n += 1;
                if (!s.eatDelim('/')) break;
            }
            if (!s.atEnd()) return false;
            const custom = struct {
                fn f(l: v.GridLine) v.GridLine {
                    return if (l.name != null and l.int == 0 and !l.span) l else .{};
                }
            }.f;
            if (n < 2) lines[1] = custom(lines[0]);
            if (n < 3) lines[2] = custom(lines[0]);
            if (n < 4) lines[3] = custom(lines[1]);
            try put(out, a, .grid_row_start, lines[0]);
            try put(out, a, .grid_column_start, lines[1]);
            try put(out, a, .grid_row_end, lines[2]);
            try put(out, a, .grid_column_end, lines[3]);
            return true;
        },
        .columns => {
            var width: props.Spec(.column_width) = null;
            var cnt: props.Spec(.column_count) = null;
            var autos: usize = 0;
            var have_w = false;
            var have_c = false;
            while (!s.atEnd()) {
                if (s.eatIdent("auto")) {
                    autos += 1;
                    continue;
                }
                if (!have_w) if (lengthNonNeg(ctx, &s)) |l| {
                    width = l;
                    have_w = true;
                    continue;
                };
                if (!have_c) if (s.integer(a)) |n| {
                    if (n < 1) return false;
                    cnt = @as(i32, @intCast(@min(n, 1000)));
                    have_c = true;
                    continue;
                };
                return false;
            }
            if (autos + @intFromBool(have_w) + @intFromBool(have_c) == 0 or autos + @intFromBool(have_w) + @intFromBool(have_c) > 2) return false;
            try put(out, a, .column_width, width);
            try put(out, a, .column_count, cnt);
            return true;
        },
        .overflow => {
            const x = try parseLonghand(ctx, .overflow_x, &s) orelse return false;
            const y = if (s.atEnd()) x.overflow_x else ((try parseLonghand(ctx, .overflow_x, &s) orelse return false).overflow_x);
            if (!s.atEnd()) return false;
            try putSpec(out, a, .overflow_x, x);
            try put(out, a, .overflow_y, y);
            return true;
        },
        .text_decoration => {
            var line: ?v.TextDecorationLine = null;
            var st: ?v.TextDecorationStyle = null;
            var c: ?color.Spec = null;
            var th: ?v.ThicknessT(S) = null;
            while (!s.atEnd()) {
                if (line == null) if (parseDecorationLine(&s)) |l| {
                    line = l;
                    continue;
                };
                if (st == null) if (keyword(v.TextDecorationStyle, &s)) |x| {
                    st = x;
                    continue;
                };
                if (th == null) {
                    if (s.eatIdent("from-font")) {
                        th = .from_font;
                        continue;
                    }
                    if (s.eatIdent("auto")) {
                        th = .auto;
                        continue;
                    }
                    if (s.lengthPercent(a)) |l| {
                        th = .{ .lp = l };
                        continue;
                    }
                }
                if (c == null) if (parseColor(ctx, &s)) |x| {
                    c = x;
                    continue;
                };
                return false;
            }
            try put(out, a, .text_decoration_line, line orelse .{});
            try put(out, a, .text_decoration_style, st orelse .solid);
            try put(out, a, .text_decoration_color, c orelse .current);
            try put(out, a, .text_decoration_thickness, th orelse .auto);
            return true;
        },
        .white_space => {
            const map = [_]struct { []const u8, v.WhiteSpaceCollapse, v.TextWrapMode }{
                .{ "normal", .collapse, .wrap },          .{ "pre", .preserve, .nowrap },          .{ "nowrap", .collapse, .nowrap },
                .{ "pre-wrap", .preserve, .wrap },        .{ "pre-line", .preserve_breaks, .wrap }, .{ "break-spaces", .break_spaces, .wrap },
            };
            for (map) |e| if (s.eatIdent(e[0])) {
                if (!s.atEnd()) return false;
                try put(out, a, .white_space_collapse, e[1]);
                try put(out, a, .text_wrap_mode, e[2]);
                return true;
            };
            var coll: ?v.WhiteSpaceCollapse = null;
            var mode: ?v.TextWrapMode = null;
            while (!s.atEnd()) {
                if (coll == null) if (keyword(v.WhiteSpaceCollapse, &s)) |x| {
                    coll = x;
                    continue;
                };
                if (mode == null) if (keyword(v.TextWrapMode, &s)) |x| {
                    mode = x;
                    continue;
                };
                return false;
            }
            if (coll == null and mode == null) return false;
            try put(out, a, .white_space_collapse, coll orelse .collapse);
            try put(out, a, .text_wrap_mode, mode orelse .wrap);
            return true;
        },
        .text_wrap => {
            var mode: ?v.TextWrapMode = null;
            var st: ?v.TextWrapStyle = null;
            while (!s.atEnd()) {
                if (mode == null) if (keyword(v.TextWrapMode, &s)) |x| {
                    mode = x;
                    continue;
                };
                if (st == null) if (keyword(v.TextWrapStyle, &s)) |x| {
                    st = x;
                    continue;
                };
                return false;
            }
            if (mode == null and st == null) return false;
            try put(out, a, .text_wrap_mode, mode orelse .wrap);
            try put(out, a, .text_wrap_style, st orelse .auto);
            return true;
        },
        .transition => return parseTransition(ctx, &s, out),
        .animation => return parseAnimation(ctx, &s, out),
        .container => {
            const names = try parseLonghand(ctx, .container_name, &s) orelse return false;
            var typ: v.ContainerType = .normal;
            if (s.eatDelim('/')) typ = keyword(v.ContainerType, &s) orelse return false;
            if (!s.atEnd()) return false;
            try putSpec(out, a, .container_name, names);
            try put(out, a, .container_type, typ);
            return true;
        },
        .contain_intrinsic_size => {
            const w = try parseLonghand(ctx, .contain_intrinsic_width, &s) orelse return false;
            if (s.atEnd()) {
                try putSpec(out, a, .contain_intrinsic_width, w);
                try putSpec(out, a, .contain_intrinsic_height, switch (w.contain_intrinsic_width) {
                    .none => .{ .contain_intrinsic_height = .none },
                    .auto_none => .{ .contain_intrinsic_height = .auto_none },
                    .length => |l| .{ .contain_intrinsic_height = .{ .length = l } },
                    .auto_length => |l| .{ .contain_intrinsic_height = .{ .auto_length = l } },
                });
                return true;
            }
            const h = try parseLonghand(ctx, .contain_intrinsic_height, &s) orelse return false;
            if (!s.atEnd()) return false;
            try putSpec(out, a, .contain_intrinsic_width, w);
            try putSpec(out, a, .contain_intrinsic_height, h);
            return true;
        },
        .text_box => {
            if (s.eatIdent("normal")) {
                if (!s.atEnd()) return false;
                try put(out, a, .text_box_trim, .none);
                try put(out, a, .text_box_edge, .{});
                return true;
            }
            var trim: ?v.TextBoxTrim = null;
            var edge: ?v.TextBoxEdge = null;
            while (!s.atEnd()) {
                if (trim == null) if (keyword(v.TextBoxTrim, &s)) |t| {
                    trim = t;
                    continue;
                };
                if (edge == null) if (parseTextBoxEdge(&s)) |e| {
                    edge = e;
                    continue;
                };
                return false;
            }
            if (trim == null and edge == null) return false;
            try put(out, a, .text_box_trim, trim orelse .trim_both);
            try put(out, a, .text_box_edge, edge orelse .{});
            return true;
        },
        .word_wrap => {
            const x = try parseLonghand(ctx, .overflow_wrap, &s) orelse return false;
            if (!s.atEnd()) return false;
            try putSpec(out, a, .overflow_wrap, x);
            return true;
        },
    }
}

fn numVal(x: f64) Numeric {
    return .{ .dim = .{ .value = x, .unit = .number } };
}

fn parseBackground(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration), mask: bool) PE!bool {
    const a = ctx.arena;
    var images: std.ArrayList(v.SpecImage) = .empty;
    var pos_x: std.ArrayList(v.PosComponentT(S)) = .empty;
    var pos_y: std.ArrayList(v.PosComponentT(S)) = .empty;
    var positions: std.ArrayList(v.PositionT(S)) = .empty;
    var sizes: std.ArrayList(v.BgSizeT(S)) = .empty;
    var repeats: std.ArrayList([2]v.RepeatStyle) = .empty;
    var origins: std.ArrayList(v.BoxEdge) = .empty;
    var clips: std.ArrayList(v.BoxEdge) = .empty;
    var attachments: std.ArrayList(v.Attachment) = .empty;
    var modes: std.ArrayList(v.MaskMode) = .empty;
    var composites: std.ArrayList(v.CompositeOp) = .empty;
    var bg_color: ?color.Spec = null;
    while (true) {
        var img: ?v.SpecImage = null;
        var pos: ?v.PositionT(S) = null;
        var size: ?v.BgSizeT(S) = null;
        var rep: ?[2]v.RepeatStyle = null;
        var att: ?v.Attachment = null;
        var box1: ?v.BoxEdge = null;
        var box2: ?v.BoxEdge = null;
        var mode: ?v.MaskMode = null;
        var comp: ?v.CompositeOp = null;
        var col: ?color.Spec = null;
        while (true) {
            const p = s.peek() orelse break;
            if (p == .token and p.token == .comma) break;
            if (img == null) {
                if (s.eatIdent("none")) {
                    img = .none;
                    continue;
                }
                if (try parseImage(ctx, s)) |x| {
                    img = x;
                    continue;
                }
            }
            if (pos == null) if (parsePosition(ctx, s)) |x| {
                pos = x;
                if (s.eatDelim('/')) size = parseBgSize(ctx, s) orelse return false;
                continue;
            };
            if (rep == null) if (parseRepeat(s)) |x| {
                rep = x;
                continue;
            };
            if (!mask and att == null) if (keyword(v.Attachment, s)) |x| {
                att = x;
                continue;
            };
            if (box1 == null or box2 == null) if (keyword(v.BoxEdge, s)) |x| {
                if (x == .margin_box or (!mask and (x == .fill_box or x == .stroke_box or x == .view_box or x == .no_clip))) return false;
                if (box1 == null) box1 = x else box2 = x;
                continue;
            };
            if (mask) {
                if (mode == null) if (keyword(v.MaskMode, s)) |x| {
                    mode = x;
                    continue;
                };
                if (comp == null) if (keyword(v.CompositeOp, s)) |x| {
                    comp = x;
                    continue;
                };
            } else if (col == null) if (parseColor(ctx, s)) |x| {
                col = x;
                continue;
            };
            return false;
        }
        const last = !s.eatComma();
        if (col != null and !last) return false;
        if (col) |c| bg_color = c;
        try images.append(a, img orelse .none);
        const ps = pos orelse v.PositionT(S){ .x = .{ .edge = .left, .offset = pctNum(0) }, .y = .{ .edge = .top, .offset = pctNum(0) } };
        try pos_x.append(a, ps.x);
        try pos_y.append(a, ps.y);
        try positions.append(a, ps);
        try sizes.append(a, size orelse .{ .explicit = .{ .auto, .auto } });
        try repeats.append(a, rep orelse .{ .repeat, .repeat });
        try attachments.append(a, att orelse .scroll);
        const default_box: v.BoxEdge = if (mask) .border_box else .padding_box;
        try origins.append(a, box1 orelse default_box);
        try clips.append(a, box2 orelse (box1 orelse .border_box));
        try modes.append(a, mode orelse .match_source);
        try composites.append(a, comp orelse .add);
        if (last) break;
    }
    if (!s.atEnd()) return false;
    if (mask) {
        try put(out, a, .mask_image, images.items);
        try put(out, a, .mask_mode, modes.items);
        try put(out, a, .mask_repeat, repeats.items);
        try put(out, a, .mask_position, positions.items);
        try put(out, a, .mask_clip, clips.items);
        try put(out, a, .mask_origin, origins.items);
        try put(out, a, .mask_size, sizes.items);
        try put(out, a, .mask_composite, composites.items);
    } else {
        try put(out, a, .background_color, bg_color orelse .{ .color = color.CssColor.transparent });
        try put(out, a, .background_image, images.items);
        try put(out, a, .background_position_x, pos_x.items);
        try put(out, a, .background_position_y, pos_y.items);
        try put(out, a, .background_size, sizes.items);
        try put(out, a, .background_repeat, repeats.items);
        try put(out, a, .background_origin, origins.items);
        try put(out, a, .background_clip, clips.items);
        try put(out, a, .background_attachment, attachments.items);
    }
    return true;
}

fn parseFont(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    const sys = [_][]const u8{ "caption", "icon", "menu", "message-box", "small-caption", "status-bar" };
    for (sys) |k| if (s.eatIdent(k)) {
        if (!s.atEnd()) return false;
        // System fonts as Edge on Windows reports them: menu, status-bar and
        // small-caption are Segoe UI 12px; caption, icon and message-box
        // fall back to Arial 16px.
        const segoe = std.mem.eql(u8, k, "menu") or std.mem.eql(u8, k, "status-bar") or std.mem.eql(u8, k, "small-caption");
        try put(out, a, .font_family, try a.dupe([]const u8, &.{if (segoe) "Segoe UI" else "Arial"}));
        try put(out, a, .font_size, .{ .length = Numeric.px(if (segoe) 12 else 16) });
        try putInitial(out, a, &.{ .font_weight, .font_style, .font_stretch, .line_height, .font_variant_caps, .font_variant_numeric, .font_variant_ligatures, .font_feature_settings, .font_variation_settings, .font_kerning, .font_optical_sizing, .font_size_adjust });
        return true;
    };
    if (s.ua and s.eatIdent("-webkit-small-control")) {
        if (!s.atEnd()) return false;
        try put(out, a, .font_family, try a.dupe([]const u8, &.{"Arial"}));
        try put(out, a, .font_size, .small_control);
        try putInitial(out, a, &.{ .font_weight, .font_style, .font_stretch, .line_height, .font_variant_caps, .font_variant_numeric, .font_variant_ligatures, .font_feature_settings, .font_variation_settings, .font_kerning, .font_optical_sizing, .font_size_adjust });
        return true;
    }
    var style_: ?v.FontStyle = null;
    var weight: ?v.FontWeight = null;
    var caps: ?v.FontVariantCaps = null;
    var stretch: ?f32 = null;
    var normals: usize = 0;
    var size: ?v.FontSize = null;
    var k: usize = 0;
    while (k < 5) : (k += 1) {
        if (s.eatIdent("normal")) {
            normals += 1;
            continue;
        }
        if (style_ == null) if (parseFontStyle(ctx, s)) |x| {
            style_ = x;
            continue;
        };
        if (weight == null) {
            const m = s.mark();
            if (parseFontWeight(ctx, s)) |x| {
                // A bare number might be a weight; sizes need units.
                weight = x;
                continue;
            }
            s.reset(m);
        }
        if (caps == null) {
            if (s.eatIdent("small-caps")) {
                caps = .small_caps;
                continue;
            }
        }
        if (stretch == null) {
            const m = s.mark();
            if (s.peek()) |p| if (p == .token and p.token == .ident) if (parseFontStretch(ctx, s)) |x| {
                stretch = x;
                continue;
            };
            s.reset(m);
        }
        break;
    }
    size = parseFontSize(ctx, s) orelse return false;
    var lh: ?v.LineHeight = null;
    if (s.eatDelim('/')) lh = parseLineHeight(ctx, s) orelse return false;
    const fam = try parseFontFamily(ctx, s) orelse return false;
    if (!s.atEnd()) return false;
    try put(out, a, .font_style, style_ orelse .{});
    try put(out, a, .font_weight, weight orelse .{ .absolute = 400 });
    try put(out, a, .font_variant_caps, caps orelse .normal);
    try put(out, a, .font_stretch, stretch orelse 100);
    try put(out, a, .font_size, size.?);
    try put(out, a, .line_height, lh orelse .normal);
    try put(out, a, .font_family, fam);
    try putInitial(out, a, &.{ .font_variant_numeric, .font_variant_ligatures, .font_feature_settings, .font_variation_settings, .font_kerning, .font_optical_sizing, .font_size_adjust });
    return true;
}

/// grid-template: none | <rows> / <columns> | [<line-names>? <string> <track-size>? <line-names>?]+ [/ <explicit-track-list>]?
fn parseGridTemplate(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration), in_grid: bool) PE!bool {
    const a = ctx.arena;
    _ = in_grid;
    if (s.eatIdent("none")) {
        if (!s.atEnd()) return false;
        try put(out, a, .grid_template_rows, .none);
        try put(out, a, .grid_template_columns, .none);
        try put(out, a, .grid_template_areas, null);
        return true;
    }
    // Find a top-level '/'.
    var slash: ?usize = null;
    for (s.items[s.i..], s.i..) |cv, idx| if (cv.isDelim('/')) {
        slash = idx;
        break;
    };
    const rows_items = s.items[s.i .. slash orelse s.items.len];
    // Areas form: contains strings.
    var has_string = false;
    for (rows_items) |cv| if (cv == .token and cv.token == .string) {
        has_string = true;
    };
    if (has_string) {
        var rs = Stream{ .items = rows_items, .ua = s.ua };
        var strings: std.ArrayList(CV) = .empty;
        var entries: std.ArrayList(v.TrackEntryT(S)) = .empty;
        var pending_names: ?[]const []const u8 = null;
        while (!rs.atEnd()) {
            if (try parseLineNames(ctx, &rs)) |n| {
                if (pending_names) |pn| {
                    // Adjacent name lists merge.
                    pending_names = try std.mem.concat(a, []const u8, &.{ pn, n });
                } else pending_names = n;
                continue;
            }
            const p = rs.peek().?;
            if (!(p == .token and p.token == .string)) return false;
            rs.i += 1;
            try strings.append(a, p);
            if (pending_names) |pn| try entries.append(a, .{ .names = pn });
            pending_names = null;
            const ts = parseTrackSize(ctx, &rs) orelse v.TrackSizeT(S){ .breadth = .auto };
            try entries.append(a, .{ .size = ts });
        }
        if (pending_names) |pn| try entries.append(a, .{ .names = pn });
        var as = Stream{ .items = strings.items };
        const areas = try parseAreas(ctx, &as) orelse return false;
        var cols: v.TrackListT(S) = .none;
        if (slash) |sl| {
            var cs = Stream{ .items = s.items[sl + 1 ..], .ua = s.ua };
            cols = try parseTrackList(ctx, &cs) orelse return false;
            if (cols != .list) return false;
            // No auto-repeat allowed here.
            for (cols.list) |e| if (e == .repeat and e.repeat.count <= 0) return false;
        }
        s.i = s.items.len;
        try put(out, a, .grid_template_rows, .{ .list = entries.items });
        try put(out, a, .grid_template_columns, cols);
        try put(out, a, .grid_template_areas, areas);
        return true;
    }
    const sl = slash orelse return false;
    var rs = Stream{ .items = rows_items, .ua = s.ua };
    const rows = try parseTrackList(ctx, &rs) orelse return false;
    if (!rs.atEnd()) return false;
    var cs = Stream{ .items = s.items[sl + 1 ..], .ua = s.ua };
    const cols = try parseTrackList(ctx, &cs) orelse return false;
    if (!cs.atEnd()) return false;
    s.i = s.items.len;
    try put(out, a, .grid_template_rows, rows);
    try put(out, a, .grid_template_columns, cols);
    try put(out, a, .grid_template_areas, null);
    return true;
}

/// grid: <rows> / [auto-flow && dense?] <auto-columns>? | [auto-flow && dense?] <auto-rows>? / <columns>
fn parseGridAutoForm(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    var slash: ?usize = null;
    for (s.items[s.i..], s.i..) |cv, idx| if (cv.isDelim('/')) {
        slash = idx;
        break;
    };
    const sl = slash orelse return false;
    const left = s.items[s.i..sl];
    const right = s.items[sl + 1 ..];
    const hasAutoFlow = struct {
        fn f(items: []const CV) bool {
            for (items) |cv| if (cv.isIdent("auto-flow")) return true;
            return false;
        }
    }.f;
    var flow: v.GridAutoFlow = .{};
    var auto_tracks: []const v.TrackSizeT(S) = &.{};
    const auto_side = if (hasAutoFlow(left)) left else if (hasAutoFlow(right)) right else return false;
    var as = Stream{ .items = auto_side, .ua = s.ua };
    var saw_flow = false;
    var list: std.ArrayList(v.TrackSizeT(S)) = .empty;
    while (!as.atEnd()) {
        if (!saw_flow and as.eatIdent("auto-flow")) {
            saw_flow = true;
            continue;
        }
        if (!flow.dense and as.eatIdent("dense")) {
            flow.dense = true;
            continue;
        }
        try list.append(a, parseTrackSize(ctx, &as) orelse return false);
    }
    auto_tracks = list.items;
    if (auto_tracks.len == 0) auto_tracks = try a.dupe(v.TrackSizeT(S), &.{.{ .breadth = .auto }});
    var ts = Stream{ .items = if (auto_side.ptr == left.ptr) right else left, .ua = s.ua };
    const tl = try parseTrackList(ctx, &ts) orelse return false;
    if (!ts.atEnd()) return false;
    s.i = s.items.len;
    if (auto_side.ptr == left.ptr) {
        // auto-flow on the rows side: flow is row, template columns given.
        try put(out, a, .grid_template_rows, .none);
        try put(out, a, .grid_template_columns, tl);
        try put(out, a, .grid_auto_rows, auto_tracks);
        try putInitial(out, a, &.{.grid_auto_columns});
        flow.column = false;
    } else {
        try put(out, a, .grid_template_rows, tl);
        try put(out, a, .grid_template_columns, .none);
        try put(out, a, .grid_auto_columns, auto_tracks);
        try putInitial(out, a, &.{.grid_auto_rows});
        flow.column = true;
    }
    try put(out, a, .grid_template_areas, null);
    try put(out, a, .grid_auto_flow, flow);
    return true;
}

fn parseTransition(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    var props_l: std.ArrayList(v.TransitionProperty) = .empty;
    var durs: std.ArrayList(f32) = .empty;
    var easings: std.ArrayList(v.Easing) = .empty;
    var delays: std.ArrayList(f32) = .empty;
    var behaviors: std.ArrayList(v.TransitionBehavior) = .empty;
    var n_layers: usize = 0;
    while (true) {
        var prop: ?v.TransitionProperty = null;
        var dur: ?f32 = null;
        var delay: ?f32 = null;
        var easing: ?v.Easing = null;
        var beh: ?v.TransitionBehavior = null;
        while (true) {
            const p = s.peek() orelse break;
            if (p == .token and p.token == .comma) break;
            if (s.time(a)) |t| {
                if (dur == null) {
                    if (t < 0) return false;
                    dur = @floatCast(t);
                } else if (delay == null) delay = @floatCast(t) else return false;
                continue;
            }
            if (easing == null) if (try parseEasing(ctx, s)) |e| {
                easing = e;
                continue;
            };
            if (beh == null) if (keyword(v.TransitionBehavior, s)) |b| {
                beh = b;
                continue;
            };
            if (prop == null) if (s.ident()) |n| {
                if (std.ascii.eqlIgnoreCase(n, "all")) prop = .all else if (std.ascii.eqlIgnoreCase(n, "none")) prop = .none else prop = .{ .name = try lower(a, n) };
                continue;
            };
            return false;
        }
        n_layers += 1;
        const last = !s.eatComma();
        if (prop != null and prop.? == .none and !(last and n_layers == 1)) return false;
        try props_l.append(a, prop orelse .all);
        try durs.append(a, dur orelse 0);
        try easings.append(a, easing orelse .ease);
        try delays.append(a, delay orelse 0);
        try behaviors.append(a, beh orelse .normal);
        if (last) break;
    }
    if (!s.atEnd()) return false;
    try put(out, a, .transition_property, props_l.items);
    try put(out, a, .transition_duration, durs.items);
    try put(out, a, .transition_timing_function, easings.items);
    try put(out, a, .transition_delay, delays.items);
    try put(out, a, .transition_behavior, behaviors.items);
    return true;
}

fn parseAnimation(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    var names: std.ArrayList(?[]const u8) = .empty;
    var durs: std.ArrayList(?f32) = .empty;
    var easings: std.ArrayList(v.Easing) = .empty;
    var delays: std.ArrayList(f32) = .empty;
    var counts: std.ArrayList(v.IterationCount) = .empty;
    var dirs: std.ArrayList(v.AnimationDirection) = .empty;
    var fills: std.ArrayList(v.AnimationFillMode) = .empty;
    var states: std.ArrayList(v.AnimationPlayState) = .empty;
    while (true) {
        var name_: ?[]const u8 = null;
        var have_name = false;
        var dur: ?f32 = null;
        var have_dur = false;
        var delay: ?f32 = null;
        var easing: ?v.Easing = null;
        var cnt: ?v.IterationCount = null;
        var dir: ?v.AnimationDirection = null;
        var fill: ?v.AnimationFillMode = null;
        var state: ?v.AnimationPlayState = null;
        while (true) {
            const p = s.peek() orelse break;
            if (p == .token and p.token == .comma) break;
            if (s.time(a)) |t| {
                if (!have_dur) {
                    if (t < 0) return false;
                    dur = @floatCast(t);
                    have_dur = true;
                } else if (delay == null) delay = @floatCast(t) else return false;
                continue;
            }
            if (easing == null) if (try parseEasing(ctx, s)) |e| {
                easing = e;
                continue;
            };
            if (cnt == null) {
                if (s.eatIdent("infinite")) {
                    cnt = .infinite;
                    continue;
                }
                if (numberNonNeg(ctx, s)) |n| {
                    cnt = .{ .count = @floatCast(numeric.evalConstant(n) orelse return false) };
                    continue;
                }
            }
            if (dir == null) if (keyword(v.AnimationDirection, s)) |d| {
                dir = d;
                continue;
            };
            if (fill == null) if (keyword(v.AnimationFillMode, s)) |f| {
                fill = f;
                continue;
            };
            if (state == null) if (keyword(v.AnimationPlayState, s)) |st| {
                state = st;
                continue;
            };
            if (!have_name) {
                if (s.eatIdent("none")) {
                    have_name = true;
                    continue;
                }
                if (s.string()) |str| {
                    name_ = str;
                    have_name = true;
                    continue;
                }
                if (s.ident()) |n| {
                    if (isReservedIdent(n)) return false;
                    name_ = n;
                    have_name = true;
                    continue;
                }
            }
            if (!have_dur and s.eatIdent("auto")) {
                have_dur = true;
                continue;
            }
            return false;
        }
        try names.append(a, name_);
        try durs.append(a, if (have_dur) dur else 0);
        try easings.append(a, easing orelse .ease);
        try delays.append(a, delay orelse 0);
        try counts.append(a, cnt orelse .{ .count = 1 });
        try dirs.append(a, dir orelse .normal);
        try fills.append(a, fill orelse .none);
        try states.append(a, state orelse .running);
        if (!s.eatComma()) break;
    }
    if (!s.atEnd()) return false;
    try put(out, a, .animation_name, names.items);
    try put(out, a, .animation_duration, durs.items);
    try put(out, a, .animation_timing_function, easings.items);
    try put(out, a, .animation_delay, delays.items);
    try put(out, a, .animation_iteration_count, counts.items);
    try put(out, a, .animation_direction, dirs.items);
    try put(out, a, .animation_fill_mode, fills.items);
    try put(out, a, .animation_play_state, states.items);
    return true;
}

test "parse declarations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rules = try parser.parseStylesheet(a,
        \\x { margin: 1px 2px; border: 1px solid red; background: url(a.png) center / cover no-repeat, linear-gradient(to right, red 10%, blue);
        \\ font: italic bold 12px/1.5 "Segoe UI", sans-serif; flex: 1; grid-template: "a b" 10px "c d" / 1fr 2fr;
        \\ transition: opacity 1s ease-in 2s; animation: spin 2s infinite linear; transform: rotate(45deg) translate(10px, 50%);
        \\ color: var(--x); box-shadow: inset 0 0 3px 4px rgba(0,0,0,.5); grid-area: a / b; place-items: center;
        \\ list-style: square inside; text-decoration: underline wavy red; inset: 0; gap: 10px 20px; columns: 3 100px;
        \\ content: "a" counter(x, upper-roman) attr(title); width: calc(100% - 2em); --y: foo bar; display: inline flex; }
    );
    var decls: std.ArrayList(Declaration) = .empty;
    var customs: std.ArrayList(props.CustomDeclaration) = .empty;
    const q = rules[0].qualified;
    for (if (q.lazy) |body| try parser.parseLazyDeclarations(a, a, body) else q.decls) |d| {
        const before = decls.items.len;
        try parseDeclaration(.{ .arena = a }, d, .{ .decls = &decls, .customs = &customs });
        if (decls.items.len == before and !std.mem.startsWith(u8, d.name, "--")) {
            std.debug.print("failed to parse: {s}\n", .{d.name});
            return error.ParseFailed;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), customs.items.len);
}
