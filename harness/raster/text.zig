//! Text, list markers and native form controls for the rasterizer.

const std = @import("std");
const limn_text = @import("limn_text");
const tt = limn_text.stbtt;
const lib = @import("limn");
const dl = lib.paint;
const Color = lib.css.values.Color;
const fonts_mod = @import("../fonts.zig");
const RectF = dl.RectF;
const RRect = dl.RRect;
const fillBytes = @import("../raster.zig").fillBytes;
const Mask = @import("../raster.zig").Mask;
const GlyphKey = @import("../raster.zig").GlyphKey;
const GlyphBitmap = @import("../raster.zig").GlyphBitmap;
const Renderer = @import("../raster.zig").Renderer;
const insetRRect = @import("borders.zig").insetRRect;
const blendPixel = @import("fill.zig").blendPixel;
const bilinearA8 = @import("fill.zig").bilinearA8;
const blurMask = @import("filters.zig").blurMask;
const Mat = @import("geom.zig").Mat;
const mul = @import("geom.zig").mul;
const invert = @import("geom.zig").invert;
const apply = @import("geom.zig").apply;
const isTranslate = @import("geom.zig").isTranslate;
const IRect = @import("geom.zig").IRect;
const deviceBounds = @import("geom.zig").deviceBounds;
const Shape = @import("geom.zig").Shape;

// ----------------------------------------------------------------------
// Text

pub fn glyph(r: *Renderer, face: *fonts_mod.Face, g: c_int, size: f32, sub: u8) !GlyphBitmap {
    const key: GlyphKey = .{ .face = @intFromPtr(face), .glyph = g, .size_bits = @bitCast(size), .sub = sub };
    if (r.glyphs.get(key)) |b| return b;
    const bm = try rasterGlyph(r.gpa, face, g, size, sub);
    try r.glyphs.put(r.gpa, key, bm);
    return bm;
}

pub fn rasterGlyph(gpa: std.mem.Allocator, face: *fonts_mod.Face, g: c_int, size: f32, sub: u8) !GlyphBitmap {
    const scale = size / face.upem;
    const shift_x = @as(f32, @floatFromInt(sub)) / 4.0;
    var x0: c_int = 0;
    var y0: c_int = 0;
    var x1: c_int = 0;
    var y1: c_int = 0;
    tt.stbtt_GetGlyphBitmapBoxSubpixel(&face.info, g, scale, scale, shift_x, 0, &x0, &y0, &x1, &y1);
    const w = x1 - x0;
    const h = y1 - y0;
    const data = try gpa.alloc(u8, @intCast(@max(0, w * h)));
    if (w > 0 and h > 0) tt.stbtt_MakeGlyphBitmapSubpixel(&face.info, data.ptr, w, h, w, scale, scale, shift_x, 0, g);
    return .{ .w = w, .h = h, .xoff = x0, .yoff = y0, .data = data };
}

