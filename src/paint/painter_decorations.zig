//! The painter's box decorations: backgrounds, borders, shadows, masks,
//! gradients, outlines and the canvas.

const std = @import("std");
const control_layout = @import("../layout/control.zig");
const Allocator = std.mem.Allocator;
const v = @import("../css/values.zig");
const Color = v.Color;
const numeric = @import("../css/numeric.zig");
const ComputedStyle = @import("../style/computed.zig").ComputedStyle;
const unit = @import("../layout/unit.zig");
const LU = unit.LU;
const box_mod = @import("../layout/box.zig");
const Box = box_mod.Box;
const inline_mod = @import("../layout/inline.zig");
const selector = @import("../css/selector.zig");
const dl = @import("display_list.zig");
const painter = @import("painter.zig");
const painter_geometry = @import("painter_geometry.zig");
const painter_content = @import("painter_content.zig");
const BorderSide = dl.BorderSide;
const Gradient = dl.Gradient;
const GradientStop = dl.GradientStop;
const MaskLayer = dl.MaskLayer;
const Painter = painter.Painter;
const RRect = dl.RRect;
const Radii = dl.Radii;
const RectF = dl.RectF;
const TiledLayer = dl.TiledLayer;
const Tiling = dl.Tiling;
const backgroundBehind = painter_content.backgroundBehind;
const blendOverWhite = painter_content.blendOverWhite;
const borderRRect = painter_geometry.borderRRect;
const borderRect = painter_geometry.borderRect;
const boxRRect = painter_geometry.boxRRect;
const cbParent = Painter.cbParent;
const insetRRect = painter_geometry.insetRRect;
const no_tiling = dl.no_tiling;
const outerRadii = painter_geometry.outerRadii;
const posOffset = painter_geometry.posOffset;
const posPoint = painter_geometry.posPoint;

// ------------------------------------------------------------------
// Box decorations

pub fn visible(b: *const Box) bool {
    return b.style.visibility == .visible;
}

/// Background, shadows and border of a box (and native control looks).
pub fn paintDecorationsRaw(p: *Painter, b: *Box) Allocator.Error!void {
    if (!b.laid_out) return;
    if (!visible(b)) return;
    if (b.kind == .control) return p.paintControl(b);
    if (b.isTag(.button) and b.style.appearance != .none and !control_layout.isStyledControl(b.style, .push_button)) {
        // Native button appearance replaces the CSS background and border, unless the author
        // changed them.
        const disabled = selector.isDisabledFormControl(b.node.?);
        p.current_dark = b.style.dark;
        defer p.current_dark = false;
        try p.add(.{ .control = .{ .kind = .button, .rect = borderRect(b), .disabled = disabled } });
        return;
    }
    if (b.kind == .table_section or b.kind == .table_row or b.kind == .table_column or b.kind == .table_column_group) {
        const rect = RectF.fromLU(b.abs_x, b.abs_y, b.width, b.height);
        try p.paintBackground(b, b.style, .{ .rect = rect }, rect);
        return;
    }
    const s = b.style;
    const bb = borderRRect(b);
    try p.paintShadows(b, bb, false);
    if (p.canvas_source != b) try p.paintBackground(b, s, bb, bb.rect);
    try p.paintShadows(b, bb, true);
    if (b.isTag(.hr) and s.border_top_style == .inset and s.border_bottom_style == .inset) {
        // Chromium paints the default inset rule with fixed shades.
        const dark: Color = .rgb(154, 154, 154);
        const light: Color = .rgb(238, 238, 238);
        try p.add(.{ .border = .{
            .rect = bb.rect,
            .radii = bb.radii,
            .sides = .{
                .{ .width = unit.toPx(b.border.top), .style = .solid, .color = dark },
                .{ .width = unit.toPx(b.border.right), .style = .solid, .color = light },
                .{ .width = unit.toPx(b.border.bottom), .style = .solid, .color = light },
                .{ .width = unit.toPx(b.border.left), .style = .solid, .color = dark },
            },
        } });
        return;
    }
    try p.paintColumnRules(b);
    var rect = bb.rect;
    if (b.fieldset_border_offset != 0) {
        const off = unit.toPx(b.fieldset_border_offset);
        rect.y += off;
        rect.h -= off;
    }
    try p.paintBorder(b, rect, bb.radii, true, true);
}

