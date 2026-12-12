//! Parsing of transforms, filters, clip paths and easing functions.

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("values.zig");
const numeric = @import("numeric.zig");
const Numeric = numeric.Numeric;
const Stream = numeric.Stream;
const parser = @import("parser.zig");
const CV = parser.ComponentValue;
const PE = Allocator.Error;
const pp = @import("parse_props.zig");
const pp_img = @import("parse_images.zig");
const Ctx = pp.Ctx;
const keyword = pp.keyword;
const nonNeg = pp.nonNeg;
const lengthNonNeg = pp.lengthNonNeg;
const lpNonNeg = pp.lpNonNeg;
const percentToNumber = pp.percentToNumber;
const parsePosition = pp_img.parsePosition;
const parseShadow = pp_img.parseShadow;

// --- Transforms

pub fn parseTransformList(ctx: Ctx, s: *Stream) PE!?[]const v.TransformFnT(v.specified) {
    var list: std.ArrayList(v.TransformFnT(v.specified)) = .empty;
    errdefer list.deinit(ctx.arena);
    while (!s.atEnd()) {
        const p = s.next().?;
        if (p != .function) return null;
        try list.append(ctx.arena, parseTransformFn(ctx, p.function) orelse return null);
    }
    if (list.items.len == 0) return null;
    return list.items;
}

fn parseTransformFn(ctx: Ctx, f: CV.Function) ?v.TransformFnT(v.specified) {
    const a = ctx.arena;
    const op = numeric.keywordFromName(enum { matrix, matrix3d, translate, translatex, translatey, translatez, translate3d, scale, scalex, scaley, scalez, scale3d, rotate, rotatex, rotatey, rotatez, rotate3d, skew, skewx, skewy, perspective }, f.name) orelse return null;
    var s = Stream.init(f.args);
    var t: v.TransformFnT(v.specified) = .{ .op = .matrix };
    const zeroAngle = struct {
        fn get(st: *Stream, ar: Allocator) ?f64 {
            return st.angle(ar, true);
        }
    }.get;
    switch (op) {
        .matrix, .matrix3d => {
            t.op = if (op == .matrix) .matrix else .matrix3d;
            const want: u8 = if (op == .matrix) 6 else 16;
            var k: u8 = 0;
            while (k < want) : (k += 1) {
                if (k > 0 and !s.eatComma()) return null;
                t.nums[k] = @floatCast(s.number(a) orelse return null);
            }
            t.n_nums = want;
        },
        .translate => {
            t.op = .translate;
            t.lps[0] = s.lengthPercent(a) orelse return null;
            t.n_nums = 1;
            if (s.eatComma()) {
                t.lps[1] = s.lengthPercent(a) orelse return null;
                t.n_nums = 2;
            }
        },
        .translatex, .translatey => {
            t.op = if (op == .translatex) .translate_x else .translate_y;
            t.lps[0] = s.lengthPercent(a) orelse return null;
        },
        .translatez => {
            t.op = .translate_z;
            t.lps[2] = s.length(a) orelse return null;
        },
        .translate3d => {
            t.op = .translate3d;
            t.lps[0] = s.lengthPercent(a) orelse return null;
            if (!s.eatComma()) return null;
            t.lps[1] = s.lengthPercent(a) orelse return null;
            if (!s.eatComma()) return null;
            t.lps[2] = s.length(a) orelse return null;
        },
        .scale, .scalex, .scaley, .scalez => {
            t.op = if (op == .scale) .scale else if (op == .scalex) .scale_x else if (op == .scaley) .scale_y else .scale_z;
            const n1 = s.numberOrPercent(a) orelse return null;
            t.nums[0] = @floatCast(numeric.evalConstant(percentToNumber(n1)) orelse return null);
            t.nums[1] = t.nums[0];
            t.n_nums = 1;
            if (op == .scale and s.eatComma()) {
                const n2 = s.numberOrPercent(a) orelse return null;
                t.nums[1] = @floatCast(numeric.evalConstant(percentToNumber(n2)) orelse return null);
                t.n_nums = 2;
            }
        },
        .scale3d => {
            t.op = .scale3d;
            for (0..3) |k| {
                if (k > 0 and !s.eatComma()) return null;
                const n = s.numberOrPercent(a) orelse return null;
                t.nums[k] = @floatCast(numeric.evalConstant(percentToNumber(n)) orelse return null);
            }
            t.n_nums = 3;
        },
        .rotate, .rotatex, .rotatey, .rotatez => {
            t.op = if (op == .rotate) .rotate else if (op == .rotatex) .rotate_x else if (op == .rotatey) .rotate_y else .rotate_z;
            t.nums[0] = @floatCast(zeroAngle(&s, a) orelse return null);
            t.n_nums = 1;
        },
        .rotate3d => {
            t.op = .rotate3d;
            for (0..3) |k| {
                t.nums[k] = @floatCast(s.number(a) orelse return null);
                if (!s.eatComma()) return null;
            }
            t.nums[3] = @floatCast(zeroAngle(&s, a) orelse return null);
            t.n_nums = 4;
        },
        .skew => {
            t.op = .skew;
            t.nums[0] = @floatCast(zeroAngle(&s, a) orelse return null);
            t.n_nums = 1;
            if (s.eatComma()) {
                t.nums[1] = @floatCast(zeroAngle(&s, a) orelse return null);
                t.n_nums = 2;
            }
        },
        .skewx, .skewy => {
            t.op = if (op == .skewx) .skew_x else .skew_y;
            t.nums[0] = @floatCast(zeroAngle(&s, a) orelse return null);
            t.n_nums = 1;
        },
        .perspective => {
            t.op = .perspective;
            if (s.eatIdent("none")) {
                t.persp = null;
            } else {
                t.persp = lengthNonNeg(ctx, &s) orelse return null;
            }
        },
    }
    if (!s.atEnd()) return null;
    return t;
}

