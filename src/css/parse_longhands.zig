//! Longhand values: the per-property dispatch and the parsers of single
//! keyword, number and list values (the larger value grammars live in
//! parse_images.zig, parse_text.zig, parse_grid.zig and parse_effects.zig).

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("values.zig");
const numeric = @import("numeric.zig");
const Numeric = numeric.Numeric;
const Stream = numeric.Stream;
const props = @import("properties.zig");
const Id = props.Id;
const Specified = props.Specified;
const PE = Allocator.Error;
const pp = @import("parse_props.zig");
const pp_img = @import("parse_images.zig");
const pp_text = @import("parse_text.zig");
const pp_grid = @import("parse_grid.zig");
const pp_fx = @import("parse_effects.zig");
const Ctx = pp.Ctx;
const spec = pp.spec;
const specA = pp.specA;
const kwOf = pp.kwOf;
const keyword = pp.keyword;
const nonNeg = pp.nonNeg;
const parseSize = pp.parseSize;
const lengthNonNeg = pp.lengthNonNeg;
const lpNonNeg = pp.lpNonNeg;
const numberNonNeg = pp.numberNonNeg;
const borderWidth = pp.borderWidth;
const parseColor = pp.parseColor;
const lower = pp.lower;
const isReservedIdent = pp.isReservedIdent;
const listOfKeywords = pp.listOfKeywords;
const percentToNumber = pp.percentToNumber;
const boxAllowed = pp.boxAllowed;
const parseRatio = pp.parseRatio;
const parseImage = pp_img.parseImage;
const parseImageList = pp_img.parseImageList;
const parsePosComponent = pp_img.parsePosComponent;
const parsePosition = pp_img.parsePosition;
const parseBgSize = pp_img.parseBgSize;
const parseRepeat = pp_img.parseRepeat;
const parseShadowList = pp_img.parseShadowList;
const parseFontFamily = pp_text.parseFontFamily;
const parseFontSize = pp_text.parseFontSize;
const parseFontWeight = pp_text.parseFontWeight;
const parseFontStyle = pp_text.parseFontStyle;
const parseFontStretch = pp_text.parseFontStretch;
const parseLineHeight = pp_text.parseLineHeight;
const parseVariantNumeric = pp_text.parseVariantNumeric;
const parseVariantLigatures = pp_text.parseVariantLigatures;
const parseFeatureList = pp_text.parseFeatureList;
const parseDecorationLine = pp_text.parseDecorationLine;
const parseTextBoxEdge = pp_text.parseTextBoxEdge;
const parseListStyleType = pp_text.parseListStyleType;
const parseContent = pp_text.parseContent;
const parseCounterList = pp_text.parseCounterList;
const parseAlign = pp_grid.parseAlign;
const parseTrackSize = pp_grid.parseTrackSize;
const parseTrackList = pp_grid.parseTrackList;
const parseAreas = pp_grid.parseAreas;
const parseGridLine = pp_grid.parseGridLine;
const parseTransformList = pp_fx.parseTransformList;
const parseOrigin = pp_fx.parseOrigin;
const parseRotate = pp_fx.parseRotate;
const parseFilterList = pp_fx.parseFilterList;
const parseClipPath = pp_fx.parseClipPath;
const parseEasing = pp_fx.parseEasing;
const parseCursor = pp_img.parseCursor;
const parseContain = pp_img.parseContain;
const parseImageSlice = pp_img.parseImageSlice;
const parseImageWidth = pp_img.parseImageWidth;
const parseImageOutset = pp_img.parseImageOutset;

// ----------------------------------------------------------------------
// Longhands

