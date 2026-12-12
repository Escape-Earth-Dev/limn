//! The CSS properties this library supports: longhand ids, inheritance,
//! specified value types and declarations. Value parsing lives in
//! `parse_props.zig`.

const std = @import("std");
const v = @import("values.zig");
const numeric = @import("numeric.zig");
const parser = @import("parser.zig");
const color = @import("color.zig");

/// Longhand properties. Field names are CSS names with '-' as '_'; the
/// computed style has a field with the same name for each.
pub const Id = enum(u16) {
    // Display, box model, positioning
    display,
    position,
    float,
    clear,
    box_sizing,
    visibility,
    overflow_x,
    overflow_y,
    overflow_clip_margin,
    top,
    right,
    bottom,
    left,
    z_index,
    width,
    height,
    min_width,
    min_height,
    max_width,
    max_height,
    aspect_ratio,
    margin_top,
    margin_right,
    margin_bottom,
    margin_left,
    padding_top,
    padding_right,
    padding_bottom,
    padding_left,
    // Borders and outline
    border_top_width,
    border_right_width,
    border_bottom_width,
    border_left_width,
    border_top_style,
    border_right_style,
    border_bottom_style,
    border_left_style,
    border_top_color,
    border_right_color,
    border_bottom_color,
    border_left_color,
    border_top_left_radius,
    border_top_right_radius,
    border_bottom_right_radius,
    border_bottom_left_radius,
    border_image_source,
    border_image_slice,
    border_image_width,
    border_image_outset,
    border_image_repeat,
    outline_color,
    outline_style,
    outline_width,
    outline_offset,
    box_shadow,
    // Backgrounds
    background_color,
    background_image,
    background_position_x,
    background_position_y,
    background_size,
    background_repeat,
    background_origin,
    background_clip,
    background_attachment,
    background_blend_mode,
    // Color and compositing
    color,
    opacity,
    color_scheme,
    accent_color,
    caret_color,
    mix_blend_mode,
    isolation,
    // Fonts
    font_family,
    font_size,
    font_weight,
    font_style,
    font_stretch,
    line_height,
    font_variant_caps,
    font_variant_numeric,
    font_variant_ligatures,
    font_feature_settings,
    font_variation_settings,
    font_kerning,
    font_optical_sizing,
    font_synthesis_weight,
    font_synthesis_style,
    font_synthesis_small_caps,
    font_size_adjust,
    // Text
    text_align,
    text_align_last,
    text_indent,
    text_transform,
    letter_spacing,
    word_spacing,
    white_space_collapse,
    text_wrap_mode,
    text_wrap_style,
    overflow_wrap,
    word_break,
    line_break,
    tab_size,
    hyphens,
    hyphenate_character,
    text_overflow,
    vertical_align,
    text_decoration_line,
    text_decoration_style,
    text_decoration_color,
    text_decoration_thickness,
    text_underline_offset,
    text_underline_position,
    text_decoration_skip_ink,
    text_shadow,
    text_rendering,
    text_box_trim,
    text_box_edge,
    quotes,
    user_select,
    // Lists and generated content
    content,
    list_style_type,
    list_style_position,
    list_style_image,
    counter_reset,
    counter_increment,
    counter_set,
    // Flexbox and alignment
    flex_direction,
    flex_wrap,
    flex_grow,
    flex_shrink,
    flex_basis,
    order,
    justify_content,
    align_content,
    align_items,
    align_self,
    justify_items,
    justify_self,
    row_gap,
    column_gap,
    // Grid
    grid_template_columns,
    grid_template_rows,
    grid_template_areas,
    grid_auto_columns,
    grid_auto_rows,
    grid_auto_flow,
    grid_row_start,
    grid_row_end,
    grid_column_start,
    grid_column_end,
    // Multi-column
    column_count,
    column_width,
    column_rule_color,
    column_rule_style,
    column_rule_width,
    column_span,
    column_fill,
    // Tables
    border_collapse,
    border_spacing,
    caption_side,
    table_layout,
    empty_cells,
    // Replaced elements
    object_fit,
    object_position,
    image_rendering,
    // Transforms
    transform,
    transform_origin,
    translate,
    rotate,
    scale,
    transform_box,
    transform_style,
    perspective,
    perspective_origin,
    backface_visibility,
    // Effects
    filter,
    backdrop_filter,
    clip_path,
    mask_image,
    mask_mode,
    mask_repeat,
    mask_position,
    mask_clip,
    mask_origin,
    mask_size,
    mask_composite,
    // Transitions and animations
    transition_property,
    transition_duration,
    transition_timing_function,
    transition_delay,
    transition_behavior,
    animation_name,
    animation_duration,
    animation_timing_function,
    animation_delay,
    animation_iteration_count,
    animation_direction,
    animation_fill_mode,
    animation_play_state,
    animation_composition,
    // Interaction
    cursor,
    pointer_events,
    appearance,
    resize,
    scroll_behavior,
    scrollbar_width,
    scrollbar_color,
    scrollbar_gutter,
    // Containment
    container_type,
    container_name,
    contain,
    content_visibility,
    contain_intrinsic_width,
    contain_intrinsic_height,
    will_change,
    zoom,
    // Writing modes (computed only; layout is horizontal-tb ltr)
    direction,
    unicode_bidi,
    writing_mode,
};

