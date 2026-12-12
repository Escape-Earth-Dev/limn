//! Box tree construction: the boxes of an element (by its display and
//! kind of content) and of its children, or their leaving out.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const ComputedStyle = @import("../style/computed.zig").ComputedStyle;
const computed = @import("../style/computed.zig");
const cascade = @import("../style/cascade.zig");
const selector = @import("../css/selector.zig");
const Box = @import("box.zig").Box;
const ControlKind = @import("box.zig").ControlKind;
const Kind = @import("box.zig").Kind;
const Builder = @import("box_builder.zig").Builder;
const isVertical = @import("box_builder.zig").Builder.isVertical;

pub fn boxForElement(bld: *Builder, el: *Node, style: *const ComputedStyle) !?*Box {
    const e = &el.data.element;
    const d = style.display;
    if (e.namespace != .html) {
        // SVG/MathML are not supported: render nothing.
        return null;
    }
    // Replaced and widget elements.
    // zlinter-disable-next-line require_exhaustive_enum_switch - HTML tag vocabulary: elements not listed take the default
    switch (e.tag) {
        .img, .video, .iframe, .embed, .audio, .object => replaced: {
            // An embed without a resource represents nothing.
            if (e.tag == .embed and e.getAttribute("src") == null and e.getAttribute("type") == null) return null;
            // An object shows its fallback content unless it embeds an
            // image or has no fallback content (then it is a plugin
            // placeholder box).
            if (e.tag == .object and !objectIsImage(e) and hasFallbackContent(el)) break :replaced;
            const b = try bld.newBox(.replaced, el, style);
            b.inline_level = d.isInlineLevel();
            return b;
        },
        .input => {
            if (e.getAttribute("type")) |t| {
                if (std.ascii.eqlIgnoreCase(t, "image")) {
                    // An image button is a replaced element.
                    const ib = try bld.newBox(.replaced, el, style);
                    ib.inline_level = d.isInlineLevel();
                    return ib;
                }
            }
            const b = try bld.newBox(.control, el, style);
            b.control = inputControlKind(e);
            b.inline_level = d.isInlineLevel();
            if (b.control == .push_button) b.generated_text = inputButtonLabel(e);
            if (b.control == .file) if (bld.styles.pseudoOf(el).file_selector_button) |bs| {
                (try b.extMut(bld.arena)).button_style = bs;
            };
            return b;
        },
        .select => {
            const b = try bld.newBox(.control, el, style);
            b.control = if (selector.isListBox(el)) .select_list_box else .select_menu;
            b.inline_level = d.isInlineLevel();
            return b;
        },
        .textarea, .meter, .progress => {
            const b = try bld.newBox(.control, el, style);
            b.control = if (e.tag == .textarea) .textarea else if (e.tag == .meter) .meter else .progress;
            b.inline_level = d.isInlineLevel();
            return b;
        },
        .geolocation => {
            const b = try bld.newBox(.control, el, style);
            b.control = .permission;
            b.inline_level = d.isInlineLevel();
            b.generated_text = permission_label;
            // The label is set in the sans-serif family.
            const ls = try bld.anonymousStyle(style, .@"inline");
            ls.font_family = &.{"sans-serif"};
            (try b.extMut(bld.arena)).label_style = ls;
            return b;
        },
        .br => return try bld.newBox(.line_break, el, style),
        .wbr => return try bld.newBox(.word_break, el, style),
        else => {},
    }
    const kind: Kind = switch (d) {
        .none => unreachable,
        // (Only the root gets here: display: contents makes it a block.)
        .contents => .block_flow,
        .@"inline", .ruby, .ruby_text => .inline_box,
        .block, .inline_block, .flow_root, .list_item, .inline_list_item, .flex, .inline_flex, .grid, .inline_grid, ._webkit_box, ._webkit_inline_box => .block_flow,
        .table, .inline_table => .table,
        .table_row_group, .table_header_group, .table_footer_group => .table_section,
        .table_row => .table_row,
        .table_cell => .table_cell,
        .table_caption => .table_caption,
        .table_column_group => .table_column_group,
        .table_column => .table_column,
    };
    const b = try bld.newBox(kind, el, style);
    b.inline_level = d.isInlineLevel();
    if (kind == .table_cell) {
        b.col_span = parseSpan(e.getAttribute("colspan"), 1, 1000);
        b.row_span = parseSpan(e.getAttribute("rowspan"), 1, 65534);
        if (e.getAttribute("rowspan")) |rs| {
            if (std.fmt.parseInt(u32, std.mem.trim(u8, rs, " \t\n"), 10) catch null) |n| {
                if (n == 0) b.row_span = 0; // spans to the end of the section
            }
        }
    }
    if (kind == .table_column or kind == .table_column_group) {
        b.col_span = parseSpan(e.getAttribute("span"), 1, 1000);
    }
    return b;
}

