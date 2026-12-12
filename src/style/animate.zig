//! CSS Animations at a point in time: the timing model (delay, duration,
//! iteration count, direction, fill mode) and interpolation of computed
//! values between keyframes (CSS Animations 1, Web Animations 1).

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("../css/values.zig");
const color_mod = @import("../css/color.zig");
const computed = @import("computed.zig");
const ComputedStyle = computed.ComputedStyle;

pub const Progress = struct {
    /// Iteration progress in [0, 1] (after direction), and whether the
    /// animation is in its before phase (for step easing).
    p: f64,
    before: bool,
};

fn at(comptime T: type, list: []const T, i: usize, default: T) T {
    if (list.len == 0) return default;
    return list[i % list.len];
}

/// When animation `i` of a style is in its active phase (local seconds):
/// from `delay` to `end` (infinite for infinitely repeating animations).
pub fn phases(s: *const ComputedStyle, i: usize) struct { delay: f64, end: f64 } {
    const duration: f64 = at(?f32, s.rare.animation_duration, i, null) orelse 0;
    const delay: f64 = at(f32, s.rare.animation_delay, i, 0);
    const count = at(v.IterationCount, s.rare.animation_iteration_count, i, .{ .count = 1 });
    const active_duration: f64 = if (duration == 0) 0 else switch (count) {
        .infinite => std.math.inf(f64),
        .count => |c| duration * c,
    };
    return .{ .delay = delay, .end = delay + active_duration };
}

/// The iteration progress of animation `i` of a style at `time` seconds,
/// or null if the animation has no effect (Web Animations 4.8).
pub fn progress(s: *const ComputedStyle, i: usize, time: f64) ?Progress {
    const duration: f64 = at(?f32, s.rare.animation_duration, i, null) orelse 0;
    const delay: f64 = at(f32, s.rare.animation_delay, i, 0);
    const count = at(v.IterationCount, s.rare.animation_iteration_count, i, .{ .count = 1 });
    const iterations: f64 = switch (count) {
        .infinite => std.math.inf(f64),
        .count => |c| c,
    };
    const fill = at(v.AnimationFillMode, s.rare.animation_fill_mode, i, .none);
    const direction = at(v.AnimationDirection, s.rare.animation_direction, i, .normal);
    const active_duration = if (duration == 0) 0 else duration * iterations;
    const local = time;
    var active: f64 = 0;
    var before = false;
    var after = false;
    if (local < delay) {
        if (fill != .backwards and fill != .both) return null;
        before = true;
    } else if (local >= delay + active_duration) {
        if (fill != .forwards and fill != .both) return null;
        active = active_duration;
        after = true;
    } else active = local - delay;
    // Overall progress.
    var overall: f64 = if (duration == 0) (if (before) 0 else iterations) else active / duration;
    if (std.math.isInf(overall)) overall = 0;
    var index = @floor(overall);
    var simple = overall - index;
    if (simple == 0 and after and overall != 0) {
        simple = 1;
        index -= 1;
    }
    if (iterations == 0) simple = 0;
    const odd = @mod(index, 2) == 1;
    const reversed = switch (direction) {
        .normal => false,
        .reverse => true,
        .alternate => odd,
        .alternate_reverse => !odd,
    };
    return .{ .p = if (reversed) 1 - simple else simple, .before = before };
}

// ----------------------------------------------------------------------
// Interpolation

const TransformFn = v.TransformFnT(v.computed);
const TransformList = []const TransformFn;

const Composite = v.AnimationComposition;

/// Interpolates computed values: numbers, lengths, colors, transform lists,
/// shadows, and structs/arrays/optionals of those; other types switch
/// discretely at the midpoint.
pub fn interp(comptime T: type, a: T, b: T, t: f64, al: Allocator) Allocator.Error!T {
    const tf: f32 = @floatCast(t);
    if (T == f32) return a + (b - a) * tf;
    if (T == f64) return a + (b - a) * t;
    if (T == i32) {
        // (In f64: b - a overflows i32, and easings overshoot.)
        const af: f64 = @floatFromInt(a);
        const x = @round(af + (@as(f64, @floatFromInt(b)) - af) * t);
        if (std.math.isNan(x)) return a;
        return @intFromFloat(std.math.clamp(x, std.math.minInt(i32), std.math.maxInt(i32)));
    }
    if (T == v.LP) {
        if (a == .px and b == .px) return .{ .px = a.px + (b.px - a.px) * tf };
        if (a == .percent and b == .percent) return .{ .percent = a.percent + (b.percent - a.percent) * tf };
        return if (t < 0.5) a else b;
    }
    if (T == v.ComputedSize) {
        if (a == .px and b == .px) return .{ .px = a.px + (b.px - a.px) * tf };
        if (a == .percent and b == .percent) return .{ .percent = a.percent + (b.percent - a.percent) * tf };
        return if (t < 0.5) a else b;
    }
    if (T == v.CssColor) {
        if (a.space == .legacy and b.space == .legacy) {
            return v.CssColor.fromRgba(color_mod.interpolate(a, b, tf, .srgb));
        }
        return v.CssColor.fromRgba(color_mod.interpolate(a, b, tf, .oklab));
    }
    if (T == TransformList) return interpTransforms(a, b, t, al);
    if (T == []const v.Shadow) {
        if (a.len != b.len) return if (t < 0.5) a else b;
        const out = try al.alloc(v.Shadow, a.len);
        for (a, b, 0..) |sa, sb, k| out[k] = try interp(v.Shadow, sa, sb, t, al);
        return out;
    }
    switch (@typeInfo(T)) {
        .optional => |o| {
            if (a != null and b != null) return try interp(o.child, a.?, b.?, t, al);
            return if (t < 0.5) a else b;
        },
        .array => |arr| {
            var out: T = a;
            for (0..arr.len) |k| out[k] = try interp(arr.child, a[k], b[k], t, al);
            return out;
        },
        .@"struct" => |st| {
            if (st.layout == .@"packed") return if (t < 0.5) a else b;
            var out = a;
            inline for (st.fields) |f| @field(out, f.name) = try interp(f.type, @field(a, f.name), @field(b, f.name), t, al);
            return out;
        },
        else => return if (t < 0.5) a else b,
    }
}

