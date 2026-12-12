//! Display list generation: turns a laid-out box tree into a flat list of
//! drawing commands that the consuming project renders.
//!
//! Painting order follows CSS 2.1 Appendix E: each stacking context paints
//! its own background, negative z-index children, in-flow blocks, floats,
//! inline content, positioned descendants (z-index auto/0) and positive
//! z-index children, then outlines. Floats, inline-blocks and positioned
//! boxes without z-index are painted atomically. Clips (overflow,
//! border-radius, clip-path), transforms and opacity/filter/blend groups are
//! expressed as balanced push/pop commands.

const std = @import("std");
const dom = @import("../dom.zig");
const v = @import("../css/values.zig");
const Color = v.Color;
const color_mod = @import("../css/color.zig");
const diff = @import("../style/diff.zig");
const text_mod = @import("../text.zig");
const unit = @import("../layout/unit.zig");
const LU = unit.LU;
const box_mod = @import("../layout/box.zig");
const Box = box_mod.Box;
const list_update = @import("list_update.zig");
const painter = @import("painter.zig");
const Painter = painter.Painter;

pub const RectF = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn fromLU(x: LU, y: LU, w: LU, h: LU) RectF {
        return .{ .x = unit.toPx(x), .y = unit.toPx(y), .w = unit.toPx(w), .h = unit.toPx(h) };
    }

    pub fn inset(r: RectF, t: f32, rt: f32, b: f32, l: f32) RectF {
        return .{ .x = r.x + l, .y = r.y + t, .w = @max(0, r.w - l - rt), .h = @max(0, r.h - t - b) };
    }

    pub fn outset(r: RectF, d: f32) RectF {
        return .{ .x = r.x - d, .y = r.y - d, .w = @max(0, r.w + 2 * d), .h = @max(0, r.h + 2 * d) };
    }

    pub fn right(r: RectF) f32 {
        return r.x + r.w;
    }

    pub fn bottom(r: RectF) f32 {
        return r.y + r.h;
    }
};

/// Corner radii (x, y) in top-left, top-right, bottom-right, bottom-left order.
pub const Radii = [4][2]f32;
pub const no_radii: Radii = @splat(.{ 0, 0 });

pub const RRect = struct {
    rect: RectF,
    radii: Radii = no_radii,

    pub fn isRect(r: RRect) bool {
        for (r.radii) |c| if (c[0] > 0 and c[1] > 0) return false;
        return true;
    }
};

pub const BorderSide = struct {
    width: f32,
    style: v.BorderStyle,
    color: Color,
    /// Shade black inset/outset/groove/ridge with the darken/lighten
    /// algorithm instead of fixed grays (Edge does so for table borders).
    legacy_shading: bool = false,
};

pub const MarkerKind = enum { disc, circle, square, disclosure_open, disclosure_closed };

pub const ControlKind = enum {
    text_field,
    checkbox,
    radio,
    button,
    select_menu,
    list_box,
    textarea,
    meter,
    progress,
    range,
    color_well,
    /// Only the drop-down arrow of a styled (menulist-button) select.
    select_arrow,
};

pub const GradientStop = struct {
    /// Position along the gradient line (fraction of the line length, of
    /// the gradient ray for radial, or of a turn for conic gradients).
    offset: f32,
    color: v.CssColor,
    /// A color hint (interpolation midpoint) rather than a color stop.
    hint: bool = false,
};