pub fn appendText(bld: *Builder, parent: *Box, node: *Node, style: *const ComputedStyle) !void {
    const t = try bld.newBox(.text, node, style);
    t.inline_level = true;
    parent.append(t);
}

pub fn appendGenerated(bld: *Builder, parent: *Box, style: *const ComputedStyle, text: []const u8, node: *Node) !void {
    // ::before/::after generate a box of their display type (blocks,
    // inline-blocks, floats and positioned boxes are block containers).
    const d = style.display;
    // zlinter-disable-next-line require_exhaustive_enum_switch - display vocabulary: display types not listed take the default
    const kind: Kind = switch (d) {
        .@"inline", .ruby, .ruby_text, .none, .contents => .inline_box,
        else => .block_flow,
    };
    const b = try bld.newBox(kind, node, style);
    b.anonymous = true;
    b.inline_level = d.isInlineLevel();
    // url() images in the content list (before the text when listed first).
    var images_first = false;
    var has_images = false;
    if (style.rare.content == .list) for (style.rare.content.list.items, 0..) |item, k| {
        if (item == .url) {
            has_images = true;
            if (k == 0) images_first = true;
        }
    };
    if (has_images and images_first) try bld.appendContentImages(b, style);
    const t = try bld.newBox(.text, null, style);
    t.inline_level = true;
    t.generated_text = text;
    b.append(t);
    if (has_images and !images_first) try bld.appendContentImages(b, style);
    parent.append(b);
}

pub fn appendContentImages(bld: *Builder, b: *Box, style: *const ComputedStyle) !void {
    for (style.rare.content.list.items) |item| {
        if (item != .url) continue;
        const is = try bld.sharedAnonymousStyle(style, .@"inline");
        const img = try bld.newBox(.replaced, null, is);
        img.anonymous = true;
        img.inline_level = true;
        (try img.extMut(bld.arena)).image_url = item.url;
        b.append(img);
    }
}

pub fn buildOrSkipChildren(bld: *Builder, b: *Box, el: *Node) Allocator.Error!void {
    if (bld.skip and b.kind == .block_flow and !b.isFlexOrGridContainer() and bld.innermostContainer(el)) {
        var floats = false;
        // (Nothing inside with counter, quote or float effects: nothing
        // to apply.)
        const flags = cascade.subtree_flags;
        const quiet = if (bld.subtreeFlags(el)) |f| f & (flags.pseudo | flags.below(flags.counters | flags.list_item | flags.pseudo)) == 0 else false;
        if (quiet) floats = bld.subtreeFlags(el).? & flags.below(flags.floats) != 0 else try bld.skipChildren(b.kind, b.control, el, &floats);
        try bld.skipped.append(bld.arena, b);
        b.skipped_floats = floats;
        return;
    }
    if (bld.skip and bld.leftOutWhole(b, el)) {
        var floats = false;
        const flags = cascade.subtree_flags;
        const quiet = if (bld.subtreeFlags(el)) |f| f & (flags.pseudo | flags.below(flags.counters | flags.list_item | flags.pseudo)) == 0 else false;
        if (quiet) floats = bld.subtreeFlags(el).? & flags.below(flags.floats) != 0 else try bld.skipChildren(b.kind, b.control, el, &floats);
        try bld.skipped_blocks.append(bld.arena, b);
        b.contents_skipped = true;
        return;
    }
    try bld.buildChildren(b, el);
}