pub const count = @typeInfo(Id).@"enum".fields.len;

/// The CSS name of a property.
pub fn name(id: Id) []const u8 {
    return names[@intFromEnum(id)];
}

const names = blk: {
    @setEvalBranchQuota(100000);
    var out: [count][]const u8 = @splat("");
    for (@typeInfo(Id).@"enum".fields, 0..) |f, i| out[i] = numeric.kebab(f.name);
    break :blk out;
};

const name_map = blk: {
    @setEvalBranchQuota(100000);
    var kvs: [count]struct { []const u8, Id } = @splat(.{ "", .display });
    for (@typeInfo(Id).@"enum".fields, 0..) |f, i| kvs[i] = .{ numeric.kebab(f.name), @enumFromInt(f.value) };
    break :blk std.StaticStringMap(Id).initComptime(kvs);
};

pub fn fromName(n: []const u8) ?Id {
    return name_map.get(n);
}

pub fn isInherited(id: Id) bool {
    // zlinter-disable-next-line require_exhaustive_enum_switch - the inherited properties are the few listed; every other longhand is not
    return switch (id) {
        .visibility,
        .color,
        .color_scheme,
        .accent_color,
        .caret_color,
        .font_family,
        .font_size,
        .font_weight,
        .font_style,
        .font_stretch,
        .line_height,
        .font_variant_caps,
        .font_variant_numeric,
        .font_variant_ligatures,
        .font_feature_settings,
        .font_variation_settings,
        .font_kerning,
        .font_optical_sizing,
        .font_synthesis_weight,
        .font_synthesis_style,
        .font_synthesis_small_caps,
        .font_size_adjust,
        .text_align,
        .text_align_last,
        .text_indent,
        .text_transform,
        .letter_spacing,
        .word_spacing,
        .white_space_collapse,
        .text_wrap_mode,
        .text_wrap_style,
        .overflow_wrap,
        .word_break,
        .line_break,
        .tab_size,
        .hyphens,
        .hyphenate_character,
        .text_underline_offset,
        .text_underline_position,
        .text_decoration_skip_ink,
        .text_shadow,
        .text_rendering,
        .text_box_edge,
        .quotes,
        .list_style_type,
        .list_style_position,
        .list_style_image,
        .border_collapse,
        .border_spacing,
        .caption_side,
        .empty_cells,
        .image_rendering,
        .cursor,
        .pointer_events,
        .scrollbar_color,
        .direction,
        .writing_mode,
        => true,
        else => false,
    };
}

/// The specified value type of each property.
pub fn Spec(comptime id: Id) type {
    const i = @intFromEnum(id);
    if (i < @intFromEnum(Id.font_family)) return BoxSpec(id);
    if (i < @intFromEnum(Id.flex_direction)) return TextSpec(id);
    return LayoutSpec(id);
}

