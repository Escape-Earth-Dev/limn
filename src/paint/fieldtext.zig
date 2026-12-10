//! The text inside a text field (<input> value, <textarea> text): its
//! font, characters, advances and lines, where they are drawn and where the
//! caret goes. Painting (the value, its selection and the caret) and editing
//! (caret placement, moving by lines) both use it, so they agree.

const std = @import("std");
const Allocator = std.mem.Allocator;
const text_mod = @import("../text.zig");
const utf8 = @import("../utf8.zig");
const unit = @import("../layout/unit.zig");
const LU = unit.LU;
const Box = @import("../layout/box.zig").Box;
const layout = @import("../layout/layout.zig");
const control_mod = @import("../layout/control.zig");

/// The touch caret handle (as on phones: a drop hanging from the caret's
/// foot that drags it): a square of this side (px) with three round
/// corners, turned 45 degrees to point up.
pub const handle_size: f32 = 16;
/// How far from its middle a touch takes the handle (px).
pub const handle_reach: f32 = 24;

/// A caret's handle, or a selection's (the start's points up and right at
/// it, the end's up and left).
pub const HandleKind = enum { caret, start, end };

pub const Handle = struct {
    kind: HandleKind,
    /// The drop's point (the caret's foot) and middle.
    tip: [2]f32,
    middle: [2]f32,
    /// The middle of the caret (where a drag puts it, the finger's offset
    /// from it kept).
    caret_middle: [2]f32,
};

/// A line of a field: characters [start, end) (the line break excluded).
pub const Line = struct { start: u32, end: u32 };

pub const FieldText = struct {
    font: text_mod.FontId,
    size: f32,
    /// The content box (absolute px): where the text is shown (clipped).
    left: f32,
    top: f32,
    width: f32,
    height: f32,
    /// Line height and ascent (px); the first line's baseline.
    line_h: f32,
    ascent: f32,
    descent: f32,
    first_baseline: f32,
    /// The characters shown (bullets for passwords) and their advances.
    cps: []const u21,
    adv: []const f32,
    /// The byte offset in the value of each character (and of the end).
    bytes: []const u32,
    lines: []const Line,
    multiline: bool,

    /// The caret before byte `byte` with the text scrolled by (sx, sy): its
    /// x and its line's top and bottom (absolute px), as painted.
    pub fn caretAt(ft: *const FieldText, byte: u32, sx: f32, sy: f32) struct { x: f32, top: f32, bottom: f32 } {
        const cp = ft.cpOfByte(byte);
        const base = ft.lineBaseline(ft.lineOf(cp)) - sy;
        return .{ .x = @floor(ft.left - sx + ft.xOf(cp)), .top = base - ft.ascent, .bottom = base + ft.descent };
    }

    /// A touch handle at the caret before `byte` (`kind`: the caret's, or
    /// a selection's start or end); null when that caret is scrolled out of
    /// the field.
    pub fn handleAt(ft: *const FieldText, byte: u32, sx: f32, sy: f32, kind: HandleKind) ?Handle {
        const c = ft.caretAt(byte, sx, sy);
        if (c.top < ft.top - 1 or c.bottom > ft.top + ft.height + 1) return null;
        if (c.x < ft.left - 1 or c.x > ft.left + ft.width + 1) return null;
        const tip: [2]f32 = .{ c.x + 0.5, c.bottom };
        const half = handle_size / 2;
        const middle: [2]f32 = switch (kind) {
            .caret => .{ tip[0], tip[1] + handle_size / std.math.sqrt2 },
            .start => .{ tip[0] - half, tip[1] + half },
            .end => .{ tip[0] + half, tip[1] + half },
        };
        return .{ .kind = kind, .tip = tip, .middle = middle, .caret_middle = .{ tip[0], (c.top + c.bottom) / 2 } };
    }

    pub fn lineBaseline(ft: *const FieldText, li: usize) f32 {
        return ft.first_baseline + @as(f32, @floatFromInt(li)) * ft.line_h;
    }

    /// The line a character (or caret position) is on.
    pub fn lineOf(ft: *const FieldText, cp: u32) usize {
        for (ft.lines, 0..) |l, i| {
            if (cp <= l.end) return i;
        }
        return ft.lines.len - 1;
    }

    /// The x of a caret position from the content box's left edge
    /// (unscrolled).
    pub fn xOf(ft: *const FieldText, cp: u32) f32 {
        const l = ft.lines[ft.lineOf(cp)];
        var x: f32 = 0;
        var i = l.start;
        while (i < cp and i < l.end) : (i += 1) x += ft.adv[i];
        return x;
    }

    /// The widest line's width.
    pub fn contentWidth(ft: *const FieldText) f32 {
        var w: f32 = 0;
        for (ft.lines) |l| {
            var lw: f32 = 0;
            for (ft.adv[l.start..l.end]) |a| lw += a;
            w = @max(w, lw);
        }
        return w;
    }

    /// The caret position nearest to x (from the content box's left edge)
    /// on line `li`.
    pub fn cpAt(ft: *const FieldText, x: f32, li: usize) u32 {
        const l = ft.lines[@min(li, ft.lines.len - 1)];
        var acc: f32 = 0;
        var i = l.start;
        while (i < l.end) : (i += 1) {
            const a = ft.adv[i];
            if (x < acc + a / 2) return i;
            acc += a;
        }
        return l.end;
    }

    /// The line at y (absolute, before scrolling).
    pub fn lineAt(ft: *const FieldText, y: f32) usize {
        if (!ft.multiline) return 0;
        const rel = y - ft.top;
        if (rel < 0) return 0;
        // (line-height 0: one line on another.)
        if (!(ft.line_h > 0) or ft.lines.len == 0) return 0;
        const li = @floor(rel / ft.line_h);
        if (!(li < @as(f32, @floatFromInt(ft.lines.len - 1)))) return ft.lines.len - 1;
        return @intFromFloat(li);
    }

    /// The caret position for a byte offset of the value.
    pub fn cpOfByte(ft: *const FieldText, byte: u32) u32 {
        for (ft.bytes, 0..) |b, i| if (b >= byte) return @intCast(i);
        return @intCast(ft.cps.len);
    }
};

