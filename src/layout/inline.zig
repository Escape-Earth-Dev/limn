//! Inline formatting contexts: item collection (with white-space processing),
//! line breaking, line box construction and fragment generation. The items
//! are collected in inline_collect.zig and broken into lines by LineState
//! (inline_line.zig).

const std = @import("std");
const bidi = @import("bidi.zig");
const Allocator = std.mem.Allocator;
const v = @import("../css/values.zig");
const ComputedStyle = @import("../style/computed.zig").ComputedStyle;
const unit = @import("unit.zig");
const text_mod = @import("../text.zig");
const LU = unit.LU;
const Rect = unit.Rect;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const linebreak = @import("linebreak.zig");
const layout = @import("layout.zig");
const Ctx = layout.Ctx;
const FontInfo = layout.FontInfo;
const Builder = @import("inline_collect.zig").Builder;
const LineState = @import("inline_line.zig").LineState;
pub const lineHeightLU = @import("inline_metrics.zig").lineHeightLU;

const ItemKind = enum { text, open, close, atomic, forced_break, wbr, block_in_inline, out_of_flow, float };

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

const FragmentKind = enum { text, inline_box, atomic, line_break, marker };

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

/// Shapes `text` with font `f` into `advances` and `fonts` (of the same length).
fn shapeRun(ctx: *Ctx, f: *const FontInfo, text: []const u21, advances: []f32, fonts: []text_mod.FontId) void {
    ctx.text.shapeWith(f.id, f.size, text, .{ .advances = advances, .fonts = fonts }, .{ .kerning = f.kerning, .features = f.features });
    for (text, advances) |c, *adv| {
        if (c == '\n' or c == '\t') adv.* = 0;
    }
}

/// The layout of a container with no inline content at all: no lines, no
/// fragments, no baseline, zero height. One object shared by all of them
/// (an empty block in Blink has no inline formatting context either:
/// LayoutBlockFlow::ChildrenInline() with no InlineNode data). Never
/// written: its bounds are set.
// zlinter-disable-next-line no_global_vars - a shared read-only sentinel; `var` only because callers get a *InlineLayout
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

/// Lays out the inline content of `container` within `avail_width` (its
/// content box width). Returns the result; positions are relative to the
/// container's border box, whose content box starts at (`content_x`, `content_y`).
pub fn layoutInline(ctx: *Ctx, container: *Box, avail_width: LU, content_x: LU, content_y: LU, collapse_top: bool) !*InlineLayout {
    return layoutInlineIn(ctx, container, .{ .avail_width = avail_width, .content_x = content_x, .content_y = content_y, .collapse_top = collapse_top, .persist = true });
}

/// Where an inline layout goes and how long its result lives.
const Placement = struct {
    avail_width: LU,
    content_x: LU,
    content_y: LU,
    collapse_top: bool,
    /// The result outlives the layout; else it is in scratch memory (for
    /// measuring: valid until the caller's Ctx.scratchEnd()).
    persist: bool,
};

/// layoutInline() with the result in scratch memory when not `pl.persist`.
fn layoutInlineIn(ctx: *Ctx, container: *Box, pl: Placement) !*InlineLayout {
    if (isEmptyContent(ctx, container)) return &empty_layout;
    // Everything but the result is made in scratch memory (the result is
    // copied out at the end).
    const scratch = try ctx.scratchBegin();
    defer ctx.scratchEnd();
    if (layout.keptInline(ctx, container)) |kp| {
        // (Lines change the text and fonts when reordered or hyphenated.)
        const k: *const Kept = @ptrCast(@alignCast(kp));
        var p = try k.prepared(scratch, k.has_rtl or k.has_shy or container.style.direction == .rtl);
        try resolveItems(ctx, p.items, pl.avail_width);
        return runPrepared(ctx, container, &p, scratch, pl);
    }
    var p = try prepare(ctx, container, scratch, scratch, pl.avail_width);
    return runPrepared(ctx, container, &p, scratch, pl);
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
        k.* = .{ .items = q.items, .text = q.text, .map = q.map, .collapsible = q.collapsible, .advances = q.advances, .char_fonts = q.char_fonts, .can_break = q.can_break, .has_tab = q.has_tab, .has_rtl = q.has_rtl, .has_shy = std.mem.findScalar(u21, q.text, 0xAD) != null };
        try layout.keepInline(ctx, container, k);
        break :blk try k.prepared(scratch, false);
    } else try prepare(ctx, container, scratch, scratch, null);
    // (A layout sets the advances of tabs: each starts from the shaped ones.)
    const shaped = try scratch.dupe(f32, p.advances);
    const fl_shaped: []const f32 = if (p.first_line != null) try scratch.dupe(f32, p.fl_advances) else &.{};
    try resolveItems(ctx, p.items, max_width);
    const max_ifc = try runPrepared(ctx, container, &p, scratch, .{ .avail_width = max_width, .content_x = content_x, .content_y = 0, .collapse_top = false, .persist = false });
    @memcpy(p.advances, shaped);
    if (p.first_line != null) @memcpy(p.fl_advances, fl_shaped);
    try resolveItems(ctx, p.items, 0);
    const min_ifc = try runPrepared(ctx, container, &p, scratch, .{ .avail_width = 0, .content_x = content_x, .content_y = 0, .collapse_top = false, .persist = false });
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
            .text, .close, .forced_break, .wbr, .block_in_inline, .out_of_flow, .float => {},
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
            .block_flow, .replaced, .control, .line_break, .word_break, .marker, .table, .table_section, .table_row, .table_cell, .table_caption, .table_column_group, .table_column => n += 1,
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
        try shapeItems(ctx, b.items.items, text, fl_advances, fl_fonts, fl);
    }
    try shapeItems(ctx, b.items.items, text, advances, char_fonts, null);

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
                .open, .close, .forced_break, .wbr, .block_in_inline, .out_of_flow, .float => continue,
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
    if (!in_order) try markBreaksByChar(text, can_break, b.items.items, container.style, scratch);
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
        .has_tab = std.mem.findScalar(u21, text, '\t') != null,
        .has_rtl = for (text) |c| {
            if (c >= first_rtl and bidi.typeOf(c) == .r) break true;
        } else false,
    };
}