/// Rasterizes the glyphs the display list's text will need, in
/// parallel, into the glyph cache (the same keys drawText() and
/// drawBlurredText() compute).
pub fn prerasterGlyphs(r: *Renderer, cmds: []const dl.Command, base: Mat) !void {
    const Pending = struct { face: *fonts_mod.Face, glyph: c_int, size: f32, sub: u8, bm: GlyphBitmap = .empty, err: bool = false };
    var pending: std.ArrayList(Pending) = .empty;
    defer pending.deinit(r.gpa);
    var seen: std.AutoHashMapUnmanaged(GlyphKey, void) = .empty;
    defer seen.deinit(r.gpa);
    var mats: std.ArrayList(Mat) = .empty;
    defer mats.deinit(r.gpa);
    try mats.append(r.gpa, base);
    for (cmds) |cmd| switch (cmd) {
        .push_transform => |pm| try mats.append(r.gpa, mul(mats.items[mats.items.len - 1], pm.m)),
        .pop_transform => {
            if (mats.items.len > 1) _ = mats.pop();
        },
        .text => |t| {
            const m = mats.items[mats.items.len - 1];
            const translate = isTranslate(m) or t.blur > 0;
            var x = t.x;
            cp_loop: for (t.text, t.advances, 0..) |cp, adv, i| {
                defer x += adv;
                if (cp == '\n' or cp == '\t' or cp == ' ' or cp == 0xA0) continue :cp_loop;
                const fc = if (i < t.fonts.len) r.fonts.face(t.fonts[i]) else r.fonts.glyphFor(t.font, cp).face;
                var gi = fc.glyphIndex(cp);
                if (t.features.len > 0 and gi != 0) gi = r.fonts.applyFeatures(fc, gi, t.features);
                if (gi == 0) continue :cp_loop;
                var sub: u8 = 0;
                if (translate) {
                    const dx = x + m[2];
                    const px = @floor(dx);
                    sub = @intFromFloat(@floor((dx - px) * 4));
                }
                const key: GlyphKey = .{ .face = @intFromPtr(fc), .glyph = gi, .size_bits = @bitCast(t.size), .sub = sub };
                if (r.glyphs.contains(key)) continue :cp_loop;
                const gop = try seen.getOrPut(r.gpa, key);
                if (gop.found_existing) continue :cp_loop;
                try pending.append(r.gpa, .{ .face = fc, .glyph = gi, .size = t.size, .sub = sub });
            }
        },
        else => {},
    };
    if (pending.items.len == 0) return;
    const Job = struct {
        gpa: std.mem.Allocator,
        items: []Pending,
        pub fn run(j: *const @This(), lo: usize, hi: usize) void {
            for (j.items[lo..hi]) |*p| {
                p.bm = rasterGlyph(j.gpa, p.face, p.glyph, p.size, p.sub) catch {
                    p.err = true;
                    continue;
                };
            }
        }
    };
    // A glyph costs about as much as a few thousand pixels.
    r.par().each(pending.items.len, &Job{ .gpa = r.gpa, .items = pending.items });
    for (pending.items) |p| {
        if (p.err) continue;
        try r.glyphs.put(r.gpa, .{ .face = @intFromPtr(p.face), .glyph = p.glyph, .size_bits = @bitCast(p.size), .sub = p.sub }, p.bm);
    }
}

pub fn drawText(r: *Renderer, t: anytype) !void {
    const m = r.matrix();
    const translate = isTranslate(m);
    // Text with a blur (shadows) is drawn into a mask first.
    if (t.blur > 0) return r.drawBlurredText(t);
    var x = t.x;
    for (t.text, t.advances, 0..) |cp, adv, i| {
        defer x += adv;
        if (cp == '\n' or cp == '\t' or cp == ' ' or cp == 0xA0) continue;
        const fc = if (i < t.fonts.len) r.fonts.face(t.fonts[i]) else r.fonts.glyphFor(t.font, cp).face;
        var gi = fc.glyphIndex(cp);
        if (t.features.len > 0 and gi != 0) gi = r.fonts.applyFeatures(fc, gi, t.features);
        if (gi == 0) continue;
        if (translate) {
            const dx = x + m[2];
            const px = @floor(dx);
            const sub: u8 = @intFromFloat(@floor((dx - px) * 4));
            const bm = try r.glyph(fc, gi, t.size, sub);
            const bx: i32 = @as(i32, @intFromFloat(px)) + bm.xoff;
            const by: i32 = @as(i32, @intFromFloat(@round(t.baseline + m[5]))) + bm.yoff;
            r.blitGlyph(bm, bx, by, t.color);
        } else {
            const bm = try r.glyph(fc, gi, t.size, 0);
            r.drawGlyphTransformed(bm, x, t.baseline, m, t.color);
        }
    }
}

pub fn blitGlyph(r: *Renderer, bm: GlyphBitmap, bx: i32, by: i32, color: Color) void {
    const t = r.target();
    const cm = r.clip();
    const cb = r.clipBounds();
    t.dirty = t.dirty.unite(.{ .x0 = bx, .y0 = by, .x1 = bx + bm.w, .y1 = by + bm.h });
    var yy: i32 = 0;
    while (yy < bm.h) : (yy += 1) {
        const y = by + yy;
        if (y < cb.y0 or y >= cb.y1) continue;
        var xx: i32 = 0;
        xx_loop: while (xx < bm.w) : (xx += 1) {
            const x = bx + xx;
            if (x < cb.x0 or x >= cb.x1) continue :xx_loop;
            const a = bm.data[@intCast(yy * bm.w + xx)];
            if (a == 0) continue :xx_loop;
            // Slight gamma boost approximates DirectWrite's darker text.
            var cov = r.gamma[a];
            if (cm) |mm| cov *= @as(f32, @floatFromInt(mm.at(x, y))) / 255;
            blendPixel(t, x, y, color, cov);
        }
    }
}

