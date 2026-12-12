//! A fling as Android's OverScroller moves it: how far and how long
//! depend on the release speed (faster flings go disproportionately
//! further), and the position follows its spline, which keeps most of the
//! speed early and eases out.

const inflexion = 0.35;
const deceleration = @log(0.78) / @log(0.9);
/// ViewConfiguration's scroll friction.
const friction = 0.015;
/// Gravity (m/s²) * inches per meter * px per inch (160 for dp) * 0.84.
const physical = 9.80665 * 39.37 * 160.0 * 0.84;

fn splineDeceleration(speed: f64) f64 {
    return @log(inflexion * speed / (friction * physical));
}

/// How long a fling at `speed` (px/s) lasts (s).
pub fn duration(speed: f64) f64 {
    return @exp(splineDeceleration(speed) / (deceleration - 1));
}

/// How far it goes (px).
pub fn distance(speed: f64) f64 {
    return friction * physical * @exp(deceleration / (deceleration - 1) * splineDeceleration(speed));
}

const samples = 100;
/// The spline: the fraction of the distance covered at each fraction
/// of the duration (Scroller's SPLINE_POSITION).
const spline: [samples + 1]f64 = blk: {
    @setEvalBranchQuota(1_000_000);
    const start_tension = 0.5;
    const p1 = start_tension * inflexion;
    const p2 = 1.0 - 1.0 * (1.0 - inflexion);
    var table: [samples + 1]f64 = @splat(0);
    var x_min: f64 = 0;
    for (0..samples) |i| {
        const alpha = @as(f64, @floatFromInt(i)) / samples;
        var x_max: f64 = 1;
        var x: f64 = 0;
        var coef: f64 = 0;
        while (true) {
            x = x_min + (x_max - x_min) / 2;
            coef = 3 * x * (1 - x);
            const tx = coef * ((1 - x) * p1 + x * p2) + x * x * x;
            if (@abs(tx - alpha) < 1e-5) break;
            if (tx > alpha) x_max = x else x_min = x;
        }
        table[i] = coef * ((1 - x) * start_tension + x) + x * x * x;
    }
    table[samples] = 1;
    break :blk table;
};

/// The fraction of its distance a fling has gone at fraction `p` of
/// its duration.
pub fn progress(p: f64) f64 {
    if (p >= 1) return 1;
    const f = p * samples;
    const i: usize = @intFromFloat(@floor(f));
    return spline[i] + (spline[i + 1] - spline[i]) * (f - @floor(f));
}
