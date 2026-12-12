//! The painter's content: text, list markers, replaced elements and form
//! controls.

const std = @import("std");
const control_layout = @import("../layout/control.zig");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const v = @import("../css/values.zig");
const Color = v.Color;
const ComputedStyle = @import("../style/computed.zig").ComputedStyle;
const unit = @import("../layout/unit.zig");
const LU = unit.LU;
const box_mod = @import("../layout/box.zig");
const Box = box_mod.Box;
const layout = @import("../layout/layout.zig");
const inline_mod = @import("../layout/inline.zig");
const control_mod = @import("../layout/control.zig");
const selector = @import("../css/selector.zig");
const fieldtext = @import("fieldtext.zig");
const dl = @import("display_list.zig");
const painter = @import("painter.zig");
const painter_geometry = @import("painter_geometry.zig");
const painter_decorations = @import("painter_decorations.zig");
const Command = dl.Command;
const ControlKind = dl.ControlKind;
const MarkerKind = dl.MarkerKind;
const Painter = painter.Painter;
const RectF = dl.RectF;
const borderRRect = painter_geometry.borderRRect;
const borderRect = painter_geometry.borderRect;
const contentRRect = painter_geometry.contentRRect;
const paddingRRect = painter_geometry.paddingRRect;
const posOffset = painter_geometry.posOffset;
const visible = painter_decorations.visible;

// ------------------------------------------------------------------
// Text

pub fn paintText(p: *Painter, container: *Box, f: inline_mod.Fragment) !void {
    const b = f.box;
    if (!visible(b) or f.text.len == 0) return;
    const font = f.font orelse return;
    const x = unit.toPx(container.abs_x + f.rect.x);
    const baseline = unit.toPx(container.abs_y + f.baseline);
    const s = f.style orelse b.style;
    // Shadows, last listed painted first.
    var i = s.rare.text_shadow.len;
    while (i > 0) {
        i -= 1;
        const sh = s.rare.text_shadow[i];
        if (sh.color.isTransparent()) continue;
        try p.add(.{ .text = .{ .x = x + sh.x, .baseline = baseline + sh.y, .font = font.id, .size = font.size, .color = sh.color.toRgba(), .text = f.text, .advances = f.advances, .fonts = f.fonts, .blur = sh.blur, .features = font.features } });
    }
    try p.add(.{ .text = .{
        .x = x,
        .baseline = baseline,
        .font = font.id,
        .size = font.size,
        .color = s.color.toRgba(),
        .text = f.text,
        .advances = f.advances,
        .fonts = f.fonts,
        .features = font.features,
    } });
    // Decorations from this text's decorating ancestors.
    var width: f32 = 0;
    for (f.advances, f.text) |a, ch| {
        if (ch != '\n') width += a;
    }
    var anc: ?*Box = b.parent;
    while (anc) |a| : (anc = a.parent) {
        const dl_ = a.style.text_decoration_line;
        if (dl_.any()) {
            const df = try layoutFont(p, a);
            const as = a.style;
            var thickness = @max(1.0, @round(df.raw.underline_thickness));
            switch (as.rare.text_decoration_thickness) {
                .lp => |l| thickness = @max(1.0, @round(l.resolve(as.font_size))),
                .from_font, .auto => {},
            }
            const col = as.text_decoration_color.toRgba();
            if (dl_.underline) {
                var off = @max(1.0, @round(-df.raw.underline_position));
                switch (as.rare.text_underline_offset) {
                    .lp => |l| off = l.resolve(as.font_size),
                    .auto => {},
                }
                try p.add(.{ .line = .{ .x0 = x, .x1 = x + width, .y = baseline + off, .thickness = thickness, .color = col, .style = as.text_decoration_style } });
            }
            if (dl_.line_through) {
                const asc = unit.toPx(df.ascent);
                const y = baseline - @floor(asc / 3.0) - @floor(asc / 6.0);
                try p.add(.{ .line = .{ .x0 = x, .x1 = x + width, .y = y, .thickness = thickness, .color = col, .style = as.text_decoration_style } });
            }
            if (dl_.overline) {
                try p.add(.{ .line = .{ .x0 = x, .x1 = x + width, .y = baseline - unit.toPx(df.ascent), .thickness = thickness, .color = col, .style = as.text_decoration_style } });
            }
            // The UA's spelling (red wavy) and grammar (blue double)
            // markers, just below the baseline.
            if (dl_.spelling_error) {
                try p.add(.{ .line = .{ .x0 = x, .x1 = x + width, .y = baseline + 1.5, .thickness = 1, .color = .{ .r = 255, .g = 0, .b = 0, .a = 255 }, .style = .wavy, .ua_marker = true } });
            }
            if (dl_.grammar_error) {
                try p.add(.{ .line = .{ .x0 = x, .x1 = x + width, .y = baseline + 1, .thickness = 1, .color = .{ .r = 51, .g = 85, .b = 255, .a = 255 }, .style = .double, .ua_marker = true } });
            }
        }
        // Decorations propagate only through inline boxes to their block.
        if (a.kind != .inline_box) break;
    }
}

