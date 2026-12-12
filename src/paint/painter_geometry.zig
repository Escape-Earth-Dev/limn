//! The painter's geometry: boxes' rects and radii, overflow clips,
//! transforms, filters and clip-path shapes.

const v = @import("../css/values.zig");
const ComputedStyle = @import("../style/computed.zig").ComputedStyle;
const unit = @import("../layout/unit.zig");
const box_mod = @import("../layout/box.zig");
const Box = box_mod.Box;
const dl = @import("display_list.zig");
const painter = @import("painter.zig");
const ClipShape = dl.ClipShape;
const FilterOp = dl.FilterOp;
const Matrix = dl.Matrix;
const Painter = painter.Painter;
const RRect = dl.RRect;
const Radii = dl.Radii;
const RectF = dl.RectF;
const identity = dl.identity;
const no_radii = dl.no_radii;

// ------------------------------------------------------------------
// Geometry helpers

pub fn borderRect(b: *Box) RectF {
    var y = b.abs_y;
    var h = b.height;
    if (b.kind == .table) {
        y += b.ext().table_grid_top;
        h = b.ext().table_grid_height;
    }
    return RectF.fromLU(b.abs_x, y, b.width, h);
}

pub fn borderRRect(b: *Box) RRect {
    const r = borderRect(b);
    return .{ .rect = r, .radii = outerRadii(b.style, r.w, r.h) };
}

pub fn outerRadii(s: *const ComputedStyle, w: f32, h: f32) Radii {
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

pub fn insetRRect(o: RRect, t: f32, rt: f32, b: f32, l: f32) RRect {
    return .{ .rect = o.rect.inset(t, rt, b, l), .radii = insetRadii(o.radii, t, rt, b, l) };
}

pub fn paddingRRect(b: *Box) RRect {
    return insetRRect(borderRRect(b), unit.toPx(b.border.top), unit.toPx(b.border.right), unit.toPx(b.border.bottom), unit.toPx(b.border.left));
}

pub fn contentRRect(b: *Box) RRect {
    return insetRRect(
        borderRRect(b),
        unit.toPx(b.border.top + b.padding.top),
        unit.toPx(b.border.right + b.padding.right),
        unit.toPx(b.border.bottom + b.padding.bottom),
        unit.toPx(b.border.left + b.padding.left),
    );
}

pub fn boxRRect(b: *Box, edge: v.BoxEdge) RRect {
    return switch (edge) {
        .padding_box => paddingRRect(b),
        .content_box => contentRRect(b),
        .margin_box => .{ .rect = borderRect(b).inset(-unit.toPx(b.margin.top), -unit.toPx(b.margin.right), -unit.toPx(b.margin.bottom), -unit.toPx(b.margin.left)) },
        .border_box, .text, .border_area, .fill_box, .stroke_box, .view_box, .no_clip => borderRRect(b),
    };
}

/// The overflow clip of a box: its padding box (with inner radii), or
/// for overflow: clip the overflow-clip-margin box; unbounded along
/// visible axes.
pub fn overflowClipRect(b: *Box) RRect {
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

pub fn isDescendantOrSelf(b: *Box, anc: *Box) bool {
    var x: ?*Box = b;
    while (x) |a| : (x = a.parent) if (a == anc) return true;
    return false;
}

pub fn transformMatrix(b: *Box) Matrix {
    if (@import("../layout/geometry.zig").boxTransform(b)) |m| {
        var out: Matrix = @splat(0);
        for (0..9) |k| out[k] = @floatCast(m[k]);
        return out;
    }
    return identity;
}

pub fn filters(p: *Painter, list: []const v.FilterFnT(v.computed)) ![]const FilterOp {
    if (list.len == 0) return &.{};
    const out = try p.arena.alloc(FilterOp, list.len);
    for (list, 0..) |f, i| {
        out[i] = .{ .op = f.op, .amount = f.amount };
        if (f.shadow) |sh| out[i].shadow = .{ .dx = sh.x, .dy = sh.y, .blur = sh.blur, .color = sh.color.toRgba() };
    }
    return out;
}

pub fn clipPathShape(p: *Painter, b: *Box) !?ClipShape {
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
            var radii: Radii = @splat(.{ 0, 0 });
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
            var radii: Radii = @splat(.{ 0, 0 });
            for (x.radii, 0..) |c, k| radii[k] = .{ c[0].resolve(rect.w), c[1].resolve(rect.h) };
            return .{ .rrect = .{ .rect = rect, .radii = radii } };
        },
        .rect => |x| {
            const top = if (x.edges[0] == .lp) x.edges[0].lp.resolve(r.h) else 0;
            const rgt = if (x.edges[1] == .lp) x.edges[1].lp.resolve(r.w) else r.w;
            const bot = if (x.edges[2] == .lp) x.edges[2].lp.resolve(r.h) else r.h;
            const lft = if (x.edges[3] == .lp) x.edges[3].lp.resolve(r.w) else 0;
            const rect: RectF = .{ .x = r.x + lft, .y = r.y + top, .w = @max(0, rgt - lft), .h = @max(0, bot - top) };
            var radii: Radii = @splat(.{ 0, 0 });
            for (x.radii, 0..) |c, k| radii[k] = .{ c[0].resolve(rect.w), c[1].resolve(rect.h) };
            return .{ .rrect = .{ .rect = rect, .radii = radii } };
        },
        .path => |path| {
            const pts = try @import("svgpath.zig").flatten(p.arena, path.d, r.x, r.y);
            return .{ .polygon = .{ .points = pts, .evenodd = path.fill == .evenodd } };
        },
    }
}

pub fn posPoint(pos: ?v.PositionT(v.computed), r: RectF) [2]f32 {
    const pp = pos orelse return .{ r.x + r.w / 2, r.y + r.h / 2 };
    return .{ r.x + posOffset(pp.x, r.w, 0), r.y + posOffset(pp.y, r.h, 0) };
}

/// Resolves a position component within a range of `size`, for an
/// object of size `obj` (background-position semantics).
pub fn posOffset(c: v.PosComponentT(v.computed), size: f32, obj: f32) f32 {
    const free = size - obj;
    const off = c.offset.resolve(free);
    return switch (c.edge) {
        .right, .bottom => free - off,
        .left, .center, .top => off,
    };
}