/// Column rules between the columns of a multi-column container.
pub fn paintColumnRules(p: *Painter, b: *Box) !void {
    const mc = b.ext().multicol orelse return;
    const s = b.style;
    if (!s.column_rule_style.isVisible() or s.column_rule_width <= 0) return;
    const rw = s.column_rule_width;
    const col = s.column_rule_color.toRgba();
    const cx = unit.toPx(b.abs_x + b.border.left + b.padding.left);
    const cy = unit.toPx(b.abs_y + b.border.top + b.padding.top);
    const w = unit.toPx(mc.width);
    const gap = unit.toPx(mc.gap);
    for (mc.segments) |seg| {
        var k: u32 = 1;
        while (k < seg.used) : (k += 1) {
            const fk: f32 = @floatFromInt(k);
            const x = cx + fk * w + (fk - 1) * gap + gap / 2 - rw / 2;
            const rect: RectF = .{ .x = x, .y = cy + unit.toPx(seg.top), .w = rw, .h = unit.toPx(seg.height) };
            const none: BorderSide = .{ .width = 0, .style = .none, .color = col };
            try p.add(.{ .border = .{ .rect = rect, .sides = .{ none, none, none, .{ .width = rw, .style = s.column_rule_style, .color = col } } } });
        }
    }
}

/// Collapsed table borders: each cell paints its edges centered on the
/// grid lines (top and left always, right/bottom at the table's end).
pub fn paintCollapsed(p: *Painter, b: *Box, rect: RectF) !void {
    const sides = b.collapsed orelse return;
    const t = sides[0].width;
    const r = sides[1].width;
    const bo = sides[2].width;
    const l = sides[3].width;
    const none: BorderSide = .{ .width = 0, .style = .none, .color = Color.transparent };
    const bands = [4]RectF{
        .{ .x = rect.x - l / 2, .y = rect.y - t / 2, .w = rect.w + l / 2 + r / 2, .h = t },
        .{ .x = rect.right() - r / 2, .y = rect.y - t / 2, .w = r, .h = rect.h + t / 2 + bo / 2 },
        .{ .x = rect.x - l / 2, .y = rect.bottom() - bo / 2, .w = rect.w + l / 2 + r / 2, .h = bo },
        .{ .x = rect.x - l / 2, .y = rect.y - t / 2, .w = l, .h = rect.h + t / 2 + bo / 2 },
    };
    for (0..4) |si| {
        if (!b.collapsed_paint[si] or sides[si].width <= 0) continue;
        var ss = [4]BorderSide{ none, none, none, none };
        ss[si] = .{ .width = sides[si].width, .style = sides[si].style, .color = sides[si].currentColor().toRgba() };
        try p.add(.{ .border = .{ .rect = bands[si], .sides = ss } });
    }
}

/// border-image (CSS Backgrounds 6). Returns false when the image is
/// unavailable (the border styles are painted instead).
pub fn paintBorderImage(p: *Painter, b: *Box, rect: RectF) !bool {
    const s = b.style;
    const src = s.rare.border_image_source.resolved();
    if (src == .none) return false;
    const bw = [4]f32{ unit.toPx(b.border.top), unit.toPx(b.border.right), unit.toPx(b.border.bottom), unit.toPx(b.border.left) };
    // Outset area.
    var out: [4]f32 = @splat(0);
    for (s.rare.border_image_outset, 0..) |o, k| out[k] = switch (o) {
        .number => |n| n * bw[k],
        .length => |l| l,
    };
    // Pixel-snapped like the border box.
    const ax = @round(rect.x - out[3]);
    const ay = @round(rect.y - out[0]);
    const area: RectF = .{ .x = ax, .y = ay, .w = @round(rect.x + rect.w + out[1]) - ax, .h = @round(rect.y + rect.h + out[2]) - ay };
    var iw: f32 = area.w;
    var ih: f32 = area.h;
    var gradient: ?*const Gradient = null;
    var url: ?[]const u8 = null;
    switch (src) {
        .url => |u| {
            const sz = p.imageSize(u) orelse return false;
            iw = sz[0];
            ih = sz[1];
            url = u;
        },
        .gradient => |g| gradient = try p.resolveGradient(g, iw, ih),
        .none, .image_set => return false,
    }
    // Slices in source pixels.
    const sl = s.rare.border_image_slice;
    var slices: [4]f32 = @splat(0);
    for (0..4) |k| {
        const dim = if (k == 0 or k == 2) ih else iw;
        slices[k] = @min(dim, if (sl.pct[k]) sl.v[k] * dim / 100 else sl.v[k]);
    }
    // Border image widths.
    var widths: [4]f32 = @splat(0);
    for (s.rare.border_image_width, 0..) |wv, k| {
        const dim = if (k == 0 or k == 2) area.h else area.w;
        widths[k] = switch (wv) {
            .number => |n| n * bw[k],
            .lp => |l| l.resolve(dim),
            .auto => slices[k],
        };
    }
    // Scale down so opposite widths fit the area.
    const f = @min(1, @min(if (widths[0] + widths[2] > 0) area.h / (widths[0] + widths[2]) else 1, if (widths[1] + widths[3] > 0) area.w / (widths[1] + widths[3]) else 1));
    if (f < 1) for (&widths) |*w| {
        w.* *= f;
    };
    try p.add(.{ .border_image = .{ .url = url, .gradient = gradient, .img_w = iw, .img_h = ih, .slices = slices, .widths = widths, .area = area, .repeat = s.rare.border_image_repeat, .fill = sl.fill } });
    return true;
}

