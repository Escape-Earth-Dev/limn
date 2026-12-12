//! Computed styles: one field per supported longhand (named like the
//! property id), holding its computed value. Field defaults are the
//! properties' initial (computed) values.

const std = @import("std");
const v = @import("../css/values.zig");
const props = @import("../css/properties.zig");
const parser = @import("../css/parser.zig");
const diff = @import("diff.zig");

pub const Color = v.Color;
pub const CssColor = v.CssColor;

const phase = v.computed;
const pct50: v.LP = .{ .percent = 50 };

const default_serif = "Times New Roman";
pub const monospace = "monospace";

/// Default font settings (Chrome on Windows).
pub const FontSettings = struct {
    default_size: f32 = 16,
    default_fixed_size: f32 = 13,
    standard_family: []const u8 = default_serif,
};

/// Computed custom properties of an element (inherited as a whole).
pub const CustomProps = struct {
    names: []const []const u8 = &.{},
    values: []const []const parser.ComponentValue = &.{},

    pub fn get(c: *const CustomProps, name: []const u8) ?[]const parser.ComponentValue {
        for (c.names, c.values) |n, val| if (std.mem.eql(u8, n, name)) return val;
        return null;
    }
};

/// The computed values of properties that most elements leave at their
/// initial values (or inherit unchanged): held apart, by pointer, so that
/// styles that only differ elsewhere share them (as Blink's ComputedStyle
/// shares its rare data groups through DataRef). Interned by value in a
/// complete computation (cascade_share.zig: Interner).
pub const RareStyle = struct {
    // --- Borders and outline
    border_image_source: v.Image = .none,
    border_image_slice: v.BorderImageSlice = .{},
    border_image_width: [4]v.NumOrLP(phase) = @splat(.{ .number = 1 }),
    border_image_outset: [4]v.OutsetT(phase) = @splat(.{ .number = 0 }),
    border_image_repeat: [2]v.ImageRepeat = .{ .stretch, .stretch },
    box_shadow: []const v.Shadow = &.{},
    // --- Color and compositing
    accent_color: ?CssColor = null,
    caret_color: ?CssColor = null,
    // --- Fonts
    font_feature_settings: []const v.FeatureTag = &.{},
    font_variation_settings: []const v.FeatureTag = &.{},
    font_size_adjust: ?v.FontSizeAdjust = null,
    // --- Text
    text_indent: v.ComputedTextIndent = .{},
    hyphenate_character: ?[]const u8 = null,
    text_decoration_thickness: v.ThicknessT(phase) = .auto,
    text_underline_offset: v.AutoOrLP(phase) = .auto,
    text_shadow: []const v.Shadow = &.{},
    quotes: v.Quotes = .auto,
    // --- Lists and generated content
    content: v.Content = .normal,
    list_style_type: v.ListStyleType = v.ListStyleType.disc,
    list_style_image: v.Image = .none,
    counter_reset: []const v.CounterEntry = &.{},
    counter_increment: []const v.CounterEntry = &.{},
    counter_set: []const v.CounterEntry = &.{},
    // --- Grid
    grid_template_columns: v.TrackListT(phase) = .none,
    grid_template_rows: v.TrackListT(phase) = .none,
    grid_template_areas: ?v.GridAreas = null,
    grid_auto_columns: []const v.TrackSizeT(phase) = &.{.{ .breadth = .auto }},
    grid_auto_rows: []const v.TrackSizeT(phase) = &.{.{ .breadth = .auto }},
    // --- Multi-column
    column_count: ?i32 = null,
    column_width: ?f32 = null,
    // --- Replaced elements
    object_position: v.PositionT(phase) = .{ .x = .{ .edge = .left, .offset = pct50 }, .y = .{ .edge = .top, .offset = pct50 } },
    // --- Transforms
    transform: []const v.TransformFnT(phase) = &.{},
    transform_origin: v.OriginT(phase) = .{ .x = pct50, .y = pct50, .z = 0 },
    translate: ?v.TranslateT(phase) = null,
    rotate: ?v.Rotate = null,
    scale: ?v.Scale = null,
    transform_box: v.TransformBox = .view_box,
    transform_style: v.TransformStyle = .flat,
    perspective: ?f32 = null,
    perspective_origin: [2]v.PosComponentT(phase) = .{ .{ .edge = .left, .offset = pct50 }, .{ .edge = .top, .offset = pct50 } },
    backface_visibility: v.BackfaceVisibility = .visible,
    // --- Effects
    filter: []const v.FilterFnT(phase) = &.{},
    backdrop_filter: []const v.FilterFnT(phase) = &.{},
    clip_path: v.ClipPathT(phase) = .none,
    mask_image: []const v.Image = &.{.none},
    mask_mode: []const v.MaskMode = &.{.match_source},
    mask_repeat: []const [2]v.RepeatStyle = &.{.{ .repeat, .repeat }},
    mask_position: []const v.PositionT(phase) = &.{.{ .x = .{ .edge = .left, .offset = .{ .percent = 0 } }, .y = .{ .edge = .top, .offset = .{ .percent = 0 } } }},
    mask_clip: []const v.BoxEdge = &.{.border_box},
    mask_origin: []const v.BoxEdge = &.{.border_box},
    mask_size: []const v.BgSizeT(phase) = &.{.{ .explicit = .{ .auto, .auto } }},
    mask_composite: []const v.CompositeOp = &.{.add},
    // --- Transitions and animations
    transition_property: []const v.TransitionProperty = &.{.all},
    transition_duration: []const f32 = &.{0},
    transition_timing_function: []const v.Easing = &.{.ease},
    transition_delay: []const f32 = &.{0},
    transition_behavior: []const v.TransitionBehavior = &.{.normal},
    animation_name: []const ?[]const u8 = &.{null},
    animation_duration: []const ?f32 = &.{null},
    animation_timing_function: []const v.Easing = &.{.ease},
    animation_delay: []const f32 = &.{0},
    animation_iteration_count: []const v.IterationCount = &.{.{ .count = 1 }},
    animation_direction: []const v.AnimationDirection = &.{.normal},
    animation_fill_mode: []const v.AnimationFillMode = &.{.none},
    animation_play_state: []const v.AnimationPlayState = &.{.running},
    animation_composition: []const v.AnimationComposition = &.{.replace},
    // --- Interaction
    cursor: v.Cursor = .{},
    scrollbar_color: v.ScrollbarColorT(phase) = null,
    // --- Containment
    container_name: []const []const u8 = &.{},
    contain_intrinsic_width: v.IntrinsicSize = .none,
    contain_intrinsic_height: v.IntrinsicSize = .none,
    will_change: []const []const u8 = &.{},
};