/// The font a field's text uses (as painting resolves it).
pub fn fontOf(b: *const Box, tb: text_mod.TextBackend) struct { id: text_mod.FontId, size: f32, ascent: f32, descent: f32, line_gap: f32 } {
    const s = b.ext().label_style orelse b.style;
    const id = tb.resolveFont(.{ .families = s.font_family, .weight = s.fontWeight(), .italic = s.isItalic(), .synthesize_bold = s.font_synthesis_weight != .none });
    const size = layout.platformFontSize(layout.usedFontSize(tb, id, s));
    const m = tb.metrics(id, size);
    return .{ .id = id, .size = size, .ascent = @round(m.ascent), .descent = @round(m.descent), .line_gap = @round(m.line_gap) };
}

/// The text of a text field box showing `value` (`password`: bullets).
pub fn compute(arena: Allocator, b: *const Box, tb: text_mod.TextBackend, value: []const u8, password: bool) !FieldText {
    const f = fontOf(b, tb);
    var cps: std.ArrayList(u21) = .empty;
    var bytes: std.ArrayList(u32) = .empty;
    var i: usize = 0;
    while (i < value.len) {
        try bytes.append(arena, @intCast(i));
        const cp = utf8.decode(value, &i);
        try cps.append(arena, if (password) 0x2022 else cp);
    }
    try bytes.append(arena, @intCast(value.len));
    const adv = try arena.alloc(f32, cps.items.len);
    // (Line breaks have no width; shaped run by run between them.)
    var start: usize = 0;
    while (start < cps.items.len) {
        var end = start;
        while (end < cps.items.len and cps.items[end] != '\n') end += 1;
        if (end > start) tb.shape(f.id, f.size, cps.items[start..end], adv[start..end], null);
        if (end < cps.items.len) adv[end] = 0;
        start = end + 1;
    }
    const left = unit.toPx(b.abs_x + b.border.left + b.padding.left);
    const top = unit.toPx(b.abs_y + b.border.top + b.padding.top);
    const width = unit.toPx(b.width - b.border.horizontal() - b.padding.horizontal());
    const height = unit.toPx(b.height - b.border.vertical() - b.padding.vertical());
    const multiline = b.control == .textarea;
    var lines: std.ArrayList(Line) = .empty;
    var line_h: f32 = unit.toPx(if (b.ext().control_font) |cf| cf.line_h else unit.fromPx(f.ascent + f.descent + f.line_gap));
    var ascent: f32 = f.ascent;
    if (multiline) {
        if (b.ext().control_font) |cf| ascent = unit.toPx(cf.ascent_with_leading);
        const wrap = b.style.white_space_collapse != .preserve or b.style.text_wrap_mode != .nowrap;
        try wrapLines(arena, cps.items, adv, width, wrap, &lines);
    } else {
        try lines.append(arena, .{ .start = 0, .end = @intCast(cps.items.len) });
        line_h = @max(line_h, f.ascent + f.descent);
    }
    const first_baseline = if (multiline) top + ascent else unit.toPx(b.abs_y + control_mod.baseline(b));
    return .{
        .font = f.id,
        .size = f.size,
        .left = left,
        .top = top,
        .width = width,
        .height = height,
        .line_h = line_h,
        .ascent = f.ascent,
        .descent = f.descent,
        .first_baseline = first_baseline,
        .cps = cps.items,
        .adv = adv,
        .bytes = bytes.items,
        .lines = lines.items,
        .multiline = multiline,
    };
}

