//! Evaluating math functions (calc() and friends), and serializing them
//! once computed.

const std = @import("std");
const numeric = @import("numeric.zig");
const Allocator = std.mem.Allocator;
const parser = @import("parser.zig");
const Unit = numeric.Unit;
const Op = numeric.Op;
const Node = numeric.Node;
const Numeric = numeric.Numeric;
const nodeCategory = numeric.nodeCategory;

/// Resolves non-canonical units of a category (lengths to px etc.).
pub const Resolver = struct {
    ctx: *const anyopaque,
    /// Returns px for a length unit (font, viewport, container relative).
    lengthUnit: *const fn (ctx: *const anyopaque, unit: Unit) f64,
    /// Effective zoom applied to absolute lengths (px, cm, in, ...).
    zoom: f64 = 1,
};

/// The factor of an absolute unit, zoomed for lengths.
fn absFactor(u: Unit, f: f64, res: ?Resolver) f64 {
    const r = res orelse return f;
    if (r.zoom != 1 and u.category() == .length) return f * r.zoom;
    return f;
}

/// A resolved linear value: px (or deg/s/number) plus a percentage part.
const Linear = struct {
    value: f64 = 0,
    pct: f64 = 0,
    has_pct: bool = false,
    has_value: bool = false,
};

/// Evaluates a math expression to a single canonical value (no percentages,
/// no relative units). Returns null if it can't.
pub fn evalConstant(n: Numeric) ?f64 {
    switch (n) {
        .dim => |d| {
            const f = d.unit.canonicalFactor() orelse return null;
            if (d.unit == .percent) return null;
            return d.value * f;
        },
        .calc => |c| {
            const r = evalNode(c.*, null, null) orelse return null;
            if (r.has_pct) return null;
            return r.value;
        },
    }
}

/// Evaluates to a linear combination; `pct_basis` resolves percentages to
/// absolute values when given. Non-linear expressions involving unresolved
/// percentages return null.
pub fn evalNode(n: Node, res: ?Resolver, pct_basis: ?f64) ?Linear {
    switch (n) {
        .leaf => |d| {
            if (d.unit == .percent) {
                if (pct_basis) |b| return .{ .value = d.value * b / 100, .has_value = true };
                return .{ .pct = d.value, .has_pct = true };
            }
            if (d.unit.canonicalFactor()) |f| return .{ .value = d.value * absFactor(d.unit, f, res), .has_value = true };
            const r = res orelse return null;
            return .{ .value = d.value * r.lengthUnit(r.ctx, d.unit), .has_value = true };
        },
        .op => |o| {
            // zlinter-disable-next-line require_exhaustive_enum_switch - else is the 24 function ops, none of them linear
            switch (o.op) {
                .add, .sub => {
                    const a = evalNode(o.args[0], res, pct_basis) orelse return null;
                    var b = evalNode(o.args[1], res, pct_basis) orelse return null;
                    if (o.op == .sub) {
                        b.value = -b.value;
                        b.pct = -b.pct;
                    }
                    return .{ .value = a.value + b.value, .pct = a.pct + b.pct, .has_pct = a.has_pct or b.has_pct, .has_value = a.has_value or b.has_value };
                },
                .mul => {
                    const a = evalNode(o.args[0], res, pct_basis) orelse return null;
                    const b = evalNode(o.args[1], res, pct_basis) orelse return null;
                    // One side must be a plain number.
                    if (!a.has_pct and isPlainNumber(o.args[0])) return scale(b, a.value);
                    if (!b.has_pct and isPlainNumber(o.args[1])) return scale(a, b.value);
                    if (!a.has_pct and !b.has_pct) return .{ .value = a.value * b.value, .has_value = true };
                    return null;
                },
                .div => {
                    const a = evalNode(o.args[0], res, pct_basis) orelse return null;
                    const b = evalNode(o.args[1], res, pct_basis) orelse return null;
                    if (b.has_pct) return null;
                    if (isPlainNumber(o.args[1])) return scale(a, 1 / b.value);
                    if (a.has_pct) return null;
                    return .{ .value = a.value / b.value, .has_value = true };
                },
                else => {
                    // Non-linear functions need concrete values.
                    var vals: [8]f64 = @splat(0);
                    if (o.args.len > vals.len) return null;
                    for (o.args, 0..) |a, k| {
                        const r = evalNode(a, res, pct_basis) orelse return null;
                        if (r.has_pct) return null;
                        vals[k] = r.value;
                    }
                    const v = applyOp(o.op, vals[0..o.args.len], o.args);
                    return .{ .value = v, .has_value = true };
                },
            }
        },
    }
}