pub fn parseLonghand(ctx: Ctx, id: Id, s: *Stream) PE!?Specified {
    const a = ctx.arena;
    switch (id) {
        .display => return if (parseDisplay(s)) |d| spec(.display, d) else null,
        inline .position, .float, .clear, .box_sizing, .visibility, .border_top_style, .border_right_style, .border_bottom_style, .border_left_style, .column_rule_style, .outline_style, .mix_blend_mode, .isolation, .font_variant_caps, .font_kerning, .font_optical_sizing, .font_synthesis_weight, .font_synthesis_style, .font_synthesis_small_caps, .text_align_last, .text_wrap_mode, .text_wrap_style, .overflow_wrap, .word_break, .hyphens, .text_overflow, .text_decoration_style, .text_decoration_skip_ink, .text_rendering, .text_box_trim, .list_style_position, .flex_direction, .flex_wrap, .column_span, .border_collapse, .caption_side, .table_layout, .empty_cells, .object_fit, .transform_box, .transform_style, .backface_visibility, .pointer_events, .appearance, .resize, .scroll_behavior, .scrollbar_width, .container_type, .content_visibility, .direction => |pid| return kwOf(pid, s),
        inline .overflow_x, .overflow_y => |pid| return parseOverflowAxis(s, pid),
        .overflow_clip_margin => return parseOverflowClipMargin(ctx, s),
        inline .top, .right, .bottom, .left => |pid| return if (parseSize(ctx, s, .{ .keywords = false, .negative = true })) |x| spec(pid, x) else null,
        .z_index => return parseZIndex(ctx, s),
        inline .width, .height, .min_width, .min_height => |pid| return if (parseSize(ctx, s, .{})) |x| spec(pid, x) else null,
        inline .max_width, .max_height => |pid| return if (parseSize(ctx, s, .{ .auto = false, .none = true })) |x| spec(pid, x) else null,
        .aspect_ratio => return parseAspectRatio(ctx, s),
        inline .margin_top, .margin_right, .margin_bottom, .margin_left => |pid| return if (parseSize(ctx, s, .{ .keywords = false, .negative = true })) |x| spec(pid, x) else null,
        inline .padding_top, .padding_right, .padding_bottom, .padding_left => |pid| return if (parseSize(ctx, s, .{ .auto = false, .keywords = false })) |x| spec(pid, x) else null,
        inline .border_top_width, .border_right_width, .border_bottom_width, .border_left_width, .outline_width, .column_rule_width => |pid| return if (borderWidth(ctx, s)) |x| spec(pid, x) else null,
        inline .border_top_color, .border_right_color, .border_bottom_color, .border_left_color, .outline_color, .column_rule_color, .background_color, .text_decoration_color => |pid| return if (parseColor(ctx, s)) |c| spec(pid, c) else null,
        .color => return if (parseColor(ctx, s)) |c| spec(.color, c) else null,
        inline .accent_color, .caret_color => |pid| return parseAutoColor(ctx, s, pid),
        .outline_offset => return if (s.length(a)) |x| spec(.outline_offset, x) else null,
        inline .border_top_left_radius, .border_top_right_radius, .border_bottom_right_radius, .border_bottom_left_radius => |pid| return parseCornerRadius(ctx, s, pid),
        inline .border_image_source, .list_style_image => |pid| return parseImageOrNone(ctx, s, pid),
        .border_image_slice => return if (parseImageSlice(ctx, s)) |x| spec(.border_image_slice, x) else null,
        .border_image_width => return if (parseImageWidth(ctx, s)) |x| try specA(ctx.arena, .border_image_width, x) else null,
        .border_image_outset => return if (parseImageOutset(ctx, s)) |x| try specA(ctx.arena, .border_image_outset, x) else null,
        .border_image_repeat => return parseBorderImageRepeat(s),
        inline .box_shadow, .text_shadow => |pid| return parseShadows(ctx, s, pid),
        inline .background_image, .mask_image => |pid| return if (try parseImageList(ctx, s)) |l| spec(pid, l) else null,
        inline .background_position_x, .background_position_y => |pid| return parsePosComponentList(ctx, s, pid),
        inline .background_size, .mask_size => |pid| return parseBgSizeList(ctx, s, pid),
        inline .background_repeat, .mask_repeat => |pid| return parseRepeatList(ctx, s, pid),
        inline .background_origin, .background_clip, .mask_clip, .mask_origin => |pid| return parseBoxEdgeList(ctx, s, pid),
        inline .background_attachment, .background_blend_mode, .mask_mode, .mask_composite, .transition_behavior, .animation_direction, .animation_fill_mode, .animation_play_state, .animation_composition => |pid| return listOfKeywords(pid, @typeInfo(props.Spec(pid)).pointer.child, a, s),
        .mask_position => return parseMaskPosition(ctx, s),
        .opacity => return parseOpacity(ctx, s),
        .color_scheme => return parseColorScheme(s),
        .font_family => return if (try parseFontFamily(ctx, s)) |f| spec(.font_family, f) else null,
        .font_size => return if (parseFontSize(ctx, s)) |f| spec(.font_size, f) else null,
        .font_weight => return if (parseFontWeight(ctx, s)) |f| spec(.font_weight, f) else null,
        .font_style => return if (parseFontStyle(ctx, s)) |f| spec(.font_style, f) else null,
        .font_stretch => return if (parseFontStretch(ctx, s)) |f| spec(.font_stretch, f) else null,
        .line_height => return if (parseLineHeight(ctx, s)) |f| spec(.line_height, f) else null,
        .font_variant_numeric => return if (parseVariantNumeric(s)) |f| spec(.font_variant_numeric, f) else null,
        .font_variant_ligatures => return if (parseVariantLigatures(s)) |f| spec(.font_variant_ligatures, f) else null,
        inline .font_feature_settings, .font_variation_settings => |pid| return parseFeatureSettings(ctx, s, pid),
        .font_size_adjust => return parseFontSizeAdjust(ctx, s),
        .text_align => return parseTextAlign(s),
        .text_indent => return parseTextIndent(ctx, s),
        .text_transform => return parseTextTransform(s),
        inline .letter_spacing, .word_spacing => |pid| return parseSpacing(ctx, s, pid),
        .white_space_collapse => return parseWhiteSpaceCollapse(s),
        .line_break => return parseLineBreak(s),
        .tab_size => return parseTabSize(ctx, s),
        .hyphenate_character => return parseHyphenateCharacter(s),
        .vertical_align => return parseVerticalAlign(ctx, s),
        .text_decoration_line => return if (parseDecorationLine(s)) |x| spec(.text_decoration_line, x) else null,
        .text_decoration_thickness => return parseTextDecorationThickness(ctx, s),
        .text_underline_offset => return parseTextUnderlineOffset(ctx, s),
        .text_underline_position => return parseTextUnderlinePosition(s),
        .text_box_edge => return if (parseTextBoxEdge(s)) |x| spec(.text_box_edge, x) else null,
        .quotes => return parseQuotes(ctx, s),
        .user_select => return parseUserSelect(s),
        .content => return if (try parseContent(ctx, s)) |x| spec(.content, x) else null,
        .list_style_type => return if (parseListStyleType(s)) |x| spec(.list_style_type, x) else null,
        inline .counter_reset, .counter_increment, .counter_set => |pid| return parseCounters(ctx, s, pid),
        inline .flex_grow, .flex_shrink => |pid| return if (numberNonNeg(ctx, s)) |n| spec(pid, n) else null,
        .flex_basis => return if (parseSize(ctx, s, .{ .content = true })) |x| spec(.flex_basis, x) else null,
        .order => return if (s.integer(a)) |n| spec(.order, @intCast(std.math.clamp(n, std.math.minInt(i32), std.math.maxInt(i32)))) else null,
        inline .justify_content, .align_content, .align_items, .align_self, .justify_items, .justify_self => |pid| return if (parseAlign(s, pid)) |x| spec(pid, x) else null,
        inline .row_gap, .column_gap => |pid| return parseGap(ctx, s, pid),
        inline .grid_template_columns, .grid_template_rows => |pid| return if (try parseTrackList(ctx, s)) |x| spec(pid, x) else null,
        .grid_template_areas => return parseGridTemplateAreas(ctx, s),
        inline .grid_auto_columns, .grid_auto_rows => |pid| return parseAutoTracks(ctx, s, pid),
        .grid_auto_flow => return parseGridAutoFlow(s),
        inline .grid_row_start, .grid_row_end, .grid_column_start, .grid_column_end => |pid| return if (parseGridLine(ctx, s)) |x| spec(pid, x) else null,
        .column_count => return parseColumnCount(ctx, s),
        .column_width => return parseColumnWidth(ctx, s),
        .column_fill => return parseColumnFill(s),
        .border_spacing => return parseBorderSpacing(ctx, s),
        .object_position => return if (parsePosition(ctx, s)) |p| try specA(ctx.arena, .object_position, p) else null,
        .image_rendering => return parseImageRendering(s),
        .transform => return parseTransform(ctx, s),
        .transform_origin => return if (parseOrigin(ctx, s)) |x| try specA(ctx.arena, .transform_origin, x) else null,
        .translate => return parseTranslate(ctx, s),
        .rotate => return if (parseRotate(ctx, s)) |x| spec(.rotate, x) else null,
        .scale => return parseScale(ctx, s),
        .perspective => return parsePerspective(ctx, s),
        .perspective_origin => return parsePerspectiveOrigin(ctx, s),
        inline .filter, .backdrop_filter => |pid| return parseFilters(ctx, s, pid),
        .clip_path => return if (try parseClipPath(ctx, s)) |x| spec(.clip_path, x) else null,
        .transition_property => return parseTransitionProperty(ctx, s),
        inline .transition_duration, .transition_delay, .animation_delay => |pid| return parseTimeList(ctx, s, pid),
        .animation_duration => return parseAnimationDuration(ctx, s),
        inline .transition_timing_function, .animation_timing_function => |pid| return parseEasingList(ctx, s, pid),
        .animation_name => return parseAnimationName(ctx, s),
        .animation_iteration_count => return parseAnimationIterationCount(ctx, s),
        .cursor => return if (try parseCursor(ctx, s)) |x| spec(.cursor, x) else null,
        .scrollbar_color => return parseScrollbarColor(ctx, s),
        .scrollbar_gutter => return parseScrollbarGutter(s),
        .container_name => return parseContainerName(ctx, s),
        .contain => return if (parseContain(s)) |x| spec(.contain, x) else null,
        inline .contain_intrinsic_width, .contain_intrinsic_height => |pid| return parseContainIntrinsic(ctx, s, pid),
        .will_change => return parseWillChange(ctx, s),
        .zoom => return parseZoom(ctx, s),
        .unicode_bidi => return parseUnicodeBidi(s),
        .writing_mode => return parseWritingMode(s),
    }
}