pub fn drawGlyphTransformed(r: *Renderer, bm: GlyphBitmap, gx: f32, baseline: f32, m: Mat, color: Color) void {
    if (bm.w <= 0 or bm.h <= 0) return;
    const local: RectF = .{ .x = gx + @as(f32, @floatFromInt(bm.xoff)), .y = baseline + @as(f32, @floatFromInt(bm.yoff)), .w = @floatFromInt(bm.w), .h = @floatFromInt(bm.h) };
    const area = deviceBounds(m, local).intersect(r.clipBounds());
    if (area.empty()) return;
    const inv = invert(m) orelse return;
    const t = r.target();
    const cm = r.clip();
    t.dirty = t.dirty.unite(area);
    var y = area.y0;
    while (y < area.y1) : (y += 1) {
        var x = area.x0;
        x_loop: while (x < area.x1) : (x += 1) {
            const q = apply(inv, @as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5);
            const a = bilinearA8(bm, q[0] - local.x - 0.5, q[1] - local.y - 0.5);
            if (a <= 0) continue :x_loop;
            var cov = std.math.pow(f32, a, 0.8);
            if (cm) |mm| cov *= @as(f32, @floatFromInt(mm.at(x, y))) / 255;
            blendPixel(t, x, y, color, cov);
        }
    }
}

/// The device area of a blurred text run's mask.
pub fn blurredTextArea(t: anytype, m: Mat, clip_bounds: IRect) IRect {
    // Rough device bounds of the run.
    var width: f32 = 0;
    for (t.advances) |a| width += a;
    const sigma = t.blur / 2;
    const pad: i32 = @intFromFloat(@ceil(sigma * 3) + 2);
    const local: RectF = .{ .x = t.x - t.size, .y = t.baseline - t.size * 1.5, .w = width + 2 * t.size, .h = t.size * 2.5 };
    return deviceBounds(m, local).outset(pad).intersect(clip_bounds);
}

pub fn drawBlurredText(r: *Renderer, t: anytype) !void {
    const m = r.matrix();
    const sigma = t.blur / 2;
    const area = blurredTextArea(t, m, r.clipBounds());
    if (area.empty()) return;
    const w: usize = @intCast(area.x1 - area.x0);
    const h: usize = @intCast(area.y1 - area.y0);
    var mask: Mask = .{ .bounds = area, .data = try r.gpa.alloc(u8, w * h) };
    defer r.gpa.free(mask.data);
    fillBytes(mask.data, 0);
    var x = t.x;
    for (t.text, t.advances, 0..) |cp, adv, i| {
        defer x += adv;
        if (cp == '\n' or cp == '\t' or cp == ' ' or cp == 0xA0) continue;
        const fc = if (i < t.fonts.len) r.fonts.face(t.fonts[i]) else r.fonts.glyphFor(t.font, cp).face;
        var gi = fc.glyphIndex(cp);
        if (t.features.len > 0 and gi != 0) gi = r.fonts.applyFeatures(fc, gi, t.features);
        if (gi == 0) continue;
        const dx = x + m[2];
        const px = @floor(dx);
        const sub: u8 = @intFromFloat(@floor((dx - px) * 4));
        const bm = try r.glyph(fc, gi, t.size, sub);
        const bx: i32 = @as(i32, @intFromFloat(px)) + bm.xoff;
        const by: i32 = @as(i32, @intFromFloat(@round(t.baseline + m[5]))) + bm.yoff;
        var yy: i32 = 0;
        while (yy < bm.h) : (yy += 1) {
            var xx: i32 = 0;
            xx_loop: while (xx < bm.w) : (xx += 1) {
                const gx = bx + xx;
                const gy = by + yy;
                if (gx < area.x0 or gy < area.y0 or gx >= area.x1 or gy >= area.y1) continue :xx_loop;
                const idx = @as(usize, @intCast(gy - area.y0)) * w + @as(usize, @intCast(gx - area.x0));
                mask.data[idx] = @max(mask.data[idx], bm.data[@intCast(yy * bm.w + xx)]);
            }
        }
    }
    try blurMask(r.gpa, r.par(), &mask, sigma);
    const tg = r.target();
    const cm = r.clip();
    tg.dirty = tg.dirty.unite(area);
    var yy = area.y0;
    while (yy < area.y1) : (yy += 1) {
        var xx = area.x0;
        xx_loop: while (xx < area.x1) : (xx += 1) {
            const mv = mask.at(xx, yy);
            if (mv == 0) continue :xx_loop;
            var cov = @as(f32, @floatFromInt(mv)) / 255;
            if (cm) |mm| cov *= @as(f32, @floatFromInt(mm.at(xx, yy))) / 255;
            blendPixel(tg, xx, yy, t.color, cov);
        }
    }
}