pub fn parseOrigin(ctx: Ctx, s: *Stream) ?v.OriginT(v.specified) {
    // 1-3 values: x/y keywords or lengths, then an optional z length.
    var x: ?Numeric = null;
    var y: ?Numeric = null;
    var count: usize = 0;
    const pct = struct {
        fn f(p: f64) Numeric {
            return .{ .dim = .{ .value = p, .unit = .percent } };
        }
    }.f;
    while (count < 2) {
        if (keyword(v.PosEdge, s)) |k| {
            switch (k) {
                .left, .right => {
                    if (x != null) return null;
                    x = pct(if (k == .left) 0 else 100);
                },
                .top, .bottom => {
                    if (y != null) return null;
                    y = pct(if (k == .top) 0 else 100);
                },
                .center => {
                    if (count == 0 or (x != null and y == null)) {
                        if (x == null) x = pct(50) else y = pct(50);
                    } else if (y == null) y = pct(50) else if (x == null) x = pct(50) else return null;
                },
            }
            count += 1;
            continue;
        }
        if (s.lengthPercent(ctx.arena)) |l| {
            if (count == 0) x = l else if (x != null and y == null) {
                // The second value is vertical unless the first was a vertical keyword.
                y = l;
            } else if (x == null) x = l else return null;
            count += 1;
            continue;
        }
        break;
    }
    if (count == 0) return null;
    var z: Numeric = Numeric.px(0);
    if (count == 2) if (s.length(ctx.arena)) |zz| {
        z = zz;
    };
    return .{ .x = x orelse pct(50), .y = y orelse pct(50), .z = z };
}

pub fn parseRotate(ctx: Ctx, s: *Stream) ?v.Rotate {
    if (s.eatIdent("none")) return null;
    var r: v.Rotate = .{ .angle = 0 };
    var have_angle = false;
    var have_axis = false;
    while (!s.atEnd()) {
        if (!have_angle) if (s.angle(ctx.arena, true)) |ang| {
            r.angle = @floatCast(ang);
            have_angle = true;
            continue;
        };
        if (!have_axis) {
            if (keyword(enum { x, y, z }, s)) |k| {
                r.axis = switch (k) {
                    .x => .{ 1, 0, 0 },
                    .y => .{ 0, 1, 0 },
                    .z => .{ 0, 0, 1 },
                };
                r.axis_kw = switch (k) {
                    .x => .x,
                    .y => .y,
                    .z => .z,
                };
                have_axis = true;
                continue;
            }
            if (s.number(ctx.arena)) |n0| {
                const n1 = s.number(ctx.arena) orelse return null;
                const n2 = s.number(ctx.arena) orelse return null;
                r.axis = .{ @floatCast(n0), @floatCast(n1), @floatCast(n2) };
                r.axis_kw = .vector;
                have_axis = true;
                continue;
            }
        }
        return null;
    }
    if (!have_angle) return null;
    return r;
}