/// prepare()'s break opportunities when the items are out of order:
/// character by character, each with its text item's style.
fn markBreaksByChar(text: []const u21, can_break: []bool, items: []const Item, container_style: *const ComputedStyle, scratch: Allocator) !void {
    const n = text.len;
    @memset(can_break, false);
    // Style (white-space) per text char.
    const wraps = try scratch.alloc(bool, n);
    @memset(wraps, true);
    for (items) |it| {
        if (it.kind == .text) {
            for (it.start..it.end) |i| wraps[i] = it.style.white_space.wraps();
        } else if (it.kind == .atomic) {
            wraps[it.start] = container_style.white_space.wraps();
        }
    }
    // Per-character line breaking styles.
    const styles = try scratch.alloc(?*const ComputedStyle, n);
    @memset(styles, null);
    for (items) |it| {
        if (it.kind == .text) for (it.start..it.end) |k| {
            styles[k] = it.style;
        };
    }
    var i: usize = 1;
    while (i < n) : (i += 1) {
        const cur = text[i];
        const last = text[i - 1];
        if (!wraps[i - 1]) continue;
        const cs = styles[i - 1] orelse container_style;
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
        can_break[i] = linebreak.canBreakBeforeMode(last_last, last, cur, breakMode(cs.word_break));
    }
}

/// The line breaking mode for a word-break value.
fn breakMode(wb: v.WordBreak) linebreak.Mode {
    return switch (wb) {
        .break_all => .break_all,
        .keep_all => .keep_all,
        .normal, .break_word, .auto_phrase => .normal,
    };
}

/// The first code point bidi.typeOf() can call right-to-left.
pub const first_rtl = 0x590;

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
    const mode = breakMode(cs.word_break);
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
fn runPrepared(ctx: *Ctx, container: *Box, p: *Prepared, scratch: Allocator, pl: Placement) !*InlineLayout {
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
        .avail = pl.avail_width,
        .content_x = pl.content_x,
        .content_y = pl.content_y,
        .collapse_top = pl.collapse_top,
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

    if (!pl.persist) {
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
fn shapeItems(ctx: *Ctx, items: []const Item, text: []const u21, advances: []f32, char_fonts: []text_mod.FontId, fl: ?*const FirstLine) Allocator.Error!void {
    {
        var run_start: ?u32 = null;
        var run_end: u32 = 0;
        var run_font: ?*const FontInfo = null;
        for (items) |it| {
            switch (it.kind) {
                .text => {
                    if (it.end <= it.start) continue;
                    const f = try ctx.fontFor(if (fl) |x| x.get(it.style) else it.style);
                    if (run_start != null and run_font == f and run_end == it.start) {
                        run_end = it.end;
                        continue;
                    }
                    if (run_start) |rs| shapeRun(ctx, run_font.?, text[rs..run_end], advances[rs..run_end], char_fonts[rs..run_end]);
                    run_start = it.start;
                    run_end = it.end;
                    run_font = f;
                },
                .open, .close, .wbr, .out_of_flow, .float => {},
                .atomic, .forced_break, .block_in_inline => {
                    if (run_start) |rs| shapeRun(ctx, run_font.?, text[rs..run_end], advances[rs..run_end], char_fonts[rs..run_end]);
                    run_start = null;
                },
            }
        }
        if (run_start) |rs| shapeRun(ctx, run_font.?, text[rs..run_end], advances[rs..run_end], char_fonts[rs..run_end]);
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
        chars: for (it.start..it.end) |k| {
            const ch = text[k];
            if (ch == '\n') continue :chars;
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
            .inline_box, .text, .replaced, .control, .line_break, .word_break, .marker, .table, .table_section, .table_row, .table_column_group, .table_column => return null,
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
pub const FirstLine = struct {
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

    pub fn get(f: *const FirstLine, s: *const ComputedStyle) *const ComputedStyle {
        if (s == f.owner) return f.fl;
        return f.cache.get(s) orelse s;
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
