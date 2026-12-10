//! Conservative bounds of display list commands, for damage rectangles: the
//! area (in document coordinates) that drawing a range of commands can
//! touch. Clips are ignored (they only make the area smaller); transforms,
//! blurs, shadows and filters are accounted for.

const std = @import("std");
const dl = @import("display_list.zig");
const Command = dl.Command;
const RectF = dl.RectF;
const Matrix = dl.Matrix;
const geometry = @import("../layout/geometry.zig");
const layout = @import("../layout/layout.zig");
const unit = @import("../layout/unit.zig");

/// The viewport height sticky offsets are computed for (set by the View
/// before hit testing and damage: paintMatrix() has no layout result).
pub var viewport_h: f32 = 0;

/// Changes whenever a scroll offset changes (what was mapped to the canvas
/// with paintMatrix() may have moved).
pub var scroll_epoch: u64 = 0;
const Box = @import("../layout/box.zig").Box;

/// A growing union of rectangles.
pub const Acc = struct {
    x0: f32 = std.math.inf(f32),
    y0: f32 = std.math.inf(f32),
    x1: f32 = -std.math.inf(f32),
    y1: f32 = -std.math.inf(f32),

    pub fn add(a: *Acc, r: RectF) void {
        if (!(r.w > 0 and r.h > 0)) return;
        a.x0 = @min(a.x0, r.x);
        a.y0 = @min(a.y0, r.y);
        a.x1 = @max(a.x1, r.x + r.w);
        a.y1 = @max(a.y1, r.y + r.h);
    }

    pub fn addAcc(a: *Acc, b: Acc) void {
        if (b.empty()) return;
        a.add(b.rect().?);
    }

    pub fn empty(a: Acc) bool {
        return !(a.x1 > a.x0 and a.y1 > a.y0);
    }

    pub fn rect(a: Acc) ?RectF {
        if (a.empty()) return null;
        return .{ .x = a.x0, .y = a.y0, .w = a.x1 - a.x0, .h = a.y1 - a.y0 };
    }
};

fn mul(a: Matrix, b: Matrix) Matrix {
    var r: Matrix = undefined;
    for (0..3) |row| for (0..3) |col| {
        var sum: f32 = 0;
        for (0..3) |k| sum += a[row * 3 + k] * b[k * 3 + col];
        r[row * 3 + col] = sum;
    };
    return r;
}

/// The bounding box of `r` mapped through `m`.
pub fn mapRect(m: Matrix, r: RectF) RectF {
    var acc: Acc = .{};
    var x0: f32 = std.math.inf(f32);
    var y0: f32 = std.math.inf(f32);
    var x1: f32 = -std.math.inf(f32);
    var y1: f32 = -std.math.inf(f32);
    for ([_][2]f32{ .{ r.x, r.y }, .{ r.x + r.w, r.y }, .{ r.x, r.y + r.h }, .{ r.x + r.w, r.y + r.h } }) |p| {
        var w = m[6] * p[0] + m[7] * p[1] + m[8];
        if (@abs(w) < 1e-6) w = 1e-6;
        const x = (m[0] * p[0] + m[1] * p[1] + m[2]) / w;
        const y = (m[3] * p[0] + m[4] * p[1] + m[5]) / w;
        x0 = @min(x0, x);
        y0 = @min(y0, y);
        x1 = @max(x1, x);
        y1 = @max(y1, y);
    }
    acc.add(.{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 });
    return acc.rect() orelse .{ .x = x0, .y = y0, .w = 0, .h = 0 };
}

/// The area one command draws into, in its local coordinates.
pub fn commandRect(c: Command) ?RectF {
    return switch (c) {
        .rect => |r| r.rect,
        .border => |b| b.rect,
        .shadow => |s| blk: {
            if (s.inset) break :blk s.shape.rect;
            // (A blur of standard deviation blur / 2 reaches three of them,
            // and a pixel of antialiasing: what renderers draw.)
            const grow = s.spread + s.blur * 1.5 + 2;
            var acc: Acc = .{};
            acc.add(s.shape.rect);
            const shifted = s.shape.rect.outset(@max(grow, 0));
            acc.add(.{ .x = shifted.x + s.dx, .y = shifted.y + s.dy, .w = shifted.w, .h = shifted.h });
            break :blk acc.rect();
        },
        .text => |t| blk: {
            var w: f32 = 0;
            for (t.advances) |a| w += a;
            // Glyphs reach above the ascent and below the descent a little
            // (accents, italics): a generous box around the em.
            const pad = t.size * 0.5 + t.blur * 1.5;
            const x0 = @min(t.x, t.x + w) - pad;
            break :blk .{ .x = x0, .y = t.baseline - t.size * 1.25 - t.blur * 1.5, .w = @abs(w) + 2 * pad, .h = t.size * 1.75 + t.blur * 3 };
        },
        .line => |l| blk: {
            const pad = @max(l.thickness, 1) * 3;
            break :blk .{ .x = @min(l.x0, l.x1) - pad, .y = l.y - pad, .w = @abs(l.x1 - l.x0) + 2 * pad, .h = 2 * pad };
        },
        .image => |im| if (im.tiling) |t| t.area else im.rect,
        .border_image => |bi| bi.area,
        .gradient => |g| g.tiling.area,
        .video => |vd| vd.rect,
        .marker => |m| m.rect,
        .control => |ct| ct.rect.outset(2),
        .push_clip, .pop_clip, .push_layer, .pop_layer, .push_transform, .pop_transform => null,
    };
}