/// Lines at line breaks and, with `wrap`, where words no longer fit
/// (a word wider than the field breaks anywhere).
fn wrapLines(arena: Allocator, cps: []const u21, adv: []const f32, width: f32, wrap: bool, out: *std.ArrayList(Line)) !void {
    var start: u32 = 0;
    const n: u32 = @intCast(cps.len);
    while (true) {
        var end = start;
        while (end < n and cps[end] != '\n') end += 1;
        // [start, end) is a hard line; wrap it.
        var ls = start;
        if (wrap and width > 0) {
            var x: f32 = 0;
            var last_break: ?u32 = null;
            var i = ls;
            while (i < end) : (i += 1) {
                const space = cps[i] == ' ' or cps[i] == '\t';
                if (!space and x + adv[i] > width and i > ls) {
                    // Break after the last space (trailing spaces hang), or
                    // before this character.
                    const at = if (last_break) |lb| lb else i;
                    try out.append(arena, .{ .start = ls, .end = at });
                    ls = at;
                    x = 0;
                    var k = ls;
                    while (k < i) : (k += 1) x += adv[k];
                    last_break = null;
                }
                x += adv[i];
                if (space) last_break = i + 1;
            }
        }
        try out.append(arena, .{ .start = ls, .end = end });
        if (end >= n) break;
        start = end + 1;
    }
}

test "wrapping" {
    const cps = [_]u21{ 'a', 'b', ' ', 'c', 'd', '\n', 'e' };
    const adv = [_]f32{ 10, 10, 10, 10, 10, 0, 10 };
    var lines: std.ArrayList(Line) = .empty;
    defer lines.deinit(std.testing.allocator);
    try wrapLines(std.testing.allocator, &cps, &adv, 35, true, &lines);
    try std.testing.expectEqual(@as(usize, 3), lines.items.len);
    try std.testing.expectEqual(Line{ .start = 0, .end = 3 }, lines.items[0]);
    try std.testing.expectEqual(Line{ .start = 3, .end = 5 }, lines.items[1]);
    try std.testing.expectEqual(Line{ .start = 6, .end = 7 }, lines.items[2]);
}