fn scale(l: Linear, f: f64) Linear {
    return .{ .value = l.value * f, .pct = l.pct * f, .has_pct = l.has_pct, .has_value = l.has_value };
}

fn isPlainNumber(n: Node) bool {
    return (nodeCategory(n) orelse return false) == .number;
}

fn applyOp(op: Op, v: []const f64, args: []const Node) f64 {
    // Angle arguments are in degrees; plain numbers are radians.
    const deg2rad: f64 = if (args.len > 0 and (op == .sin or op == .cos or op == .tan) and isPlainNumber(args[0])) 1 else std.math.pi / 180.0;
    return switch (op) {
        .min => blk: {
            var m = v[0];
            for (v[1..]) |x| m = @min(m, x);
            break :blk m;
        },
        .max => blk: {
            var m = v[0];
            for (v[1..]) |x| m = @max(m, x);
            break :blk m;
        },
        .clamp => @max(v[0], @min(v[1], v[2])),
        .round_nearest, .round_up, .round_down, .round_zero => blk: {
            const step = if (v.len > 1) v[1] else 1;
            if (step == 0) break :blk std.math.nan(f64);
            const q = v[0] / step;
            const r = if (op == .round_up) @ceil(q) else if (op == .round_down) @floor(q) else if (op == .round_zero) @trunc(q) else @floor(q + 0.5);
            break :blk r * step;
        },
        .mod => v[0] - v[1] * @floor(v[0] / v[1]),
        .rem => v[0] - v[1] * @trunc(v[0] / v[1]),
        .abs => @abs(v[0]),
        .sign => if (v[0] > 0) 1 else if (v[0] < 0) -1 else 0,
        // Angles are in degrees; numbers are radians.
        .sin => @sin(v[0] * deg2rad),
        .cos => @cos(v[0] * deg2rad),
        .tan => @tan(v[0] * deg2rad),
        .asin => std.math.asin(v[0]) / deg2rad,
        .acos => std.math.acos(v[0]) / deg2rad,
        .atan => std.math.atan(v[0]) / deg2rad,
        .atan2 => std.math.atan2(v[0], v[1]) / deg2rad,
        .pow => std.math.pow(f64, v[0], v[1]),
        .sqrt => @sqrt(v[0]),
        .hypot => blk: {
            var sum: f64 = 0;
            for (v) |x| sum += x * x;
            break :blk @sqrt(sum);
        },
        .log => if (v.len > 1) @log(v[0]) / @log(v[1]) else @log(v[0]),
        .exp => @exp(v[0]),
        .add, .sub, .mul, .div, .calc => v[0],
    };
}

/// Like evalNode but trig functions treat number arguments as radians.
pub fn evalNumber(n: Numeric, res: ?Resolver) ?f64 {
    switch (n) {
        .dim => |d| {
            if (d.unit.canonicalFactor()) |f| return if (d.unit == .percent) null else d.value * absFactor(d.unit, f, res);
            const r = res orelse return null;
            return d.value * r.lengthUnit(r.ctx, d.unit);
        },
        .calc => |c| {
            const l = evalNode(c.*, res, null) orelse return null;
            if (l.has_pct) return null;
            return l.value;
        },
    }
}

/// Converts a numeric expression into a computed form: absolute units
/// resolved, percentages kept. Returns a simplified node tree.
pub fn computeNode(arena: Allocator, n: Node, res: Resolver) Allocator.Error!Node {
    switch (n) {
        .leaf => |d| {
            if (d.unit == .percent or d.unit == .number) return n;
            if (d.unit.canonicalFactor()) |f| return .{ .leaf = .{ .value = d.value * absFactor(d.unit, f, res), .unit = canonicalUnit(d.unit) } };
            return .{ .leaf = .{ .value = d.value * res.lengthUnit(res.ctx, d.unit), .unit = .px } };
        },
        .op => |o| {
            // Fully resolvable subtrees collapse to a leaf.
            if (evalNode(n, res, null)) |l| {
                if (!l.has_pct) {
                    const cat = nodeCategory(n) orelse .number;
                    return .{ .leaf = .{ .value = l.value, .unit = categoryUnit(cat) } };
                }
            }
            const args = try arena.alloc(Node, o.args.len);
            for (o.args, 0..) |a, k| args[k] = try computeNode(arena, a, res);
            return .{ .op = .{ .op = o.op, .args = args } };
        },
    }
}

