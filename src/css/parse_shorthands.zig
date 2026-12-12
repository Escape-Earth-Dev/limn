//! Shorthands: the dispatch and the shorthands of sides, borders, boxes and
//! keyword pairs (the layered and any-order ones are in
//! parse_complex_shorthands.zig).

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
const PE = Allocator.Error;
const pp = @import("parse_props.zig");
const pp_long = @import("parse_longhands.zig");
const pp_img = @import("parse_images.zig");
const pp_text = @import("parse_text.zig");
const pp_grid = @import("parse_grid.zig");
const pp_fx = @import("parse_effects.zig");
const pp_csh = @import("parse_complex_shorthands.zig");
const Ctx = pp.Ctx;
const specA = pp.specA;
const keyword = pp.keyword;
const SizeOpts = pp.SizeOpts;
const parseSize = pp.parseSize;
const lengthNonNeg = pp.lengthNonNeg;
const numberNonNeg = pp.numberNonNeg;
const borderWidth = pp.borderWidth;
const parseColor = pp.parseColor;
const parseLonghand = pp_long.parseLonghand;
const parseImage = pp_img.parseImage;
const parsePosition = pp_img.parsePosition;
const parseVariantNumeric = pp_text.parseVariantNumeric;
const parseVariantLigatures = pp_text.parseVariantLigatures;
const parseDecorationLine = pp_text.parseDecorationLine;
const parseTextBoxEdge = pp_text.parseTextBoxEdge;
const parseListStyleType = pp_text.parseListStyleType;
const parseAlign = pp_grid.parseAlign;
const parseGridLine = pp_grid.parseGridLine;
const parseRadii = pp_fx.parseRadii;
const expand4 = pp_fx.expand4;
const parseImageSlice = pp_img.parseImageSlice;
const parseImageWidth = pp_img.parseImageWidth;
const parseImageOutset = pp_img.parseImageOutset;
const parseBackground = pp_csh.parseBackground;
const parseFont = pp_csh.parseFont;
const parseGridTemplate = pp_csh.parseGridTemplate;
const parseGridAutoForm = pp_csh.parseGridAutoForm;
const parseTransition = pp_csh.parseTransition;
const parseAnimation = pp_csh.parseAnimation;

// ----------------------------------------------------------------------
// Shorthands

pub fn put(out: *std.ArrayList(Declaration), a: Allocator, comptime id: Id, x: props.Spec(id)) !void {
    try out.append(a, .{ .id = id, .value = .{ .specified = try specA(a, id, x) } });
}

fn putSpec(out: *std.ArrayList(Declaration), a: Allocator, id: Id, x: Specified) !void {
    try out.append(a, .{ .id = id, .value = .{ .specified = x } });
}

/// Puts the initial value of each longhand (for omitted shorthand parts).
pub fn putInitial(out: *std.ArrayList(Declaration), a: Allocator, ids: []const Id) !void {
    for (ids) |id| try out.append(a, .{ .id = id, .value = .{ .wide = .initial } });
}

/// The sides a border side shorthand sets (horizontal-tb ltr).
fn borderSides(comptime which: props.Shorthand) []const v.Side {
    if (which == .border) return &.{ .top, .right, .bottom, .left };
    if (which == .border_top or which == .border_block_start) return &.{.top};
    if (which == .border_right or which == .border_inline_end) return &.{.right};
    if (which == .border_bottom or which == .border_block_end) return &.{.bottom};
    if (which == .border_left or which == .border_inline_start) return &.{.left};
    if (which == .border_block) return &.{ .top, .bottom };
    if (which == .border_inline) return &.{ .left, .right };
    @compileError("not a border side shorthand: " ++ @tagName(which));
}

