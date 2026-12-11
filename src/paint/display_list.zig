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
const control_layout = @import("../layout/control.zig");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const v = @import("../css/values.zig");
const Color = v.Color;
const color_mod = @import("../css/color.zig");
const numeric = @import("../css/numeric.zig");
const ComputedStyle = @import("../style/computed.zig").ComputedStyle;
const serialize = @import("../style/serialize.zig");
const text_mod = @import("../text.zig");
const unit = @import("../layout/unit.zig");
const LU = unit.LU;
const box_mod = @import("../layout/box.zig");
const Box = box_mod.Box;
const layout = @import("../layout/layout.zig");
const inline_mod = @import("../layout/inline.zig");
const control_mod = @import("../layout/control.zig");
const selector = @import("../css/selector.zig");
const bounds = @import("bounds.zig");
const fieldtext = @import("fieldtext.zig");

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

pub const FilterShadow = struct { dx: f32, dy: f32, blur: f32, color: Color };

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
const seq_step: u64 = 1 << 24;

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
pub var reuse_stats: struct { builds: u64 = 0, copied_cmds: u64 = 0, cmds: u64 = 0, spans: u64 = 0, moved: u64 = 0, not_moved: u64 = 0 } = .{};
/// Off: lists are always painted anew (for comparing).
pub var reuse_enabled = true;
/// Off: only what stands where it was painted is copied.
pub var reuse_moved = true;

var next_list_id = std.atomic.Value(u32).init(1);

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
    return @import("../style/diff.zig").deepEql(Command, a, b);
}

pub fn sameGeometry(a: Command, b: Command) bool {
    @setEvalBranchQuota(1_000_000);
    return eqlIgnoringColors(Command, a, b);
}

fn eqlIgnoringColors(comptime T: type, a: T, b: T) bool {
    if (T == Color) return true;
    switch (@typeInfo(T)) {
        .float => return @as(std.meta.Int(.unsigned, @bitSizeOf(T)), @bitCast(a)) == @as(std.meta.Int(.unsigned, @bitSizeOf(T)), @bitCast(b)),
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
            else => return a == b,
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

/// Updates `list` (built from `res`) after the styles of the boxes
/// `changed` changed in paint-only ways (layout.restyle.applyPaintOnly):
/// the parts of the list painting them, and what depends on them
/// (decorations of descendants' text, legends' backdrop), are painted
/// again in place: the boxes' own runs (decorations, inline content,
/// outlines...) or the units (stacking contexts, positioned boxes, floats,
/// atomic inlines) painting them. False (list unchanged or partly updated)
/// when that isn't possible: build the list again.
pub fn update(arena: Allocator, list: *DisplayList, res: *const layout.LayoutResult, text: text_mod.TextBackend, changed: []const *Box) !bool {
    return updateDamage(arena, list, res, text, changed, null);
}

/// update(), appending the parts replaced to `damage` (for redrawing only
/// what changed).
pub fn updateDamage(arena: Allocator, list: *DisplayList, res: *const layout.LayoutResult, text: text_mod.TextBackend, changed: []const *Box, damage: ?*std.ArrayList(Damage)) !bool {
    layout.resolvePositions(res);
    const Part = struct { start: u32, end: u32, seq: [2]u64, run: ?u32, unit: ?*Box };
    var parts: std.ArrayList(Part) = .empty;
    const id = list.id;
    const S = struct {
        fn unitOf(b: *Box, lid: u32) ?*Box {
            var u: ?*Box = b;
            while (u) |y| : (u = y.parent) if (y.paint_list == lid) return y;
            return null;
        }
        fn addUnit(ps: *std.ArrayList(Part), a: Allocator, u: *Box) !bool {
            if (u.parent == null) return false;
            try ps.append(a, .{ .start = u.paint_start, .end = u.paint_end, .seq = u.paint_seq, .run = null, .unit = u });
            return true;
        }
        fn addRun(ps: *std.ArrayList(Part), a: Allocator, l: *const DisplayList, ri: u32) !void {
            const run = l.runs.items[ri];
            if (run.dead) return;
            try ps.append(a, .{ .start = run.start, .end = run.end, .seq = run.seq, .run = ri, .unit = null });
        }
        fn addRuns(ps: *std.ArrayList(Part), a: Allocator, l: *const DisplayList, b: *Box) !usize {
            if (b.run_list != l.id) return 0;
            var n: usize = 0;
            // (Dead runs are unlinked on the way: a box painted again by
            // every update would walk all its earlier runs each time.)
            var link: *u32 = &b.run_head;
            while (link.* != 0) {
                const run = &l.runs.items[link.* - 1];
                if (run.dead) {
                    link.* = run.next;
                    continue;
                }
                try addRun(ps, a, l, link.* - 1);
                n += 1;
                link = &run.next;
            }
            return n;
        }
        /// Everything painted for the subtree of `b` (runs and units).
        fn addSubtree(ps: *std.ArrayList(Part), a: Allocator, l: *const DisplayList, b: *Box) !void {
            var c = b.first_child;
            while (c) |ch| : (c = ch.next_sibling) {
                if (ch.paint_list == l.id) _ = try addUnit(ps, a, ch);
                _ = try addRuns(ps, a, l, ch);
                try addSubtree(ps, a, l, ch);
            }
            if (b.marker) |m| _ = try addRuns(ps, a, l, m);
        }
        /// The runs of the cells of `table` with a border from `src`.
        fn addCells(ps: *std.ArrayList(Part), a: Allocator, l: *const DisplayList, b: *Box, src: *const Box) !void {
            var c = b.first_child;
            while (c) |ch| : (c = ch.next_sibling) {
                if (ch.kind == .table_cell) {
                    const sides = ch.collapsed orelse continue;
                    const uses = for (sides) |sd| {
                        if (sd.src == src) break true;
                    } else false;
                    if (!uses) continue;
                    if (ch.paint_list == l.id) _ = try addUnit(ps, a, ch);
                    _ = try addRuns(ps, a, l, ch);
                } else if (ch.kind != .table) try addCells(ps, a, l, ch, src);
            }
        }
        fn isDescendant(d: *const Box, anc: *const Box) bool {
            var x: ?*const Box = d.parent;
            while (x) |y| : (x = y.parent) if (y == anc) return true;
            return false;
        }
    };
    for (changed) |x| {
        // The canvas background, or painted by the root context.
        // (Also <body> under the root: its background may become the
        // canvas's.)
        if (x == list.canvas_source or x.parent == null) return false;
        if (x.isTag(.body) and x.parent.?.parent == null) return false;
        if (x.paint_list == id) {
            // A unit: painted again as such (unless what it is changed).
            if (x.paint_real != Painter.isStackingContext(x)) return false;
            if (!try S.addUnit(&parts, arena, x)) return false;
        } else if (Painter.isStackingContext(x)) {
            // Became a stacking context.
            return false;
        } else {
            var found = try S.addRuns(&parts, arena, list, x);
            // Inline content is painted with its formatting context.
            if (x.kind == .text or x.kind == .inline_box or x.kind == .line_break or x.kind == .word_break or x.kind == .marker) {
                if (Painter.geometryContainer(x)) |cont| {
                    found += try S.addRuns(&parts, arena, list, cont);
                    // Inside a positioned inline box: painted by its unit.
                    if (S.unitOf(x, id)) |u| if (S.isDescendant(u, cont)) {
                        if (!try S.addUnit(&parts, arena, u)) return false;
                    };
                }
            }
            if (found == 0) {
                // Painted within a unit only (or not at all): the unit.
                const u = S.unitOf(x, id) orelse return false;
                if (!try S.addUnit(&parts, arena, u)) return false;
            }
        }
        // Text decorations of descendants' text come from x.
        if (x.style.text_decoration_line.any()) try S.addSubtree(&parts, arena, list, x);
        // Collapsed table borders: cells paint the colors of their
        // neighbours, rows, groups and table.
        if (x.style.border_collapse == .collapse) {
            var t: ?*Box = x;
            while (t) |y| : (t = y.parent) if (y.kind == .table) break;
            if (t) |table| try S.addCells(&parts, arena, list, table, x);
        }
        // Legends' backdrop is an ancestor's background.
        for (list.fieldset_runs.items) |ri| {
            if (S.isDescendant(list.runs.items[ri].box, x)) try S.addRun(&parts, arena, list, ri);
        }
    }
    // In painting order; a part nested in another is painted with it.
    std.mem.sort(Part, parts.items, {}, struct {
        fn lt(_: void, a: Part, b: Part) bool {
            return a.seq[0] < b.seq[0];
        }
    }.lt);
    var top: std.ArrayList(Part) = .empty;
    for (parts.items) |part| {
        if (top.items.len > 0 and part.seq[1] <= top.items[top.items.len - 1].seq[1]) continue;
        try top.append(arena, part);
    }
    // Paint them again (at their new positions: earlier parts can change
    // the number of commands), with the runs inside them recorded anew.
    list.modified = true;
    const Done = struct { part: Part, cmds: []Command, delta: i64, new_start: u32 };
    const done = try arena.alloc(Done, top.items.len);
    var shift: i64 = 0;
    const first_new_run: u32 = @intCast(list.runs.items.len);
    for (top.items, done) |part, *d| {
        var p: Painter = .{
            .arena = arena,
            .grow = arena,
            .text = text,
            .images = res.images,
            .doc_w = list.width,
            .doc_h = list.height,
            .vp_w = res.viewport.width,
            .vp_h = res.viewport.height,
            .sc = undefined,
            .list_id = id,
            .base = @intCast(@as(i64, part.start) + shift),
            .canvas_source = list.canvas_source,
            .runs = list.runs,
            .fieldset_runs = list.fieldset_runs,
            .seq = part.seq[0],
            .seq_inc = 1,
            .seq_limit = part.seq[1],
        };
        if (part.unit) |u| {
            p.sc = u;
            p.again_unit = u;
            try p.paintStackingContext(u, u.paint_real);
        } else {
            const run = list.runs.items[part.run.?];
            p.sc = run.sc;
            try p.clips.appendSlice(p.grow, run.clips);
            const rs = try p.beginRun();
            switch (run.kind) {
                .decorations => try p.paintDecorationsRaw(run.box),
                .ifc => try p.paintIfcRaw(run.box, run.box.ifc.?, run.box),
                .outline => {
                    try p.paintOutlineRaw(run.box);
                    try p.restoreClips(rs.clips);
                },
                .marker => try p.paintMarkerRaw(run.box, run.aux.?),
                .replaced => try p.paintReplacedRaw(run.box),
            }
            try p.endRunAt(rs, run.kind, run.box, run.aux, part.seq);
            // What it leaves of the clips pushed, for the commands after it:
            // as the commands it replaces did (what follows was painted
            // with them pushed, or without). (Outlines leave them as they
            // find them.)
            const leaves = !std.mem.eql(*Box, p.clips.items, rs.clips);
            var depth: i32 = 0;
            var low: i32 = 0;
            for (list.commands[part.start..part.end]) |c| switch (c) {
                .push_clip => depth += 1,
                .pop_clip => {
                    depth -= 1;
                    low = @min(low, depth);
                },
                else => {},
            };
            if (run.kind != .outline and leaves != (depth != 0 or low < 0)) {
                list.runs = p.runs;
                list.fieldset_runs = p.fieldset_runs;
                return false;
            }
        }
        list.runs = p.runs;
        list.fieldset_runs = p.fieldset_runs;
        // No room left in the sequence for its events, or new units: build
        // again.
        if (p.seq_overflow or p.units.items.len > 0) return false;
        d.* = .{ .part = part, .cmds = p.cmds.items, .delta = @as(i64, @intCast(p.cmds.items.len)) - @as(i64, part.end - part.start), .new_start = p.base };
        shift += d.delta;
    }
    if (damage) |out| for (done) |d| {
        const same = d.cmds.len == d.part.end - d.part.start and for (d.cmds, list.commands[d.part.start..d.part.end]) |x, y| {
            if (!sameGeometry(x, y)) break false;
        } else true;
        // (The old commands are still in the list.)
        const sm: ?Matrix = if (d.part.unit) |u| bounds.unitMatrix(u) else bounds.runMatrix(list.runs.items[d.part.run.?]);
        var acc: bounds.Acc = .{};
        if (bounds.ofCommands(list.commands[d.part.start..d.part.end], sm)) |r| acc.add(r);
        if (!same) if (bounds.ofCommands(d.cmds, sm)) |r| acc.add(r);
        // Inside a filtered box (its layer is pushed outside the part): a
        // blur or a shadow spreads what changed past its bounds, in the
        // layer's own way. Everything, then.
        var filtered = false;
        var fb: ?*const Box = if (d.part.unit) |u| u.parent else list.runs.items[d.part.run.?].box;
        while (fb) |x| : (fb = x.parent) if (x.style.rare.filter.len > 0) {
            filtered = true;
            break;
        };
        if (filtered) acc.add(.{ .x = 0, .y = 0, .w = list.width, .h = list.height });
        try out.append(arena, .{ .old_start = d.part.start, .old_end = d.part.end, .new_start = d.new_start, .new_end = d.new_start + @as(u32, @intCast(d.cmds.len)), .same_geometry = same, .rect = acc.rect() });
    };
    // The old runs inside the parts are replaced. (The parts are in
    // sequence order and apart: the one a run can be inside is the last
    // that begins at or before it.)
    const Inside = struct {
        fn part(ps: []const Part, run: *const Run) bool {
            if (ps.len <= 4) {
                // (A part or two, as for a hover or a keystroke: the run
                // against each.)
                for (ps) |p| if (p.seq[0] <= run.seq[0] and run.seq[1] <= p.seq[1]) return true;
                return false;
            }
            var lo: usize = 0;
            var hi: usize = ps.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (ps[mid].seq[0] <= run.seq[0]) lo = mid + 1 else hi = mid;
            }
            return lo > 0 and run.seq[1] <= ps[lo - 1].seq[1];
        }
    };
    // The commands.
    const same_sizes = for (done) |d| {
        if (d.delta != 0) break false;
    } else true;
    // (Otherwise in the pass that moves the runs' positions below: one walk
    // over the runs.)
    if (same_sizes) for (list.runs.items[0..first_new_run]) |*run| {
        if (!run.dead and Inside.part(top.items, run)) run.dead = true;
    };
    if (same_sizes) {
        for (done) |d| @memcpy(list.commands[d.part.start..d.part.end], d.cmds);
    } else {
        const len: usize = @intCast(@as(i64, @intCast(list.commands.len)) + shift);
        // (The parts are in sequence order, their ends too: the changes
        // before a position are those of the first so many parts.)
        const sums = try arena.alloc(i64, done.len + 1);
        sums[0] = 0;
        for (done, 0..) |d, k| sums[k + 1] = sums[k] + d.delta;
        if (len <= list.capacity) {
            // In place: the commands kept between the parts move by the
            // changes before them, those that move left from the first
            // (into room already left), then those that move right from
            // the last; what doesn't move (parts whose changes cancel out:
            // a row's buttons hidden, the next row's shown) stays.
            const old_len = list.commands.len;
            const all = list.commands.ptr[0..list.capacity];
            const Seg = struct {
                fn of(ds: []const Done, k: usize, end: usize) [2]usize {
                    return .{ if (k == 0) 0 else ds[k - 1].part.end, if (k == ds.len) end else ds[k].part.start };
                }
            };
            for (0..done.len + 1) |k| {
                if (sums[k] >= 0) continue;
                const seg = Seg.of(done, k, old_len);
                const to: usize = @intCast(@as(i64, @intCast(seg[0])) + sums[k]);
                std.mem.copyForwards(Command, all[to..][0 .. seg[1] - seg[0]], all[seg[0]..seg[1]]);
            }
            var k = done.len + 1;
            while (k > 0) {
                k -= 1;
                if (sums[k] <= 0) continue;
                const seg = Seg.of(done, k, old_len);
                const to: usize = @intCast(@as(i64, @intCast(seg[0])) + sums[k]);
                std.mem.copyBackwards(Command, all[to..][0 .. seg[1] - seg[0]], all[seg[0]..seg[1]]);
            }
            for (done) |d| @memcpy(all[d.new_start..][0..d.cmds.len], d.cmds);
            list.commands = all[0..len];
        } else {
            // (With room for later growth.)
            const cap = len + len / 4 + 16;
            const all = try arena.alloc(Command, cap);
            const out = all[0..len];
            var src: usize = 0;
            var dst: usize = 0;
            for (done) |d| {
                const keep = d.part.start - src;
                @memcpy(out[dst..][0..keep], list.commands[src..d.part.start]);
                dst += keep;
                @memcpy(out[dst..][0..d.cmds.len], d.cmds);
                dst += d.cmds.len;
                src = d.part.end;
            }
            @memcpy(out[dst..], list.commands[src..]);
            list.commands = out;
            list.capacity = cap;
        }
        // Positions after (or around) the parts move: by the changes of the
        // parts that ended before (sequence order).
        // (The parts are in order of their beginnings and of their ends:
        // found by bisection, their changes summed up front.)
        const Shift = struct {
            ds: []const Done,
            sums: []const i64,
            /// The changes of the parts that ended at or before `seq`.
            fn before(s: @This(), seq: u64) i64 {
                var lo: usize = 0;
                var hi: usize = s.ds.len;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    if (s.ds[mid].part.seq[1] <= seq) lo = mid + 1 else hi = mid;
                }
                return s.sums[lo];
            }
            /// Whether `seq` is inside a part.
            fn inside(s: @This(), seq: u64) bool {
                var lo: usize = 0;
                var hi: usize = s.ds.len;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    if (s.ds[mid].part.seq[0] <= seq) lo = mid + 1 else hi = mid;
                }
                return lo > 0 and seq <= s.ds[lo - 1].part.seq[1];
            }
        };
        const sh: Shift = .{ .ds = done, .sums = sums };
        for (list.runs.items[0..first_new_run]) |*run| {
            if (run.dead) continue;
            if (Inside.part(top.items, run)) {
                run.dead = true;
                continue;
            }
            run.start = @intCast(@as(i64, run.start) + sh.before(run.seq[0]));
            run.end = @intCast(@as(i64, run.end) + sh.before(run.seq[1]));
        }
        for (list.units) |u| {
            // Units painted again have their new positions.
            if (sh.inside(u.paint_seq[0])) continue;
            u.paint_start = @intCast(@as(i64, u.paint_start) + sh.before(u.paint_seq[0]));
            u.paint_end = @intCast(@as(i64, u.paint_end) + sh.before(u.paint_seq[1]));
        }
    }
    return true;
}

/// Debugging: print where updateRelayout() gives up.
pub var debug_why = false;

fn no(line: u32) bool {
    if (debug_why) std.debug.print("  list update after relayout: gave up at display_list.zig:{d}\n", .{line});
    return false;
}

