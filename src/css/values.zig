//! CSS value types shared by the style system and layout.
//!
//! Complex values are defined once as functions of a `Phase`: the specified
//! form (as parsed, with unresolved units and colors) and the computed form
//! (lengths in px, colors resolved). `style/compute.zig` converts between
//! them generically.

const std = @import("std");
const numeric = @import("numeric.zig");
const color_mod = @import("color.zig");

pub const Numeric = numeric.Numeric;
pub const CssColor = color_mod.CssColor;
pub const ColorSpec = color_mod.Spec;

/// An 8-bit sRGB color (what the display list carries).
pub const Color = packed struct(u32) {
    r: u8,
    g: u8,
    b: u8,
    a: u8,

    pub const transparent: Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    pub const black: Color = .rgb(0, 0, 0);
    pub const white: Color = .rgb(255, 255, 255);

    pub fn rgb(r: u8, g: u8, b: u8) Color {
        return .{ .r = r, .g = g, .b = b, .a = 255 };
    }

    pub fn rgba(r: u8, g: u8, b: u8, a: u8) Color {
        return .{ .r = r, .g = g, .b = b, .a = a };
    }

    pub fn eql(a: Color, b: Color) bool {
        return @as(u32, @bitCast(a)) == @as(u32, @bitCast(b));
    }

    pub fn withAlpha(c: Color, factor: f32) Color {
        return .{ .r = c.r, .g = c.g, .b = c.b, .a = @intFromFloat(@round(@as(f32, @floatFromInt(c.a)) * std.math.clamp(factor, 0, 1))) };
    }
};

/// A computed <length-percentage>.
pub const LP = union(enum) {
    px: f32,
    percent: f32,
    /// Mixed or non-linear calc() with px and % leaves.
    calc: *const numeric.Node,

    pub const zero: LP = .{ .px = 0 };

    pub fn resolve(l: LP, basis: f32) f32 {
        return switch (l) {
            .px => |p| p,
            .percent => |p| basis * p / 100,
            .calc => |n| @floatCast(numeric.evalComputed(n.*, basis)),
        };
    }

    pub fn isZero(l: LP) bool {
        return switch (l) {
            .px => |p| p == 0,
            .percent => |p| p == 0,
            .calc => false,
        };
    }

    pub fn hasPercent(l: LP) bool {
        return l != .px;
    }
};

/// Computed <length-percentage> | auto | none | sizing keywords.
pub const ComputedSize = union(enum) {
    auto,
    none,
    px: f32,
    percent: f32,
    calc: *const numeric.Node,
    min_content,
    max_content,
    fit_content,
    stretch,
    /// flex-basis: content
    content,
    /// calc-size(fit-content, size) (UA only; the permission element).
    calc_size_fit_content,

    pub fn isAuto(s: ComputedSize) bool {
        return s == .auto;
    }

    pub fn eql(a: ComputedSize, b: ComputedSize) bool {
        return std.meta.eql(a, b);
    }

    pub fn isLength(s: ComputedSize) bool {
        return s == .px or s == .percent or s == .calc;
    }

    pub fn lp(s: ComputedSize) ?LP {
        return switch (s) {
            .px => |p| .{ .px = p },
            .percent => |p| .{ .percent = p },
            .calc => |c| .{ .calc = c },
            else => null,
        };
    }

    pub fn fromLP(l: LP) ComputedSize {
        return switch (l) {
            .px => |p| .{ .px = p },
            .percent => |p| .{ .percent = p },
            .calc => |c| .{ .calc = c },
        };
    }

    /// Resolves a length against a percentage basis (null if not a length).
    pub fn resolve(s: ComputedSize, basis: f32) ?f32 {
        return switch (s) {
            .px => |p| p,
            .percent => |p| basis * p / 100,
            .calc => |n| @floatCast(numeric.evalComputed(n.*, basis)),
            else => null,
        };
    }
};

/// Specified size.
pub const Size = union(enum) {
    auto,
    none,
    lp: Numeric,
    min_content,
    max_content,
    fit_content,
    stretch,
    content,
    calc_size_fit_content,
};

pub const Phase = struct {
    Len: type,
    LP: type,
    Color: type,
    Num: type,
};

pub const specified: Phase = .{ .Len = Numeric, .LP = Numeric, .Color = ColorSpec, .Num = Numeric };
pub const computed: Phase = .{ .Len = f32, .LP = LP, .Color = CssColor, .Num = f32 };

pub const SpecImage = ImageT(specified);
pub const Image = ImageT(computed);

// ----------------------------------------------------------------------
// Keyword enums