/// Parses a shorthand into longhand declarations. Returns false if invalid.
pub fn parseShorthand(ctx: Ctx, sh: props.Shorthand, items: []const CV, out: *std.ArrayList(Declaration)) PE!bool {
    var s = Stream{ .items = items, .ua = ctx.ua };
    switch (sh) {
        .all => return false, // only CSS-wide keywords
        inline .margin, .padding, .inset, .margin_block, .margin_inline, .padding_block, .padding_inline, .inset_block, .inset_inline => |which| return parseSizeSides(ctx, &s, out, which),
        inline .border_width, .border_block_width, .border_inline_width => |which| return parseBorderWidths(ctx, &s, out, which),
        inline .border_style, .border_block_style, .border_inline_style => |which| return parseBorderStyles(ctx, &s, out, which),
        inline .border_color, .border_block_color, .border_inline_color => |which| return parseBorderColors(ctx, &s, out, which),
        inline .border, .border_top, .border_right, .border_bottom, .border_left, .border_block, .border_inline, .border_block_start, .border_block_end, .border_inline_start, .border_inline_end, .outline, .column_rule => |which| return parseBorderLike(ctx, &s, out, which),
        .border_radius => return parseBorderRadiusShorthand(ctx, &s, out),
        .border_image => return parseBorderImageShorthand(ctx, &s, out),
        .background_position => return parseBackgroundPositionShorthand(ctx, &s, out),
        .background, .mask => return parseBackground(ctx, &s, out, sh == .mask),
        .font => return parseFont(ctx, &s, out),
        .font_variant => return parseFontVariantShorthand(ctx, &s, out, items),
        .font_synthesis => return parseFontSynthesisShorthand(ctx, &s, out),
        .list_style => return parseListStyleShorthand(ctx, &s, out),
        .flex => return parseFlexShorthand(ctx, &s, out),
        .flex_flow => return parseFlexFlowShorthand(ctx, &s, out),
        .gap, .grid_gap => return parseGapShorthand(ctx, &s, out),
        .grid_row_gap, .grid_column_gap => return parseLegacyGapShorthand(ctx, &s, out, sh),
        inline .place_content, .place_items, .place_self => |which| return parsePlace(ctx, &s, out, which),
        .grid_template => return parseGridTemplate(ctx, &s, out),
        .grid => return parseGridShorthand(ctx, &s, out),
        inline .grid_row, .grid_column => |which| return parseGridRowColumn(ctx, &s, out, which),
        .grid_area => return parseGridAreaShorthand(ctx, &s, out),
        .columns => return parseColumnsShorthand(ctx, &s, out),
        .overflow => return parseOverflowShorthand(ctx, &s, out),
        .text_decoration => return parseTextDecorationShorthand(ctx, &s, out),
        .white_space => return parseWhiteSpaceShorthand(ctx, &s, out),
        .text_wrap => return parseTextWrapShorthand(ctx, &s, out),
        .transition => return parseTransition(ctx, &s, out),
        .animation => return parseAnimation(ctx, &s, out),
        .container => return parseContainerShorthand(ctx, &s, out),
        .contain_intrinsic_size => return parseContainIntrinsicSizeShorthand(ctx, &s, out),
        .text_box => return parseTextBoxShorthand(ctx, &s, out),
        .word_wrap => return parseWordWrapShorthand(ctx, &s, out),
    }
}

fn parseSizeSides(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration), comptime which: props.Shorthand) PE!bool {
    const a = ctx.arena;
    const ids = comptime props.longhands(which);
    const is_padding = which == .padding or which == .padding_block or which == .padding_inline;
    const opts: SizeOpts = if (is_padding) .{ .auto = false, .keywords = false } else .{ .keywords = false, .negative = true };
    var vals: [4]v.Size = @splat(.auto);
    var n: usize = 0;
    while (n < ids.len) : (n += 1) vals[n] = parseSize(ctx, s, opts) orelse break;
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
}