/// How far a layer's filters spread its contents.
fn filterSpread(layer: anytype) f32 {
    var d: f32 = 0;
    for (layer.filters) |f| {
        switch (f.op) {
            .blur => d += f.amount * 3,
            .drop_shadow => if (f.shadow) |s| {
                d += s.blur * 3 + @max(@abs(s.dx), @abs(s.dy));
            },
            else => {},
        }
    }
    return d;
}

/// The area the commands `cmds` draw into, in document coordinates, when
/// drawn with the transform `start` (null: none) already applied.
pub fn ofCommands(cmds: []const Command, start: ?Matrix) ?RectF {
    var m_stack: [64]Matrix = undefined;
    var depth: usize = 0;
    var m: Matrix = start orelse dl.identity;
    // Layers with filters: the bounds of their contents grow when popped.
    var layer_acc: [32]Acc = undefined;
    var layer_spread: [32]f32 = undefined;
    var ldepth: usize = 0;
    var acc: Acc = .{};
    for (cmds) |c| switch (c) {
        .push_transform => |t| {
            if (depth < m_stack.len) m_stack[depth] = m;
            depth += 1;
            m = mul(m, t.m);
        },
        .pop_transform => {
            if (depth > 0) {
                depth -= 1;
                if (depth < m_stack.len) m = m_stack[depth];
            }
        },
        .push_layer => |l| {
            const spread = filterSpread(l);
            if (ldepth < layer_acc.len) {
                layer_acc[ldepth] = acc;
                layer_spread[ldepth] = spread;
                acc = .{};
            }
            ldepth += 1;
            if (l.backdrop_shape) |bs| acc.add(mapRect(m, bs.rect));
        },
        .pop_layer => {
            if (ldepth > 0) {
                ldepth -= 1;
                if (ldepth < layer_acc.len) {
                    var inner = acc;
                    acc = layer_acc[ldepth];
                    if (inner.rect()) |r| {
                        const sp = layer_spread[ldepth];
                        inner = .{};
                        inner.add(if (sp > 0) r.outset(sp) else r);
                    }
                    acc.addAcc(inner);
                }
            }
        },
        else => if (commandRect(c)) |r| acc.add(mapRect(m, r)),
    };
    // Unbalanced layers (a range starting inside one): their spread.
    while (ldepth > 0) {
        ldepth -= 1;
        if (ldepth < layer_acc.len) {
            var inner = acc;
            acc = layer_acc[ldepth];
            if (inner.rect()) |r| {
                inner = .{};
                inner.add(r.outset(layer_spread[ldepth]));
            }
            acc.addAcc(inner);
        }
    }
    return acc.rect();
}

/// The transform the commands painted for `b` start under, from the canvas
/// (the viewport): its ancestors' transforms and the scroll translations of
/// the scroll containers it is in (the viewport's included, unless it is
/// fixed to the viewport), then its own transform when `own` and its own
/// scroll translation (its content) when `own_scroll`. As the painter
/// nests them.
/// The offset of a box with position: sticky (painted as laid out: for its
/// scroll container at offset 0) for the current scroll offset of its
/// nearest scroll container (the viewport: `vw` x `vh`). Positions are
/// resolved (as when painting).
pub fn stickyShift(b: *const Box, vw: f32, vh: f32) [2]f32 {
    _ = vw;
    const s = b.style;
    const p = b.parent orelse return .{ 0, 0 };
    // The scrollport: top and height (document coordinates), and offset.
    var port_top: f32 = 0;
    var port_h: f32 = vh;
    var sy: f32 = 0;
    var c: ?*const Box = p;
    while (c) |x| : (c = x.parent) {
        if (x.parent == null) {
            if (x.node) |n| if (n.asElementConst()) |e| {
                sy = e.scroll_y;
            };
            break;
        }
        if (dl.geometry.isScrollContainer(x)) {
            port_top = unit.toPx(x.abs_y + x.border.top);
            port_h = unit.toPx(x.height - x.border.top - x.border.bottom);
            if (x.node) |n| if (n.asElementConst()) |e| {
                sy = e.scroll_y;
            };
            break;
        }
    }
    // At scroll offset 0 the layout's own sticky offset (rel_y) already
    // applies for the viewport: recomputed here for any offset.
    if (sy == 0 and port_top == 0) return .{ 0, 0 };
    const rel = unit.toPx(b.rel_y);
    const top0 = unit.toPx(b.abs_y) - rel;
    const h = unit.toPx(b.height);
    var dy: f32 = 0;
    const ph = unit.fromPx(port_h);
    if (layout.resolveHeight(s.top, ph)) |t| {
        const visible = top0 - port_top - sy;
        if (visible < unit.toPx(t)) dy = unit.toPx(t) - visible;
    } else if (layout.resolveHeight(s.bottom, ph)) |bt| {
        const limit = port_top + sy + port_h - unit.toPx(bt);
        if (top0 + h > limit) dy = limit - (top0 + h);
    }
    if (dy != 0) {
        // Inside the parent's content box.
        const p_top = unit.toPx(p.abs_y + p.border.top + p.padding.top);
        const p_bottom = unit.toPx(p.abs_y + p.height - p.border.bottom - p.padding.bottom);
        if (dy > 0) dy = @max(0, @min(dy, p_bottom - (top0 + h + unit.toPx(b.margin.bottom))));
        if (dy < 0) dy = @min(0, @max(dy, p_top - (top0 - unit.toPx(b.margin.top))));
    }
    return .{ 0, dy - rel };
}