pub fn paintBorder(p: *Painter, b: *Box, rect: RectF, radii: Radii, has_start: bool, has_end: bool) !void {
    const s = b.style;
    if (b.collapsed != null) return p.paintCollapsed(b, rect);
    if (b.kind != .inline_box and try p.paintBorderImage(b, rect)) return;
    // The table's own border is drawn by its cells when collapsing.
    if (b.kind == .table and s.border_collapse == .collapse) return;
    if (b.border.top == 0 and b.border.right == 0 and b.border.bottom == 0 and b.border.left == 0) return;
    // Edge shades black table and form control borders with the
    // darken/lighten algorithm (other boxes get fixed grays).
    const legacy = b.kind == .table or b.kind == .table_cell or b.kind == .control or b.isTag(.button);
    try p.add(.{ .border = .{
        .rect = rect,
        .radii = radii,
        .sides = .{
            .{ .width = unit.toPx(b.border.top), .style = s.border_top_style, .color = s.border_top_color.toRgba(), .legacy_shading = legacy },
            .{ .width = if (has_end) unit.toPx(b.border.right) else 0, .style = s.border_right_style, .color = s.border_right_color.toRgba(), .legacy_shading = legacy },
            .{ .width = unit.toPx(b.border.bottom), .style = s.border_bottom_style, .color = s.border_bottom_color.toRgba(), .legacy_shading = legacy },
            .{ .width = if (has_start) unit.toPx(b.border.left) else 0, .style = s.border_left_style, .color = s.border_left_color.toRgba(), .legacy_shading = legacy },
        },
    } });
    // A fieldset's legend interrupts its top border: repaint the backdrop there.
    if (b.isTag(.fieldset)) {
        var c = b.first_child;
        while (c) |lg| : (c = lg.next_sibling) {
            if (!lg.isTag(.legend) or !lg.laid_out) continue;
            // (Its color is an ancestor's background.)
            p.taint += 1;
            try p.add(.{ .rect = .{ .rect = .{ .x = unit.toPx(lg.abs_x), .y = rect.y, .w = unit.toPx(lg.width), .h = unit.toPx(b.border.top) }, .color = backgroundBehind(b) } });
            break;
        }
    }
}

pub fn paintShadows(p: *Painter, b: *Box, bb: RRect, inset: bool) !void {
    const shadows = b.style.rare.box_shadow;
    var i = shadows.len;
    while (i > 0) {
        i -= 1;
        const sh = shadows[i];
        if (sh.inset != inset or sh.color.isTransparent()) continue;
        const shape = if (inset) insetRRect(bb, unit.toPx(b.border.top), unit.toPx(b.border.right), unit.toPx(b.border.bottom), unit.toPx(b.border.left)) else bb;
        try p.add(.{ .shadow = .{ .shape = shape, .dx = sh.x, .dy = sh.y, .blur = sh.blur, .spread = sh.spread, .color = sh.color.toRgba(), .inset = inset } });
    }
}

