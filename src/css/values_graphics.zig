//! Values of backgrounds, images and gradients, shadows, transforms, filters
//! and clip paths (re-exported by values.zig).

const color_mod = @import("color.zig");
const values = @import("values.zig");
const values_text = @import("values_text.zig");
const Numeric = values.Numeric;
const LP = values.LP;
const Phase = values.Phase;
const computed = values.computed;
const BoxEdge = values.BoxEdge;
const FillRule = values.FillRule;
const AutoOrLP = values_text.AutoOrLP;

// --- Background and masks

pub const PosEdge = enum { left, center, right, top, bottom };

pub fn PosComponentT(comptime phase: Phase) type {
    return struct {
        /// The edge the offset is measured from (left/top = start).
        edge: PosEdge,
        offset: phase.LP,
        /// The edge keyword was written explicitly (affects serialization).
        explicit_edge: bool = false,
    };
}

pub fn PositionT(comptime phase: Phase) type {
    return struct {
        x: PosComponentT(phase),
        y: PosComponentT(phase),
    };
}

pub fn BgSizeT(comptime phase: Phase) type {
    return union(enum) {
        cover,
        contain,
        explicit: [2]AutoOrLP(phase),
    };
}

// --- Images and gradients

pub const GradientKind = enum { linear, radial, conic };
pub const RadialShape = enum { circle, ellipse };
pub const RadialExtent = enum { closest_side, closest_corner, farthest_side, farthest_corner };

pub fn ColorStopT(comptime phase: Phase) type {
    return struct {
        /// null for a color hint (interpolation midpoint).
        color: ?phase.Color,
        /// Position (percent/length; angles for conic as degrees in `px`).
        pos: ?phase.LP = null,
        /// Second position (`red 10% 20%` is two stops).
        pos2: ?phase.LP = null,
    };
}

pub fn GradientT(comptime phase: Phase) type {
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
        radial_size: ?[2]phase.LP = null,
        shape_explicit: bool = false,
        position: ?PositionT(phase) = null,
        conic_from: f32 = 0,
        interpolation: color_mod.Space = .srgb,
        hue: color_mod.HueMethod = .shorter,
        /// The interpolation method was written explicitly.
        has_interpolation: bool = false,
        stops: []const ColorStopT(phase),
    };
}

pub fn ImageT(comptime phase: Phase) type {
    return union(enum) {
        none,
        /// URL as written (resolved against the stylesheet's base URL at parse time).
        url: []const u8,
        gradient: *const GradientT(phase),
        /// image-set(): the candidates, and the one chosen for a 1x display.
        image_set: *const ImageSetT(phase),

        /// The image to use (an image-set()'s chosen candidate).
        pub fn resolved(img: @This()) @This() {
            return switch (img) {
                .image_set => |s| s.options[s.chosen].image,
                else => img,
            };
        }
    };
}

pub fn ImageSetT(comptime phase: Phase) type {
    return struct {
        options: []const ImageSetOptionT(phase),
        chosen: usize = 0,
    };
}

pub fn ImageSetOptionT(comptime phase: Phase) type {
    return struct {
        image: ImageT(phase),
        /// Resolution in dppx.
        res: f32 = 1,
    };
}

pub fn ShadowT(comptime phase: Phase) type {
    return struct {
        x: phase.Len,
        y: phase.Len,
        blur: phase.Len,
        spread: phase.Len,
        color: phase.Color,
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

pub fn TransformFnT(comptime phase: Phase) type {
    return struct {
        op: TransformOp,
        /// translate*: lengths/percentages.
        lps: [3]phase.LP = .{ zeroOf(phase.LP), zeroOf(phase.LP), zeroOf(phase.LP) },
        /// Numbers (scale, matrix, rotate3d axis) and angles in degrees.
        nums: [16]f32 = @splat(0),
        n_nums: u8 = 0,
        /// perspective(): length or none (null).
        persp: ?phase.Len = null,
    };
}

fn zeroOf(comptime T: type) T {
    if (T == Numeric) return Numeric.px(0);
    if (T == LP) return LP.zero;
    if (T == f32) return 0;
    @compileError("zeroOf");
}

pub fn TranslateT(comptime phase: Phase) type {
    return struct { x: phase.LP, y: phase.LP, z: phase.Len, n: u8 };
}

pub const Rotate = struct {
    axis: [3]f32 = .{ 0, 0, 1 },
    /// The axis was written (x/y/z keyword or vector).
    axis_kw: enum { none, x, y, z, vector } = .none,
    angle: f32,
};

pub const Scale = struct { v: [3]f32, n: u8 };

pub fn OriginT(comptime phase: Phase) type {
    return struct { x: phase.LP, y: phase.LP, z: phase.Len };
}

// --- Filters

pub const FilterOp = enum { blur, brightness, contrast, grayscale, hue_rotate, invert, opacity, saturate, sepia, drop_shadow, url };

pub fn FilterFnT(comptime phase: Phase) type {
    return struct {
        op: FilterOp,
        /// blur radius (length), amounts (numbers), hue-rotate (deg).
        amount: phase.Num,
        shadow: ?ShadowT(phase) = null,
        url: []const u8 = "",
    };
}

// --- Clip path

pub fn ShapeRadiusT(comptime phase: Phase) type {
    return union(enum) { lp: phase.LP, closest_side, farthest_side };
}

pub fn BasicShapeT(comptime phase: Phase) type {
    return union(enum) {
        inset: struct { offsets: [4]phase.LP, radii: [4][2]phase.LP },
        circle: struct { r: ShapeRadiusT(phase), at: ?PositionT(phase) },
        ellipse: struct { rx: ShapeRadiusT(phase), ry: ShapeRadiusT(phase), at: ?PositionT(phase) },
        polygon: struct { fill: FillRule, points: []const [2]phase.LP },
        path: struct { fill: FillRule, d: []const u8 },
        /// rect()/xywh(): converted to an inset with these source values.
        rect: struct { edges: [4]AutoOrLP(phase), radii: [4][2]phase.LP },
        xywh: struct { v: [4]phase.LP, radii: [4][2]phase.LP },
    };
}

pub fn ClipPathT(comptime phase: Phase) type {
    return union(enum) {
        none,
        url: []const u8,
        /// (Boxed: a shape is large, and rare.)
        shape: *const ClipShapeT(phase),
    };
}

pub fn ClipShapeT(comptime phase: Phase) type {
    return struct { shape: ?BasicShapeT(phase), box: ?BoxEdge };
}