fn parseOverflowAxis(s: *Stream, comptime pid: Id) ?Specified {
    if (s.eatIdent("overlay")) return spec(pid, .auto);
    return kwOf(pid, s);
}

fn parseOverflowClipMargin(ctx: Ctx, s: *Stream) ?Specified {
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
}

fn parseZIndex(ctx: Ctx, s: *Stream) ?Specified {
    const a = ctx.arena;
    if (s.eatIdent("auto")) return spec(.z_index, null);
    const n = s.integer(a) orelse return null;
    return spec(.z_index, @intCast(std.math.clamp(n, std.math.minInt(i32), std.math.maxInt(i32))));
}

fn parseAspectRatio(ctx: Ctx, s: *Stream) ?Specified {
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
}

fn parseAutoColor(ctx: Ctx, s: *Stream, comptime pid: Id) ?Specified {
    if (s.eatIdent("auto")) return spec(pid, null);
    return if (parseColor(ctx, s)) |c| spec(pid, c) else null;
}

fn parseCornerRadius(ctx: Ctx, s: *Stream, comptime pid: Id) ?Specified {
    const h = lpNonNeg(ctx, s) orelse return null;
    const vv = lpNonNeg(ctx, s) orelse h;
    return spec(pid, .{ h, vv });
}

fn parseImageOrNone(ctx: Ctx, s: *Stream, comptime pid: Id) PE!?Specified {
    if (s.eatIdent("none")) return spec(pid, .none);
    return if (try parseImage(ctx, s)) |img| spec(pid, img) else null;
}