pub const Display = enum {
    none,
    contents,
    block,
    @"inline",
    inline_block,
    flow_root,
    list_item,
    inline_list_item,
    table,
    inline_table,
    table_row_group,
    table_header_group,
    table_footer_group,
    table_row,
    table_cell,
    table_column_group,
    table_column,
    table_caption,
    flex,
    inline_flex,
    grid,
    inline_grid,
    ruby,
    ruby_text,
    /// Legacy flexbox (laid out as flex).
    _webkit_box,
    _webkit_inline_box,

    pub fn isInlineLevel(d: Display) bool {
        return switch (d) {
            .@"inline", .inline_block, .inline_table, .inline_flex, .inline_grid, .inline_list_item, .ruby, .ruby_text, ._webkit_inline_box => true,
            else => false,
        };
    }

    pub fn isTablePart(d: Display) bool {
        return switch (d) {
            .table_row_group, .table_header_group, .table_footer_group, .table_row, .table_cell, .table_column_group, .table_column, .table_caption => true,
            else => false,
        };
    }

    pub fn isListItem(d: Display) bool {
        return d == .list_item or d == .inline_list_item;
    }

    pub fn isFlex(d: Display) bool {
        return d == .flex or d == .inline_flex or d == ._webkit_box or d == ._webkit_inline_box;
    }

    pub fn isGrid(d: Display) bool {
        return d == .grid or d == .inline_grid;
    }

    /// The blockified equivalent (CSS Display 3, "blockification").
    pub fn blockify(d: Display) Display {
        return switch (d) {
            .@"inline", .inline_block, .ruby, .ruby_text => .block,
            .inline_table => .table,
            .inline_flex => .flex,
            ._webkit_inline_box => ._webkit_box,
            .inline_grid => .grid,
            .inline_list_item => .list_item,
            .table_row_group, .table_header_group, .table_footer_group, .table_row, .table_cell, .table_column_group, .table_column, .table_caption => .block,
            else => d,
        };
    }

    /// The inlinified equivalent (for ruby / math contexts; unused mostly).
    pub fn inlinify(d: Display) Display {
        return switch (d) {
            .block, .flow_root => .inline_block,
            .table => .inline_table,
            .flex => .inline_flex,
            .grid => .inline_grid,
            .list_item => .inline_list_item,
            else => d,
        };
    }
};

pub const Position = enum { static, relative, absolute, fixed, sticky };
pub const Float = enum {
    none,
    left,
    right,
    inline_start,
    inline_end,

    /// The physical side (ltr).
    pub fn physical(f: Float) Float {
        return switch (f) {
            .inline_start => .left,
            .inline_end => .right,
            else => f,
        };
    }
};
pub const Clear = enum {
    none,
    left,
    right,
    both,
    inline_start,
    inline_end,

    pub fn physical(c: Clear) Clear {
        return switch (c) {
            .inline_start => .left,
            .inline_end => .right,
            else => c,
        };
    }
};
pub const BoxSizing = enum { content_box, border_box };
pub const Visibility = enum { visible, hidden, collapse };
pub const Overflow = enum {
    visible,
    hidden,
    clip,
    scroll,
    auto,

    pub fn isScrollContainer(o: Overflow) bool {
        return o == .hidden or o == .scroll or o == .auto;
    }
};

pub const BorderStyle = enum {
    none,
    hidden,
    dotted,
    dashed,
    solid,
    double,
    groove,
    ridge,
    inset,
    outset,

    pub fn isVisible(s: BorderStyle) bool {
        return s != .none and s != .hidden;
    }
};

pub const OutlineStyle = enum {
    auto,
    none,
    dotted,
    dashed,
    solid,
    double,
    groove,
    ridge,
    inset,
    outset,
};

pub const FontStyleKind = enum { normal, italic, oblique };
pub const FontStyle = struct {
    kind: FontStyleKind = .normal,
    /// Oblique angle in degrees.
    angle: f32 = 14,
};

pub const TextAlign = enum {
    start,
    end,
    left,
    right,
    center,
    justify,
    match_parent,
    /// -webkit-center: centers block-level children too (legacy `<center>`).
    _webkit_center,
    /// -webkit-left / -webkit-right: legacy align attribute values.
    _webkit_left,
    _webkit_right,
    /// -internal-center: used by `<th>`.
    _internal_center,
};

pub const TextAlignLast = enum { auto, start, end, left, right, center, justify, match_parent };

/// The combined `white-space` behavior (derived from white-space-collapse and
/// text-wrap-mode) used by layout.
pub const WhiteSpace = enum {
    normal,
    pre,
    nowrap,
    pre_wrap,
    pre_line,
    break_spaces,

    pub fn collapsesSpaces(ws: WhiteSpace) bool {
        return ws == .normal or ws == .nowrap or ws == .pre_line;
    }
    pub fn preservesNewlines(ws: WhiteSpace) bool {
        return ws != .normal and ws != .nowrap;
    }
    pub fn wraps(ws: WhiteSpace) bool {
        return ws != .pre and ws != .nowrap;
    }
};