/// Spec for the box, border, background and color properties (`display` to `isolation`).
fn BoxSpec(comptime id: Id) type {
    // zlinter-disable-next-line require_exhaustive_enum_switch - Spec routes only this group's ids here
    return switch (id) {
        .display => v.Display,
        .position => v.Position,
        .float => v.Float,
        .clear => v.Clear,
        .box_sizing => v.BoxSizing,
        .visibility => v.Visibility,
        .overflow_x, .overflow_y => v.Overflow,
        .overflow_clip_margin => struct { box: ?v.VisualBox, len: numeric.Numeric },
        .top, .right, .bottom, .left, .width, .height, .min_width, .min_height, .max_width, .max_height, .margin_top, .margin_right, .margin_bottom, .margin_left, .padding_top, .padding_right, .padding_bottom, .padding_left => v.Size,
        .z_index => ?i32,
        .aspect_ratio => v.AspectRatio,
        .border_top_width, .border_right_width, .border_bottom_width, .border_left_width, .outline_width, .outline_offset => numeric.Numeric,
        .border_top_style, .border_right_style, .border_bottom_style, .border_left_style => v.BorderStyle,
        .outline_style => v.OutlineStyle,
        .border_top_color, .border_right_color, .border_bottom_color, .border_left_color, .outline_color, .background_color, .color => color.Spec,
        .accent_color, .caret_color => ?color.Spec,
        .border_top_left_radius, .border_top_right_radius, .border_bottom_right_radius, .border_bottom_left_radius => [2]numeric.Numeric,
        .border_image_source => v.SpecImage,
        .border_image_slice => v.BorderImageSlice,
        .border_image_width => [4]v.NumOrLP(v.specified),
        .border_image_outset => [4]v.OutsetT(v.specified),
        .border_image_repeat => [2]v.ImageRepeat,
        .box_shadow => []const v.ShadowT(v.specified),
        .background_image => []const v.SpecImage,
        .background_position_x, .background_position_y => []const v.PosComponentT(v.specified),
        .background_size => []const v.BgSizeT(v.specified),
        .background_repeat => []const [2]v.RepeatStyle,
        .background_origin, .background_clip => []const v.BoxEdge,
        .background_attachment => []const v.Attachment,
        .background_blend_mode => []const v.BlendMode,
        .opacity => numeric.Numeric,
        .color_scheme => v.ColorScheme,
        .mix_blend_mode => v.BlendMode,
        .isolation => v.Isolation,
        else => @compileError("BoxSpec: " ++ @tagName(id) ++ " is in another group"),
    };
}

/// Spec for the font, text and list properties (`font_family` to `counter_set`).
fn TextSpec(comptime id: Id) type {
    // zlinter-disable-next-line require_exhaustive_enum_switch - Spec routes only this group's ids here
    return switch (id) {
        .text_decoration_color => color.Spec,
        .list_style_image => v.SpecImage,
        .text_shadow => []const v.ShadowT(v.specified),
        .font_family => []const []const u8,
        .font_size => v.FontSize,
        .font_weight => v.FontWeight,
        .font_style => v.FontStyle,
        .font_stretch => f32,
        .line_height => v.LineHeight,
        .font_variant_caps => v.FontVariantCaps,
        .font_variant_numeric => v.FontVariantNumeric,
        .font_variant_ligatures => v.FontVariantLigatures,
        .font_feature_settings, .font_variation_settings => []const v.FeatureTag,
        .font_kerning => v.FontKerning,
        .font_optical_sizing => v.FontOpticalSizing,
        .font_synthesis_weight, .font_synthesis_style, .font_synthesis_small_caps => v.AutoNone,
        .font_size_adjust => ?v.FontSizeAdjust,
        .text_align => v.TextAlign,
        .text_align_last => v.TextAlignLast,
        .text_indent => v.TextIndentT(v.specified),
        .text_transform => v.TextTransform,
        .letter_spacing, .word_spacing => ?numeric.Numeric,
        .white_space_collapse => v.WhiteSpaceCollapse,
        .text_wrap_mode => v.TextWrapMode,
        .text_wrap_style => v.TextWrapStyle,
        .overflow_wrap => v.OverflowWrap,
        .word_break => v.WordBreak,
        .line_break => v.LineBreak,
        .tab_size => numeric.Numeric,
        .hyphens => v.Hyphens,
        .hyphenate_character => ?[]const u8,
        .text_overflow => v.TextOverflow,
        .vertical_align => v.VerticalAlign,
        .text_decoration_line => v.TextDecorationLine,
        .text_decoration_style => v.TextDecorationStyle,
        .text_decoration_thickness => v.ThicknessT(v.specified),
        .text_underline_offset => v.AutoOrLP(v.specified),
        .text_underline_position => v.UnderlinePosition,
        .text_decoration_skip_ink => v.TextDecorationSkipInk,
        .text_rendering => v.TextRendering,
        .text_box_trim => v.TextBoxTrim,
        .text_box_edge => v.TextBoxEdge,
        .quotes => v.Quotes,
        .user_select => v.UserSelect,
        .content => v.Content,
        .list_style_type => v.ListStyleType,
        .list_style_position => v.ListStylePosition,
        .counter_reset, .counter_increment, .counter_set => []const v.CounterEntry,
        else => @compileError("TextSpec: " ++ @tagName(id) ++ " is in another group"),
    };
}