// --- Filters

pub fn parseFilterList(ctx: Ctx, s: *Stream) PE!?[]const v.FilterFnT(v.specified) {
    var list: std.ArrayList(v.FilterFnT(v.specified)) = .empty;
    errdefer list.deinit(ctx.arena);
    while (!s.atEnd()) {
        if (s.url()) |u| {
            try list.append(ctx.arena, .{ .op = .url, .amount = Numeric.px(0), .url = u });
            continue;
        }
        const p = s.next().?;
        if (p != .function) return null;
        try list.append(ctx.arena, parseFilterFn(ctx, p.function) orelse return null);
    }
    if (list.items.len == 0) return null;
    return list.items;
}

fn parseFilterFn(ctx: Ctx, f: CV.Function) ?v.FilterFnT(v.specified) {
    const a = ctx.arena;
    const op = numeric.keywordFromName(v.FilterOp, f.name) orelse return null;
    var s = Stream.init(f.args);
    var r: v.FilterFnT(v.specified) = .{ .op = op, .amount = Numeric.px(0) };
    switch (op) {
        .blur => r.amount = if (s.atEnd()) Numeric.px(0) else (lengthNonNeg(ctx, &s) orelse return null),
        .hue_rotate => r.amount = .{ .dim = .{ .value = if (s.atEnd()) 0 else (s.angle(a, true) orelse return null), .unit = .deg } },
        .drop_shadow => {
            r.shadow = parseShadow(ctx, &s, false) orelse return null;
            r.amount = Numeric.px(0);
        },
        .url => return null,
        .brightness, .contrast, .grayscale, .invert, .opacity, .saturate, .sepia => {
            if (s.atEnd()) {
                r.amount = .{ .dim = .{ .value = 1, .unit = .number } };
            } else {
                const n = s.numberOrPercent(a) orelse return null;
                if (!nonNeg(n)) return null;
                r.amount = percentToNumber(n);
                // grayscale/invert/opacity/sepia clamp to 1.
            }
        },
    }
    if (!s.atEnd()) return null;
    return r;
}

// --- Clip path

pub fn parseClipPath(ctx: Ctx, s: *Stream) PE!?v.ClipPathT(v.specified) {
    if (s.eatIdent("none")) return .none;
    if (s.url()) |u| return .{ .url = u };
    var shape: ?v.BasicShapeT(v.specified) = null;
    var box: ?v.BoxEdge = null;
    while (!s.atEnd()) {
        if (box == null) if (keyword(v.BoxEdge, s)) |b| {
            if (b == .text or b == .border_area or b == .no_clip) return null;
            box = b;
            continue;
        };
        if (shape == null) if (try parseBasicShape(ctx, s)) |sh| {
            shape = sh;
            continue;
        };
        return null;
    }
    if (shape == null and box == null) return null;
    const sb = try ctx.arena.create(v.ClipShapeT(v.specified));
    sb.* = .{ .shape = shape, .box = box };
    return .{ .shape = sb };
}

pub fn parseRadii(ctx: Ctx, s: *Stream) ?[4][2]Numeric {
    var h: [4]Numeric = @splat(Numeric.px(0));
    var nh: usize = 0;
    while (nh < 4) : (nh += 1) h[nh] = lpNonNeg(ctx, s) orelse break;
    if (nh == 0) return null;
    var vv: [4]Numeric = @splat(Numeric.px(0));
    var nv: usize = 0;
    if (s.eatDelim('/')) {
        while (nv < 4) : (nv += 1) vv[nv] = lpNonNeg(ctx, s) orelse break;
        if (nv == 0) return null;
    }
    const hx = expand4(Numeric, h[0..nh]);
    const vx = if (nv == 0) hx else expand4(Numeric, vv[0..nv]);
    return .{ .{ hx[0], vx[0] }, .{ hx[1], vx[1] }, .{ hx[2], vx[2] }, .{ hx[3], vx[3] } };
}