pub const WhiteSpaceCollapse = enum { collapse, preserve, preserve_breaks, preserve_spaces, break_spaces };
pub const TextWrapMode = enum { wrap, nowrap };
pub const TextWrapStyle = enum { auto, balance, pretty, stable };
pub const OverflowWrap = enum { normal, break_word, anywhere };
pub const WordBreak = enum { normal, break_all, keep_all, break_word, auto_phrase };
/// `after-white-space` is Blink's -webkit-line-break value (UA sheet only,
/// for contenteditable).
pub const LineBreak = enum { auto, loose, normal, strict, anywhere, after_white_space };
pub const Hyphens = enum { none, manual, auto };
pub const TextTransform = enum { none, capitalize, uppercase, lowercase, full_width, full_size_kana };
pub const TextOverflow = enum { clip, ellipsis };
pub const TextDecorationStyle = enum { solid, double, dotted, dashed, wavy };
pub const TextDecorationSkipInk = enum { auto, none, all };
pub const TextRendering = enum { auto, optimizespeed, optimizelegibility, geometricprecision };
pub const TextBoxTrim = enum { none, trim_start, trim_end, trim_both };
pub const UserSelect = enum { auto, text, none, contain, all };
pub const ListStylePosition = enum { outside, inside };
pub const BorderCollapse = enum { separate, collapse };
pub const CaptionSide = enum { top, bottom };
pub const TableLayout = enum { auto, fixed };
pub const EmptyCells = enum { show, hide };
pub const FlexDirection = enum {
    row,
    row_reverse,
    column,
    column_reverse,

    pub fn isRow(d: FlexDirection) bool {
        return d == .row or d == .row_reverse;
    }
    pub fn isReverse(d: FlexDirection) bool {
        return d == .row_reverse or d == .column_reverse;
    }
};
pub const FlexWrap = enum { nowrap, wrap, wrap_reverse };
pub const ObjectFit = enum { fill, contain, cover, none, scale_down };
pub const ImageRendering = enum { auto, smooth, high_quality, pixelated, crisp_edges, _webkit_optimize_contrast };
pub const PointerEvents = enum { auto, none, visiblepainted, visiblefill, visiblestroke, visible, painted, fill, stroke, all, bounding_box };
pub const Resize = enum { none, both, horizontal, vertical, block, @"inline" };
pub const Isolation = enum { auto, isolate };
pub const BlendMode = enum { normal, multiply, screen, overlay, darken, lighten, color_dodge, color_burn, hard_light, soft_light, difference, exclusion, hue, saturation, color, luminosity, plus_lighter };
pub const BackfaceVisibility = enum { visible, hidden };
pub const TransformStyle = enum { flat, preserve_3d };
pub const TransformBox = enum { content_box, border_box, fill_box, stroke_box, view_box };
pub const FontKerning = enum { auto, normal, none };
pub const FontOpticalSizing = enum { auto, none };
pub const FontVariantCaps = enum { normal, small_caps, all_small_caps, petite_caps, all_petite_caps, unicase, titling_caps };
pub const AutoNone = enum { auto, none };
pub const ScrollBehavior = enum { auto, smooth };
pub const ScrollbarWidth = enum { auto, thin, none };
pub const ScrollbarGutter = enum { auto, stable, stable_both_edges };
pub const ColumnFill = enum { auto, balance, balance_all };
pub const ColumnSpan = enum { none, all };
pub const ContentVisibility = enum { visible, auto, hidden };
pub const ContainerType = enum { normal, size, inline_size, scroll_state };
pub const Direction = enum { ltr, rtl };
pub const UnicodeBidi = enum { normal, embed, bidi_override, isolate, isolate_override, plaintext };
pub const WritingMode = enum { horizontal_tb, vertical_rl, vertical_lr, sideways_rl, sideways_lr };
pub const Appearance = enum {
    none,
    auto,
    // Compatibility values.
    button,
    checkbox,
    listbox,
    menulist,
    menulist_button,
    meter,
    progress_bar,
    push_button,
    radio,
    searchfield,
    slider_horizontal,
    square_button,
    textarea,
    textfield,
    base_select,
    // Chromium internal appearances (UA sheet only).
    _internal_media_control,
    inner_spin_button,
    media_slider,
    media_sliderthumb,
    media_volume_slider,
    media_volume_sliderthumb,
    searchfield_cancel_button,
    slider_vertical,
    sliderthumb_horizontal,
    sliderthumb_vertical,
};
pub const CursorKeyword = enum { auto, default, none, context_menu, help, pointer, progress, wait, cell, crosshair, text, vertical_text, alias, copy, move, no_drop, not_allowed, grab, grabbing, e_resize, n_resize, ne_resize, nw_resize, s_resize, se_resize, sw_resize, w_resize, ew_resize, ns_resize, nesw_resize, nwse_resize, col_resize, row_resize, all_scroll, zoom_in, zoom_out, _webkit_grab, _webkit_grabbing, _webkit_zoom_in, _webkit_zoom_out };
pub const VisualBox = enum { content_box, padding_box, border_box };
pub const BoxEdge = enum {
    border_box,
    padding_box,
    content_box,
    text,
    border_area,
    // mask-clip / mask-origin / clip-path extras
    fill_box,
    stroke_box,
    view_box,
    margin_box,
    no_clip,
};
pub const Attachment = enum { scroll, fixed, local };
pub const RepeatStyle = enum { repeat, space, round, no_repeat };
pub const ImageRepeat = enum { stretch, repeat, round, space };
pub const MaskMode = enum { alpha, luminance, match_source };
pub const CompositeOp = enum { add, subtract, intersect, exclude };
pub const TransitionBehavior = enum { normal, allow_discrete };
pub const AnimationDirection = enum { normal, reverse, alternate, alternate_reverse };
pub const AnimationFillMode = enum { none, forwards, backwards, both };
pub const AnimationPlayState = enum { running, paused };
pub const AnimationComposition = enum { replace, add, accumulate };
pub const FillRule = enum { nonzero, evenodd };