/// The rare values of a style that sets none.
pub const initial_rare: RareStyle = .{};

pub const ComputedStyle = struct {
    // --- Display, box model, positioning
    display: v.Display = .@"inline",
    position: v.Position = .static,
    float: v.Float = .none,
    clear: v.Clear = .none,
    box_sizing: v.BoxSizing = .content_box,
    visibility: v.Visibility = .visible,
    overflow_x: v.Overflow = .visible,
    overflow_y: v.Overflow = .visible,
    overflow_clip_margin: v.OverflowClipMargin = .{},
    top: v.ComputedSize = .auto,
    right: v.ComputedSize = .auto,
    bottom: v.ComputedSize = .auto,
    left: v.ComputedSize = .auto,
    z_index: ?i32 = null,
    width: v.ComputedSize = .auto,
    height: v.ComputedSize = .auto,
    min_width: v.ComputedSize = .auto,
    min_height: v.ComputedSize = .auto,
    max_width: v.ComputedSize = .none,
    max_height: v.ComputedSize = .none,
    aspect_ratio: v.AspectRatio = .{},
    margin_top: v.ComputedSize = .{ .px = 0 },
    margin_right: v.ComputedSize = .{ .px = 0 },
    margin_bottom: v.ComputedSize = .{ .px = 0 },
    margin_left: v.ComputedSize = .{ .px = 0 },
    padding_top: v.ComputedSize = .{ .px = 0 },
    padding_right: v.ComputedSize = .{ .px = 0 },
    padding_bottom: v.ComputedSize = .{ .px = 0 },
    padding_left: v.ComputedSize = .{ .px = 0 },

    // --- Borders and outline
    border_top_width: f32 = 0,
    border_right_width: f32 = 0,
    border_bottom_width: f32 = 0,
    border_left_width: f32 = 0,
    border_top_style: v.BorderStyle = .none,
    border_right_style: v.BorderStyle = .none,
    border_bottom_style: v.BorderStyle = .none,
    border_left_style: v.BorderStyle = .none,
    border_top_color: CssColor = CssColor.black,
    border_right_color: CssColor = CssColor.black,
    border_bottom_color: CssColor = CssColor.black,
    border_left_color: CssColor = CssColor.black,
    border_top_left_radius: [2]v.LP = .{ v.LP.zero, v.LP.zero },
    border_top_right_radius: [2]v.LP = .{ v.LP.zero, v.LP.zero },
    border_bottom_right_radius: [2]v.LP = .{ v.LP.zero, v.LP.zero },
    border_bottom_left_radius: [2]v.LP = .{ v.LP.zero, v.LP.zero },
    outline_color: CssColor = CssColor.black,
    outline_style: v.OutlineStyle = .none,
    outline_width: f32 = 3,
    outline_offset: f32 = 0,

    // --- Backgrounds
    background_color: CssColor = CssColor.transparent,
    background_image: []const v.Image = &.{.none},
    background_position_x: []const v.PosComponentT(phase) = &.{.{ .edge = .left, .offset = .{ .percent = 0 } }},
    background_position_y: []const v.PosComponentT(phase) = &.{.{ .edge = .top, .offset = .{ .percent = 0 } }},
    background_size: []const v.BgSizeT(phase) = &.{.{ .explicit = .{ .auto, .auto } }},
    background_repeat: []const [2]v.RepeatStyle = &.{.{ .repeat, .repeat }},
    background_origin: []const v.BoxEdge = &.{.padding_box},
    background_clip: []const v.BoxEdge = &.{.border_box},
    background_attachment: []const v.Attachment = &.{.scroll},
    background_blend_mode: []const v.BlendMode = &.{.normal},

    // --- Color and compositing
    color: CssColor = CssColor.black,
    opacity: f32 = 1,
    color_scheme: v.ColorScheme = .{},
    mix_blend_mode: v.BlendMode = .normal,
    isolation: v.Isolation = .auto,

    // --- Fonts
    font_family: []const []const u8 = &.{default_serif},
    font_size: f32 = 16,
    font_weight: f32 = 400,
    font_style: v.FontStyle = .{},
    font_stretch: f32 = 100,
    line_height: v.ComputedLineHeight = .normal,
    font_variant_caps: v.FontVariantCaps = .normal,
    font_variant_numeric: v.FontVariantNumeric = .{},
    font_variant_ligatures: v.FontVariantLigatures = .{},
    font_kerning: v.FontKerning = .auto,
    font_optical_sizing: v.FontOpticalSizing = .auto,
    font_synthesis_weight: v.AutoNone = .auto,
    font_synthesis_style: v.AutoNone = .auto,
    font_synthesis_small_caps: v.AutoNone = .auto,

    // --- Text
    text_align: v.TextAlign = .start,
    text_align_last: v.TextAlignLast = .auto,
    text_transform: v.TextTransform = .none,
    letter_spacing: v.LP = v.LP.zero,
    word_spacing: v.LP = v.LP.zero,
    white_space_collapse: v.WhiteSpaceCollapse = .collapse,
    text_wrap_mode: v.TextWrapMode = .wrap,
    text_wrap_style: v.TextWrapStyle = .auto,
    overflow_wrap: v.OverflowWrap = .normal,
    word_break: v.WordBreak = .normal,
    line_break: v.LineBreak = .auto,
    tab_size: v.TabSizeT(phase) = .{ .number = 8 },
    hyphens: v.Hyphens = .manual,
    text_overflow: v.TextOverflow = .clip,
    vertical_align: v.ComputedVerticalAlign = .baseline,
    text_decoration_line: v.TextDecorationLine = .{},
    text_decoration_style: v.TextDecorationStyle = .solid,
    text_decoration_color: CssColor = CssColor.black,
    text_underline_position: v.UnderlinePosition = .{},
    text_decoration_skip_ink: v.TextDecorationSkipInk = .auto,
    text_rendering: v.TextRendering = .auto,
    text_box_trim: v.TextBoxTrim = .none,
    text_box_edge: v.TextBoxEdge = .{},
    user_select: v.UserSelect = .auto,

    // --- Lists and generated content
    list_style_position: v.ListStylePosition = .outside,

    // --- Flexbox and alignment
    flex_direction: v.FlexDirection = .row,
    flex_wrap: v.FlexWrap = .nowrap,
    flex_grow: f32 = 0,
    flex_shrink: f32 = 1,
    flex_basis: v.ComputedSize = .auto,
    order: i32 = 0,
    justify_content: v.Align = .{ .kw = .normal },
    align_content: v.Align = .{ .kw = .normal },
    align_items: v.Align = .{ .kw = .normal },
    align_self: v.Align = .{ .kw = .auto },
    justify_items: v.Align = .{ .kw = .normal },
    justify_self: v.Align = .{ .kw = .auto },
    row_gap: ?v.LP = null,
    column_gap: ?v.LP = null,

    // --- Grid
    grid_auto_flow: v.GridAutoFlow = .{},
    grid_row_start: v.GridLine = .{},
    grid_row_end: v.GridLine = .{},
    grid_column_start: v.GridLine = .{},
    grid_column_end: v.GridLine = .{},

    // --- Multi-column
    column_rule_color: CssColor = CssColor.black,
    column_rule_style: v.BorderStyle = .none,
    column_rule_width: f32 = 3,
    column_span: v.ColumnSpan = .none,
    column_fill: v.ColumnFill = .balance,

    // --- Tables
    border_collapse: v.BorderCollapse = .separate,
    border_spacing: [2]f32 = .{ 0, 0 },
    caption_side: v.CaptionSide = .top,
    table_layout: v.TableLayout = .auto,
    empty_cells: v.EmptyCells = .show,

    // --- Replaced elements
    object_fit: v.ObjectFit = .fill,
    image_rendering: v.ImageRendering = .auto,

    // --- Interaction
    pointer_events: v.PointerEvents = .auto,
    appearance: v.Appearance = .none,
    resize: v.Resize = .none,
    scroll_behavior: v.ScrollBehavior = .auto,
    scrollbar_width: v.ScrollbarWidth = .auto,
    scrollbar_gutter: v.ScrollbarGutter = .auto,

    // --- Containment
    container_type: v.ContainerType = .normal,
    contain: v.Contain = .{},
    content_visibility: v.ContentVisibility = .visible,
    zoom: f32 = 1,

    // --- Writing modes
    direction: v.Direction = .ltr,
    unicode_bidi: v.UnicodeBidi = .normal,
    writing_mode: v.WritingMode = .horizontal_tb,

    // --- Derived / bookkeeping (not properties)
    /// The display value before blockification etc. (for debugging/rects).
    original_display: v.Display = .@"inline",
    /// Non-zero when the font size came from a keyword (medium = 4); used to
    /// rescale when switching to/from monospace like Chrome does.
    font_size_keyword: u8 = 4,
    /// Multiplier applied to the keyword size (em / % sizes relative to a
    /// keyword-derived size stay keyword-derived, like Blink).
    font_size_factor: f32 = 1,
    /// The margin came from a quirky UA length (`__qem`).
    margin_top_quirk: bool = false,
    margin_bottom_quirk: bool = false,
    /// Combined white-space behavior (from white-space-collapse and text-wrap-mode).
    white_space: v.WhiteSpace = .normal,
    /// Custom properties (inherited).
    custom: ?*const CustomProps = null,
    /// The used color scheme is dark.
    dark: bool = false,
    /// Product of the zoom of the element and its ancestors. Computed
    /// lengths are zoomed (getComputedStyle reports them unzoomed).
    effective_zoom: f32 = 1,
    /// Text decorations propagated from ancestors (for painting).
    has_animations: bool = false,
    /// The rare properties' values (RareStyle), shared between styles:
    /// never written through (see ptr() for styles being computed).
    rare: *const RareStyle = &initial_rare,

    /// The value of property field `name` (in the style or its rare part).
    pub inline fn get(s: *const ComputedStyle, comptime name: []const u8) FieldType(name) {
        return if (comptime isRare(name)) @field(s.rare.*, name) else @field(s.*, name);
    }

    /// The field `name` of a style being computed, to write: a rare field
    /// only once the rare part is the computation's own (ownRare()).
    pub inline fn ptr(s: *ComputedStyle, comptime name: []const u8) *FieldType(name) {
        return if (comptime isRare(name)) &@field(@constCast(s.rare).*, name) else &@field(s.*, name);
    }

    /// Makes `buf` the style's rare part (a copy of the current one), to
    /// write rare fields with ptr().
    pub fn ownRare(s: *ComputedStyle, buf: *RareStyle) void {
        if (s.rare == buf) return;
        buf.* = s.rare.*;
        s.rare = buf;
    }

    pub fn isMonospace(s: *const ComputedStyle) bool {
        return s.font_family.len == 1 and std.mem.eql(u8, s.font_family[0], monospace);
    }

    fn isFloating(s: *const ComputedStyle) bool {
        return s.float != .none;
    }

    pub fn isOutOfFlowPositioned(s: *const ComputedStyle) bool {
        return s.position == .absolute or s.position == .fixed;
    }

    pub fn isPositioned(s: *const ComputedStyle) bool {
        return s.position != .static;
    }

    pub fn isItalic(s: *const ComputedStyle) bool {
        return s.font_style.kind != .normal;
    }

    pub fn fontWeight(s: *const ComputedStyle) u16 {
        return @intFromFloat(@round(std.math.clamp(s.font_weight, 1, 1000)));
    }

    pub fn hasTransform(s: *const ComputedStyle) bool {
        return s.rare.transform.len > 0 or s.rare.translate != null or s.rare.rotate != null or s.rare.scale != null;
    }

    /// Whether the element establishes a stacking context.
    pub fn isStackingContext(s: *const ComputedStyle, is_root: bool, is_flex_or_grid_item: bool) bool {
        if (is_root) return true;
        if ((s.position == .absolute or s.position == .relative) and s.z_index != null) return true;
        if (s.position == .fixed or s.position == .sticky) return true;
        if (is_flex_or_grid_item and s.z_index != null) return true;
        if (s.opacity < 1) return true;
        if (s.mix_blend_mode != .normal) return true;
        if (s.hasTransform()) return true;
        if (s.rare.filter.len > 0 or s.rare.backdrop_filter.len > 0) return true;
        if (s.rare.clip_path != .none) return true;
        if (s.rare.mask_image.len > 1 or s.rare.mask_image[0] != .none) return true;
        if (s.isolation == .isolate) return true;
        if (s.contain.paint or s.contain.layout) return true;
        if (s.container_type == .size or s.container_type == .inline_size) return false;
        for (s.rare.will_change) |w| {
            if (std.mem.eql(u8, w, "transform") or std.mem.eql(u8, w, "opacity") or std.mem.eql(u8, w, "filter") or std.mem.eql(u8, w, "z-index") or std.mem.eql(u8, w, "position")) return true;
        }
        return false;
    }

    /// Text decoration lines from the root of the decorating box (for paint).
    pub fn derivedWhiteSpace(collapse: v.WhiteSpaceCollapse, mode: v.TextWrapMode) v.WhiteSpace {
        return switch (collapse) {
            .collapse => if (mode == .wrap) .normal else .nowrap,
            .preserve => if (mode == .wrap) .pre_wrap else .pre,
            .preserve_breaks => if (mode == .wrap) .pre_line else .nowrap,
            .preserve_spaces => if (mode == .wrap) .pre_wrap else .pre,
            .break_spaces => .break_spaces,
        };
    }
};