/// Updates `list` (built from the layout before `res`) after a relayout
/// that changed no geometry outside inline content and nothing about which
/// boxes there are: a text change that fits where the text was, with
/// paint-only style changes or without. The boxes built anew take the
/// place of the previous ones in the list's records (the runs and units of
/// the boxes they replace, by node), and the inline content they hold is
/// painted again in place, as update() paints changed boxes; `repaint`:
/// more boxes to paint again (form controls whose values changed).
///
/// False (the list unchanged, or partly updated: build it again) when it
/// can't tell that a new list would be the same elsewhere: a box built
/// anew that has no previous box or isn't where and what the previous one
/// was, a reused box (`track.kept`) that moved, changed size or was laid
/// out again, anonymous boxes or markers built anew, table parts, a
/// different document size. The caller has checked that no element's style
/// changed in more than paint-only ways and that no node was inserted or
/// removed. `prev_boxes`, `prev_root`: the previous layout's (its boxes
/// are as they were painted: a relayout builds new ones beside them).
pub fn updateRelayout(arena: Allocator, scratch: Allocator, list: *DisplayList, res: *const layout.LayoutResult, prev_boxes: *const @FieldType(layout.LayoutResult, "boxes"), prev_root: ?*const Box, track: *const layout.Track, text: text_mod.TextBackend, repaint: []const *Box, damage: ?*std.ArrayList(Damage)) !bool {
    if (!track.tracked or track.lost_wrappers or track.oof_changed or track.sticky_moved) return no(@src().line);
    const root = res.root orelse return no(@src().line);
    const old_root = prev_root orelse return no(@src().line);
    layout.resolvePositions(res);
    if (list.width != unit.toPx(res.document_width) or list.height != unit.toPx(res.document_height)) return no(@src().line);
    const g = res.gen;
    // What was reused is where and as large as it was, its contents as
    // they were laid out.
    for (track.kept.items) |k| {
        const b = k.box;
        if (b.abs_x != k.abs_x or b.abs_y != k.abs_y or b.width != k.width or b.height != k.height or b.laid_out != k.laid_out) return no(@src().line);
        if (b.clean_gen == g or !b.laid_out) continue;
        // (Leaves are laid out anew: to the same size, the same.)
        if ((b.kind == .replaced or b.kind == .control) and b.first_child == null and b.ifc == null and b.marker == null) continue;
        return no(@src().line);
    }
    if (track.in_place) return updateInPlace(arena, scratch, list, res, track, text, repaint, damage);
    const diff = @import("../style/diff.zig");
    const Walk = struct {
        scratch: Allocator,
        g: u32,
        /// The list's id.
        id: u32,
        prev: *const @FieldType(layout.LayoutResult, "boxes"),
        /// Anonymous wrapper built anew -> the previous one in its place.
        anon: std.AutoHashMapUnmanaged(*Box, *Box) = .empty,
        /// Previous box -> the box built in its place.
        pairs: std.AutoHashMapUnmanaged(*Box, *Box) = .empty,
        changed: std.ArrayList(*Box) = .empty,

        fn sameEdges(a: unit.Edges, b: unit.Edges) bool {
            return a.top == b.top and a.right == b.right and a.bottom == b.bottom and a.left == b.left;
        }

        /// A box built anew: false when it doesn't stand for a previous one.
        fn visit(w: *@This(), b: *Box, old_given: ?*Box) Allocator.Error!bool {
            switch (b.kind) {
                // (Painted with their container's inline content.)
                .text, .line_break, .word_break => return true,
                .marker, .table, .table_section, .table_row, .table_cell, .table_caption, .table_column_group, .table_column => return no(@src().line),
                .block_flow, .inline_box, .replaced, .control => {},
            }
            // The previous box: of the same node, or for an anonymous
            // wrapper of inline content the wrapper that was in its place.
            const o = old_given orelse blk: {
                if (b.anonymous) {
                    if (b.node != null or b.kind != .block_flow) return no(@src().line);
                    break :blk w.anon.get(b) orelse return no(@src().line);
                }
                const n = b.node orelse return no(@src().line);
                break :blk w.prev.get(n) orelse return no(@src().line);
            };
            if (o == b or o.gen == w.g or o.node != b.node or o.anonymous != b.anonymous or o.kind != b.kind) return no(@src().line);
            // (In the same place in the tree: its parent's previous box
            // was the previous box's parent.)
            if (o.parent) |op| {
                const np = w.pairs.get(op) orelse return no(@src().line);
                if (np != b.parent) return no(@src().line);
            } else if (b.parent != null) return no(@src().line);
            if (b.marker != null or o.marker != null or b.collapsed != null or o.collapsed != null) return no(@src().line);
            // (The list's translation for a sticky box names the box.)
            if (b.style.position == .sticky or o.style.position == .sticky) return no(@src().line);
            if (b.first_line_style != null or o.first_line_style != null or b.is_first_letter or o.is_first_letter) return no(@src().line);
            if (b.inline_level != o.inline_level or b.laid_out != o.laid_out or b.hidden_content != o.hidden_content or b.top_layer != o.top_layer) return no(@src().line);
            if (b.children_inline != o.children_inline or (b.ifc == null) != (o.ifc == null) or b.control != o.control or b.has_block_children != o.has_block_children or b.wm_root != o.wm_root) return no(@src().line);
            // Where it was, as large as it was. (Inline boxes and atomic
            // inlines, an inline-block sized by its text: laid out with their
            // container's inline content, which is painted again with them;
            // the container is where and as large as it was, and what was
            // reused beside or inside them hasn't moved.)
            if (b.kind != .inline_box and !b.inline_level) {
                if (b.abs_x != o.abs_x or b.abs_y != o.abs_y or b.width != o.width or b.height != o.height or b.rel_x != o.rel_x or b.rel_y != o.rel_y) return no(@src().line);
                if (!sameEdges(b.margin, o.margin) or !sameEdges(b.border, o.border) or !sameEdges(b.padding, o.padding)) return no(@src().line);
                if (b.gutter != o.gutter or b.fieldset_border_offset != o.fieldset_border_offset or b.content_shift != o.content_shift) return no(@src().line);
                if (b.natural_width != o.natural_width or b.natural_height != o.natural_height) return no(@src().line);
            }
            const gop = try w.pairs.getOrPut(w.scratch, o);
            // (Two boxes of one node: which was which isn't known.)
            if (gop.found_existing) return no(@src().line);
            gop.value_ptr.* = b;
            var again = b.ifc != null or b.kind != .block_flow or b.extra != null or o.extra != null;
            if (b.style != o.style) {
                switch (diff.classify(o.style, b.style, if (b.node) |n| isControlNode(n) else false)) {
                    .layout => return no(@src().line),
                    .paint => again = true,
                    .none => {},
                }
                // (Text decoration lines that came or went are drawn with
                // the text of boxes below that weren't built anew.)
                if (@as(u8, @bitCast(o.style.text_decoration_line)) != @as(u8, @bitCast(b.style.text_decoration_line))) return no(@src().line);
                // (Outlines and visibility: as for paint-only changes.)
                const restyle = @import("../layout/restyle.zig");
                if (restyle.linesOrVisibilityDiffer(o.style, b.style) and !restyle.repaintsExactly(b)) return no(@src().line);
            }
            // (Nothing in the list for the previous box: it wasn't painted,
            // inside hidden content, and this one isn't either.)
            if (again and (o.run_list == w.id or o.paint_list == w.id)) try w.changed.append(w.scratch, b);
            var c = b.first_child;
            while (c) |ch| : (c = ch.next_sibling) {
                if (ch.gen == w.g and !try w.visit(ch, null)) return no(@src().line);
            }
            return true;
        }

        fn isControlNode(n: *const dom.Node) bool {
            return n.isHtml(.input) or n.isHtml(.button) or n.isHtml(.select) or n.isHtml(.textarea) or n.isHtml(.meter) or n.isHtml(.progress) or n.isHtml(.option) or n.isHtml(.optgroup);
        }
    };
    var w: Walk = .{ .scratch = scratch, .g = g, .id = list.id, .prev = prev_boxes };
    defer w.pairs.deinit(scratch);
    defer w.changed.deinit(scratch);
    defer w.anon.deinit(scratch);
    for (track.anon.items) |p| try w.anon.put(scratch, p.new, p.old);
    if (root.gen != g) return no(@src().line);
    if (!try w.visit(root, @constCast(old_root))) return no(@src().line);
    for (repaint) |b| {
        for (w.changed.items) |x| {
            if (x == b) break;
        } else try w.changed.append(scratch, b);
    }

    // The new boxes take over the previous ones' places in the list.
    list.modified = true;
    const id = list.id;
    var pit = w.pairs.iterator();
    while (pit.next()) |e| {
        const o = e.key_ptr.*;
        const b = e.value_ptr.*;
        if (o.paint_list == id) {
            b.paint_list = id;
            b.paint_start = o.paint_start;
            b.paint_end = o.paint_end;
            b.paint_real = o.paint_real;
            b.paint_seq = o.paint_seq;
        }
        if (o.run_list == id) {
            b.run_list = id;
            b.run_head = o.run_head;
        }
    }
    // (Pointers that aren't previous boxes are passed by quickly: a filter
    // of the previous boxes' addresses.)
    var filter: [64]u64 = @splat(0);
    const Filter = struct {
        fn slot(p: *const Box) u12 {
            return @truncate((@intFromPtr(p) *% 0x9E3779B97F4A7C15) >> 52);
        }
        fn set(f: *[64]u64, p: *const Box) void {
            const s = slot(p);
            f[s >> 6] |= @as(u64, 1) << @as(u6, @truncate(s));
        }
        fn has(f: *const [64]u64, p: *const Box) bool {
            const s = slot(p);
            return f[s >> 6] & (@as(u64, 1) << @as(u6, @truncate(s))) != 0;
        }
    };
    var kit = w.pairs.keyIterator();
    while (kit.next()) |o| Filter.set(&filter, o.*);
    if (list.canvas_source) |cs| if (Filter.has(&filter, cs)) if (w.pairs.get(cs)) |nb| {
        list.canvas_source = nb;
    };
    for (@constCast(list.units)) |*u| if (Filter.has(&filter, u.*)) if (w.pairs.get(u.*)) |nb| {
        u.* = nb;
    };
    for (list.runs.items) |*run| {
        if (run.dead) continue;
        if (Filter.has(&filter, run.box)) if (w.pairs.get(run.box)) |nb| {
            run.box = nb;
        };
        if (Filter.has(&filter, run.sc)) if (w.pairs.get(run.sc)) |nb| {
            run.sc = nb;
        };
        if (run.aux) |x| if (Filter.has(&filter, x)) if (w.pairs.get(x)) |nb| {
            run.aux = nb;
        };
        // (Each run has its own copy of its clips.)
        for (@constCast(run.clips)) |*cb| if (Filter.has(&filter, cb.*)) if (w.pairs.get(cb.*)) |nb| {
            cb.* = nb;
        };
    }
    if (w.changed.items.len == 0) return true;
    return updateDamage(arena, list, res, text, w.changed.items, damage);
}

/// updateRelayout() after a relayout that kept the box tree (text changes,
/// layout.textChains()): the boxes laid out again stand for themselves,
/// checked against copies of themselves from before as the boxes built
/// anew are against the previous ones; the inline boxes beside them are
/// painted again with their inline content.
fn updateInPlace(arena: Allocator, scratch: Allocator, list: *DisplayList, res: *const layout.LayoutResult, track: *const layout.Track, text: text_mod.TextBackend, repaint: []const *Box, damage: ?*std.ArrayList(Damage)) !bool {
    if (track.in_place_lost) return no(@src().line);
    const id = list.id;
    var changed: std.ArrayList(*Box) = .empty;
    defer changed.deinit(scratch);
    const sameEdges = struct {
        fn f(a: unit.Edges, b: unit.Edges) bool {
            return a.top == b.top and a.right == b.right and a.bottom == b.bottom and a.left == b.left;
        }
    }.f;
    for (track.chain.items) |*sn| {
        const b = sn.box;
        const o = &sn.old;
        switch (b.kind) {
            // (Painted with their container's inline content.)
            .text, .line_break, .word_break => continue,
            .marker, .table, .table_section, .table_row, .table_cell, .table_caption, .table_column_group, .table_column => return no(@src().line),
            .block_flow, .inline_box, .replaced, .control => {},
        }
        if (b.anonymous and (b.node != null or b.kind != .block_flow)) return no(@src().line);
        if (b.marker != null or b.collapsed != null) return no(@src().line);
        if (b.style.position == .sticky) return no(@src().line);
        if (b.first_line_style != null or b.is_first_letter) return no(@src().line);
        if (b.laid_out != o.laid_out or (b.ifc == null) != (o.ifc == null)) return no(@src().line);
        // Where it was, as large as it was (see updateRelayout()).
        if (b.kind != .inline_box and !b.inline_level) {
            if (b.abs_x != o.abs_x or b.abs_y != o.abs_y or b.width != o.width or b.height != o.height or b.rel_x != o.rel_x or b.rel_y != o.rel_y) return no(@src().line);
            if (!sameEdges(b.margin, o.margin) or !sameEdges(b.border, o.border) or !sameEdges(b.padding, o.padding)) return no(@src().line);
            if (b.gutter != o.gutter or b.fieldset_border_offset != o.fieldset_border_offset or b.content_shift != o.content_shift) return no(@src().line);
            if (b.natural_width != o.natural_width or b.natural_height != o.natural_height) return no(@src().line);
        }
        const again = b.ifc != null or b.kind != .block_flow or b.extra != null;
        if (again and (b.run_list == id or b.paint_list == id)) try changed.append(scratch, b);
    }
    for (track.inline_boxes.items) |b| {
        if (b.style.position == .sticky or b.marker != null or b.collapsed != null) return no(@src().line);
        if (b.run_list == id or b.paint_list == id) try changed.append(scratch, b);
    }
    for (repaint) |b| {
        for (changed.items) |x| {
            if (x == b) break;
        } else try changed.append(scratch, b);
    }
    list.modified = true;
    if (changed.items.len == 0) return true;
    return updateDamage(arena, list, res, text, changed.items, damage);
}

/// The growing lists of a build, kept between builds (a live document's
/// lists are built again and again: their capacity is reused). The list
/// built last holds the commands, runs and spans it was built in (`held_*`);
/// the next build fills the others, and can copy from it.
pub const BuildBuffers = struct {
    cmds: std.ArrayList(Command) = .empty,
    runs: std.ArrayList(Run) = .empty,
    spans: std.ArrayList(Span) = .empty,
    fieldset_runs: std.ArrayList(u32) = .empty,
    units: std.ArrayList(*Box) = .empty,
    clips: std.ArrayList(*Box) = .empty,
    ichain: std.ArrayList(*Box) = .empty,
    held_cmds: std.ArrayList(Command) = .empty,
    held_runs: std.ArrayList(Run) = .empty,
    held_spans: std.ArrayList(Span) = .empty,

    pub fn deinit(b: *BuildBuffers) void {
        const grow = std.heap.smp_allocator;
        b.cmds.deinit(grow);
        b.runs.deinit(grow);
        b.spans.deinit(grow);
        b.fieldset_runs.deinit(grow);
        b.units.deinit(grow);
        b.clips.deinit(grow);
        b.ichain.deinit(grow);
        b.held_cmds.deinit(grow);
        b.held_runs.deinit(grow);
        b.held_spans.deinit(grow);
    }
};

pub fn build(arena: Allocator, res: *const layout.LayoutResult, text: text_mod.TextBackend) !DisplayList {
    var bufs: BuildBuffers = .{};
    defer bufs.deinit();
    var l = try buildInto(arena, res, text, &bufs, null, false);
    // (The arrays go with the buffers: copied into the arena, with some
    // room for updates.)
    const cap = l.commands.len + l.commands.len / 8 + 16;
    const cmds = try arena.alloc(Command, cap);
    @memcpy(cmds[0..l.commands.len], l.commands);
    l.commands = cmds[0..l.commands.len];
    l.capacity = cap;
    var runs: std.ArrayList(Run) = .empty;
    try runs.ensureTotalCapacityPrecise(arena, l.runs.items.len + l.runs.items.len / 8 + 16);
    runs.appendSliceAssumeCapacity(l.runs.items);
    l.runs = runs;
    l.spans = &.{};
    return l;
}

/// build(), growing the lists in `bufs` (see BuildBuffers: the list holds
/// some of them until the next build), recording what subtrees painted
/// (spans); `from`: the list built last (from the layout `res` was laid
/// out again from, not updated since), whose parts for subtrees reused
/// as they were are copied instead of painted again (their commands and
/// what they point to stay where they are: the arenas of `from` and of
/// the lists it copied from must outlive the new list).
pub fn buildWith(arena: Allocator, res: *const layout.LayoutResult, text: text_mod.TextBackend, bufs: *BuildBuffers, from: ?*const DisplayList) !DisplayList {
    return buildInto(arena, res, text, bufs, if (reuse_enabled) from else null, true);
}

fn buildInto(arena: Allocator, res: *const layout.LayoutResult, text: text_mod.TextBackend, bufs: *BuildBuffers, from: ?*const DisplayList, record: bool) !DisplayList {
    layout.resolvePositions(res);
    const grow = std.heap.smp_allocator;
    var p: Painter = .{
        .cmds = bufs.cmds,
        .runs = bufs.runs,
        .spans = bufs.spans,
        .fieldset_runs = bufs.fieldset_runs,
        .units = bufs.units,
        .clips = bufs.clips,
        .ichain = bufs.ichain,
        .arena = arena,
        .grow = grow,
        .text = text,
        .images = res.images,
        .doc_w = unit.toPx(res.document_width),
        .doc_h = unit.toPx(res.document_height),
        .vp_w = res.viewport.width,
        .vp_h = res.viewport.height,
        .sc = undefined,
        .list_id = next_list_id.fetchAdd(1, .monotonic),
        .record = record,
        .old = if (from) |f| (if (f.spans.len > 0 and !f.modified) f else null) else null,
        .gen = res.gen,
    };
    p.cmds.clearRetainingCapacity();
    p.runs.clearRetainingCapacity();
    p.spans.clearRetainingCapacity();
    p.fieldset_runs.clearRetainingCapacity();
    p.units.clearRetainingCapacity();
    p.clips.clearRetainingCapacity();
    p.ichain.clearRetainingCapacity();
    const held_cmds = bufs.held_cmds;
    const held_runs = bufs.held_runs;
    const held_spans = bufs.held_spans;
    bufs.* = .{};
    var done = false;
    defer {
        p.fieldset_runs.clearRetainingCapacity();
        p.units.clearRetainingCapacity();
        p.clips.clearRetainingCapacity();
        p.ichain.clearRetainingCapacity();
        if (done) {
            // The list holds the arrays it was built in; the next build
            // fills those of the list before.
            bufs.* = .{ .cmds = held_cmds, .runs = held_runs, .spans = held_spans, .held_cmds = p.cmds, .held_runs = p.runs, .held_spans = p.spans, .fieldset_runs = p.fieldset_runs, .units = p.units, .clips = p.clips, .ichain = p.ichain };
            bufs.cmds.clearRetainingCapacity();
            bufs.runs.clearRetainingCapacity();
            bufs.spans.clearRetainingCapacity();
        } else {
            p.cmds.clearRetainingCapacity();
            p.runs.clearRetainingCapacity();
            p.spans.clearRetainingCapacity();
            bufs.* = .{ .cmds = p.cmds, .runs = p.runs, .spans = p.spans, .held_cmds = held_cmds, .held_runs = held_runs, .held_spans = held_spans, .fieldset_runs = p.fieldset_runs, .units = p.units, .clips = p.clips, .ichain = p.ichain };
        }
    }
    var bg = Color.white;
    if (res.root) |root| {
        p.sc = root;
        // The viewport's scroll (the root element's scroll offset).
        const root_el: ?*const dom.Node = if (root.node) |n| (if (n.isElement()) n else null) else null;
        if (root_el) |re| try p.add(.{ .push_transform = .{ .m = translation(-re.data.element.scroll_x, -re.data.element.scroll_y), .scroller = re } });
        bg = try p.paintCanvas(root);
        try p.paintStackingContext(root, true);
        if (root_el != null) try p.add(.pop_transform);
    }
    if (p.old != null) {
        reuse_stats.builds += 1;
        reuse_stats.cmds += p.cmds.items.len;
    }
    // (Room for updates.)
    try p.cmds.ensureUnusedCapacity(grow, p.cmds.items.len / 8 + 16);
    try p.runs.ensureUnusedCapacity(grow, p.runs.items.len / 8 + 16);
    var fieldset_runs: std.ArrayList(u32) = .empty;
    try fieldset_runs.appendSlice(arena, p.fieldset_runs.items);
    const l: DisplayList = .{ .commands = p.cmds.items, .capacity = p.cmds.capacity, .width = p.doc_w, .height = p.doc_h, .background = bg, .id = p.list_id, .canvas_source = p.canvas_source, .runs = p.runs, .fieldset_runs = fieldset_runs, .units = try arena.dupe(*Box, p.units.items), .spans = p.spans.items };
    done = true;
    return l;
}