fn parseBorderImageRepeat(s: *Stream) ?Specified {
    const r1 = keyword(v.ImageRepeat, s) orelse return null;
    const r2 = keyword(v.ImageRepeat, s) orelse r1;
    return spec(.border_image_repeat, .{ r1, r2 });
}

fn parseShadows(ctx: Ctx, s: *Stream, comptime pid: Id) PE!?Specified {
    if (s.eatIdent("none")) return spec(pid, &.{});
    return if (try parseShadowList(ctx, s, pid == .box_shadow)) |l| spec(pid, l) else null;
}

fn parsePosComponentList(ctx: Ctx, s: *Stream, comptime pid: Id) PE!?Specified {
    const a = ctx.arena;
    const horizontal = pid == .background_position_x;
    var list: std.ArrayList(v.PosComponentT(v.specified)) = .empty;
    errdefer list.deinit(a);
    while (true) {
        try list.append(a, parsePosComponent(ctx, s, horizontal) orelse return null);
        if (!s.eatComma()) break;
    }
    return spec(pid, list.items);
}

fn parseBgSizeList(ctx: Ctx, s: *Stream, comptime pid: Id) PE!?Specified {
    const a = ctx.arena;
    var list: std.ArrayList(v.BgSizeT(v.specified)) = .empty;
    errdefer list.deinit(a);
    while (true) {
        try list.append(a, parseBgSize(ctx, s) orelse return null);
        if (!s.eatComma()) break;
    }
    return spec(pid, list.items);
}

fn parseRepeatList(ctx: Ctx, s: *Stream, comptime pid: Id) PE!?Specified {
    const a = ctx.arena;
    var list: std.ArrayList([2]v.RepeatStyle) = .empty;
    errdefer list.deinit(a);
    while (true) {
        try list.append(a, parseRepeat(s) orelse return null);
        if (!s.eatComma()) break;
    }
    return spec(pid, list.items);
}