/// The rare part of a style that inherits from one with rare part `p` and
/// has nothing of its own (an anonymous box's): `p`'s inherited values and
/// the initial others (`p` itself, or the initial part, when it is that).
pub fn inheritedRare(a: std.mem.Allocator, p: *const RareStyle) std.mem.Allocator.Error!*const RareStyle {
    @setEvalBranchQuota(100000);
    if (p == &initial_rare) return p;
    if (ownInitial(p)) return p;
    if (inheritedInitial(p)) return &initial_rare;
    const r = try a.create(RareStyle);
    r.* = .{};
    inline for (std.meta.fields(RareStyle)) |f| {
        if (comptime isInherited(f.name)) @field(r.*, f.name) = @field(p.*, f.name);
    }
    return r;
}

/// Whether the rare values of `p` that aren't inherited are the initial ones.
fn ownInitial(p: *const RareStyle) bool {
    @setEvalBranchQuota(100000);
    inline for (std.meta.fields(RareStyle)) |f| if (comptime !isInherited(f.name)) {
        if (!diff.deepEql(f.type, @field(p.*, f.name), @field(initial_rare, f.name))) return false;
    };
    return true;
}

/// Whether the inherited rare values of `p` are the initial ones.
fn inheritedInitial(p: *const RareStyle) bool {
    @setEvalBranchQuota(100000);
    inline for (std.meta.fields(RareStyle)) |f| if (comptime isInherited(f.name)) {
        if (!diff.deepEql(f.type, @field(p.*, f.name), @field(initial_rare, f.name))) return false;
    };
    return true;
}