/// A gradient with geometry resolved for one tile (in px, relative to the
/// tile's top-left corner).
pub const Gradient = struct {
    kind: v.GradientKind,
    repeating: bool,
    /// linear: start and end of the gradient line.
    x0: f32 = 0,
    y0: f32 = 0,
    x1: f32 = 0,
    y1: f32 = 0,
    /// radial: center and radii; conic: center.
    cx: f32 = 0,
    cy: f32 = 0,
    rx: f32 = 0,
    ry: f32 = 0,
    /// conic: start angle in degrees (0 = up, clockwise).
    angle: f32 = 0,
    stops: []const GradientStop,
    space: color_mod.Space = .srgb,
    hue: color_mod.HueMethod = .shorter,

    /// Color at gradient parameter `t` (8-bit sRGB), without repetition.
    pub fn colorAt(g: *const Gradient, t: f32) Color {
        const stops = g.stops;
        if (stops.len == 0) return Color.rgba(0, 0, 0, 0);
        if (t <= stops[0].offset) return stops[0].color.toRgba();
        var i: usize = 0;
        while (true) {
            var j = i + 1;
            var hint: ?f32 = null;
            if (j < stops.len and stops[j].hint) {
                hint = stops[j].offset;
                j += 1;
            }
            if (j >= stops.len) return stops[i].color.toRgba();
            const a = stops[i];
            const b = stops[j];
            if (t <= b.offset) {
                const span = b.offset - a.offset;
                if (span <= 0) return b.color.toRgba();
                var w = (t - a.offset) / span;
                if (hint) |h_abs| {
                    const h = (h_abs - a.offset) / span;
                    w = if (h <= 0) 1 else if (h >= 1) 0 else std.math.pow(f32, w, @log(0.5) / @log(h));
                }
                return color_mod.interpolateHue(a.color, b.color, std.math.clamp(w, 0, 1), g.space, g.hue);
            }
            i = j;
        }
    }
};

/// A background / mask layer tiling: the first tile, repeated with `step`
/// spacing (when repeating) and painted within `area`.
pub const Tiling = struct {
    area: RectF,
    tile: RectF,
    step_x: f32,
    step_y: f32,
    repeat_x: bool,
    repeat_y: bool,
};

const FilterShadow = struct { dx: f32, dy: f32, blur: f32, color: Color };

/// One mask layer: an image or gradient tiled like a background layer;
/// its alpha (or luminance) masks the element's group.
pub const MaskLayer = struct {
    pub const Source = union(enum) { none, url: []const u8, gradient: *const Gradient };
    source: Source,
    tiling: Tiling,
    luminance: bool = false,
    /// How this layer combines with the layers below it.
    composite: v.CompositeOp = .add,
};

/// A background or mask layer's image and how it tiles (see
/// Painter.tilingFor()).
pub const TiledLayer = struct {
    img: v.Image,
    size: v.BgSizeT(v.computed),
    repeat: [2]v.RepeatStyle,
    x: v.PosComponentT(v.computed),
    y: v.PosComponentT(v.computed),
};

/// The tiling of a mask layer with no source (nothing is tiled).
pub const no_tiling: Tiling = .{ .area = .{ .x = 0, .y = 0, .w = 0, .h = 0 }, .tile = .{ .x = 0, .y = 0, .w = 0, .h = 0 }, .step_x = 0, .step_y = 0, .repeat_x = false, .repeat_y = false };

pub const FilterOp = struct {
    op: v.FilterOp,
    amount: f32,
    shadow: ?FilterShadow = null,
};

/// A 3x3 projective matrix (row-major): [a b c; d e f; g h i] mapping
/// (x, y, 1) in local coordinates to the parent's.
pub const Matrix = [9]f32;
pub const identity: Matrix = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };

pub fn translation(x: f32, y: f32) Matrix {
    return .{ 1, 0, x, 0, 1, y, 0, 0, 1 };
}

/// The transform of push_transform: a CSS transform, or a scroll container
/// scrolling its content (a translation by minus its scroll offset; the
/// viewport's for the root element). Content fixed to the viewport is
/// wrapped in a translation undoing the viewport's scroll (`fixed`).
/// Scrolling only changes these translations (View rewrites them).
pub const Transform = struct {
    m: Matrix,
    scroller: ?*const dom.Node = null,
    fixed: bool = false,
    /// A box with position: sticky: the translation is its offset for the
    /// scroll position of its scroll container (beyond the one laid out,
    /// at offset 0), bounds.stickyShift().
    sticky: ?*const Box = null,
};

pub const ClipShape = union(enum) {
    rrect: RRect,
    /// Clip to the outside of a rounded rect.
    rrect_outside: RRect,
    polygon: struct { points: []const [2]f32, evenodd: bool },
    ellipse: struct { cx: f32, cy: f32, rx: f32, ry: f32 },
};