/// Spec for the layout, effect and interaction properties (`flex_direction` on).
fn LayoutSpec(comptime id: Id) type {
    // zlinter-disable-next-line require_exhaustive_enum_switch - Spec routes only this group's ids here
    return switch (id) {
        .flex_basis => v.Size,
        .column_count => ?i32,
        .column_rule_width => numeric.Numeric,
        .column_rule_style => v.BorderStyle,
        .column_rule_color => color.Spec,
        .mask_image => []const v.SpecImage,
        .mask_size => []const v.BgSizeT(v.specified),
        .mask_repeat => []const [2]v.RepeatStyle,
        .mask_clip, .mask_origin => []const v.BoxEdge,
        .mask_mode => []const v.MaskMode,
        .mask_composite => []const v.CompositeOp,
        .mask_position => []const v.PositionT(v.specified),
        .flex_grow, .flex_shrink => numeric.Numeric,
        .flex_direction => v.FlexDirection,
        .flex_wrap => v.FlexWrap,
        .order => i32,
        .justify_content, .align_content, .align_items, .align_self, .justify_items, .justify_self => v.Align,
        .row_gap, .column_gap => ?numeric.Numeric,
        .grid_template_columns, .grid_template_rows => v.TrackListT(v.specified),
        .grid_template_areas => ?v.GridAreas,
        .grid_auto_columns, .grid_auto_rows => []const v.TrackSizeT(v.specified),
        .grid_auto_flow => v.GridAutoFlow,
        .grid_row_start, .grid_row_end, .grid_column_start, .grid_column_end => v.GridLine,
        .column_width => ?numeric.Numeric,
        .column_span => v.ColumnSpan,
        .column_fill => v.ColumnFill,
        .border_collapse => v.BorderCollapse,
        .border_spacing => [2]numeric.Numeric,
        .caption_side => v.CaptionSide,
        .table_layout => v.TableLayout,
        .empty_cells => v.EmptyCells,
        .object_fit => v.ObjectFit,
        .object_position => v.PositionT(v.specified),
        .image_rendering => v.ImageRendering,
        .transform => []const v.TransformFnT(v.specified),
        .transform_origin => v.OriginT(v.specified),
        .translate => ?v.TranslateT(v.specified),
        .rotate => ?v.Rotate,
        .scale => ?v.Scale,
        .transform_box => v.TransformBox,
        .transform_style => v.TransformStyle,
        .perspective => ?numeric.Numeric,
        .perspective_origin => [2]v.PosComponentT(v.specified),
        .backface_visibility => v.BackfaceVisibility,
        .filter, .backdrop_filter => []const v.FilterFnT(v.specified),
        .clip_path => v.ClipPathT(v.specified),
        .transition_property => []const v.TransitionProperty,
        .transition_duration, .transition_delay, .animation_delay => []const f32,
        .animation_duration => []const ?f32,
        .transition_timing_function, .animation_timing_function => []const v.Easing,
        .transition_behavior => []const v.TransitionBehavior,
        .animation_name => []const ?[]const u8,
        .animation_iteration_count => []const v.IterationCount,
        .animation_direction => []const v.AnimationDirection,
        .animation_fill_mode => []const v.AnimationFillMode,
        .animation_play_state => []const v.AnimationPlayState,
        .animation_composition => []const v.AnimationComposition,
        .cursor => v.Cursor,
        .pointer_events => v.PointerEvents,
        .appearance => v.Appearance,
        .resize => v.Resize,
        .scroll_behavior => v.ScrollBehavior,
        .scrollbar_width => v.ScrollbarWidth,
        .scrollbar_color => v.ScrollbarColorT(v.specified),
        .scrollbar_gutter => v.ScrollbarGutter,
        .container_type => v.ContainerType,
        .container_name => []const []const u8,
        .contain => v.Contain,
        .content_visibility => v.ContentVisibility,
        .contain_intrinsic_width, .contain_intrinsic_height => union(enum) { none, length: numeric.Numeric, auto_length: numeric.Numeric, auto_none },
        .will_change => []const []const u8,
        .zoom => f32,
        .direction => v.Direction,
        .unicode_bidi => v.UnicodeBidi,
        .writing_mode => v.WritingMode,
        else => @compileError("LayoutSpec: " ++ @tagName(id) ++ " is in another group"),
    };
}