/// Gives `s` a copy of its rare part (in `a`) to write: for styles derived
/// from computed ones.
pub fn ownRareCopy(a: std.mem.Allocator, s: *ComputedStyle) std.mem.Allocator.Error!*RareStyle {
    const r = try a.create(RareStyle);
    r.* = s.rare.*;
    s.rare = r;
    return r;
}

/// Whether property field `name` is in RareStyle.
pub fn isRare(comptime name: []const u8) bool {
    return @hasField(RareStyle, name);
}

/// The type of property field `name` (of ComputedStyle or RareStyle).
pub fn FieldType(comptime name: []const u8) type {
    return if (isRare(name)) @FieldType(RareStyle, name) else @FieldType(ComputedStyle, name);
}

/// The names of the fields of a computed style, the rare ones included
/// (without `rare` itself).
pub const field_names: []const []const u8 = blk: {
    var out: []const []const u8 = &.{};
    for (std.meta.fields(ComputedStyle)) |f| {
        if (!std.mem.eql(u8, f.name, "rare")) out = out ++ .{f.name};
    }
    for (std.meta.fields(RareStyle)) |f| out = out ++ .{f.name};
    break :blk out;
};

/// The computed value type of a property.
pub fn Computed(comptime id: props.Id) type {
    return FieldType(@tagName(id));
}

pub fn isInherited(comptime field: []const u8) bool {
    const id = std.meta.stringToEnum(props.Id, field) orelse return false;
    return props.isInherited(id);
}
