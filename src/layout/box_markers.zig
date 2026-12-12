//! Box tree construction: generated content (list markers, quotes),
//! CSS counters and ::first-letter.

const std = @import("std");
const counters_mod = @import("counters.zig");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const v = @import("../css/values.zig");
const ComputedStyle = @import("../style/computed.zig").ComputedStyle;
const Box = @import("box.zig").Box;
const Builder = @import("box_builder.zig").Builder;
const fillMarkerStyle = @import("box_builder.zig").Builder.fillMarkerStyle;
const isCollapsibleSpace = @import("box_fixup.zig").isCollapsibleSpace;

/// The text of generated content (strings, quotes, attr()).
pub fn quoteText(bld: *Builder, style: *const ComputedStyle, el: *Node) Allocator.Error![]const u8 {
    const content = style.rare.content;
    if (content != .list) return "";
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(bld.arena);
    for (content.list.items) |item| switch (item) {
        .string => |s| try out.appendSlice(bld.arena, s),
        .attr => |name| if (el.asElement()) |e| if (e.getAttribute(name)) |val| try out.appendSlice(bld.arena, val),
        .counter => |cn| {
            bld.counter_read = true;
            const value: i64 = if (bld.counters.find(cn.name)) |inst| inst.value else 0;
            try out.appendSlice(bld.arena, try counters_mod.format(bld.arena, cn.style, value));
        },
        .counters => |cn| {
            bld.counter_read = true;
            const values = try bld.counters.all(bld.arena, cn.name);
            if (values.len == 0) try out.appendSlice(bld.arena, try counters_mod.format(bld.arena, cn.style, 0));
            for (values, 0..) |val, k| {
                if (k > 0) try out.appendSlice(bld.arena, cn.sep);
                try out.appendSlice(bld.arena, try counters_mod.format(bld.arena, cn.style, val));
            }
        },
        .open_quote, .close_quote, .no_open_quote, .no_close_quote => {
            bld.counter_read = true;
            // quotes: auto picks the quotes for the element's language.
            const pairs: []const [2][]const u8 = switch (style.rare.quotes) {
                .auto => blk: {
                    const q = quotesForLang(elementLang(el));
                    break :blk &.{ .{ q[0], q[1] }, .{ q[2], q[3] } };
                },
                .none => &.{},
                .pairs => |p| p,
            };
            switch (item) {
                .open_quote, .no_open_quote => {
                    if (item == .open_quote and pairs.len > 0) try out.appendSlice(bld.arena, pairs[@min(bld.quote_depth, pairs.len - 1)][0]);
                    bld.quote_depth += 1;
                    bld.record(.open_quote);
                },
                else => {
                    if (bld.quote_depth > 0) bld.quote_depth -= 1;
                    bld.record(.close_quote);
                    if (item == .close_quote and pairs.len > 0) try out.appendSlice(bld.arena, pairs[@min(bld.quote_depth, pairs.len - 1)][1]);
                },
            }
        },
        else => {},
    };
    return out.items;
}

// ------------------------------------------------------------------
// ::first-letter

const FirstText = union(enum) { none, stop, found: *Box };

/// The text box holding the first letter of a block's first formatted
/// line (descending into inline boxes and in-flow block children).
fn firstLetterText(b: *Box) FirstText {
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.isOutOfFlow() or ch.kind == .marker) continue;
        if (ch.style.float != .none and ch.kind != .text and ch.kind != .inline_box) continue;
        switch (ch.kind) {
            .text => {
                if (isCollapsibleSpace(ch) or ch.textContent().len == 0) continue;
                return .{ .found = ch };
            },
            .inline_box => {
                if (ch.is_first_letter) return .stop;
                const r = firstLetterText(ch);
                if (r != .none) return r;
            },
            .block_flow => {
                if (ch.inline_level or ch.isFlexOrGridContainer()) return .stop;
                const r = firstLetterText(ch);
                if (r != .none) return r;
            },
            .word_break => {},
            .replaced, .control, .line_break, .marker, .table, .table_section, .table_row, .table_cell, .table_caption, .table_column_group, .table_column => return .stop,
        }
    }
    return .none;
}

fn isFirstLetterSpace(c: u21, preserve: bool) bool {
    return c == ' ' or c == '\t' or c == 0xA0 or ((c == '\n' or c == '\r') and !preserve);
}