/// Paints the background layers of a box (or inline fragment) whose
/// border box is `bb`; layers are positioned against `pos_rect` (the
/// border box for boxes).
pub fn paintBackground(p: *Painter, b: *Box, s: *const ComputedStyle, bb: RRect, pos_rect: RectF) !void {
    const images = s.background_image;
    var has_image = false;
    for (images) |img| if (img != .none) {
        has_image = true;
    };
    if (s.background_color.isTransparent() and !has_image) return;
    const n = images.len;
    // background-blend-mode: layers blend with the layers below them
    // (and the color) inside an isolated group.
    const blends = s.background_blend_mode;
    var any_blend = false;
    for (images, 0..) |img, k| {
        if (img != .none and blends.len > 0 and blends[k % blends.len] != .normal) any_blend = true;
    }
    if (any_blend) try p.add(.{ .push_layer = .{} });
    // Background color: clipped by the bottom layer's clip box.
    if (!s.background_color.isTransparent()) {
        const clip_edge = s.background_clip[(n - 1) % s.background_clip.len];
        if (clip_edge == .text) {
            try p.add(.{ .push_layer = .{ .text_mask = try p.textRuns(b) } });
            try p.add(.{ .rect = .{ .rect = bb.rect, .color = s.background_color.toRgba(), .radii = bb.radii } });
            try p.add(.pop_layer);
        } else {
            const shape = layerRRect(b, bb, clip_edge);
            try p.add(.{ .rect = .{ .rect = shape.rect, .color = s.background_color.toRgba(), .radii = shape.radii } });
        }
    }
    if (!has_image) {
        if (any_blend) try p.add(.pop_layer);
        return;
    }
    var i = n;
    while (i > 0) {
        i -= 1;
        const img = images[i].resolved();
        if (img == .none) continue;
        if (s.background_clip[i % s.background_clip.len] == .text) {
            // Clipped to the glyphs of the box's text.
            const runs = try p.textRuns(b);
            try p.add(.{ .push_layer = .{ .text_mask = runs } });
            const origin = layerRRect(b, .{ .rect = pos_rect, .radii = bb.radii }, s.background_origin[i % s.background_origin.len]).rect;
            try p.paintLayer(s, bb, origin, img, i);
            try p.add(.pop_layer);
            continue;
        }
        const clip = layerRRect(b, bb, s.background_clip[i % s.background_clip.len]);
        const origin = layerRRect(b, .{ .rect = pos_rect, .radii = bb.radii }, s.background_origin[i % s.background_origin.len]).rect;
        const blend: v.BlendMode = if (blends.len > 0) blends[i % blends.len] else .normal;
        if (blend != .normal) try p.add(.{ .push_layer = .{ .blend = blend } });
        try p.paintLayer(s, clip, origin, img, i);
        if (blend != .normal) try p.add(.pop_layer);
    }
    if (any_blend) try p.add(.pop_layer);
}

/// The clip / origin box of a layer: border/padding/content box of
/// `bb` (which may be an inline fragment).
fn layerRRect(b: *Box, bb: RRect, edge: v.BoxEdge) RRect {
    const bt = unit.toPx(b.border.top);
    const br = unit.toPx(b.border.right);
    const bbm = unit.toPx(b.border.bottom);
    const bl = unit.toPx(b.border.left);
    return switch (edge) {
        .padding_box => insetRRect(bb, bt, br, bbm, bl),
        .content_box => insetRRect(bb, bt + unit.toPx(b.padding.top), br + unit.toPx(b.padding.right), bbm + unit.toPx(b.padding.bottom), bl + unit.toPx(b.padding.left)),
        .border_box, .text, .border_area, .fill_box, .stroke_box, .view_box, .margin_box, .no_clip => bb,
    };
}

/// One background layer: `clip` is the painting area, `origin_in` the
/// positioning area.
pub fn paintLayer(p: *Painter, s: *const ComputedStyle, clip: RRect, origin_in: RectF, img: v.Image, i: usize) !void {
    var origin = origin_in;
    if (s.background_attachment[i % s.background_attachment.len] == .fixed) {
        // (Placed by the viewport.)
        origin = .{ .x = 0, .y = 0, .w = p.vp_w, .h = p.vp_h };
        p.taint += 1;
    }
    const tiling = p.tilingFor(.{
        .img = img,
        .size = s.background_size[i % s.background_size.len],
        .repeat = s.background_repeat[i % s.background_repeat.len],
        .x = s.background_position_x[i % s.background_position_x.len],
        .y = s.background_position_y[i % s.background_position_y.len],
    }, clip, origin) orelse return;
    const needs_clip = !clip.isRect();
    if (needs_clip) try p.add(.{ .push_clip = .{ .rrect = clip } });
    switch (img) {
        .url => |u| try p.add(.{ .image = .{ .rect = tiling.tile, .url = u, .tiling = tiling, .pixelated = s.image_rendering == .pixelated or s.image_rendering == .crisp_edges } }),
        .gradient => |g| {
            const rg = try p.resolveGradient(g, tiling.tile.w, tiling.tile.h);
            try p.add(.{ .gradient = .{ .gradient = rg, .tiling = tiling } });
        },
        .none, .image_set => {},
    }
    if (needs_clip) try p.add(.pop_clip);
}

