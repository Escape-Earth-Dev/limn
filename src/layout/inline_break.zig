//! Where the lines of an inline formatting context end: LineState's
//! measuring of line content, break opportunities that fit, soft hyphens,
//! tabs and overflow-wrap.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ComputedStyle = @import("../style/computed.zig").ComputedStyle;
const unit = @import("unit.zig");
const LU = unit.LU;
const Box = @import("box.zig").Box;
const LineState = @import("inline_line.zig").LineState;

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
pub fn measure(st: *LineState, s_item: usize, s_pos: u32, p: u32) Allocator.Error!LU {
    if (st.has_tab) return try st.measureFrom(s_item, s_pos, p, .{ .item = s_item, .w = st.textIndent() }, st.trimmedEnd(s_pos, p));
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
    return st.measureFrom(s_item, s_pos, p, .{ .item = i, .w = st.textIndent() + acc }, content_end);
}

/// The sum of the advances of text[a..e) of item `item`, added up from
/// `a` on (carried on from the last call when it was of the same item
/// from the same `a`).
pub fn advanceSum(st: *LineState, item: usize, a: u32, e: u32) f32 {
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

/// The items of a line before `item` add up to `w` (with the text indent).
const Measured = struct { item: usize, w: LU };

/// measure() from item `measured.item` on.
pub fn measureFrom(st: *LineState, s_item: usize, s_pos: u32, p: u32, measured: Measured, content_end: u32) Allocator.Error!LU {
    var w: LU = measured.w;
    // Inline boxes continued from the previous line contribute nothing at the start.
    var i = measured.item;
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
                if (e > a) w += if (st.has_tab) try st.textWidthAt(it.style, a, e, w) else unit.fromPxCeil(st.advanceSum(i, a, e));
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
pub fn newlineFrom(st: *LineState, k: u32) u32 {
    if (k < st.nl_from or k > st.nl_at) {
        st.nl_from = k;
        st.nl_at = @intCast(std.mem.findScalarPos(u21, st.text, k, '\n') orelse st.text.len);
    }
    return st.nl_at;
}

/// Whether the line up to `p` fits when overflow-wrap breaks a word
/// there. (Measured widths are ceiled to layout units; Blink fits the
/// unrounded advances here: one unit is allowed.)
pub fn fitsBroken(st: *LineState, s_item: usize, s_pos: u32, p: u32) Allocator.Error!bool {
    return (try st.measure(s_item, s_pos, p)) <= st.avail + 1;
}

/// End of visible content before position `p`: trailing collapsible spaces removed.
pub fn trimmedEnd(st: *LineState, s_pos: u32, p: u32) u32 {
    var e = p;
    while (e > s_pos and (st.collapsible[e - 1] or st.isHangingSpace(e - 1))) e -= 1;
    return e;
}

pub fn isHangingSpace(st: *LineState, i: u32) bool {
    // Preserved spaces at the end of a wrapping line hang (pre-wrap).
    return st.text[i] == ' ' and !st.collapsible[i] and st.wrapsAt(i);
}

pub fn wrapsAt(st: *LineState, i: u32) bool {
    for (st.items) |it| {
        if (it.kind == .text and i >= it.start and i < it.end) return it.style.white_space.wraps();
    }
    return true;
}

/// The hyphen string shown when a line ends after a soft hyphen.
pub fn hyphenString(style: *const ComputedStyle) []const u21 {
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
pub fn hyphenWidthAt(st: *LineState, p: u32) Allocator.Error!LU {
    if (p == 0 or p > st.text.len or st.text[p - 1] != 0xAD) return 0;
    const style = st.styleAt(p - 1) orelse return 0;
    if (style.hyphens == .none) return 0;
    return unit.fromPxCeil(try st.measureString(style, hyphenString(style)));
}

pub fn styleAt(st: *LineState, i: u32) ?*const ComputedStyle {
    for (st.items) |it| {
        if (it.kind == .text and i >= it.start and i < it.end) return it.style;
    }
    return null;
}

pub fn measureString(st: *LineState, style: *const ComputedStyle, s: []const u21) Allocator.Error!f32 {
    const f = try st.ctx.fontFor(style);
    var adv_buf: [8]f32 = undefined;
    const n = @min(s.len, adv_buf.len);
    st.ctx.text.shape(f.id, f.size, s[0..n], adv_buf[0..n], null);
    var sum: f32 = 0;
    for (adv_buf[0..n]) |a| sum += a;
    return sum;
}

/// The advance of a tab at line position `cur` (px): to the next tab
/// stop (multiples of tab-size from the line start).
pub fn tabAdvance(st: *LineState, style: *const ComputedStyle, cur: f32) Allocator.Error!f32 {
    const f = try st.ctx.fontFor(style);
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
pub fn textWidthAt(st: *LineState, style: *const ComputedStyle, a: u32, e: u32, x: LU) Allocator.Error!LU {
    var has_tab = false;
    for (a..e) |k| {
        if (st.text[k] == '\t') has_tab = true;
    }
    if (!has_tab) return st.textWidth(a, e);
    var sum: f32 = 0;
    for (a..e) |k| {
        if (st.text[k] == '\t') st.advances[k] = try st.tabAdvance(style, unit.toPx(x) + sum);
        sum += st.advances[k];
    }
    return unit.fromPxCeil(sum);
}

pub fn textWidth(st: *LineState, a: u32, e: u32) LU {
    var sum: f32 = 0;
    for (a..e) |i| sum += st.advances[i];
    return unit.fromPxCeil(sum);
}

pub fn atomicWidth(bx: *const Box) LU {
    return bx.margin.left + bx.width + bx.margin.right;
}

pub fn findBreak(st: *LineState, s_item: usize, s_pos: u32) !Break {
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
        const w = (try st.measure(s_item, s_pos, p)) + (try st.hyphenWidthAt(p));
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
        const w = try st.measure(s_item, s_pos, limit_pos);
        if (w <= st.avail or best == null) {
            if (w > st.avail and best == null) overflowing = true;
            best = null;
        }
    }
    if (overflowing) {
        if (try st.breakInWord(s_item, s_pos, best orelse limit_pos)) |q| best = q;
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

/// overflow-wrap: an unbreakable word that overflows a line starting at
/// (s_item, s_pos) breaks between any two characters before `end`
/// (break-word: not for min-content sizing, but when a flex item's
/// height is measured at its width). Null: no such break.
pub fn breakInWord(st: *LineState, s_item: usize, s_pos: u32, end: u32) Allocator.Error!?u32 {
    const cs = st.container.style;
    const anywhere = cs.overflow_wrap == .anywhere or cs.word_break == .break_word;
    if (!anywhere and (cs.overflow_wrap != .break_word or st.ctx.sizing_widths)) return null;
    // The most that fits (at least a character). The width grows
    // with q: found by doubling steps from the line's start,
    // then halving (from the end, a step at a time, a long word
    // or unspaced script took cubic time).
    var lo = s_pos + 1;
    var hi = end;
    var step: u32 = 1;
    while (lo + step <= end) : (step *|= 2) {
        if (!try st.fitsBroken(s_item, s_pos, lo + step)) {
            hi = lo + step - 1;
            break;
        }
        lo += step;
    }
    while (lo < hi) {
        const mid = lo + (hi - lo + 1) / 2;
        if (try st.fitsBroken(s_item, s_pos, mid)) lo = mid else hi = mid - 1;
    }
    // (Not after a collapsible space or a newline.)
    var q = lo;
    while (q > s_pos + 1 and (st.collapsible[q - 1] or st.text[q - 1] == '\n')) q -= 1;
    if (q < end and q > s_pos) return q;
    return null;
}

/// Edge widths of an inline box (margin + border + padding) at the start/end.
pub fn startEdge(bx: *const Box) LU {
    return bx.margin.left + bx.border.left + bx.padding.left;
}
pub fn endEdge(bx: *const Box) LU {
    return bx.margin.right + bx.border.right + bx.padding.right;
}
