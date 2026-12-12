//! The items and text of an inline formatting context, collected from its
//! boxes with white space processed, text-transform applied and small caps
//! synthesized (Builder).

const std = @import("std");
const textcase = @import("textcase.zig");
const Allocator = std.mem.Allocator;
const ComputedStyle = @import("../style/computed.zig").ComputedStyle;
const text_mod = @import("../text.zig");
const utf8 = @import("../utf8.zig");
const Box = @import("box.zig").Box;
const Ctx = @import("layout.zig").Ctx;
const inline_mod = @import("inline.zig");
const Item = inline_mod.Item;
const DomPos = inline_mod.DomPos;

pub const Builder = struct {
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

    pub fn removeTrailingCollapsibleSpace(b: *Builder) void {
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

    pub fn collect(b: *Builder, parent: *Box) !void {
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
                    if (parent.kind == .inline_box and try b.childNeedsParentFragment(parent, ch)) parent.force_fragment = true;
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
                .block_flow, .replaced, .control, .table, .table_section, .table_row, .table_cell, .table_caption, .table_column_group, .table_column => {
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
    fn childNeedsParentFragment(b: *Builder, parent: *Box, child: *Box) Allocator.Error!bool {
        const cs = child.style;
        inline for (.{ "margin_top", "margin_right", "margin_bottom", "margin_left" }) |m| {
            switch (@field(cs, m)) {
                .px => |v_| if (v_ != 0) return true,
                .percent => |v_| if (v_ != 0) return true,
                else => return true,
            }
        }
        if (cs.vertical_align != .baseline) return true;
        const pf = try b.ctx.fontFor(parent.style);
        const cf = try b.ctx.fontFor(cs);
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
        // Synthesized small caps: affected letters become uppercase in a
        // font 0.7 times the size, as separate runs.
        const caps = tb.style.font_variant_caps;
        // (Not when the font has real small capitals: they are substituted
        // by OpenType features while shaping.)
        const real_caps = (try b.ctx.fontFor(tb.style)).features.len > 0 and hasCapsFeature((try b.ctx.fontFor(tb.style)).features);
        const synth_caps = !real_caps and tb.style.font_synthesis_small_caps != .none and (caps == .small_caps or caps == .all_small_caps or caps == .petite_caps or caps == .all_petite_caps or caps == .unicase);
        const mapped = switch (tb.style.text_transform) {
            .uppercase, .lowercase, .capitalize => true,
            .none, .full_width, .full_size_kana => false,
        };
        if (!synth_caps and !mapped and ws.collapsesSpaces() and ws != .pre_line) return b.collectCollapsibleText(tb, data);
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
        var start = b.pos();
        var run_small = false;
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
                    .normal, .titling_caps => false,
                };
                if (small != run_small) {
                    const here = b.pos();
                    if (here > start) try b.items.append(b.gpa(), .{ .kind = .text, .box = tb, .style = if (run_small) ss else tb.style, .start = start, .end = here });
                    start = here;
                    run_small = small;
                }
                if (small) {
                    try b.pushMapped(upper, dp);
                    b.in_word = word;
                    b.last_collapsible_space = false;
                    b.at_line_start = false;
                    continue;
                }
            }
            switch (tb.style.text_transform) {
                .uppercase => try b.pushMapped(textcase.upper(c), dp),
                .lowercase => try b.pushMapped(textcase.lower(c), dp),
                .capitalize => if (word and !b.in_word) try b.pushMapped(textcase.title(c), dp) else try b.push(c, dp, false),
                .none, .full_width, .full_size_kana => try b.push(c, dp, false),
            }
            b.in_word = word;
            b.last_collapsible_space = false;
            b.at_line_start = false;
        }
        const st: *const ComputedStyle = if (run_small) small_style.? else tb.style;
        try b.items.append(b.gpa(), .{ .kind = .text, .box = tb, .style = st, .start = start, .end = b.pos() });
    }

    fn pushMapped(b: *Builder, m: textcase.Mapped, dp: DomPos) !void {
        for (m.slice()) |mc| try b.push(mc, dp, false);
    }

    /// collectText() for plain text with collapsible white space (most
    /// text): what its loop does for it, with room for it taken at once (a
    /// character for each byte at most).
    fn collectCollapsibleText(b: *Builder, tb: *Box, data: []const u8) !void {
        const start = b.pos();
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
    }
};

fn hasCapsFeature(features: []const text_mod.Feature) bool {
    for (features) |ft| {
        for ([_][]const u8{ "smcp", "c2sc", "pcap", "c2pc", "unic" }) |t| if (std.mem.eql(u8, &ft.tag, t)) return true;
    }
    return false;
}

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