/// Properties whose specified values Specified holds by pointer: they are
/// much larger than the others (and rare), and every declaration of any
/// property would otherwise take their room (376 bytes instead of 64).
pub fn boxedSpec(comptime id: Id) bool {
    // zlinter-disable-next-line require_exhaustive_enum_switch - only the listed large values are boxed; every other longhand is held inline
    return switch (id) {
        .border_image_width, .border_image_outset, .translate, .transform_origin, .perspective_origin, .object_position, .scrollbar_color => true,
        else => false,
    };
}

/// The type Specified holds for `id`.
fn SpecField(comptime id: Id) type {
    return if (boxedSpec(id)) *const Spec(id) else Spec(id);
}

/// The specified value of `id` in `sp` (which holds it).
pub inline fn specValue(comptime id: Id, sp: *const Specified) Spec(id) {
    const x = @field(sp.*, @tagName(id));
    return if (comptime boxedSpec(id)) x.* else x;
}

/// A specified value of any property (tagged by property id).
pub const Specified = blk: {
    @setEvalBranchQuota(100000);
    const fields = @typeInfo(Id).@"enum".fields;
    var field_names: [fields.len][]const u8 = @splat("");
    var types: [fields.len]type = @splat(void);
    for (fields, 0..) |f, i| {
        field_names[i] = f.name;
        types[i] = SpecField(@enumFromInt(f.value));
    }
    break :blk @Union(.auto, Id, &field_names, &types, &@splat(.{}));
};

pub const CssWide = enum { initial, inherit, unset, revert, revert_layer };

/// A value containing var()/env()/attr(): substituted and parsed when the
/// style is computed.
pub const Unparsed = struct {
    /// When the declaration came from a shorthand, the shorthand is parsed
    /// after substitution and the longhand's value taken from it.
    shorthand: ?Shorthand = null,
    tokens: []const parser.ComponentValue,
    /// Base URL for url()s in the substituted value.
    base_url: []const u8 = "",
};

pub const Value = union(enum) {
    wide: CssWide,
    unparsed: *const Unparsed,
    specified: Specified,
};

pub const Declaration = struct {
    id: Id,
    important: bool = false,
    value: Value,
};

pub const CustomDeclaration = struct {
    name: []const u8,
    important: bool = false,
    /// Raw value tokens, or a CSS-wide keyword.
    tokens: []const parser.ComponentValue,
    wide: ?CssWide = null,
};

