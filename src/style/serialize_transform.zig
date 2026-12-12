//! Transforms as getComputedStyle reports them: the matrix of a style's
//! transform functions, or the functions themselves without a box.

const std = @import("std");
const v = @import("../css/values.zig");
const ComputedStyle = @import("computed.zig").ComputedStyle;

const W = *std.Io.Writer;
const E = std.Io.Writer.Error;
const phase = v.computed;
const writeNumber = @import("serialize.zig").writeNumber;
const px = @import("serialize.zig").px;
const lp = @import("serialize.zig").lp;

const Mat = [16]f64; // column-major 4x4

pub fn ident() Mat {
    var m: Mat = @splat(0);
    m[0] = 1;
    m[5] = 1;
    m[10] = 1;
    m[15] = 1;
    return m;
}

pub fn mul(a: Mat, b: Mat) Mat {
    var r: Mat = @splat(0);
    for (0..4) |col_i| for (0..4) |row| {
        var s: f64 = 0;
        for (0..4) |k| s += a[k * 4 + row] * b[col_i * 4 + k];
        r[col_i * 4 + row] = s;
    };
    return r;
}

fn deg2rad(d: f64) f64 {
    return d * std.math.pi / 180;
}

fn rotateAxis(x_in: f64, y_in: f64, z_in: f64, ang: f64) Mat {
    var x = x_in;
    var y = y_in;
    var z = z_in;
    const len = @sqrt(x * x + y * y + z * z);
    if (len == 0) return ident();
    x /= len;
    y /= len;
    z /= len;
    const c = @cos(ang);
    const s = @sin(ang);
    const t = 1 - c;
    var m = ident();
    m[0] = t * x * x + c;
    m[1] = t * x * y + s * z;
    m[2] = t * x * z - s * y;
    m[4] = t * x * y - s * z;
    m[5] = t * y * y + c;
    m[6] = t * y * z + s * x;
    m[8] = t * x * z + s * y;
    m[9] = t * y * z - s * x;
    m[10] = t * z * z + c;
    return m;
}

/// The matrix of a transform function with percentages resolved against a
/// reference box of `bw` x `bh`.
pub fn transformFnMatrix(f: v.TransformFnT(phase), bw: f32, bh: f32) Mat {
    var m = ident();
    const n = f.nums;
    switch (f.op) {
        .matrix => {
            m[0] = n[0];
            m[1] = n[1];
            m[4] = n[2];
            m[5] = n[3];
            m[12] = n[4];
            m[13] = n[5];
        },
        .matrix3d => for (0..16) |k| {
            m[k] = n[k];
        },
        .translate, .translate_x, .translate_y, .translate3d, .translate_z => {
            m[12] = if (f.op == .translate_y or f.op == .translate_z) 0 else f.lps[0].resolve(bw);
            m[13] = if (f.op == .translate or f.op == .translate3d) f.lps[1].resolve(bh) else if (f.op == .translate_y) f.lps[0].resolve(bh) else 0;
            m[14] = if (f.op == .translate3d or f.op == .translate_z) f.lps[2].resolve(0) else 0;
        },
        .scale, .scale_x, .scale_y, .scale_z, .scale3d => {
            m[0] = if (f.op == .scale_y or f.op == .scale_z) 1 else n[0];
            m[5] = if (f.op == .scale or f.op == .scale3d) n[1] else if (f.op == .scale_y) n[0] else 1;
            m[10] = if (f.op == .scale_z) n[0] else if (f.op == .scale3d) n[2] else 1;
        },
        .rotate, .rotate_z => m = rotateAxis(0, 0, 1, deg2rad(n[0])),
        .rotate_x => m = rotateAxis(1, 0, 0, deg2rad(n[0])),
        .rotate_y => m = rotateAxis(0, 1, 0, deg2rad(n[0])),
        .rotate3d => m = rotateAxis(n[0], n[1], n[2], deg2rad(n[3])),
        .skew, .skew_x, .skew_y => {
            const ax: f64 = if (f.op == .skew_y) 0 else n[0];
            const ay: f64 = if (f.op == .skew) (if (f.n_nums > 1) n[1] else 0) else if (f.op == .skew_y) n[0] else 0;
            m[4] = @tan(deg2rad(ax));
            m[1] = @tan(deg2rad(ay));
        },
        .perspective => if (f.persp) |p| {
            if (p > 0) m[11] = -1.0 / @max(p, 1);
        },
    }
    return m;
}