/// The tiling of a background or mask layer (CSS Backgrounds 3: size,
/// repeat and position within the positioning area `origin`, painted
/// within `clip`). Null when the layer paints nothing.
pub fn tilingFor(p: *Painter, layer: TiledLayer, clip: RRect, origin: RectF) ?Tiling {
    const img = layer.img;
    const size = layer.size;
    const rep = layer.repeat;
    const px = layer.x;
    const py = layer.y;
    // Natural size.
    var nat: ?[2]f32 = null;
    if (img == .url) {
        nat = p.imageSize(img.url) orelse return null;
    }
    // Tile size.
    var tw: f32 = origin.w;
    var th: f32 = origin.h;
    var auto_h = false;
    switch (size) {
        .cover, .contain => if (nat) |ns| {
            if (ns[0] > 0 and ns[1] > 0) {
                const sx = origin.w / ns[0];
                const sy = origin.h / ns[1];
                const sc = if (size == .cover) @max(sx, sy) else @min(sx, sy);
                tw = ns[0] * sc;
                th = ns[1] * sc;
            }
        },
        .explicit => |e| {
            const ew: ?f32 = if (e[0] == .lp) e[0].lp.resolve(origin.w) else null;
            const eh: ?f32 = if (e[1] == .lp) e[1].lp.resolve(origin.h) else null;
            auto_h = eh == null;
            if (nat) |ns| {
                if (ew != null and eh != null) {
                    tw = ew.?;
                    th = eh.?;
                } else if (ew) |w| {
                    tw = w;
                    th = if (ns[0] > 0) w * ns[1] / ns[0] else ns[1];
                } else if (eh) |h| {
                    th = h;
                    tw = if (ns[1] > 0) h * ns[0] / ns[1] else ns[0];
                } else {
                    tw = ns[0];
                    th = ns[1];
                }
            } else {
                tw = ew orelse origin.w;
                th = eh orelse origin.h;
            }
        },
    }
    if (tw <= 0 or th <= 0) return null;
    // background-repeat: round rescales the tile to fit a whole number.
    if (rep[0] == .round) {
        const count = @max(1, @round(origin.w / tw));
        const new_w = origin.w / count;
        if (rep[1] != .round and auto_h and nat != null) th = th * new_w / tw;
        tw = new_w;
    }
    if (rep[1] == .round) {
        const count = @max(1, @round(origin.h / th));
        const new_h = origin.h / count;
        if (rep[0] != .round and size == .explicit and size.explicit[0] == .auto and nat != null) tw = tw * new_h / th;
        th = new_h;
    }
    var step_x = tw;
    var step_y = th;
    // Position.
    var x = origin.x + posOffset(px, origin.w, tw);
    var y = origin.y + posOffset(py, origin.h, th);
    var repeat_x = rep[0] != .no_repeat;
    var repeat_y = rep[1] != .no_repeat;
    if (rep[0] == .space) {
        const count = @floor(origin.w / tw);
        if (count >= 2) {
            step_x = tw + (origin.w - count * tw) / (count - 1);
            x = origin.x;
        } else repeat_x = false;
    }
    if (rep[1] == .space) {
        const count = @floor(origin.h / th);
        if (count >= 2) {
            step_y = th + (origin.h - count * th) / (count - 1);
            y = origin.y;
        } else repeat_y = false;
    }
    // Like Blink, the tile phase and the painted area are pixel-snapped.
    const area_x0 = @round(clip.rect.x);
    const area_y0 = @round(clip.rect.y);
    return .{
        .area = .{ .x = area_x0, .y = area_y0, .w = @round(clip.rect.x + clip.rect.w) - area_x0, .h = @round(clip.rect.y + clip.rect.h) - area_y0 },
        .tile = .{ .x = @round(x), .y = @round(y), .w = tw, .h = th },
        .step_x = step_x,
        .step_y = step_y,
        .repeat_x = repeat_x,
        .repeat_y = repeat_y,
    };
}