/// The declarations of one rule or style attribute.
pub const Block = struct {
    decls: []const Declaration = &.{},
    customs: []const CustomDeclaration = &.{},
    /// False when no declaration (custom ones included) is !important
    /// (blocks built elsewhere may say true without having any).
    any_important: bool = true,
    /// Declarations not parsed yet: a style sheet's rule parses its block
    /// when it first matches an element (see stylesheet.LazyBlock).
    lazy: ?*Lazy = null,

    pub const Lazy = struct {
        /// 0: not parsed, 1: being parsed (by another thread), 2: parsed.
        state: std.atomic.Value(u8) = .init(0),
        parse: *const fn (lazy: *Lazy, out: *Block) void,
    };

    /// Parses the declarations if they haven't been (thread-safe: one
    /// thread parses, the others wait for it).
    pub inline fn ensure(b: *const Block) void {
        if (b.lazy) |l| if (l.state.load(.acquire) != 2) ensureSlow(l, @constCast(b));
    }

    fn ensureSlow(l: *Lazy, b: *Block) void {
        if (l.state.cmpxchgStrong(0, 1, .acquire, .acquire) == null) {
            l.parse(l, b);
            l.state.store(2, .release);
            return;
        }
        while (l.state.load(.acquire) != 2) std.atomic.spinLoopHint();
    }

    pub fn isEmpty(b: Block) bool {
        return b.decls.len == 0 and b.customs.len == 0;
    }
};

pub const Shorthand = enum {
    all,
    margin,
    padding,
    inset,
    margin_block,
    margin_inline,
    padding_block,
    padding_inline,
    inset_block,
    inset_inline,
    border,
    border_top,
    border_right,
    border_bottom,
    border_left,
    border_width,
    border_style,
    border_color,
    border_block,
    border_inline,
    border_block_start,
    border_block_end,
    border_inline_start,
    border_inline_end,
    border_block_width,
    border_block_style,
    border_block_color,
    border_inline_width,
    border_inline_style,
    border_inline_color,
    border_radius,
    border_image,
    outline,
    background,
    background_position,
    font,
    font_variant,
    font_synthesis,
    list_style,
    flex,
    flex_flow,
    gap,
    place_content,
    place_items,
    place_self,
    grid_template,
    grid,
    grid_row,
    grid_column,
    grid_area,
    columns,
    column_rule,
    overflow,
    text_decoration,
    white_space,
    text_wrap,
    transition,
    animation,
    mask,
    container,
    contain_intrinsic_size,
    text_box,
    // Legacy aliases accepted by browsers.
    grid_gap,
    grid_row_gap,
    grid_column_gap,
    word_wrap,
};

const shorthand_map = blk: {
    @setEvalBranchQuota(100000);
    const fields = @typeInfo(Shorthand).@"enum".fields;
    var kvs: [fields.len]struct { []const u8, Shorthand } = @splat(.{ "", .margin });
    for (fields, 0..) |f, i| kvs[i] = .{ numeric.kebab(f.name), @enumFromInt(f.value) };
    break :blk std.StaticStringMap(Shorthand).initComptime(kvs);
};

pub fn shorthandFromName(n: []const u8) ?Shorthand {
    return shorthand_map.get(n);
}