pub fn paintMarkerRaw(p: *Painter, m: *Box, li: *Box) !void {
    if (!m.laid_out or !visible(m)) return;
    if (m.ext().marker_image) |img_set| {
        const img = img_set.resolved();
        const r = RectF.fromLU(m.abs_x, m.abs_y, m.width, m.height);
        switch (img) {
            .url => |u| try p.add(.{ .image = .{ .rect = r, .url = u } }),
            .gradient => |g| {
                const rg = try p.resolveGradient(g, r.w, r.h);
                try p.add(.{ .gradient = .{ .gradient = rg, .tiling = .{ .area = r, .tile = r, .step_x = r.w, .step_y = r.h, .repeat_x = false, .repeat_y = false } } });
            },
            .none, .image_set => {},
        }
        return;
    }
    const t = li.style.rare.list_style_type;
    const ascent = if (m.first_baseline) |fb| fb else m.height;
    if (t.isSymbol() and m.generated_text == null) {
        // zlinter-disable-next-line require_exhaustive_enum_switch - isSymbol(): only the five symbol keywords of the list-style vocabulary reach here
        const kind: MarkerKind = switch (t.kw().?) {
            .disc => .disc,
            .circle => .circle,
            .square => .square,
            .disclosure_open => .disclosure_open,
            else => .disclosure_closed,
        };
        const asc_px: f32 = @floor(unit.toPx(ascent));
        const r: RectF = if (kind == .disclosure_open or kind == .disclosure_closed) blk: {
            const size = unit.toPx(layout.disclosureSize(m.style));
            break :blk .{ .x = unit.toPx(m.abs_x), .y = unit.toPx(m.abs_y) + asc_px - size, .w = size, .h = size };
        } else blk: {
            const a: i32 = @intFromFloat(asc_px);
            const bullet: f32 = @floatFromInt(@divTrunc(@divTrunc(a * 2, 3) + 1, 2));
            const top: f32 = @floatFromInt(@divTrunc(3 * (a - @divTrunc(a * 2, 3)), 2));
            break :blk .{ .x = unit.toPx(m.abs_x) + 1, .y = unit.toPx(m.abs_y) + top, .w = bullet, .h = bullet };
        };
        try p.add(.{ .marker = .{ .rect = r, .kind = kind, .color = m.style.color.toRgba() } });
        return;
    }
    // Text marker ("1. ").
    const label = m.generated_text orelse return;
    var cps: std.ArrayList(u21) = .empty;
    errdefer cps.deinit(p.arena);
    var it = std.unicode.Utf8View.initUnchecked(label).iterator();
    while (it.nextCodepoint()) |cp| try cps.append(p.arena, cp);
    const adv = try p.arena.alloc(f32, cps.items.len);
    const f = try layoutFont(p, m);
    p.text.shape(f.id, f.size, cps.items, adv, null);
    try p.add(.{ .text = .{
        .x = unit.toPx(m.abs_x),
        .baseline = unit.toPx(m.abs_y + ascent),
        .font = f.id,
        .size = f.size,
        .color = m.style.color.toRgba(),
        .text = cps.items,
        .advances = adv,
    } });
}