fn parseBorderWidths(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration), comptime which: props.Shorthand) PE!bool {
    const a = ctx.arena;
    const ids = comptime props.longhands(which);
    var vals: [4]Numeric = @splat(Numeric.px(0));
    var n: usize = 0;
    while (n < ids.len) : (n += 1) vals[n] = borderWidth(ctx, s) orelse break;
    if (n == 0 or !s.atEnd()) return false;
    if (ids.len == 4) {
        const e = expand4(Numeric, vals[0..n]);
        inline for (ids, 0..) |id, k| try put(out, a, id, e[k]);
    } else {
        inline for (ids, 0..) |id, k| try put(out, a, id, if (n > 1) vals[k] else vals[0]);
    }
    return true;
}

fn parseBorderStyles(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration), comptime which: props.Shorthand) PE!bool {
    const a = ctx.arena;
    const ids = comptime props.longhands(which);
    var vals: [4]v.BorderStyle = @splat(.none);
    var n: usize = 0;
    while (n < ids.len) : (n += 1) vals[n] = keyword(v.BorderStyle, s) orelse break;
    if (n == 0 or !s.atEnd()) return false;
    if (ids.len == 4) {
        const e = expand4(v.BorderStyle, vals[0..n]);
        inline for (ids, 0..) |id, k| try put(out, a, id, e[k]);
    } else {
        inline for (ids, 0..) |id, k| try put(out, a, id, if (n > 1) vals[k] else vals[0]);
    }
    return true;
}

fn parseBorderColors(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration), comptime which: props.Shorthand) PE!bool {
    const a = ctx.arena;
    const ids = comptime props.longhands(which);
    var vals: [4]color.Spec = @splat(.current);
    var n: usize = 0;
    while (n < ids.len) : (n += 1) vals[n] = parseColor(ctx, s) orelse break;
    if (n == 0 or !s.atEnd()) return false;
    if (ids.len == 4) {
        const e = expand4(color.Spec, vals[0..n]);
        inline for (ids, 0..) |id, k| try put(out, a, id, e[k]);
    } else {
        inline for (ids, 0..) |id, k| try put(out, a, id, if (n > 1) vals[k] else vals[0]);
    }
    return true;
}

fn parseBorderLike(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration), comptime which: props.Shorthand) PE!bool {
    const a = ctx.arena;
    var w: ?Numeric = null;
    var st: ?v.BorderStyle = null;
    var ost: ?v.OutlineStyle = null;
    var c: ?color.Spec = null;
    while (!s.atEnd()) {
        if (w == null) if (borderWidth(ctx, s)) |x| {
            w = x;
            continue;
        };
        if (which == .outline) {
            if (ost == null) if (keyword(v.OutlineStyle, s)) |x| {
                ost = x;
                continue;
            };
        } else if (st == null) if (keyword(v.BorderStyle, s)) |x| {
            st = x;
            continue;
        };
        if (c == null) if (parseColor(ctx, s)) |x| {
            c = x;
            continue;
        };
        return false;
    }
    if (w == null and st == null and ost == null and c == null) return false;
    const width = w orelse Numeric.px(3);
    const style_ = st orelse .none;
    const col: color.Spec = c orelse .current;
    if (which == .outline) {
        try put(out, a, .outline_width, width);
        try put(out, a, .outline_style, ost orelse .none);
        try put(out, a, .outline_color, col);
    } else if (which == .column_rule) {
        try put(out, a, .column_rule_width, width);
        try put(out, a, .column_rule_style, style_);
        try put(out, a, .column_rule_color, col);
    } else {
        for (borderSides(which)) |side| switch (side) {
            inline else => |sd| {
                try put(out, a, @field(Id, "border_" ++ @tagName(sd) ++ "_width"), width);
                try put(out, a, @field(Id, "border_" ++ @tagName(sd) ++ "_style"), style_);
                try put(out, a, @field(Id, "border_" ++ @tagName(sd) ++ "_color"), col);
            },
        };
        if (which == .border) try putInitial(out, a, &.{ .border_image_source, .border_image_slice, .border_image_width, .border_image_outset, .border_image_repeat });
    }
    return true;
}