const Painter = struct {
    arena: Allocator,
    /// The growing lists (cmds, runs, clips...): the arena, or when
    /// building a general allocator (copied into the arena at the end).
    grow: Allocator,
    text: text_mod.TextBackend,
    images: ?text_mod.ImageBackend,
    doc_w: f32,
    doc_h: f32,
    vp_w: f32,
    vp_h: f32,
    cmds: std.ArrayList(Command) = .empty,
    /// The stacking context (or atomically painted box) being painted.
    sc: *Box,
    /// Boxes whose overflow clip is currently pushed within `sc` (innermost last).
    clips: std.ArrayList(*Box) = .empty,
    /// The box whose background was propagated to the canvas.
    canvas_source: ?*Box = null,
    /// The color scheme of the control being painted is dark.
    current_dark: bool = false,
    /// The list's id and the index of its first command produced here
    /// (for the boxes' paint ranges).
    list_id: u32 = 0,
    base: u32 = 0,
    /// Runs recorded, and units painted (when building).
    runs: std.ArrayList(Run) = .empty,
    fieldset_runs: std.ArrayList(u32) = .empty,
    units: std.ArrayList(*Box) = .empty,
    /// Painting event sequence: the last value, the increment and (when
    /// painting a part again) the part's end, which must not be reached.
    seq: u64 = 0,
    seq_inc: u64 = seq_step,
    seq_limit: u64 = std.math.maxInt(u64),
    seq_overflow: bool = false,
    /// The unit being painted again (update()).
    again_unit: ?*Box = null,
    /// Builds: what subtrees paint is recorded (spans)...
    record: bool = false,
    spans: std.ArrayList(Span) = .empty,
    /// ... and copied from this list when they are the same.
    old: ?*const DisplayList = null,
    /// The layout's generation (Box.gen: built anew by it).
    gen: u32 = 0,
    /// Painted so far that depends on more than the subtree painting it
    /// (on its ancestors, the viewport, the focus): a part painting any
    /// isn't recorded as one to copy.
    taint: u32 = 0,
    /// The inline phase: the clipping boxes of the containing block chain
    /// of the box whose children are being painted (`ichain_ok`: known).
    ichain: std.ArrayList(*Box) = .empty,
    ichain_base: u32 = 0,
    ichain_ok: bool = false,
    /// The last clips recorded for a run (runs share them), and the last
    /// ones copied runs were given in place of others.
    last_clips: []const *Box = &.{},
    remap_from: []const *Box = &.{},
    remap_to: []const *Box = &.{},

    fn nextSeq(p: *Painter) u64 {
        p.seq += p.seq_inc;
        if (p.seq >= p.seq_limit) p.seq_overflow = true;
        return p.seq;
    }

    fn index(p: *const Painter) u32 {
        return p.base + @as(u32, @intCast(p.cmds.items.len));
    }

    /// The state a run starts in.
    const RunStart = struct { start: u32, clips: []const *Box, seq: u64 };

    fn beginRun(p: *Painter) !RunStart {
        return .{ .start = p.index(), .clips = try p.clipsNow(), .seq = p.nextSeq() };
    }

    /// The clips pushed, as a run keeps them (shared with the run before
    /// when the same).
    fn clipsNow(p: *Painter) ![]const *Box {
        if (!std.mem.eql(*Box, p.last_clips, p.clips.items)) p.last_clips = try p.arena.dupe(*Box, p.clips.items);
        return p.last_clips;
    }

    fn endRun(p: *Painter, rs: RunStart, kind: @FieldType(Run, "kind"), b: *Box, aux: ?*Box) !void {
        try p.endRunAt(rs, kind, b, aux, .{ rs.seq, p.nextSeq() });
    }

    fn endRunAt(p: *Painter, rs: RunStart, kind: @FieldType(Run, "kind"), b: *Box, aux: ?*Box, seq: [2]u64) !void {
        const next: u32 = if (b.run_list == p.list_id) b.run_head else 0;
        try p.runs.append(p.grow, .{ .kind = kind, .box = b, .aux = aux, .start = rs.start, .end = p.index(), .sc = p.sc, .clips = rs.clips, .next = next, .seq = seq });
        b.run_list = p.list_id;
        b.run_head = @intCast(p.runs.items.len);
        if (kind == .decorations and b.isTag(.fieldset)) try p.fieldset_runs.append(p.grow, @intCast(p.runs.items.len - 1));
    }

    fn paintDecorations(p: *Painter, b: *Box) Allocator.Error!void {
        const rs = try p.beginRun();
        try p.paintDecorationsRaw(b);
        try p.endRun(rs, .decorations, b, null);
    }

    fn paintOutline(p: *Painter, b: *Box) !void {
        const rs = try p.beginRun();
        try p.paintOutlineRaw(b);
        // The clips pushed for it are left as they were found: an outline
        // that comes or goes (a focus ring) changes nothing for what is
        // painted after it, so its run can be painted again by itself
        // (updateDamage()).
        try p.restoreClips(rs.clips);
        try p.endRun(rs, .outline, b, null);
    }

    /// Pops and pushes clips until the ones pushed are `want` (as they
    /// were at some point of this stacking context's painting).
    fn restoreClips(p: *Painter, want: []const *Box) !void {
        var k: usize = 0;
        while (k < p.clips.items.len and k < want.len and p.clips.items[k] == want[k]) k += 1;
        if (k == p.clips.items.len and k == want.len) return;
        try p.popClipsTo(k);
        for (want[k..]) |cb| {
            try p.add(.{ .push_clip = .{ .rrect = overflowClipRect(cb) } });
            if (scrollerNode(cb)) |sn| try p.add(.{ .push_transform = scrollTransform(sn) });
            try p.clips.append(p.grow, cb);
        }
    }

    fn paintMarker(p: *Painter, m: *Box, li: *Box) !void {
        const rs = try p.beginRun();
        try p.paintMarkerRaw(m, li);
        try p.endRun(rs, .marker, m, li);
    }

    fn paintReplaced(p: *Painter, b: *Box) !void {
        const rs = try p.beginRun();
        try p.paintReplacedRaw(b);
        try p.endRun(rs, .replaced, b, null);
    }

    fn paintIfc(p: *Painter, container: *Box, ifc: *inline_mod.InlineLayout, root: *Box) Allocator.Error!void {
        if (root != container) return p.paintIfcRaw(container, ifc, root);
        const rs = try p.beginRun();
        try p.paintIfcRaw(container, ifc, root);
        try p.endRun(rs, .ifc, container, null);
    }

    fn add(p: *Painter, c: Command) !void {
        var cmd = c;
        if (cmd == .control) cmd.control.dark = p.current_dark;
        try p.cmds.append(p.grow, cmd);
    }

    // ------------------------------------------------------------------
    // Stacking contexts

    fn isFlexOrGridItem(b: *const Box) bool {
        const parent = b.parent orelse return false;
        return parent.style.display.isFlex() or parent.style.display.isGrid();
    }

    fn isStackingContext(b: *const Box) bool {
        if (b.kind == .text or b.kind == .marker or b.kind == .line_break or b.kind == .word_break) return false;
        return b.parent == null or b.top_layer or b.style.isStackingContext(false, isFlexOrGridItem(b));
    }

    fn isPositioned(b: *const Box) bool {
        if (b.kind == .text or b.kind == .marker or b.kind == .line_break or b.kind == .word_break) return false;
        return b.style.position != .static;
    }

    fn zIndex(b: *const Box) i32 {
        if (b.style.position == .static and !isFlexOrGridItem(b)) return 0;
        return b.style.z_index orelse 0;
    }

    fn isAtomicInline(b: *const Box) bool {
        return b.inline_level and b.kind != .inline_box and b.kind != .text;
    }

    const Lists = struct {
        neg: std.ArrayList(*Box) = .empty,
        zero: std.ArrayList(*Box) = .empty,
        pos: std.ArrayList(*Box) = .empty,
    };

    /// Collects the child stacking contexts and positioned boxes that the
    /// stacking context being painted is responsible for.
    fn collect(p: *Painter, b: *Box, lists: *Lists) Allocator.Error!void {
        if (skipsContents(b)) return;
        var c = b.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            if (ch.hidden_content or ch.kind == .text or ch.kind == .line_break or ch.kind == .word_break or ch.kind == .marker) continue;
            // (Painted after everything: see paintStackingContext.)
            if (ch.top_layer) continue;
            if (isStackingContext(ch)) {
                const z = zIndex(ch);
                const list = if (z < 0) &lists.neg else if (z > 0) &lists.pos else &lists.zero;
                try list.append(p.arena, ch);
                continue;
            }
            if (isPositioned(ch)) try lists.zero.append(p.arena, ch);
            if (p.record and spanWorthy(ch)) {
                // (A subtree reused by the layout holds the same.)
                if (p.oldSpan(ch)) |s| if (s.has_collected and ch.gen != p.gen) {
                    try lists.neg.appendSlice(p.arena, s.collected[0]);
                    try lists.zero.appendSlice(p.arena, s.collected[1]);
                    try lists.pos.appendSlice(p.arena, s.collected[2]);
                    const ns_idx = try p.spanOf(ch);
                    const ns = &p.spans.items[ns_idx];
                    ns.collected = s.collected;
                    ns.has_collected = true;
                    continue;
                };
                const n0 = [3]usize{ lists.neg.items.len, lists.zero.items.len, lists.pos.items.len };
                try p.collect(ch, lists);
                const got: [3][]const *Box = .{ try p.dupeBoxes(lists.neg.items[n0[0]..]), try p.dupeBoxes(lists.zero.items[n0[1]..]), try p.dupeBoxes(lists.pos.items[n0[2]..]) };
                const ns_idx = try p.spanOf(ch);
                const ns = &p.spans.items[ns_idx];
                ns.collected = got;
                ns.has_collected = true;
                continue;
            }
            try p.collect(ch, lists);
        }
    }

    fn sortByZ(list: []*Box) void {
        std.mem.sort(*Box, list, {}, struct {
            fn lt(_: void, a: *Box, b: *Box) bool {
                return zIndex(a) < zIndex(b);
            }
        }.lt);
    }

    /// Paints a stacking context (`real`), or an element painted atomically
    /// as if it were one (floats, inline-blocks, positioned boxes without
    /// z-index), whose positioned descendants belong to the parent context.
    fn paintStackingContext(p: *Painter, b: *Box, real: bool) Allocator.Error!void {
        const start = p.index();
        // A unit painted again keeps its place in the sequence.
        const again = p.again_unit == b;
        p.again_unit = null;
        const seq0 = if (again) p.seq else p.nextSeq();
        if (!again and b.paint_list != p.list_id) try p.units.append(p.grow, b);
        defer {
            b.paint_list = p.list_id;
            b.paint_start = start;
            b.paint_end = p.index();
            b.paint_real = real;
            b.paint_seq = .{ seq0, if (again) p.seq_limit else p.nextSeq() };
        }
        // backface-visibility: hidden and turned away: not painted.
        if (b.style.rare.backface_visibility == .hidden and @import("../layout/geometry.zig").facesBackwards(b)) return;
        const saved_clips = p.clips;
        const saved_sc = p.sc;
        p.clips = .empty;
        p.sc = b;
        defer {
            p.clips = saved_clips;
            p.sc = saved_sc;
        }
        const s = b.style;
        var pushed_transform = false;
        var pushed_layer = false;
        var pushed_clip_path = false;
        if (b.parent != null and !(b.kind == .inline_box and !real)) {
            if (s.hasTransform()) {
                try p.add(.{ .push_transform = .{ .m = transformMatrix(b) } });
                pushed_transform = true;
            }
            if (try p.clipPathShape(b)) |shape| {
                try p.add(.{ .push_clip = shape });
                pushed_clip_path = true;
            }
            const has_mask = s.rare.mask_image.len > 1 or s.rare.mask_image[0] != .none;
            if (s.opacity < 1 or s.mix_blend_mode != .normal or s.rare.filter.len > 0 or s.rare.backdrop_filter.len > 0 or has_mask) {
                try p.add(.{ .push_layer = .{
                    .opacity = s.opacity,
                    .blend = s.mix_blend_mode,
                    .filters = try p.filters(s.rare.filter),
                    .backdrop = try p.filters(s.rare.backdrop_filter),
                    .backdrop_shape = if (s.rare.backdrop_filter.len > 0) borderRRect(b) else null,
                    .masks = if (has_mask) try p.maskLayers(b) else &.{},
                } });
                pushed_layer = true;
            }
        }

        if (b.kind == .inline_box) {
            try p.paintInlineBoxContext(b, real);
        } else {
            // 1. The element's own background and border.
            try p.paintDecorations(b);
            if (b.kind == .replaced) {
                try p.applyClipChain(b);
                try p.paintReplaced(b);
            }
            if (b.kind != .control and b.kind != .replaced) {
                var lists: Lists = .{};
                if (real) {
                    try p.collect(b, &lists);
                    sortByZ(lists.neg.items);
                    sortByZ(lists.pos.items);
                }
                // 2. Negative z-index stacking contexts.
                for (lists.neg.items) |c| try p.paintChildContext(c);
                // 3. In-flow block-level descendants.
                var floats: std.ArrayList(*Box) = .empty;
                try p.paintBlocks(b, &floats);
                // 4. Floats.
                for (floats.items) |f| try p.paintAtomic(f);
                // 5. Inline content (the clipping boxes of the containing
                // block chain followed down: this context's own).
                const saved_base = p.ichain_base;
                const saved_ok = p.ichain_ok;
                p.ichain_base = @intCast(p.ichain.items.len);
                p.ichain_ok = true;
                if (clipsContent(b)) try p.ichain.append(p.grow, b);
                try p.paintInline(b);
                p.ichain.shrinkRetainingCapacity(p.ichain_base);
                p.ichain_base = saved_base;
                p.ichain_ok = saved_ok;
                // 6. Positioned descendants with z-index auto/0, in tree order.
                for (lists.zero.items) |c| try p.paintChildContext(c);
                // 7. Positive z-index stacking contexts.
                for (lists.pos.items) |c| try p.paintChildContext(c);
            }
            // 8. Outlines.
            try p.paintOutlines(b);
            // The top layer, above everything (the root's last children).
            if (b.parent == null) {
                var tl = b.first_child;
                while (tl) |t| : (tl = t.next_sibling) if (t.top_layer) try p.paintChildContext(t);
            }
        }

        try p.popClipsTo(0);
        if (pushed_layer) try p.add(.pop_layer);
        if (pushed_clip_path) try p.add(.pop_clip);
        if (pushed_transform) try p.add(.pop_transform);
    }

    /// A positioned (or stacking-context) inline box: its fragments, the
    /// text inside it and its outline.
    fn paintInlineBoxContext(p: *Painter, b: *Box, real: bool) !void {
        _ = real;
        const container = geometryContainer(b) orelse return;
        const ifc = container.ifc orelse return;
        try p.paintIfc(container, ifc, b);
        try p.paintOutlines(b);
    }

    fn paintChildContext(p: *Painter, c: *Box) Allocator.Error!void {
        try p.applyClipChain(cbParent(c));
        // Fixed to the viewport: the viewport's scroll undone.
        const fixed = viewportFixed(c);
        if (fixed) |root| {
            const e = &root.data.element;
            try p.add(.{ .push_transform = .{ .m = translation(e.scroll_x, e.scroll_y), .scroller = root, .fixed = true } });
        }
        // Sticky: moved with the scroll position.
        const sticky = c.style.position == .sticky and c.kind != .text and c.kind != .marker and c.parent != null;
        if (sticky) {
            const sh = bounds.stickyShift(c, p.vp_w, p.vp_h);
            try p.add(.{ .push_transform = .{ .m = translation(sh[0], sh[1]), .sticky = c } });
        }
        try p.paintStackingContext(c, isStackingContext(c));
        if (sticky) try p.add(.pop_transform);
        if (fixed != null) try p.add(.pop_transform);
    }

    /// The root element, for a box positioned relative to the viewport.
    fn viewportFixed(c: *const Box) ?*const dom.Node {
        if (c.style.position != .fixed or c.kind == .text or c.kind == .marker) return null;
        if (cbParent(@constCast(c)) != null) return null;
        var r: *const Box = c;
        while (r.parent) |x| r = x;
        const n = r.node orelse return null;
        return if (n.isElement()) n else null;
    }

    /// Paints a float or atomic inline atomically within the current context.
    fn paintAtomic(p: *Painter, b: *Box) Allocator.Error!void {
        try p.applyClipChain(cbParent(b));
        try p.paintStackingContext(b, false);
    }

    // ------------------------------------------------------------------
    // Clips

    /// The parent on the containing block chain.
    fn cbParent(b: *Box) ?*Box {
        if (b.style.position == .absolute or b.style.position == .fixed) {
            if (b.kind != .text and b.kind != .marker) {
                var a = b.parent;
                while (a) |x| : (a = x.parent) {
                    const st = x.style;
                    const fixed_cb = st.hasTransform() or st.rare.filter.len > 0 or st.contain.paint or st.contain.layout or st.rare.perspective != null;
                    if (b.style.position == .fixed) {
                        if (fixed_cb) return x;
                    } else if ((st.position != .static and x.kind != .text) or fixed_cb) return x;
                }
                return null;
            }
        }
        return b.parent;
    }

    fn clipsContent(b: *const Box) bool {
        if (b.kind == .inline_box or b.kind == .text) return false;
        const s = b.style;
        return s.overflow_x != .visible or s.overflow_y != .visible or s.contain.paint;
    }

    /// A box whose content scrolls (overflow auto, scroll or hidden),
    /// other than the root's (the viewport scrolls) and a body whose
    /// overflow goes to the viewport.
    fn isScrollContainer(b: *const Box) bool {
        if (b.kind == .inline_box or b.kind == .text or b.kind == .replaced or b.kind == .control) return false;
        const parent = b.parent orelse return false;
        const s = b.style;
        const scrolls = struct {
            fn f(o: v.Overflow) bool {
                return o == .auto or o == .scroll or o == .hidden;
            }
        }.f;
        if (!scrolls(s.overflow_x) and !scrolls(s.overflow_y)) return false;
        // (The body's overflow is the viewport's when the root's is visible.)
        if (b.isTag(.body) and parent.parent == null and parent.style.overflow_x == .visible and parent.style.overflow_y == .visible) return false;
        return true;
    }

    /// Makes the pushed clips match the clipping boxes on the containing
    /// block chain from `start` up to (and including) the current context.
    fn applyClipChain(p: *Painter, start: ?*Box) !void {
        var chain: [64]*Box = undefined;
        var n: usize = 0;
        var cur = start;
        while (cur) |x| : (cur = cbParent(x)) {
            if (!isDescendantOrSelf(x, p.sc)) break;
            if (clipsContent(x) and n < chain.len) {
                chain[n] = x;
                n += 1;
            }
            if (x == p.sc) break;
        }
        std.mem.reverse(*Box, chain[0..n]);
        var k: usize = 0;
        while (k < p.clips.items.len and k < n and p.clips.items[k] == chain[k]) k += 1;
        try p.popClipsTo(k);
        for (chain[k..n]) |cb| {
            try p.add(.{ .push_clip = .{ .rrect = overflowClipRect(cb) } });
            if (scrollerNode(cb)) |sn| try p.add(.{ .push_transform = scrollTransform(sn) });
            try p.clips.append(p.grow, cb);
        }
    }

    fn popClipsTo(p: *Painter, n: usize) !void {
        while (p.clips.items.len > n) {
            const cb = p.clips.pop().?;
            if (scrollerNode(cb) != null) try p.add(.pop_transform);
            try p.add(.pop_clip);
        }
    }

    /// The element whose box scrolls its content (a scroll container
    /// other than the root's, which the viewport's scroll covers).
    fn scrollerNode(b: *const Box) ?*const dom.Node {
        if (!isScrollContainer(b)) return null;
        return b.node;
    }

    fn scrollTransform(n: *const dom.Node) Transform {
        const e = &n.data.element;
        return .{ .m = translation(-e.scroll_x, -e.scroll_y), .scroller = n };
    }

    // ------------------------------------------------------------------
    // Spans: what subtrees painted, copied from the list built before
    // when they are the same (as Chromium's paint controller copies the
    // cached display items of an unchanged subsequence).

    /// Where a part began (see SpanPart).
    const Mark = struct { cmd: u32, run: u32, unit: u32, seq: u64, depth: u32, taint: u32, floats: u32, entry: []const *Box = &.{}, ok: bool = true };

    fn mark(p: *const Painter, floats: usize, depth: usize) Mark {
        return .{ .cmd = p.index(), .run = @intCast(p.runs.items.len), .unit = @intCast(p.units.items.len), .seq = p.seq, .depth = @intCast(depth), .taint = p.taint, .floats = @intCast(floats), .ok = depth < 48 };
    }

    /// Whether what a box's subtree paints is recorded: not leaves (one
    /// text or none), nor the root's children (the canvas's background and
    /// the viewport's scrolling follow the root's style).
    fn spanWorthy(b: *const Box) bool {
        const c = b.first_child orelse return false;
        if (c.kind == .text and c.next_sibling == null) return false;
        if (b.kind == .replaced or b.kind == .control) return false;
        const parent = b.parent orelse return false;
        return parent.parent != null;
    }

    /// The span of `b` in the list copied from.
    fn oldSpan(p: *const Painter, b: *Box) ?*const Span {
        const old = p.old orelse return null;
        var idx = b.span_idx;
        if (b.span_list == p.list_id) {
            idx = p.spans.items[idx].prev;
        } else if (b.span_list != old.id) return null;
        if (idx >= old.spans.len) return null;
        const s = &old.spans[idx];
        return if (s.box == b) s else null;
    }

    /// Whether the subtree of `b` is as it was painted in `s`: reused by
    /// the layout with its content layout kept (as when it was painted:
    /// the list was built from the layout before), as large, painted by a
    /// stacking context of the same element (where it stands: see
    /// copyPart()).
    fn sameSubtree(p: *const Painter, b: *Box, s: *const Span) bool {
        if (b.gen == p.gen) return false;
        if (b.width != s.width or b.height != s.height) return false;
        if (s.sc.node != p.sc.node) return false;
        var x: ?*Box = b;
        while (x) |y| : (x = y.parent) {
            if (y.gen == p.gen) return false;
            if (y.clean_gen == p.gen) return true;
        }
        return false;
    }

    /// The new span of `b` (made when it has none in this list yet).
    fn spanOf(p: *Painter, b: *Box) !u32 {
        if (b.span_list == p.list_id) return b.span_idx;
        const prev: u32 = if (p.old) |old| (if (b.span_list == old.id) b.span_idx else Span.no_span) else Span.no_span;
        const idx: u32 = @intCast(p.spans.items.len);
        try p.spans.append(p.grow, .{ .box = b, .prev = prev, .abs_x = b.abs_x, .abs_y = b.abs_y, .width = b.width, .height = b.height, .sc = p.sc });
        b.span_list = p.list_id;
        b.span_idx = idx;
        return idx;
    }

    fn dupeBoxes(p: *Painter, items: []const *Box) ![]const *Box {
        if (items.len == 0) return &.{};
        return p.arena.dupe(*Box, items);
    }

    /// Records what `b`'s subtree painted in `phase` since `m`.
    fn endPart(p: *Painter, b: *Box, phase: usize, m: Mark, floats: []const *Box) !void {
        var part: SpanPart = .{
            .cmd = .{ m.cmd, p.index() },
            .run = .{ m.run, @intCast(p.runs.items.len) },
            .unit = .{ m.unit, @intCast(p.units.items.len) },
            .seq = .{ m.seq, p.seq },
            .depth = m.depth,
            .entry = m.entry,
            .ok = m.ok and p.taint == m.taint,
        };
        if (phase == 2) {
            // (Outlines are copied only when there are none.)
            if (part.cmd[0] != part.cmd[1]) part.ok = false;
        } else if (p.clips.items.len < m.depth) {
            part.ok = false;
        } else part.exit = try p.dupeBoxes(p.clips.items[m.depth..]);
        const idx = try p.spanOf(b);
        const s = &p.spans.items[idx];
        s.parts[phase] = part;
        if (phase == 0) s.floats = try p.dupeBoxes(floats[m.floats..]);
    }

    /// `x` moved by `d` (a whole number of layout units) gives what
    /// painting it at its new place would: both in one binade of at most
    /// 2^17 px (where `d` is a multiple of two units in the last place, so
    /// that rounding a sum to it and moving by `d` commute).
    fn moveExact(x: *f32, d: f32) bool {
        if (d == 0) return true;
        const y = x.* + d;
        const ex: u32 = @as(u32, @bitCast(x.*)) >> 23;
        const ey: u32 = @as(u32, @bitCast(y)) >> 23;
        // (Sign and exponent alike; below 2^17.)
        if (ex != ey or (ex & 0xff) > 127 + 16) return false;
        x.* = y;
        return true;
    }

    fn moveClipAxis(x: *f32, w: f32, d: f32) bool {
        if (x.* == -1e6 and w == 2e6) return true;
        return moveExact(x, d);
    }

    fn moveRect(r: *RectF, dx: f32, dy: f32) bool {
        return moveExact(&r.x, dx) and moveExact(&r.y, dy);
    }

    /// Moves a copied command by (dx, dy); false when it can't be (exactly
    /// as painting it there would).
    fn moveCommand(c: *Command, dx: f32, dy: f32, whole: bool) bool {
        switch (c.*) {
            .rect => |*r| return moveRect(&r.rect, dx, dy),
            .border => |*r| return moveRect(&r.rect, dx, dy),
            .shadow => |*r| return moveRect(&r.shape.rect, dx, dy),
            .text => |*t| return moveExact(&t.x, dx) and moveExact(&t.baseline, dy),
            .line => |*l| return moveExact(&l.x0, dx) and moveExact(&l.x1, dx) and moveExact(&l.y, dy),
            .image => |*r| {
                if (!moveRect(&r.rect, dx, dy)) return false;
                if (r.tiling) |*t| return whole and moveRect(&t.area, dx, dy) and moveRect(&t.tile, dx, dy);
                return true;
            },
            .border_image => |*r| return whole and moveRect(&r.area, dx, dy),
            .gradient => |*g| return whole and moveRect(&g.tiling.area, dx, dy) and moveRect(&g.tiling.tile, dx, dy),
            .video => |*r| return moveRect(&r.rect, dx, dy),
            .marker => |*r| return moveRect(&r.rect, dx, dy),
            .control => |*r| return moveRect(&r.rect, dx, dy),
            .push_clip => |*s| switch (s.*) {
                // (Overflow clips: pixel-snapped; open sides span 2e6 px
                // from -1e6.)
                .rrect => |*r| return whole and moveClipAxis(&r.rect.x, r.rect.w, dx) and moveClipAxis(&r.rect.y, r.rect.h, dy),
                .rrect_outside => |*r| return whole and moveRect(&r.rect, dx, dy),
                .ellipse => |*e| return moveExact(&e.cx, dx) and moveExact(&e.cy, dy),
                .polygon => return false,
            },
            .push_layer => |*l| {
                if (l.masks.len > 0 or l.text_mask.len > 0) return false;
                if (l.backdrop_shape) |*b| return moveRect(&b.rect, dx, dy);
                return true;
            },
            // (Scrolling: no position. Others depend on where the box is.)
            .push_transform => |t| return t.scroller != null and !t.fixed and t.sticky == null,
            .pop_clip, .pop_layer, .pop_transform => return true,
        }
    }

    /// A copied run's clips: `prefix` in place of the first `depth`.
    fn remapClips(p: *Painter, clips: []const *Box, depth: u32, prefix: []const *Box) ![]const *Box {
        if (clips.ptr == p.remap_from.ptr and clips.len == p.remap_from.len) return p.remap_to;
        if (depth == prefix.len and std.mem.eql(*Box, clips[0..depth], prefix)) return clips;
        const out = try p.arena.alloc(*Box, prefix.len + clips.len - depth);
        @memcpy(out[0..prefix.len], prefix);
        @memcpy(out[prefix.len..], clips[depth..]);
        p.remap_from = clips;
        p.remap_to = out;
        return out;
    }

    /// Copies what `b`'s subtree painted in `phase` (`s`, of the list
    /// copied from): its commands, its runs (given back to their boxes,
    /// the clips `prefix` in place of the ones it began with) and units;
    /// the sequence moves on past them. False (nothing done) when its
    /// units aren't that list's.
    fn copyPart(p: *Painter, b: *Box, s: *const Span, phase: usize, prefix: []const *Box) !bool {
        const old = p.old.?;
        const part = s.parts[phase];
        const units = old.units[part.unit[0]..part.unit[1]];
        for (units) |u| if (u.paint_list != old.id) return false;
        // (The part's own runs began with the clips it began with, the
        // first `depth` of them replaced by `prefix`; in the outline phase
        // they are just those. Anything else isn't the part recorded.)
        for (old.runs.items[part.run[0]..part.run[1]]) |r| if (r.sc == s.sc) {
            if (r.clips.len < part.depth or (phase == 2 and r.clips.len != part.depth)) return false;
        };
        const start = p.index();
        const off: i64 = @as(i64, start) - @as(i64, part.cmd[0]);
        const len0 = p.cmds.items.len;
        try p.cmds.appendSlice(p.grow, old.commands[part.cmd[0]..part.cmd[1]]);
        // Moved (as a whole: its content layout was kept): the commands
        // too, when that comes out exactly as painting them there would.
        if (b.abs_x != s.abs_x or b.abs_y != s.abs_y) {
            if (!reuse_moved) {
                p.cmds.shrinkRetainingCapacity(len0);
                return false;
            }
            const dx = unit.toPx(b.abs_x - s.abs_x);
            const dy = unit.toPx(b.abs_y - s.abs_y);
            // (Pixel-snapped rectangles move with whole pixels only.)
            const whole = dx == @round(dx) and dy == @round(dy);
            for (p.cmds.items[len0..]) |*c| if (!moveCommand(c, dx, dy, whole)) {
                p.cmds.shrinkRetainingCapacity(len0);
                reuse_stats.not_moved += 1;
                return false;
            };
            reuse_stats.moved += 1;
        }
        const seq0 = p.seq;
        const run0: u32 = @intCast(p.runs.items.len);
        const unit0: u32 = @intCast(p.units.items.len);
        p.remap_from = &.{};
        const runs = old.runs.items[part.run[0]..part.run[1]];
        try p.runs.ensureUnusedCapacity(p.grow, runs.len);
        for (runs) |r0| {
            var r = r0;
            r.start = @intCast(@as(i64, r.start) + off);
            r.end = @intCast(@as(i64, r.end) + off);
            r.seq = .{ seq0 + (r.seq[0] - part.seq[0]), seq0 + (r.seq[1] - part.seq[0]) };
            if (r.sc == s.sc) {
                r.sc = p.sc;
                r.clips = try p.remapClips(r.clips, part.depth, prefix);
            }
            r.next = if (r.box.run_list == p.list_id) r.box.run_head else 0;
            p.runs.appendAssumeCapacity(r);
            r.box.run_list = p.list_id;
            r.box.run_head = @intCast(p.runs.items.len);
        }
        // Fieldsets' decorations (their indices in order).
        if (phase == 0) for (old.fieldset_runs.items) |ri| {
            if (ri >= part.run[0] and ri < part.run[1]) try p.fieldset_runs.append(p.grow, run0 + (ri - part.run[0]));
        };
        for (units) |u| {
            try p.units.append(p.grow, u);
            u.paint_list = p.list_id;
            u.paint_start = @intCast(@as(i64, u.paint_start) + off);
            u.paint_end = @intCast(@as(i64, u.paint_end) + off);
            u.paint_seq = .{ seq0 + (u.paint_seq[0] - part.seq[0]), seq0 + (u.paint_seq[1] - part.seq[0]) };
        }
        p.seq = seq0 + (part.seq[1] - part.seq[0]);
        if (phase != 2) {
            p.clips.shrinkRetainingCapacity(part.depth);
            try p.clips.appendSlice(p.grow, part.exit);
        }
        const idx = try p.spanOf(b);
        const ns = &p.spans.items[idx];
        ns.parts[phase] = .{
            .cmd = .{ start, p.index() },
            .run = .{ run0, @intCast(p.runs.items.len) },
            .unit = .{ unit0, @intCast(p.units.items.len) },
            .seq = .{ seq0, p.seq },
            // (The clips it began with now: the outline phase's are all
            // those pushed, as many as there are now.)
            .depth = @intCast(prefix.len),
            .entry = part.entry,
            .exit = part.exit,
            .ok = true,
        };
        if (phase == 0) ns.floats = s.floats;
        reuse_stats.copied_cmds += part.cmd[1] - part.cmd[0];
        reuse_stats.spans += 1;
        return true;
    }

    // ------------------------------------------------------------------
    // Phases

    /// Phase 3: backgrounds and borders of in-flow block-level descendants,
    /// collecting floats for phase 4.
    /// content-visibility: hidden: the contents are laid out (for geometry
    /// queries) but not painted.
    fn skipsContents(b: *const Box) bool {
        return b.style.content_visibility == .hidden and b.kind != .text and b.kind != .inline_box;
    }

    fn paintBlocks(p: *Painter, b: *Box, floats: *std.ArrayList(*Box)) Allocator.Error!void {
        if (skipsContents(b)) return;
        var c = b.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            if (ch.hidden_content) continue;
            if (ch.kind == .text or ch.kind == .line_break or ch.kind == .word_break or ch.kind == .marker) continue;
            if (isStackingContext(ch) or isPositioned(ch)) continue;
            if (ch.isFloat()) {
                if (ch.laid_out) try floats.append(p.arena, ch);
                continue;
            }
            if (ch.kind == .inline_box) {
                // Floats and block-in-inline inside inline boxes.
                try p.paintBlocks(ch, floats);
                continue;
            }
            if (isAtomicInline(ch)) continue; // painted with the inline content
            if (!ch.laid_out) continue;
            try p.applyClipChain(cbParent(ch));
            if (p.record and spanWorthy(ch)) {
                if (p.oldSpan(ch)) |s| if (s.parts[0].ok and s.parts[0].depth == p.clips.items.len and p.sameSubtree(ch, s)) {
                    if (try p.copyPart(ch, s, 0, p.clips.items)) {
                        try floats.appendSlice(p.arena, s.floats);
                        continue;
                    }
                };
                const m = p.mark(floats.items.len, p.clips.items.len);
                try p.paintDecorations(ch);
                try p.paintBlocks(ch, floats);
                try p.endPart(ch, 0, m, floats.items);
                continue;
            }
            try p.paintDecorations(ch);
            if (ch.kind == .replaced) {
                try p.applyClipChain(ch);
                try p.paintReplaced(ch);
                continue;
            }
            if (ch.kind == .control) continue;
            try p.paintBlocks(ch, floats);
        }
    }

    /// Phase 5: inline content of the block containers in the subtree.
    fn paintInline(p: *Painter, b: *Box) Allocator.Error!void {
        if (b.kind == .control or b.kind == .replaced) return;
        if (skipsContents(b)) return;
        if (b.ifc) |ifc| {
            try p.paintIfc(b, ifc, b);
            return;
        }
        if (b.marker) |m| if (m.laid_out) {
            try p.applyClipChain(b);
            try p.paintMarker(m, b);
        };
        var c = b.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            if (ch.hidden_content) continue;
            if (ch.kind == .text or ch.kind == .marker) continue;
            if (isStackingContext(ch) or isPositioned(ch) or ch.isFloat()) continue;
            if (isAtomicInline(ch)) continue;
            if (!p.record) {
                try p.paintInline(ch);
                continue;
            }
            try p.paintInlineChild(ch);
        }
    }

    /// paintInline() of a child of the box whose containing block chain
    /// is `ichain` (copied, or recorded, when it can be).
    fn paintInlineChild(p: *Painter, ch: *Box) Allocator.Error!void {
        const chain_ok = p.ichain_ok;
        const worthy = spanWorthy(ch);
        var m: Mark = undefined;
        if (worthy) {
            const chain = p.ichain.items[p.ichain_base..];
            const e = p.clips.items;
            // (The clips pushed begin with the chain: what the part pushes
            // and pops is its own.)
            const starts = chain_ok and e.len >= chain.len and std.mem.eql(*Box, e[0..chain.len], chain);
            if (starts) if (p.oldSpan(ch)) |s| {
                const part = s.parts[1];
                if (part.ok and part.depth == chain.len and std.mem.eql(*Box, e[chain.len..], part.entry) and p.sameSubtree(ch, s)) {
                    if (try p.copyPart(ch, s, 1, chain)) return;
                }
            };
            m = p.mark(0, chain.len);
            if (!starts) m.ok = false else m.entry = try p.dupeBoxes(e[chain.len..]);
        }
        // The chain of its children.
        const pushes = chain_ok and clipsContent(ch);
        if (pushes) {
            if (p.ichain.items.len - p.ichain_base >= 60) p.ichain_ok = false else try p.ichain.append(p.grow, ch);
        }
        try p.paintInline(ch);
        if (pushes) {
            if (p.ichain_ok) p.ichain.items.len -= 1;
            p.ichain_ok = chain_ok;
        }
        if (worthy) try p.endPart(ch, 1, m, &.{});
    }

    /// Paints the fragments of `container`'s inline formatting context that
    /// belong to `root` (the container itself, or a positioned inline box).
    fn paintIfcRaw(p: *Painter, container: *Box, ifc: *inline_mod.InlineLayout, root: *Box) Allocator.Error!void {
        const ox = container.abs_x;
        const oy = container.abs_y;
        // Inline box backgrounds and borders.
        for (ifc.fragments) |f| {
            if (f.kind != .inline_box or f.culled) continue;
            if (!owned(f.box, root)) continue;
            try p.applyClipChain(container);
            try p.paintInlineDecorations(f, ox, oy);
        }
        for (ifc.fragments) |f| {
            switch (f.kind) {
                .text => {
                    if (!owned(f.box, root)) continue;
                    try p.applyClipChain(container);
                    try p.paintText(container, f);
                },
                .marker => {
                    if (root != container) continue;
                    try p.applyClipChain(container);
                    try p.paintMarker(f.box, f.box.parent.?);
                },
                .atomic => {
                    const ab = f.box;
                    if (isStackingContext(ab) or isPositioned(ab) or ab.isFloat()) continue;
                    if (!owned(ab, root)) continue;
                    if (isAtomicInline(ab)) {
                        try p.paintAtomic(ab);
                    } else {
                        // Block-in-inline: its own inline content (its
                        // chain isn't followed).
                        const saved_ok = p.ichain_ok;
                        p.ichain_ok = false;
                        defer p.ichain_ok = saved_ok;
                        try p.paintInline(ab);
                    }
                },
                else => {},
            }
        }
    }

    /// Whether `b` is painted as part of `root` (not inside a nested
    /// positioned or stacking-context inline box).
    fn owned(b: *Box, root: *Box) bool {
        var x: ?*Box = b;
        while (x) |a| : (x = a.parent) {
            if (a == root) return true;
            if (a.kind == .inline_box and (isStackingContext(a) or isPositioned(a))) return false;
        }
        return false;
    }

    fn paintOutlines(p: *Painter, b: *Box) Allocator.Error!void {
        if (b.laid_out or b.kind == .inline_box) try p.paintOutline(b);
        try p.paintChildOutlines(b);
    }

    fn paintChildOutlines(p: *Painter, b: *Box) Allocator.Error!void {
        var c = b.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            if (ch.hidden_content) continue;
            if (ch.kind == .text or ch.kind == .marker or ch.kind == .line_break or ch.kind == .word_break) continue;
            if (isStackingContext(ch) or isPositioned(ch) or ch.isFloat() or isAtomicInline(ch)) continue;
            if (p.record and spanWorthy(ch)) {
                // (Copied when it painted no outline: its runs, with the
                // clips pushed now.)
                if (p.oldSpan(ch)) |s| {
                    const part = s.parts[2];
                    if (part.ok and part.cmd[0] == part.cmd[1] and p.sameSubtree(ch, s)) {
                        if (try p.copyPart(ch, s, 2, p.clips.items)) continue;
                    }
                }
                const m = p.mark(0, p.clips.items.len);
                if (ch.laid_out or ch.kind == .inline_box) try p.paintOutline(ch);
                try p.paintChildOutlines(ch);
                try p.endPart(ch, 2, m, &.{});
                continue;
            }
            if (ch.laid_out or ch.kind == .inline_box) try p.paintOutline(ch);
            if (ch.kind == .control or ch.kind == .replaced) continue;
            try p.paintChildOutlines(ch);
        }
    }

    // ------------------------------------------------------------------
    // Geometry helpers

    fn borderRect(b: *Box) RectF {
        var y = b.abs_y;
        var h = b.height;
        if (b.kind == .table) {
            y += b.ext().table_grid_top;
            h = b.ext().table_grid_height;
        }
        return RectF.fromLU(b.abs_x, y, b.width, h);
    }

    fn borderRRect(b: *Box) RRect {
        const r = borderRect(b);
        return .{ .rect = r, .radii = outerRadii(b.style, r.w, r.h) };
    }

    fn outerRadii(s: *const ComputedStyle, w: f32, h: f32) Radii {
        var r: Radii = .{
            .{ s.border_top_left_radius[0].resolve(w), s.border_top_left_radius[1].resolve(h) },
            .{ s.border_top_right_radius[0].resolve(w), s.border_top_right_radius[1].resolve(h) },
            .{ s.border_bottom_right_radius[0].resolve(w), s.border_bottom_right_radius[1].resolve(h) },
            .{ s.border_bottom_left_radius[0].resolve(w), s.border_bottom_left_radius[1].resolve(h) },
        };
        for (&r) |*c| if (c[0] <= 0 or c[1] <= 0) {
            c.* = .{ 0, 0 };
        };
        // Scale down so adjacent radii don't overlap (CSS Backgrounds 5.5).
        var f: f32 = 1;
        const sums = [_][2]f32{
            .{ r[0][0] + r[1][0], w }, .{ r[3][0] + r[2][0], w },
            .{ r[0][1] + r[3][1], h }, .{ r[1][1] + r[2][1], h },
        };
        for (sums) |sm| if (sm[0] > 0 and sm[0] > sm[1]) {
            f = @min(f, sm[1] / sm[0]);
        };
        if (f < 1) for (&r) |*c| {
            c[0] *= f;
            c[1] *= f;
        };
        return r;
    }

    /// Radii of a box inset by (t, r, b, l) from the outer radii.
    fn insetRadii(r: Radii, t: f32, rt: f32, b: f32, l: f32) Radii {
        const sub = struct {
            fn f(x: f32, d: f32) f32 {
                return @max(0, x - d);
            }
        }.f;
        var out: Radii = .{
            .{ sub(r[0][0], l), sub(r[0][1], t) },
            .{ sub(r[1][0], rt), sub(r[1][1], t) },
            .{ sub(r[2][0], rt), sub(r[2][1], b) },
            .{ sub(r[3][0], l), sub(r[3][1], b) },
        };
        for (&out) |*c| if (c[0] <= 0 or c[1] <= 0) {
            c.* = .{ 0, 0 };
        };
        return out;
    }

    fn insetRRect(o: RRect, t: f32, rt: f32, b: f32, l: f32) RRect {
        return .{ .rect = o.rect.inset(t, rt, b, l), .radii = insetRadii(o.radii, t, rt, b, l) };
    }

    fn paddingRRect(b: *Box) RRect {
        return insetRRect(borderRRect(b), unit.toPx(b.border.top), unit.toPx(b.border.right), unit.toPx(b.border.bottom), unit.toPx(b.border.left));
    }

    fn contentRRect(b: *Box) RRect {
        return insetRRect(
            borderRRect(b),
            unit.toPx(b.border.top + b.padding.top),
            unit.toPx(b.border.right + b.padding.right),
            unit.toPx(b.border.bottom + b.padding.bottom),
            unit.toPx(b.border.left + b.padding.left),
        );
    }

    fn boxRRect(b: *Box, edge: v.BoxEdge) RRect {
        return switch (edge) {
            .padding_box => paddingRRect(b),
            .content_box => contentRRect(b),
            .margin_box => .{ .rect = borderRect(b).inset(-unit.toPx(b.margin.top), -unit.toPx(b.margin.right), -unit.toPx(b.margin.bottom), -unit.toPx(b.margin.left)) },
            else => borderRRect(b),
        };
    }

    /// The overflow clip of a box: its padding box (with inner radii), or
    /// for overflow: clip the overflow-clip-margin box; unbounded along
    /// visible axes.
    fn overflowClipRect(b: *Box) RRect {
        var r = paddingRRect(b);
        const s = b.style;
        if (s.overflow_x == .clip or s.overflow_y == .clip) {
            const m = s.overflow_clip_margin;
            var base = r;
            if (m.box) |bx| base = switch (bx) {
                .content_box => contentRRect(b),
                .border_box => borderRRect(b),
                .padding_box => paddingRRect(b),
            };
            r = base;
            if (m.len > 0) {
                r.rect = base.rect.outset(m.len);
                for (&r.radii) |*c| if (c[0] > 0) {
                    c[0] += m.len;
                    c[1] += m.len;
                };
            }
        }
        // Overflow clips are pixel-snapped (like Blink's PixelSnappedIntRect).
        {
            const x0 = @round(r.rect.x);
            const y0 = @round(r.rect.y);
            r.rect = .{ .x = x0, .y = y0, .w = @round(r.rect.x + r.rect.w) - x0, .h = @round(r.rect.y + r.rect.h) - y0 };
        }
        const big: f32 = 1e6;
        // Paint containment clips to the padding box like overflow: clip.
        if (s.contain.paint) return r;
        if (s.overflow_x == .visible) {
            r.rect.x = -big;
            r.rect.w = 2 * big;
            r.radii = no_radii;
        }
        if (s.overflow_y == .visible) {
            r.rect.y = -big;
            r.rect.h = 2 * big;
            r.radii = no_radii;
        }
        return r;
    }

    fn isDescendantOrSelf(b: *Box, anc: *Box) bool {
        var x: ?*Box = b;
        while (x) |a| : (x = a.parent) if (a == anc) return true;
        return false;
    }

    fn transformMatrix(b: *Box) Matrix {
        if (@import("../layout/geometry.zig").boxTransform(b)) |m| {
            var out: Matrix = undefined;
            for (0..9) |k| out[k] = @floatCast(m[k]);
            return out;
        }
        return identity;
    }

    fn filters(p: *Painter, list: []const v.FilterFnT(v.computed)) ![]const FilterOp {
        if (list.len == 0) return &.{};
        const out = try p.arena.alloc(FilterOp, list.len);
        for (list, 0..) |f, i| {
            out[i] = .{ .op = f.op, .amount = f.amount };
            if (f.shadow) |sh| out[i].shadow = .{ .dx = sh.x, .dy = sh.y, .blur = sh.blur, .color = sh.color.toRgba() };
        }
        return out;
    }

    fn clipPathShape(p: *Painter, b: *Box) !?ClipShape {
        const cp = b.style.rare.clip_path;
        if (cp != .shape) return null;
        const sh = cp.shape;
        const ref = boxRRect(b, sh.box orelse .border_box);
        const r = ref.rect;
        const shape = sh.shape orelse return .{ .rrect = ref };
        switch (shape) {
            .inset => |ins| {
                const t = ins.offsets[0].resolve(r.h);
                const rt = ins.offsets[1].resolve(r.w);
                const bo = ins.offsets[2].resolve(r.h);
                const l = ins.offsets[3].resolve(r.w);
                const rect = r.inset(t, rt, bo, l);
                var radii: Radii = undefined;
                for (ins.radii, 0..) |c, k| radii[k] = .{ c[0].resolve(rect.w), c[1].resolve(rect.h) };
                return .{ .rrect = .{ .rect = rect, .radii = radii } };
            },
            .circle => |c| {
                const center = posPoint(c.at, r);
                const rad = switch (c.r) {
                    .lp => |l| l.resolve(@sqrt((r.w * r.w + r.h * r.h) / 2)),
                    .closest_side => @min(@min(center[0] - r.x, r.right() - center[0]), @min(center[1] - r.y, r.bottom() - center[1])),
                    .farthest_side => @max(@max(center[0] - r.x, r.right() - center[0]), @max(center[1] - r.y, r.bottom() - center[1])),
                };
                return .{ .ellipse = .{ .cx = center[0], .cy = center[1], .rx = rad, .ry = rad } };
            },
            .ellipse => |e| {
                const center = posPoint(e.at, r);
                const rx = switch (e.rx) {
                    .lp => |l| l.resolve(r.w),
                    .closest_side => @min(center[0] - r.x, r.right() - center[0]),
                    .farthest_side => @max(center[0] - r.x, r.right() - center[0]),
                };
                const ry = switch (e.ry) {
                    .lp => |l| l.resolve(r.h),
                    .closest_side => @min(center[1] - r.y, r.bottom() - center[1]),
                    .farthest_side => @max(center[1] - r.y, r.bottom() - center[1]),
                };
                return .{ .ellipse = .{ .cx = center[0], .cy = center[1], .rx = rx, .ry = ry } };
            },
            .polygon => |poly| {
                const pts = try p.arena.alloc([2]f32, poly.points.len);
                for (poly.points, 0..) |pt, k| pts[k] = .{ r.x + pt[0].resolve(r.w), r.y + pt[1].resolve(r.h) };
                return .{ .polygon = .{ .points = pts, .evenodd = poly.fill == .evenodd } };
            },
            .xywh => |x| {
                const rect: RectF = .{ .x = r.x + x.v[0].resolve(r.w), .y = r.y + x.v[1].resolve(r.h), .w = x.v[2].resolve(r.w), .h = x.v[3].resolve(r.h) };
                var radii: Radii = undefined;
                for (x.radii, 0..) |c, k| radii[k] = .{ c[0].resolve(rect.w), c[1].resolve(rect.h) };
                return .{ .rrect = .{ .rect = rect, .radii = radii } };
            },
            .rect => |x| {
                const top = if (x.edges[0] == .lp) x.edges[0].lp.resolve(r.h) else 0;
                const rgt = if (x.edges[1] == .lp) x.edges[1].lp.resolve(r.w) else r.w;
                const bot = if (x.edges[2] == .lp) x.edges[2].lp.resolve(r.h) else r.h;
                const lft = if (x.edges[3] == .lp) x.edges[3].lp.resolve(r.w) else 0;
                const rect: RectF = .{ .x = r.x + lft, .y = r.y + top, .w = @max(0, rgt - lft), .h = @max(0, bot - top) };
                var radii: Radii = undefined;
                for (x.radii, 0..) |c, k| radii[k] = .{ c[0].resolve(rect.w), c[1].resolve(rect.h) };
                return .{ .rrect = .{ .rect = rect, .radii = radii } };
            },
            .path => |path| {
                const pts = try @import("svgpath.zig").flatten(p.arena, path.d, r.x, r.y);
                return .{ .polygon = .{ .points = pts, .evenodd = path.fill == .evenodd } };
            },
        }
    }

    fn posPoint(pos: ?v.PositionT(v.computed), r: RectF) [2]f32 {
        const pp = pos orelse return .{ r.x + r.w / 2, r.y + r.h / 2 };
        return .{ r.x + posOffset(pp.x, r.w, 0), r.y + posOffset(pp.y, r.h, 0) };
    }

    /// Resolves a position component within a range of `size`, for an
    /// object of size `obj` (background-position semantics).
    fn posOffset(c: v.PosComponentT(v.computed), size: f32, obj: f32) f32 {
        const free = size - obj;
        const off = c.offset.resolve(free);
        return switch (c.edge) {
            .right, .bottom => free - off,
            else => off,
        };
    }

    // ------------------------------------------------------------------
    // Box decorations

    fn visible(b: *const Box) bool {
        return b.style.visibility == .visible;
    }

    /// Background, shadows and border of a box (and native control looks).
    fn paintDecorationsRaw(p: *Painter, b: *Box) Allocator.Error!void {
        if (!b.laid_out) return;
        if (!visible(b)) return;
        if (b.kind == .control) return p.paintControl(b);
        if (b.isTag(.button) and b.style.appearance != .none and !control_layout.isStyledControl(b.style, .push_button)) {
            // Native button appearance replaces the CSS background and border, unless the author
            // changed them.
            const disabled = selector.isDisabledFormControl(b.node.?);
            p.current_dark = b.style.dark;
            defer p.current_dark = false;
            try p.add(.{ .control = .{ .kind = .button, .rect = borderRect(b), .disabled = disabled } });
            return;
        }
        if (b.kind == .table_section or b.kind == .table_row or b.kind == .table_column or b.kind == .table_column_group) {
            const rect = RectF.fromLU(b.abs_x, b.abs_y, b.width, b.height);
            try p.paintBackground(b, b.style, .{ .rect = rect }, rect);
            return;
        }
        const s = b.style;
        const bb = borderRRect(b);
        try p.paintShadows(b, bb, false);
        if (p.canvas_source != b) try p.paintBackground(b, s, bb, bb.rect);
        try p.paintShadows(b, bb, true);
        if (b.isTag(.hr) and s.border_top_style == .inset and s.border_bottom_style == .inset) {
            // Chromium paints the default inset rule with fixed shades.
            const dark: Color = .rgb(154, 154, 154);
            const light: Color = .rgb(238, 238, 238);
            try p.add(.{ .border = .{
                .rect = bb.rect,
                .radii = bb.radii,
                .sides = .{
                    .{ .width = unit.toPx(b.border.top), .style = .solid, .color = dark },
                    .{ .width = unit.toPx(b.border.right), .style = .solid, .color = light },
                    .{ .width = unit.toPx(b.border.bottom), .style = .solid, .color = light },
                    .{ .width = unit.toPx(b.border.left), .style = .solid, .color = dark },
                },
            } });
            return;
        }
        try p.paintColumnRules(b);
        var rect = bb.rect;
        if (b.fieldset_border_offset != 0) {
            const off = unit.toPx(b.fieldset_border_offset);
            rect.y += off;
            rect.h -= off;
        }
        try p.paintBorder(b, rect, bb.radii, true, true);
    }

    /// Column rules between the columns of a multi-column container.
    fn paintColumnRules(p: *Painter, b: *Box) !void {
        const mc = b.ext().multicol orelse return;
        const s = b.style;
        if (!s.column_rule_style.isVisible() or s.column_rule_width <= 0) return;
        const rw = s.column_rule_width;
        const col = s.column_rule_color.toRgba();
        const cx = unit.toPx(b.abs_x + b.border.left + b.padding.left);
        const cy = unit.toPx(b.abs_y + b.border.top + b.padding.top);
        const w = unit.toPx(mc.width);
        const gap = unit.toPx(mc.gap);
        for (mc.segments) |seg| {
            var k: u32 = 1;
            while (k < seg.used) : (k += 1) {
                const fk: f32 = @floatFromInt(k);
                const x = cx + fk * w + (fk - 1) * gap + gap / 2 - rw / 2;
                const rect: RectF = .{ .x = x, .y = cy + unit.toPx(seg.top), .w = rw, .h = unit.toPx(seg.height) };
                const none: BorderSide = .{ .width = 0, .style = .none, .color = col };
                try p.add(.{ .border = .{ .rect = rect, .sides = .{ none, none, none, .{ .width = rw, .style = s.column_rule_style, .color = col } } } });
            }
        }
    }

    /// Collapsed table borders: each cell paints its edges centered on the
    /// grid lines (top and left always, right/bottom at the table's end).
    fn paintCollapsed(p: *Painter, b: *Box, rect: RectF) !void {
        const sides = b.collapsed orelse return;
        const t = sides[0].width;
        const r = sides[1].width;
        const bo = sides[2].width;
        const l = sides[3].width;
        const none: BorderSide = .{ .width = 0, .style = .none, .color = Color.transparent };
        const bands = [4]RectF{
            .{ .x = rect.x - l / 2, .y = rect.y - t / 2, .w = rect.w + l / 2 + r / 2, .h = t },
            .{ .x = rect.right() - r / 2, .y = rect.y - t / 2, .w = r, .h = rect.h + t / 2 + bo / 2 },
            .{ .x = rect.x - l / 2, .y = rect.bottom() - bo / 2, .w = rect.w + l / 2 + r / 2, .h = bo },
            .{ .x = rect.x - l / 2, .y = rect.y - t / 2, .w = l, .h = rect.h + t / 2 + bo / 2 },
        };
        for (0..4) |si| {
            if (!b.collapsed_paint[si] or sides[si].width <= 0) continue;
            var ss = [4]BorderSide{ none, none, none, none };
            ss[si] = .{ .width = sides[si].width, .style = sides[si].style, .color = sides[si].currentColor().toRgba() };
            try p.add(.{ .border = .{ .rect = bands[si], .sides = ss } });
        }
    }

    /// border-image (CSS Backgrounds 6). Returns false when the image is
    /// unavailable (the border styles are painted instead).
    fn paintBorderImage(p: *Painter, b: *Box, rect: RectF) !bool {
        const s = b.style;
        const src = s.rare.border_image_source.resolved();
        if (src == .none) return false;
        const bw = [4]f32{ unit.toPx(b.border.top), unit.toPx(b.border.right), unit.toPx(b.border.bottom), unit.toPx(b.border.left) };
        // Outset area.
        var out: [4]f32 = undefined;
        for (s.rare.border_image_outset, 0..) |o, k| out[k] = switch (o) {
            .number => |n| n * bw[k],
            .length => |l| l,
        };
        // Pixel-snapped like the border box.
        const ax = @round(rect.x - out[3]);
        const ay = @round(rect.y - out[0]);
        const area: RectF = .{ .x = ax, .y = ay, .w = @round(rect.x + rect.w + out[1]) - ax, .h = @round(rect.y + rect.h + out[2]) - ay };
        var iw: f32 = area.w;
        var ih: f32 = area.h;
        var gradient: ?*const Gradient = null;
        var url: ?[]const u8 = null;
        switch (src) {
            .url => |u| {
                const sz = p.imageSize(u) orelse return false;
                iw = sz[0];
                ih = sz[1];
                url = u;
            },
            .gradient => |g| gradient = try p.resolveGradient(g, iw, ih),
            .none, .image_set => return false,
        }
        // Slices in source pixels.
        const sl = s.rare.border_image_slice;
        var slices: [4]f32 = undefined;
        for (0..4) |k| {
            const dim = if (k == 0 or k == 2) ih else iw;
            slices[k] = @min(dim, if (sl.pct[k]) sl.v[k] * dim / 100 else sl.v[k]);
        }
        // Border image widths.
        var widths: [4]f32 = undefined;
        for (s.rare.border_image_width, 0..) |wv, k| {
            const dim = if (k == 0 or k == 2) area.h else area.w;
            widths[k] = switch (wv) {
                .number => |n| n * bw[k],
                .lp => |l| l.resolve(dim),
                .auto => slices[k],
            };
        }
        // Scale down so opposite widths fit the area.
        const f = @min(1, @min(if (widths[0] + widths[2] > 0) area.h / (widths[0] + widths[2]) else 1, if (widths[1] + widths[3] > 0) area.w / (widths[1] + widths[3]) else 1));
        if (f < 1) for (&widths) |*w| {
            w.* *= f;
        };
        try p.add(.{ .border_image = .{ .url = url, .gradient = gradient, .img_w = iw, .img_h = ih, .slices = slices, .widths = widths, .area = area, .repeat = s.rare.border_image_repeat, .fill = sl.fill } });
        return true;
    }

    fn paintBorder(p: *Painter, b: *Box, rect: RectF, radii: Radii, has_start: bool, has_end: bool) !void {
        const s = b.style;
        if (b.collapsed != null) return p.paintCollapsed(b, rect);
        if (b.kind != .inline_box and try p.paintBorderImage(b, rect)) return;
        // The table's own border is drawn by its cells when collapsing.
        if (b.kind == .table and s.border_collapse == .collapse) return;
        if (b.border.top == 0 and b.border.right == 0 and b.border.bottom == 0 and b.border.left == 0) return;
        // Edge shades black table and form control borders with the
        // darken/lighten algorithm (other boxes get fixed grays).
        const legacy = b.kind == .table or b.kind == .table_cell or b.kind == .control or b.isTag(.button);
        try p.add(.{ .border = .{
            .rect = rect,
            .radii = radii,
            .sides = .{
                .{ .width = unit.toPx(b.border.top), .style = s.border_top_style, .color = s.border_top_color.toRgba(), .legacy_shading = legacy },
                .{ .width = if (has_end) unit.toPx(b.border.right) else 0, .style = s.border_right_style, .color = s.border_right_color.toRgba(), .legacy_shading = legacy },
                .{ .width = unit.toPx(b.border.bottom), .style = s.border_bottom_style, .color = s.border_bottom_color.toRgba(), .legacy_shading = legacy },
                .{ .width = if (has_start) unit.toPx(b.border.left) else 0, .style = s.border_left_style, .color = s.border_left_color.toRgba(), .legacy_shading = legacy },
            },
        } });
        // A fieldset's legend interrupts its top border: repaint the backdrop there.
        if (b.isTag(.fieldset)) {
            var c = b.first_child;
            while (c) |lg| : (c = lg.next_sibling) {
                if (!lg.isTag(.legend) or !lg.laid_out) continue;
                // (Its color is an ancestor's background.)
                p.taint += 1;
                try p.add(.{ .rect = .{ .rect = .{ .x = unit.toPx(lg.abs_x), .y = rect.y, .w = unit.toPx(lg.width), .h = unit.toPx(b.border.top) }, .color = backgroundBehind(b) } });
                break;
            }
        }
    }

    fn paintShadows(p: *Painter, b: *Box, bb: RRect, inset: bool) !void {
        const shadows = b.style.rare.box_shadow;
        var i = shadows.len;
        while (i > 0) {
            i -= 1;
            const sh = shadows[i];
            if (sh.inset != inset or sh.color.isTransparent()) continue;
            const shape = if (inset) insetRRect(bb, unit.toPx(b.border.top), unit.toPx(b.border.right), unit.toPx(b.border.bottom), unit.toPx(b.border.left)) else bb;
            try p.add(.{ .shadow = .{ .shape = shape, .dx = sh.x, .dy = sh.y, .blur = sh.blur, .spread = sh.spread, .color = sh.color.toRgba(), .inset = inset } });
        }
    }

    /// Paints the background layers of a box (or inline fragment) whose
    /// border box is `bb`; layers are positioned against `pos_rect` (the
    /// border box for boxes).
    fn paintBackground(p: *Painter, b: *Box, s: *const ComputedStyle, bb: RRect, pos_rect: RectF) !void {
        const images = s.background_image;
        var has_image = false;
        for (images) |img| if (img != .none) {
            has_image = true;
        };
        if (s.background_color.isTransparent() and !has_image) return;
        const n = images.len;
        // background-blend-mode: layers blend with the layers below them
        // (and the color) inside an isolated group.
        const blends = s.background_blend_mode;
        var any_blend = false;
        for (images, 0..) |img, k| {
            if (img != .none and blends.len > 0 and blends[k % blends.len] != .normal) any_blend = true;
        }
        if (any_blend) try p.add(.{ .push_layer = .{} });
        defer if (any_blend) p.add(.pop_layer) catch {};
        // Background color: clipped by the bottom layer's clip box.
        if (!s.background_color.isTransparent()) {
            const clip_edge = s.background_clip[(n - 1) % s.background_clip.len];
            if (clip_edge == .text) {
                try p.add(.{ .push_layer = .{ .text_mask = try p.textRuns(b) } });
                try p.add(.{ .rect = .{ .rect = bb.rect, .color = s.background_color.toRgba(), .radii = bb.radii } });
                try p.add(.pop_layer);
            } else {
                const shape = layerRRect(b, bb, clip_edge);
                try p.add(.{ .rect = .{ .rect = shape.rect, .color = s.background_color.toRgba(), .radii = shape.radii } });
            }
        }
        if (!has_image) return;
        var i = n;
        while (i > 0) {
            i -= 1;
            const img = images[i].resolved();
            if (img == .none) continue;
            if (s.background_clip[i % s.background_clip.len] == .text) {
                // Clipped to the glyphs of the box's text.
                const runs = try p.textRuns(b);
                try p.add(.{ .push_layer = .{ .text_mask = runs } });
                const origin = layerRRect(b, .{ .rect = pos_rect, .radii = bb.radii }, s.background_origin[i % s.background_origin.len]).rect;
                try p.paintLayer(s, bb, origin, img, i);
                try p.add(.pop_layer);
                continue;
            }
            const clip = layerRRect(b, bb, s.background_clip[i % s.background_clip.len]);
            const origin = layerRRect(b, .{ .rect = pos_rect, .radii = bb.radii }, s.background_origin[i % s.background_origin.len]).rect;
            const blend: v.BlendMode = if (blends.len > 0) blends[i % blends.len] else .normal;
            if (blend != .normal) try p.add(.{ .push_layer = .{ .blend = blend } });
            try p.paintLayer(s, clip, origin, img, i);
            if (blend != .normal) try p.add(.pop_layer);
        }
    }

    /// The clip / origin box of a layer: border/padding/content box of
    /// `bb` (which may be an inline fragment).
    fn layerRRect(b: *Box, bb: RRect, edge: v.BoxEdge) RRect {
        const bt = unit.toPx(b.border.top);
        const br = unit.toPx(b.border.right);
        const bbm = unit.toPx(b.border.bottom);
        const bl = unit.toPx(b.border.left);
        return switch (edge) {
            .padding_box => insetRRect(bb, bt, br, bbm, bl),
            .content_box => insetRRect(bb, bt + unit.toPx(b.padding.top), br + unit.toPx(b.padding.right), bbm + unit.toPx(b.padding.bottom), bl + unit.toPx(b.padding.left)),
            else => bb,
        };
    }

    /// One background layer: `clip` is the painting area, `origin_in` the
    /// positioning area.
    fn paintLayer(p: *Painter, s: *const ComputedStyle, clip: RRect, origin_in: RectF, img: v.Image, i: usize) !void {
        var origin = origin_in;
        if (s.background_attachment[i % s.background_attachment.len] == .fixed) {
            // (Placed by the viewport.)
            origin = .{ .x = 0, .y = 0, .w = p.vp_w, .h = p.vp_h };
            p.taint += 1;
        }
        const tiling = p.tilingFor(
            img,
            s.background_size[i % s.background_size.len],
            s.background_repeat[i % s.background_repeat.len],
            s.background_position_x[i % s.background_position_x.len],
            s.background_position_y[i % s.background_position_y.len],
            clip,
            origin,
        ) orelse return;
        const needs_clip = !clip.isRect();
        if (needs_clip) try p.add(.{ .push_clip = .{ .rrect = clip } });
        switch (img) {
            .url => |u| try p.add(.{ .image = .{ .rect = tiling.tile, .url = u, .tiling = tiling, .pixelated = s.image_rendering == .pixelated or s.image_rendering == .crisp_edges } }),
            .gradient => |g| {
                const rg = try p.resolveGradient(g, tiling.tile.w, tiling.tile.h);
                try p.add(.{ .gradient = .{ .gradient = rg, .tiling = tiling } });
            },
            .none, .image_set => {},
        }
        if (needs_clip) try p.add(.pop_clip);
    }

    /// The tiling of a background or mask layer (CSS Backgrounds 3: size,
    /// repeat and position within the positioning area `origin`, painted
    /// within `clip`). Null when the layer paints nothing.
    fn tilingFor(p: *Painter, img: v.Image, size: v.BgSizeT(v.computed), rep: [2]v.RepeatStyle, px: v.PosComponentT(v.computed), py: v.PosComponentT(v.computed), clip: RRect, origin: RectF) ?Tiling {
        // Natural size.
        var nat: ?[2]f32 = null;
        if (img == .url) {
            nat = p.imageSize(img.url) orelse return null;
        }
        // Tile size.
        var tw: f32 = origin.w;
        var th: f32 = origin.h;
        var auto_h = false;
        switch (size) {
            .cover, .contain => if (nat) |ns| {
                if (ns[0] > 0 and ns[1] > 0) {
                    const sx = origin.w / ns[0];
                    const sy = origin.h / ns[1];
                    const sc = if (size == .cover) @max(sx, sy) else @min(sx, sy);
                    tw = ns[0] * sc;
                    th = ns[1] * sc;
                }
            },
            .explicit => |e| {
                const ew: ?f32 = if (e[0] == .lp) e[0].lp.resolve(origin.w) else null;
                const eh: ?f32 = if (e[1] == .lp) e[1].lp.resolve(origin.h) else null;
                auto_h = eh == null;
                if (nat) |ns| {
                    if (ew != null and eh != null) {
                        tw = ew.?;
                        th = eh.?;
                    } else if (ew) |w| {
                        tw = w;
                        th = if (ns[0] > 0) w * ns[1] / ns[0] else ns[1];
                    } else if (eh) |h| {
                        th = h;
                        tw = if (ns[1] > 0) h * ns[0] / ns[1] else ns[0];
                    } else {
                        tw = ns[0];
                        th = ns[1];
                    }
                } else {
                    tw = ew orelse origin.w;
                    th = eh orelse origin.h;
                }
            },
        }
        if (tw <= 0 or th <= 0) return null;
        // background-repeat: round rescales the tile to fit a whole number.
        if (rep[0] == .round) {
            const count = @max(1, @round(origin.w / tw));
            const new_w = origin.w / count;
            if (rep[1] != .round and auto_h and nat != null) th = th * new_w / tw;
            tw = new_w;
        }
        if (rep[1] == .round) {
            const count = @max(1, @round(origin.h / th));
            const new_h = origin.h / count;
            if (rep[0] != .round and size == .explicit and size.explicit[0] == .auto and nat != null) tw = tw * new_h / th;
            th = new_h;
        }
        var step_x = tw;
        var step_y = th;
        // Position.
        var x = origin.x + posOffset(px, origin.w, tw);
        var y = origin.y + posOffset(py, origin.h, th);
        var repeat_x = rep[0] != .no_repeat;
        var repeat_y = rep[1] != .no_repeat;
        if (rep[0] == .space) {
            const count = @floor(origin.w / tw);
            if (count >= 2) {
                step_x = tw + (origin.w - count * tw) / (count - 1);
                x = origin.x;
            } else repeat_x = false;
        }
        if (rep[1] == .space) {
            const count = @floor(origin.h / th);
            if (count >= 2) {
                step_y = th + (origin.h - count * th) / (count - 1);
                y = origin.y;
            } else repeat_y = false;
        }
        // Like Blink, the tile phase and the painted area are pixel-snapped.
        const area_x0 = @round(clip.rect.x);
        const area_y0 = @round(clip.rect.y);
        return .{
            .area = .{ .x = area_x0, .y = area_y0, .w = @round(clip.rect.x + clip.rect.w) - area_x0, .h = @round(clip.rect.y + clip.rect.h) - area_y0 },
            .tile = .{ .x = @round(x), .y = @round(y), .w = tw, .h = th },
            .step_x = step_x,
            .step_y = step_y,
            .repeat_x = repeat_x,
            .repeat_y = repeat_y,
        };
    }

    /// The mask layers of a box (mask-image and friends), first = top.
    fn maskLayers(p: *Painter, b: *Box) ![]const MaskLayer {
        const s = b.style;
        var out: std.ArrayList(MaskLayer) = .empty;
        for (s.rare.mask_image, 0..) |img_set, i| {
            const img = img_set.resolved();
            if (img == .none) {
                // An empty layer is transparent black: it still composites.
                try out.append(p.arena, .{ .source = .none, .tiling = undefined, .composite = s.rare.mask_composite[i % s.rare.mask_composite.len] });
                continue;
            }
            const clip_edge = s.rare.mask_clip[i % s.rare.mask_clip.len];
            const origin_edge = s.rare.mask_origin[i % s.rare.mask_origin.len];
            const bb = borderRRect(b);
            const clip: RRect = if (clip_edge == .no_clip) .{ .rect = bb.rect.outset(1e5) } else boxRRect(b, clip_edge);
            const origin = boxRRect(b, origin_edge).rect;
            const pos = s.rare.mask_position[i % s.rare.mask_position.len];
            const tiling = p.tilingFor(img, s.rare.mask_size[i % s.rare.mask_size.len], s.rare.mask_repeat[i % s.rare.mask_repeat.len], pos.x, pos.y, clip, origin) orelse {
                try out.append(p.arena, .{ .source = .none, .tiling = undefined, .composite = s.rare.mask_composite[i % s.rare.mask_composite.len] });
                continue;
            };
            const source: MaskLayer.Source = switch (img) {
                .url => |u| .{ .url = u },
                .gradient => |g| .{ .gradient = try p.resolveGradient(g, tiling.tile.w, tiling.tile.h) },
                .none, .image_set => .none,
            };
            try out.append(p.arena, .{
                .source = source,
                .tiling = tiling,
                .luminance = s.rare.mask_mode[i % s.rare.mask_mode.len] == .luminance,
                .composite = s.rare.mask_composite[i % s.rare.mask_composite.len],
            });
        }
        return out.items;
    }

    fn imageSize(p: *Painter, url: []const u8) ?[2]f32 {
        const ib = p.images orelse return null;
        const sz = ib.naturalSize(ib.ptr, url) orelse return null;
        return .{ sz.width, sz.height };
    }

    /// Resolves a gradient for a tile of `w` x `h`.
    fn resolveGradient(p: *Painter, g: *const v.GradientT(v.computed), w: f32, h: f32) !*const Gradient {
        const out = try p.arena.create(Gradient);
        out.* = .{ .kind = g.kind, .repeating = g.repeating, .stops = &.{} };
        var line_len: f32 = 1;
        switch (g.kind) {
            .linear => {
                var ang = g.angle;
                if (g.to_corner) |cn| {
                    // The line is perpendicular to the diagonal between the
                    // two other corners.
                    const base = std.math.atan2(h, w) * 180 / std.math.pi;
                    const top = cn[1] == .top;
                    const rgt = cn[0] == .right;
                    ang = if (top and rgt) base else if (!top and rgt) 180 - base else if (!top and !rgt) 180 + base else 360 - base;
                }
                const rad = ang * std.math.pi / 180;
                var dx = @sin(rad);
                var dy = -@cos(rad);
                // Exact directions for multiples of 90deg (sin(pi) is not 0
                // in floating point).
                const quarter = @mod(ang, 360) / 90;
                if (quarter == @round(quarter)) {
                    const dirs = [4][2]f32{ .{ 0, -1 }, .{ 1, 0 }, .{ 0, 1 }, .{ -1, 0 } };
                    const d = dirs[@as(usize, @intFromFloat(quarter)) % 4];
                    dx = d[0];
                    dy = d[1];
                }
                line_len = @abs(w * dx) + @abs(h * dy);
                const cx = w / 2;
                const cy = h / 2;
                out.x0 = cx - dx * line_len / 2;
                out.y0 = cy - dy * line_len / 2;
                out.x1 = cx + dx * line_len / 2;
                out.y1 = cy + dy * line_len / 2;
            },
            .radial => {
                const rect: RectF = .{ .x = 0, .y = 0, .w = w, .h = h };
                const c = posPoint(g.position, rect);
                out.cx = c[0];
                out.cy = c[1];
                const dl_ = @abs(c[0]);
                const dr = @abs(w - c[0]);
                const dt = @abs(c[1]);
                const db = @abs(h - c[1]);
                const circle = g.radial_shape == .circle;
                if (g.radial_size) |rs| {
                    out.rx = rs[0].resolve(w);
                    out.ry = if (circle) out.rx else rs[1].resolve(h);
                } else {
                    const cs_x = @min(dl_, dr);
                    const cs_y = @min(dt, db);
                    const fs_x = @max(dl_, dr);
                    const fs_y = @max(dt, db);
                    switch (g.radial_extent) {
                        .closest_side => {
                            out.rx = if (circle) @min(cs_x, cs_y) else cs_x;
                            out.ry = if (circle) out.rx else cs_y;
                        },
                        .farthest_side => {
                            out.rx = if (circle) @max(fs_x, fs_y) else fs_x;
                            out.ry = if (circle) out.rx else fs_y;
                        },
                        .closest_corner, .farthest_corner => {
                            const ex = if (g.radial_extent == .closest_corner) cs_x else fs_x;
                            const ey = if (g.radial_extent == .closest_corner) cs_y else fs_y;
                            if (circle) {
                                out.rx = @sqrt(ex * ex + ey * ey);
                                out.ry = out.rx;
                            } else {
                                // Same aspect ratio as the side form, through the corner.
                                out.rx = ex * std.math.sqrt2;
                                out.ry = ey * std.math.sqrt2;
                            }
                        },
                    }
                }
                line_len = out.rx;
            },
            .conic => {
                const rect: RectF = .{ .x = 0, .y = 0, .w = w, .h = h };
                const c = posPoint(g.position, rect);
                out.cx = c[0];
                out.cy = c[1];
                out.angle = g.conic_from;
                line_len = 360;
            },
        }
        // Stop positions (CSS Images 3.4.3 color stop fixup).
        var stops: std.ArrayList(GradientStop) = .empty;
        var pos: std.ArrayList(?f32) = .empty;
        const resolve = struct {
            fn f(l: v.LP, len: f32, kind: v.GradientKind) f32 {
                if (kind == .conic) {
                    // Angles are stored as px (degrees).
                    return switch (l) {
                        .percent => |pc| pc / 100,
                        .px => |deg| deg / 360,
                        .calc => |nd| @as(f32, @floatCast(numeric.evalComputed(nd.*, 360))) / 360,
                    };
                }
                if (len <= 0) return switch (l) {
                    .percent => |pc| pc / 100,
                    else => 0,
                };
                return l.resolve(len) / len;
            }
        }.f;
        for (g.stops) |st| {
            const c = st.color orelse v.CssColor.transparent;
            try stops.append(p.arena, .{ .offset = 0, .color = c, .hint = st.color == null });
            try pos.append(p.arena, if (st.pos) |l| resolve(l, line_len, g.kind) else null);
            if (st.pos2) |l2| {
                try stops.append(p.arena, .{ .offset = 0, .color = c });
                try pos.append(p.arena, resolve(l2, line_len, g.kind));
            }
        }
        const n = stops.items.len;
        if (n > 0) {
            if (pos.items[0] == null) pos.items[0] = 0;
            if (pos.items[n - 1] == null) pos.items[n - 1] = 1;
            // Each position is at least the largest before it.
            var mx: f32 = pos.items[0].?;
            for (pos.items) |*x| if (x.*) |val| {
                if (val < mx) x.* = mx else mx = val;
            };
            // Evenly distribute runs of missing positions.
            var i: usize = 0;
            while (i < n) {
                if (pos.items[i] != null) {
                    i += 1;
                    continue;
                }
                var j = i;
                while (pos.items[j] == null) j += 1;
                const lo = pos.items[i - 1].?;
                const hi = pos.items[j].?;
                for (i..j) |k| pos.items[k] = lo + (hi - lo) * @as(f32, @floatFromInt(k - i + 1)) / @as(f32, @floatFromInt(j - i + 1));
                i = j;
            }
            for (stops.items, pos.items) |*st, x| st.offset = x.?;
        }
        out.stops = stops.items;
        // Interpolation space: sRGB when all colors are legacy, else Oklab.
        out.space = g.interpolation;
        if (!g.has_interpolation) {
            var all_legacy = true;
            for (stops.items) |st| if (st.color.space != .legacy) {
                all_legacy = false;
            };
            out.space = if (all_legacy) .srgb else .oklab;
        }
        out.hue = g.hue;
        return out;
    }

    fn paintInlineDecorations(p: *Painter, f: inline_mod.Fragment, ox: LU, oy: LU) !void {
        const b = f.box;
        if (!visible(b)) return;
        const r = f.rect.translate(ox, oy);
        const rect = RectF.fromLU(r.x, r.y, r.w, r.h);
        var radii = outerRadii(b.style, rect.w, rect.h);
        if (!f.has_start) {
            radii[0] = .{ 0, 0 };
            radii[3] = .{ 0, 0 };
        }
        if (!f.has_end) {
            radii[1] = .{ 0, 0 };
            radii[2] = .{ 0, 0 };
        }
        const rr: RRect = .{ .rect = rect, .radii = radii };
        try p.paintShadows(b, rr, false);
        try p.paintBackground(b, b.style, rr, rect);
        try p.paintShadows(b, rr, true);
        try p.paintBorder(b, rect, radii, f.has_start, f.has_end);
    }

    fn paintOutlineRaw(p: *Painter, b: *Box) !void {
        const s = b.style;
        if (s.outline_style == .none or s.outline_width <= 0 or !visible(b)) return;
        const w = s.outline_width;
        const off = s.outline_offset;
        const style: v.BorderStyle = switch (s.outline_style) {
            .auto => .solid,
            .none => .none,
            .dotted => .dotted,
            .dashed => .dashed,
            .solid => .solid,
            .double => .double,
            .groove => .groove,
            .ridge => .ridge,
            .inset => .inset,
            .outset => .outset,
        };
        const col = s.outline_color.toRgba();
        const side: BorderSide = .{ .width = w, .style = style, .color = col };
        var rects: std.ArrayList(RRect) = .empty;
        if (b.kind == .inline_box) {
            const container = geometryContainer(b) orelse return;
            const ifc = container.ifc orelse return;
            for (ifc.fragments) |f| if (f.box == b and f.kind == .inline_box) {
                const r = f.rect.translate(container.abs_x, container.abs_y);
                try rects.append(p.arena, .{ .rect = RectF.fromLU(r.x, r.y, r.w, r.h) });
            };
            try p.applyClipChain(container);
        } else {
            try rects.append(p.arena, borderRRect(b));
            try p.applyClipChain(if (b == p.sc) null else cbParent(b));
        }
        if (s.outline_style == .auto) {
            // Chromium's focus ring: a 2px ring of the outline color just
            // inside the border box (plus the offset) with rounded corners,
            // and a 1px white ring around it.
            for (rects.items) |rr| {
                const inner_rect = rr.rect.outset(off);
                const ring: BorderSide = .{ .width = 2, .style = .solid, .color = col };
                try p.add(.{ .border = .{ .rect = inner_rect, .radii = @splat(.{ 3, 3 }), .sides = .{ ring, ring, ring, ring } } });
                const white: BorderSide = .{ .width = 1, .style = .solid, .color = Color.white };
                try p.add(.{ .border = .{ .rect = inner_rect.outset(1), .radii = @splat(.{ 4, 4 }), .sides = .{ white, white, white, white } } });
            }
            return;
        }
        for (rects.items) |rr| {
            const outer = rr.rect.outset(off + w);
            var radii = rr.radii;
            for (&radii) |*c| if (c[0] > 0 and c[1] > 0) {
                c[0] = @max(0, c[0] + off + w);
                c[1] = @max(0, c[1] + off + w);
            };
            try p.add(.{ .border = .{ .rect = outer, .radii = radii, .sides = .{ side, side, side, side } } });
        }
    }

    fn geometryContainer(b: *Box) ?*Box {
        var x = b.parent;
        while (x) |a| : (x = a.parent) if (a.kind != .inline_box) return a;
        return null;
    }

    /// The root background is painted over the whole canvas. Returns the
    /// canvas color.
    fn paintCanvas(p: *Painter, root: *Box) !Color {
        var src = root;
        const has = struct {
            fn f(s: *const ComputedStyle) bool {
                if (!s.background_color.isTransparent()) return true;
                for (s.background_image) |i| if (i != .none) return true;
                return false;
            }
        }.f;
        if (!has(root.style)) {
            // The body's background propagates to the canvas.
            var c = root.first_child;
            while (c) |ch| : (c = ch.next_sibling) {
                if (ch.isTag(.body)) {
                    if (has(ch.style)) src = ch;
                    break;
                }
            }
        }
        if (!has(src.style) or !visible(root)) return Color.white;
        p.canvas_source = src;
        const s = src.style;
        const canvas: RectF = .{ .x = 0, .y = 0, .w = @max(p.doc_w, p.vp_w), .h = @max(p.doc_h, p.vp_h) };
        var bg = Color.white;
        if (!s.background_color.isTransparent()) {
            bg = blendOverWhite(s.background_color.toRgba());
            try p.add(.{ .rect = .{ .rect = canvas, .color = s.background_color.toRgba() } });
        }
        // Image layers are positioned against the root element's box but
        // tile across the whole canvas.
        const root_rect = borderRect(root);
        var i = s.background_image.len;
        while (i > 0) {
            i -= 1;
            const img = s.background_image[i].resolved();
            if (img == .none) continue;
            const origin = layerRRect(root, .{ .rect = root_rect }, s.background_origin[i % s.background_origin.len]).rect;
            try p.paintLayer(s, .{ .rect = canvas }, origin, img, i);
        }
        return bg;
    }

    // ------------------------------------------------------------------
    // Text

    fn paintText(p: *Painter, container: *Box, f: inline_mod.Fragment) !void {
        const b = f.box;
        if (!visible(b) or f.text.len == 0) return;
        const font = f.font orelse return;
        const x = unit.toPx(container.abs_x + f.rect.x);
        const baseline = unit.toPx(container.abs_y + f.baseline);
        const s = f.style orelse b.style;
        // Shadows, last listed painted first.
        var i = s.rare.text_shadow.len;
        while (i > 0) {
            i -= 1;
            const sh = s.rare.text_shadow[i];
            if (sh.color.isTransparent()) continue;
            try p.add(.{ .text = .{ .x = x + sh.x, .baseline = baseline + sh.y, .font = font.id, .size = font.size, .color = sh.color.toRgba(), .text = f.text, .advances = f.advances, .fonts = f.fonts, .blur = sh.blur, .features = font.features } });
        }
        try p.add(.{ .text = .{
            .x = x,
            .baseline = baseline,
            .font = font.id,
            .size = font.size,
            .color = s.color.toRgba(),
            .text = f.text,
            .advances = f.advances,
            .fonts = f.fonts,
            .features = font.features,
        } });
        // Decorations from this text's decorating ancestors.
        var width: f32 = 0;
        for (f.advances, f.text) |a, ch| {
            if (ch != '\n') width += a;
        }
        var anc: ?*Box = b.parent;
        while (anc) |a| : (anc = a.parent) {
            const dl_ = a.style.text_decoration_line;
            if (dl_.any()) {
                const df = try layoutFont(p, a);
                const as = a.style;
                var thickness = @max(1.0, @round(df.raw.underline_thickness));
                switch (as.rare.text_decoration_thickness) {
                    .lp => |l| thickness = @max(1.0, @round(l.resolve(as.font_size))),
                    .from_font, .auto => {},
                }
                const col = as.text_decoration_color.toRgba();
                if (dl_.underline) {
                    var off = @max(1.0, @round(-df.raw.underline_position));
                    switch (as.rare.text_underline_offset) {
                        .lp => |l| off = l.resolve(as.font_size),
                        .auto => {},
                    }
                    try p.add(.{ .line = .{ .x0 = x, .x1 = x + width, .y = baseline + off, .thickness = thickness, .color = col, .style = as.text_decoration_style } });
                }
                if (dl_.line_through) {
                    const asc = unit.toPx(df.ascent);
                    const y = baseline - @floor(asc / 3.0) - @floor(asc / 6.0);
                    try p.add(.{ .line = .{ .x0 = x, .x1 = x + width, .y = y, .thickness = thickness, .color = col, .style = as.text_decoration_style } });
                }
                if (dl_.overline) {
                    try p.add(.{ .line = .{ .x0 = x, .x1 = x + width, .y = baseline - unit.toPx(df.ascent), .thickness = thickness, .color = col, .style = as.text_decoration_style } });
                }
                // The UA's spelling (red wavy) and grammar (blue double)
                // markers, just below the baseline.
                if (dl_.spelling_error) {
                    try p.add(.{ .line = .{ .x0 = x, .x1 = x + width, .y = baseline + 1.5, .thickness = 1, .color = .{ .r = 255, .g = 0, .b = 0, .a = 255 }, .style = .wavy, .ua_marker = true } });
                }
                if (dl_.grammar_error) {
                    try p.add(.{ .line = .{ .x0 = x, .x1 = x + width, .y = baseline + 1, .thickness = 1, .color = .{ .r = 51, .g = 85, .b = 255, .a = 255 }, .style = .double, .ua_marker = true } });
                }
            }
            // Decorations propagate only through inline boxes to their block.
            if (a.kind != .inline_box) break;
        }
    }

    fn paintMarkerRaw(p: *Painter, m: *Box, li: *Box) !void {
        if (!m.laid_out or !visible(m)) return;
        if (m.ext().marker_image) |img_set| {
            const img = img_set.resolved();
            const r = RectF.fromLU(m.abs_x, m.abs_y, m.width, m.height);
            switch (img) {
                .url => |u| try p.add(.{ .image = .{ .rect = r, .url = u } }),
                .gradient => |g| {
                    const rg = try p.resolveGradient(g, r.w, r.h);
                    try p.add(.{ .gradient = .{ .gradient = rg, .tiling = .{ .area = r, .tile = r, .step_x = r.w, .step_y = r.h, .repeat_x = false, .repeat_y = false } } });
                },
                .none, .image_set => {},
            }
            return;
        }
        const t = li.style.rare.list_style_type;
        const ascent = if (m.first_baseline) |fb| fb else m.height;
        if (t.isSymbol() and m.generated_text == null) {
            const kind: MarkerKind = switch (t.kw().?) {
                .disc => .disc,
                .circle => .circle,
                .square => .square,
                .disclosure_open => .disclosure_open,
                else => .disclosure_closed,
            };
            const asc_px: f32 = @floor(unit.toPx(ascent));
            var r: RectF = undefined;
            if (kind == .disclosure_open or kind == .disclosure_closed) {
                const size = unit.toPx(layout.disclosureSize(m.style));
                r = .{ .x = unit.toPx(m.abs_x), .y = unit.toPx(m.abs_y) + asc_px - size, .w = size, .h = size };
            } else {
                const a: i32 = @intFromFloat(asc_px);
                const bullet: f32 = @floatFromInt(@divTrunc(@divTrunc(a * 2, 3) + 1, 2));
                const top: f32 = @floatFromInt(@divTrunc(3 * (a - @divTrunc(a * 2, 3)), 2));
                r = .{ .x = unit.toPx(m.abs_x) + 1, .y = unit.toPx(m.abs_y) + top, .w = bullet, .h = bullet };
            }
            try p.add(.{ .marker = .{ .rect = r, .kind = kind, .color = m.style.color.toRgba() } });
            return;
        }
        // Text marker ("1. ").
        const label = m.generated_text orelse return;
        var cps: std.ArrayList(u21) = .empty;
        var it = std.unicode.Utf8View.initUnchecked(label).iterator();
        while (it.nextCodepoint()) |cp| try cps.append(p.arena, cp);
        const adv = try p.arena.alloc(f32, cps.items.len);
        const f = try layoutFont(p, m);
        p.text.shape(f.id, f.size, cps.items, adv, null);
        try p.add(.{ .text = .{
            .x = unit.toPx(m.abs_x),
            .baseline = unit.toPx(m.abs_y + ascent),
            .font = f.id,
            .size = f.size,
            .color = m.style.color.toRgba(),
            .text = cps.items,
            .advances = adv,
        } });
    }

    // ------------------------------------------------------------------
    // Replaced elements and controls

    fn paintReplacedRaw(p: *Painter, b: *Box) !void {
        if (!visible(b) or !b.laid_out) return;
        if (b.ext().image_url) |u| {
            const content = contentRRect(b);
            try p.add(.{ .image = .{ .rect = content.rect, .url = u } });
            return;
        }
        const n = b.node orelse return;
        const e = &n.data.element;
        const content = contentRRect(b);
        switch (e.tag) {
            .img, .input, .object => {
                const src = (if (e.tag == .object) e.getAttribute("data") else e.getAttribute("src")) orelse return;
                const nat = p.imageSize(src) orelse return;
                const dest = objectFitRect(b.style, content.rect, nat);
                const clip = !content.isRect() or dest.x < content.rect.x - 0.01 or dest.y < content.rect.y - 0.01 or dest.right() > content.rect.right() + 0.01 or dest.bottom() > content.rect.bottom() + 0.01;
                if (clip) try p.add(.{ .push_clip = .{ .rrect = content } });
                try p.add(.{ .image = .{ .rect = dest, .url = src, .pixelated = b.style.image_rendering == .pixelated or b.style.image_rendering == .crisp_edges } });
                if (clip) try p.add(.pop_clip);
            },
            .video => try p.add(.{ .video = .{ .rect = content.rect } }),
            else => {},
        }
    }

    fn objectFitRect(s: *const ComputedStyle, box: RectF, nat: [2]f32) RectF {
        if (nat[0] <= 0 or nat[1] <= 0) return box;
        var w = box.w;
        var h = box.h;
        switch (s.object_fit) {
            .fill => {},
            .contain, .cover => {
                const sx = box.w / nat[0];
                const sy = box.h / nat[1];
                const sc = if (s.object_fit == .contain) @min(sx, sy) else @max(sx, sy);
                w = nat[0] * sc;
                h = nat[1] * sc;
            },
            .none => {
                w = nat[0];
                h = nat[1];
            },
            .scale_down => {
                const sc = @min(1, @min(box.w / nat[0], box.h / nat[1]));
                w = nat[0] * sc;
                h = nat[1] * sc;
            },
        }
        const x = box.x + posOffset(s.rare.object_position.x, box.w, w);
        const y = box.y + posOffset(s.rare.object_position.y, box.h, h);
        return .{ .x = x, .y = y, .w = w, .h = h };
    }

    fn paintControl(p: *Painter, b: *Box) Allocator.Error!void {
        if (!visible(b) or !b.laid_out) return;
        p.current_dark = b.style.dark;
        defer p.current_dark = false;
        const n = b.node.?;
        const e = &n.data.element;
        const disabled = selector.isDisabledFormControl(n);
        const rect = borderRect(b);
        const s = b.style;
        const native = s.appearance != .none and !control_layout.isStyledControl(s, b.control);
        const bb = borderRRect(b);
        if (!native) {
            // appearance: none: the CSS box (background, border) is drawn.
            try p.paintShadows(b, bb, false);
            try p.paintBackground(b, s, bb, rect);
            try p.paintShadows(b, bb, true);
            try p.paintBorder(b, rect, bb.radii, true, true);
        }
        const accent: ?Color = if (s.rare.accent_color) |c| c.toRgba() else null;
        // Like Chromium, an accent color with too little contrast against
        // the light control background switches the control to dark.
        if (accent) |ac| if (!p.current_dark and contrastWithWhite(ac) < 3) {
            p.current_dark = true;
        };
        switch (b.control) {
            .text_field, .password_field, .file, .color, .range, .date_time => {
                if (b.control == .file) try p.paintFileButton(b, disabled);
                if (native) {
                    if (b.control == .file or b.control == .date_time) {
                        try p.paintBackground(b, s, bb, rect);
                        try p.paintBorder(b, rect, bb.radii, true, true);
                    } else {
                        const kind: ControlKind = switch (b.control) {
                            .range => .range,
                            .color => .color_well,
                            else => .text_field,
                        };
                        var value: ?f32 = null;
                        if (kind == .range) {
                            const min = attrFloat(e, "min") orelse 0;
                            const max = @max(min, attrFloat(e, "max") orelse 100);
                            const val = std.math.clamp(valueFloat(e) orelse (min + (max - min) / 2), min, max);
                            value = if (max > min) (val - min) / (max - min) else 0;
                        }
                        try p.add(.{ .control = .{ .kind = kind, .rect = rect, .disabled = disabled, .accent = accent, .value = value } });
                    }
                }
                if (b.control == .range or b.control == .color) return;
                const value = e.currentValue();
                const editing = if (e.form) |f| f.focused else false;
                if ((value != null and value.?.len > 0) or editing) {
                    if (b.control == .text_field or b.control == .password_field) {
                        const ft = try fieldtext.compute(p.arena, b, p.text, value orelse "", b.control == .password_field);
                        // (Empty and focused: the placeholder shows under
                        // the caret.)
                        if (ft.cps.len == 0) if (e.getAttribute("placeholder")) |ph| {
                            try p.controlText(b, ph, if (disabled) s.color.toRgba() else Color.rgb(117, 117, 117), b.border.left + b.padding.left, .left);
                        };
                        try p.paintFieldText(b, e, ft);
                        return;
                    }
                }
                var label: []const u8 = "";
                var col = s.color.toRgba();
                // (An empty value, set or typed and erased, shows the
                // placeholder too.)
                if (value != null and value.?.len > 0) {
                    label = value.?;
                } else if (e.getAttribute("placeholder")) |ph| {
                    label = ph;
                    col = if (disabled) s.color.toRgba() else Color.rgb(117, 117, 117);
                }
                try p.controlText(b, label, col, b.border.left + b.padding.left, .left);
            },
            .checkbox, .radio => {
                if (native) try p.add(.{ .control = .{ .kind = if (b.control == .checkbox) .checkbox else .radio, .rect = rect, .checked = e.isChecked(), .disabled = disabled, .accent = accent } });
            },
            .permission => {
                if (native) {
                    try p.paintBackground(b, s, bb, rect);
                    try p.paintBorder(b, rect, bb.radii, true, true);
                }
                const icon = unit.fromPx(1.3 * s.font_size);
                try p.controlText(b, b.generated_text orelse "", s.color.toRgba(), b.border.left + b.padding.left + icon + unit.fromInt(5), .left);
            },
            .push_button => {
                if (native) try p.add(.{ .control = .{ .kind = .button, .rect = rect, .disabled = disabled } });
                try p.controlText(b, b.generated_text orelse "", s.color.toRgba(), 0, .center);
            },
            .select_menu => {
                const auto = s.appearance != .none;
                if (native) {
                    try p.add(.{ .control = .{ .kind = .select_menu, .rect = rect, .disabled = disabled } });
                } else if (auto) {
                    // A styled select keeps its arrow (Blink's menulist-button).
                    try p.add(.{ .control = .{ .kind = .select_arrow, .rect = rect, .disabled = disabled } });
                }
                if (control_mod.selectedOption(n)) |opt| {
                    const label = try control_mod.optionLabel(p.arena, opt);
                    const pad: LU = if (auto) unit.fromInt(control_mod.menulist_padding_start) else 0;
                    try p.controlText(b, label, s.color.toRgba(), b.border.left + b.padding.left + pad, .left);
                }
            },
            .select_list_box => {
                if (native) try p.add(.{ .control = .{ .kind = .list_box, .rect = rect, .disabled = disabled } });
                // The options (selection backgrounds and labels), clipped to
                // the padding box.
                try p.add(.{ .push_clip = .{ .rrect = paddingRRect(b) } });
                var floats: std.ArrayList(*Box) = .empty;
                var c = b.first_child;
                while (c) |ch| : (c = ch.next_sibling) {
                    try p.paintDecorations(ch);
                    try p.paintBlocks(ch, &floats);
                    try p.paintInline(ch);
                }
                try p.add(.pop_clip);
            },
            .textarea => {
                if (native) try p.add(.{ .control = .{ .kind = .textarea, .rect = rect, .disabled = disabled, .resizer = s.resize != .none } });
                try p.textareaText(b);
            },
            .meter => {
                const min = attrFloat(e, "min") orelse 0;
                const max = @max(attrFloat(e, "max") orelse 1, min);
                const val = std.math.clamp(attrFloat(e, "value") orelse 0, min, max);
                const low = std.math.clamp(attrFloat(e, "low") orelse min, min, max);
                const high = std.math.clamp(attrFloat(e, "high") orelse max, low, max);
                const optimum = std.math.clamp(attrFloat(e, "optimum") orelse (min + max) / 2, min, max);
                var level: u8 = 0;
                if (optimum < low) {
                    level = if (val <= low) 0 else if (val <= high) 1 else 2;
                } else if (optimum > high) {
                    level = if (val >= high) 0 else if (val >= low) 1 else 2;
                } else {
                    level = if (val >= low and val <= high) 0 else 1;
                }
                const frac: f32 = if (max > min) (val - min) / (max - min) else 0;
                if (native) try p.add(.{ .control = .{ .kind = .meter, .rect = rect, .value = frac, .meter_level = level } });
            },
            .progress => {
                var value: ?f32 = null;
                if (attrFloat(e, "value")) |val| {
                    const max = attrFloat(e, "max") orelse 1;
                    value = if (max > 0) std.math.clamp(val / max, 0, 1) else 0;
                }
                if (native) try p.add(.{ .control = .{ .kind = .progress, .rect = rect, .value = value, .accent = accent } });
            },
        }
    }

    /// The "Choose File" button of a file input: native, or the CSS box of a
    /// styled ::file-selector-button.
    fn paintFileButton(p: *Painter, b: *Box, disabled: bool) !void {
        const fb = control_mod.fileButton(b);
        if (!fb.shown) return;
        const content_h = b.height - b.border.vertical() - b.padding.vertical();
        var btn: Box = .{ .kind = .control, .style = b.ext().button_style orelse b.style, .control = .push_button, .laid_out = true };
        btn.abs_x = b.abs_x + b.border.left + b.padding.left;
        btn.abs_y = b.abs_y + b.border.top + b.padding.top;
        btn.width = b.ext().file_button_w;
        btn.height = content_h;
        const bs = btn.style;
        btn.border = .{ .top = unit.fromPx(bs.border_top_width), .right = unit.fromPx(bs.border_right_width), .bottom = unit.fromPx(bs.border_bottom_width), .left = unit.fromPx(bs.border_left_width) };
        const rect = borderRect(&btn);
        if (b.ext().button_style == null or !control_mod.isStyledControl(bs, .push_button)) {
            try p.add(.{ .control = .{ .kind = .button, .rect = rect, .disabled = disabled } });
            return;
        }
        const bb = borderRRect(&btn);
        try p.paintBackground(&btn, bs, bb, rect);
        try p.paintBorder(&btn, rect, bb.radii, true, true);
    }

    /// The text of a box and its descendants as text commands (for
    /// background-clip: text).
    fn textRuns(p: *Painter, b: *Box) ![]const Command {
        var out: std.ArrayList(Command) = .empty;
        try p.collectTextRuns(b, &out);
        return out.items;
    }

    fn collectTextRuns(p: *Painter, b: *Box, out: *std.ArrayList(Command)) !void {
        if (b.ifc) |ifc| for (ifc.fragments) |f| {
            if (f.kind != .text or f.text.len == 0) continue;
            const font = f.font orelse continue;
            try out.append(p.arena, .{ .text = .{
                .x = unit.toPx(b.abs_x + f.rect.x),
                .baseline = unit.toPx(b.abs_y + f.baseline),
                .font = font.id,
                .size = font.size,
                .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
                .text = f.text,
                .advances = f.advances,
                .fonts = f.fonts,
                .features = font.features,
            } });
        };
        var c = b.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            if (ch.kind == .text or ch.kind == .inline_box) continue;
            try p.collectTextRuns(ch, out);
        }
    }

    /// WCAG contrast ratio of a color against white.
    fn contrastWithWhite(col: Color) f32 {
        const lin = struct {
            fn f(c8: u8) f32 {
                const x = @as(f32, @floatFromInt(c8)) / 255;
                return if (x <= 0.04045) x / 12.92 else std.math.pow(f32, (x + 0.055) / 1.055, 2.4);
            }
        }.f;
        const l = 0.2126 * lin(col.r) + 0.7152 * lin(col.g) + 0.0722 * lin(col.b);
        return 1.05 / (l + 0.05);
    }

    const Align = enum { left, center };

    /// Single line of text inside a control, vertically centered.
    fn controlText(p: *Painter, b: *Box, label: []const u8, col: Color, x_off: LU, alignment: Align) !void {
        if (label.len == 0) return;
        const f = try layoutFont(p, b);
        var cps: std.ArrayList(u21) = .empty;
        var it = std.unicode.Utf8View.initUnchecked(label).iterator();
        while (it.nextCodepoint()) |cp| try cps.append(p.arena, cp);
        const adv = try p.arena.alloc(f32, cps.items.len);
        p.text.shape(f.id, f.size, cps.items, adv, null);
        var w: f32 = 0;
        for (adv) |a| w += a;
        var x = unit.toPx(b.abs_x + x_off);
        if (alignment == .center) x = unit.toPx(b.abs_x) + (unit.toPx(b.width) - w) / 2;
        const baseline = unit.toPx(b.abs_y + control_mod.baseline(b));
        try p.add(.{ .text = .{ .x = x, .baseline = baseline, .font = f.id, .size = f.size, .color = col, .text = cps.items, .advances = adv } });
    }

    fn textareaText(p: *Painter, b: *Box) !void {
        const n = b.node.?;
        const e = n.asElement().?;
        const raw = if (e.form) |f| (if (f.value) |val| val.items else try n.textContent(p.arena)) else try n.textContent(p.arena);
        const editing = if (e.form) |f| f.focused else false;
        // Empty: the placeholder (wrapped as text would be; under the caret
        // when focused).
        if (raw.len == 0) if (e.getAttribute("placeholder")) |ph| if (ph.len > 0) {
            const disabled = e.hasAttribute("disabled");
            const col = if (disabled) b.style.color.toRgba() else Color.rgb(117, 117, 117);
            const pt = try fieldtext.compute(p.arena, b, p.text, ph, false);
            const lines_h = @as(f32, @floatFromInt(pt.lines.len)) * pt.line_h;
            const clip = lines_h > pt.height + 0.01;
            if (clip) try p.add(.{ .push_clip = .{ .rrect = .{ .rect = .{ .x = pt.left, .y = pt.top, .w = pt.width, .h = pt.height } } } });
            for (pt.lines, 0..) |l, li| {
                if (l.end == l.start) continue;
                try p.add(.{ .text = .{ .x = pt.left, .baseline = pt.lineBaseline(li), .font = pt.font, .size = pt.size, .color = col, .text = pt.cps[l.start..l.end], .advances = pt.adv[l.start..l.end] } });
            }
            if (clip) try p.add(.pop_clip);
        };
        if (raw.len == 0 and !editing) return;
        const ft = try fieldtext.compute(p.arena, b, p.text, raw, false);
        try p.paintFieldText(b, e, ft);
    }

    /// A text field's text: clipped to the content box (when it overflows
    /// or is being edited) and scrolled, with the selection (Highlight,
    /// HighlightText) and the caret when it is focused.
    fn paintFieldText(p: *Painter, b: *Box, e: *const dom.Element, ft: fieldtext.FieldText) !void {
        const s = b.style;
        const f = e.form;
        const focused = if (f) |x| x.focused else false;
        const sx: f32 = if (f) |x| x.scroll_x else 0;
        const sy: f32 = if (f) |x| x.scroll_y else 0;
        const lines_h = @as(f32, @floatFromInt(ft.lines.len)) * ft.line_h;
        const overflow = ft.contentWidth() > ft.width + 0.01 or (ft.multiline and lines_h > ft.height + 0.01);
        const clip = focused or overflow or sx != 0 or sy != 0;
        const content: RectF = .{ .x = ft.left, .y = ft.top, .w = ft.width, .h = ft.height };
        if (clip) try p.add(.{ .push_clip = .{ .rrect = .{ .rect = content } } });
        var sel0: u32 = 0;
        var sel1: u32 = 0;
        if (focused) if (f) |x| {
            sel0 = ft.cpOfByte(@min(x.selection_start, x.selection_end));
            sel1 = ft.cpOfByte(@max(x.selection_start, x.selection_end));
        };
        const sel_bg = Color.rgb(0, 120, 215);
        const sel_fg = Color.white;
        const half_leading = (ft.line_h - (ft.ascent + ft.descent)) / 2;
        for (ft.lines, 0..) |l, li| {
            const base = ft.lineBaseline(li) - sy;
            const x0 = ft.left - sx;
            // The selected part of the line (a line break selected shows as
            // a little space).
            var sel_rect: ?RectF = null;
            if (sel1 > sel0 and sel0 <= l.end and sel1 >= l.start) {
                const a = @max(sel0, l.start);
                const z = @min(sel1, l.end);
                var xa = ft.xOf(a);
                var xz = ft.xOf(z);
                if (sel1 > l.end and li + 1 < ft.lines.len) xz += ft.size / 4;
                if (xz > xa) {
                    if (xz - xa < 0.5) xa -= 0.5;
                    sel_rect = .{ .x = x0 + xa, .y = base - ft.ascent - half_leading, .w = xz - xa, .h = ft.line_h };
                    try p.add(.{ .rect = .{ .rect = sel_rect.?, .color = sel_bg } });
                }
            }
            if (l.end == l.start) continue;
            const t: Command = .{ .text = .{ .x = x0, .baseline = base, .font = ft.font, .size = ft.size, .color = s.color.toRgba(), .text = ft.cps[l.start..l.end], .advances = ft.adv[l.start..l.end] } };
            try p.add(t);
            if (sel_rect) |sr| {
                var st = t;
                st.text.color = sel_fg;
                try p.add(.{ .push_clip = .{ .rrect = .{ .rect = sr } } });
                try p.add(st);
                try p.add(.pop_clip);
            }
        }
        const readonly = e.hasAttribute("readonly") or e.hasAttribute("disabled");
        if (focused and f.?.caret_on and sel0 == sel1 and !readonly) {
            const li = ft.lineOf(sel0);
            const cx = @floor(ft.left - sx + ft.xOf(sel0));
            const base = ft.lineBaseline(li) - sy;
            const col = if (s.rare.caret_color) |cc| cc.toRgba() else s.color.toRgba();
            try p.add(.{ .rect = .{ .rect = .{ .x = cx, .y = base - ft.ascent, .w = 1, .h = ft.ascent + ft.descent }, .color = col } });
        }
        if (clip) try p.add(.pop_clip);
        // The touch handles (outside the field's clip: they hang below).
        if (focused and f.?.handle) {
            const col = if (s.rare.caret_color) |cc| cc.toRgba() else if (s.rare.accent_color) |ac| ac.toRgba() else Color.rgb(0, 120, 215);
            const size = fieldtext.handle_size;
            const r = size / 2;
            const a = @min(f.?.selection_start, f.?.selection_end);
            const z = @max(f.?.selection_start, f.?.selection_end);
            if (sel0 == sel1) {
                if (!readonly) if (ft.handleAt(f.?.selection_end, sx, sy, .caret)) |h| {
                    const k = std.math.sqrt1_2;
                    try p.add(.{ .push_transform = .{ .m = .{ k, -k, h.tip[0], k, k, h.tip[1], 0, 0, 1 } } });
                    try p.add(.{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = size, .h = size }, .color = col, .radii = .{ .{ 0, 0 }, .{ r, r }, .{ r, r }, .{ r, r } } } });
                    try p.add(.pop_transform);
                };
            } else {
                if (ft.handleAt(a, sx, sy, .start)) |h| try p.add(.{ .rect = .{ .rect = .{ .x = h.tip[0] - size, .y = h.tip[1], .w = size, .h = size }, .color = col, .radii = .{ .{ r, r }, .{ 0, 0 }, .{ r, r }, .{ r, r } } } });
                if (ft.handleAt(z, sx, sy, .end)) |h| try p.add(.{ .rect = .{ .rect = .{ .x = h.tip[0], .y = h.tip[1], .w = size, .h = size }, .color = col, .radii = .{ .{ 0, 0 }, .{ r, r }, .{ r, r }, .{ r, r } } } });
            }
        }
    }
};