fn parseBoxEdgeList(ctx: Ctx, s: *Stream, comptime pid: Id) PE!?Specified {
    const a = ctx.arena;
    var list: std.ArrayList(v.BoxEdge) = .empty;
    errdefer list.deinit(a);
    while (true) {
        const b = keyword(v.BoxEdge, s) orelse return null;
        if (!boxAllowed(pid, b)) return null;
        try list.append(a, b);
        if (!s.eatComma()) break;
    }
    return spec(pid, list.items);
}

fn parseMaskPosition(ctx: Ctx, s: *Stream) PE!?Specified {
    const a = ctx.arena;
    var list: std.ArrayList(v.PositionT(v.specified)) = .empty;
    errdefer list.deinit(a);
    while (true) {
        try list.append(a, parsePosition(ctx, s) orelse return null);
        if (!s.eatComma()) break;
    }
    return spec(.mask_position, list.items);
}

fn parseOpacity(ctx: Ctx, s: *Stream) ?Specified {
    const a = ctx.arena;
    const n = s.numberOrPercent(a) orelse return null;
    return spec(.opacity, percentToNumber(n));
}

fn parseColorScheme(s: *Stream) ?Specified {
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
}

fn parseFeatureSettings(ctx: Ctx, s: *Stream, comptime pid: Id) PE!?Specified {
    if (s.eatIdent("normal")) return spec(pid, &.{});
    return if (try parseFeatureList(ctx, s, pid == .font_variation_settings)) |l| spec(pid, l) else null;
}

fn parseFontSizeAdjust(ctx: Ctx, s: *Stream) ?Specified {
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
}

fn parseTextAlign(s: *Stream) ?Specified {
    if (s.eatIdent("-webkit-auto")) return spec(.text_align, .start);
    return kwOf(.text_align, s);
}

fn parseTextIndent(ctx: Ctx, s: *Stream) ?Specified {
    const a = ctx.arena;
    var r: v.TextIndentT(v.specified) = .{ .len = Numeric.px(0) };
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
}

fn parseTextTransform(s: *Stream) ?Specified {
    // full-width / full-size-kana are not supported by Blink.
    const r = kwOf(.text_transform, s) orelse return null;
    if (r.text_transform == .full_width or r.text_transform == .full_size_kana) return null;
    return r;
}

fn parseSpacing(ctx: Ctx, s: *Stream, comptime pid: Id) ?Specified {
    const a = ctx.arena;
    if (s.eatIdent("normal")) return spec(pid, null);
    return if (s.lengthPercent(a)) |l| spec(pid, l) else null;
}

fn parseWhiteSpaceCollapse(s: *Stream) ?Specified {
    // preserve-spaces is not supported by Blink.
    const r = kwOf(.white_space_collapse, s) orelse return null;
    if (r.white_space_collapse == .preserve_spaces) return null;
    return r;
}

fn parseLineBreak(s: *Stream) ?Specified {
    const r = kwOf(.line_break, s);
    if (!s.ua) if (r) |x| if (x.line_break == .after_white_space) return null;
    return r;
}

fn parseTabSize(ctx: Ctx, s: *Stream) ?Specified {
    const a = ctx.arena;
    const m = s.mark();
    if (s.numericOf(a, &.{.number}, false)) |n| {
        if (!nonNeg(n)) {
            s.reset(m);
            return null;
        }
        return spec(.tab_size, n);
    }
    return if (lengthNonNeg(ctx, s)) |l| spec(.tab_size, l) else null;
}

fn parseHyphenateCharacter(s: *Stream) ?Specified {
    if (s.eatIdent("auto")) return spec(.hyphenate_character, null);
    return if (s.string()) |str| spec(.hyphenate_character, str) else null;
}

fn parseVerticalAlign(ctx: Ctx, s: *Stream) ?Specified {
    const a = ctx.arena;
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
}

fn parseTextDecorationThickness(ctx: Ctx, s: *Stream) ?Specified {
    const a = ctx.arena;
    if (s.eatIdent("auto")) return spec(.text_decoration_thickness, .auto);
    if (s.eatIdent("from-font")) return spec(.text_decoration_thickness, .from_font);
    return if (s.lengthPercent(a)) |l| spec(.text_decoration_thickness, .{ .lp = l }) else null;
}

fn parseTextUnderlineOffset(ctx: Ctx, s: *Stream) ?Specified {
    const a = ctx.arena;
    if (s.eatIdent("auto")) return spec(.text_underline_offset, .auto);
    return if (s.lengthPercent(a)) |l| spec(.text_underline_offset, .{ .lp = l }) else null;
}