/// Unicode punctuation of the classes Ps, Pe, Pi, Pf and Po.
fn isFirstLetterPunct(c: u21) bool {
    return switch (c) {
        '!', '"', '#', '%', '&', '\'', '(', ')', '*', ',', '.', '/', ':', ';', '?', '@', '[', '\\', ']', '{', '}' => true,
        0xA1, 0xA7, 0xAB, 0xB6, 0xB7, 0xBB, 0xBF => true,
        0x2016...0x2027, 0x2030...0x203E, 0x2041...0x2043, 0x2045...0x2051 => true,
        0x3001...0x3003, 0x3008...0x3011, 0x3014...0x301B => true,
        0xFF01...0xFF03, 0xFF05...0xFF0A, 0xFF0C, 0xFF0E, 0xFF0F, 0xFF1A, 0xFF1B, 0xFF1F, 0xFF20 => true,
        else => false,
    };
}

/// Byte length of the first letter (with leading spaces and
/// punctuation and trailing punctuation), 0 if there is none.
fn firstLetterLength(text: []const u8, preserve: bool) usize {
    const view = std.unicode.Utf8View.initUnchecked(text);
    var it = view.iterator();
    var len: usize = 0;
    var c = it.nextCodepoint() orelse return 0;
    while (isFirstLetterSpace(c, preserve)) {
        len = it.i;
        c = it.nextCodepoint() orelse return 0;
    }
    while (isFirstLetterPunct(c)) {
        len = it.i;
        c = it.nextCodepoint() orelse return 0;
    }
    if (isFirstLetterSpace(c, preserve)) return 0;
    len = it.i;
    while (it.nextCodepoint()) |p| {
        if (!isFirstLetterPunct(p)) break;
        len = it.i;
    }
    return len;
}

pub fn applyFirstLetter(bld: *Builder, block: *Box, style: *const ComputedStyle) !void {
    const tb = switch (firstLetterText(block)) {
        .found => |t| t,
        else => return,
    };
    const text = tb.textContent();
    const len = firstLetterLength(text, !tb.style.white_space.collapsesSpaces());
    if (len == 0) return;
    const floated = style.float != .none;
    const fl = try bld.newBox(if (floated) .block_flow else .inline_box, null, style);
    fl.anonymous = true;
    fl.inline_level = !floated;
    fl.is_first_letter = true;
    const ft = try bld.newBox(.text, tb.node, style);
    ft.inline_level = true;
    ft.generated_text = tb.generated_text;
    ft.text_start = tb.text_start;
    ft.text_end = tb.text_start + @as(u32, @intCast(len));
    ft.dom_base = tb.dom_base;
    fl.append(ft);
    tb.parent.?.insertBefore(fl, tb);
    var units: u32 = 0;
    var it = std.unicode.Utf8View.initUnchecked(text[0..len]).iterator();
    while (it.nextCodepoint()) |cp| units += if (cp >= 0x10000) 2 else 1;
    tb.dom_base += units;
    tb.text_start = ft.text_end;
    if (tb.textContent().len == 0) tb.remove();
}

fn hasCounter(list: []const v.CounterEntry, name: []const u8) bool {
    for (list) |e| if (std.mem.eql(u8, e.name, name)) return true;
    return false;
}

fn intAttr(el: *Node, name: []const u8) ?i64 {
    const e = el.asElement() orelse return null;
    const s = e.getAttribute(name) orelse return null;
    // (HTML's integers are 32-bit: others aren't values.)
    const n = std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t\n\r"), 10) catch return null;
    return if (n >= std.math.minInt(i32) and n <= std.math.maxInt(i32)) n else null;
}

