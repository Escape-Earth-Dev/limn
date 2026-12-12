//! Intrinsic sizing of form controls, following Chromium's layout of native
//! (appearance: auto) controls on Windows.

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("../css/values.zig");
const color = @import("../css/color.zig");
const dom = @import("../dom.zig");
const unit = @import("unit.zig");
const LU = unit.LU;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const ComputedStyle = @import("../style/computed.zig").ComputedStyle;
const layout = @import("layout.zig");
const Ctx = layout.Ctx;
const inline_mod = @import("inline.zig");

/// Chromium drops the native look of text fields, buttons and selects
/// whose background or border the author changed (LayoutTheme::
/// IsControlStyled): the CSS box is painted instead. `control` says which UA look
/// `s` is compared with (a <button> element is a push button).
pub fn isStyledControl(s: *const ComputedStyle, control: box_mod.ControlKind) bool {
    const dark = s.dark;
    // `disabled_bg`: the translucent background disabled controls get (default: `bg`).
    const Ua = struct { bg: [3]u8, border: [3]u8, width: f32, style: v.BorderStyle, disabled_bg: ?[3]u8 = null };
    const ua: Ua = switch (control) {
        .text_field, .password_field => .{ .bg = if (dark) .{ 59, 59, 59 } else .{ 255, 255, 255 }, .border = if (dark) .{ 133, 133, 133 } else .{ 118, 118, 118 }, .width = 2, .style = .inset },
        .textarea => .{ .bg = if (dark) .{ 59, 59, 59 } else .{ 255, 255, 255 }, .border = if (dark) .{ 133, 133, 133 } else .{ 118, 118, 118 }, .width = 1, .style = .solid },
        // The UA sheet gives buttons the ButtonFace and ButtonBorder system colors.
        .push_button => .{ .bg = systemRgb(.buttonface, dark), .border = systemRgb(.buttonborder, dark), .width = 2, .style = .outset, .disabled_bg = .{ 239, 239, 239 } },
        .select_menu => .{ .bg = if (dark) .{ 59, 59, 59 } else .{ 255, 255, 255 }, .border = if (dark) .{ 133, 133, 133 } else .{ 118, 118, 118 }, .width = 1, .style = .solid },
        .checkbox, .radio, .select_list_box, .meter, .progress, .file, .range, .color, .date_time, .permission => return false,
    };
    for (s.background_image) |img| if (img != .none) return true;
    const bg = s.background_color.toRgba();
    const rgb = [3]u8{ bg.r, bg.g, bg.b };
    const ua_bg = if (bg.a == 255) ua.bg else ua.disabled_bg orelse ua.bg;
    if (!std.mem.eql(u8, &rgb, &ua_bg)) return true;
    const widths = [4]f32{ s.border_top_width, s.border_right_width, s.border_bottom_width, s.border_left_width };
    const styles = [4]v.BorderStyle{ s.border_top_style, s.border_right_style, s.border_bottom_style, s.border_left_style };
    const colors = [4]v.CssColor{ s.border_top_color, s.border_right_color, s.border_bottom_color, s.border_left_color };
    for (widths, styles, colors) |w, st, col| {
        if (st != ua.style) return true;
        if (@abs(w - ua.width * s.effective_zoom) > 0.01) return true;
        const c = col.toRgba();
        if (c.r != ua.border[0] or c.g != ua.border[1] or c.b != ua.border[2]) {
            if (c.a == 255) return true;
        }
    }
    return false;
}

fn systemRgb(s: color.System, dark: bool) [3]u8 {
    const c = s.color(dark).toRgba();
    return .{ c.r, c.g, c.b };
}

/// The box metrics of a file input's button (::file-selector-button, or
/// the native button: 1px 6px padding, 2px border, 4px end margin).
const FileButton = struct {
    shown: bool = true,
    /// Horizontal / vertical padding + border.
    extra_w: f32 = 16,
    extra_h: f32 = 6,
    /// Top padding + border (the label's offset in the button).
    top: f32 = 3,
    /// Space between the button and the file name.
    gap: f32 = 4,
};

pub fn fileButton(b: *const Box) FileButton {
    const bs = b.ext().button_style orelse return .{};
    if (bs.display == .none) return .{ .shown = false };
    const px = struct {
        fn f(sz: v.ComputedSize) f32 {
            return if (sz == .px) sz.px else 0;
        }
    }.f;
    return .{
        .extra_w = px(bs.padding_left) + px(bs.padding_right) + bs.border_left_width + bs.border_right_width,
        .extra_h = px(bs.padding_top) + px(bs.padding_bottom) + bs.border_top_width + bs.border_bottom_width,
        .top = px(bs.padding_top) + bs.border_top_width,
        .gap = px(bs.margin_right),
    };
}