/// Logical longhands, mapped to physical ones (horizontal-tb, ltr).
pub fn logicalAlias(n: []const u8) ?Id {
    const map = std.StaticStringMap(Id).initComptime(.{
        .{ "margin-block-start", .margin_top },                         .{ "margin-block-end", .margin_bottom },
        .{ "margin-inline-start", .margin_left },                       .{ "margin-inline-end", .margin_right },
        .{ "padding-block-start", .padding_top },                       .{ "padding-block-end", .padding_bottom },
        .{ "padding-inline-start", .padding_left },                     .{ "padding-inline-end", .padding_right },
        .{ "inset-block-start", .top },                                 .{ "inset-block-end", .bottom },
        .{ "inset-inline-start", .left },                               .{ "inset-inline-end", .right },
        .{ "border-block-start-width", .border_top_width },             .{ "border-block-end-width", .border_bottom_width },
        .{ "border-inline-start-width", .border_left_width },           .{ "border-inline-end-width", .border_right_width },
        .{ "border-block-start-style", .border_top_style },             .{ "border-block-end-style", .border_bottom_style },
        .{ "border-inline-start-style", .border_left_style },           .{ "border-inline-end-style", .border_right_style },
        .{ "border-block-start-color", .border_top_color },             .{ "border-block-end-color", .border_bottom_color },
        .{ "border-inline-start-color", .border_left_color },           .{ "border-inline-end-color", .border_right_color },
        .{ "border-start-start-radius", .border_top_left_radius },      .{ "border-start-end-radius", .border_top_right_radius },
        .{ "border-end-start-radius", .border_bottom_left_radius },     .{ "border-end-end-radius", .border_bottom_right_radius },
        .{ "inline-size", .width },                                     .{ "block-size", .height },
        .{ "min-inline-size", .min_width },                             .{ "min-block-size", .min_height },
        .{ "max-inline-size", .max_width },                             .{ "max-block-size", .max_height },
        .{ "contain-intrinsic-inline-size", .contain_intrinsic_width }, .{ "contain-intrinsic-block-size", .contain_intrinsic_height },
        // Aliases.
        .{ "-webkit-appearance", .appearance },                         .{ "-webkit-user-select", .user_select },
        .{ "-webkit-box-sizing", .box_sizing },
    });
    return map.get(n);
}