pub fn expand4(comptime T: type, x: []const T) [4]T {
    return switch (x.len) {
        1 => .{ x[0], x[0], x[0], x[0] },
        2 => .{ x[0], x[1], x[0], x[1] },
        3 => .{ x[0], x[1], x[2], x[1] },
        else => .{ x[0], x[1], x[2], x[3] },
    };
}

fn zeroRadii() [4][2]Numeric {
    return @splat(.{ Numeric.px(0), Numeric.px(0) });
}

fn parseBasicShape(ctx: Ctx, s: *Stream) PE!?v.BasicShapeT(v.specified) {
    const p = s.peek() orelse return null;
    if (p != .function) return null;
    const f = p.function;
    var fs = Stream.init(f.args);
    const eq = std.ascii.eqlIgnoreCase;
    var result: ?v.BasicShapeT(v.specified) = null;
    if (eq(f.name, "inset")) {
        var vals: [4]Numeric = @splat(Numeric.px(0));
        var n: usize = 0;
        while (n < 4) : (n += 1) vals[n] = fs.lengthPercent(ctx.arena) orelse break;
        if (n == 0) return null;
        var radii = zeroRadii();
        if (fs.eatIdent("round")) radii = parseRadii(ctx, &fs) orelse return null;
        result = .{ .inset = .{ .offsets = expand4(Numeric, vals[0..n]), .radii = radii } };
    } else if (eq(f.name, "circle")) {
        var r: v.ShapeRadiusT(v.specified) = .closest_side;
        if (fs.eatIdent("closest-side")) r = .closest_side else if (fs.eatIdent("farthest-side")) r = .farthest_side else if (lpNonNeg(ctx, &fs)) |l| {
            r = .{ .lp = l };
        }
        var at: ?v.PositionT(v.specified) = null;
        if (fs.eatIdent("at")) at = parsePosition(ctx, &fs) orelse return null;
        result = .{ .circle = .{ .r = r, .at = at } };
    } else if (eq(f.name, "ellipse")) {
        var rs: [2]v.ShapeRadiusT(v.specified) = .{ .closest_side, .closest_side };
        var k: usize = 0;
        while (k < 2) : (k += 1) {
            if (fs.eatIdent("closest-side")) rs[k] = .closest_side else if (fs.eatIdent("farthest-side")) rs[k] = .farthest_side else if (lpNonNeg(ctx, &fs)) |l| {
                rs[k] = .{ .lp = l };
            } else break;
        }
        if (k == 1) return null;
        var at: ?v.PositionT(v.specified) = null;
        if (fs.eatIdent("at")) at = parsePosition(ctx, &fs) orelse return null;
        result = .{ .ellipse = .{ .rx = rs[0], .ry = rs[1], .at = at } };
    } else if (eq(f.name, "polygon")) {
        var fill: v.FillRule = .nonzero;
        if (keyword(v.FillRule, &fs)) |fr| {
            fill = fr;
            if (!fs.eatComma()) return null;
        }
        var pts: std.ArrayList([2]Numeric) = .empty;
        while (true) {
            const x = fs.lengthPercent(ctx.arena) orelse return null;
            const y = fs.lengthPercent(ctx.arena) orelse return null;
            try pts.append(ctx.arena, .{ x, y });
            if (!fs.eatComma()) break;
        }
        result = .{ .polygon = .{ .fill = fill, .points = pts.items } };
    } else if (eq(f.name, "path")) {
        var fill: v.FillRule = .nonzero;
        if (keyword(v.FillRule, &fs)) |fr| {
            fill = fr;
            if (!fs.eatComma()) return null;
        }
        const d = fs.string() orelse return null;
        result = .{ .path = .{ .fill = fill, .d = d } };
    } else if (eq(f.name, "rect")) {
        var edges: [4]v.AutoOrLP(v.specified) = @splat(.auto);
        for (0..4) |k| edges[k] = autoOrLPAny(ctx, &fs) orelse return null;
        var radii = zeroRadii();
        if (fs.eatIdent("round")) radii = parseRadii(ctx, &fs) orelse return null;
        result = .{ .rect = .{ .edges = edges, .radii = radii } };
    } else if (eq(f.name, "xywh")) {
        var vals: [4]Numeric = @splat(Numeric.px(0));
        for (0..4) |k| vals[k] = (if (k < 2) fs.lengthPercent(ctx.arena) else lpNonNeg(ctx, &fs)) orelse return null;
        var radii = zeroRadii();
        if (fs.eatIdent("round")) radii = parseRadii(ctx, &fs) orelse return null;
        result = .{ .xywh = .{ .v = vals, .radii = radii } };
    } else return null;
    if (!fs.atEnd()) return null;
    s.i += 1;
    return result;
}