// ------------------------------------------------------------------
// Replaced elements and controls

pub fn paintReplacedRaw(p: *Painter, b: *Box) !void {
    if (!visible(b) or !b.laid_out) return;
    if (b.ext().image_url) |u| {
        const content = contentRRect(b);
        try p.add(.{ .image = .{ .rect = content.rect, .url = u } });
        return;
    }
    const n = b.node orelse return;
    const e = &n.data.element;
    const content = contentRRect(b);
    // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: only images, objects and video paint content here
    switch (e.tag) {
        .img, .input, .object => {
            const src = (if (e.tag == .object) e.getAttribute("data") else e.getAttribute("src")) orelse return;
            const nat = p.imageSize(src) orelse return;
            const dest = objectFitRect(b.style, content.rect, nat);
            const clip = !content.isRect() or dest.x < content.rect.x - 0.01 or dest.y < content.rect.y - 0.01 or dest.right() > content.rect.right() + 0.01 or dest.bottom() > content.rect.bottom() + 0.01;
            if (clip) try p.add(.{ .push_clip = .{ .rrect = content } });
            try p.add(.{ .image = .{ .rect = dest, .url = src, .pixelated = b.style.image_rendering == .pixelated or b.style.image_rendering == .crisp_edges } });
            if (clip) try p.add(.pop_clip);
        },
        .video => try p.add(.{ .video = .{ .rect = content.rect } }),
        else => {},
    }
}

fn objectFitRect(s: *const ComputedStyle, box: RectF, nat: [2]f32) RectF {
    if (nat[0] <= 0 or nat[1] <= 0) return box;
    var w = box.w;
    var h = box.h;
    switch (s.object_fit) {
        .fill => {},
        .contain, .cover => {
            const sx = box.w / nat[0];
            const sy = box.h / nat[1];
            const sc = if (s.object_fit == .contain) @min(sx, sy) else @max(sx, sy);
            w = nat[0] * sc;
            h = nat[1] * sc;
        },
        .none => {
            w = nat[0];
            h = nat[1];
        },
        .scale_down => {
            const sc = @min(1, @min(box.w / nat[0], box.h / nat[1]));
            w = nat[0] * sc;
            h = nat[1] * sc;
        },
    }
    const x = box.x + posOffset(s.rare.object_position.x, box.w, w);
    const y = box.y + posOffset(s.rare.object_position.y, box.h, h);
    return .{ .x = x, .y = y, .w = w, .h = h };
}