/// The mask layers of a box (mask-image and friends), first = top.
pub fn maskLayers(p: *Painter, b: *Box) ![]const MaskLayer {
    const s = b.style;
    var out: std.ArrayList(MaskLayer) = .empty;
    errdefer out.deinit(p.arena);
    for (s.rare.mask_image, 0..) |img_set, i| {
        const img = img_set.resolved();
        if (img == .none) {
            // An empty layer is transparent black: it still composites.
            try out.append(p.arena, .{ .source = .none, .tiling = no_tiling, .composite = s.rare.mask_composite[i % s.rare.mask_composite.len] });
            continue;
        }
        const clip_edge = s.rare.mask_clip[i % s.rare.mask_clip.len];
        const origin_edge = s.rare.mask_origin[i % s.rare.mask_origin.len];
        const bb = borderRRect(b);
        const clip: RRect = if (clip_edge == .no_clip) .{ .rect = bb.rect.outset(1e5) } else boxRRect(b, clip_edge);
        const origin = boxRRect(b, origin_edge).rect;
        const pos = s.rare.mask_position[i % s.rare.mask_position.len];
        const layer: TiledLayer = .{ .img = img, .size = s.rare.mask_size[i % s.rare.mask_size.len], .repeat = s.rare.mask_repeat[i % s.rare.mask_repeat.len], .x = pos.x, .y = pos.y };
        const tiling = p.tilingFor(layer, clip, origin) orelse {
            try out.append(p.arena, .{ .source = .none, .tiling = no_tiling, .composite = s.rare.mask_composite[i % s.rare.mask_composite.len] });
            continue;
        };
        const source: MaskLayer.Source = switch (img) {
            .url => |u| .{ .url = u },
            .gradient => |g| .{ .gradient = try p.resolveGradient(g, tiling.tile.w, tiling.tile.h) },
            .none, .image_set => .none,
        };
        try out.append(p.arena, .{
            .source = source,
            .tiling = tiling,
            .luminance = s.rare.mask_mode[i % s.rare.mask_mode.len] == .luminance,
            .composite = s.rare.mask_composite[i % s.rare.mask_composite.len],
        });
    }
    return out.items;
}

pub fn imageSize(p: *Painter, url: []const u8) ?[2]f32 {
    const ib = p.images orelse return null;
    const sz = ib.naturalSize(ib.ptr, url) orelse return null;
    return .{ sz.width, sz.height };
}

/// Resolves a gradient for a tile of `w` x `h`.
pub fn resolveGradient(p: *Painter, g: *const v.GradientT(v.computed), w: f32, h: f32) !*const Gradient {
    const out = try p.arena.create(Gradient);
    out.* = .{ .kind = g.kind, .repeating = g.repeating, .stops = &.{} };
    out.stops = try p.gradientStops(g, gradientGeometry(out, g, w, h));
    // Interpolation space: sRGB when all colors are legacy, else Oklab.
    out.space = g.interpolation;
    if (!g.has_interpolation) {
        var all_legacy = true;
        for (out.stops) |st| if (st.color.space != .legacy) {
            all_legacy = false;
        };
        out.space = if (all_legacy) .srgb else .oklab;
    }
    out.hue = g.hue;
    return out;
}

/// Sets the line (linear), the center and radii (radial) or the
/// center and angle (conic) of `out` for a tile of `w` x `h`. Returns
/// the length that stop positions are fractions of.
fn gradientGeometry(out: *Gradient, g: *const v.GradientT(v.computed), w: f32, h: f32) f32 {
    var line_len: f32 = 1;
    switch (g.kind) {
        .linear => {
            var ang = g.angle;
            if (g.to_corner) |cn| {
                // The line is perpendicular to the diagonal between the
                // two other corners.
                const base = std.math.atan2(h, w) * 180 / std.math.pi;
                const top = cn[1] == .top;
                const rgt = cn[0] == .right;
                ang = if (top and rgt) base else if (!top and rgt) 180 - base else if (!top and !rgt) 180 + base else 360 - base;
            }
            const rad = ang * std.math.pi / 180;
            var dx = @sin(rad);
            var dy = -@cos(rad);
            // Exact directions for multiples of 90deg (sin(pi) is not 0
            // in floating point).
            const quarter = @mod(ang, 360) / 90;
            if (quarter == @round(quarter)) {
                const dirs = [4][2]f32{ .{ 0, -1 }, .{ 1, 0 }, .{ 0, 1 }, .{ -1, 0 } };
                const d = dirs[@as(usize, @intFromFloat(quarter)) % 4];
                dx = d[0];
                dy = d[1];
            }
            line_len = @abs(w * dx) + @abs(h * dy);
            const cx = w / 2;
            const cy = h / 2;
            out.x0 = cx - dx * line_len / 2;
            out.y0 = cy - dy * line_len / 2;
            out.x1 = cx + dx * line_len / 2;
            out.y1 = cy + dy * line_len / 2;
        },
        .radial => {
            const rect: RectF = .{ .x = 0, .y = 0, .w = w, .h = h };
            const c = posPoint(g.position, rect);
            out.cx = c[0];
            out.cy = c[1];
            const dl_ = @abs(c[0]);
            const dr = @abs(w - c[0]);
            const dt = @abs(c[1]);
            const db = @abs(h - c[1]);
            const circle = g.radial_shape == .circle;
            if (g.radial_size) |rs| {
                out.rx = rs[0].resolve(w);
                out.ry = if (circle) out.rx else rs[1].resolve(h);
            } else {
                const cs_x = @min(dl_, dr);
                const cs_y = @min(dt, db);
                const fs_x = @max(dl_, dr);
                const fs_y = @max(dt, db);
                switch (g.radial_extent) {
                    .closest_side => {
                        out.rx = if (circle) @min(cs_x, cs_y) else cs_x;
                        out.ry = if (circle) out.rx else cs_y;
                    },
                    .farthest_side => {
                        out.rx = if (circle) @max(fs_x, fs_y) else fs_x;
                        out.ry = if (circle) out.rx else fs_y;
                    },
                    .closest_corner, .farthest_corner => {
                        const ex = if (g.radial_extent == .closest_corner) cs_x else fs_x;
                        const ey = if (g.radial_extent == .closest_corner) cs_y else fs_y;
                        if (circle) {
                            out.rx = @sqrt(ex * ex + ey * ey);
                            out.ry = out.rx;
                        } else {
                            // Same aspect ratio as the side form, through the corner.
                            out.rx = ex * std.math.sqrt2;
                            out.ry = ey * std.math.sqrt2;
                        }
                    },
                }
            }
            line_len = out.rx;
        },
        .conic => {
            const rect: RectF = .{ .x = 0, .y = 0, .w = w, .h = h };
            const c = posPoint(g.position, rect);
            out.cx = c[0];
            out.cy = c[1];
            out.angle = g.conic_from;
            line_len = 360;
        },
    }
    return line_len;
}

