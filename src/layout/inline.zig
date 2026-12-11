//! Inline formatting contexts: item collection (with white-space processing),
//! line breaking, line box construction and fragment generation.

const std = @import("std");
const bidi = @import("bidi.zig");
const textcase = @import("textcase.zig");
const Allocator = std.mem.Allocator;
const v = @import("../css/values.zig");
const ComputedStyle = @import("../style/computed.zig").ComputedStyle;
const unit = @import("unit.zig");
const text_mod = @import("../text.zig");
const utf8 = @import("../utf8.zig");
const LU = unit.LU;
const Rect = unit.Rect;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const linebreak = @import("linebreak.zig");
const layout = @import("layout.zig");
const Ctx = layout.Ctx;
const FontInfo = layout.FontInfo;

pub const ItemKind = enum { text, open, close, atomic, forced_break, wbr, block_in_inline, out_of_flow, float };

pub const Item = struct {
    kind: ItemKind,
    box: *Box,
    style: *const ComputedStyle,
    /// Range in the IFC text buffer. Zero-length for open/close/wbr/out-of-flow.
    start: u32,
    end: u32,
};

/// Maps a text buffer position back to a DOM text position.
pub const DomPos = struct {
    box: ?*Box, // the text box (null for synthesized chars)
    offset: u32, // UTF-16 offset in the box's text
};

pub const FragmentKind = enum { text, inline_box, atomic, line_break, marker };

pub const Fragment = struct {
    kind: FragmentKind,
    box: *Box,
    /// Border box (inline boxes / atomics) or text content rect, relative to
    /// the IFC container's border box.
    rect: Rect,
    baseline: LU = 0,
    // Text fragments.
    text: []const u21 = &.{},
    advances: []const f32 = &.{},
    /// The font rendering each code point (primary or fallback).
    fonts: []const text_mod.FontId = &.{},
    dom_start: u32 = 0,
    dom_end: u32 = 0,
    font: ?*const FontInfo = null,
    // Inline box fragments.
    has_start: bool = true,
    has_end: bool = true,
    culled: bool = false,
    /// Text on the first line: the style with ::first-line applied.
    style: ?*const ComputedStyle = null,
    /// Right-to-left text: `text`/`advances` are in visual order.
    reversed: bool = false,
    line: u32 = 0,
    /// Position in DOM order within the line (for client rect ordering).
    order: u32 = 0,
};

pub const Line = struct {
    top: LU,
    height: LU,
    baseline: LU, // relative to the container border box
    empty: bool,
};

pub const InlineLayout = struct {
    fragments: []Fragment,
    lines: []Line,
    first_baseline: ?LU,
    last_baseline: ?LU,
    content_height: LU,
    /// Top margin of a leading block-in-inline that collapses through the container top.
    leading_margin: ?LU = null,
    /// Bottom margin of a trailing block-in-inline (not included in content_height).
    trailing_margin: LU = 0,
    /// Whether any line or block-in-inline has content.
    has_content: bool = false,
    /// The union of the fragments' rectangles (relative to the container;
    /// computed by hit testing when first needed).
    hit_bounds: ?[4]LU = null,

    /// The union of the fragments' rectangles: x0, y0, x1, y1.
    pub fn bounds(il: *InlineLayout) [4]LU {
        if (il.hit_bounds) |b| return b;
        var b: [4]LU = .{ std.math.maxInt(LU), std.math.maxInt(LU), std.math.minInt(LU), std.math.minInt(LU) };
        for (il.fragments) |f| {
            b[0] = @min(b[0], f.rect.x);
            b[1] = @min(b[1], f.rect.y);
            b[2] = @max(b[2], f.rect.x + f.rect.w);
            b[3] = @max(b[3], f.rect.y + f.rect.h);
        }
        il.hit_bounds = b;
        return b;
    }
};

const Builder = struct {
    ctx: *Ctx,
    container: *Box,
    scratch: Allocator,
    items: std.ArrayList(Item) = .empty,
    text: std.ArrayList(u21) = .empty,
    map: std.ArrayList(DomPos) = .empty,
    /// Per text char: collapsible space (eligible for removal at line ends).
    collapsible: std.ArrayList(bool) = .empty,
    last_collapsible_space: bool = false,
    /// The previous character continues a word (text-transform: capitalize).
    in_word: bool = false,
    at_line_start: bool = true,

    /// (Scratch memory: see layoutInline.)
    fn gpa(b: *Builder) Allocator {
        return b.scratch;
    }

    fn push(b: *Builder, c: u21, dp: DomPos, collapsible: bool) !void {
        try b.text.append(b.gpa(), c);
        try b.map.append(b.gpa(), dp);
        try b.collapsible.append(b.gpa(), collapsible);
    }

    fn removeTrailingCollapsibleSpace(b: *Builder) void {
        const n = b.text.items.len;
        if (n == 0 or !b.last_collapsible_space) return;
        if (!b.collapsible.items[n - 1]) return;
        _ = b.text.pop();
        _ = b.map.pop();
        _ = b.collapsible.pop();
        const new_len: u32 = @intCast(n - 1);
        for (b.items.items) |*it| {
            if (it.end > new_len) it.end = new_len;
            if (it.start > new_len) it.start = new_len;
        }
        b.last_collapsible_space = false;
    }

    fn pos(b: *Builder) u32 {
        return @intCast(b.text.items.len);
    }

    fn collect(b: *Builder, parent: *Box) !void {
        var c = parent.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            if (ch.isOutOfFlow()) {
                try b.items.append(b.gpa(), .{ .kind = .out_of_flow, .box = ch, .style = ch.style, .start = b.pos(), .end = b.pos() });
                continue;
            }
            // Floats are placed while breaking lines (when measuring
            // intrinsic sizes they count like atomic inlines).
            if (ch.isFloat() and !b.ctx.intrinsic_pass) {
                try b.items.append(b.gpa(), .{ .kind = .float, .box = ch, .style = ch.style, .start = b.pos(), .end = b.pos() });
                continue;
            }
            switch (ch.kind) {
                .text => try b.collectText(ch),
                .inline_box, .marker => {
                    if (ch.kind == .marker) {
                        // Inside marker: an atomic-like item containing its text.
                        try b.collectMarker(ch);
                        continue;
                    }
                    if (parent.kind == .inline_box and b.childNeedsParentFragment(parent, ch)) parent.force_fragment = true;
                    try b.items.append(b.gpa(), .{ .kind = .open, .box = ch, .style = ch.style, .start = b.pos(), .end = b.pos() });
                    // Inline start edges are not "spaces"; leave collapsing state.
                    try b.collect(ch);
                    try b.items.append(b.gpa(), .{ .kind = .close, .box = ch, .style = ch.style, .start = b.pos(), .end = b.pos() });
                },
                .line_break => {
                    b.removeTrailingCollapsibleSpace();
                    const p = b.pos();
                    try b.push('\n', .{ .box = null, .offset = 0 }, false);
                    try b.items.append(b.gpa(), .{ .kind = .forced_break, .box = ch, .style = ch.style, .start = p, .end = p + 1 });
                    b.last_collapsible_space = false;
                    b.at_line_start = true;
                },
                .word_break => {
                    try b.items.append(b.gpa(), .{ .kind = .wbr, .box = ch, .style = ch.style, .start = b.pos(), .end = b.pos() });
                },
                else => {
                    if (ch.isBlockLevel() or ch.kind == .table_caption) {
                        // Block-in-inline.
                        b.removeTrailingCollapsibleSpace();
                        try b.items.append(b.gpa(), .{ .kind = .block_in_inline, .box = ch, .style = ch.style, .start = b.pos(), .end = b.pos() });
                        b.last_collapsible_space = false;
                        b.at_line_start = true;
                        continue;
                    }
                    // An inline box containing an atomic inline gets its own box
                    // fragment (Blink: InlineItemsBuilder::AppendAtomicInline).
                    if (parent.kind == .inline_box) parent.force_fragment = true;
                    const p = b.pos();
                    try b.push(0xFFFC, .{ .box = null, .offset = 0 }, false);
                    try b.items.append(b.gpa(), .{ .kind = .atomic, .box = ch, .style = ch.style, .start = p, .end = p + 1 });
                    b.last_collapsible_space = false;
                    b.at_line_start = false;
                },
            }
        }
    }

    /// Blink's BoxInfo::ShouldCreateBoxFragmentForChild: a culled inline box
    /// can't represent children with margins, shifted baselines or different
    /// font metrics.
    fn childNeedsParentFragment(b: *Builder, parent: *Box, child: *Box) bool {
        const cs = child.style;
        inline for (.{ "margin_top", "margin_right", "margin_bottom", "margin_left" }) |m| {
            switch (@field(cs, m)) {
                .px => |v_| if (v_ != 0) return true,
                .percent => |v_| if (v_ != 0) return true,
                else => return true,
            }
        }
        if (cs.vertical_align != .baseline) return true;
        const pf = b.ctx.fontFor(parent.style);
        const cf = b.ctx.fontFor(cs);
        return pf.ascent != cf.ascent or pf.descent != cf.descent;
    }

    fn collectMarker(b: *Builder, m: *Box) !void {
        const p = b.pos();
        try b.push(0xFFFC, .{ .box = null, .offset = 0 }, false);
        try b.items.append(b.gpa(), .{ .kind = .atomic, .box = m, .style = m.style, .start = p, .end = p + 1 });
        b.last_collapsible_space = false;
        b.at_line_start = false;
    }

    fn collectText(b: *Builder, tb: *Box) !void {
        const data: []const u8 = tb.textContent();
        const ws = tb.style.white_space;
        var start = b.pos();
        // Synthesized small caps: affected letters become uppercase in a
        // font 0.7 times the size, as separate runs.
        const caps = tb.style.font_variant_caps;
        // (Not when the font has real small capitals: they are substituted
        // by OpenType features while shaping.)
        const real_caps = b.ctx.fontFor(tb.style).features.len > 0 and hasCapsFeature(b.ctx.fontFor(tb.style).features);
        const synth_caps = !real_caps and tb.style.font_synthesis_small_caps != .none and (caps == .small_caps or caps == .all_small_caps or caps == .petite_caps or caps == .all_petite_caps or caps == .unicase);
        var small_style: ?*ComputedStyle = null;
        if (synth_caps) {
            const ss = try b.ctx.arena.create(ComputedStyle);
            ss.* = tb.style.*;
            // Blink scales the font by 0.7 and rounds the size
            // (SimpleFontData::CreateScaledFontData).
            ss.font_size = @round(tb.style.font_size * 0.7);
            ss.font_variant_caps = .normal;
            small_style = ss;
        }
        var run_small = false;
        const mapped = switch (tb.style.text_transform) {
            .uppercase, .lowercase, .capitalize => true,
            else => false,
        };
        if (small_style == null and !mapped and ws.collapsesSpaces() and ws != .pre_line) {
            // Plain text with collapsible white space (most text): what the
            // loop below does for it, with room for it taken at once (a
            // character for each byte at most).
            const a = b.gpa();
            try b.text.ensureUnusedCapacity(a, data.len);
            try b.map.ensureUnusedCapacity(a, data.len);
            try b.collapsible.ensureUnusedCapacity(a, data.len);
            var at_line_start = b.at_line_start;
            var last_space = b.last_collapsible_space;
            var in_word = b.in_word;
            // The last character when it isn't white space.
            var last_char: ?u21 = null;
            var i: usize = 0;
            var utf16: u32 = tb.dom_base;
            while (i < data.len) {
                var c: u21 = data[i];
                if (c < 0x80) i += 1 else c = utf8.decode(data, &i);
                const off = utf16;
                utf16 += if (c >= 0x10000) 2 else 1;
                if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0C) {
                    in_word = false;
                    last_char = null;
                    if (at_line_start or last_space) continue;
                    b.text.appendAssumeCapacity(' ');
                    b.map.appendAssumeCapacity(.{ .box = tb, .offset = off });
                    b.collapsible.appendAssumeCapacity(true);
                    last_space = true;
                    continue;
                }
                b.text.appendAssumeCapacity(c);
                b.map.appendAssumeCapacity(.{ .box = tb, .offset = off });
                b.collapsible.appendAssumeCapacity(false);
                last_char = c;
                last_space = false;
                at_line_start = false;
            }
            if (last_char) |c| in_word = textcase.isWordChar(c);
            b.at_line_start = at_line_start;
            b.last_collapsible_space = last_space;
            b.in_word = in_word;
            try b.items.append(a, .{ .kind = .text, .box = tb, .style = tb.style, .start = start, .end = b.pos() });
            return;
        }
        var it: AsciiFirst = .{ .bytes = data };
        var utf16: u32 = tb.dom_base;
        while (it.next()) |c0| {
            const off = utf16;
            utf16 += if (c0 >= 0x10000) 2 else 1;
            var c = c0;
            const dp: DomPos = .{ .box = tb, .offset = off };
            if (ws.collapsesSpaces()) {
                const is_newline = c == '\n';
                if (is_newline and ws == .pre_line) {
                    b.removeTrailingCollapsibleSpace();
                    // Represent as a forced break inside the text item.
                    try b.push('\n', dp, false);
                    b.last_collapsible_space = false;
                    b.at_line_start = true;
                    continue;
                }
                if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0C) {
                    b.in_word = false;
                    if (b.at_line_start or b.last_collapsible_space) continue;
                    // Spaces keep the full size in synthesized small caps.
                    if (small_style != null and run_small) {
                        const here = b.pos();
                        if (here > start) try b.items.append(b.gpa(), .{ .kind = .text, .box = tb, .style = small_style.?, .start = start, .end = here });
                        start = here;
                        run_small = false;
                    }
                    try b.push(' ', dp, true);
                    b.last_collapsible_space = true;
                    continue;
                }
            } else {
                if (c == '\r') c = ' ';
                if (c == '\n') {
                    try b.push('\n', dp, false);
                    b.last_collapsible_space = false;
                    b.at_line_start = true;
                    continue;
                }
            }
            const word = textcase.isWordChar(c) and c != ' ' and c != '\t' and c != '\n';
            if (small_style) |ss| {
                const upper = textcase.upper(c);
                const lower = textcase.lower(c);
                const is_lower = upper.len != 1 or upper.buf[0] != c;
                const is_upper = lower.len != 1 or lower.buf[0] != c;
                const small = switch (caps) {
                    .small_caps, .petite_caps => is_lower,
                    .all_small_caps, .all_petite_caps => is_lower or is_upper,
                    .unicase => is_upper,
                    else => false,
                };
                if (small != run_small) {
                    const here = b.pos();
                    if (here > start) try b.items.append(b.gpa(), .{ .kind = .text, .box = tb, .style = if (run_small) ss else tb.style, .start = start, .end = here });
                    start = here;
                    run_small = small;
                }
                if (small) {
                    const m = textcase.upper(c);
                    for (m.slice()) |mc| try b.push(mc, dp, false);
                    b.in_word = word;
                    b.last_collapsible_space = false;
                    b.at_line_start = false;
                    continue;
                }
            }
            switch (tb.style.text_transform) {
                .uppercase, .lowercase, .capitalize => {
                    const m = switch (tb.style.text_transform) {
                        .uppercase => textcase.upper(c),
                        .lowercase => textcase.lower(c),
                        else => if (word and !b.in_word) textcase.title(c) else textcase.Mapped{ .buf = .{ c, 0, 0 }, .len = 1 },
                    };
                    for (m.slice()) |mc| try b.push(mc, dp, false);
                },
                else => try b.push(c, dp, false),
            }
            b.in_word = word;
            b.last_collapsible_space = false;
            b.at_line_start = false;
        }
        const end = b.pos();
        if (end > start or true) {
            const st: *const ComputedStyle = if (run_small) small_style.? else tb.style;
            try b.items.append(b.gpa(), .{ .kind = .text, .box = tb, .style = st, .start = start, .end = end });
        }
    }
};