// ----------------------------------------------------------------------
// Structured values

pub const VerticalAlign = union(enum) {
    baseline,
    sub,
    super,
    top,
    text_top,
    middle,
    /// -webkit-baseline-middle (img align=middle)
    baseline_middle,
    bottom,
    text_bottom,
    length: Numeric,
};

pub const ComputedVerticalAlign = union(enum) {
    baseline,
    sub,
    super,
    top,
    text_top,
    middle,
    /// -webkit-baseline-middle (img align=middle)
    baseline_middle,
    bottom,
    text_bottom,
    px: f32,
    percent: f32,
    calc: *const numeric.Node,
};

pub const LineHeight = union(enum) {
    normal,
    number: Numeric,
    length: Numeric,
};

pub const ComputedLineHeight = union(enum) {
    normal,
    number: f32,
    px: f32,
};

pub const FontSize = union(enum) {
    length: Numeric,
    smaller,
    larger,
    /// Keyword sizes: xx-small .. xxx-large, indexes 1..8 (medium = 4).
    keyword: u8,
    /// `font: -webkit-small-control` size.
    small_control,
    /// Generic math size (font-size: math).
    math,
};

pub const FontWeight = union(enum) {
    absolute: f32,
    bolder,
    lighter,
};

pub const TextDecorationLine = packed struct(u8) {
    underline: bool = false,
    overline: bool = false,
    line_through: bool = false,
    blink: bool = false,
    spelling_error: bool = false,
    grammar_error: bool = false,
    _pad: u2 = 0,

    pub fn any(t: TextDecorationLine) bool {
        return t.underline or t.overline or t.line_through or t.spelling_error or t.grammar_error;
    }
};

pub const UnderlinePosition = packed struct(u8) {
    from_font: bool = false,
    under: bool = false,
    left: bool = false,
    right: bool = false,
    _pad: u4 = 0,
};

pub fn TextIndentT(comptime P: Phase) type {
    return struct {
        len: P.LP,
        hanging: bool = false,
        each_line: bool = false,
    };
}

pub const ComputedTextIndent = struct {
    len: ComputedSize = .{ .px = 0 },
    hanging: bool = false,
    each_line: bool = false,
};

pub fn AutoOrLP(comptime P: Phase) type {
    return union(enum) { auto, lp: P.LP };
}

pub fn ThicknessT(comptime P: Phase) type {
    return union(enum) { auto, from_font, lp: P.LP };
}

pub fn TabSizeT(comptime P: Phase) type {
    return union(enum) { number: P.Num, length: P.Len };
}

/// Text box edge: `auto` or one/two metrics.
pub const TextEdge = enum { text, cap, ex, ideographic, ideographic_ink, alphabetic };
pub const TextBoxEdge = struct {
    auto: bool = true,
    over: TextEdge = .text,
    under: ?TextEdge = null,
};

pub const ListStyleKeyword = enum {
    none,
    disc,
    circle,
    square,
    decimal,
    decimal_leading_zero,
    lower_roman,
    upper_roman,
    lower_alpha,
    upper_alpha,
    lower_latin,
    upper_latin,
    lower_greek,
    lower_armenian,
    upper_armenian,
    armenian,
    georgian,
    hebrew,
    hiragana,
    katakana,
    hiragana_iroha,
    katakana_iroha,
    cjk_decimal,
    cjk_earthly_branch,
    cjk_heavenly_stem,
    cjk_ideographic,
    disclosure_open,
    disclosure_closed,
    arabic_indic,
    bengali,
    devanagari,
    persian,
    thai,
};