/// Applies an element's (or pseudo-element's, `el` null) counter-reset,
/// counter-increment and counter-set, including HTML's implicit
/// list-item counter.
pub fn applyCounters(bld: *Builder, el: ?*Node, s: *const ComputedStyle) !void {
    const a = bld.arena;
    const d = bld.depth;
    // counter-reset (lists reset list-item implicitly).
    for (s.rare.counter_reset) |e| {
        var value: i64 = e.value;
        if (e.reversed and e.implicit) value = if (el) |n| countListItems(n) + 1 else 0;
        try bld.counters.reset(a, e.name, value, d, e.reversed);
        bld.record(.{ .reset = .{ .name = e.name, .value = value, .depth = d, .reversed = e.reversed } });
    }
    if (el) |n| if ((n.isHtml(.ol) or n.isHtml(.ul) or n.isHtml(.menu)) and !hasCounter(s.rare.counter_reset, "list-item")) {
        const reversed = n.isHtml(.ol) and n.data.element.hasAttribute("reversed");
        var value: i64 = 0;
        if (n.isHtml(.ol)) {
            if (intAttr(n, "start")) |st| {
                value = if (reversed) st +| 1 else st -| 1;
            } else if (reversed) value = countListItems(n) + 1;
        }
        try bld.counters.reset(a, "list-item", value, d, reversed);
        bld.record(.{ .reset = .{ .name = "list-item", .value = value, .depth = d, .reversed = reversed } });
    };
    // counter-increment (list items increment list-item implicitly).
    for (s.rare.counter_increment) |e| {
        const inst = try bld.counters.findOrCreate(a, e.name, d);
        inst.value +|= e.value;
        bld.record(.{ .inc = .{ .name = e.name, .delta = e.value, .depth = d, .auto = false } });
    }
    if (s.display.isListItem() and !hasCounter(s.rare.counter_increment, "list-item")) {
        const inst = try bld.counters.findOrCreate(a, "list-item", d);
        inst.value +|= if (inst.reversed) -1 else 1;
        bld.record(.{ .inc = .{ .name = "list-item", .delta = 0, .depth = d, .auto = true } });
    }
    // counter-set (li value="" sets list-item).
    for (s.rare.counter_set) |e| {
        const inst = try bld.counters.findOrCreate(a, e.name, d);
        inst.value = e.value;
        bld.record(.{ .set = .{ .name = e.name, .value = e.value, .depth = d } });
    }
    if (el) |n| if (n.isHtml(.li) and !hasCounter(s.rare.counter_set, "list-item")) {
        if (intAttr(n, "value")) |val| {
            const inst = try bld.counters.findOrCreate(a, "list-item", d);
            inst.value = val;
            bld.record(.{ .set = .{ .name = "list-item", .value = val, .depth = d } });
        }
    };
}

pub fn addMarker(bld: *Builder, li: *Box, node: *Node, style: *const ComputedStyle) !void {
    // ::marker rules style the marker (and `content` replaces its text).
    const marker_ps = if (node.isElement()) bld.styles.pseudoOf(node).marker else null;
    var custom_text: ?[]const u8 = null;
    if (marker_ps) |mp| if (mp.rare.content == .list) {
        bld.counter_read = false;
        custom_text = try bld.quoteText(mp, node);
        if (bld.counter_read) li.reads_counters = true;
    };
    if (custom_text == null and !style.rare.list_style_type.isNone() and !style.rare.list_style_type.isSymbol()) li.reads_counters = true;
    if (custom_text == null and style.rare.list_style_type.isNone() and style.rare.list_style_image == .none) return;
    const gop = try bld.marker_styles.getOrPut(bld.arena, .{ .item = style, .marker = marker_ps });
    if (!gop.found_existing) {
        // zlinter-disable-next-line no_undefined - fillMarkerStyle assigns the whole style first
        var tmp: ComputedStyle = undefined;
        try fillMarkerStyle(bld.arena, &tmp, style, marker_ps);
        gop.value_ptr.* = try bld.internStyle(&tmp);
    }
    const ms = gop.value_ptr.*;
    const m = try bld.newBox(.marker, node, ms);
    m.anonymous = true;
    m.inline_level = true;
    if (custom_text) |t| {
        m.generated_text = t;
    } else {
        if (style.rare.list_style_image != .none) (try m.extMut(bld.arena)).marker_image = style.rare.list_style_image;
        if (!style.rare.list_style_type.isSymbol()) {
            const n: i64 = if (bld.counters.find("list-item")) |inst| inst.value else blk: {
                li.ordinal_marker = true;
                break :blk listItemOrdinal(node);
            };
            m.generated_text = try counters_mod.markerText(bld.arena, style.rare.list_style_type, n);
        }
    }
    if (style.list_style_position == .inside) {
        li.append(m);
    } else {
        li.marker = m;
        m.parent = li;
    }
}