fn hasCapsFeature(features: []const text_mod.Feature) bool {
    for (features) |ft| {
        for ([_][]const u8{ "smcp", "c2sc", "pcap", "c2pc", "unic" }) |t| if (std.mem.eql(u8, &ft.tag, t)) return true;
    }
    return false;
}

fn shapeRun(ctx: *Ctx, f: *const FontInfo, text: []const u21, advances: []f32, fonts: []text_mod.FontId, start: u32, end: u32) void {
    ctx.text.shapeWith(f.id, f.size, text[start..end], advances[start..end], fonts[start..end], .{ .kerning = f.kerning, .features = f.features });
    for (start..end) |k| {
        if (text[k] == '\n' or text[k] == '\t') advances[k] = 0;
    }
}

/// Edge widths of an inline box (margin + border + padding) at the start/end.
fn startEdge(bx: *const Box) LU {
    return bx.margin.left + bx.border.left + bx.padding.left;
}
fn endEdge(bx: *const Box) LU {
    return bx.margin.right + bx.border.right + bx.padding.right;
}

/// Lays out the inline content of `container` within `avail_width` (its
/// content box width). Returns the result; positions are relative to the
/// container's border box, whose content box starts at (`content_x`, `content_y`).
/// Code points of valid UTF-8, with a fast path for ASCII bytes.
const AsciiFirst = struct {
    bytes: []const u8,
    i: usize = 0,

    fn next(it: *AsciiFirst) ?u21 {
        if (it.i >= it.bytes.len) return null;
        const b0 = it.bytes[it.i];
        if (b0 < 0x80) {
            it.i += 1;
            return b0;
        }
        // (Text is valid UTF-8 (see utf8.zig); were it not, U+FFFD.)
        return utf8.decode(it.bytes, &it.i);
    }
};

/// The layout of a container with no inline content at all: no lines, no
/// fragments, no baseline, zero height. One object shared by all of them
/// (an empty block in Blink has no inline formatting context either:
/// LayoutBlockFlow::ChildrenInline() with no InlineNode data). Never
/// written: its bounds are set.
var empty_layout: InlineLayout = .{
    .fragments = &.{},
    .lines = &.{},
    .first_baseline = null,
    .last_baseline = null,
    .content_height = 0,
    .hit_bounds = .{ std.math.maxInt(LU), std.math.maxInt(LU), std.math.minInt(LU), std.math.minInt(LU) },
};

/// Whether `container` has no inline content: no children, no list
/// marker of its own or waiting for a first line, no ::first-line (whose
/// styles are derived while preparing the content). Its layout is
/// `empty_layout`, as runPrepared() would make it.
fn isEmptyContent(ctx: *const Ctx, container: *Box) bool {
    return container.first_child == null and container.marker == null and ctx.markers.count() == 0 and firstLineStyleFor(container) == null;
}

pub fn layoutInline(ctx: *Ctx, container: *Box, avail_width: LU, content_x: LU, content_y: LU, collapse_top: bool) !*InlineLayout {
    return layoutInlineIn(ctx, container, avail_width, content_x, content_y, collapse_top, true);
}

/// layoutInline() with the result in scratch memory when not `persist`
/// (for measuring: valid until the caller's Ctx.scratchEnd()).
pub fn layoutInlineIn(ctx: *Ctx, container: *Box, avail_width: LU, content_x: LU, content_y: LU, collapse_top: bool, persist: bool) !*InlineLayout {
    if (isEmptyContent(ctx, container)) return &empty_layout;
    // Everything but the result is made in scratch memory (the result is
    // copied out at the end).
    const scratch = try ctx.scratchBegin();
    defer ctx.scratchEnd();
    if (layout.keptInline(ctx, container)) |kp| {
        // (Lines change the text and fonts when reordered or hyphenated.)
        const k: *const Kept = @ptrCast(@alignCast(kp));
        var p = try k.prepared(scratch, k.has_rtl or k.has_shy or container.style.direction == .rtl);
        try resolveItems(ctx, p.items, avail_width);
        return runPrepared(ctx, container, &p, scratch, avail_width, content_x, content_y, collapse_top, persist);
    }
    var p = try prepare(ctx, container, scratch, scratch, avail_width);
    return runPrepared(ctx, container, &p, scratch, avail_width, content_x, content_y, collapse_top, persist);
}

/// Prepared inline content kept from a container's intrinsic sizing for
/// its layouts that follow in the same layout (Ctx.gen), as Blink keeps
/// InlineNodeData on the LayoutBlockFlow between ComputeMinMaxSizes and
/// Layout. Not with floats in the content (measured as atomic inlines,
/// placed when laid out) or ::first-line.
pub const Kept = struct {
    items: []Item,
    text: []const u21,
    map: []const DomPos,
    collapsible: []const bool,
    advances: []const f32,
    char_fonts: []const text_mod.FontId,
    can_break: []bool,
    has_tab: bool,
    has_rtl: bool,
    /// The text has a soft hyphen.
    has_shy: bool,

    /// The content to break into lines, with a copy of the advances
    /// (lines set those of tabs and justified spaces), and of the text and
    /// fonts if `mut`.
    fn prepared(k: *const Kept, scratch: Allocator, mut: bool) !Prepared {
        const advances = try scratch.dupe(f32, k.advances);
        const fonts = if (mut) try scratch.dupe(text_mod.FontId, k.char_fonts) else @constCast(k.char_fonts);
        return .{
            .items = k.items,
            .text = if (mut) try scratch.dupe(u21, k.text) else @constCast(k.text),
            .map = k.map,
            .collapsible = k.collapsible,
            .advances = advances,
            .char_fonts = fonts,
            .first_line = null,
            .fl_advances = advances,
            .fl_fonts = fonts,
            .can_break = k.can_break,
            .has_tab = k.has_tab,
            .has_rtl = k.has_rtl,
        };
    }
};

/// Whether `container`'s prepared content can be kept (see Kept).
fn keepable(container: *Box) bool {
    if (firstLineStyleFor(container) != null) return false;
    var c = container.first_child;
    while (c) |ch| : (c = ch.next_sibling) if (ch.has_floats) return false;
    return true;
}

/// The max-content (laid out with unlimited room) and min-content (with
/// none) layouts of `container`'s inline content, in scratch memory (valid
/// until the caller's Ctx.scratchEnd()): two layoutInlineIn() calls that
/// collect, shape and find the break opportunities of the content once
/// (they don't depend on the width).
pub fn layoutInlineMinMax(ctx: *Ctx, container: *Box, max_width: LU, content_x: LU) ![2]*InlineLayout {
    if (isEmptyContent(ctx, container)) return .{ &empty_layout, &empty_layout };
    const scratch = try ctx.scratchBegin();
    defer ctx.scratchEnd();
    // (Text and fonts stay as they are when measuring: no bidi
    // reordering or hyphens.)
    var p: Prepared = if (layout.keptInline(ctx, container)) |kp|
        try @as(*const Kept, @ptrCast(@alignCast(kp))).prepared(scratch, false)
    else if (keepable(container)) blk: {
        // (Only this layout reads it: in its temporary memory.)
        const q = try prepare(ctx, container, ctx.temp, scratch, null);
        const k = try ctx.temp.create(Kept);
        k.* = .{ .items = q.items, .text = q.text, .map = q.map, .collapsible = q.collapsible, .advances = q.advances, .char_fonts = q.char_fonts, .can_break = q.can_break, .has_tab = q.has_tab, .has_rtl = q.has_rtl, .has_shy = std.mem.indexOfScalar(u21, q.text, 0xAD) != null };
        try layout.keepInline(ctx, container, k);
        break :blk try k.prepared(scratch, false);
    } else try prepare(ctx, container, scratch, scratch, null);
    // (A layout sets the advances of tabs: each starts from the shaped ones.)
    const shaped = try scratch.dupe(f32, p.advances);
    const fl_shaped: []const f32 = if (p.first_line != null) try scratch.dupe(f32, p.fl_advances) else &.{};
    try resolveItems(ctx, p.items, max_width);
    const max_ifc = try runPrepared(ctx, container, &p, scratch, max_width, content_x, 0, false, false);
    @memcpy(p.advances, shaped);
    if (p.first_line != null) @memcpy(p.fl_advances, fl_shaped);
    try resolveItems(ctx, p.items, 0);
    const min_ifc = try runPrepared(ctx, container, &p, scratch, 0, content_x, 0, false, false);
    return .{ max_ifc, min_ifc };
}