pub fn paintControl(p: *Painter, b: *Box) Allocator.Error!void {
    if (!visible(b) or !b.laid_out) return;
    p.current_dark = b.style.dark;
    defer p.current_dark = false;
    const n = b.node.?;
    const e = &n.data.element;
    const disabled = selector.isDisabledFormControl(n);
    const rect = borderRect(b);
    const s = b.style;
    const native = s.appearance != .none and !control_layout.isStyledControl(s, b.control);
    const bb = borderRRect(b);
    if (!native) {
        // appearance: none: the CSS box (background, border) is drawn.
        try p.paintShadows(b, bb, false);
        try p.paintBackground(b, s, bb, rect);
        try p.paintShadows(b, bb, true);
        try p.paintBorder(b, rect, bb.radii, true, true);
    }
    const accent: ?Color = if (s.rare.accent_color) |c| c.toRgba() else null;
    // Like Chromium, an accent color with too little contrast against
    // the light control background switches the control to dark.
    if (accent) |ac| if (!p.current_dark and contrastWithWhite(ac) < 3) {
        p.current_dark = true;
    };
    switch (b.control) {
        .text_field, .password_field, .file, .color, .range, .date_time => {
            if (b.control == .file) try p.paintFileButton(b, disabled);
            if (native) {
                if (b.control == .file or b.control == .date_time) {
                    try p.paintBackground(b, s, bb, rect);
                    try p.paintBorder(b, rect, bb.radii, true, true);
                } else {
                    const kind: ControlKind = if (b.control == .range) .range else if (b.control == .color) .color_well else .text_field;
                    const value: ?f32 = if (kind == .range) rangeFraction(e) else null;
                    try p.add(.{ .control = .{ .kind = kind, .rect = rect, .disabled = disabled, .accent = accent, .value = value } });
                }
            }
            if (b.control == .range or b.control == .color) return;
            const value = e.currentValue();
            const editing = if (e.form) |f| f.focused else false;
            if ((value != null and value.?.len > 0) or editing) {
                if (b.control == .text_field or b.control == .password_field) {
                    const ft = try fieldtext.compute(p.arena, b, p.text, value orelse "", b.control == .password_field);
                    // (Empty and focused: the placeholder shows under
                    // the caret.)
                    if (ft.cps.len == 0) if (e.getAttribute("placeholder")) |ph| {
                        try p.controlText(b, ph, if (disabled) s.color.toRgba() else Color.rgb(117, 117, 117), b.border.left + b.padding.left, .left);
                    };
                    try p.paintFieldText(b, e, ft);
                    return;
                }
            }
            var label: []const u8 = "";
            var col = s.color.toRgba();
            // (An empty value, set or typed and erased, shows the
            // placeholder too.)
            if (value != null and value.?.len > 0) {
                label = value.?;
            } else if (e.getAttribute("placeholder")) |ph| {
                label = ph;
                col = if (disabled) s.color.toRgba() else Color.rgb(117, 117, 117);
            }
            try p.controlText(b, label, col, b.border.left + b.padding.left, .left);
        },
        .checkbox, .radio => {
            if (native) try p.add(.{ .control = .{ .kind = if (b.control == .checkbox) .checkbox else .radio, .rect = rect, .checked = e.isChecked(), .disabled = disabled, .accent = accent } });
        },
        .permission => {
            if (native) {
                try p.paintBackground(b, s, bb, rect);
                try p.paintBorder(b, rect, bb.radii, true, true);
            }
            const icon = unit.fromPx(1.3 * s.font_size);
            try p.controlText(b, b.generated_text orelse "", s.color.toRgba(), b.border.left + b.padding.left + icon + unit.fromInt(5), .left);
        },
        .push_button => {
            if (native) try p.add(.{ .control = .{ .kind = .button, .rect = rect, .disabled = disabled } });
            try p.controlText(b, b.generated_text orelse "", s.color.toRgba(), 0, .center);
        },
        .select_menu => {
            const auto = s.appearance != .none;
            if (native) {
                try p.add(.{ .control = .{ .kind = .select_menu, .rect = rect, .disabled = disabled } });
            } else if (auto) {
                // A styled select keeps its arrow (Blink's menulist-button).
                try p.add(.{ .control = .{ .kind = .select_arrow, .rect = rect, .disabled = disabled } });
            }
            if (control_mod.selectedOption(n)) |opt| {
                const label = try control_mod.optionLabel(p.arena, opt);
                const pad: LU = if (auto) unit.fromInt(control_mod.menulist_padding_start) else 0;
                try p.controlText(b, label, s.color.toRgba(), b.border.left + b.padding.left + pad, .left);
            }
        },
        .select_list_box => {
            if (native) try p.add(.{ .control = .{ .kind = .list_box, .rect = rect, .disabled = disabled } });
            try p.paintListBoxOptions(b);
        },
        .textarea => {
            if (native) try p.add(.{ .control = .{ .kind = .textarea, .rect = rect, .disabled = disabled, .resizer = s.resize != .none } });
            try p.textareaText(b);
        },
        .meter => if (native) {
            const m = meterValue(e);
            try p.add(.{ .control = .{ .kind = .meter, .rect = rect, .value = m.frac, .meter_level = m.level } });
        },
        .progress => if (native) try p.add(.{ .control = .{ .kind = .progress, .rect = rect, .value = progressFraction(e), .accent = accent } }),
    }
}