pub const ListStyleType = union(enum) {
    keyword: ListStyleKeyword,
    string: []const u8,
    /// A @counter-style name (rendered as decimal unless defined).
    custom: []const u8,

    pub const disc: ListStyleType = .{ .keyword = .disc };

    pub fn isNone(t: ListStyleType) bool {
        return t == .keyword and t.keyword == .none;
    }

    pub fn kw(t: ListStyleType) ?ListStyleKeyword {
        return if (t == .keyword) t.keyword else null;
    }

    pub fn isSymbol(t: ListStyleType) bool {
        return switch (t) {
            .keyword => |k| switch (k) {
                .disc, .circle, .square, .disclosure_open, .disclosure_closed => true,
                else => false,
            },
            else => false,
        };
    }

    pub fn isDisclosure(t: ListStyleType) bool {
        return t == .keyword and (t.keyword == .disclosure_open or t.keyword == .disclosure_closed);
    }

    pub fn eql(a: ListStyleType, b: ListStyleType) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .keyword => |k| k == b.keyword,
            .string => |s| std.mem.eql(u8, s, b.string),
            .custom => |s| std.mem.eql(u8, s, b.custom),
        };
    }
};

pub const ContentItem = union(enum) {
    string: []const u8,
    url: []const u8,
    counter: struct { name: []const u8, style: ListStyleType },
    counters: struct { name: []const u8, sep: []const u8, style: ListStyleType },
    attr: []const u8,
    open_quote,
    close_quote,
    no_open_quote,
    no_close_quote,
};

pub const Content = union(enum) {
    normal,
    none,
    list: struct { items: []const ContentItem, alt: []const ContentItem = &.{} },

    pub fn isQuote(c: Content) bool {
        if (c != .list) return false;
        for (c.list.items) |it| switch (it) {
            .open_quote, .close_quote, .no_open_quote, .no_close_quote => return true,
            else => {},
        };
        return false;
    }
};

pub const Quotes = union(enum) {
    auto,
    none,
    pairs: []const [2][]const u8,
};

pub const CounterEntry = struct {
    name: []const u8,
    value: i32,
    /// counter-reset: reversed(name)
    reversed: bool = false,
    /// counter-reset: the value was omitted (reversed counters count down from the item count).
    implicit: bool = false,
};

pub const FontSizeAdjust = struct {
    metric: enum { ex_height, cap_height, ch_width, ic_width, ic_height } = .ex_height,
    value: f32,
    /// from-font (resolved against the primary font when computed).
    from_font: bool = false,
};

pub const AspectRatio = struct {
    auto: bool = true,
    ratio: ?[2]f32 = null,
};

pub const ColorScheme = struct {
    light: bool = false,
    dark: bool = false,
    only: bool = false,
    /// Order matters for serialization: dark listed first.
    dark_first: bool = false,

    pub fn isNormal(c: ColorScheme) bool {
        return !c.light and !c.dark and !c.only;
    }
};

pub const FontVariantNumeric = packed struct(u16) {
    lining_nums: bool = false,
    oldstyle_nums: bool = false,
    proportional_nums: bool = false,
    tabular_nums: bool = false,
    diagonal_fractions: bool = false,
    stacked_fractions: bool = false,
    ordinal: bool = false,
    slashed_zero: bool = false,
    _pad: u8 = 0,
};

pub const FontVariantLigatures = struct {
    none: bool = false,
    /// null = default; true = enabled; false = disabled ("no-…").
    common: ?bool = null,
    discretionary: ?bool = null,
    historical: ?bool = null,
    contextual: ?bool = null,
};

pub const FeatureTag = struct { tag: [4]u8, value: f32 };

pub const Contain = packed struct(u8) {
    size: bool = false,
    inline_size: bool = false,
    layout: bool = false,
    style: bool = false,
    paint: bool = false,
    _pad: u3 = 0,

    pub fn isNone(c: Contain) bool {
        return !c.size and !c.inline_size and !c.layout and !c.style and !c.paint;
    }
};

pub const IntrinsicSize = union(enum) {
    none,
    length: f32,
    auto_length: f32,
    auto_none,
};

pub const Cursor = struct {
    images: []const struct { url: []const u8, hotspot: ?[2]f32 } = &.{},
    keyword: CursorKeyword = .auto,
};

pub const ContainIntrinsic = IntrinsicSize;

// --- Alignment

pub const AlignKeyword = enum {
    auto,
    normal,
    stretch,
    baseline,
    last_baseline,
    center,
    start,
    end,
    self_start,
    self_end,
    flex_start,
    flex_end,
    left,
    right,
    space_between,
    space_around,
    space_evenly,
    anchor_center,
    legacy,
};

pub const OverflowAlign = enum { default, safe, unsafe };