/// The inline content of a container ready for line breaking: its items
/// and text (see Builder), shaped, with the break opportunities.
const Prepared = struct {
    items: []Item,
    text: []u21,
    map: []const DomPos,
    collapsible: []const bool,
    advances: []f32,
    char_fonts: []text_mod.FontId,
    /// With ::first-line: the text shaped with the first line's styles
    /// (else the same as advances/char_fonts).
    first_line: ?FirstLine,
    fl_advances: []f32,
    fl_fonts: []text_mod.FontId,
    can_break: []bool,
    /// The text has a tab (their advances depend on where they are on a line).
    has_tab: bool,
    /// The text has a right-to-left character.
    has_rtl: bool,
};

/// Resolves the box model of inline boxes and lays out atomic inlines.
fn resolveItems(ctx: *Ctx, items: []const Item, avail_width: LU) !void {
    for (items) |it| {
        switch (it.kind) {
            .open => layout.resolveInlineBoxModel(ctx, it.box, avail_width),
            .atomic => try layout.layoutAtomicInline(ctx, it.box, avail_width),
            else => {},
        }
    }
}

/// Text bytes and other boxes of the inline content of `parent` (the size
/// of the builder's lists, but for case mappings that add characters).
fn contentSize(parent: *const Box, items: *usize) usize {
    var n: usize = 0;
    var c = parent.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        items.* += 1;
        switch (ch.kind) {
            .text => n += ch.textContent().len,
            .inline_box => if (ch.isOutOfFlow() or ch.isFloat()) {
                n += 1;
            } else {
                items.* += 1;
                n += contentSize(ch, items);
            },
            else => n += 1,
        }
    }
    return n;
}

/// Collects and shapes the inline content of `container` (`avail_width`:
/// its items are resolved against it, see resolveItems; null leaves that
/// to the caller).
fn prepare(ctx: *Ctx, container: *Box, mem: Allocator, scratch: Allocator, avail_width: ?LU) !Prepared {
    var b: Builder = .{ .ctx = ctx, .container = container, .scratch = mem };
    {
        var n_items: usize = 0;
        const size = contentSize(container, &n_items);
        try b.items.ensureTotalCapacity(mem, n_items);
        try b.text.ensureTotalCapacity(mem, size);
        try b.map.ensureTotalCapacity(mem, size);
        try b.collapsible.ensureTotalCapacity(mem, size);
    }
    // Outside list marker: lives on the first line.
    try b.collect(container);
    b.removeTrailingCollapsibleSpace();

    const n = b.text.items.len;
    const text = b.text.items;
    const advances = try mem.alloc(f32, n);
    @memset(advances, 0);
    const char_fonts = try mem.alloc(text_mod.FontId, n);
    @memset(char_fonts, 0);

    if (avail_width) |aw| try resolveItems(ctx, b.items.items, aw);
    // ::first-line: the derived styles of everything on the first line,
    // and the text shaped with them.
    var first_line: ?FirstLine = null;
    var fl_advances: []f32 = advances;
    var fl_fonts: []text_mod.FontId = char_fonts;
    if (firstLineStyleFor(container)) |owner| {
        first_line = .{ .owner = owner.style, .fl = owner.first_line_style.? };
        const fl = &first_line.?;
        _ = try fl.derive(ctx.arena, container.style);
        for (b.items.items) |it| _ = try fl.derive(ctx.arena, it.style);
        for (b.items.items) |it| _ = try fl.derive(ctx.arena, it.box.style);
        fl_advances = try scratch.alloc(f32, n);
        @memset(fl_advances, 0);
        fl_fonts = try scratch.alloc(text_mod.FontId, n);
        @memset(fl_fonts, 0);
        shapeItems(ctx, b.items.items, text, fl_advances, fl_fonts, fl);
    }
    shapeItems(ctx, b.items.items, text, advances, char_fonts, null);

    // Break opportunities: can_break[i] = may break before text[i].
    const can_break = try mem.alloc(bool, n + 1);
    @memset(can_break, false);
    // Item by item (the characters of a text item wrap and break as its
    // style says, an atomic inline as the container's, and so does what is
    // in no item).
    var in_order = true;
    {
        var done: usize = 0;
        for (b.items.items) |it| {
            const lo: usize, const hi: usize = switch (it.kind) {
                .text => .{ it.start, it.end },
                .atomic => .{ it.start, it.start + 1 },
                else => continue,
            };
            if (hi <= lo) continue;
            if (lo < done) {
                in_order = false;
                break;
            }
            markBreaks(text, can_break, done, lo, true, container.style);
            if (it.kind == .text) {
                markBreaks(text, can_break, lo, hi, it.style.white_space.wraps(), it.style);
            } else markBreaks(text, can_break, lo, hi, container.style.white_space.wraps(), container.style);
            done = hi;
        }
        if (in_order) markBreaks(text, can_break, done, n, true, container.style);
    }
    if (!in_order) {
        // (Items out of order: character by character.)
        @memset(can_break, false);
        // Style (white-space) per text char.
        const wraps = try scratch.alloc(bool, n);
        @memset(wraps, true);
        for (b.items.items) |it| {
            if (it.kind == .text) {
                for (it.start..it.end) |i| wraps[i] = it.style.white_space.wraps();
            } else if (it.kind == .atomic) {
                wraps[it.start] = container.style.white_space.wraps();
            }
        }
        // Per-character line breaking styles.
        const styles = try scratch.alloc(?*const ComputedStyle, n);
        @memset(styles, null);
        for (b.items.items) |it| {
            if (it.kind == .text) for (it.start..it.end) |k| {
                styles[k] = it.style;
            };
        }
        var i: usize = 1;
        while (i < n) : (i += 1) {
            const cur = text[i];
            const last = text[i - 1];
            if (!wraps[i - 1]) continue;
            const cs = styles[i - 1] orelse container.style;
            if (cs.line_break == .anywhere) {
                can_break[i] = true;
                continue;
            }
            if (linebreak.isBreakableSpace(cur)) continue;
            if (linebreak.isBreakableSpace(last)) {
                can_break[i] = true;
                continue;
            }
            if (last == 0xAD and cs.hyphens == .none) continue;
            const last_last: u21 = if (i >= 2) text[i - 2] else 0;
            const mode: linebreak.Mode = switch (cs.word_break) {
                .break_all => .break_all,
                .keep_all => .keep_all,
                else => .normal,
            };
            can_break[i] = linebreak.canBreakBeforeMode(last_last, last, cur, mode);
        }
    }
    for (b.items.items) |it| {
        if (it.kind == .wbr and it.start > 0 and it.start < n) can_break[it.start] = true;
    }

    return .{
        .items = b.items.items,
        .text = b.text.items,
        .map = b.map.items,
        .collapsible = b.collapsible.items,
        .advances = advances,
        .char_fonts = char_fonts,
        .first_line = first_line,
        .fl_advances = fl_advances,
        .fl_fonts = fl_fonts,
        .can_break = can_break,
        .has_tab = std.mem.indexOfScalar(u21, text, '\t') != null,
        .has_rtl = for (text) |c| {
            if (c >= first_rtl and bidi.typeOf(c) == .r) break true;
        } else false,
    };
}

/// The first code point bidi.typeOf() can call right-to-left.
const first_rtl = 0x590;

/// Sets the break opportunities after the characters text[from..to), which
/// wrap or not and break as the style `cs` says: can_break[i] for a line
/// breaking before text[i], after one of them.
fn markBreaks(text: []const u21, can_break: []bool, from: usize, to: usize, wraps: bool, cs: *const ComputedStyle) void {
    if (!wraps) return;
    var i = from + 1;
    const end = @min(to + 1, text.len);
    if (cs.line_break == .anywhere) {
        while (i < end) : (i += 1) can_break[i] = true;
        return;
    }
    const no_hyphens = cs.hyphens == .none;
    const mode: linebreak.Mode = switch (cs.word_break) {
        .break_all => .break_all,
        .keep_all => .keep_all,
        else => .normal,
    };
    while (i < end) : (i += 1) {
        const cur = text[i];
        const last = text[i - 1];
        if (linebreak.isBreakableSpace(cur)) continue;
        if (linebreak.isBreakableSpace(last)) {
            can_break[i] = true;
            continue;
        }
        if (last == 0xAD and no_hyphens) continue;
        const last_last: u21 = if (i >= 2) text[i - 2] else 0;
        can_break[i] = linebreak.canBreakBeforeMode(last_last, last, cur, mode);
    }
}

/// Breaks prepared inline content into lines within `avail_width` (see
/// layoutInlineIn).
fn runPrepared(ctx: *Ctx, container: *Box, p: *Prepared, scratch: Allocator, avail_width: LU, content_x: LU, content_y: LU, collapse_top: bool, persist: bool) !*InlineLayout {
    var st: LineState = .{
        .ctx = ctx,
        .scratch = scratch,
        .container = container,
        .items = p.items,
        .text = p.text,
        .text_mut = p.text,
        .advances = p.advances,
        .fonts = p.char_fonts,
        .map = p.map,
        .collapsible = p.collapsible,
        .can_break = p.can_break,
        .avail = avail_width,
        .content_x = content_x,
        .content_y = content_y,
        .collapse_top = collapse_top,
        .first_line_styles = if (p.first_line) |*f| f else null,
        .rest_advances = p.advances,
        .rest_fonts = p.char_fonts,
        .has_tab = p.has_tab,
        .has_rtl = p.has_rtl,
    };
    // (Room for a line's worth of them at once.)
    try st.frags.ensureTotalCapacity(scratch, p.items.len + 1);
    try st.line_placed.ensureTotalCapacity(scratch, p.items.len);
    if (p.first_line != null) {
        st.advances = p.fl_advances;
        st.fonts = p.fl_fonts;
    }
    try st.run();
    applyInlineRelativeOffsets(container, st.frags.items);

    if (!persist) {
        const tmp = try scratch.create(InlineLayout);
        tmp.* = .{
            .fragments = st.frags.items,
            .lines = st.lines.items,
            .first_baseline = st.first_baseline,
            .last_baseline = st.last_baseline,
            .content_height = st.y,
            .leading_margin = st.leading_margin,
            .trailing_margin = st.pending_bottom,
            .has_content = st.has_content,
        };
        return tmp;
    }
    // The result, out of scratch memory: the fragments with their text,
    // advances and fonts, and the lines.
    const frags = try ctx.arena.dupe(Fragment, st.frags.items);
    var n_text: usize = 0;
    var n_adv: usize = 0;
    var n_fonts: usize = 0;
    for (frags) |f| {
        n_text += f.text.len;
        n_adv += f.advances.len;
        n_fonts += f.fonts.len;
    }
    var text_out = try ctx.arena.alloc(u21, n_text);
    var adv_out = try ctx.arena.alloc(f32, n_adv);
    var fonts_out = try ctx.arena.alloc(text_mod.FontId, n_fonts);
    for (frags) |*f| {
        @memcpy(text_out[0..f.text.len], f.text);
        f.text = text_out[0..f.text.len];
        text_out = text_out[f.text.len..];
        @memcpy(adv_out[0..f.advances.len], f.advances);
        f.advances = adv_out[0..f.advances.len];
        adv_out = adv_out[f.advances.len..];
        @memcpy(fonts_out[0..f.fonts.len], f.fonts);
        f.fonts = fonts_out[0..f.fonts.len];
        fonts_out = fonts_out[f.fonts.len..];
    }
    const result = try ctx.arena.create(InlineLayout);
    result.* = .{
        .fragments = frags,
        .lines = try ctx.arena.dupe(Line, st.lines.items),
        .first_baseline = st.first_baseline,
        .last_baseline = st.last_baseline,
        .content_height = st.y,
        .leading_margin = st.leading_margin,
        .trailing_margin = st.pending_bottom,
        .has_content = st.has_content,
    };
    return result;
}