/// The color stops of `g`, positioned as fractions of `line_len`.
pub fn gradientStops(p: *Painter, g: *const v.GradientT(v.computed), line_len: f32) ![]GradientStop {
    // Stop positions (CSS Images 3.4.3 color stop fixup).
    var stops: std.ArrayList(GradientStop) = .empty;
    errdefer stops.deinit(p.arena);
    var pos: std.ArrayList(?f32) = .empty;
    errdefer pos.deinit(p.arena);
    const resolve = struct {
        fn f(l: v.LP, len: f32, kind: v.GradientKind) f32 {
            if (kind == .conic) {
                // Angles are stored as px (degrees).
                return switch (l) {
                    .percent => |pc| pc / 100,
                    .px => |deg| deg / 360,
                    .calc => |nd| @as(f32, @floatCast(numeric.evalComputed(nd.*, 360))) / 360,
                };
            }
            if (len <= 0) return switch (l) {
                .percent => |pc| pc / 100,
                else => 0,
            };
            return l.resolve(len) / len;
        }
    }.f;
    for (g.stops) |st| {
        const c = st.color orelse v.CssColor.transparent;
        try stops.append(p.arena, .{ .offset = 0, .color = c, .hint = st.color == null });
        try pos.append(p.arena, if (st.pos) |l| resolve(l, line_len, g.kind) else null);
        if (st.pos2) |l2| {
            try stops.append(p.arena, .{ .offset = 0, .color = c });
            try pos.append(p.arena, resolve(l2, line_len, g.kind));
        }
    }
    const n = stops.items.len;
    if (n > 0) {
        if (pos.items[0] == null) pos.items[0] = 0;
        if (pos.items[n - 1] == null) pos.items[n - 1] = 1;
        // Each position is at least the largest before it.
        var mx: f32 = pos.items[0].?;
        for (pos.items) |*x| if (x.*) |val| {
            if (val < mx) x.* = mx else mx = val;
        };
        // Evenly distribute runs of missing positions.
        var i: usize = 0;
        while (i < n) {
            if (pos.items[i] != null) {
                i += 1;
                continue;
            }
            var j = i;
            while (pos.items[j] == null) j += 1;
            const lo = pos.items[i - 1].?;
            const hi = pos.items[j].?;
            for (i..j) |k| pos.items[k] = lo + (hi - lo) * @as(f32, @floatFromInt(k - i + 1)) / @as(f32, @floatFromInt(j - i + 1));
            i = j;
        }
        for (stops.items, pos.items) |*st, x| st.offset = x.?;
    }
    return stops.items;
}

pub fn paintInlineDecorations(p: *Painter, f: inline_mod.Fragment, ox: LU, oy: LU) !void {
    const b = f.box;
    if (!visible(b)) return;
    const r = f.rect.translate(ox, oy);
    const rect = RectF.fromLU(r.x, r.y, r.w, r.h);
    var radii = outerRadii(b.style, rect.w, rect.h);
    if (!f.has_start) {
        radii[0] = .{ 0, 0 };
        radii[3] = .{ 0, 0 };
    }
    if (!f.has_end) {
        radii[1] = .{ 0, 0 };
        radii[2] = .{ 0, 0 };
    }
    const rr: RRect = .{ .rect = rect, .radii = radii };
    try p.paintShadows(b, rr, false);
    try p.paintBackground(b, b.style, rr, rect);
    try p.paintShadows(b, rr, true);
    try p.paintBorder(b, rect, radii, f.has_start, f.has_end);
}