fn parseBorderRadiusShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    const r = parseRadii(ctx, s) orelse return false;
    if (!s.atEnd()) return false;
    try put(out, a, .border_top_left_radius, r[0]);
    try put(out, a, .border_top_right_radius, r[1]);
    try put(out, a, .border_bottom_right_radius, r[2]);
    try put(out, a, .border_bottom_left_radius, r[3]);
    return true;
}

fn parseBorderImageShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    var src: ?v.SpecImage = null;
    var slice: ?v.BorderImageSlice = null;
    var width: ?[4]v.NumOrLP(v.specified) = null;
    var outset: ?[4]v.OutsetT(v.specified) = null;
    var rep: ?[2]v.ImageRepeat = null;
    while (!s.atEnd()) {
        if (src == null) {
            if (s.eatIdent("none")) {
                src = .none;
                continue;
            }
            if (try parseImage(ctx, s)) |img| {
                src = img;
                continue;
            }
        }
        if (slice == null) if (parseImageSlice(ctx, s)) |x| {
            slice = x;
            if (s.eatDelim('/')) {
                if (parseImageWidth(ctx, s)) |wv| width = wv;
                if (s.eatDelim('/')) {
                    outset = parseImageOutset(ctx, s) orelse return false;
                } else if (width == null) return false;
            }
            continue;
        };
        if (rep == null) if (keyword(v.ImageRepeat, s)) |r1| {
            const r2 = keyword(v.ImageRepeat, s) orelse r1;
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
}

fn parseBackgroundPositionShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    var xs: std.ArrayList(v.PosComponentT(v.specified)) = .empty;
    var ys: std.ArrayList(v.PosComponentT(v.specified)) = .empty;
    errdefer xs.deinit(a);
    errdefer ys.deinit(a);
    while (true) {
        const p = parsePosition(ctx, s) orelse return false;
        try xs.append(a, p.x);
        try ys.append(a, p.y);
        if (!s.eatComma()) break;
    }
    if (!s.atEnd()) return false;
    try put(out, a, .background_position_x, xs.items);
    try put(out, a, .background_position_y, ys.items);
    return true;
}

fn parseFontVariantShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration), items: []const CV) PE!bool {
    const a = ctx.arena;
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
        if (caps == null) if (keyword(v.FontVariantCaps, s)) |c| {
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
}

fn parseFontSynthesisShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    var w: v.AutoNone = .none;
    var st: v.AutoNone = .none;
    var sc: v.AutoNone = .none;
    if (!s.eatIdent("none")) {
        var any = false;
        while (s.ident()) |n| {
            if (std.ascii.eqlIgnoreCase(n, "weight") and w == .none) w = .auto else if (std.ascii.eqlIgnoreCase(n, "style") and st == .none) st = .auto else if (std.ascii.eqlIgnoreCase(n, "small-caps") and sc == .none) sc = .auto else if (!std.ascii.eqlIgnoreCase(n, "position")) return false;
            any = true;
        }
        if (!any) return false;
    }
    if (!s.atEnd()) return false;
    try put(out, a, .font_synthesis_weight, w);
    try put(out, a, .font_synthesis_style, st);
    try put(out, a, .font_synthesis_small_caps, sc);
    return true;
}

fn parseListStyleShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    var pos: ?v.ListStylePosition = null;
    var img: ?v.SpecImage = null;
    var typ: ?v.ListStyleType = null;
    var nones: usize = 0;
    while (!s.atEnd()) {
        if (s.eatIdent("none")) {
            nones += 1;
            continue;
        }
        if (pos == null) if (keyword(v.ListStylePosition, s)) |p| {
            pos = p;
            continue;
        };
        if (img == null) if (try parseImage(ctx, s)) |im| {
            img = im;
            continue;
        };
        if (typ == null) if (parseListStyleType(s)) |t| {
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
}

fn parseFlexShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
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
        if (grow == null) if (numberNonNeg(ctx, s)) |g| {
            grow = g;
            shrink = numberNonNeg(ctx, s);
            continue;
        };
        if (basis == null) if (parseSize(ctx, s, .{ .content = true })) |b| {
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
}

fn parseFlexFlowShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    var dir: ?v.FlexDirection = null;
    var wrap: ?v.FlexWrap = null;
    while (!s.atEnd()) {
        if (dir == null) if (keyword(v.FlexDirection, s)) |d| {
            dir = d;
            continue;
        };
        if (wrap == null) if (keyword(v.FlexWrap, s)) |w| {
            wrap = w;
            continue;
        };
        return false;
    }
    if (dir == null and wrap == null) return false;
    try put(out, a, .flex_direction, dir orelse .row);
    try put(out, a, .flex_wrap, wrap orelse .nowrap);
    return true;
}