/// The longhands a shorthand sets.
pub fn longhands(sh: Shorthand) []const Id {
    return switch (sh) {
        .all => &all_longhands,
        .margin => &.{ .margin_top, .margin_right, .margin_bottom, .margin_left },
        .padding => &.{ .padding_top, .padding_right, .padding_bottom, .padding_left },
        .inset => &.{ .top, .right, .bottom, .left },
        .margin_block => &.{ .margin_top, .margin_bottom },
        .margin_inline => &.{ .margin_left, .margin_right },
        .padding_block => &.{ .padding_top, .padding_bottom },
        .padding_inline => &.{ .padding_left, .padding_right },
        .inset_block => &.{ .top, .bottom },
        .inset_inline => &.{ .left, .right },
        .border => &.{ .border_top_width, .border_right_width, .border_bottom_width, .border_left_width, .border_top_style, .border_right_style, .border_bottom_style, .border_left_style, .border_top_color, .border_right_color, .border_bottom_color, .border_left_color, .border_image_source, .border_image_slice, .border_image_width, .border_image_outset, .border_image_repeat },
        .border_top => &.{ .border_top_width, .border_top_style, .border_top_color },
        .border_right => &.{ .border_right_width, .border_right_style, .border_right_color },
        .border_bottom => &.{ .border_bottom_width, .border_bottom_style, .border_bottom_color },
        .border_left => &.{ .border_left_width, .border_left_style, .border_left_color },
        .border_width => &.{ .border_top_width, .border_right_width, .border_bottom_width, .border_left_width },
        .border_style => &.{ .border_top_style, .border_right_style, .border_bottom_style, .border_left_style },
        .border_color => &.{ .border_top_color, .border_right_color, .border_bottom_color, .border_left_color },
        .border_block => &.{ .border_top_width, .border_bottom_width, .border_top_style, .border_bottom_style, .border_top_color, .border_bottom_color },
        .border_inline => &.{ .border_left_width, .border_right_width, .border_left_style, .border_right_style, .border_left_color, .border_right_color },
        .border_block_start => &.{ .border_top_width, .border_top_style, .border_top_color },
        .border_block_end => &.{ .border_bottom_width, .border_bottom_style, .border_bottom_color },
        .border_inline_start => &.{ .border_left_width, .border_left_style, .border_left_color },
        .border_inline_end => &.{ .border_right_width, .border_right_style, .border_right_color },
        .border_block_width => &.{ .border_top_width, .border_bottom_width },
        .border_block_style => &.{ .border_top_style, .border_bottom_style },
        .border_block_color => &.{ .border_top_color, .border_bottom_color },
        .border_inline_width => &.{ .border_left_width, .border_right_width },
        .border_inline_style => &.{ .border_left_style, .border_right_style },
        .border_inline_color => &.{ .border_left_color, .border_right_color },
        .border_radius => &.{ .border_top_left_radius, .border_top_right_radius, .border_bottom_right_radius, .border_bottom_left_radius },
        .border_image => &.{ .border_image_source, .border_image_slice, .border_image_width, .border_image_outset, .border_image_repeat },
        .outline => &.{ .outline_color, .outline_style, .outline_width },
        .background => &.{ .background_color, .background_image, .background_position_x, .background_position_y, .background_size, .background_repeat, .background_origin, .background_clip, .background_attachment },
        .background_position => &.{ .background_position_x, .background_position_y },
        .font => &.{ .font_family, .font_size, .font_weight, .font_style, .font_stretch, .line_height, .font_variant_caps, .font_variant_numeric, .font_variant_ligatures, .font_feature_settings, .font_variation_settings, .font_kerning, .font_optical_sizing, .font_size_adjust },
        .font_variant => &.{ .font_variant_caps, .font_variant_numeric, .font_variant_ligatures },
        .font_synthesis => &.{ .font_synthesis_weight, .font_synthesis_style, .font_synthesis_small_caps },
        .list_style => &.{ .list_style_type, .list_style_position, .list_style_image },
        .flex => &.{ .flex_grow, .flex_shrink, .flex_basis },
        .flex_flow => &.{ .flex_direction, .flex_wrap },
        .gap, .grid_gap => &.{ .row_gap, .column_gap },
        .grid_row_gap => &.{.row_gap},
        .grid_column_gap => &.{.column_gap},
        .place_content => &.{ .align_content, .justify_content },
        .place_items => &.{ .align_items, .justify_items },
        .place_self => &.{ .align_self, .justify_self },
        .grid_template => &.{ .grid_template_rows, .grid_template_columns, .grid_template_areas },
        .grid => &.{ .grid_template_rows, .grid_template_columns, .grid_template_areas, .grid_auto_rows, .grid_auto_columns, .grid_auto_flow },
        .grid_row => &.{ .grid_row_start, .grid_row_end },
        .grid_column => &.{ .grid_column_start, .grid_column_end },
        .grid_area => &.{ .grid_row_start, .grid_column_start, .grid_row_end, .grid_column_end },
        .columns => &.{ .column_width, .column_count },
        .column_rule => &.{ .column_rule_width, .column_rule_style, .column_rule_color },
        .overflow => &.{ .overflow_x, .overflow_y },
        .text_decoration => &.{ .text_decoration_line, .text_decoration_style, .text_decoration_color, .text_decoration_thickness },
        .white_space => &.{ .white_space_collapse, .text_wrap_mode },
        .text_wrap => &.{ .text_wrap_mode, .text_wrap_style },
        .transition => &.{ .transition_property, .transition_duration, .transition_timing_function, .transition_delay, .transition_behavior },
        .animation => &.{ .animation_name, .animation_duration, .animation_timing_function, .animation_delay, .animation_iteration_count, .animation_direction, .animation_fill_mode, .animation_play_state },
        .mask => &.{ .mask_image, .mask_mode, .mask_repeat, .mask_position, .mask_clip, .mask_origin, .mask_size, .mask_composite },
        .container => &.{ .container_name, .container_type },
        .contain_intrinsic_size => &.{ .contain_intrinsic_width, .contain_intrinsic_height },
        .text_box => &.{ .text_box_trim, .text_box_edge },
        .word_wrap => &.{.overflow_wrap},
    };
}

/// Every longhand except direction and unicode-bidi (what `all` resets).
const all_longhands = blk: {
    @setEvalBranchQuota(100000);
    var out: [count - 2]Id = @splat(.display);
    var k: usize = 0;
    for (@typeInfo(Id).@"enum".fields) |f| {
        const id: Id = @enumFromInt(f.value);
        if (id == .direction or id == .unicode_bidi) continue;
        out[k] = id;
        k += 1;
    }
    break :blk out;
};