pub fn drawLine(r: *Renderer, x: anytype) !void {
    const y = @round(x.y);
    const th = x.thickness;
    switch (x.style) {
        .dotted => {
            var px = x.x0;
            while (px < x.x1) : (px += th * 2) {
                try r.fill(.{ .rect = .{ .x = px, .y = y, .w = @min(th, x.x1 - px), .h = th } }, .{ .solid = x.color });
            }
        },
        .dashed => {
            var px = x.x0;
            while (px < x.x1) : (px += th * 6) {
                try r.fill(.{ .rect = .{ .x = px, .y = y, .w = @min(th * 3, x.x1 - px), .h = th } }, .{ .solid = x.color });
            }
        },
        .double => {
            try r.fill(.{ .rect = .{ .x = x.x0, .y = y, .w = x.x1 - x.x0, .h = th } }, .{ .solid = x.color });
            try r.fill(.{ .rect = .{ .x = x.x0, .y = y + 2 * th, .w = x.x1 - x.x0, .h = th } }, .{ .solid = x.color });
        },
        .wavy => {
            // A zig-zag polygon approximating the wave.
            const amp = @max(1, th) * 1.5;
            const period = amp * 4;
            var px = x.x0;
            while (px < x.x1) : (px += period / 2) {
                const up = @mod(@floor((px - x.x0) / (period / 2)), 2) == 0;
                const y0 = if (up) y + amp else y - amp;
                const y1 = if (up) y - amp else y + amp;
                const x1 = @min(px + period / 2, x.x1);
                const pts = [_][2]f32{ .{ px, y0 }, .{ x1, y1 }, .{ x1, y1 + th }, .{ px, y0 + th } };
                try r.fill(.{ .polygon = .{ .pts = &pts } }, .{ .solid = x.color });
            }
        },
        .solid => try r.fill(.{ .rect = .{ .x = x.x0, .y = y, .w = x.x1 - x.x0, .h = th } }, .{ .solid = x.color }),
    }
}

// ----------------------------------------------------------------------
// Markers and native controls

pub fn fillRRect(r: *Renderer, rc: RectF, radius: f32, col: Color) !void {
    const rad = @min(radius, @min(rc.w, rc.h) / 2);
    try r.fill(.{ .rrect = .{ .rect = rc, .radii = @splat(.{ rad, rad }) } }, .{ .solid = col });
}

/// Fills the first `w` px of a pill-shaped track (clipped to its
/// rounded shape: the left end is round, the cut is straight).
pub fn fillTrackPart(r: *Renderer, track: RectF, w: f32, col: Color) !void {
    if (w <= 0) return;
    const rad = @min(track.h / 2, track.w / 2);
    const cut = @min(w, track.w);
    // Right corners only round where the cut reaches the track's end cap.
    const right = @max(0, rad - (track.w - cut));
    const shape: RRect = .{ .rect = .{ .x = track.x, .y = track.y, .w = cut, .h = track.h }, .radii = .{ .{ rad, rad }, .{ right, @min(right, track.h / 2) }, .{ right, @min(right, track.h / 2) }, .{ rad, rad } } };
    try r.fill(.{ .rrect = shape }, .{ .solid = col });
}

pub fn strokeRRect(r: *Renderer, rc: RectF, radius: f32, width: f32, col: Color) !void {
    const rad = @min(radius, @min(rc.w, rc.h) / 2);
    const outer: RRect = .{ .rect = rc, .radii = @splat(.{ rad, rad }) };
    const inner = insetRRect(outer, width, width, width, width);
    try r.fill(.{ .ring = .{ .outer = outer, .inner = inner } }, .{ .solid = col });
}