fn parseTextUnderlinePosition(s: *Stream) ?Specified {
    var p: v.UnderlinePosition = .{};
    if (s.eatIdent("auto")) return spec(.text_underline_position, p);
    var any = false;
    while (s.ident()) |id_| {
        if (std.ascii.eqlIgnoreCase(id_, "from-font") and !p.from_font and !p.under) p.from_font = true else if (std.ascii.eqlIgnoreCase(id_, "under") and !p.under and !p.from_font) p.under = true else if (std.ascii.eqlIgnoreCase(id_, "left") and !p.left and !p.right) p.left = true else if (std.ascii.eqlIgnoreCase(id_, "right") and !p.left and !p.right) p.right = true else return null;
        any = true;
    }
    if (!any) return null;
    return spec(.text_underline_position, p);
}

fn parseQuotes(ctx: Ctx, s: *Stream) PE!?Specified {
    const a = ctx.arena;
    if (s.eatIdent("auto")) return spec(.quotes, .auto);
    if (s.eatIdent("none")) return spec(.quotes, .none);
    var list: std.ArrayList([2][]const u8) = .empty;
    errdefer list.deinit(a);
    while (s.string()) |open| {
        const close = s.string() orelse return null;
        try list.append(a, .{ open, close });
    }
    if (list.items.len == 0) return null;
    return spec(.quotes, .{ .pairs = list.items });
}

fn parseUserSelect(s: *Stream) ?Specified {
    const r = kwOf(.user_select, s) orelse return null;
    if (r.user_select == .contain) return null;
    return r;
}

fn parseCounters(ctx: Ctx, s: *Stream, comptime pid: Id) PE!?Specified {
    if (s.eatIdent("none")) return spec(pid, &.{});
    return if (try parseCounterList(ctx, s, pid)) |l| spec(pid, l) else null;
}

fn parseGap(ctx: Ctx, s: *Stream, comptime pid: Id) ?Specified {
    if (s.eatIdent("normal")) return spec(pid, null);
    return if (lpNonNeg(ctx, s)) |l| spec(pid, l) else null;
}

fn parseGridTemplateAreas(ctx: Ctx, s: *Stream) PE!?Specified {
    if (s.eatIdent("none")) return spec(.grid_template_areas, null);
    return if (try parseAreas(ctx, s)) |x| spec(.grid_template_areas, x) else null;
}

fn parseAutoTracks(ctx: Ctx, s: *Stream, comptime pid: Id) PE!?Specified {
    const a = ctx.arena;
    var list: std.ArrayList(v.TrackSizeT(v.specified)) = .empty;
    errdefer list.deinit(a);
    while (!s.atEnd()) try list.append(a, parseTrackSize(ctx, s) orelse return null);
    if (list.items.len == 0) return null;
    return spec(pid, list.items);
}

fn parseGridAutoFlow(s: *Stream) ?Specified {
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
}

fn parseColumnCount(ctx: Ctx, s: *Stream) ?Specified {
    const a = ctx.arena;
    if (s.eatIdent("auto")) return spec(.column_count, null);
    const n = s.integer(a) orelse return null;
    if (n < 1) return null;
    return spec(.column_count, @intCast(@min(n, 1000)));
}

fn parseColumnWidth(ctx: Ctx, s: *Stream) ?Specified {
    if (s.eatIdent("auto")) return spec(.column_width, null);
    return if (lengthNonNeg(ctx, s)) |l| spec(.column_width, l) else null;
}

fn parseColumnFill(s: *Stream) ?Specified {
    // balance-all is not supported by Blink.
    const r = kwOf(.column_fill, s) orelse return null;
    if (r.column_fill == .balance_all) return null;
    return r;
}

fn parseBorderSpacing(ctx: Ctx, s: *Stream) ?Specified {
    const h = lengthNonNeg(ctx, s) orelse return null;
    const vv = lengthNonNeg(ctx, s) orelse h;
    return spec(.border_spacing, .{ h, vv });
}

fn parseImageRendering(s: *Stream) ?Specified {
    if (s.eatIdent("optimizespeed") or s.eatIdent("-webkit-optimize-contrast")) return spec(.image_rendering, .crisp_edges);
    if (s.eatIdent("optimizequality")) return spec(.image_rendering, .auto);
    // smooth / high-quality are not supported by Blink.
    const r = kwOf(.image_rendering, s) orelse return null;
    if (r.image_rendering == .smooth or r.image_rendering == .high_quality) return null;
    return r;
}

fn parseTransform(ctx: Ctx, s: *Stream) PE!?Specified {
    if (s.eatIdent("none")) return spec(.transform, &.{});
    return if (try parseTransformList(ctx, s)) |l| spec(.transform, l) else null;
}