/// The options of a list box (selection backgrounds and labels),
/// clipped to its padding box.
pub fn paintListBoxOptions(p: *Painter, b: *Box) !void {
    try p.add(.{ .push_clip = .{ .rrect = paddingRRect(b) } });
    var floats: std.ArrayList(*Box) = .empty;
    errdefer floats.deinit(p.arena);
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        try p.paintDecorations(ch);
        try p.paintBlocks(ch, &floats);
        try p.paintInline(ch);
    }
    try p.add(.pop_clip);
}

/// The "Choose File" button of a file input: native, or the CSS box of a
/// styled ::file-selector-button.
pub fn paintFileButton(p: *Painter, b: *Box, disabled: bool) !void {
    const fb = control_mod.fileButton(b);
    if (!fb.shown) return;
    const content_h = b.height - b.border.vertical() - b.padding.vertical();
    var btn: Box = .{ .kind = .control, .style = b.ext().button_style orelse b.style, .control = .push_button, .laid_out = true };
    btn.abs_x = b.abs_x + b.border.left + b.padding.left;
    btn.abs_y = b.abs_y + b.border.top + b.padding.top;
    btn.width = b.ext().file_button_w;
    btn.height = content_h;
    const bs = btn.style;
    btn.border = .{ .top = unit.fromPx(bs.border_top_width), .right = unit.fromPx(bs.border_right_width), .bottom = unit.fromPx(bs.border_bottom_width), .left = unit.fromPx(bs.border_left_width) };
    const rect = borderRect(&btn);
    if (b.ext().button_style == null or !control_mod.isStyledControl(bs, .push_button)) {
        try p.add(.{ .control = .{ .kind = .button, .rect = rect, .disabled = disabled } });
        return;
    }
    const bb = borderRRect(&btn);
    try p.paintBackground(&btn, bs, bb, rect);
    try p.paintBorder(&btn, rect, bb.radii, true, true);
}

/// The text of a box and its descendants as text commands (for
/// background-clip: text).
pub fn textRuns(p: *Painter, b: *Box) ![]const Command {
    var out: std.ArrayList(Command) = .empty;
    errdefer out.deinit(p.arena);
    try p.collectTextRuns(b, &out);
    return out.items;
}

pub fn collectTextRuns(p: *Painter, b: *Box, out: *std.ArrayList(Command)) !void {
    if (b.ifc) |ifc| for (ifc.fragments) |f| {
        if (f.kind != .text or f.text.len == 0) continue;
        const font = f.font orelse continue;
        try out.append(p.arena, .{ .text = .{
            .x = unit.toPx(b.abs_x + f.rect.x),
            .baseline = unit.toPx(b.abs_y + f.baseline),
            .font = font.id,
            .size = font.size,
            .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
            .text = f.text,
            .advances = f.advances,
            .fonts = f.fonts,
            .features = font.features,
        } });
    };
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.kind == .text or ch.kind == .inline_box) continue;
        try p.collectTextRuns(ch, out);
    }
}

/// WCAG contrast ratio of a color against white.
fn contrastWithWhite(col: Color) f32 {
    const lin = struct {
        fn f(c8: u8) f32 {
            const x = @as(f32, @floatFromInt(c8)) / 255;
            return if (x <= 0.04045) x / 12.92 else std.math.pow(f32, (x + 0.055) / 1.055, 2.4);
        }
    }.f;
    const l = 0.2126 * lin(col.r) + 0.7152 * lin(col.g) + 0.0722 * lin(col.b);
    return 1.05 / (l + 0.05);
}

const Align = enum { left, center };