/// Padding Chromium's menu list adds inside the select's border (Windows).
pub const menulist_padding_start: i32 = 4;
const menulist_padding_end: i32 = 16;
const menulist_padding_vertical: i32 = 1;
/// Width reserved for a textarea's vertical scrollbar.
pub const scrollbar_width: i32 = 15;

fn sizeAttr(e: *const dom.Element, name: []const u8, default: u32) u32 {
    const s = e.getAttribute(name) orelse return default;
    const t = std.mem.trim(u8, s, " \t\n\r\x0C");
    var end: usize = 0;
    while (end < t.len and std.ascii.isDigit(t[end])) end += 1;
    const n = std.fmt.parseInt(u32, t[0..end], 10) catch return default;
    return if (n == 0) default else n;
}

/// The average character width Chromium uses for text controls: the font's
/// average width, rounded up only when the fraction is >= 0.5.
fn avgCharWidth(f: *const layout.FontInfo) f32 {
    const w = if (f.avg_char_width > 0) f.avg_char_width else f.zero_width;
    return @max(w, @round(w));
}

pub fn layoutControl(ctx: *Ctx, b: *Box, cb_width: LU) Allocator.Error!void {
    const s = b.style;
    const f = try ctx.fontFor(s);
    const line_h = inline_mod.lineHeightLU(f, s);
    const horiz = b.border.horizontal() + b.padding.horizontal();
    const vert = b.border.vertical() + b.padding.vertical();
    {
        const leading = line_h - f.ascent - f.descent;
        (try b.extMut(ctx.arena)).control_font = .{ .line_h = line_h, .ascent_with_leading = f.ascent + unit.floor(@divTrunc(leading, 2)) };
    }
    const content = try contentSize(ctx, b, f, line_h);

    // Specified sizes override intrinsic ones.
    var border_w = content.w + horiz;
    var border_h = content.h + vert;
    switch (s.width) {
        .px, .percent => {
            const w = layout.resolveLength(s.width, cb_width);
            border_w = if (s.box_sizing == .border_box) @max(w, horiz) else w + horiz;
        },
        else => {},
    }
    switch (s.height) {
        .px => |p| {
            const h = unit.fromPx(p);
            border_h = if (s.box_sizing == .border_box) @max(h, vert) else h + vert;
        },
        else => {},
    }
    // min-/max-width and -height.
    border_w = layout.minMaxConstrainWidth(b, @max(0, border_w - horiz), cb_width) + horiz;
    border_h = layout.minMaxConstrainHeight(b, @max(0, border_h - vert), null) + vert;
    b.width = border_w;
    b.height = border_h;
    b.first_baseline = baseline(b);
    b.last_baseline = b.first_baseline;
}

const Size = struct { w: LU, h: LU };