/// Measuring layouts: whether `b` (of `el`) is a block-level box in
/// a block container that a measuring layout leaves out whole (no
/// size container in it, no float that could reach out).
pub fn leftOutWhole(bld: *const Builder, b: *const Box, el: *Node) bool {
    const p = b.parent orelse return false;
    if (p.kind != .block_flow or p.isFlexOrGridContainer() or p.hidden_content) return false;
    if (p.style.rare.column_count != null or p.style.rare.column_width != null) return false;
    if (p.node) |pn| if (pn.isHtml(.fieldset) or pn.isHtml(.legend) or pn.isHtml(.button) or pn.isHtml(.details)) return false;
    if (b.kind != .block_flow or b.anonymous) return false;
    if (!b.isOutOfFlow() and (b.inline_level or b.style.float != .none)) return false;
    const bfc = b.establishesBfc();
    // (Known from the cascade: no walk.)
    const flags = cascade.subtree_flags;
    if (bld.subtreeFlags(el)) |f| {
        if (f & (flags.container | flags.below(flags.container)) != 0) return false;
        return bfc or f & (flags.pseudo | flags.below(flags.floats | flags.pseudo)) == 0;
    }
    var it: ?*Node = el;
    while (it) |n| : (it = n.nextInTree(el)) {
        if (!n.isElement()) continue;
        const ns = bld.styles.get(n) orelse continue;
        if (ns.container_type != .normal) return false;
        if (!bfc and n != el and ns.float != .none) return false;
        if (!bfc) {
            const ps = bld.styles.pseudoOf(n);
            if (ps.before) |x| if (x.float != .none) return false;
            if (ps.after) |x| if (x.float != .none) return false;
        }
    }
    return true;
}

/// Styles.subtree of `el` (null: not known).
pub fn subtreeFlags(bld: *const Builder, el: *Node) ?u16 {
    const f = bld.styles.subtree;
    return if (el.id < f.len) f[el.id] else null;
}

/// A size container (container-type) with none among its descendants.
pub fn innermostContainer(bld: *const Builder, el: *Node) bool {
    const st = bld.styles.get(el) orelse return false;
    if (st.container_type == .normal) return false;
    const flags = cascade.subtree_flags;
    if (bld.subtreeFlags(el)) |f| return f & flags.below(flags.container) == 0;
    var c = el.first_child;
    while (c) |n| : (c = n.nextInTree(el)) {
        if (!n.isElement()) continue;
        if (bld.styles.get(n)) |ns| if (ns.container_type != .normal) return false;
    }
    return true;
}