fn canonicalUnit(u: Unit) Unit {
    return categoryUnit(u.category());
}

fn categoryUnit(c: Unit.Category) Unit {
    return switch (c) {
        .number => .number,
        .percent => .percent,
        .length => .px,
        .angle => .deg,
        .time => .s,
        .frequency => .hz,
        .resolution => .dppx,
        .flex => .fr,
    };
}

/// Evaluates a computed node (px and % leaves) against a percentage basis.
pub fn evalComputed(n: Node, basis: f64) f64 {
    const l = evalNode(n, null, basis) orelse return 0;
    return l.value;
}

/// Serializes a computed expression the way Blink prints computed calc()
/// values: `calc(10% + 5px)`, `min(10%, 50px)`.
pub fn writeComputed(w: *std.Io.Writer, n: Node) std.Io.Writer.Error!void {
    if (n == .op and (n.op.op == .add or n.op.op == .sub or n.op.op == .mul or n.op.op == .div)) {
        // A linear sum: Blink prints percentages first, then lengths.
        if (evalNode(n, null, null)) |l| {
            try w.writeAll("calc(");
            try writeLinear(w, l);
            try w.writeByte(')');
            return;
        }
        try w.writeAll("calc(");
        try writeInner(w, n);
        try w.writeByte(')');
        return;
    }
    try writeInner(w, n);
}

fn writeLinear(w: *std.Io.Writer, l: Linear) !void {
    if (l.has_pct) {
        try parser.writeNumber(w, l.pct);
        try w.writeByte('%');
        if (l.value != 0 or !l.has_value) {
            if (l.value < 0) {
                try w.writeAll(" - ");
                try parser.writeNumber(w, -l.value);
            } else {
                try w.writeAll(" + ");
                try parser.writeNumber(w, l.value);
            }
            try w.writeAll("px");
        }
    } else {
        try parser.writeNumber(w, l.value);
        try w.writeAll("px");
    }
}

fn writeInner(w: *std.Io.Writer, n: Node) std.Io.Writer.Error!void {
    switch (n) {
        .leaf => |d| {
            try parser.writeNumber(w, d.value);
            // zlinter-disable-next-line require_exhaustive_enum_switch - writes computed calc() leaves, whose units are canonical; of ~60 units only these get a suffix here
            try w.writeAll(switch (d.unit) {
                .number => "",
                .percent => "%",
                .px => "px",
                .deg => "deg",
                .s => "s",
                else => "",
            });
        },
        .op => |o| {
            const name: ?[]const u8 = switch (o.op) {
                .min => "min",
                .max => "max",
                .clamp => "clamp",
                .round_nearest, .round_up, .round_down, .round_zero => "round",
                .mod => "mod",
                .rem => "rem",
                .abs => "abs",
                .sign => "sign",
                .hypot => "hypot",
                .add, .sub, .mul, .div, .sin, .cos, .tan, .asin, .acos, .atan, .atan2, .pow, .sqrt, .log, .exp, .calc => null,
            };
            if (name) |nm| {
                try w.writeAll(nm);
                try w.writeByte('(');
                if (o.op == .round_up) {
                    try w.writeAll("up, ");
                } else if (o.op == .round_down) {
                    try w.writeAll("down, ");
                } else if (o.op == .round_zero) {
                    try w.writeAll("to-zero, ");
                }
                for (o.args, 0..) |a, k| {
                    if (k > 0) try w.writeAll(", ");
                    try writeInner(w, a);
                }
                try w.writeByte(')');
                return;
            }
            if (evalNode(n, null, null)) |l| return writeLinear(w, l);
            try writeInner(w, o.args[0]);
            // zlinter-disable-next-line require_exhaustive_enum_switch - the 24 function ops are written above or not at all; " ? " marks one that can't be
            try w.writeAll(switch (o.op) {
                .add => " + ",
                .sub => " - ",
                .mul => " * ",
                .div => " / ",
                else => " ? ",
            });
            try writeInner(w, o.args[1]);
        },
    }
}