/// The intrinsic content-box size of a control (before width / height and
/// their min / max apply).
fn contentSize(ctx: *Ctx, b: *Box, f: *const layout.FontInfo, line_h: LU) Allocator.Error!Size {
    const e = b.element().?;
    const s = b.style;
    switch (b.control) {
        .text_field, .password_field, .color => {
            const cw = avgCharWidth(f);
            const n = sizeAttr(e, "size", 20);
            var w = cw * @as(f32, @floatFromInt(n));
            const max_cw = @round(f.max_char_width);
            if (max_cw > cw) w += max_cw - cw;
            return .{ .w = unit.fromInt(@intFromFloat(@ceil(w))), .h = line_h };
        },
        .permission => {
            // A 1.3em icon, a 5px gap and the label; the label line is
            // centered against the icon.
            const icon = unit.fromPx(1.3 * s.font_size);
            const ls = b.ext().label_style orelse s;
            const tw = try ctx.measureText(ls, b.generated_text orelse "");
            const content_w = icon + unit.fromInt(5) + unit.fromPxCeil(tw);
            const label_h = inline_mod.lineHeightLU(try ctx.fontFor(ls), ls);
            const content_h = @max(icon, label_h);
            const lf = try ctx.fontFor(ls);
            const leading = label_h - lf.ascent - lf.descent;
            (try b.extMut(ctx.arena)).control_font = .{ .line_h = label_h, .ascent_with_leading = lf.ascent + unit.floor(@divTrunc(leading, 2)) };
            return .{ .w = content_w, .h = content_h };
        },
        // Default slider track length and native thumb height.
        .range => return .{ .w = unit.fromInt(129), .h = unit.fromInt(16) },
        .file => {
            // Chromium: max(34 * width("0"), label + button + 4), rounded up.
            const label_w = try ctx.measureText(s, "No file chosen");
            const fb = fileButton(b);
            const button_w = if (fb.shown) try ctx.measureText(s, "Choose File") + fb.extra_w else 0;
            (try b.extMut(ctx.arena)).file_button_w = unit.fromPx(button_w);
            const w = @max(34 * f.zero_width, label_w + button_w + (if (fb.shown) fb.gap else 0));
            return .{ .w = unit.fromInt(@intFromFloat(@ceil(w))), .h = line_h + (if (fb.shown) unit.fromPx(fb.extra_h) else 0) };
        },
        .date_time => return dateTimeSize(ctx, b, f, line_h),
        .checkbox, .radio => {
            // appearance: none removes the native widget (no intrinsic size).
            const sz: LU = if (s.appearance == .none) 0 else unit.fromInt(13);
            return .{ .w = sz, .h = sz };
        },
        .push_button => {
            const label = b.generated_text orelse "";
            const tw = try ctx.measureText(s, label);
            return .{ .w = unit.fromPxCeil(tw), .h = line_h };
        },
        .select_menu => {
            var maxw: f32 = 0;
            var it: ?*dom.Node = b.node.?.first_child;
            const root = b.node.?;
            while (it) |n| : (it = n.nextInTree(root)) {
                if (!n.isHtml(.option)) continue;
                var label = try optionLabel(ctx.arena, n);
                // Options in a group are indented (TextIndentedToRespectGroupLabel).
                if (n.parent) |p| if (p.isHtml(.optgroup)) {
                    label = try std.mem.concat(ctx.arena, u8, &.{ "    ", label });
                };
                maxw = @max(maxw, try ctx.measureText(s, label));
            }
            // appearance: none drops the internal padding for the arrow.
            const native = s.appearance != .none;
            return .{
                .w = unit.fromInt(@intFromFloat(@ceil(maxw))) + (if (native) unit.fromInt(menulist_padding_start + menulist_padding_end) else 0),
                .h = line_h + (if (native) unit.fromInt(2 * menulist_padding_vertical) else 0),
            };
        },
        .select_list_box => return listBoxSize(ctx, b, f),
        .textarea => {
            const cols = sizeAttr(e, "cols", 20);
            const rows = sizeAttr(e, "rows", 2);
            const cw = avgCharWidth(f);
            return .{
                .w = unit.fromInt(@intFromFloat(@ceil(cw * @as(f32, @floatFromInt(cols))))) + unit.fromInt(scrollbar_width),
                .h = line_h * @as(LU, @intCast(rows)),
            };
        },
        .meter, .progress => return .{ .w = 0, .h = 0 },
    }
}

/// The content size of a date / time input: its edit fields and picker icon.
fn dateTimeSize(ctx: *Ctx, b: *Box, f: *const layout.FontInfo, line_h: LU) Allocator.Error!Size {
    const e = b.element().?;
    const t = e.getAttribute("type") orelse "date";
    const ch = f.zero_width;
    const em = b.style.font_size;
    const size: Size = if (std.ascii.eqlIgnoreCase(t, "time")) time: {
        // hh:mm AM — three fields with 1px padding each side.
        const fields = unit.fromPxCeil(2 * ch + 2) * 3 + unit.fromPxCeil(ch) * 2;
        // Clock icon: 1.05em + 3px padding each side, 8px margin.
        const icon_w = unit.fromPx(@floatCast(@as(f64, em) * 1.05)) + unit.fromInt(6 + 8);
        const icon_h = unit.fromPx(@floatCast(@as(f64, em) * 1.05)) + unit.fromInt(6);
        // Chromium rounds the time field's intrinsic width up to a whole pixel.
        break :time .{ .w = unit.ceil(fields + icon_w), .h = @max(line_h + unit.fromInt(2), icon_h) };
    } else date: {
        // The edit area's min-width is the whole-pixel ceiling of its
        // fields at their widest values plus literals (en-US), with
        // 1px padding on each side of every field:
        //   date            mm/dd/yyyy               (year: 6 digits)
        //   datetime-local  mm/dd/yyyy,hh:mm AM
        //   month           September yyyy
        //   week            Week ww, yyyy
        const Layout = struct { chars: f32, fields: f32 };
        const lay: Layout = if (std.ascii.eqlIgnoreCase(t, "datetime-local"))
            .{ .chars = 21, .fields = 6 }
        else if (std.ascii.eqlIgnoreCase(t, "month"))
            .{ .chars = 16, .fields = 2 }
        else if (std.ascii.eqlIgnoreCase(t, "week"))
            .{ .chars = 15, .fields = 2 }
        else
            .{ .chars = 12, .fields = 3 };
        const fields = unit.fromInt(@intFromFloat(@ceil(lay.chars * ch + 2 * lay.fields)));
        // Calendar icon: 1em + 2px padding each side.
        const icon = unit.fromPx(em) + unit.fromInt(4);
        break :date .{ .w = fields + icon, .h = @max(line_h + unit.fromInt(2), icon) };
    };
    (try b.extMut(ctx.arena)).date_time_edit_h = line_h + unit.fromInt(2);
    return size;
}