fn blendOverWhite(c: Color) Color {
    const a: f32 = @as(f32, @floatFromInt(c.a)) / 255;
    const f = struct {
        fn f(x: u8, al: f32) u8 {
            return @intFromFloat(@round(@as(f32, @floatFromInt(x)) * al + 255 * (1 - al)));
        }
    }.f;
    return Color.rgb(f(c.r, a), f(c.g, a), f(c.b, a));
}

/// An input's current value as a number (a range slider's position).
fn valueFloat(e: *const dom.Element) ?f32 {
    const s = e.currentValue() orelse return null;
    return finiteFloat(s);
}

fn attrFloat(e: *const dom.Element, name: []const u8) ?f32 {
    const s = e.getAttribute(name) orelse return null;
    return finiteFloat(s);
}

/// A number attribute's value (parseFloat takes "nan" and "inf", which
/// aren't valid floating-point numbers in HTML).
fn finiteFloat(s: []const u8) ?f32 {
    const x = std.fmt.parseFloat(f32, std.mem.trim(u8, s, " \t\n\r")) catch return null;
    return if (std.math.isFinite(x)) x else null;
}

/// Font info for a box's style (re-resolved through the text backend).
fn layoutFont(p: *Painter, b: *Box) !*const layout.FontInfo {
    const s = b.ext().label_style orelse b.style;
    const id = p.text.resolveFont(.{ .families = s.font_family, .weight = s.fontWeight(), .italic = s.isItalic(), .synthesize_bold = s.font_synthesis_weight != .none });
    const size = layout.platformFontSize(layout.usedFontSize(p.text, id, s));
    const m = p.text.metrics(id, size);
    const f = try p.arena.create(layout.FontInfo);
    const asc = @round(m.ascent);
    const desc = @round(m.descent);
    const gap = @round(m.line_gap);
    f.* = .{
        .id = id,
        .size = size,
        .ascent = unit.fromPx(asc),
        .descent = unit.fromPx(desc),
        .line_gap = unit.fromPx(gap),
        .line_spacing = unit.fromPx(asc + desc + gap),
        .x_height = m.x_height,
        .space_width = m.space_width,
        .zero_width = m.zero_width,
        .avg_char_width = m.avg_char_width,
        .max_char_width = m.max_char_width,
        .raw = m,
    };
    return f;
}