fn parseTranslate(ctx: Ctx, s: *Stream) PE!?Specified {
    const a = ctx.arena;
    if (s.eatIdent("none")) return try specA(ctx.arena, .translate, null);
    const x = s.lengthPercent(a) orelse return null;
    var t: v.TranslateT(v.specified) = .{ .x = x, .y = Numeric.px(0), .z = Numeric.px(0), .n = 1 };
    if (s.lengthPercent(a)) |y| {
        t.y = y;
        t.n = 2;
        if (s.length(a)) |z| {
            t.z = z;
            t.n = 3;
        }
    }
    return try specA(ctx.arena, .translate, t);
}

fn parseScale(ctx: Ctx, s: *Stream) ?Specified {
    const a = ctx.arena;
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
}

fn parsePerspective(ctx: Ctx, s: *Stream) ?Specified {
    if (s.eatIdent("none")) return spec(.perspective, null);
    return if (lengthNonNeg(ctx, s)) |l| spec(.perspective, l) else null;
}

fn parsePerspectiveOrigin(ctx: Ctx, s: *Stream) PE!?Specified {
    const p = parsePosition(ctx, s) orelse return null;
    return try specA(ctx.arena, .perspective_origin, .{ p.x, p.y });
}

fn parseFilters(ctx: Ctx, s: *Stream, comptime pid: Id) PE!?Specified {
    if (s.eatIdent("none")) return spec(pid, &.{});
    return if (try parseFilterList(ctx, s)) |l| spec(pid, l) else null;
}

fn parseTransitionProperty(ctx: Ctx, s: *Stream) PE!?Specified {
    const a = ctx.arena;
    if (s.eatIdent("none")) {
        return spec(.transition_property, try a.dupe(v.TransitionProperty, &.{.none}));
    }
    var list: std.ArrayList(v.TransitionProperty) = .empty;
    errdefer list.deinit(a);
    while (true) {
        const n = s.ident() orelse return null;
        if (std.ascii.eqlIgnoreCase(n, "all")) try list.append(a, .all) else if (std.ascii.eqlIgnoreCase(n, "none") or std.ascii.eqlIgnoreCase(n, "initial") or std.ascii.eqlIgnoreCase(n, "inherit")) return null else try list.append(a, .{ .name = try lower(a, n) });
        if (!s.eatComma()) break;
    }
    return spec(.transition_property, list.items);
}

fn parseTimeList(ctx: Ctx, s: *Stream, comptime pid: Id) PE!?Specified {
    const a = ctx.arena;
    var list: std.ArrayList(f32) = .empty;
    errdefer list.deinit(a);
    while (true) {
        const t = s.time(a) orelse return null;
        if (pid == .transition_duration and t < 0) return null;
        try list.append(a, @floatCast(t));
        if (!s.eatComma()) break;
    }
    return spec(pid, list.items);
}

fn parseAnimationDuration(ctx: Ctx, s: *Stream) PE!?Specified {
    const a = ctx.arena;
    var list: std.ArrayList(?f32) = .empty;
    errdefer list.deinit(a);
    while (true) {
        if (s.eatIdent("auto")) try list.append(a, null) else {
            const t = s.time(a) orelse return null;
            if (t < 0) return null;
            try list.append(a, @floatCast(t));
        }
        if (!s.eatComma()) break;
    }
    return spec(.animation_duration, list.items);
}

fn parseEasingList(ctx: Ctx, s: *Stream, comptime pid: Id) PE!?Specified {
    const a = ctx.arena;
    var list: std.ArrayList(v.Easing) = .empty;
    errdefer list.deinit(a);
    while (true) {
        try list.append(a, try parseEasing(ctx, s) orelse return null);
        if (!s.eatComma()) break;
    }
    return spec(pid, list.items);
}

fn parseAnimationName(ctx: Ctx, s: *Stream) PE!?Specified {
    const a = ctx.arena;
    var list: std.ArrayList(?[]const u8) = .empty;
    errdefer list.deinit(a);
    while (true) {
        if (s.eatIdent("none")) try list.append(a, null) else if (s.string()) |str| try list.append(a, str) else {
            const n = s.ident() orelse return null;
            try list.append(a, n);
        }
        if (!s.eatComma()) break;
    }
    return spec(.animation_name, list.items);
}