pub const Align = struct {
    kw: AlignKeyword = .normal,
    overflow: OverflowAlign = .default,
    /// `legacy` combined with left/right/center (justify-items).
    legacy: ?AlignKeyword = null,
    /// For distributions with a fallback position (`space-between center` isn't valid; unused).
    first: bool = false,
};

// --- Background and masks

pub const PosEdge = enum { left, center, right, top, bottom };

pub fn PosComponentT(comptime P: Phase) type {
    return struct {
        /// The edge the offset is measured from (left/top = start).
        edge: PosEdge,
        offset: P.LP,
        /// The edge keyword was written explicitly (affects serialization).
        explicit_edge: bool = false,
    };
}

pub fn PositionT(comptime P: Phase) type {
    return struct {
        x: PosComponentT(P),
        y: PosComponentT(P),
    };
}

pub fn BgSizeT(comptime P: Phase) type {
    return union(enum) {
        cover,
        contain,
        explicit: [2]AutoOrLP(P),
    };
}

// --- Images and gradients

pub const GradientKind = enum { linear, radial, conic };
pub const RadialShape = enum { circle, ellipse };
pub const RadialExtent = enum { closest_side, closest_corner, farthest_side, farthest_corner };

pub fn ColorStopT(comptime P: Phase) type {
    return struct {
        /// null for a color hint (interpolation midpoint).
        color: ?P.Color,
        /// Position (percent/length; angles for conic as degrees in `px`).
        pos: ?P.LP = null,
        /// Second position (`red 10% 20%` is two stops).
        pos2: ?P.LP = null,
    };
}

pub fn GradientT(comptime P: Phase) type {
    return struct {
        kind: GradientKind,
        repeating: bool = false,
        /// linear: angle in degrees (to-side forms resolved later unless corner).
        angle: f32 = 180,
        /// linear: `to top right` corner form (resolved with the box aspect ratio).
        to_corner: ?[2]PosEdge = null,
        /// The direction was written as a keyword side (`to left`).
        to_side: bool = false,
        /// The gradient line direction was specified at all.
        has_direction: bool = false,
        radial_shape: RadialShape = .ellipse,
        radial_extent: RadialExtent = .farthest_corner,
        /// Explicit radial size: radius (circle) or radii (ellipse).
        radial_size: ?[2]P.LP = null,
        shape_explicit: bool = false,
        position: ?PositionT(P) = null,
        conic_from: f32 = 0,
        interpolation: color_mod.Space = .srgb,
        hue: color_mod.HueMethod = .shorter,
        /// The interpolation method was written explicitly.
        has_interpolation: bool = false,
        stops: []const ColorStopT(P),
    };
}

pub fn ImageT(comptime P: Phase) type {
    return union(enum) {
        none,
        /// URL as written (resolved against the stylesheet's base URL at parse time).
        url: []const u8,
        gradient: *const GradientT(P),
        /// image-set(): the candidates, and the one chosen for a 1x display.
        image_set: *const ImageSetT(P),

        /// The image to use (an image-set()'s chosen candidate).
        pub fn resolved(img: @This()) @This() {
            return switch (img) {
                .image_set => |s| s.options[s.chosen].image,
                else => img,
            };
        }
    };
}

pub fn ImageSetT(comptime P: Phase) type {
    return struct {
        options: []const ImageSetOptionT(P),
        chosen: usize = 0,
    };
}

pub fn ImageSetOptionT(comptime P: Phase) type {
    return struct {
        image: ImageT(P),
        /// Resolution in dppx.
        res: f32 = 1,
    };
}


pub fn ShadowT(comptime P: Phase) type {
    return struct {
        x: P.Len,
        y: P.Len,
        blur: P.Len,
        spread: P.Len,
        color: P.Color,
        inset: bool = false,
    };
}

pub const Shadow = ShadowT(computed);

// --- Transforms

pub const TransformOp = enum {
    matrix,
    matrix3d,
    translate,
    translate_x,
    translate_y,
    translate_z,
    translate3d,
    scale,
    scale_x,
    scale_y,
    scale_z,
    scale3d,
    rotate,
    rotate_x,
    rotate_y,
    rotate_z,
    rotate3d,
    skew,
    skew_x,
    skew_y,
    perspective,
};

pub fn TransformFnT(comptime P: Phase) type {
    return struct {
        op: TransformOp,
        /// translate*: lengths/percentages.
        lps: [3]P.LP = .{ zeroOf(P.LP), zeroOf(P.LP), zeroOf(P.LP) },
        /// Numbers (scale, matrix, rotate3d axis) and angles in degrees.
        nums: [16]f32 = @splat(0),
        n_nums: u8 = 0,
        /// perspective(): length or none (null).
        persp: ?P.Len = null,
    };
}

