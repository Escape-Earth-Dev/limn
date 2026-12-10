//! Layout units: fixed point with 1/64 px precision, like Blink's LayoutUnit.
//! Geometry is stored as raw `LU` integers so arithmetic is exact.

const std = @import("std");

pub const LU = i64;
pub const scale: i32 = 64;
pub const max: LU = std.math.maxInt(i32) / 2;

/// Raw units (64ths of a pixel) as an LU, clamped (NaN: 0).
pub fn clampRaw(x: f64) LU {
    if (std.math.isNan(x)) return 0;
    if (x >= @as(f64, @floatFromInt(max))) return max;
    if (x <= -@as(f64, @floatFromInt(max))) return -max;
    return @intFromFloat(x);
}

/// Blink's `LayoutUnit(float)`: truncates toward zero.
pub fn fromPx(px: f32) LU {
    return clampRaw(@trunc(@as(f64, px) * scale));
}

pub fn fromPxRound(px: f32) LU {
    return clampRaw(@round(@as(f64, px) * scale));
}

pub fn fromPxCeil(px: f32) LU {
    return clampRaw(@ceil(@as(f64, px) * scale));
}

pub fn fromPxFloor(px: f32) LU {
    return clampRaw(@floor(@as(f64, px) * scale));
}

pub fn fromInt(i: i32) LU {
    return std.math.clamp(@as(LU, i) * scale, -max, max);
}

pub fn toPx(lu: LU) f32 {
    return @as(f32, @floatFromInt(lu)) / scale;
}

/// Rounds to the nearest whole pixel (used for snapping).
pub fn round(lu: LU) LU {
    return @divFloor(lu + scale / 2, scale) * scale;
}

pub fn floor(lu: LU) LU {
    return @divFloor(lu, scale) * scale;
}

pub fn ceil(lu: LU) LU {
    return @divFloor(lu + scale - 1, scale) * scale;
}

/// Multiplies by a float factor (truncating, like LayoutUnit * float).
pub fn mulF(lu: LU, f: f32) LU {
    return clampRaw(@trunc(@as(f64, @floatFromInt(lu)) * f));
}

/// LayoutUnit division by an integer (truncating toward zero).
pub fn divInt(lu: LU, d: i32) LU {
    return @divTrunc(lu, d);
}

pub const Rect = struct {
    x: LU = 0,
    y: LU = 0,
    w: LU = 0,
    h: LU = 0,

    pub fn right(r: Rect) LU {
        return r.x + r.w;
    }
    pub fn bottom(r: Rect) LU {
        return r.y + r.h;
    }
    pub fn translate(r: Rect, dx: LU, dy: LU) Rect {
        return .{ .x = r.x + dx, .y = r.y + dy, .w = r.w, .h = r.h };
    }
};

pub const Edges = struct {
    top: LU = 0,
    right: LU = 0,
    bottom: LU = 0,
    left: LU = 0,

    pub fn horizontal(e: Edges) LU {
        return e.left + e.right;
    }
    pub fn vertical(e: Edges) LU {
        return e.top + e.bottom;
    }
};

test "units" {
    try std.testing.expectEqual(@as(LU, 1372), fromPx(21.44));
    try std.testing.expectEqual(@as(LU, 626), fromPxCeil(9.7734375));
    try std.testing.expectEqual(@as(f32, 0.5), toPx(32));
}