pub fn fillEllipse(r: *Renderer, rc: RectF, col: Color) !void {
    try r.fill(.{ .ellipse = .{ .cx = rc.x + rc.w / 2, .cy = rc.y + rc.h / 2, .rx = rc.w / 2, .ry = rc.h / 2 } }, .{ .solid = col });
}

pub fn fillPolygon(r: *Renderer, pts: []const [2]f32, col: Color) !void {
    try r.fill(.{ .polygon = .{ .pts = pts } }, .{ .solid = col });
}

pub fn drawMarker(r: *Renderer, rc: RectF, kind: dl.MarkerKind, color: Color) !void {
    switch (kind) {
        .disc => try r.fillEllipse(rc, color),
        .circle => {
            const outer: RRect = .{ .rect = rc, .radii = @splat(.{ rc.w / 2, rc.h / 2 }) };
            const inner = insetRRect(outer, 1, 1, 1, 1);
            try r.fill(.{ .ring = .{ .outer = outer, .inner = inner } }, .{ .solid = color });
        },
        .square => try r.fill(.{ .rect = rc }, .{ .solid = color }),
        .disclosure_closed => {
            const pts = [_][2]f32{ .{ rc.x, rc.y }, .{ rc.x + rc.w * 0.866, rc.y + rc.h / 2 }, .{ rc.x, rc.y + rc.h } };
            try r.fillPolygon(&pts, color);
        },
        .disclosure_open => {
            const pts = [_][2]f32{ .{ rc.x, rc.y }, .{ rc.x + rc.w, rc.y }, .{ rc.x + rc.w / 2, rc.y + rc.h * 0.866 } };
            try r.fillPolygon(&pts, color);
        },
    }
}