fn zeroOf(comptime T: type) T {
    if (T == Numeric) return Numeric.px(0);
    if (T == LP) return LP.zero;
    if (T == f32) return 0;
    @compileError("zeroOf");
}

pub fn TranslateT(comptime P: Phase) type {
    return struct { x: P.LP, y: P.LP, z: P.Len, n: u8 };
}

pub const Rotate = struct {
    axis: [3]f32 = .{ 0, 0, 1 },
    /// The axis was written (x/y/z keyword or vector).
    axis_kw: enum { none, x, y, z, vector } = .none,
    angle: f32,
};

pub const Scale = struct { v: [3]f32, n: u8 };

pub fn OriginT(comptime P: Phase) type {
    return struct { x: P.LP, y: P.LP, z: P.Len };
}

// --- Filters

pub const FilterOp = enum { blur, brightness, contrast, grayscale, hue_rotate, invert, opacity, saturate, sepia, drop_shadow, url };

pub fn FilterFnT(comptime P: Phase) type {
    return struct {
        op: FilterOp,
        /// blur radius (length), amounts (numbers), hue-rotate (deg).
        amount: P.Num,
        shadow: ?ShadowT(P) = null,
        url: []const u8 = "",
    };
}

// --- Clip path

pub fn ShapeRadiusT(comptime P: Phase) type {
    return union(enum) { lp: P.LP, closest_side, farthest_side };
}

pub fn BasicShapeT(comptime P: Phase) type {
    return union(enum) {
        inset: struct { offsets: [4]P.LP, radii: [4][2]P.LP },
        circle: struct { r: ShapeRadiusT(P), at: ?PositionT(P) },
        ellipse: struct { rx: ShapeRadiusT(P), ry: ShapeRadiusT(P), at: ?PositionT(P) },
        polygon: struct { fill: FillRule, points: []const [2]P.LP },
        path: struct { fill: FillRule, d: []const u8 },
        /// rect()/xywh(): converted to an inset with these source values.
        rect: struct { edges: [4]AutoOrLP(P), radii: [4][2]P.LP },
        xywh: struct { v: [4]P.LP, radii: [4][2]P.LP },
    };
}

pub fn ClipPathT(comptime P: Phase) type {
    return union(enum) {
        none,
        url: []const u8,
        /// (Boxed: a shape is large, and rare.)
        shape: *const ClipShapeT(P),
    };
}

pub fn ClipShapeT(comptime P: Phase) type {
    return struct { shape: ?BasicShapeT(P), box: ?BoxEdge };
}

// --- Grid

pub fn BreadthT(comptime P: Phase) type {
    return union(enum) {
        lp: P.LP,
        fr: f32,
        auto,
        min_content,
        max_content,
    };
}

pub fn TrackSizeT(comptime P: Phase) type {
    return union(enum) {
        breadth: BreadthT(P),
        minmax: [2]BreadthT(P),
        fit_content: P.LP,
    };
}

pub fn TrackEntryT(comptime P: Phase) type {
    return union(enum) {
        names: []const []const u8,
        size: TrackSizeT(P),
        repeat: struct {
            /// 0 = auto-fill, -1 = auto-fit, >0 count.
            count: i32,
            entries: []const TrackEntryNoRepeat(P),
        },
    };
}

pub fn TrackEntryNoRepeat(comptime P: Phase) type {
    return union(enum) {
        names: []const []const u8,
        size: TrackSizeT(P),
    };
}

pub fn TrackListT(comptime P: Phase) type {
    return union(enum) {
        none,
        list: []const TrackEntryT(P),
        subgrid: []const []const []const u8,
        masonry,
    };
}

pub const GridArea = struct { name: []const u8, row_start: u32, row_end: u32, col_start: u32, col_end: u32 };

pub const GridAreas = struct {
    rows: []const []const u8,
    columns: u32,
    areas: []const GridArea,
};

pub const GridLine = struct {
    auto: bool = true,
    span: bool = false,
    /// Line number (0 = unspecified).
    int: i32 = 0,
    name: ?[]const u8 = null,
};

pub const GridAutoFlow = struct {
    column: bool = false,
    dense: bool = false,
};

// --- Transitions and animations

pub const StepPosition = enum { jump_start, jump_end, jump_none, jump_both, start, end };