/// Shapes the text items (with first-line styles when `fl` is given) and
/// applies letter- and word-spacing. Like Blink, consecutive text items
/// with the same font are shaped as one run (kerning applies across inline
/// box boundaries).
fn shapeItems(ctx: *Ctx, items: []const Item, text: []const u21, advances: []f32, char_fonts: []text_mod.FontId, fl: ?*const FirstLine) void {
    {
        var run_start: ?u32 = null;
        var run_end: u32 = 0;
        var run_font: ?*const FontInfo = null;
        for (items) |it| {
            switch (it.kind) {
                .text => {
                    if (it.end <= it.start) continue;
                    const f = ctx.fontFor(if (fl) |x| x.get(it.style) else it.style);
                    if (run_start != null and run_font == f and run_end == it.start) {
                        run_end = it.end;
                        continue;
                    }
                    if (run_start) |rs| shapeRun(ctx, run_font.?, text, advances, char_fonts, rs, run_end);
                    run_start = it.start;
                    run_end = it.end;
                    run_font = f;
                },
                .open, .close, .wbr, .out_of_flow, .float => {},
                else => {
                    if (run_start) |rs| shapeRun(ctx, run_font.?, text, advances, char_fonts, rs, run_end);
                    run_start = null;
                },
            }
        }
        if (run_start) |rs| shapeRun(ctx, run_font.?, text, advances, char_fonts, rs, run_end);
    }
    for (text, 0..) |ch, k| {
        if (ch == 0xAD) advances[k] = 0;
    }
    // letter-spacing (after every character) and word-spacing (on word
    // separators).
    for (items) |it| {
        if (it.kind != .text or it.end <= it.start) continue;
        const ist = if (fl) |x| x.get(it.style) else it.style;
        const ls_lp = ist.letter_spacing;
        const ws_lp = ist.word_spacing;
        if (ls_lp.isZero() and ws_lp.isZero()) continue;
        const ls = ls_lp.resolve(ist.font_size);
        for (it.start..it.end) |k| {
            const ch = text[k];
            if (ch == '\n') continue;
            // word-spacing percentages are of 1em in Blink.
            if (ch == ' ' or ch == 0xA0) advances[k] += ws_lp.resolve(ist.font_size);
            advances[k] += ls;
        }
    }
}

/// The box whose ::first-line applies to the first line of `container`
/// (itself, or an ancestor block whose first formatted line it holds).
fn firstLineStyleFor(container: *Box) ?*Box {
    var bx = container;
    while (true) {
        if (bx.first_line_style != null) return bx;
        const p = bx.parent orelse return null;
        if (bx.inline_level or bx.isOutOfFlow() or bx.isFloat()) return null;
        switch (p.kind) {
            .block_flow, .table_cell, .table_caption => {},
            else => return null,
        }
        if (p.isFlexOrGridContainer()) return null;
        var c = p.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            if (!ch.isOutOfFlow() and !ch.isFloat()) break;
        }
        if (c != bx) return null;
        bx = p;
    }
}

/// Styles with ::first-line applied: properties a style shares with the
/// ::first-line owner (inherited from it) take the ::first-line values.
const FirstLine = struct {
    owner: *const ComputedStyle,
    fl: *const ComputedStyle,
    cache: std.AutoHashMapUnmanaged(*const ComputedStyle, *const ComputedStyle) = .empty,

    const fields = .{ "color", "font_size", "font_weight", "font_style", "font_family", "font_variant_caps", "letter_spacing", "word_spacing", "line_height" };

    fn derive(f: *FirstLine, arena: Allocator, s: *const ComputedStyle) !*const ComputedStyle {
        if (s == f.owner) return f.fl;
        if (f.cache.get(s)) |d| return d;
        const d = try arena.create(ComputedStyle);
        d.* = s.*;
        inline for (fields) |name| {
            if (std.meta.eql(@field(s.*, name), @field(f.owner.*, name))) @field(d, name) = @field(f.fl.*, name);
        }
        // (text-shadow is in the rare part: a copy when it changes.)
        if (std.meta.eql(s.rare.text_shadow, f.owner.rare.text_shadow) and !std.meta.eql(s.rare.text_shadow, f.fl.rare.text_shadow)) {
            (try @import("../style/computed.zig").ownRareCopy(arena, d)).text_shadow = f.fl.rare.text_shadow;
        }
        try f.cache.put(arena, s, d);
        return d;
    }

    fn get(f: *const FirstLine, s: *const ComputedStyle) *const ComputedStyle {
        if (s == f.owner) return f.fl;
        return f.cache.get(s) orelse s;
    }
};