fn parseAnimationIterationCount(ctx: Ctx, s: *Stream) PE!?Specified {
    const a = ctx.arena;
    var list: std.ArrayList(v.IterationCount) = .empty;
    errdefer list.deinit(a);
    while (true) {
        if (s.eatIdent("infinite")) try list.append(a, .infinite) else {
            const n = numberNonNeg(ctx, s) orelse return null;
            try list.append(a, .{ .count = @floatCast(numeric.evalConstant(n) orelse return null) });
        }
        if (!s.eatComma()) break;
    }
    return spec(.animation_iteration_count, list.items);
}

fn parseScrollbarColor(ctx: Ctx, s: *Stream) PE!?Specified {
    if (s.eatIdent("auto")) return try specA(ctx.arena, .scrollbar_color, null);
    const thumb = parseColor(ctx, s) orelse return null;
    const track = parseColor(ctx, s) orelse return null;
    return try specA(ctx.arena, .scrollbar_color, .{ thumb, track });
}

fn parseScrollbarGutter(s: *Stream) ?Specified {
    if (s.eatIdent("auto")) return spec(.scrollbar_gutter, .auto);
    var stable = false;
    var both = false;
    while (s.ident()) |id_| {
        if (std.ascii.eqlIgnoreCase(id_, "stable") and !stable) stable = true else if (std.ascii.eqlIgnoreCase(id_, "both-edges") and !both) both = true else return null;
    }
    if (!stable) return null;
    return spec(.scrollbar_gutter, if (both) .stable_both_edges else .stable);
}

fn parseContainerName(ctx: Ctx, s: *Stream) PE!?Specified {
    const a = ctx.arena;
    if (s.eatIdent("none")) return spec(.container_name, &.{});
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(a);
    while (s.ident()) |n| {
        if (isReservedIdent(n) or std.ascii.eqlIgnoreCase(n, "and") or std.ascii.eqlIgnoreCase(n, "or") or std.ascii.eqlIgnoreCase(n, "not")) return null;
        try list.append(a, n);
    }
    if (list.items.len == 0) return null;
    return spec(.container_name, list.items);
}

fn parseContainIntrinsic(ctx: Ctx, s: *Stream, comptime pid: Id) ?Specified {
    const T = props.Spec(pid);
    if (s.eatIdent("none")) return spec(pid, T.none);
    if (s.eatIdent("auto")) {
        if (s.eatIdent("none")) return spec(pid, T.auto_none);
        const l = lengthNonNeg(ctx, s) orelse return null;
        return spec(pid, .{ .auto_length = l });
    }
    const l = lengthNonNeg(ctx, s) orelse return null;
    return spec(pid, .{ .length = l });
}

fn parseWillChange(ctx: Ctx, s: *Stream) PE!?Specified {
    const a = ctx.arena;
    if (s.eatIdent("auto")) return spec(.will_change, &.{});
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(a);
    while (true) {
        const n = s.ident() orelse return null;
        if (std.ascii.eqlIgnoreCase(n, "will-change") or std.ascii.eqlIgnoreCase(n, "none") or std.ascii.eqlIgnoreCase(n, "all") or std.ascii.eqlIgnoreCase(n, "auto")) return null;
        try list.append(a, try lower(a, n));
        if (!s.eatComma()) break;
    }
    return spec(.will_change, list.items);
}

fn parseZoom(ctx: Ctx, s: *Stream) ?Specified {
    const a = ctx.arena;
    if (s.eatIdent("normal") or s.eatIdent("reset")) return spec(.zoom, 1);
    const n = s.numberOrPercent(a) orelse return null;
    const val = numeric.evalConstant(percentToNumber(n)) orelse return null;
    if (val < 0) return null;
    return spec(.zoom, if (val == 0) 1 else @floatCast(val));
}

fn parseUnicodeBidi(s: *Stream) ?Specified {
    if (s.eatIdent("-webkit-isolate")) return spec(.unicode_bidi, .isolate);
    if (s.eatIdent("-webkit-isolate-override")) return spec(.unicode_bidi, .isolate_override);
    if (s.eatIdent("-webkit-plaintext")) return spec(.unicode_bidi, .plaintext);
    return kwOf(.unicode_bidi, s);
}

fn parseWritingMode(s: *Stream) ?Specified {
    if (s.eatIdent("lr") or s.eatIdent("lr-tb") or s.eatIdent("rl") or s.eatIdent("rl-tb")) return spec(.writing_mode, .horizontal_tb);
    if (s.eatIdent("tb") or s.eatIdent("tb-rl")) return spec(.writing_mode, .vertical_rl);
    return kwOf(.writing_mode, s);
}

fn parseDisplay(s: *Stream) ?v.Display {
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