/// What building the children of `el` (generating a box of `kind`)
/// does to the counters and quote depth, without building them (the
/// same traversal as buildChildren); `floats` is set when a float
/// would be among them.
pub fn skipChildren(bld: *Builder, kind: Kind, control: ControlKind, el: *Node, floats: *bool) Allocator.Error!void {
    bld.depth += 1;
    defer {
        bld.leaveScope();
        bld.depth -= 1;
    }
    const pseudo = bld.styles.pseudoOf(el);
    if (pseudo.before) |ps| {
        try bld.applyCounters(null, ps);
        _ = try bld.quoteText(ps, el);
        if (ps.float != .none) floats.* = true;
    }
    if (kind == .control and control == .select_list_box) return;
    switch (kind) {
        .replaced, .control, .line_break, .word_break, .table_column => {
            if (pseudo.after) |ps| _ = try bld.quoteText(ps, el);
            return;
        },
        .block_flow, .inline_box, .text, .marker, .table, .table_section, .table_row, .table_cell, .table_caption, .table_column_group => {},
    }
    if (el.isHtml(.details)) {
        var summary = false;
        var c = el.first_child;
        while (c) |n| : (c = n.next_sibling) if (n.isHtml(.summary)) {
            summary = true;
            break;
        };
        // The default summary's marker (addMarker).
        if (!summary) if (pseudo.marker) |mp| if (mp.rare.content == .list) {
            _ = try bld.quoteText(mp, el);
        };
    }
    try bld.skipList(el, floats);
    if (pseudo.after) |ps| {
        try bld.applyCounters(null, ps);
        _ = try bld.quoteText(ps, el);
        if (ps.float != .none) floats.* = true;
    }
    if (pseudo.first_letter) |fl| if (fl.float != .none) {
        floats.* = true;
    };
}

/// The child loop of buildChildren / buildContents for skipChildren.
pub fn skipList(bld: *Builder, el: *Node, floats: *bool) Allocator.Error!void {
    var child = el.first_child;
    while (child) |n| : (child = n.next_sibling) {
        if (!n.isElement()) continue;
        const cs = bld.styles.get(n) orelse continue;
        if (cs.display == .none) continue;
        if (cs.display == .contents) {
            try bld.skipList(n, floats);
            continue;
        }
        const k = elementKind(n, cs) orelse continue;
        if (cs.float != .none) floats.* = true;
        try bld.applyCounters(n, cs);
        if (cs.display.isListItem()) {
            // addMarker's ::marker content.
            if (bld.styles.pseudoOf(n).marker) |mp| if (mp.rare.content == .list) {
                _ = try bld.quoteText(mp, n);
            };
        }
        try bld.skipChildren(k.kind, k.control, n, floats);
    }
}

/// The kind of box boxForElement generates for an element (null: none).
fn elementKind(el: *Node, style: *const ComputedStyle) ?struct { kind: Kind, control: ControlKind = .text_field } {
    const e = &el.data.element;
    if (e.namespace != .html) return null;
    // zlinter-disable-next-line require_exhaustive_enum_switch - HTML tag vocabulary: elements not listed take the default
    switch (e.tag) {
        .img, .video, .iframe, .embed, .audio, .object => replaced: {
            if (e.tag == .embed and e.getAttribute("src") == null and e.getAttribute("type") == null) return null;
            if (e.tag == .object and !objectIsImage(e) and hasFallbackContent(el)) break :replaced;
            return .{ .kind = .replaced };
        },
        .input => {
            if (e.getAttribute("type")) |t| if (std.ascii.eqlIgnoreCase(t, "image")) return .{ .kind = .replaced };
            return .{ .kind = .control, .control = inputControlKind(e) };
        },
        .select => return .{ .kind = .control, .control = if (selector.isListBox(el)) .select_list_box else .select_menu },
        .textarea, .meter, .progress, .geolocation => return .{ .kind = .control },
        .br => return .{ .kind = .line_break },
        .wbr => return .{ .kind = .word_break },
        else => {},
    }
    return .{
        .kind = switch (style.display) {
            .none => unreachable,
            // (Only the root gets here: display: contents makes it a block.)
            .contents => .block_flow,
            .@"inline", .ruby, .ruby_text => .inline_box,
            .block, .inline_block, .flow_root, .list_item, .inline_list_item, .flex, .inline_flex, .grid, .inline_grid, ._webkit_box, ._webkit_inline_box => .block_flow,
            .table, .inline_table => .table,
            .table_row_group, .table_header_group, .table_footer_group => .table_section,
            .table_row => .table_row,
            .table_cell => .table_cell,
            .table_caption => .table_caption,
            .table_column_group => .table_column_group,
            .table_column => .table_column,
        },
    };
}