/// Single line of text inside a control, vertically centered.
pub fn controlText(p: *Painter, b: *Box, label: []const u8, col: Color, x_off: LU, alignment: Align) !void {
    if (label.len == 0) return;
    const f = try layoutFont(p, b);
    var cps: std.ArrayList(u21) = .empty;
    errdefer cps.deinit(p.arena);
    var it = std.unicode.Utf8View.initUnchecked(label).iterator();
    while (it.nextCodepoint()) |cp| try cps.append(p.arena, cp);
    const adv = try p.arena.alloc(f32, cps.items.len);
    p.text.shape(f.id, f.size, cps.items, adv, null);
    var w: f32 = 0;
    for (adv) |a| w += a;
    var x = unit.toPx(b.abs_x + x_off);
    if (alignment == .center) x = unit.toPx(b.abs_x) + (unit.toPx(b.width) - w) / 2;
    const baseline = unit.toPx(b.abs_y + control_mod.baseline(b));
    try p.add(.{ .text = .{ .x = x, .baseline = baseline, .font = f.id, .size = f.size, .color = col, .text = cps.items, .advances = adv } });
}

pub fn textareaText(p: *Painter, b: *Box) !void {
    const n = b.node.?;
    const e = n.asElement().?;
    const raw = if (e.form) |f| (if (f.value) |val| val.items else try n.textContent(p.arena)) else try n.textContent(p.arena);
    const editing = if (e.form) |f| f.focused else false;
    // Empty: the placeholder (wrapped as text would be; under the caret
    // when focused).
    if (raw.len == 0) if (e.getAttribute("placeholder")) |ph| if (ph.len > 0) {
        const disabled = e.hasAttribute("disabled");
        const col = if (disabled) b.style.color.toRgba() else Color.rgb(117, 117, 117);
        const pt = try fieldtext.compute(p.arena, b, p.text, ph, false);
        const lines_h = @as(f32, @floatFromInt(pt.lines.len)) * pt.line_h;
        const clip = lines_h > pt.height + 0.01;
        if (clip) try p.add(.{ .push_clip = .{ .rrect = .{ .rect = .{ .x = pt.left, .y = pt.top, .w = pt.width, .h = pt.height } } } });
        for (pt.lines, 0..) |l, li| {
            if (l.end == l.start) continue;
            try p.add(.{ .text = .{ .x = pt.left, .baseline = pt.lineBaseline(li), .font = pt.font, .size = pt.size, .color = col, .text = pt.cps[l.start..l.end], .advances = pt.adv[l.start..l.end] } });
        }
        if (clip) try p.add(.pop_clip);
    };
    if (raw.len == 0 and !editing) return;
    const ft = try fieldtext.compute(p.arena, b, p.text, raw, false);
    try p.paintFieldText(b, e, ft);
}