/// Native control look (Chromium's "refreshed" controls on Windows, light theme).
pub fn drawControl(r: *Renderer, ctl: anytype) !void {
    const rc: RectF = ctl.rect;
    const border = if (ctl.disabled) Color.rgba(118, 118, 118, 77) else Color.rgb(118, 118, 118);
    const accent = ctl.accent orelse Color.rgb(0, 117, 255);
    switch (ctl.kind) {
        .text_field, .textarea, .list_box => {
            if (ctl.dark) {
                try r.fillRRect(rc, 2, Color.rgb(59, 59, 59));
                try r.strokeRRect(rc, 2, 1, Color.rgb(133, 133, 133));
            } else {
                try r.fillRRect(rc, 2, if (ctl.disabled) Color.rgba(250, 250, 250, 255) else Color.white);
                try r.strokeRRect(rc, 2, 1, border);
            }
            if (ctl.resizer) {
                // Chromium's resize grip: two diagonal lines.
                const grip = Color.rgb(102, 102, 102);
                const rx = rc.x + rc.w;
                const by = rc.y + rc.h;
                for (0..7) |k| {
                    const fk: f32 = @floatFromInt(k);
                    try r.fill(.{ .rect = .{ .x = rx - 10 + fk, .y = by - 4 - fk, .w = 1, .h = 1 } }, .{ .solid = grip });
                    if (k < 3) try r.fill(.{ .rect = .{ .x = rx - 6 + fk, .y = by - 4 - fk, .w = 1, .h = 1 } }, .{ .solid = grip });
                }
            }
        },
        .select_menu, .select_arrow => {
            if (ctl.kind == .select_menu) {
                try r.fillRRect(rc, 2, Color.white);
                try r.strokeRRect(rc, 2, 1, border);
            }
            const cx = rc.x + rc.w - 8.25;
            const cy = rc.y + rc.h / 2;
            const arrow = if (ctl.disabled) Color.rgba(16, 16, 16, 77) else Color.rgb(16, 16, 16);
            const pts = [_][2]f32{ .{ cx - 4.6, cy - 1.6 }, .{ cx - 3.3, cy - 2.9 }, .{ cx, cy + 0.4 }, .{ cx + 3.3, cy - 2.9 }, .{ cx + 4.6, cy - 1.6 }, .{ cx, cy + 3.0 } };
            try r.fillPolygon(&pts, arrow);
        },
        .button => {
            if (ctl.dark) {
                try r.fillRRect(rc, 3, Color.rgb(107, 107, 107));
                return;
            }
            const bg = if (ctl.disabled) Color.rgba(239, 239, 239, 77) else Color.rgb(239, 239, 239);
            try r.fillRRect(rc, 3, bg);
            try r.strokeRRect(rc, 3, 1, border);
        },
        .color_well => {
            try r.fillRRect(rc, 2, Color.rgb(239, 239, 239));
            try r.strokeRRect(rc, 2, 1, border);
            try r.fill(.{ .rect = .{ .x = rc.x + 8, .y = rc.y + 6, .w = @max(0, rc.w - 16), .h = @max(0, rc.h - 12) } }, .{ .solid = Color.black });
        },
        .range => {
            // An 8px rounded track filled with the accent color up to
            // the 16px thumb.
            const track: RectF = .{ .x = rc.x + 1, .y = rc.y + rc.h / 2 - 4, .w = @max(0, rc.w - 2), .h = 8 };
            const track_bg = if (ctl.dark) Color.rgb(59, 59, 59) else Color.rgb(239, 239, 239);
            const track_border = if (ctl.dark) Color.rgb(133, 133, 133) else Color.rgb(178, 178, 178);
            try r.fillRRect(track, 4, track_bg);
            try r.strokeRRect(track, 4, 1, track_border);
            const frac = ctl.value orelse 0.5;
            const cx = rc.x + 8 + @max(0, rc.w - 16) * frac;
            try r.fillTrackPart(track, cx - track.x, accent);
            try r.fillEllipse(.{ .x = cx - 8, .y = rc.y + rc.h / 2 - 8, .w = 16, .h = 16 }, accent);
        },
        .checkbox => {
            // The glyph is centered in a larger box.
            const box: RectF = .{ .x = rc.x + @max(0, (rc.w - 13) / 2), .y = rc.y + @max(0, (rc.h - 13) / 2), .w = 13, .h = 13 };
            if (ctl.checked) {
                try r.fillRRect(box, 2, accent);
                const pts = [_][2]f32{ .{ box.x + 2.5, box.y + 6.5 }, .{ box.x + 4, box.y + 5 }, .{ box.x + 5.5, box.y + 7 }, .{ box.x + 10, box.y + 2.5 }, .{ box.x + 11.5, box.y + 4 }, .{ box.x + 5.5, box.y + 10 } };
                try r.fillPolygon(&pts, Color.white);
            } else {
                try r.fillRRect(box, 2, Color.white);
                try r.strokeRRect(box, 2, 1, border);
            }
        },
        .radio => {
            // The glyph is centered in a larger box.
            const box: RectF = .{ .x = rc.x + @max(0, (rc.w - 13) / 2), .y = rc.y + @max(0, (rc.h - 13) / 2), .w = 13, .h = 13 };
            if (ctl.checked) {
                // A thin accent ring, a white gap and an accent dot.
                try r.fillEllipse(box, accent);
                try r.fillEllipse(.{ .x = box.x + 1.25, .y = box.y + 1.25, .w = 10.5, .h = 10.5 }, Color.white);
                try r.fillEllipse(.{ .x = box.x + 2.25, .y = box.y + 2.25, .w = 8.5, .h = 8.5 }, accent);
            } else {
                try r.fillEllipse(box, border);
                try r.fillEllipse(.{ .x = box.x + 1, .y = box.y + 1, .w = 11, .h = 11 }, Color.white);
            }
        },
        .progress, .meter => {
            const track: RectF = .{ .x = rc.x, .y = rc.y + rc.h * 0.25, .w = rc.w, .h = rc.h * 0.5 };
            try r.fillRRect(track, track.h / 2, if (ctl.dark) Color.rgb(59, 59, 59) else Color.rgb(239, 239, 239));
            try r.strokeRRect(track, track.h / 2, 1, if (ctl.dark) Color.rgb(133, 133, 133) else Color.rgb(178, 178, 178));
            if (ctl.value) |val| {
                const fill_color = if (ctl.kind == .progress) accent else switch (ctl.meter_level) {
                    0 => Color.rgb(16, 124, 16),
                    1 => Color.rgb(255, 185, 0),
                    else => Color.rgb(209, 52, 56),
                };
                const fw = track.w * val;
                if (fw > 0) try r.fillTrackPart(track, fw, fill_color);
            } else if (ctl.kind == .progress) {
                // Indeterminate: the animated bar at its start (a fifth
                // of the track at the left end).
                try r.fillTrackPart(track, track.w * 0.2, accent);
            }
        },
    }
}