/// The ordinal value of a list item (HTML's list owner rules, simplified).
fn listItemOrdinal(li: *Node) i64 {
    // Find the owner: the nearest ancestor ol/ul/menu.
    var owner: ?*Node = li.parent;
    while (owner) |o| : (owner = o.parent) {
        if (o.isHtml(.ol) or o.isHtml(.ul) or o.isHtml(.menu)) break;
    }
    const own = owner orelse return 1;
    const oe = &own.data.element;
    const reversed = own.isHtml(.ol) and oe.hasAttribute("reversed");
    // Collect owned items in order.
    var count: i64 = 0;
    var it: ?*Node = own.first_child;
    while (it) |n| : (it = n.nextInTree(own)) {
        if (n.isHtml(.li) and ownerOf(n) == own) count += 1;
    }
    var start: i64 = if (reversed) count else 1;
    if (own.isHtml(.ol)) {
        if (oe.getAttribute("start")) |s| {
            if (std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t\n"), 10) catch null) |n| start = n;
        }
    }
    var value = start;
    var first = true;
    it = own.first_child;
    while (it) |n| : (it = n.nextInTree(own)) {
        if (!n.isHtml(.li) or ownerOf(n) != own) continue;
        if (!first) value +|= if (reversed) -1 else 1;
        first = false;
        if (n.data.element.getAttribute("value")) |vs| {
            if (std.fmt.parseInt(i64, std.mem.trim(u8, vs, " \t\n"), 10) catch null) |vv| value = vv;
        }
        if (n == li) return value;
    }
    return value;
}

fn ownerOf(li: *Node) ?*Node {
    var o = li.parent;
    while (o) |x| : (o = x.parent) {
        if (x.isHtml(.ol) or x.isHtml(.ul) or x.isHtml(.menu)) return x;
    }
    return null;
}

/// The language of an element: its nearest `lang` attribute (primary subtag).
fn elementLang(el: *Node) []const u8 {
    var p: ?*Node = el;
    while (p) |n| : (p = n.parent) {
        const e = n.asElement() orelse continue;
        const lang = e.getAttribute("lang") orelse continue;
        const end = std.mem.findAny(u8, lang, "-_") orelse lang.len;
        return std.mem.trim(u8, lang[0..end], " \t\n\r");
    }
    return "";
}

/// Open/close quotes (first and second level) for a language (CLDR, as in
/// Blink's quotes table). Unknown languages use English quotes.
fn quotesForLang(lang: []const u8) [4][]const u8 {
    const Q = struct { []const u8, [4][]const u8 };
    const table = [_]Q{
        .{ "fr", .{ "\u{AB}", "\u{BB}", "\u{AB}", "\u{BB}" } },
        .{ "de", .{ "\u{201E}", "\u{201C}", "\u{201A}", "\u{2018}" } },
        .{ "es", .{ "\u{AB}", "\u{BB}", "\u{201C}", "\u{201D}" } },
        .{ "it", .{ "\u{AB}", "\u{BB}", "\u{201C}", "\u{201D}" } },
        .{ "ru", .{ "\u{AB}", "\u{BB}", "\u{201E}", "\u{201C}" } },
        .{ "uk", .{ "\u{AB}", "\u{BB}", "\u{201E}", "\u{201C}" } },
        .{ "pl", .{ "\u{201E}", "\u{201D}", "\u{AB}", "\u{BB}" } },
        .{ "cs", .{ "\u{201E}", "\u{201C}", "\u{201A}", "\u{2018}" } },
        .{ "nl", .{ "\u{2018}", "\u{2019}", "\u{201C}", "\u{201D}" } },
        .{ "sv", .{ "\u{201D}", "\u{201D}", "\u{2019}", "\u{2019}" } },
        .{ "fi", .{ "\u{201D}", "\u{201D}", "\u{2019}", "\u{2019}" } },
        .{ "nb", .{ "\u{AB}", "\u{BB}", "\u{2018}", "\u{2019}" } },
        .{ "no", .{ "\u{AB}", "\u{BB}", "\u{2018}", "\u{2019}" } },
        .{ "el", .{ "\u{AB}", "\u{BB}", "\u{201C}", "\u{201D}" } },
        .{ "ja", .{ "\u{300C}", "\u{300D}", "\u{300E}", "\u{300F}" } },
    };
    for (table) |q| {
        if (std.ascii.eqlIgnoreCase(q[0], lang)) return q[1];
    }
    return .{ "\u{201C}", "\u{201D}", "\u{2018}", "\u{2019}" };
}

/// The number of list items owned by a list (for reversed counters).
fn countListItems(list: *Node) i64 {
    var count: i64 = 0;
    var it: ?*Node = list.first_child;
    while (it) |n| : (it = n.nextInTree(list)) {
        if (n.isHtml(.li) and ownerOf(n) == list) count += 1;
    }
    return count;
}