pub fn buildChildren(bld: *Builder, parent: *Box, el: *Node) Allocator.Error!void {
    bld.depth += 1;
    defer {
        bld.leaveScope();
        bld.depth -= 1;
    }
    const pseudo = bld.styles.pseudoOf(el);
    const no_reuse = pseudo.first_letter != null or pseudo.first_line != null or isVertical(parent.style.writing_mode);
    if (no_reuse) bld.no_reuse_depth += 1;
    defer if (no_reuse) {
        bld.no_reuse_depth -= 1;
    };
    if (pseudo.before) |ps| {
        try bld.applyCounters(null, ps);
        bld.counter_read = false;
        const t = try bld.quoteText(ps, el);
        if (bld.counter_read) parent.reads_counters = true;
        try bld.appendGenerated(parent, ps, t, el);
    }

    // A list box lays out its options as block boxes.
    if (parent.kind == .control and parent.control == .select_list_box) {
        try bld.visitSubtree(el);
        try bld.buildListBoxItems(parent, el);
        return;
    }
    // Elements whose DOM children are not rendered.
    switch (parent.kind) {
        .replaced, .control, .line_break, .word_break, .table_column => {
            try bld.visitSubtree(el);
            if (pseudo.after) |ps| _ = try bld.quoteText(ps, el);
            return;
        },
        .block_flow, .inline_box, .text, .marker, .table, .table_section, .table_row, .table_cell, .table_caption, .table_column_group => {},
    }

    const is_details = el.isHtml(.details);
    var details_summary: ?*Node = null;
    var details_content: ?*Box = null;
    if (is_details) {
        var c = el.first_child;
        while (c) |n| : (c = n.next_sibling) {
            if (n.isHtml(.summary)) {
                details_summary = n;
                break;
            }
        }
        if (details_summary == null) {
            // Without a summary child, the details element shows a default one.
            const ss = try bld.anonymousStyle(parent.style, .list_item);
            (try computed.ownRareCopy(bld.arena, ss)).list_style_type = .{ .keyword = if (el.data.element.hasAttribute("open")) .disclosure_open else .disclosure_closed };
            ss.list_style_position = .inside;
            const sb = try bld.newBox(.block_flow, null, ss);
            sb.anonymous = true;
            try bld.addMarker(sb, el, ss);
            const t = try bld.newBox(.text, null, ss);
            t.inline_level = true;
            t.generated_text = "Details";
            sb.append(t);
            parent.append(sb);
        }
        // The ::details-content pseudo-element (a block).
        const cs = if (pseudo.details_content) |dcs| blk: {
            const st = try bld.arena.create(ComputedStyle);
            st.* = dcs.*;
            st.display = .block;
            break :blk st;
        } else try bld.anonymousStyle(parent.style, .block);
        details_content = try bld.newBox(.block_flow, null, cs);
        details_content.?.anonymous = true;
        details_content.?.hidden_content = !el.data.element.hasAttribute("open");
    }

    var child = el.first_child;
    while (child) |n| : (child = n.next_sibling) {
        var target = parent;
        if (is_details and n != details_summary) target = details_content.?;
        switch (n.data) {
            .text => {
                try bld.visit(n);
                // (Left out by fixBlockContainer anyway.)
                if (target == parent and bld.no_reuse_depth == 0 and bld.droppedSpace(parent, n)) continue;
                try bld.appendText(target, n, parent.style);
            },
            // (Top layer elements are laid out under the root.)
            .element => if (n.document.topLayerKind(n) == null) try bld.buildElement(target, n) else try bld.visitSubtree(n),
            else => {},
        }
    }
    if (details_content) |dc| parent.append(dc);
    if (pseudo.after) |ps| {
        try bld.applyCounters(null, ps);
        bld.counter_read = false;
        const t = try bld.quoteText(ps, el);
        if (bld.counter_read) parent.reads_counters = true;
        try bld.appendGenerated(parent, ps, t, el);
    }
    // Vertical writing mode roots: wrap the content for rotation.
    if (parent.kind == .block_flow and !parent.isFlexOrGridContainer() and isVertical(parent.style.writing_mode)) {
        const ps = if (el.parent) |pn| (if (pn.isElement()) bld.styles.get(pn) else null) else null;
        if (ps == null or !isVertical(ps.?.writing_mode)) try bld.wrapVertical(parent);
    }
    if (pseudo.first_line) |fl| switch (parent.kind) {
        .block_flow, .table_cell, .table_caption => parent.first_line_style = fl,
        .inline_box, .text, .replaced, .control, .line_break, .word_break, .marker, .table, .table_section, .table_row, .table_column_group, .table_column => {},
    };
    if (pseudo.first_letter) |fl| switch (parent.kind) {
        .block_flow, .table_cell, .table_caption => if (!parent.isFlexOrGridContainer()) try bld.applyFirstLetter(parent, fl),
        .inline_box, .text, .replaced, .control, .line_break, .word_break, .marker, .table, .table_section, .table_row, .table_column_group, .table_column => {},
    };
}

