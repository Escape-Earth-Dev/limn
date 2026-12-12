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
const ColorSpec = color_mod.Spec;

// The values of the files split off from this one, so `values.X` names them all.
const values_text = @import("values_text.zig");
const values_graphics = @import("values_graphics.zig");
const values_anim = @import("values_anim.zig");
pub const VerticalAlign = values_text.VerticalAlign;
pub const ComputedVerticalAlign = values_text.ComputedVerticalAlign;
pub const LineHeight = values_text.LineHeight;
pub const ComputedLineHeight = values_text.ComputedLineHeight;
pub const FontSize = values_text.FontSize;
pub const FontWeight = values_text.FontWeight;
pub const TextDecorationLine = values_text.TextDecorationLine;
pub const UnderlinePosition = values_text.UnderlinePosition;
pub const TextIndentT = values_text.TextIndentT;
pub const ComputedTextIndent = values_text.ComputedTextIndent;
pub const AutoOrLP = values_text.AutoOrLP;
pub const ThicknessT = values_text.ThicknessT;
pub const TabSizeT = values_text.TabSizeT;
pub const TextEdge = values_text.TextEdge;
pub const TextBoxEdge = values_text.TextBoxEdge;
pub const ListStyleKeyword = values_text.ListStyleKeyword;
pub const ListStyleType = values_text.ListStyleType;
pub const ContentItem = values_text.ContentItem;
pub const Content = values_text.Content;
pub const Quotes = values_text.Quotes;
pub const CounterEntry = values_text.CounterEntry;
pub const FontSizeAdjust = values_text.FontSizeAdjust;
pub const AspectRatio = values_text.AspectRatio;
pub const ColorScheme = values_text.ColorScheme;
pub const FontVariantNumeric = values_text.FontVariantNumeric;
pub const FontVariantLigatures = values_text.FontVariantLigatures;
pub const FeatureTag = values_text.FeatureTag;
pub const Contain = values_text.Contain;
pub const IntrinsicSize = values_text.IntrinsicSize;
pub const Cursor = values_text.Cursor;
pub const ContainIntrinsic = values_text.ContainIntrinsic;
pub const PosEdge = values_graphics.PosEdge;
pub const PosComponentT = values_graphics.PosComponentT;
pub const PositionT = values_graphics.PositionT;
pub const BgSizeT = values_graphics.BgSizeT;
pub const GradientKind = values_graphics.GradientKind;
pub const RadialShape = values_graphics.RadialShape;
pub const RadialExtent = values_graphics.RadialExtent;
pub const ColorStopT = values_graphics.ColorStopT;
pub const GradientT = values_graphics.GradientT;
pub const ImageT = values_graphics.ImageT;
pub const ImageSetT = values_graphics.ImageSetT;
pub const ImageSetOptionT = values_graphics.ImageSetOptionT;
pub const ShadowT = values_graphics.ShadowT;
pub const Shadow = values_graphics.Shadow;
pub const TransformOp = values_graphics.TransformOp;
pub const TransformFnT = values_graphics.TransformFnT;
pub const TranslateT = values_graphics.TranslateT;
pub const Rotate = values_graphics.Rotate;
pub const Scale = values_graphics.Scale;
pub const OriginT = values_graphics.OriginT;
pub const FilterOp = values_graphics.FilterOp;
pub const FilterFnT = values_graphics.FilterFnT;
pub const ShapeRadiusT = values_graphics.ShapeRadiusT;
pub const BasicShapeT = values_graphics.BasicShapeT;
pub const ClipPathT = values_graphics.ClipPathT;
pub const ClipShapeT = values_graphics.ClipShapeT;
pub const StepPosition = values_anim.StepPosition;
pub const Easing = values_anim.Easing;
pub const TransitionProperty = values_anim.TransitionProperty;
pub const IterationCount = values_anim.IterationCount;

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

    fn hasPercent(l: LP) bool {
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

    fn isAuto(s: ComputedSize) bool {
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
            .none, .contents, .block, .flow_root, .list_item, .table, .table_row_group, .table_header_group, .table_footer_group, .table_row, .table_cell, .table_column_group, .table_column, .table_caption, .flex, .grid, ._webkit_box => false,
        };
    }

    pub fn isTablePart(d: Display) bool {
        return switch (d) {
            .table_row_group, .table_header_group, .table_footer_group, .table_row, .table_cell, .table_column_group, .table_column, .table_caption => true,
            .none, .contents, .block, .@"inline", .inline_block, .flow_root, .list_item, .inline_list_item, .table, .inline_table, .flex, .inline_flex, .grid, .inline_grid, .ruby, .ruby_text, ._webkit_box, ._webkit_inline_box => false,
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
            .none, .contents, .block, .flow_root, .list_item, .table, .flex, .grid, ._webkit_box => d,
        };
    }

    /// The inlinified equivalent (for ruby / math contexts; unused mostly).
    fn inlinify(d: Display) Display {
        return switch (d) {
            .block, .flow_root => .inline_block,
            .table => .inline_table,
            .flex => .inline_flex,
            .grid => .inline_grid,
            .list_item => .inline_list_item,
            .none, .contents, .@"inline", .inline_block, .inline_list_item, .inline_table, .table_row_group, .table_header_group, .table_footer_group, .table_row, .table_cell, .table_column_group, .table_column, .table_caption, .inline_flex, .inline_grid, .ruby, .ruby_text, ._webkit_box, ._webkit_inline_box => d,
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
            .none, .left, .right => f,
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
            .none, .left, .right, .both => c,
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
    fn preservesNewlines(ws: WhiteSpace) bool {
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

// --- Grid

pub fn BreadthT(comptime phase: Phase) type {
    return union(enum) {
        lp: phase.LP,
        fr: f32,
        auto,
        min_content,
        max_content,
    };
}

pub fn TrackSizeT(comptime phase: Phase) type {
    return union(enum) {
        breadth: BreadthT(phase),
        minmax: [2]BreadthT(phase),
        fit_content: phase.LP,
    };
}

pub fn TrackEntryT(comptime phase: Phase) type {
    return union(enum) {
        names: []const []const u8,
        size: TrackSizeT(phase),
        repeat: struct {
            /// 0 = auto-fill, -1 = auto-fit, >0 count.
            count: i32,
            entries: []const TrackEntryNoRepeat(phase),
        },
    };
}

pub fn TrackEntryNoRepeat(comptime phase: Phase) type {
    return union(enum) {
        names: []const []const u8,
        size: TrackSizeT(phase),
    };
}

pub fn TrackListT(comptime phase: Phase) type {
    return union(enum) {
        none,
        list: []const TrackEntryT(phase),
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

/// Box sides in physical order.
pub const Side = enum(u2) { top, right, bottom, left };

// Border image.
pub fn NumOrLP(comptime phase: Phase) type {
    return union(enum) { number: f32, lp: phase.LP, auto };
}

pub const BorderImageSlice = struct {
    /// Numbers (`pct` false) or percentages per side.
    v: [4]f32 = .{ 100, 100, 100, 100 },
    pct: [4]bool = .{ true, true, true, true },
    fill: bool = false,
};

pub fn OutsetT(comptime phase: Phase) type {
    return union(enum) { number: f32, length: phase.Len };
}

pub const OverflowClipMargin = struct {
    box: ?VisualBox = null,
    len: f32 = 0,
};

pub fn ScrollbarColorT(comptime phase: Phase) type {
    return ?[2]phase.Color;
}