pub const Easing = union(enum) {
    linear,
    ease,
    ease_in,
    ease_out,
    ease_in_out,
    step_start,
    step_end,
    cubic_bezier: [4]f32,
    steps: struct { n: i32, pos: StepPosition },
    /// linear(): points with output and input progress (input filled in).
    linear_fn: []const [2]f32,

    pub fn eql(a: Easing, b: Easing) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .cubic_bezier => |x| std.mem.eql(f32, &x, &b.cubic_bezier),
            .steps => |x| x.n == b.steps.n and x.pos == b.steps.pos,
            .linear_fn => |x| x.len == b.linear_fn.len,
            else => true,
        };
    }

    /// Applies the timing function to progress `t` in [0, 1].
    pub fn apply(e: Easing, t: f64, before_flag: bool) f64 {
        return switch (e) {
            .linear => t,
            .ease => cubicBezier(.{ 0.25, 0.1, 0.25, 1 }, t),
            .ease_in => cubicBezier(.{ 0.42, 0, 1, 1 }, t),
            .ease_out => cubicBezier(.{ 0, 0, 0.58, 1 }, t),
            .ease_in_out => cubicBezier(.{ 0.42, 0, 0.58, 1 }, t),
            .cubic_bezier => |c| cubicBezier(c, t),
            .step_start => steps(1, .jump_start, t, before_flag),
            .step_end => steps(1, .jump_end, t, before_flag),
            .steps => |s| steps(s.n, s.pos, t, before_flag),
            .linear_fn => |pts| linearFn(pts, t),
        };
    }
};

fn cubicBezier(c: [4]f32, t: f64) f64 {
    if (t <= 0 or t >= 1) {
        // Extrapolate linearly using the end tangents.
        if (t <= 0) {
            if (c[0] > 0) return t * c[1] / c[0];
            if (c[1] == 0 and c[2] > 0) return t * c[3] / c[2];
            return 0;
        }
        if (c[2] < 1) return 1 + (t - 1) * (c[3] - 1) / (c[2] - 1);
        if (c[2] == 1 and c[0] < 1) return 1 + (t - 1) * (c[1] - 1) / (c[0] - 1);
        return 1;
    }
    const x1: f64 = c[0];
    const y1: f64 = c[1];
    const x2: f64 = c[2];
    const y2: f64 = c[3];
    const bx = struct {
        fn f(u: f64, a: f64, b: f64) f64 {
            return 3 * a * u * (1 - u) * (1 - u) + 3 * b * u * u * (1 - u) + u * u * u;
        }
    }.f;
    // Solve x(u) = t by bisection + Newton.
    var lo: f64 = 0;
    var hi: f64 = 1;
    var u: f64 = t;
    for (0..40) |_| {
        const x = bx(u, x1, x2);
        if (@abs(x - t) < 1e-9) break;
        if (x < t) lo = u else hi = u;
        u = (lo + hi) / 2;
    }
    return bx(u, y1, y2);
}

fn steps(n_in: i32, pos: StepPosition, t: f64, before_flag: bool) f64 {
    const n: f64 = @floatFromInt(@max(n_in, 1));
    var current = @floor(t * n);
    if (pos == .jump_start or pos == .start or pos == .jump_both) current += 1;
    if (before_flag and @mod(t * n, 1) == 0) current -= 1;
    if (t >= 0 and current < 0) current = 0;
    var jumps = n;
    if (pos == .jump_none) jumps = n - 1 else if (pos == .jump_both) jumps = n + 1;
    if (t <= 1 and current > jumps) current = jumps;
    return current / jumps;
}

fn linearFn(pts: []const [2]f32, t: f64) f64 {
    if (pts.len == 0) return t;
    if (pts.len == 1) return pts[0][0];
    var i: usize = 0;
    while (i + 2 < pts.len and t > pts[i + 1][1]) i += 1;
    const a = pts[i];
    const b = pts[i + 1];
    if (b[1] == a[1]) return b[0];
    return a[0] + (b[0] - a[0]) * (t - a[1]) / (b[1] - a[1]);
}

pub const TransitionProperty = union(enum) {
    all,
    none,
    /// A property name (as written, lowercased) or custom ident.
    name: []const u8,
};

pub const IterationCount = union(enum) { infinite, count: f32 };

/// Box sides in physical order.
pub const Side = enum(u2) { top, right, bottom, left };

pub fn Sides(comptime T: type) type {
    return struct {
        top: T,
        right: T,
        bottom: T,
        left: T,

        pub fn all(v: T) @This() {
            return .{ .top = v, .right = v, .bottom = v, .left = v };
        }
    };
}

// Border image.
pub fn NumOrLP(comptime P: Phase) type {
    return union(enum) { number: f32, lp: P.LP, auto };
}

pub const BorderImageSlice = struct {
    /// Numbers (`pct` false) or percentages per side.
    v: [4]f32 = .{ 100, 100, 100, 100 },
    pct: [4]bool = .{ true, true, true, true },
    fill: bool = false,
};

pub fn OutsetT(comptime P: Phase) type {
    return union(enum) { number: f32, length: P.Len };
}

pub const OverflowClipMargin = struct {
    box: ?VisualBox = null,
    len: f32 = 0,
};

pub const TextOverflowValue = TextOverflow;

pub fn ScrollbarColorT(comptime P: Phase) type {
    return ?[2]P.Color;
}

test {
    _ = Easing;
}