fn parseSpan(attr: ?[]const u8, default: u32, max_value: u32) u32 {
    const s = attr orelse return default;
    const t = std.mem.trim(u8, s, " \t\n\r\x0C");
    var end: usize = 0;
    while (end < t.len and std.ascii.isDigit(t[end])) end += 1;
    const n = std.fmt.parseInt(u32, t[0..end], 10) catch return default;
    if (n == 0) return default;
    return @min(n, max_value);
}

fn inputControlKind(e: *const dom.Element) ControlKind {
    const t = e.getAttribute("type") orelse return .text_field;
    const map = std.StaticStringMap(ControlKind).initComptime(.{
        .{ "checkbox", .checkbox },
        .{ "radio", .radio },
        .{ "submit", .push_button },
        .{ "reset", .push_button },
        .{ "button", .push_button },
        .{ "password", .password_field },
        .{ "file", .file },
        .{ "range", .range },
        .{ "color", .color },
        .{ "date", .date_time },
        .{ "time", .date_time },
        .{ "datetime-local", .date_time },
        .{ "month", .date_time },
        .{ "week", .date_time },
    });
    var buf: [16]u8 = undefined;
    if (t.len > buf.len) return .text_field;
    return map.get(std.ascii.lowerString(&buf, t)) orelse .text_field;
}

fn inputButtonLabel(e: *const dom.Element) []const u8 {
    if (e.getAttribute("value")) |val| return val;
    const t = e.getAttribute("type") orelse "";
    if (std.ascii.eqlIgnoreCase(t, "submit")) return "Submit";
    if (std.ascii.eqlIgnoreCase(t, "reset")) return "Reset";
    return "";
}

/// Whether an object's `data` names an image.
pub fn objectIsImage(e: anytype) bool {
    const data = e.getAttribute("data") orelse return false;
    if (e.getAttribute("type")) |t| return std.ascii.startsWithIgnoreCase(t, "image/");
    const exts = [_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".ico", ".avif" };
    for (exts) |x| {
        if (std.ascii.endsWithIgnoreCase(data, x)) return true;
    }
    return false;
}

/// Whether an element has children other than whitespace text.
fn hasFallbackContent(el: *Node) bool {
    var c = el.first_child;
    while (c) |n| : (c = n.next_sibling) {
        switch (n.data) {
            .element => return true,
            .text => |t| {
                for (t.items) |ch| {
                    if (ch != ' ' and ch != '\t' and ch != '\n' and ch != '\r' and ch != 0x0C) return true;
                }
            },
            else => {},
        }
    }
    return false;
}

/// The label of a `<geolocation>` permission element (en-US).
const permission_label = "Use location";