pub const Command = union(enum) {
    /// Solid fill of a (rounded) rectangle.
    rect: struct { rect: RectF, color: Color, radii: Radii = no_radii },
    /// Box border; sides in top, right, bottom, left order. `rect` is the
    /// border box, `radii` its outer radii.
    border: struct { rect: RectF, sides: [4]BorderSide, radii: Radii = no_radii },
    /// box-shadow: `shape` is the border box (outer) or padding box (inset).
    /// Outer shadows are only painted outside the border box.
    shadow: struct { shape: RRect, dx: f32, dy: f32, blur: f32, spread: f32, color: Color, inset: bool },
    /// A run of text. Glyph i is drawn at x + sum(advances[0..i]).
    text: struct {
        x: f32,
        baseline: f32,
        font: text_mod.FontId,
        size: f32,
        color: Color,
        text: []const u21,
        advances: []const f32,
        /// Font for each code point (from shaping); empty means `font`.
        fonts: []const text_mod.FontId = &.{},
        /// Blur radius (text-shadow); the standard deviation is half of it.
        blur: f32 = 0,
        /// OpenType features the glyphs were shaped with.
        features: []const text_mod.Feature = &.{},
    },
    /// Text decoration line.
    /// `ua_marker`: a spelling/grammar marker (not text color; kept when
    /// text is hidden for the pixel tests).
    line: struct { x0: f32, x1: f32, y: f32, thickness: f32, color: Color, style: v.TextDecorationStyle, ua_marker: bool = false },
    /// An image drawn into `rect`, or tiled when `tiling` is set.
    image: struct { rect: RectF, url: []const u8, tiling: ?Tiling = null, pixelated: bool = false },
    /// border-image: the source (an image or a gradient of img_w x img_h)
    /// is sliced at `slices` (top, right, bottom, left, in source px) and
    /// drawn into `area` with border image widths `widths`.
    border_image: struct {
        url: ?[]const u8 = null,
        gradient: ?*const Gradient = null,
        img_w: f32,
        img_h: f32,
        slices: [4]f32,
        widths: [4]f32,
        area: RectF,
        repeat: [2]v.ImageRepeat,
        fill: bool,
    },
    gradient: struct { gradient: *const Gradient, tiling: Tiling },
    /// Video area (no content without scripting/media pipeline).
    video: struct { rect: RectF },
    marker: struct { rect: RectF, kind: MarkerKind, color: Color },
    /// A native form control widget. Labels/values are drawn as text commands.
    control: struct {
        kind: ControlKind,
        rect: RectF,
        checked: bool = false,
        disabled: bool = false,
        /// meter/progress value in [0, 1]; null for an indeterminate progress.
        value: ?f32 = null,
        /// meter: 0 optimum, 1 suboptimal, 2 even less good.
        meter_level: u8 = 0,
        accent: ?Color = null,
        /// Draw a resize grip in the bottom-right corner (textarea).
        resizer: bool = false,
        /// The dark color scheme applies.
        dark: bool = false,
    },
    push_clip: ClipShape,
    pop_clip,
    /// A group composited with opacity, blend mode and filters (applied to
    /// the group), and backdrop filters (applied to what is behind
    /// `backdrop_shape`).
    push_layer: struct {
        opacity: f32 = 1,
        blend: v.BlendMode = .normal,
        filters: []const FilterOp = &.{},
        backdrop: []const FilterOp = &.{},
        backdrop_shape: ?RRect = null,
        /// Mask layers (first = top); the group's alpha is multiplied by them.
        masks: []const MaskLayer = &.{},
        /// background-clip: text: the group's alpha is multiplied by the
        /// coverage of these text commands.
        text_mask: []const Command = &.{},
    },
    pop_layer,
    push_transform: Transform,
    pop_transform,
};

pub const DisplayList = struct {
    commands: []Command,
    /// Room in the commands' allocation (`commands.ptr[0..capacity]`; 0:
    /// none beyond them), so that updates can grow the list in place.
    capacity: usize = 0,
    width: f32,
    height: f32,
    /// The canvas background (root/body background color over white).
    background: Color = Color.white,
    /// Identifies the list in the boxes' paint ranges (Box.paint_list).
    id: u32 = 0,
    /// The box whose background is the canvas's.
    canvas_source: ?*Box = null,
    /// Runs of commands painted for one box (see Run).
    runs: std.ArrayList(Run) = .empty,
    /// Indices of the runs of fieldsets' decorations (their legends' backdrop
    /// is their ancestors' background).
    fieldset_runs: std.ArrayList(u32) = .empty,
    /// The boxes painted as units (see Box.paint_list).
    units: []const *Box = &.{},
    /// What subtrees painted (see Span; Box.span_list): empty unless built
    /// by buildWith() for a live document.
    spans: []const Span = &.{},
    /// Updated (or partly, by an update that gave up) since it was built:
    /// its spans no longer hold.
    modified: bool = false,
};