/// The full transform matrix of a style (individual transform properties
/// then `transform`), without the origin translation.
pub fn transformMatrix(s: *const ComputedStyle, bw: f32, bh: f32) Mat {
    var m = ident();
    if (s.rare.translate) |t| {
        var tm = ident();
        tm[12] = t.x.resolve(bw);
        tm[13] = t.y.resolve(bh);
        tm[14] = t.z;
        m = mul(m, tm);
    }
    if (s.rare.rotate) |r| m = mul(m, rotateAxis(r.axis[0], r.axis[1], r.axis[2], deg2rad(r.angle)));
    if (s.rare.scale) |sc| {
        var sm = ident();
        sm[0] = sc.v[0];
        sm[5] = sc.v[1];
        sm[10] = if (sc.n == 3) sc.v[2] else 1;
        m = mul(m, sm);
    }
    for (s.rare.transform) |f| m = mul(m, transformFnMatrix(f, bw, bh));
    return m;
}

fn is2d(m: Mat) bool {
    return m[2] == 0 and m[3] == 0 and m[6] == 0 and m[7] == 0 and m[8] == 0 and m[9] == 0 and m[10] == 1 and m[11] == 0 and m[14] == 0 and m[15] == 1;
}

pub fn writeMatrix(w: W, m: Mat) E!void {
    if (is2d(m)) {
        try w.writeAll("matrix(");
        const idx = [_]usize{ 0, 1, 4, 5, 12, 13 };
        for (idx, 0..) |k, i| {
            if (i > 0) try w.writeAll(", ");
            try writeNumber(w, m[k]);
        }
        try w.writeByte(')');
        return;
    }
    try w.writeAll("matrix3d(");
    for (0..16) |k| {
        if (k > 0) try w.writeAll(", ");
        try writeNumber(w, m[k]);
    }
    try w.writeByte(')');
}

pub fn transformFnSpecified(w: W, f: v.TransformFnT(phase)) E!void {
    // Used when the element has no box (no matrix can be computed).
    const name = switch (f.op) {
        .translate_x => "translateX",
        .translate_y => "translateY",
        .translate_z => "translateZ",
        .scale_x => "scaleX",
        .scale_y => "scaleY",
        .scale_z => "scaleZ",
        .rotate_x => "rotateX",
        .rotate_y => "rotateY",
        .rotate_z => "rotateZ",
        .skew_x => "skewX",
        .skew_y => "skewY",
        .matrix, .matrix3d, .translate, .translate3d, .scale, .scale3d, .rotate, .rotate3d, .skew, .perspective => @tagName(f.op),
    };
    try w.writeAll(name);
    try w.writeByte('(');
    switch (f.op) {
        .translate, .translate_x, .translate_y => {
            try lp(w, f.lps[0]);
            if (f.op == .translate and f.n_nums > 1) {
                try w.writeAll(", ");
                try lp(w, f.lps[1]);
            }
        },
        .translate_z => try lp(w, f.lps[2]),
        .translate3d => for (0..3) |k| {
            if (k > 0) try w.writeAll(", ");
            try lp(w, f.lps[k]);
        },
        .rotate, .rotate_x, .rotate_y, .rotate_z, .skew_x, .skew_y => {
            try writeNumber(w, f.nums[0]);
            try w.writeAll("deg");
        },
        .skew => for (0..f.n_nums) |k| {
            if (k > 0) try w.writeAll(", ");
            try writeNumber(w, f.nums[k]);
            try w.writeAll("deg");
        },
        .perspective => if (f.persp) |p| try px(w, p) else try w.writeAll("none"),
        .matrix, .matrix3d, .scale, .scale_x, .scale_y, .scale_z, .scale3d, .rotate3d => for (0..@max(f.n_nums, 1)) |k| {
            if (k > 0) try w.writeAll(", ");
            try writeNumber(w, f.nums[k]);
        },
    }
    try w.writeByte(')');
}