fn backgroundBehind(b: *Box) Color {
    var a: ?*Box = b.parent;
    while (a) |x| : (a = x.parent) {
        if (x.style.background_color.isOpaque()) return x.style.background_color.toRgba();
    }
    return Color.white;
}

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

/// Color of the darkened or lightened edge of an inset/outset/groove/ridge
/// border (Blink's CalculateInsetOutsetColor).
pub fn insetOutsetColor(is_darken: bool, col: Color) Color {
    return insetOutsetColorEx(is_darken, col, false);
}

pub fn insetOutsetColorEx(is_darken: bool, col: Color, legacy: bool) Color {
    // Black is special-cased to fixed gray shades (like Firefox).
    if (!legacy and col.r == 0 and col.g == 0 and col.b == 0) return if (is_darken) Color.rgba(154, 154, 154, col.a) else Color.rgba(238, 238, 238, col.a);
    const lum = relativeLuminance(col);
    if (lum <= 0.014443844) return if (is_darken) lighten(col) else lighten(lighten(col));
    if (is_darken) return darken(col);
    return if (lum > 0.83077) col else lighten(col);
}

/// The color a border side is painted with. `inner` selects the inner half of
/// groove/ridge borders.
pub fn borderSideColor(style: v.BorderStyle, side: usize, inner: bool, col: Color) Color {
    return borderSideColorEx(style, side, inner, col, false);
}

pub fn borderSideColorEx(style: v.BorderStyle, side: usize, inner: bool, col: Color, legacy: bool) Color {
    const top_left = side == 0 or side == 3;
    return switch (style) {
        .inset => insetOutsetColorEx(top_left, col, legacy),
        .outset => insetOutsetColorEx(!top_left, col, legacy),
        .groove => insetOutsetColorEx(top_left != inner, col, legacy),
        .ridge => insetOutsetColorEx(top_left == inner, col, legacy),
        else => col,
    };
}
