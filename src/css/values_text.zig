//! Structured values of text, fonts, lists, generated content and boxes
//! (re-exported by values.zig).

const std = @import("std");
const numeric = @import("numeric.zig");
const values = @import("values.zig");
const Numeric = values.Numeric;
const ComputedSize = values.ComputedSize;
const Phase = values.Phase;
const CursorKeyword = values.CursorKeyword;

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

pub fn TextIndentT(comptime phase: Phase) type {
    return struct {
        len: phase.LP,
        hanging: bool = false,
        each_line: bool = false,
    };
}

pub const ComputedTextIndent = struct {
    len: ComputedSize = .{ .px = 0 },
    hanging: bool = false,
    each_line: bool = false,
};

pub fn AutoOrLP(comptime phase: Phase) type {
    return union(enum) { auto, lp: phase.LP };
}

pub fn ThicknessT(comptime phase: Phase) type {
    return union(enum) { auto, from_font, lp: phase.LP };
}

pub fn TabSizeT(comptime phase: Phase) type {
    return union(enum) { number: phase.Num, length: phase.Len };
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
            // zlinter-disable-next-line require_exhaustive_enum_switch - every other list-style keyword is a counter style, not a symbol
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

    fn isQuote(c: Content) bool {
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