const LineState = struct {
    ctx: *Ctx,
    /// Temporary memory (lines, fragments and per-line lists until the
    /// result is copied out).
    scratch: Allocator,
    container: *Box,
    items: []Item,
    text: []const u21,
    /// The same buffer, writable (soft hyphens shown as hyphens).
    text_mut: []u21,
    advances: []f32,
    fonts: []text_mod.FontId,
    map: []const DomPos,
    collapsible: []const bool,
    can_break: []bool,
    avail: LU,
    content_x: LU,
    content_y: LU,
    /// Content box left edge and width ignoring floats.
    base_x: LU = 0,
    base_avail: LU = 0,
    /// The container's border-box origin in its BFC (for floats).
    ox: LU = 0,
    oy: LU = 0,

    frags: std.ArrayList(Fragment) = .empty,
    lines: std.ArrayList(Line) = .empty,
    y: LU = 0,
    first_baseline: ?LU = null,
    last_baseline: ?LU = null,
    line_index: u32 = 0,
    /// No newline in text[nl_from..nl_at] and one at nl_at (or the end):
    /// kept from line to line (see newlineFrom).
    nl_from: u32 = 1,
    nl_at: u32 = 0,
    first_line: bool = true,
    /// The previous line ended with a forced break.
    after_forced: bool = false,
    /// The container's top margin can collapse with a leading block-in-inline.
    collapse_top: bool = false,
    has_content: bool = false,
    leading_margin: ?LU = null,
    pending_bottom: LU = 0,
    /// Inline boxes open at the start of the current line (continued from the previous line).
    open_stack: std.ArrayList(*Box) = .empty,
    /// ::first-line styles (the first line is shaped with them; the other
    /// lines use `rest_advances`/`rest_fonts`).
    first_line_styles: ?*const FirstLine = null,
    rest_advances: []f32 = &.{},
    rest_fonts: []text_mod.FontId = &.{},
    /// The text has a tab (measure() then adds everything up each time:
    /// tabs get their advances from where they are on the line).
    has_tab: bool = false,
    /// The text has a right-to-left character (bidi.Type.r).
    has_rtl: bool = true,
    /// measure() carried on from call to call for a line starting at
    /// (mc_item, mc_pos), for `p` going forward: the items before mc_i
    /// add mc_w whatever `p` at or after mc_p is.
    mc_valid: bool = false,
    mc_item: usize = 0,
    mc_pos: u32 = 0,
    mc_p: u32 = 0,
    mc_i: usize = 0,
    mc_w: LU = 0,
    /// The advances of text[ms_a..ms_e] of item ms_item added up (in order).
    ms_item: usize = std.math.maxInt(usize),
    ms_a: u32 = 0,
    ms_e: u32 = 0,
    ms_sum: f32 = 0,
    /// buildLine()'s lists (kept from line to line).
    line_boxes: std.ArrayList(BoxInLine) = .empty,
    line_placed: std.ArrayList(Placed) = .empty,
    line_oofs: std.ArrayList(*Box) = .empty,
    line_chain: std.ArrayList(*Box) = .empty,

    /// A box's style on the current line (with ::first-line applied).
    fn sty(st: *const LineState, s: *const ComputedStyle) *const ComputedStyle {
        if (!st.first_line) return s;
        const f = st.first_line_styles orelse return s;
        return f.get(s);
    }

    fn itemPos(it: Item) u32 {
        return it.start;
    }

    fn textIndent(st: *LineState) LU {
        const ti = st.container.style.rare.text_indent;
        // The first line (and with each-line, lines after a forced break)
        // are indented; hanging inverts which lines are.
        const indented = st.first_line or (ti.each_line and st.after_forced);
        if (indented == ti.hanging) return 0;
        return layout.resolveLength(ti.len, st.avail);
    }

    fn run(st: *LineState) !void {
        var item_i: usize = 0;
        var pos: u32 = 0;
        st.base_x = st.content_x;
        st.base_avail = st.avail;
        st.ox = st.ctx.origin_x;
        st.oy = st.ctx.origin_y;
        while (item_i < st.items.len) {
            const start_item = item_i;
            const start_pos = pos;
            // (A new line, and the advances may be other ones.)
            st.mc_valid = false;
            // Floats before any content of this line are placed at its top.
            try st.placeLeadingFloats(start_item, start_pos);
            st.fitLineBesideFloats();
            var brk = try st.findBreak(start_item, start_pos);
            // A float met inside the line goes on this line when it fits next
            // to the content before it (the line is then broken again).
            var refit: usize = 0;
            outer: while (refit < 20) : (refit += 1) {
                const space = st.ctx.space orelse break;
                if (st.ctx.intrinsic_pass) break;
                var i = start_item;
                while (i < brk.item and i < st.items.len) : (i += 1) {
                    const it = st.items[i];
                    if (it.kind != .float or space.contains(it.box)) continue;
                    try layout.layoutAtomicInline(st.ctx, it.box, st.base_avail);
                    const fw = it.box.margin.left + it.box.width + it.box.margin.right;
                    if (st.measure(start_item, start_pos, it.start) + fw > st.avail) break :outer;
                    // A float that can't be placed at the line's top (e.g.
                    // below an earlier float's top) goes after the line.
                    const fh = it.box.margin.top + it.box.height + it.box.margin.bottom;
                    const line_top = st.oy + st.content_y + st.y;
                    if (space.findTop(fw, fh, line_top, st.ox + st.base_x, st.ox + st.base_x + st.base_avail) > line_top) break :outer;
                    try st.placeFloat(it.box);
                    st.fitLineBesideFloats();
                    brk = try st.findBreak(start_item, start_pos);
                    continue :outer;
                }
                break;
            }
            // Content too wide for the room beside floats moves below them.
            var guard: usize = 0;
            while (guard < 100 and st.avail < st.base_avail) : (guard += 1) {
                if (st.measure(start_item, start_pos, brk.pos) <= st.avail) break;
                const space = st.ctx.space orelse break;
                const next = space.nextBottom(st.oy + st.content_y + st.y) orelse break;
                st.y = next - st.oy - st.content_y;
                st.fitLineBesideFloats();
                brk = try st.findBreak(start_item, start_pos);
            }
            // Justified lines: all but the last line and lines ending in a forced break.
            const can_justify = !brk.forced and brk.block_in_inline == null and brk.next_item < st.items.len;
            try st.buildLine(start_item, start_pos, brk.item, brk.pos, can_justify);
            // Floats met inside the line go below it.
            try st.placeFloatsIn(start_item, brk.item);
            // <br clear>: the next line starts below the cleared floats.
            if (brk.item > 0 and brk.item <= st.items.len and st.items[brk.item - 1].kind == .forced_break) {
                const br = st.items[brk.item - 1].box;
                if (br.style.clear != .none) if (st.ctx.space) |space| if (space.clearance(br.style.clear)) |cy| {
                    st.y = @max(st.y, cy - st.oy - st.content_y);
                };
            }
            item_i = brk.next_item;
            pos = brk.next_pos;
            if (st.first_line and st.first_line_styles != null) {
                st.advances = st.rest_advances;
                st.fonts = st.rest_fonts;
            }
            st.first_line = false;
            st.after_forced = brk.forced;
            if (brk.block_in_inline) |bii| {
                try st.placeBlockInInline(bii);
                item_i += 1;
            }
        }
    }

    /// Narrows the line at the current offset to the room beside floats.
    fn fitLineBesideFloats(st: *LineState) void {
        st.content_x = st.base_x;
        st.avail = st.base_avail;
        const space = st.ctx.space orelse return;
        if (space.isEmpty() or st.ctx.intrinsic_pass) return;
        const top = st.oy + st.content_y + st.y;
        const left = st.ox + st.base_x;
        const o = space.opportunity(top, top, left, left + st.base_avail);
        st.content_x = o.left - st.ox;
        st.avail = @max(0, o.width());
    }

    fn placeFloat(st: *LineState, f: *Box) !void {
        const ctx = st.ctx;
        const space = ctx.space orelse return;
        if (ctx.intrinsic_pass or space.contains(f)) return;
        try layout.layoutFloat(ctx, f, st.base_avail, st.ox + st.base_x, st.oy + st.content_y + st.y, st.ox, st.oy);
    }

    /// Places the float items before the first content at (item, pos).
    fn placeLeadingFloats(st: *LineState, item: usize, pos: u32) !void {
        var i = item;
        while (i < st.items.len) : (i += 1) {
            const it = st.items[i];
            switch (it.kind) {
                .float => try st.placeFloat(it.box),
                .open, .close, .out_of_flow, .wbr => {},
                .text => {
                    // Only collapsible spaces before the float.
                    var k = @max(it.start, pos);
                    while (k < it.end) : (k += 1) {
                        if (!st.collapsible[k]) return;
                    }
                },
                else => return,
            }
        }
    }

    fn placeFloatsIn(st: *LineState, from: usize, to: usize) !void {
        var i = from;
        while (i < to and i < st.items.len) : (i += 1) {
            if (st.items[i].kind == .float) try st.placeFloat(st.items[i].box);
        }
    }

    const Break = struct {
        /// Line content is items [start, item) plus the text up to `pos` in item `item` (if text).
        item: usize,
        pos: u32,
        next_item: usize,
        next_pos: u32,
        forced: bool,
        block_in_inline: ?*Box = null,
    };

    /// Measures the line from (s_item, s_pos) up to buffer position `p`
    /// (exclusive), stopping before the first non-close item at or after `p`.
    fn measure(st: *LineState, s_item: usize, s_pos: u32, p: u32) LU {
        if (st.has_tab) return st.measureFrom(s_item, s_pos, p, s_item, st.textIndent(), st.trimmedEnd(s_pos, p));
        // Line breaking asks for one `p` after another: what the items
        // wholly before `p` add is kept (they add the same for every later
        // `p`: trimmedEnd() doesn't go back as `p` goes forward), and so is
        // the sum of the advances of the text item `p` is in. The same
        // additions in the same order as measureFrom() from the line's start.
        const content_end = st.trimmedEnd(s_pos, p);
        if (!st.mc_valid or st.mc_item != s_item or st.mc_pos != s_pos or p < st.mc_p) {
            st.mc_valid = true;
            st.mc_item = s_item;
            st.mc_pos = s_pos;
            st.mc_i = s_item;
            st.mc_w = 0;
            st.ms_item = std.math.maxInt(usize);
        }
        st.mc_p = p;
        var i = st.mc_i;
        var acc = st.mc_w;
        done: while (i < st.items.len) : (i += 1) {
            const it = st.items[i];
            switch (it.kind) {
                .close => {
                    if (it.start > p) break :done;
                    acc += endEdge(it.box);
                },
                .open => {
                    if (it.start >= p and !(it.start == s_pos and i == s_item)) break :done;
                    acc += startEdge(it.box);
                },
                .text => {
                    if (it.start >= p and it.end > it.start) break :done;
                    const a = @max(it.start, s_pos);
                    if (it.end <= a) continue;
                    // (Not all of it counts yet.)
                    if (content_end < it.end) break :done;
                    acc += unit.fromPxCeil(st.advanceSum(i, a, it.end));
                },
                .atomic => {
                    if (it.start >= p) break :done;
                    acc += atomicWidth(it.box);
                },
                .forced_break => {
                    if (it.start >= p) break :done;
                },
                .wbr, .out_of_flow, .float => {
                    if (it.start > p) break :done;
                },
                .block_in_inline => break :done,
            }
        }
        st.mc_i = i;
        st.mc_w = acc;
        return st.measureFrom(s_item, s_pos, p, i, st.textIndent() + acc, content_end);
    }

    /// The sum of the advances of text[a..e) of item `item`, added up from
    /// `a` on (carried on from the last call when it was of the same item
    /// from the same `a`).
    fn advanceSum(st: *LineState, item: usize, a: u32, e: u32) f32 {
        if (st.ms_item != item or st.ms_a != a or e < st.ms_e) {
            st.ms_item = item;
            st.ms_a = a;
            st.ms_e = a;
            st.ms_sum = 0;
        }
        var sum = st.ms_sum;
        for (st.ms_e..e) |k| sum += st.advances[k];
        st.ms_e = e;
        st.ms_sum = sum;
        return sum;
    }

    /// measure() from item `from` on, the items before it having added up
    /// to `w0` (with the text indent).
    fn measureFrom(st: *LineState, s_item: usize, s_pos: u32, p: u32, from: usize, w0: LU, content_end: u32) LU {
        var w: LU = w0;
        // Inline boxes continued from the previous line contribute nothing at the start.
        var i = from;
        while (i < st.items.len) : (i += 1) {
            const it = st.items[i];
            switch (it.kind) {
                .close => {
                    if (it.start > p) break;
                    w += endEdge(it.box);
                },
                .open => {
                    if (it.start >= p and !(it.start == s_pos and i == s_item)) {
                        if (it.start >= p) break;
                    }
                    w += startEdge(it.box);
                },
                .text => {
                    const a = @max(it.start, s_pos);
                    const e = @min(it.end, content_end);
                    if (it.start >= p and it.end > it.start) break;
                    if (e > a) w += if (st.has_tab) st.textWidthAt(it.style, a, e, w) else unit.fromPxCeil(st.advanceSum(i, a, e));
                },
                .atomic => {
                    if (it.start >= p) break;
                    w += atomicWidth(it.box);
                },
                .forced_break => {
                    if (it.start >= p) break;
                },
                .wbr, .out_of_flow, .float => {
                    if (it.start > p) break;
                },
                .block_in_inline => break,
            }
        }
        return w;
    }

    /// The first newline at or after `k` (the text's length: none). (Lines
    /// go forward: scanning to the end of the text on every line took
    /// quadratic time.)
    fn newlineFrom(st: *LineState, k: u32) u32 {
        if (k < st.nl_from or k > st.nl_at) {
            st.nl_from = k;
            st.nl_at = @intCast(std.mem.indexOfScalarPos(u21, st.text, k, '\n') orelse st.text.len);
        }
        return st.nl_at;
    }

    /// Whether the line up to `p` fits when overflow-wrap breaks a word
    /// there. (Measured widths are ceiled to layout units; Blink fits the
    /// unrounded advances here: one unit is allowed.)
    fn fitsBroken(st: *LineState, s_item: usize, s_pos: u32, p: u32) bool {
        return st.measure(s_item, s_pos, p) <= st.avail + 1;
    }

    /// End of visible content before position `p`: trailing collapsible spaces removed.
    fn trimmedEnd(st: *LineState, s_pos: u32, p: u32) u32 {
        var e = p;
        while (e > s_pos and (st.collapsible[e - 1] or st.isHangingSpace(e - 1))) e -= 1;
        return e;
    }

    fn isHangingSpace(st: *LineState, i: u32) bool {
        // Preserved spaces at the end of a wrapping line hang (pre-wrap).
        return st.text[i] == ' ' and !st.collapsible[i] and st.wrapsAt(i);
    }

    fn wrapsAt(st: *LineState, i: u32) bool {
        for (st.items) |it| {
            if (it.kind == .text and i >= it.start and i < it.end) return it.style.white_space.wraps();
        }
        return true;
    }

    /// The hyphen string shown when a line ends after a soft hyphen.
    fn hyphenString(style: *const ComputedStyle) []const u21 {
        if (style.rare.hyphenate_character) |hc| {
            if (hc.len == 1) return switch (hc[0]) {
                '=' => &.{'='},
                else => &.{'-'},
            };
            if (std.mem.eql(u8, hc, "\u{2014}")) return &.{0x2014};
        }
        // auto: U+2010 when the font has it; Arial lacks it, so a hyphen-minus.
        return &.{'-'};
    }

    /// Width added at a line break before `p` (a hyphen after a soft hyphen).
    fn hyphenWidthAt(st: *LineState, p: u32) LU {
        if (p == 0 or p > st.text.len or st.text[p - 1] != 0xAD) return 0;
        const style = st.styleAt(p - 1) orelse return 0;
        if (style.hyphens == .none) return 0;
        return unit.fromPxCeil(st.measureString(style, hyphenString(style)));
    }

    fn styleAt(st: *LineState, i: u32) ?*const ComputedStyle {
        for (st.items) |it| {
            if (it.kind == .text and i >= it.start and i < it.end) return it.style;
        }
        return null;
    }

    fn measureString(st: *LineState, style: *const ComputedStyle, s: []const u21) f32 {
        const f = st.ctx.fontFor(style);
        var adv: [8]f32 = undefined;
        const n = @min(s.len, adv.len);
        st.ctx.text.shape(f.id, f.size, s[0..n], adv[0..n], null);
        var sum: f32 = 0;
        for (adv[0..n]) |a| sum += a;
        return sum;
    }

    /// The advance of a tab at line position `cur` (px): to the next tab
    /// stop (multiples of tab-size from the line start).
    fn tabAdvance(st: *LineState, style: *const ComputedStyle, cur: f32) f32 {
        const f = st.ctx.fontFor(style);
        const tab: f32 = switch (style.tab_size) {
            .number => |n| n * f.space_width,
            .length => |l| l,
        };
        if (tab <= 0) return 0;
        var next = (@floor(cur / tab) + 1) * tab;
        if (next - cur < 0.5 * f.space_width) next += tab;
        return next - cur;
    }

    /// Width of text [a, e) starting at line position `x` (tabs expand).
    fn textWidthAt(st: *LineState, style: *const ComputedStyle, a: u32, e: u32, x: LU) LU {
        var has_tab = false;
        for (a..e) |k| {
            if (st.text[k] == '\t') has_tab = true;
        }
        if (!has_tab) return st.textWidth(a, e);
        var sum: f32 = 0;
        for (a..e) |k| {
            if (st.text[k] == '\t') st.advances[k] = st.tabAdvance(style, unit.toPx(x) + sum);
            sum += st.advances[k];
        }
        return unit.fromPxCeil(sum);
    }

    fn textWidth(st: *LineState, a: u32, e: u32) LU {
        var sum: f32 = 0;
        for (a..e) |i| sum += st.advances[i];
        return unit.fromPxCeil(sum);
    }

    fn atomicWidth(bx: *const Box) LU {
        return bx.margin.left + bx.width + bx.margin.right;
    }

    fn findBreak(st: *LineState, s_item: usize, s_pos: u32) !Break {
        const n: u32 = @intCast(st.text.len);
        // Block-in-inline as the first item: it forms its own "line".
        if (s_item < st.items.len and st.items[s_item].kind == .block_in_inline) {
            return .{ .item = s_item, .pos = s_pos, .next_item = s_item, .next_pos = s_pos, .forced = true, .block_in_inline = st.items[s_item].box };
        }
        // Find the end of the paragraph segment (forced break or block-in-inline).
        var limit_pos: u32 = n;
        var limit_item: usize = st.items.len;
        var forced_end = false;
        var bii: ?*Box = null;
        var limit_in_text = false;
        {
            var i = s_item;
            while (i < st.items.len) : (i += 1) {
                const it = st.items[i];
                if (it.kind == .forced_break and it.start >= s_pos) {
                    limit_pos = it.end;
                    limit_item = i + 1;
                    // Close tags right after a forced break stay on its line.
                    while (limit_item < st.items.len and st.items[limit_item].kind == .close) limit_item += 1;
                    forced_end = true;
                    break;
                }
                if (it.kind == .block_in_inline) {
                    limit_pos = it.start;
                    limit_item = i;
                    bii = it.box;
                    break;
                }
                if (it.kind == .text and it.end > s_pos) {
                    // Newlines inside text (pre / pre-line) are forced breaks.
                    const k = st.newlineFrom(@max(it.start, s_pos));
                    if (k < it.end) {
                        limit_pos = k + 1;
                        limit_item = i;
                        forced_end = true;
                        limit_in_text = true;
                        break;
                    }
                }
            }
        }

        // Candidate break positions in (s_pos, limit_pos).
        var best: ?u32 = null;
        var overflowing = false;
        var p = s_pos + 1;
        while (p < limit_pos) : (p += 1) {
            if (!st.can_break[p]) continue;
            const w = st.measure(s_item, s_pos, p) + st.hyphenWidthAt(p);
            if (w <= st.avail) {
                best = p;
            } else {
                if (best == null) {
                    best = p;
                    overflowing = true;
                }
                break;
            }
        } else {
            // Reached the limit: does the rest fit?
            const w = st.measure(s_item, s_pos, limit_pos);
            if (w <= st.avail or best == null) {
                if (w > st.avail and best == null) overflowing = true;
                best = null;
            }
        }
        // overflow-wrap: an unbreakable word that overflows breaks between
        // any two characters (break-word: not for min-content sizing, but
        // when a flex item's height is measured at its width).
        if (overflowing) {
            const cs = st.container.style;
            const anywhere = cs.overflow_wrap == .anywhere or cs.word_break == .break_word;
            if (anywhere or (cs.overflow_wrap == .break_word and !st.ctx.sizing_widths)) {
                const end = best orelse limit_pos;
                // The most that fits (at least a character). The width grows
                // with q: found by doubling steps from the line's start,
                // then halving (from the end, a step at a time, a long word
                // or unspaced script took cubic time).
                var lo = s_pos + 1;
                var hi = end;
                var step: u32 = 1;
                while (lo + step <= end) : (step *|= 2) {
                    if (!st.fitsBroken(s_item, s_pos, lo + step)) {
                        hi = lo + step - 1;
                        break;
                    }
                    lo += step;
                }
                while (lo < hi) {
                    const mid = lo + (hi - lo + 1) / 2;
                    if (st.fitsBroken(s_item, s_pos, mid)) lo = mid else hi = mid - 1;
                }
                // (Not after a collapsible space or a newline.)
                var q = lo;
                while (q > s_pos + 1 and (st.collapsible[q - 1] or st.text[q - 1] == '\n')) q -= 1;
                if (q < end and q > s_pos) best = q;
            }
        }

        if (best == null) {
            // Everything up to the limit goes on this line.
            var next_item = limit_item;
            if (!forced_end and bii == null) next_item = st.items.len;
            // A newline inside a text item: the item continues on the next line.
            const end_item = if (limit_in_text) limit_item + 1 else limit_item;
            return .{ .item = end_item, .pos = limit_pos, .next_item = next_item, .next_pos = limit_pos, .forced = forced_end, .block_in_inline = bii };
        }
        const bp = best.?;
        // Line ends before the first non-close item at or after bp.
        var e = s_item;
        while (e < st.items.len) : (e += 1) {
            const it = st.items[e];
            if (it.kind == .close) {
                if (it.start > bp) break;
                continue;
            }
            if (it.kind == .text) {
                if (it.start >= bp and it.end > it.start) break;
                if (it.end > bp) {
                    // The break falls inside this text item: it continues on the next line.
                    return .{ .item = e + 1, .pos = bp, .next_item = e, .next_pos = bp, .forced = false };
                }
                continue;
            }
            if (it.start >= bp) break;
        }
        return .{ .item = e, .pos = bp, .next_item = e, .next_pos = bp, .forced = false };
    }

    const BoxInLine = struct {
        box: *Box,
        start_x: LU,
        end_x: LU = 0,
        has_start: bool,
        has_end: bool = false,
        closed: bool = false,
        close_item: usize = std.math.maxInt(usize),
        // vertical metrics relative to the baseline (positive = above)
        ascent: LU = 0,
        descent: LU = 0,
        shift: LU = 0, // baseline shift (positive = down)
        /// Quirks mode: the box has metrics on this line (from text, atomic
        /// inlines or child boxes) / has its own text metrics.
        has_metrics: bool = false,
        has_text_metrics: bool = false,
        parent: ?usize,
        order: u32 = 0,
    };

    const Placed = struct {
        kind: enum { text, atomic, br, marker },
        item: usize,
        box: *Box,
        x: LU,
        w: LU,
        a: u32 = 0,
        e: u32 = 0,
        parent: ?usize, // index into boxes
        /// Quirks mode: a forced break whose box has no text metrics.
        no_metrics: bool = false,
        /// Right-to-left text whose characters were reversed for display.
        reversed: bool = false,
    };

    /// Distributes `free` space over the spaces of the line (text-align:
    /// justify). Returns the width added.
    fn justify(st: *LineState, placed: []Placed, boxes: []BoxInLine, free: LU) LU {
        var count: u32 = 0;
        for (placed) |pl| {
            if (pl.kind != .text) continue;
            for (pl.a..pl.e) |k| {
                if (isJustifySpace(st.text[k])) count += 1;
            }
        }
        if (count == 0) return 0;
        const per: f32 = unit.toPx(free) / @as(f32, @floatFromInt(count));
        // Width change of each text piece, then shift everything after it.
        var deltas: std.ArrayList(struct { item: usize, delta: LU }) = .empty;
        defer deltas.deinit(st.scratch);
        for (placed) |*pl| {
            if (pl.kind != .text) continue;
            var sum: f32 = 0;
            var n: u32 = 0;
            for (pl.a..pl.e) |k| {
                if (isJustifySpace(st.text[k])) {
                    st.advances[k] += per;
                    n += 1;
                }
                sum += st.advances[k];
            }
            if (n == 0) continue;
            const new_w = unit.fromPxCeil(sum);
            deltas.append(st.scratch, .{ .item = pl.item, .delta = new_w - pl.w }) catch {};
            pl.w = new_w;
        }
        const shiftBefore = struct {
            fn f(ds: anytype, item: usize, inclusive: bool) LU {
                var s: LU = 0;
                for (ds) |d| {
                    if (d.item < item or (inclusive and d.item == item)) s += d.delta;
                }
                return s;
            }
        }.f;
        for (placed) |*pl| pl.x += shiftBefore(deltas.items, pl.item, false);
        for (boxes) |*bx| {
            if (bx.has_start) bx.start_x += shiftBefore(deltas.items, bx.order, false);
            if (bx.close_item != std.math.maxInt(usize)) bx.end_x += shiftBefore(deltas.items, bx.close_item, false);
        }
        var total: LU = 0;
        for (deltas.items) |d| total += d.delta;
        return total;
    }

    /// Splits the line's text pieces at bidi level changes and reassigns
    /// their positions in visual order (odd-level text is reversed).
    fn reorderBidi(st: *LineState, placed: *std.ArrayList(Placed), indent: LU) !void {
        const arena = st.scratch;
        const rtl = st.container.style.direction == .rtl;
        // (Left-to-right content with no right-to-left character at all.)
        if (!rtl and !st.has_rtl) return;
        var any_r = false;
        for (placed.items) |pl| if (pl.kind == .text) for (st.text[pl.a..pl.e]) |c| {
            if (c >= first_rtl and bidi.typeOf(c) == .r) any_r = true;
        };
        if (!rtl and !any_r) return;
        // Levels of the line's characters (atomics count as neutrals).
        var types: std.ArrayList(bidi.Type) = .empty;
        var owner: std.ArrayList(u32) = .empty;
        for (placed.items, 0..) |pl, pi| {
            if (pl.kind == .text) {
                for (st.text[pl.a..pl.e]) |c| {
                    try types.append(arena, bidi.typeOf(c));
                    try owner.append(arena, @intCast(pi));
                }
            } else {
                try types.append(arena, .on);
                try owner.append(arena, @intCast(pi));
            }
        }
        const levels = try arena.alloc(u8, types.items.len);
        bidi.resolveLevels(types.items, if (rtl) 1 else 0, levels);
        // Pieces: placed items split at level changes.
        var pieces: std.ArrayList(Placed) = .empty;
        var piece_levels: std.ArrayList(u8) = .empty;
        var k: usize = 0;
        for (placed.items) |pl| {
            if (pl.kind != .text) {
                try pieces.append(arena, pl);
                try piece_levels.append(arena, levels[k]);
                k += 1;
                continue;
            }
            var a = pl.a;
            while (a < pl.e) {
                const lvl = levels[k + (a - pl.a)];
                var e = a + 1;
                while (e < pl.e and levels[k + (e - pl.a)] == lvl) e += 1;
                var piece = pl;
                piece.a = a;
                piece.e = e;
                if (a != pl.a or e != pl.e) {
                    var sum: f32 = 0;
                    for (a..e) |q| sum += st.advances[q];
                    piece.w = unit.fromPxCeil(sum);
                }
                try pieces.append(arena, piece);
                try piece_levels.append(arena, lvl);
                a = e;
            }
            if (pl.e == pl.a) {
                try pieces.append(arena, pl);
                try piece_levels.append(arena, if (rtl) 1 else 0);
            }
            k += pl.e - pl.a;
        }
        const order = try arena.alloc(usize, pieces.items.len);
        bidi.reorder(piece_levels.items, order);
        var x: LU = indent;
        placed.clearRetainingCapacity();
        for (order) |oi| {
            var pc = pieces.items[oi];
            pc.x = x;
            if (pc.kind == .text and piece_levels.items[oi] % 2 == 1 and pc.e > pc.a + 1) {
                // Right-to-left text: glyphs in reverse order.
                std.mem.reverse(u21, st.text_mut[pc.a..pc.e]);
                std.mem.reverse(f32, st.advances[pc.a..pc.e]);
                std.mem.reverse(text_mod.FontId, st.fonts[pc.a..pc.e]);
                pc.reversed = true;
            }
            x += pc.w;
            try placed.append(arena, pc);
        }
        // Fragments stay in logical (DOM) order; only their positions moved.
        std.mem.sort(Placed, placed.items, {}, struct {
            fn lt(_: void, p: Placed, q: Placed) bool {
                if (p.item != q.item) return p.item < q.item;
                return p.a < q.a;
            }
        }.lt);
    }

    fn buildLine(st: *LineState, s_item: usize, s_pos: u32, e_item: usize, e_pos: u32, can_justify: bool) !void {
        const ctx = st.ctx;
        const arena = st.scratch;
        const boxes = &st.line_boxes;
        boxes.clearRetainingCapacity();
        const placed = &st.line_placed;
        placed.clearRetainingCapacity();
        // Boxes continued from the previous line.
        var parent: ?usize = null;
        for (st.open_stack.items) |ob| {
            try boxes.append(arena, .{ .box = ob, .start_x = 0, .has_start = false, .parent = parent });
            parent = boxes.items.len - 1;
        }
        const indent = st.textIndent();
        var x: LU = indent;
        // A line ending after a soft hyphen shows a hyphen there (the soft
        // hyphen takes its advance and glyph).
        if (e_pos > s_pos and e_pos <= st.text.len and st.text[e_pos - 1] == 0xAD and !st.ctx.intrinsic_pass) {
            if (st.styleAt(e_pos - 1)) |hs| if (hs.hyphens != .none) {
                const hyph = hyphenString(hs);
                st.advances[e_pos - 1] = st.measureString(hs, hyph);
                st.text_mut[e_pos - 1] = hyph[0];
            };
        }
        const content_end = st.trimmedEnd(s_pos, e_pos);
        var has_content = false;
        var tab_origin_x: LU = 0;
        const block_oofs = &st.line_oofs;
        block_oofs.clearRetainingCapacity();

        var i = s_item;
        while (i < e_item) : (i += 1) {
            const it = st.items[i];
            switch (it.kind) {
                .open => {
                    x += it.box.margin.left;
                    try boxes.append(arena, .{ .box = it.box, .start_x = x, .has_start = true, .parent = parent, .order = @intCast(i) });
                    parent = boxes.items.len - 1;
                    x += it.box.border.left + it.box.padding.left;
                    if (it.box.border.left + it.box.padding.left + it.box.margin.left != 0) has_content = true;
                },
                .close => {
                    if (parent) |pi| {
                        x += it.box.padding.right + it.box.border.right;
                        boxes.items[pi].end_x = x;
                        boxes.items[pi].close_item = i;
                        boxes.items[pi].has_end = true;
                        boxes.items[pi].closed = true;
                        x += it.box.margin.right;
                        if (it.box.border.right + it.box.padding.right + it.box.margin.right != 0) has_content = true;
                        parent = boxes.items[pi].parent;
                    }
                },
                .text => {
                    const a = @max(it.start, s_pos);
                    var e = @min(it.end, e_pos);
                    if (e <= a) {
                        // Empty text piece: still record for mapping purposes.
                        continue;
                    }
                    // Strip forced newline chars and trailing spaces from the visible range.
                    const visible_end = @min(e, content_end);
                    var w: LU = 0;
                    if (visible_end > a) {
                        // Tabs: advance to the next tab stop.
                        var sum: f32 = 0;
                        var k = a;
                        while (k < visible_end) : (k += 1) {
                            if (st.text[k] == '\t') st.advances[k] = st.tabAdvance(it.style, unit.toPx(x - tab_origin_x) + sum);
                            sum += st.advances[k];
                        }
                        w = unit.fromPxCeil(sum);
                        has_content = true;
                    }
                    if (st.text[e - 1] == '\n') e -= 1;
                    // Preserved spaces hanging at the end of the line still
                    // belong to the fragment (they have client rects) but take
                    // no room on the line.
                    var frag_end = @min(e, @max(visible_end, a));
                    var hang_w: LU = 0;
                    if (frag_end < e and visible_end >= a) {
                        var he = e;
                        while (he > frag_end and (st.collapsible[he - 1] or st.text[he - 1] == '\n')) he -= 1;
                        if (he > frag_end) {
                            var hs: f32 = 0;
                            for (frag_end..he) |k| hs += st.advances[k];
                            hang_w = unit.fromPxCeil(hs);
                            frag_end = he;
                        }
                    }
                    try placed.append(arena, .{ .kind = .text, .item = i, .box = it.box, .x = x, .w = w + hang_w, .a = a, .e = frag_end, .parent = parent });
                    x += w;
                },
                .atomic => {
                    const w = atomicWidth(it.box);
                    try placed.append(arena, .{ .kind = if (it.box.kind == .marker) .marker else .atomic, .item = i, .box = it.box, .x = x, .w = w, .parent = parent });
                    x += w;
                    has_content = true;
                },
                .forced_break => {
                    try placed.append(arena, .{ .kind = .br, .item = i, .box = it.box, .x = x, .w = 0, .parent = parent });
                    has_content = true;
                },
                .wbr => has_content = true,
                .float => {},
                .out_of_flow => {
                    // Static position: current point on this line; a
                    // block-level box after content on the line starts the
                    // next line (set once the line height is known).
                    try st.ctx.recordStaticPosition(it.box, st.container, st.content_x + x, st.content_y + st.y);
                    if (has_content and !it.box.style.original_display.isInlineLevel()) try block_oofs.append(arena, it.box);
                },
                .block_in_inline => {},
            }
        }
        _ = &tab_origin_x;

        // Outside list marker on the first line of the list item.
        var marker_placed: ?Placed = null;
        if (st.first_line) {
            if (st.ctx.pendingMarker(st.container)) |m| {
                marker_placed = .{ .kind = .marker, .item = 0, .box = m, .x = m.margin.left + indent, .w = m.width, .parent = null };
                has_content = true;
            }
        }

        var line_width = x;
        const eff_align = effectiveAlign(st.container.style, !can_justify);
        if (eff_align == .justify and !ctx.intrinsic_pass and st.avail > line_width) {
            line_width += st.justify(placed.items, boxes.items, st.avail - line_width);
        }
        // Bidi: reorder the line's pieces visually (lines without inline
        // box edges; explicit embeddings aren't supported).
        if (!ctx.intrinsic_pass and boxes.items.len == 0) try st.reorderBidi(placed, indent);
        // --- Vertical metrics.
        const root_style = st.sty(st.container.style);
        const root_font = ctx.fontFor(root_style);
        const root_m = boxMetrics(root_font, root_style);
        var max_asc: LU = 0;
        var max_desc: LU = 0;
        const line_is_empty = !has_content;
        // Quirks mode line height quirk: inline boxes (including the root)
        // only contribute their strut when they directly contain text, have
        // inline-axis margins/borders/padding, or hold a forced break while
        // they have no other metrics on the line.
        const quirks = ctx.quirks;
        var root_has_metrics = false;
        var root_has_text_metrics = false;
        if (!line_is_empty and !quirks) {
            max_asc = root_m.ascent;
            max_desc = root_m.descent;
        }
        // Compute inline box metrics and shifts (in order, parents first).
        for (boxes.items) |*bx| {
            const bst = st.sty(bx.box.style);
            const f = ctx.fontFor(bst);
            const m = boxMetrics(f, bst);
            bx.ascent = m.ascent;
            bx.descent = m.descent;
            const parent_shift: LU = if (bx.parent) |pi| boxes.items[pi].shift else 0;
            const parent_style = if (bx.parent) |pi| st.sty(boxes.items[pi].box.style) else root_style;
            bx.shift = parent_shift + baselineShift(ctx, bst, parent_style, m.ascent, m.descent);
            if (quirks and quirksHasEdges(bx)) {
                bx.has_metrics = true;
                bx.has_text_metrics = true;
            }
        }
        // Text and inline boxes contribute when they have content.
        var top_aligned_max: LU = 0;
        for (placed.items) |*pl| {
            switch (pl.kind) {
                .text, .br => {
                    if (line_is_empty) continue;
                    if (quirks and pl.kind == .text and pl.e <= pl.a) continue;
                    if (quirks) {
                        const had_metrics = if (pl.parent) |pi| boxes.items[pi].has_metrics else root_has_metrics;
                        const had_text = if (pl.parent) |pi| boxes.items[pi].has_text_metrics else root_has_text_metrics;
                        markQuirksMetrics(boxes.items, pl.parent, &root_has_metrics);
                        if (pl.kind == .br and had_metrics) {
                            pl.no_metrics = !had_text;
                            continue;
                        }
                        if (pl.parent) |pi| boxes.items[pi].has_text_metrics = true else root_has_text_metrics = true;
                    }
                    var shift: LU = 0;
                    var m = root_m;
                    if (pl.parent) |pi| {
                        shift = boxes.items[pi].shift;
                        m = .{ .ascent = boxes.items[pi].ascent, .descent = boxes.items[pi].descent };
                    }
                    // With line-height: normal, fonts used for fallback
                    // characters enlarge the box (Blink AccumulateUsedFonts).
                    if (pl.kind == .text and pl.e > pl.a and st.sty(pl.box.style).line_height == .normal) {
                        if (ctx.fallbackMetrics(ctx.fontFor(st.sty(pl.box.style)), st.fonts[pl.a..pl.e])) |fm| {
                            m.ascent = @max(m.ascent, fm.ascent);
                            m.descent = @max(m.descent, fm.descent);
                            if (pl.parent) |pi| {
                                boxes.items[pi].ascent = m.ascent;
                                boxes.items[pi].descent = m.descent;
                            }
                        }
                    }
                    max_asc = @max(max_asc, m.ascent - shift);
                    max_desc = @max(max_desc, m.descent + shift);
                    if (quirks) continue;
                    // Ancestor boxes containing text also contribute.
                    var p = pl.parent;
                    while (p) |pi| : (p = boxes.items[pi].parent) {
                        max_asc = @max(max_asc, boxes.items[pi].ascent - boxes.items[pi].shift);
                        max_desc = @max(max_desc, boxes.items[pi].descent + boxes.items[pi].shift);
                    }
                },
                .atomic, .marker => {
                    const bm = atomicMetrics(pl.box);
                    const parent_shift: LU = if (pl.parent) |pi| boxes.items[pi].shift else 0;
                    const parent_style = if (pl.parent) |pi| boxes.items[pi].box.style else root_style;
                    const va = pl.box.style.vertical_align;
                    if (va == .top or va == .bottom) {
                        top_aligned_max = @max(top_aligned_max, bm.ascent + bm.descent);
                        continue;
                    }
                    const shift = parent_shift + baselineShift(ctx, pl.box.style, parent_style, bm.ascent, bm.descent);
                    max_asc = @max(max_asc, bm.ascent - shift);
                    max_desc = @max(max_desc, bm.descent + shift);
                    if (quirks) {
                        markQuirksMetrics(boxes.items, pl.parent, &root_has_metrics);
                        // An inside list marker is an inline box with text.
                        if (pl.kind == .marker and pl.parent == null) {
                            max_asc = @max(max_asc, root_m.ascent);
                            max_desc = @max(max_desc, root_m.descent);
                            root_has_text_metrics = true;
                        }
                        continue;
                    }
                    var p = pl.parent;
                    while (p) |pi| : (p = boxes.items[pi].parent) {
                        max_asc = @max(max_asc, boxes.items[pi].ascent - boxes.items[pi].shift);
                        max_desc = @max(max_desc, boxes.items[pi].descent + boxes.items[pi].shift);
                    }
                },
            }
        }
        // In standards mode every inline box on a non-empty line contributes
        // its strut, even when empty; in quirks mode only those with
        // inline-axis edges do.
        for (boxes.items) |bx| {
            if (line_is_empty) break;
            if (quirks) {
                if (!quirksHasEdges(&bx)) continue;
            }
            max_asc = @max(max_asc, bx.ascent - bx.shift);
            max_desc = @max(max_desc, bx.descent + bx.shift);
        }
        if (marker_placed) |mp| if (mp.box.ext().marker_image == null and !quirks) {
            // Blink lays out the outside marker on its own line box and
            // shifts the content down (by whole pixels) when the marker's
            // baseline is lower than the first line's.
            const m_asc = boxMetrics(ctx.fontFor(mp.box.style), mp.box.style).ascent;
            if (m_asc > max_asc) max_asc += @divTrunc(m_asc - max_asc + 63, 64) * 64;
        } else {
            const bm = atomicMetrics(mp.box);
            max_asc = @max(max_asc, bm.ascent);
            max_desc = @max(max_desc, bm.descent);
            // Quirks mode: an outside marker gives the line box its strut.
            if (quirks) {
                max_asc = @max(max_asc, root_m.ascent);
                max_desc = @max(max_desc, root_m.descent);
            }
        };
        var line_height = max_asc + max_desc;
        if (top_aligned_max > line_height) {
            max_desc += top_aligned_max - line_height;
            line_height = top_aligned_max;
        }
        if (line_is_empty) line_height = 0;
        if (!line_is_empty) {
            // A pending bottom margin of a preceding block-in-inline.
            st.y += st.pending_bottom;
            st.pending_bottom = 0;
            st.has_content = true;
        }

        const baseline = st.y + max_asc;

        // --- Horizontal alignment.
        const align_offset = if (ctx.intrinsic_pass) 0 else alignOffset(eff_align, st.avail - line_width, root_style.direction == .rtl);
        const ox = st.content_x + align_offset;
        const oy = st.content_y;

        // --- Fragments.
        for (placed.items) |pl| {
            switch (pl.kind) {
                .text => {
                    const f = ctx.fontFor(st.sty(pl.box.style));
                    const shift: LU = if (pl.parent) |pi| boxes.items[pi].shift else 0;
                    const bl = baseline + shift;
                    var dstart: u32 = 0;
                    var dend: u32 = 0;
                    // DOM range of the visible characters (zero-width ones at
                    // the ends, like U+200B, don't count).
                    var va = pl.a;
                    var ve = pl.e;
                    while (ve > va and st.advances[ve - 1] == 0) ve -= 1;
                    while (va < ve and st.advances[va] == 0) va += 1;
                    if (ve > va) {
                        dstart = st.map[va].offset;
                        const last = st.map[ve - 1];
                        dend = last.offset + (if (st.text[ve - 1] >= 0x10000) @as(u32, 2) else 1);
                    }
                    try st.frags.append(arena, .{
                        .kind = .text,
                        .box = pl.box,
                        .rect = .{ .x = ox + pl.x, .y = oy + bl - f.ascent, .w = pl.w, .h = f.ascent + f.descent },
                        .baseline = oy + bl,
                        .text = st.text[pl.a..pl.e],
                        .advances = st.advances[pl.a..pl.e],
                        .fonts = st.fonts[pl.a..pl.e],
                        .dom_start = dstart,
                        .dom_end = dend,
                        .font = f,
                        .style = if (st.first_line and st.first_line_styles != null) st.sty(pl.box.style) else null,
                        .reversed = pl.reversed,
                        .line = st.line_index,
                        .order = @intCast(pl.item),
                    });
                },
                .br => {
                    const f = ctx.fontFor(pl.box.style);
                    const shift: LU = if (pl.parent) |pi| boxes.items[pi].shift else 0;
                    const bl = baseline + shift;
                    const asc: LU = if (pl.no_metrics) 0 else f.ascent;
                    const desc: LU = if (pl.no_metrics) 0 else f.descent;
                    try st.frags.append(arena, .{
                        .kind = .line_break,
                        .box = pl.box,
                        .rect = .{ .x = ox + pl.x, .y = oy + bl - asc, .w = 0, .h = asc + desc },
                        .baseline = oy + bl,
                        .line = st.line_index,
                        .order = @intCast(pl.item),
                    });
                },
                .atomic, .marker => {
                    const bm = atomicMetrics(pl.box);
                    const parent_shift: LU = if (pl.parent) |pi| boxes.items[pi].shift else 0;
                    const parent_style = if (pl.parent) |pi| boxes.items[pi].box.style else root_style;
                    var top: LU = undefined;
                    switch (pl.box.style.vertical_align) {
                        .top => top = st.y,
                        .bottom => top = st.y + line_height - (bm.ascent + bm.descent),
                        else => {
                            const shift = parent_shift + baselineShift(ctx, pl.box.style, parent_style, bm.ascent, bm.descent);
                            top = baseline + shift - bm.ascent;
                        },
                    }
                    pl.box.x = ox + pl.x + pl.box.margin.left;
                    pl.box.y = oy + top + pl.box.margin.top;
                    pl.box.laid_out = true;
                    try st.frags.append(arena, .{
                        .kind = if (pl.kind == .marker) .marker else .atomic,
                        .box = pl.box,
                        .rect = .{ .x = pl.box.x, .y = pl.box.y, .w = pl.box.width, .h = pl.box.height },
                        .baseline = oy + baseline,
                        .line = st.line_index,
                        .order = @intCast(pl.item),
                    });
                },
            }
        }
        if (marker_placed) |mp| {
            const bm = atomicMetrics(mp.box);
            // The marker stays at the content edge even when floats shorten the line.
            mp.box.x = st.base_x + mp.x;
            mp.box.y = oy + baseline - bm.ascent;
            mp.box.laid_out = true;
            try st.frags.append(arena, .{
                .kind = .marker,
                .box = mp.box,
                .rect = .{ .x = mp.box.x, .y = mp.box.y, .w = mp.box.width, .h = mp.box.height },
                .baseline = oy + baseline,
                .line = st.line_index,
            });
        }
        // Inline box fragments.
        for (boxes.items) |bx| {
            const end_x = if (bx.closed) bx.end_x else line_width;
            const bl = baseline + bx.shift;
            const b = bx.box;
            const bf = ctx.fontFor(b.style);
            const frag_x = if (bx.has_start) bx.start_x else 0;
            // On an empty line, inline boxes collapse to zero height at the line top.
            const rect: Rect = if (line_is_empty)
                .{ .x = ox + frag_x, .y = oy + st.y + st.pending_bottom, .w = end_x - frag_x, .h = 0 }
            else
                .{
                    .x = ox + frag_x,
                    .y = oy + bl - bf.ascent - b.padding.top - b.border.top,
                    .w = end_x - frag_x,
                    .h = bf.ascent + bf.descent + b.padding.vertical() + b.border.vertical(),
                };
            try st.frags.append(arena, .{
                .kind = .inline_box,
                .box = b,
                .rect = rect,
                .baseline = oy + bl,
                .has_start = bx.has_start,
                .has_end = bx.closed,
                .culled = !needsBoxFragment(b),
                .line = st.line_index,
                .order = if (bx.has_start) bx.order else 0,
            });
        }

        // Boxes still open continue on the next line.
        st.open_stack.clearRetainingCapacity();
        {
            const chain = &st.line_chain;
            chain.clearRetainingCapacity();
            var p = parent;
            while (p) |pi| : (p = boxes.items[pi].parent) try chain.append(arena, boxes.items[pi].box);
            std.mem.reverse(*Box, chain.items);
            try st.open_stack.appendSlice(arena, chain.items);
        }

        if (!line_is_empty) {
            if (st.first_baseline == null) st.first_baseline = oy + baseline;
            st.last_baseline = oy + baseline;
        }
        try st.lines.append(arena, .{ .top = oy + st.y, .height = line_height, .baseline = oy + baseline, .empty = line_is_empty });
        st.y += line_height;
        st.line_index += 1;
        for (block_oofs.items) |ob| try st.ctx.recordStaticPosition(ob, st.container, st.base_x, st.content_y + st.y);
    }

    fn placeBlockInInline(st: *LineState, blk: *Box) !void {
        const ctx = st.ctx;
        st.content_x = st.base_x;
        st.avail = st.base_avail;
        ctx.next_child = .{ .cb_x = st.ox + st.base_x, .y = st.oy + st.content_y + st.y + st.pending_bottom };
        // Zero-size fragments of the enclosing inline boxes before the block.
        const margins = try layout.layoutBlockInInline(ctx, blk, st.avail);
        ctx.next_child = null;
        // Block-in-inline margins collapse like block siblings: with a
        // preceding block-in-inline, or through the container's top edge.
        var top: LU = undefined;
        if (!st.has_content and st.collapse_top) {
            st.leading_margin = margins.top;
            top = st.y;
        } else {
            var m = st.pending_bottom;
            if (margins.top > m) m = margins.top;
            top = st.y + m;
        }
        st.pending_bottom = 0;
        blk.x = st.content_x + blk.margin.left;
        blk.y = st.content_y + top;
        blk.laid_out = true;
        const block_bottom = top + blk.height;
        st.has_content = true;
        const ln = st.line_index;
        // Enclosing inline boxes get a fragment covering the block (Blink's
        // block-in-inline); the block itself is a descendant fragment.
        const block_rect: Rect = .{ .x = blk.x, .y = blk.y, .w = blk.width, .h = blk.height };
        for (st.open_stack.items) |ob| {
            try st.frags.append(st.scratch, .{ .kind = .inline_box, .box = ob, .rect = block_rect, .has_start = false, .has_end = false, .culled = !needsBoxFragment(ob), .line = ln, .order = 0 });
        }
        try st.frags.append(st.scratch, .{ .kind = .atomic, .box = blk, .rect = block_rect, .line = ln, .order = 1 });
        st.line_index += 1;
        if (blk.last_baseline) |lb| st.last_baseline = blk.y + lb;
        if (st.first_baseline == null) {
            if (blk.first_baseline) |fb| st.first_baseline = blk.y + fb;
        }
        st.y = block_bottom;
        st.pending_bottom = margins.bottom;
    }
};