pub fn paintOutlineRaw(p: *Painter, b: *Box) !void {
    const s = b.style;
    if (s.outline_style == .none or s.outline_width <= 0 or !visible(b)) return;
    const w = s.outline_width;
    const off = s.outline_offset;
    const style: v.BorderStyle = switch (s.outline_style) {
        .auto => .solid,
        .none => .none,
        .dotted => .dotted,
        .dashed => .dashed,
        .solid => .solid,
        .double => .double,
        .groove => .groove,
        .ridge => .ridge,
        .inset => .inset,
        .outset => .outset,
    };
    const col = s.outline_color.toRgba();
    const side: BorderSide = .{ .width = w, .style = style, .color = col };
    var rects: std.ArrayList(RRect) = .empty;
    errdefer rects.deinit(p.arena);
    if (b.kind == .inline_box) {
        const container = geometryContainer(b) orelse return;
        const ifc = container.ifc orelse return;
        for (ifc.fragments) |f| if (f.box == b and f.kind == .inline_box) {
            const r = f.rect.translate(container.abs_x, container.abs_y);
            try rects.append(p.arena, .{ .rect = RectF.fromLU(r.x, r.y, r.w, r.h) });
        };
        try p.applyClipChain(container);
    } else {
        try rects.append(p.arena, borderRRect(b));
        try p.applyClipChain(if (b == p.sc) null else cbParent(b));
    }
    if (s.outline_style == .auto) {
        // Chromium's focus ring: a 2px ring of the outline color just
        // inside the border box (plus the offset) with rounded corners,
        // and a 1px white ring around it.
        for (rects.items) |rr| {
            const inner_rect = rr.rect.outset(off);
            const ring: BorderSide = .{ .width = 2, .style = .solid, .color = col };
            try p.add(.{ .border = .{ .rect = inner_rect, .radii = @splat(.{ 3, 3 }), .sides = .{ ring, ring, ring, ring } } });
            const white: BorderSide = .{ .width = 1, .style = .solid, .color = Color.white };
            try p.add(.{ .border = .{ .rect = inner_rect.outset(1), .radii = @splat(.{ 4, 4 }), .sides = .{ white, white, white, white } } });
        }
        return;
    }
    for (rects.items) |rr| {
        const outer = rr.rect.outset(off + w);
        var radii = rr.radii;
        for (&radii) |*c| if (c[0] > 0 and c[1] > 0) {
            c[0] = @max(0, c[0] + off + w);
            c[1] = @max(0, c[1] + off + w);
        };
        try p.add(.{ .border = .{ .rect = outer, .radii = radii, .sides = .{ side, side, side, side } } });
    }
}

pub fn geometryContainer(b: *Box) ?*Box {
    var x = b.parent;
    while (x) |a| : (x = a.parent) if (a.kind != .inline_box) return a;
    return null;
}

/// The root background is painted over the whole canvas. Returns the
/// canvas color.
pub fn paintCanvas(p: *Painter, root: *Box) !Color {
    var src = root;
    const has = struct {
        fn f(s: *const ComputedStyle) bool {
            if (!s.background_color.isTransparent()) return true;
            for (s.background_image) |i| if (i != .none) return true;
            return false;
        }
    }.f;
    if (!has(root.style)) {
        // The body's background propagates to the canvas.
        var c = root.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            if (ch.isTag(.body)) {
                if (has(ch.style)) src = ch;
                break;
            }
        }
    }
    if (!has(src.style) or !visible(root)) return Color.white;
    p.canvas_source = src;
    const s = src.style;
    const canvas: RectF = .{ .x = 0, .y = 0, .w = @max(p.doc_w, p.vp_w), .h = @max(p.doc_h, p.vp_h) };
    var bg = Color.white;
    if (!s.background_color.isTransparent()) {
        bg = blendOverWhite(s.background_color.toRgba());
        try p.add(.{ .rect = .{ .rect = canvas, .color = s.background_color.toRgba() } });
    }
    // Image layers are positioned against the root element's box but
    // tile across the whole canvas.
    const root_rect = borderRect(root);
    var i = s.background_image.len;
    while (i > 0) {
        i -= 1;
        const img = s.background_image[i].resolved();
        if (img == .none) continue;
        const origin = layerRRect(root, .{ .rect = root_rect }, s.background_origin[i % s.background_origin.len]).rect;
        try p.paintLayer(s, .{ .rect = canvas }, origin, img, i);
    }
    return bg;
}
