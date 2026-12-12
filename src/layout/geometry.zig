//! Geometry queries on a laid-out document, equivalent to the DOM's
//! `Element.getClientRects()` and per-line text fragments of text nodes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const unit = @import("unit.zig");
const LU = unit.LU;
const Rect = unit.Rect;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const layout = @import("layout.zig");
const inline_mod = @import("inline.zig");
const Fragment = inline_mod.Fragment;
const serialize = @import("../style/serialize.zig");

/// A 3x3 projective matrix (row-major) in absolute (document) coordinates.
pub const Matrix = [9]f64;

fn mul3(a: Matrix, b: Matrix) Matrix {
    var r: Matrix = @splat(0);
    for (0..3) |row| for (0..3) |col| {
        var sum: f64 = 0;
        for (0..3) |k| sum += a[row * 3 + k] * b[k * 3 + col];
        r[row * 3 + col] = sum;
    };
    return r;
}

fn posOffset(c: anytype, size: f32) f32 {
    const off = c.offset.resolve(size);
    return switch (c.edge) {
        .right, .bottom => size - off,
        else => off,
    };
}

/// A column-major 4x4 matrix.
const Matrix4 = [16]f64;

fn mul4(a: Matrix4, b: Matrix4) Matrix4 {
    var r: Matrix4 = @splat(0);
    for (0..4) |col| for (0..4) |row| {
        var sum: f64 = 0;
        for (0..4) |k| sum += a[k * 4 + row] * b[col * 4 + k];
        r[col * 4 + row] = sum;
    };
    return r;
}

fn translate4(x: f64, y: f64) Matrix4 {
    return .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, x, y, 0, 1 };
}

/// Projects a 4x4 transform to the z = 0 plane (rows/columns x, y, w).
fn project(m: Matrix4) Matrix {
    return .{ m[0], m[4], m[12], m[1], m[5], m[13], m[3], m[7], m[15] };
}

pub fn invert3(m: Matrix) ?Matrix {
    const a = m[0];
    const b = m[1];
    const c = m[2];
    const d = m[3];
    const e = m[4];
    const f = m[5];
    const g = m[6];
    const h = m[7];
    const i = m[8];
    // Cofactors of the first row.
    const cof0 = e * i - f * h;
    const cof1 = -(d * i - f * g);
    const cof2 = d * h - e * g;
    const det = a * cof0 + b * cof1 + c * cof2;
    if (@abs(det) < 1e-12) return null;
    const k = 1 / det;
    return .{
        cof0 * k, -(b * i - c * h) * k, (b * f - c * e) * k,
        cof1 * k, (a * i - c * g) * k,  -(a * f - c * d) * k,
        cof2 * k, -(a * h - b * g) * k, (a * e - b * d) * k,
    };
}

/// The reference box of a transform (transform-box) in absolute px:
/// content-box / fill-box use the content box, others the border box.
fn referenceBox(b: *const Box) [4]f64 {
    var y = b.abs_y;
    var h = b.height;
    if (b.kind == .table) {
        y += b.ext().table_grid_top;
        h = b.ext().table_grid_height;
    }
    var r = [4]f64{ unit.toPx(b.abs_x), unit.toPx(y), unit.toPx(b.width), unit.toPx(h) };
    switch (b.style.rare.transform_box) {
        .content_box, .fill_box => {
            const l: f64 = unit.toPx(b.border.left + b.padding.left);
            const t: f64 = unit.toPx(b.border.top + b.padding.top);
            r[0] += l;
            r[1] += t;
            r[2] -= l + unit.toPx(b.border.right + b.padding.right);
            r[3] -= t + unit.toPx(b.border.bottom + b.padding.bottom);
        },
        .border_box, .stroke_box, .view_box => {},
    }
    return r;
}

fn hasOwnTransform(b: *const Box) bool {
    if (b.kind == .text or b.kind == .inline_box or b.kind == .marker) return false;
    return b.style.hasTransform();
}