/// A text field's text: clipped to the content box (when it overflows
/// or is being edited) and scrolled, with the selection (Highlight,
/// HighlightText) and the caret when it is focused.
pub fn paintFieldText(p: *Painter, b: *Box, e: *const dom.Element, ft: fieldtext.FieldText) !void {
    const s = b.style;
    const f = e.form;
    const focused = if (f) |x| x.focused else false;
    const sx: f32 = if (f) |x| x.scroll_x else 0;
    const sy: f32 = if (f) |x| x.scroll_y else 0;
    const lines_h = @as(f32, @floatFromInt(ft.lines.len)) * ft.line_h;
    const overflow = ft.contentWidth() > ft.width + 0.01 or (ft.multiline and lines_h > ft.height + 0.01);
    const clip = focused or overflow or sx != 0 or sy != 0;
    const content: RectF = .{ .x = ft.left, .y = ft.top, .w = ft.width, .h = ft.height };
    if (clip) try p.add(.{ .push_clip = .{ .rrect = .{ .rect = content } } });
    var sel0: u32 = 0;
    var sel1: u32 = 0;
    if (focused) if (f) |x| {
        sel0 = ft.cpOfByte(@min(x.selection_start, x.selection_end));
        sel1 = ft.cpOfByte(@max(x.selection_start, x.selection_end));
    };
    const sel_bg = Color.rgb(0, 120, 215);
    const sel_fg = Color.white;
    const half_leading = (ft.line_h - (ft.ascent + ft.descent)) / 2;
    for (ft.lines, 0..) |l, li| {
        const base = ft.lineBaseline(li) - sy;
        const x0 = ft.left - sx;
        // The selected part of the line (a line break selected shows as
        // a little space).
        var sel_rect: ?RectF = null;
        if (sel1 > sel0 and sel0 <= l.end and sel1 >= l.start) {
            const a = @max(sel0, l.start);
            const z = @min(sel1, l.end);
            var xa = ft.xOf(a);
            var xz = ft.xOf(z);
            if (sel1 > l.end and li + 1 < ft.lines.len) xz += ft.size / 4;
            if (xz > xa) {
                if (xz - xa < 0.5) xa -= 0.5;
                sel_rect = .{ .x = x0 + xa, .y = base - ft.ascent - half_leading, .w = xz - xa, .h = ft.line_h };
                try p.add(.{ .rect = .{ .rect = sel_rect.?, .color = sel_bg } });
            }
        }
        if (l.end == l.start) continue;
        const t: Command = .{ .text = .{ .x = x0, .baseline = base, .font = ft.font, .size = ft.size, .color = s.color.toRgba(), .text = ft.cps[l.start..l.end], .advances = ft.adv[l.start..l.end] } };
        try p.add(t);
        if (sel_rect) |sr| {
            var st = t;
            st.text.color = sel_fg;
            try p.add(.{ .push_clip = .{ .rrect = .{ .rect = sr } } });
            try p.add(st);
            try p.add(.pop_clip);
        }
    }
    const readonly = e.hasAttribute("readonly") or e.hasAttribute("disabled");
    if (focused and f.?.caret_on and sel0 == sel1 and !readonly) {
        const li = ft.lineOf(sel0);
        const cx = @floor(ft.left - sx + ft.xOf(sel0));
        const base = ft.lineBaseline(li) - sy;
        const col = if (s.rare.caret_color) |cc| cc.toRgba() else s.color.toRgba();
        try p.add(.{ .rect = .{ .rect = .{ .x = cx, .y = base - ft.ascent, .w = 1, .h = ft.ascent + ft.descent }, .color = col } });
    }
    if (clip) try p.add(.pop_clip);
    // The touch handles (outside the field's clip: they hang below).
    if (focused and f.?.handle) {
        const col = if (s.rare.caret_color) |cc| cc.toRgba() else if (s.rare.accent_color) |ac| ac.toRgba() else Color.rgb(0, 120, 215);
        const size = fieldtext.handle_size;
        const r = size / 2;
        const a = @min(f.?.selection_start, f.?.selection_end);
        const z = @max(f.?.selection_start, f.?.selection_end);
        if (sel0 == sel1) {
            if (!readonly) if (ft.handleAt(f.?.selection_end, sx, sy, .caret)) |h| {
                const k = std.math.sqrt1_2;
                try p.add(.{ .push_transform = .{ .m = .{ k, -k, h.tip[0], k, k, h.tip[1], 0, 0, 1 } } });
                try p.add(.{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = size, .h = size }, .color = col, .radii = .{ .{ 0, 0 }, .{ r, r }, .{ r, r }, .{ r, r } } } });
                try p.add(.pop_transform);
            };
        } else {
            if (ft.handleAt(a, sx, sy, .start)) |h| try p.add(.{ .rect = .{ .rect = .{ .x = h.tip[0] - size, .y = h.tip[1], .w = size, .h = size }, .color = col, .radii = .{ .{ r, r }, .{ 0, 0 }, .{ r, r }, .{ r, r } } } });
            if (ft.handleAt(z, sx, sy, .end)) |h| try p.add(.{ .rect = .{ .rect = .{ .x = h.tip[0], .y = h.tip[1], .w = size, .h = size }, .color = col, .radii = .{ .{ 0, 0 }, .{ r, r }, .{ r, r }, .{ r, r } } } });
        }
    }
}
pub fn blendOverWhite(c: Color) Color {
    const a: f32 = @as(f32, @floatFromInt(c.a)) / 255;
    const f = struct {
        fn f(x: u8, al: f32) u8 {
            return @intFromFloat(@round(@as(f32, @floatFromInt(x)) * al + 255 * (1 - al)));
        }
    }.f;
    return Color.rgb(f(c.r, a), f(c.g, a), f(c.b, a));
}