fn parseGapShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    const r = try parseLonghand(ctx, .row_gap, s) orelse return false;
    const c = if (s.atEnd()) r else (try parseLonghand(ctx, .row_gap, s) orelse return false);
    if (!s.atEnd()) return false;
    try putSpec(out, a, .row_gap, r);
    try put(out, a, .column_gap, c.row_gap);
    return true;
}

fn parseLegacyGapShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration), sh: props.Shorthand) PE!bool {
    const a = ctx.arena;
    const r = try parseLonghand(ctx, .row_gap, s) orelse return false;
    if (!s.atEnd()) return false;
    if (sh == .grid_row_gap) try putSpec(out, a, .row_gap, r) else try put(out, a, .column_gap, r.row_gap);
    return true;
}

fn parsePlace(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration), comptime which: props.Shorthand) PE!bool {
    const a = ctx.arena;
    const ids = comptime props.longhands(which);
    const first = parseAlign(s, ids[0]) orelse return false;
    var second: v.Align = first;
    if (!s.atEnd()) {
        second = parseAlign(s, ids[1]) orelse return false;
    } else {
        // A single value applies to both, but `baseline` maps to `start` for justify-content.
        if (which == .place_content and (first.kw == .baseline or first.kw == .last_baseline)) second = .{ .kw = .start };
        if ((first.kw == .left or first.kw == .right)) return false;
    }
    if (!s.atEnd()) return false;
    try put(out, a, ids[0], first);
    try put(out, a, ids[1], second);
    return true;
}

fn parseGridShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    const m = s.mark();
    const start = out.items.len;
    if (try parseGridTemplate(ctx, s, out)) {
        try putInitial(out, a, &.{ .grid_auto_rows, .grid_auto_columns, .grid_auto_flow });
        return true;
    }
    out.shrinkRetainingCapacity(start);
    s.reset(m);
    return parseGridAutoForm(ctx, s, out);
}

fn parseGridRowColumn(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration), comptime which: props.Shorthand) PE!bool {
    const a = ctx.arena;
    const ids = comptime props.longhands(which);
    const first = parseGridLine(ctx, s) orelse return false;
    var second: v.GridLine = if (first.name != null and first.int == 0 and !first.span) first else .{};
    if (s.eatDelim('/')) second = parseGridLine(ctx, s) orelse return false;
    if (!s.atEnd()) return false;
    try put(out, a, ids[0], first);
    try put(out, a, ids[1], second);
    return true;
}

fn parseGridAreaShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    var lines: [4]v.GridLine = @splat(.{});
    var n: usize = 0;
    while (n < 4) {
        lines[n] = parseGridLine(ctx, s) orelse return false;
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
}

fn parseColumnsShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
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
        if (!have_w) if (lengthNonNeg(ctx, s)) |l| {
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
}

fn parseOverflowShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    const x = try parseLonghand(ctx, .overflow_x, s) orelse return false;
    const y = if (s.atEnd()) x.overflow_x else ((try parseLonghand(ctx, .overflow_x, s) orelse return false).overflow_x);
    if (!s.atEnd()) return false;
    try putSpec(out, a, .overflow_x, x);
    try put(out, a, .overflow_y, y);
    return true;
}