/// The box's own 3D transform in absolute coordinates: T(origin) M
/// T(-origin), with the parent's perspective (around its
/// perspective-origin) applied. Null without a transform.
fn local4(b: *const Box) ?Matrix4 {
    if (!hasOwnTransform(b)) return null;
    const s = b.style;
    const rb = referenceBox(b);
    const rw: f32 = @floatCast(rb[2]);
    const rh: f32 = @floatCast(rb[3]);
    const full: Matrix4 = serialize.transformMatrix(s, rw, rh);
    const ox = rb[0] + s.rare.transform_origin.x.resolve(rw);
    const oy = rb[1] + s.rare.transform_origin.y.resolve(rh);
    var result = mul4(translate4(ox, oy), mul4(full, translate4(-ox, -oy)));
    if (b.parent) |par| if (par.style.rare.perspective) |d| if (d > 0) {
        const pw = unit.toPx(par.width);
        const ph = unit.toPx(par.height);
        const px: f64 = @as(f64, unit.toPx(par.abs_x)) + posOffset(par.style.rare.perspective_origin[0], pw);
        const py: f64 = @as(f64, unit.toPx(par.abs_y)) + posOffset(par.style.rare.perspective_origin[1], ph);
        const persp: Matrix4 = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, -1.0 / @as(f64, @max(d, 1)), 0, 0, 0, 1 };
        result = mul4(translate4(px, py), mul4(persp, mul4(translate4(-px, -py), result)));
    };
    return result;
}

/// Whether `b` is inside a 3D rendering context of its parent
/// (transform-style: preserve-3d on the parent).
fn in3dContext(b: *const Box) bool {
    const par = b.parent orelse return false;
    return par.style.rare.transform_style == .preserve_3d and par.kind != .inline_box;
}

/// The accumulated 3D transform of a box within its 3D rendering context
/// (up to and including the context root), or null if none applies.
fn accumulated4(b: *const Box) ?Matrix4 {
    const own = local4(b);
    if (!in3dContext(b)) return own;
    const up = accumulated4(b.parent.?);
    if (up) |u| return if (own) |o| mul4(u, o) else u;
    return own;
}

/// The 2D (projective) transform to apply when painting `b`, relative to
/// the transform already applied for its parent.
pub fn boxTransform(b: *const Box) ?Matrix {
    if (in3dContext(b)) {
        const acc = accumulated4(b) orelse return null;
        if (!hasOwnTransform(b)) return null;
        const mine = project(acc);
        const parent_acc = accumulated4(b.parent.?) orelse return mine;
        const inv = invert3(project(parent_acc)) orelse return mine;
        return mul3(inv, mine);
    }
    const l = local4(b) orelse return null;
    return project(l);
}

/// The box faces away from the viewer (for backface-visibility: hidden).
pub fn facesBackwards(b: *const Box) bool {
    const acc = accumulated4(b) orelse return false;
    // The z component of the transformed normal (0, 0, 1): the determinant
    // of the projected linear part.
    const m = project(acc);
    return m[0] * m[4] - m[1] * m[3] < 0;
}

/// Bounding box of a rect mapped through a matrix.
fn mapRectBy(m: Matrix, r: Rect) Rect {
    const x0: f64 = unit.toPx(r.x);
    const y0: f64 = unit.toPx(r.y);
    const x1: f64 = x0 + unit.toPx(r.w);
    const y1: f64 = y0 + unit.toPx(r.h);
    var minx: f64 = std.math.floatMax(f64);
    var miny: f64 = std.math.floatMax(f64);
    var maxx: f64 = -std.math.floatMax(f64);
    var maxy: f64 = -std.math.floatMax(f64);
    for ([_][2]f64{ .{ x0, y0 }, .{ x1, y0 }, .{ x0, y1 }, .{ x1, y1 } }) |p| {
        var w = m[6] * p[0] + m[7] * p[1] + m[8];
        if (@abs(w) < 1e-9) w = 1e-9;
        const x = (m[0] * p[0] + m[1] * p[1] + m[2]) / w;
        const y = (m[3] * p[0] + m[4] * p[1] + m[5]) / w;
        minx = @min(minx, x);
        miny = @min(miny, y);
        maxx = @max(maxx, x);
        maxy = @max(maxy, y);
    }
    const f = struct {
        fn f(x: f64) LU {
            return unit.fromPxRound(@floatCast(x));
        }
    }.f;
    return .{ .x = f(minx), .y = f(miny), .w = f(maxx) - f(minx), .h = f(maxy) - f(miny) };
}