/// The content size of a list box, laying out its options: as wide as the
/// widest and `size` items tall (item height = tallest option).
fn listBoxSize(ctx: *Ctx, b: *Box, f: *const layout.FontInfo) Allocator.Error!Size {
    const e = b.element().?;
    var maxw: LU = 0;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        const r = try layout.outerIntrinsic(ctx, ch);
        maxw = @max(maxw, r.max);
    }
    var item_h: LU = 0;
    c = b.first_child;
    var y: LU = b.border.top + b.padding.top;
    while (c) |ch| : (c = ch.next_sibling) {
        try layout.layoutBlockLevel(ctx, ch, maxw);
        ch.x = b.border.left + b.padding.left + ch.margin.left;
        ch.y = y + ch.margin.top;
        ch.laid_out = true;
        y = ch.y + ch.height + ch.margin.bottom;
        item_h = @max(item_h, maxItemHeight(ch));
    }
    if (b.first_child == null) item_h = f.ascent + f.descent + unit.fromInt(1);
    const rows = sizeAttr(e, "size", if (e.hasAttribute("multiple")) 4 else 1);
    return .{ .w = maxw, .h = item_h * @as(LU, @intCast(rows)) };
}

fn maxItemHeight(b: *Box) LU {
    // Option groups contribute their label and options individually.
    if (b.isTag(.optgroup)) {
        var h: LU = 0;
        var c = b.first_child;
        while (c) |ch| : (c = ch.next_sibling) h = @max(h, maxItemHeight(ch));
        return h;
    }
    return b.margin.top + b.height + b.margin.bottom;
}

/// Baseline from the border-box top.
pub fn baseline(b: *const Box) LU {
    switch (b.control) {
        // appearance: none checkboxes behave like empty inline-blocks.
        .checkbox, .radio => return if (b.style.appearance == .none) b.height + b.margin.bottom else b.height,
        // A textarea is a scroll container: its baseline is the bottom
        // margin edge.
        .textarea => return b.height + b.margin.bottom,
        .meter, .progress, .range, .select_list_box => return b.height,
        .color => return b.height - unit.fromInt(6),
        .date_time => {
            // The edit area (field wrapper with 1px padding) is centered.
            const content_top = b.border.top + b.padding.top;
            const content_h = b.height - b.border.vertical() - b.padding.vertical();
            const info = b.ext().control_font orelse return b.height;
            const edit_h = b.ext().date_time_edit_h;
            return content_top + @divTrunc(content_h - edit_h, 2) + unit.fromInt(1) + info.ascent_with_leading;
        },
        .file => {
            // Baseline of the "Choose File" button.
            const info = b.ext().control_font orelse return b.height;
            const fb = fileButton(b);
            const top: LU = if (fb.shown) unit.fromPx(fb.top) else 0;
            return b.border.top + b.padding.top + top + info.ascent_with_leading;
        },
        .text_field, .password_field, .push_button, .select_menu, .permission => {},
    }
    // Text sits in a vertically centered single line.
    const content_top = b.border.top + b.padding.top;
    const content_h = b.height - b.border.vertical() - b.padding.vertical();
    const info = b.ext().control_font orelse return content_top + content_h;
    var line_h = info.line_h;
    var top = content_top;
    const menulist_pad = b.control == .select_menu and b.style.appearance != .none;
    if (menulist_pad) top += unit.fromInt(menulist_padding_vertical);
    if (b.control == .select_menu) line_h = info.line_h;
    const avail = if (menulist_pad) content_h - unit.fromInt(2 * menulist_padding_vertical) else content_h;
    if (b.control != .textarea and b.control != .select_list_box) {
        top += @divTrunc(avail - line_h, 2);
    }
    return top + info.ascent_with_leading;
}

/// Text shown for an option (label attribute or collapsed text content).
pub fn optionLabel(arena: Allocator, option: *dom.Node) ![]const u8 {
    if (option.data.element.getAttribute("label")) |l| {
        if (l.len > 0) return l;
    }
    const raw = try option.textContent(arena);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    var in_space = true;
    for (raw) |c| {
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0C) {
            if (!in_space) try out.append(arena, ' ');
            in_space = true;
        } else {
            try out.append(arena, c);
            in_space = false;
        }
    }
    if (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
    return out.items;
}

/// The option whose text a menu list displays.
pub fn selectedOption(select: *dom.Node) ?*dom.Node {
    var first: ?*dom.Node = null;
    var it: ?*dom.Node = select.first_child;
    while (it) |n| : (it = n.nextInTree(select)) {
        if (!n.isHtml(.option)) continue;
        if (first == null) first = n;
        if (n.data.element.selected) return n;
    }
    return first;
}