fn parseTextDecorationShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    var line: ?v.TextDecorationLine = null;
    var st: ?v.TextDecorationStyle = null;
    var c: ?color.Spec = null;
    var th: ?v.ThicknessT(v.specified) = null;
    while (!s.atEnd()) {
        if (line == null) if (parseDecorationLine(s)) |l| {
            line = l;
            continue;
        };
        if (st == null) if (keyword(v.TextDecorationStyle, s)) |x| {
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
        if (c == null) if (parseColor(ctx, s)) |x| {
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
}

fn parseWhiteSpaceShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    const map = [_]struct { []const u8, v.WhiteSpaceCollapse, v.TextWrapMode }{
        .{ "normal", .collapse, .wrap },   .{ "pre", .preserve, .nowrap },           .{ "nowrap", .collapse, .nowrap },
        .{ "pre-wrap", .preserve, .wrap }, .{ "pre-line", .preserve_breaks, .wrap }, .{ "break-spaces", .break_spaces, .wrap },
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
        if (coll == null) if (keyword(v.WhiteSpaceCollapse, s)) |x| {
            coll = x;
            continue;
        };
        if (mode == null) if (keyword(v.TextWrapMode, s)) |x| {
            mode = x;
            continue;
        };
        return false;
    }
    if (coll == null and mode == null) return false;
    try put(out, a, .white_space_collapse, coll orelse .collapse);
    try put(out, a, .text_wrap_mode, mode orelse .wrap);
    return true;
}

fn parseTextWrapShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    var mode: ?v.TextWrapMode = null;
    var st: ?v.TextWrapStyle = null;
    while (!s.atEnd()) {
        if (mode == null) if (keyword(v.TextWrapMode, s)) |x| {
            mode = x;
            continue;
        };
        if (st == null) if (keyword(v.TextWrapStyle, s)) |x| {
            st = x;
            continue;
        };
        return false;
    }
    if (mode == null and st == null) return false;
    try put(out, a, .text_wrap_mode, mode orelse .wrap);
    try put(out, a, .text_wrap_style, st orelse .auto);
    return true;
}

fn parseContainerShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    const names = try parseLonghand(ctx, .container_name, s) orelse return false;
    var typ: v.ContainerType = .normal;
    if (s.eatDelim('/')) typ = keyword(v.ContainerType, s) orelse return false;
    if (!s.atEnd()) return false;
    try putSpec(out, a, .container_name, names);
    try put(out, a, .container_type, typ);
    return true;
}

fn parseContainIntrinsicSizeShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    const w = try parseLonghand(ctx, .contain_intrinsic_width, s) orelse return false;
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
    const h = try parseLonghand(ctx, .contain_intrinsic_height, s) orelse return false;
    if (!s.atEnd()) return false;
    try putSpec(out, a, .contain_intrinsic_width, w);
    try putSpec(out, a, .contain_intrinsic_height, h);
    return true;
}

fn parseTextBoxShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    if (s.eatIdent("normal")) {
        if (!s.atEnd()) return false;
        try put(out, a, .text_box_trim, .none);
        try put(out, a, .text_box_edge, .{});
        return true;
    }
    var trim: ?v.TextBoxTrim = null;
    var edge: ?v.TextBoxEdge = null;
    while (!s.atEnd()) {
        if (trim == null) if (keyword(v.TextBoxTrim, s)) |t| {
            trim = t;
            continue;
        };
        if (edge == null) if (parseTextBoxEdge(s)) |e| {
            edge = e;
            continue;
        };
        return false;
    }
    if (trim == null and edge == null) return false;
    try put(out, a, .text_box_trim, trim orelse .trim_both);
    try put(out, a, .text_box_edge, edge orelse .{});
    return true;
}

fn parseWordWrapShorthand(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    const x = try parseLonghand(ctx, .overflow_wrap, s) orelse return false;
    if (!s.atEnd()) return false;
    try putSpec(out, a, .overflow_wrap, x);
    return true;
}

fn numVal(x: f64) Numeric {
    return .{ .dim = .{ .value = x, .unit = .number } };
}