/// The total 2D transform applying to content of `start` (its own
/// transform and its ancestors'), or null if none.
fn totalTransform(start: ?*const Box) ?Matrix {
    var total: ?Matrix = null;
    var x = start;
    while (x) |b| {
        var m: ?Matrix = null;
        var next = b.parent;
        if (in3dContext(b)) {
            // The accumulated matrix covers the 3D context up to its root.
            if (accumulated4(b)) |acc| m = project(acc);
            var root = b.parent.?;
            while (in3dContext(root)) root = root.parent.?;
            next = root.parent;
        } else if (local4(b)) |l| m = project(l);
        if (m) |mm| total = if (total) |t| mul3(mm, t) else mm;
        x = next;
    }
    return total;
}

/// Applies the transforms of `start` and its ancestors to an absolute rect.
fn mapThroughTransforms(start: ?*const Box, r: Rect) Rect {
    const m = totalTransform(start) orelse return r;
    return mapRectBy(m, r);
}

pub const TextFragment = struct {
    /// UTF-16 offsets in the text node.
    start: u32,
    end: u32,
    rect: Rect,
};

/// The block container whose inline layout contains `b`.
fn ifcContainer(b: *Box) ?*Box {
    var p = b.parent;
    while (p) |x| : (p = x.parent) {
        if (x.ifc != null) return x;
        if (x.kind != .inline_box) return if (x.ifc != null) x else null;
    }
    return null;
}

fn absRect(container: *Box, r: Rect) Rect {
    return r.translate(container.abs_x, container.abs_y);
}

pub fn boxRect(b: *Box) Rect {
    return .{ .x = b.abs_x, .y = b.abs_y, .w = b.width, .h = b.height };
}

/// Text fragments of a DOM text node (one per line it occupies).
pub fn textFragments(res: *const layout.LayoutResult, node: *Node, out: *std.ArrayList(TextFragment), gpa: Allocator) !void {
    layout.resolvePositions(res);
    // An option's text is displayed through its UA shadow tree; the text node
    // itself has no client rects.
    if (node.parent) |p| if (p.asElement()) |pe| if (pe.tag == .option) return;
    const principal = res.boxes.get(node) orelse return;
    // A ::first-letter splits the text over two boxes, possibly in
    // different formatting contexts (a floated first letter).
    var boxes: [2]*Box = .{ principal, principal };
    var n_boxes: usize = 1;
    if (principal.parent) |p| if (p.is_first_letter) {
        if (p.next_sibling) |rest| if (rest.kind == .text and rest.node == node) {
            boxes[1] = rest;
            n_boxes = 2;
        };
    };
    if (principal.prev_sibling) |prev| if (prev.is_first_letter) {
        if (prev.first_child) |fl| if (fl.node == node) {
            boxes[0] = fl;
            boxes[1] = principal;
            n_boxes = 2;
        };
    };
    var last_container: ?*Box = null;
    for (boxes[0..n_boxes]) |b| {
        const container = ifcContainer(b) orelse continue;
        if (container == last_container) continue;
        last_container = container;
        try textFragmentsIn(container, b, node, out, gpa);
    }
}