pub fn paintMatrix(b: *const Box, own: bool, own_scroll: bool) Matrix {
    // The containing block chain (whose scroll containers move `b`).
    var cbs: [128]*const Box = undefined;
    var ncb: usize = 0;
    var fixed = false;
    var x: ?*const Box = b;
    while (x) |cb| {
        if (cb.style.position == .fixed and cb.kind != .text and cb.kind != .marker and dl.geometry.clipParent(@constCast(cb)) == null) fixed = true;
        const next = dl.geometry.clipParent(@constCast(cb));
        if (next) |nx| if (ncb < cbs.len) {
            cbs[ncb] = nx;
            ncb += 1;
        };
        x = next;
    }
    // The box chain, from the root.
    var chain: [256]*const Box = undefined;
    var n: usize = 0;
    x = b;
    while (x) |a| : (x = a.parent) if (n < chain.len) {
        chain[n] = a;
        n += 1;
    };
    var m: Matrix = dl.identity;
    const root = chain[n - 1];
    if (!fixed) if (root.node) |rn| if (rn.asElementConst()) |re| {
        m = mul(m, dl.translation(-re.scroll_x, -re.scroll_y));
    };
    var i = n;
    while (i > 0) {
        i -= 1;
        const a = chain[i];
        const is_b = a == b;
        if (a.style.position == .sticky and a.parent != null and a.kind != .text and a.kind != .marker and (!is_b or own)) {
            const sh = stickyShift(a, 0, viewport_h);
            if (sh[1] != 0 or sh[0] != 0) m = mul(m, dl.translation(sh[0], sh[1]));
        }
        if (!is_b or own) if (geometry.boxTransform(a)) |t| {
            var tm: Matrix = undefined;
            for (0..9) |k| tm[k] = @floatCast(t[k]);
            m = mul(m, tm);
        };
        const scrolls_b = if (is_b) own_scroll else std.mem.indexOfScalar(*const Box, cbs[0..ncb], a) != null;
        if (scrolls_b and dl.geometry.isScrollContainer(a)) if (a.node) |an| if (an.asElementConst()) |ae| {
            m = mul(m, dl.translation(-ae.scroll_x, -ae.scroll_y));
        };
    }
    return m;
}

/// The transform a run of the display list is painted with: its stacking
/// context's, then the scroll translations of the clips pushed for it.
pub fn runMatrix(run: dl.Run) Matrix {
    var m = paintMatrix(run.sc, true, false);
    var dx: f32 = 0;
    var dy: f32 = 0;
    for (run.clips) |cb| if (dl.geometry.isScrollContainer(cb)) if (cb.node) |cn| if (cn.asElementConst()) |ce| {
        dx -= ce.scroll_x;
        dy -= ce.scroll_y;
    };
    if (dx != 0 or dy != 0) m = mul(m, dl.translation(dx, dy));
    return m;
}

/// The transform a unit (a box painted as a whole) starts under.
pub fn unitMatrix(u: *const Box) Matrix {
    return paintMatrix(u, false, false);
}

test "bounds of a transformed rect" {
    const cmds = [_]Command{
        .{ .push_transform = .{ .m = .{ 1, 0, 10, 0, 1, 20, 0, 0, 1 } } },
        .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 5, .h = 5 }, .color = .{ .r = 0, .g = 0, .b = 0, .a = 255 } } },
        .pop_transform,
        .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .color = .{ .r = 0, .g = 0, .b = 0, .a = 255 } } },
    };
    const r = ofCommands(&cmds, null).?;
    try std.testing.expectEqual(@as(f32, 0), r.x);
    try std.testing.expectEqual(@as(f32, 0), r.y);
    try std.testing.expectEqual(@as(f32, 15), r.w);
    try std.testing.expectEqual(@as(f32, 25), r.h);
}