/// Distance between consecutive painting events (beginning or end of a
/// run or unit) in a built list: room for the events of a part painted
/// again.
pub const seq_step: u64 = 1 << 24;

/// A part of a display list painted by one call for one box, which can be
/// painted again in place: `commands[start..end]`, painted with stacking
/// context `sc` and the clips `clips` pushed.
pub const Run = struct {
    kind: enum { decorations, ifc, outline, marker, replaced },
    box: *Box,
    /// marker: the list item.
    aux: ?*Box = null,
    start: u32,
    end: u32,
    sc: *Box,
    clips: []const *Box,
    /// The box's next run (index + 1; 0: none).
    next: u32 = 0,
    /// When it began and ended among the list's painting events (orders
    /// runs at the same position).
    seq: [2]u64,
    /// Replaced by the runs of a part painted again.
    dead: bool = false,
};

/// What the subtree of a box painted in one phase of its stacking
/// context's painting (see Span): `commands[cmd[0]..cmd[1]]`, with the
/// runs `run`, the units `unit` (list.units) and the painting events `seq`
/// (the painter's sequence before and after).
pub const SpanPart = struct {
    cmd: [2]u32 = .{ 0, 0 },
    run: [2]u32 = .{ 0, 0 },
    unit: [2]u32 = .{ 0, 0 },
    seq: [2]u64 = .{ 0, 0 },
    /// The clips pushed when it began: the clipping boxes of the subtree's
    /// containing block chain (`depth` of them), then `entry` (in the
    /// inline phase, what was left pushed before); when it ended: the same
    /// `depth`, then `exit`. (The outline phase: `depth` is all of them,
    /// and nothing is painted.)
    depth: u32 = 0,
    entry: []const *Box = &.{},
    exit: []const *Box = &.{},
    /// Recorded, and what it painted depends on the subtree alone (and on
    /// the clips it began with): it can be copied into a list built again
    /// when the subtree is the same.
    ok: bool = false,
};

/// What a box's subtree painted in a list, phase by phase (blocks: its
/// backgrounds and borders; inline content; outlines), and the
/// positioned descendants and stacking contexts it holds: a list built
/// again from a relayout copies them when the subtree was reused as it
/// was laid out (Box.gen, Box.clean_gen) and stands where it stood.
pub const Span = struct {
    box: *Box,
    /// The box's span in the list this one was built from (no_span: none).
    prev: u32 = no_span,
    /// The box's border box when painted.
    abs_x: LU,
    abs_y: LU,
    width: LU,
    height: LU,
    /// The stacking context painting it.
    sc: *Box,
    parts: [3]SpanPart = .{ .{}, .{}, .{} },
    /// Blocks phase: the floats it collected (painted with the context).
    floats: []const *Box = &.{},
    /// The descendants that its stacking context paints (Painter.collect),
    /// by z-index: negative, zero and auto, positive.
    collected: [3][]const *Box = .{ &.{}, &.{}, &.{} },
    has_collected: bool = false,

    pub const no_span = std.math.maxInt(u32);
};

/// Counters of list builds that copied parts of the previous list (for
/// measuring).
// zlinter-disable-next-line no_global_vars - measuring counters the harness (interbench) reads; no build context outlives a list to hold them
pub var reuse_stats: struct { builds: u64 = 0, copied_cmds: u64 = 0, cmds: u64 = 0, spans: u64 = 0, moved: u64 = 0, not_moved: u64 = 0 } = .{};
/// Off: lists are always painted anew (for comparing).
// zlinter-disable-next-line no_global_vars - debug knob the harness (interbench) sets before building
pub var reuse_enabled = true;
/// Off: only what stands where it was painted is copied.
// zlinter-disable-next-line no_global_vars - debug knob for comparing list reuse, set by hand when measuring
pub var reuse_moved = true;