/// Shifts fragments by the relative offsets of the inline boxes they are in
/// (and of relatively positioned inline boxes themselves).
fn applyInlineRelativeOffsets(container: *Box, frags: []Fragment) void {
    for (frags) |*f| {
        var dx: LU = 0;
        var dy: LU = 0;
        var p: ?*Box = if (f.kind == .inline_box) f.box else f.box.parent;
        while (p) |a| : (p = a.parent) {
            if (a == container or a.kind != .inline_box) break;
            dx += a.rel_x;
            dy += a.rel_y;
        }
        if (dx == 0 and dy == 0) continue;
        f.rect.x += dx;
        f.rect.y += dy;
        f.baseline += dy;
        if (f.kind == .atomic or f.kind == .marker) {
            f.box.x += dx;
            f.box.y += dy;
        }
    }
}

const Metrics = struct { ascent: LU, descent: LU };

/// Expansion opportunities for text-align: justify.
fn isJustifySpace(c: u21) bool {
    return c == ' ' or c == 0xA0 or c == '\t';
}

/// Quirks mode: an inline box with inline-axis margins/borders/padding on
/// this line always contributes its strut.
fn quirksHasEdges(bx: *const LineState.BoxInLine) bool {
    return (bx.has_start and startEdge(bx.box) != 0) or (bx.has_end and endEdge(bx.box) != 0);
}

