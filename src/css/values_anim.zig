//! Values of transitions and animations: timing functions and their
//! evaluation (re-exported by values.zig).

const std = @import("std");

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