// zlinter-disable-next-line no_global_vars - process-wide list ids (atomic): ids must differ across every View and thread
pub var next_list_id = std.atomic.Value(u32).init(1);

/// A part of a list replaced by update(): commands[old_start..old_end] of
/// the list before became commands[new_start..new_end].
pub const Damage = struct {
    old_start: u32,
    old_end: u32,
    new_start: u32,
    new_end: u32,
    /// The new commands differ from the old ones in colors only (same
    /// count and geometry: they reach the same pixels).
    same_geometry: bool = false,
    /// The area (document coordinates) the old and new commands draw into.
    rect: ?RectF = null,
};

/// The painter's geometry rules, for queries that must agree with painting
/// (hit testing).
pub const geometry = struct {
    /// The parent on the containing block chain (whose clips apply).
    pub fn clipParent(b: *Box) ?*Box {
        return Painter.cbParent(b);
    }
    /// Whether the box clips its content (overflow, contain: paint).
    pub fn clipsContent(b: *const Box) bool {
        return Painter.clipsContent(b);
    }
    /// The overflow clip of a box that clips its content.
    pub fn overflowClip(b: *Box) RRect {
        return Painter.overflowClipRect(b);
    }
    /// The border box with its radii.
    pub fn borderBox(b: *Box) RRect {
        return Painter.borderRRect(b);
    }
    /// The border box's rectangle (without its corner radii).
    pub fn borderRect(b: *Box) RectF {
        return Painter.borderRect(b);
    }
    pub fn isVisible(b: *const Box) bool {
        return Painter.visible(b);
    }
    pub fn isStackingContext(b: *const Box) bool {
        return Painter.isStackingContext(b);
    }
    pub fn isPositioned(b: *const Box) bool {
        return Painter.isPositioned(b);
    }
    /// A box whose content scrolls (see View.scrollTo).
    pub fn isScrollContainer(b: *const Box) bool {
        return Painter.isScrollContainer(b);
    }
    /// The block container whose inline layout paints `b` (an inline box).
    pub fn inlineContainer(b: *Box) ?*Box {
        return Painter.geometryContainer(b);
    }
};

/// Whether two commands differ at most in colors.
/// Whether two commands are the same (of lists built from different
/// layouts of one document: boxes are compared by their nodes).
pub fn sameCommand(a: Command, b: Command) bool {
    if (a == .push_transform and b == .push_transform) {
        const x = a.push_transform;
        const y = b.push_transform;
        if ((x.sticky == null) != (y.sticky == null)) return false;
        if (x.sticky) |sx| if (sx.node != y.sticky.?.node) return false;
        return std.mem.eql(f32, &x.m, &y.m) and x.scroller == y.scroller and x.fixed == y.fixed;
    }
    return diff.deepEql(Command, a, b);
}

pub fn sameGeometry(a: Command, b: Command) bool {
    @setEvalBranchQuota(1_000_000);
    return eqlIgnoringColors(Command, a, b);
}

fn eqlIgnoringColors(comptime T: type, a: T, b: T) bool {
    if (T == Color) return true;
    switch (@typeInfo(T)) {
        .float => return @as(@Int(.unsigned, @bitSizeOf(T)), @bitCast(a)) == @as(@Int(.unsigned, @bitSizeOf(T)), @bitCast(b)),
        .int, .bool, .@"enum", .void => return a == b,
        .optional => |o| {
            if (a == null or b == null) return a == null and b == null;
            return eqlIgnoringColors(o.child, a.?, b.?);
        },
        .array => |arr| {
            for (a, b) |x, y| if (!eqlIgnoringColors(arr.child, x, y)) return false;
            return true;
        },
        .vector => return @reduce(.And, a == b),
        .pointer => |p| switch (p.size) {
            .slice => {
                if (a.len != b.len) return false;
                if (a.ptr == b.ptr) return true;
                for (a, b) |x, y| if (!eqlIgnoringColors(p.child, x, y)) return false;
                return true;
            },
            .one => {
                if (a == b) return true;
                if (@typeInfo(p.child) == .@"opaque" or @typeInfo(p.child) == .@"fn") return false;
                return eqlIgnoringColors(p.child, a.*, b.*);
            },
            .many, .c => return a == b,
        },
        .@"struct" => |s| {
            if (s.layout == .@"packed") return std.meta.eql(a, b);
            inline for (s.fields) |f| if (!eqlIgnoringColors(f.type, @field(a, f.name), @field(b, f.name))) return false;
            return true;
        },
        .@"union" => |u| {
            if (u.tag_type == null) return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            switch (a) {
                inline else => |pa, tag| return eqlIgnoringColors(@TypeOf(pa), pa, @field(b, @tagName(tag))),
            }
        },
        else => return false,
    }
}