/// Quirks mode: content placed in box `parent` gives it (and its ancestors,
/// once it closes) metrics on this line.
fn markQuirksMetrics(boxes: []LineState.BoxInLine, parent: ?usize, root: *bool) void {
    root.* = true;
    var p = parent;
    while (p) |pi| : (p = boxes[pi].parent) boxes[pi].has_metrics = true;
}

/// Ascent/descent of an inline box including half-leading (Blink's floor rule).
fn boxMetrics(f: *const FontInfo, style: *const ComputedStyle) Metrics {
    const content = f.ascent + f.descent;
    const lh = lineHeightLU(f, style);
    const leading = lh - content;
    const asc_leading = unit.floor(@divTrunc(leading, 2));
    return .{ .ascent = f.ascent + asc_leading, .descent = f.descent + (leading - asc_leading) };
}

pub fn lineHeightLU(f: *const FontInfo, style: *const ComputedStyle) LU {
    return switch (style.line_height) {
        .normal => f.line_spacing,
        // Blink: a percentage of the font size rounded to LayoutUnit, truncated.
        .number => |n| unit.fromPx(unit.toPx(unit.fromPxRound(style.font_size)) * n),
        .px => |p| unit.fromPxRound(p),
    };
}

fn atomicMetrics(bx: *const Box) Metrics {
    const h = bx.margin.top + bx.height + bx.margin.bottom;
    if (bx.kind == .marker) {
        const asc = bx.first_baseline orelse bx.height;
        return .{ .ascent = asc, .descent = bx.height - asc };
    }
    const baseline = layout.atomicBaseline(bx);
    const asc = bx.margin.top + baseline;
    return .{ .ascent = asc, .descent = h - asc };
}