/// Where a range slider's thumb is, from 0 (min) to 1 (max).
fn rangeFraction(e: *const dom.Element) f32 {
    const min = attrFloat(e, "min") orelse 0;
    const max = @max(min, attrFloat(e, "max") orelse 100);
    const val = std.math.clamp(valueFloat(e) orelse (min + (max - min) / 2), min, max);
    return if (max > min) (val - min) / (max - min) else 0;
}

/// How full a <meter> is (0 to 1), and its level: 0 optimum, 1
/// suboptimum, 2 even less good.
fn meterValue(e: *const dom.Element) struct { frac: f32, level: u8 } {
    const min = attrFloat(e, "min") orelse 0;
    const max = @max(attrFloat(e, "max") orelse 1, min);
    const val = std.math.clamp(attrFloat(e, "value") orelse 0, min, max);
    const low = std.math.clamp(attrFloat(e, "low") orelse min, min, max);
    const high = std.math.clamp(attrFloat(e, "high") orelse max, low, max);
    const optimum = std.math.clamp(attrFloat(e, "optimum") orelse (min + max) / 2, min, max);
    const level: u8 = if (optimum < low)
        (if (val <= low) 0 else if (val <= high) 1 else 2)
    else if (optimum > high)
        (if (val >= high) 0 else if (val >= low) 1 else 2)
    else
        (if (val >= low and val <= high) 0 else 1);
    return .{ .frac = if (max > min) (val - min) / (max - min) else 0, .level = level };
}

/// How far a <progress> is (0 to 1); null: indeterminate.
fn progressFraction(e: *const dom.Element) ?f32 {
    const val = attrFloat(e, "value") orelse return null;
    const max = attrFloat(e, "max") orelse 1;
    return if (max > 0) std.math.clamp(val / max, 0, 1) else 0;
}

/// An input's current value as a number (a range slider's position).
fn valueFloat(e: *const dom.Element) ?f32 {
    const s = e.currentValue() orelse return null;
    return finiteFloat(s);
}

fn attrFloat(e: *const dom.Element, name: []const u8) ?f32 {
    const s = e.getAttribute(name) orelse return null;
    return finiteFloat(s);
}

/// A number attribute's value (parseFloat takes "nan" and "inf", which
/// aren't valid floating-point numbers in HTML).
fn finiteFloat(s: []const u8) ?f32 {
    const x = std.fmt.parseFloat(f32, std.mem.trim(u8, s, " \t\n\r")) catch return null;
    return if (std.math.isFinite(x)) x else null;
}

/// Font info for a box's style (re-resolved through the text backend).
fn layoutFont(p: *Painter, b: *Box) !*const layout.FontInfo {
    const s = b.ext().label_style orelse b.style;
    const id = p.text.resolveFont(.{ .families = s.font_family, .weight = s.fontWeight(), .italic = s.isItalic(), .synthesize_bold = s.font_synthesis_weight != .none });
    const size = layout.platformFontSize(layout.usedFontSize(p.text, id, s));
    const m = p.text.metrics(id, size);
    const f = try p.arena.create(layout.FontInfo);
    const asc = @round(m.ascent);
    const desc = @round(m.descent);
    const gap = @round(m.line_gap);
    f.* = .{
        .id = id,
        .size = size,
        .ascent = unit.fromPx(asc),
        .descent = unit.fromPx(desc),
        .line_gap = unit.fromPx(gap),
        .line_spacing = unit.fromPx(asc + desc + gap),
        .x_height = m.x_height,
        .space_width = m.space_width,
        .zero_width = m.zero_width,
        .avg_char_width = m.avg_char_width,
        .max_char_width = m.max_char_width,
        .raw = m,
    };
    return f;
}

pub fn backgroundBehind(b: *Box) Color {
    var a: ?*Box = b.parent;
    while (a) |x| : (a = x.parent) {
        if (x.style.background_color.isOpaque()) return x.style.background_color.toRgba();
    }
    return Color.white;
}