fn textFragmentsIn(container: *Box, b: *Box, node: *Node, out: *std.ArrayList(TextFragment), gpa: Allocator) !void {
    if (!isRendered(container)) return;
    const ifc = container.ifc.?;
    const tm = totalTransform(b.parent);
    const vertical = blk: {
        var p: ?*Box = b.parent;
        while (p) |x| : (p = x.parent) if (x.wm_root != .horizontal_tb) break :blk true;
        break :blk false;
    };
    for (ifc.fragments) |f| {
        if (f.kind != .text or (f.box != b and f.box.node != node)) continue;
        if (f.dom_end <= f.dom_start or f.rect.w == 0) continue;
        const abs = absRect(container, f.rect);
        if (tm) |m| {
            // Under a transform each character maps separately (like the
            // per-character client rects of the reference).
            var xf: f32 = unit.toPx(abs.x);
            chars: for (f.text, 0..) |_, k| {
                const advf: f32 = if (k < f.advances.len) f.advances[k] else 0;
                defer xf += advf;
                if (advf == 0) continue :chars;
                const off: u32 = f.dom_start + @as(u32, @intCast(k));
                const x0: LU = unit.fromPx(xf);
                // In vertical text Blink reports a collapsed space ending
                // the previous line as an empty rect at the start of the next.
                if (k == 0 and vertical and off > 0 and (out.items.len == 0 or out.items[out.items.len - 1].end < off)) {
                    const data = node.textData();
                    if (off - 1 < data.len and (data[off - 1] == ' ' or data[off - 1] == 10)) {
                        try addMerged(out, gpa, off - 1, off, mapRectBy(m, .{ .x = x0, .y = abs.y, .w = 0, .h = abs.h }));
                    }
                }
                // The enclosing layout-unit rect of the character.
                const x1: LU = unit.fromPxCeil(xf + advf);
                try addMerged(out, gpa, off, off + 1, mapRectBy(m, .{ .x = x0, .y = abs.y, .w = x1 - x0, .h = abs.h }));
            }
            // ... and a collapsed space ending the text node as an empty
            // rect at the end of its line.
            if (vertical) {
                const data = node.textData();
                const e = f.dom_end;
                if (e + 1 == data.len and (data[e] == ' ' or data[e] == 10)) {
                    const xe: LU = unit.fromPx(xf);
                    try addMerged(out, gpa, e, e + 1, mapRectBy(m, .{ .x = xe, .y = abs.y, .w = 0, .h = abs.h }));
                }
            }
            continue;
        }
        if (f.reversed) {
            // Right-to-left text: one rect per character, in logical order
            // (they don't merge, like the reference extraction's).
            const n = f.text.len;
            var j: usize = 0;
            chars: while (j < n) : (j += 1) {
                const vi = n - 1 - j;
                var x0: f32 = 0;
                for (f.advances[0..vi]) |a| x0 += a;
                const adv = f.advances[vi];
                if (adv == 0) continue :chars;
                const off: u32 = f.dom_start + @as(u32, @intCast(j));
                try addMerged(out, gpa, off, off + 1, .{ .x = abs.x + unit.fromPx(x0), .y = abs.y, .w = unit.fromPx(adv), .h = abs.h });
            }
            continue;
        }
        try addMerged(out, gpa, f.dom_start, f.dom_end, abs);
    }
}

/// Appends a text rect, merging it into the previous one like the reference
/// extraction does (per-character rects grouped while on the same y and
/// continuing rightwards).
fn addMerged(out: *std.ArrayList(TextFragment), gpa: Allocator, start: u32, end: u32, r: Rect) !void {
    if (out.items.len > 0) {
        const last = &out.items[out.items.len - 1];
        if (@abs(last.rect.y - r.y) <= 0 and r.x >= last.rect.x and last.end <= start) {
            const right = @max(last.rect.x + last.rect.w, r.x + r.w);
            last.rect.w = right - last.rect.x;
            last.rect.h = @max(last.rect.h, r.h);
            last.end = end;
            return;
        }
    }
    try out.append(gpa, .{ .start = start, .end = end, .rect = r });
}