/// Debugging: print where updateRelayout() gives up.
// zlinter-disable-next-line no_global_vars - debug knob the harness (interbench) sets; read where an update gives up, with no context at hand
pub var debug_why = false;

// ----------------------------------------------------------------------
// Border shading helpers for consumers (Blink's algorithm).

fn quantize(x: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(x, 0, 1) * 255));
}

/// Blink's Color::Dark().
pub fn darken(col: Color) Color {
    if (col.r == 255 and col.g == 255 and col.b == 255) return Color.rgba(171, 171, 171, col.a);
    const r = @as(f32, @floatFromInt(col.r)) / 255;
    const g = @as(f32, @floatFromInt(col.g)) / 255;
    const b = @as(f32, @floatFromInt(col.b)) / 255;
    const vmax = @max(r, @max(g, b));
    const m: f32 = if (vmax == 0) 0 else @max(0, (vmax - 0.33) / vmax);
    return Color.rgba(quantize(r * m), quantize(g * m), quantize(b * m), col.a);
}

/// Blink's Color::Light().
pub fn lighten(col: Color) Color {
    if (col.r == 0 and col.g == 0 and col.b == 0) return Color.rgba(84, 84, 84, col.a);
    const r = @as(f32, @floatFromInt(col.r)) / 255;
    const g = @as(f32, @floatFromInt(col.g)) / 255;
    const b = @as(f32, @floatFromInt(col.b)) / 255;
    const vmax = @max(r, @max(g, b));
    const m = @min(1.0, vmax + 0.33) / vmax;
    return Color.rgba(quantize(r * m), quantize(g * m), quantize(b * m), col.a);
}

fn linearize(c8: u8) f32 {
    const c = @as(f32, @floatFromInt(c8)) / 255;
    return if (c <= 0.04045) c / 12.92 else std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
}

fn relativeLuminance(col: Color) f32 {
    return 0.2126 * linearize(col.r) + 0.7152 * linearize(col.g) + 0.0722 * linearize(col.b);
}

fn insetOutsetColorEx(is_darken: bool, col: Color, legacy: bool) Color {
    // Black is special-cased to fixed gray shades (like Firefox).
    if (!legacy and col.r == 0 and col.g == 0 and col.b == 0) return if (is_darken) Color.rgba(154, 154, 154, col.a) else Color.rgba(238, 238, 238, col.a);
    const lum = relativeLuminance(col);
    if (lum <= 0.014443844) return if (is_darken) lighten(col) else lighten(lighten(col));
    if (is_darken) return darken(col);
    return if (lum > 0.83077) col else lighten(col);
}

pub fn borderSideColorEx(style: v.BorderStyle, side: usize, inner: bool, col: Color, legacy: bool) Color {
    const top_left = side == 0 or side == 3;
    return switch (style) {
        .inset => insetOutsetColorEx(top_left, col, legacy),
        .outset => insetOutsetColorEx(!top_left, col, legacy),
        .groove => insetOutsetColorEx(top_left != inner, col, legacy),
        .ridge => insetOutsetColorEx(top_left == inner, col, legacy),
        .none, .hidden, .dotted, .dashed, .solid, .double => col,
    };
}

// ----------------------------------------------------------------------
// Building and updating lists (list_update.zig, painter.zig).

pub const update = list_update.update;
pub const updateDamage = list_update.updateDamage;
pub const RelayoutInputs = list_update.RelayoutInputs;
pub const updateRelayout = list_update.updateRelayout;
pub const BuildBuffers = painter.BuildBuffers;
pub const build = painter.build;
pub const buildWith = painter.buildWith;