/// Baseline shift (positive = down) for vertical-align relative to the parent.
fn baselineShift(ctx: *Ctx, style: *const ComputedStyle, parent_style: *const ComputedStyle, ascent: LU, descent: LU) LU {
    return switch (style.vertical_align) {
        .baseline, .top, .bottom => 0,
        .sub => unit.fromPx(parent_style.font_size / 5 + 1),
        .super => -unit.fromPx(parent_style.font_size / 3 + 1),
        .px => |p| -unit.fromPx(p),
        .percent => |pc| blk: {
            const pf = ctx.fontFor(style);
            const lh = lineHeightLU(pf, style);
            break :blk -unit.mulF(lh, pc / 100);
        },
        .calc => |n| blk: {
            const pf = ctx.fontFor(style);
            const lh = lineHeightLU(pf, style);
            break :blk -unit.fromPx(@floatCast(@import("../css/numeric.zig").evalComputed(n.*, unit.toPx(lh))));
        },
        .middle => blk: {
            const pf = ctx.fontFor(parent_style);
            // Box center at parent baseline - x-height/2.
            const half_x = unit.fromPx(pf.x_height / 2);
            const center_from_baseline = @divTrunc(ascent - descent, 2);
            break :blk center_from_baseline - half_x;
        },
        .baseline_middle => @divTrunc(ascent - descent, 2),
        .text_top => blk: {
            const pf = ctx.fontFor(parent_style);
            break :blk ascent - pf.ascent;
        },
        .text_bottom => blk: {
            const pf = ctx.fontFor(parent_style);
            break :blk pf.descent - descent;
        },
    };
}

fn alignOffset(ta: v.TextAlign, free: LU, rtl: bool) LU {
    if (free <= 0) return 0;
    return switch (ta) {
        .right, ._webkit_right => free,
        .end => if (rtl) 0 else free,
        .start, .justify => if (rtl) free else 0,
        .center, ._webkit_center, ._internal_center => @divTrunc(free, 2),
        else => 0,
    };
}

/// The alignment of a line: text-align, or text-align-last for the last
/// line of a paragraph (and lines before forced breaks).
fn effectiveAlign(s: *const ComputedStyle, last: bool) v.TextAlign {
    if (!last) return s.text_align;
    return switch (s.text_align_last) {
        .auto => if (s.text_align == .justify) .start else s.text_align,
        .start => .start,
        .end => .end,
        .left => .left,
        .right => .right,
        .center => .center,
        .justify => .justify,
        .match_parent => s.text_align,
    };
}

/// Whether an inline box generates its own box fragment (non-culled).
pub fn needsBoxFragment(b: *const Box) bool {
    const s = b.style;
    if (b.force_fragment) return true;
    if (b.border.top != 0 or b.border.right != 0 or b.border.bottom != 0 or b.border.left != 0) return true;
    if (b.padding.top != 0 or b.padding.right != 0 or b.padding.bottom != 0 or b.padding.left != 0) return true;
    if (b.margin.left != 0 or b.margin.right != 0) return true;
    if (!s.background_color.isTransparent()) return true;
    if (s.position == .relative) return true;
    return false;
}