fn autoOrLPAny(ctx: Ctx, s: *Stream) ?v.AutoOrLP(v.specified) {
    if (s.eatIdent("auto")) return .auto;
    if (s.lengthPercent(ctx.arena)) |l| return .{ .lp = l };
    return null;
}

// --- Easing

pub fn parseEasing(ctx: Ctx, s: *Stream) PE!?v.Easing {
    const a = ctx.arena;
    if (keyword(enum { linear, ease, ease_in, ease_out, ease_in_out, step_start, step_end }, s)) |k| return switch (k) {
        .linear => .linear,
        .ease => .ease,
        .ease_in => .ease_in,
        .ease_out => .ease_out,
        .ease_in_out => .ease_in_out,
        .step_start => .step_start,
        .step_end => .step_end,
    };
    if (s.function("cubic-bezier")) |fs| {
        var f = fs;
        var c: [4]f32 = @splat(0);
        for (0..4) |k| {
            if (k > 0 and !f.eatComma()) return null;
            c[k] = @floatCast(f.number(a) orelse return null);
        }
        if (!f.atEnd()) return null;
        if (c[0] < 0 or c[0] > 1 or c[2] < 0 or c[2] > 1) return null;
        return .{ .cubic_bezier = c };
    }
    if (s.function("steps")) |fs| {
        var f = fs;
        const n = f.integer(a) orelse return null;
        var pos: v.StepPosition = .end;
        if (f.eatComma()) pos = keyword(v.StepPosition, &f) orelse return null;
        if (!f.atEnd()) return null;
        if (n < 1 or (pos == .jump_none and n < 2)) return null;
        return .{ .steps = .{ .n = @intCast(@min(n, std.math.maxInt(i32))), .pos = pos } };
    }
    if (s.function("linear")) |fs| {
        var f = fs;
        var pts: std.ArrayList([2]f32) = .empty;
        var inputs: std.ArrayList(?f32) = .empty;
        while (true) {
            const out = f.number(a) orelse return null;
            var in1: ?f32 = null;
            var in2: ?f32 = null;
            if (f.numericOf(a, &.{.percent}, false)) |p| {
                in1 = @floatCast((p.fixed() orelse return null) / 100);
                if (f.numericOf(a, &.{.percent}, false)) |p2| in2 = @floatCast((p2.fixed() orelse return null) / 100);
            }
            try pts.append(a, .{ @floatCast(out), 0 });
            try inputs.append(a, in1);
            if (in2) |x| {
                try pts.append(a, .{ @floatCast(out), 0 });
                try inputs.append(a, x);
            }
            if (!f.eatComma()) break;
        }
        if (!f.atEnd() or pts.items.len < 2) return null;
        // Fill in missing inputs (first 0, last 1, monotonic, interpolate gaps).
        const n = pts.items.len;
        if (inputs.items[0] == null) inputs.items[0] = 0;
        if (inputs.items[n - 1] == null) inputs.items[n - 1] = 1;
        var maxv: f32 = inputs.items[0].?;
        for (inputs.items) |*x| if (x.*) |val| {
            if (val < maxv) x.* = maxv else maxv = val;
        };
        var i: usize = 0;
        while (i < n) {
            if (inputs.items[i] != null) {
                i += 1;
                continue;
            }
            var j = i;
            while (inputs.items[j] == null) j += 1;
            const lo = inputs.items[i - 1].?;
            const hi = inputs.items[j].?;
            for (i..j) |k| inputs.items[k] = lo + (hi - lo) * @as(f32, @floatFromInt(k - i + 1)) / @as(f32, @floatFromInt(j - i + 1));
            i = j;
        }
        for (pts.items, inputs.items) |*p, x| p[1] = x.?;
        return .{ .linear_fn = pts.items };
    }
    return null;
}