fn isRendered(b: *Box) bool {
    var p: ?*Box = b;
    while (p) |x| : (p = x.parent) {
        if (!x.laid_out and x.parent != null and x.kind != .inline_box and x.kind != .text) return false;
    }
    return true;
}

/// Client rects of a DOM element.
pub fn elementRects(res: *const layout.LayoutResult, node: *Node, out: *std.ArrayList(Rect), gpa: Allocator) !void {
    layout.resolvePositions(res);
    const b = res.boxes.get(node) orelse return;
    const first = out.items.len;
    try boxRects(b, out, gpa);
    // Transforms of the box and its ancestors.
    const start: ?*const Box = if (b.kind == .inline_box or b.kind == .line_break) b.parent else b;
    for (out.items[first..]) |*r| r.* = mapThroughTransforms(start, r.*);
}

fn boxRects(b: *Box, out: *std.ArrayList(Rect), gpa: Allocator) Allocator.Error!void {
    switch (b.kind) {
        .inline_box, .line_break => {
            const container = ifcContainer(b) orelse return;
            const ifc = container.ifc.?;
            if (b.kind == .line_break) {
                for (ifc.fragments) |f| {
                    if (f.box == b and f.kind == .line_break) try out.append(gpa, absRect(container, f.rect));
                }
                return;
            }
            if (!inline_mod.needsBoxFragment(b)) {
                // Culled inline: rects of its descendants in order.
                var list: std.ArrayList(OrderedRect) = .empty;
                defer list.deinit(gpa);
                for (ifc.fragments, 0..) |f, idx| {
                    if (!representsWithin(f, b)) continue;
                    try list.append(gpa, .{ .line = f.line, .order = f.order, .idx = idx, .rect = absRect(container, f.rect) });
                }
                std.mem.sort(OrderedRect, list.items, {}, OrderedRect.lessThan);
                for (list.items) |r| try out.append(gpa, r.rect);
                if (list.items.len > 0) return;
                // An empty culled inline reports its own (zero-width) box.
            }
            for (ifc.fragments) |f| {
                if (f.box == b and f.kind == .inline_box) try out.append(gpa, absRect(container, f.rect));
            }
        },
        .text, .word_break, .marker => {},
        .block_flow, .replaced, .control, .table, .table_section, .table_row, .table_cell, .table_caption, .table_column_group, .table_column => {
            if (!b.laid_out) return;
            if (b.parent != null and !isRendered(b)) return;
            try out.append(gpa, boxRect(b));
        },
    }
}

const OrderedRect = struct {
    line: u32,
    order: u32,
    idx: usize,
    rect: Rect,
    fn lessThan(_: void, a: OrderedRect, b: OrderedRect) bool {
        if (a.line != b.line) return a.line < b.line;
        if (a.order != b.order) return a.order < b.order;
        return a.idx < b.idx;
    }
};

/// Whether fragment `f` stands for (part of) a descendant of the culled inline `b`.
fn representsWithin(f: Fragment, b: *Box) bool {
    // A culled inline still reports its fragments on empty lines.
    if (f.box == b) return f.kind == .inline_box and f.rect.h == 0 and (f.has_start or f.has_end);
    // f.box must be a descendant of b with only culled inline boxes between.
    var p = f.box.parent;
    var found = false;
    while (p) |x| : (p = x.parent) {
        if (x == b) {
            found = true;
            break;
        }
        if (x.kind == .inline_box and inline_mod.needsBoxFragment(x)) return false;
    }
    if (!found) return false;
    return switch (f.kind) {
        .text => f.rect.w > 0 and f.dom_end > f.dom_start,
        // Empty generated content (::before / ::after) still has a
        // zero-width rect.
        .inline_box => !f.culled or (f.box.anonymous and f.rect.w == 0),
        .atomic, .line_break => true,
        .marker => false,
    };
}