/// Identity arguments for a transform function (for `none` <-> list).
fn identityFn(f: TransformFn) TransformFn {
    var out = f;
    out.lps = .{ v.LP.zero, v.LP.zero, v.LP.zero };
    switch (f.op) {
        .scale, .scale_x, .scale_y, .scale_z, .scale3d => out.nums = @splat(1),
        .matrix => out.nums = .{ 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        .matrix3d => out.nums = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 },
        .rotate3d => {
            out.nums = f.nums;
            out.nums[3] = 0;
        },
        .translate, .translate_x, .translate_y, .translate_z, .translate3d, .rotate, .rotate_x, .rotate_y, .rotate_z, .skew, .skew_x, .skew_y, .perspective => out.nums = @splat(0),
    }
    out.persp = null;
    return out;
}

fn interpTransforms(a: TransformList, b: TransformList, t: f64, al: Allocator) Allocator.Error!TransformList {
    var la = a;
    var lb = b;
    if (la.len == 0 and lb.len > 0) {
        const ids = try al.alloc(TransformFn, lb.len);
        for (lb, 0..) |f, k| ids[k] = identityFn(f);
        la = ids;
    } else if (lb.len == 0 and la.len > 0) {
        const ids = try al.alloc(TransformFn, la.len);
        for (la, 0..) |f, k| ids[k] = identityFn(f);
        lb = ids;
    }
    if (la.len != lb.len) return if (t < 0.5) a else b;
    for (la, lb) |fa, fb| if (fa.op != fb.op) return if (t < 0.5) a else b;
    const out = try al.alloc(TransformFn, la.len);
    const tf: f32 = @floatCast(t);
    for (la, lb, 0..) |fa, fb, k| {
        var f = fa;
        for (0..3) |j| f.lps[j] = try interp(v.LP, fa.lps[j], fb.lps[j], t, al);
        for (0..16) |j| f.nums[j] = fa.nums[j] + (fb.nums[j] - fa.nums[j]) * tf;
        f.persp = try interp(?f32, fa.persp, fb.persp, t, al);
        out[k] = f;
    }
    return out;
}

/// Combines an animated value with the underlying one (animation-composition
/// add / accumulate).
pub fn compose(comptime T: type, underlying: T, value: T, mode: Composite, al: Allocator) Allocator.Error!T {
    if (mode == .replace) return value;
    if (T == TransformList) {
        if (mode == .accumulate and underlying.len == value.len) {
            var same = true;
            for (underlying, value) |x, y| if (x.op != y.op) {
                same = false;
            };
            if (same) {
                const out = try al.alloc(TransformFn, value.len);
                for (underlying, value, 0..) |x, y, k| {
                    var f = y;
                    for (0..3) |j| f.lps[j] = addLP(x.lps[j], y.lps[j]);
                    out[k] = f;
                }
                return out;
            }
        }
        const out = try al.alloc(TransformFn, underlying.len + value.len);
        @memcpy(out[0..underlying.len], underlying);
        @memcpy(out[underlying.len..], value);
        return out;
    }
    if (T == f32) return underlying + value;
    if (T == v.LP) return addLP(underlying, value);
    if (T == v.CssColor) {
        // Colors add component-wise (clamped) in sRGB.
        const x = underlying.toRgba();
        const y = value.toRgba();
        const add = struct {
            fn f(p: u8, q: u8) u8 {
                return @intCast(@min(255, @as(u16, p) + q));
            }
        }.f;
        return v.CssColor.fromRgba(.{ .r = add(x.r, y.r), .g = add(x.g, y.g), .b = add(x.b, y.b), .a = add(x.a, y.a) });
    }
    if (T == v.ComputedSize) {
        if (underlying == .px and value == .px) return .{ .px = underlying.px + value.px };
        return value;
    }
    return value;
}

fn addLP(a: v.LP, b: v.LP) v.LP {
    if (a == .px and b == .px) return .{ .px = a.px + b.px };
    if (a == .percent and b == .percent) return .{ .percent = a.percent + b.percent };
    return b;
}
