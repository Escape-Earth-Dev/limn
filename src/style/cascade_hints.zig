//! Presentational hints: HTML attributes that map to CSS declarations.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const v = @import("../css/values.zig");
const numeric = @import("../css/numeric.zig");
const Numeric = numeric.Numeric;
const named_colors = @import("../css/named_colors.zig");
const props = @import("../css/properties.zig");
const Id = props.Id;
const color = @import("../css/color.zig");
const diff_mod = @import("diff.zig");
const Cascader = @import("cascader.zig").Cascader;

const HintBuilder = struct {
    a: Allocator,
    decls: std.ArrayList(props.Declaration) = .empty,

    fn put(h: *HintBuilder, comptime id: Id, x: props.Spec(id)) !void {
        try h.decls.append(h.a, .{ .id = id, .value = .{ .specified = @unionInit(props.Specified, @tagName(id), x) } });
    }

    fn wide(h: *HintBuilder, id: Id, w: props.CssWide) !void {
        try h.decls.append(h.a, .{ .id = id, .value = .{ .wide = w } });
    }

    fn margins(h: *HintBuilder, top: ?v.Size, right: ?v.Size, bottom: ?v.Size, left: ?v.Size) !void {
        if (top) |x| try h.put(.margin_top, x);
        if (right) |x| try h.put(.margin_right, x);
        if (bottom) |x| try h.put(.margin_bottom, x);
        if (left) |x| try h.put(.margin_left, x);
    }

    fn borderStyle(h: *HintBuilder, st: v.BorderStyle) !void {
        try h.put(.border_top_style, st);
        try h.put(.border_right_style, st);
        try h.put(.border_bottom_style, st);
        try h.put(.border_left_style, st);
    }

    fn borderWidth(h: *HintBuilder, w: f64) !void {
        const n = Numeric.px(w);
        try h.put(.border_top_width, n);
        try h.put(.border_right_width, n);
        try h.put(.border_bottom_width, n);
        try h.put(.border_left_width, n);
    }

    fn borderColor(h: *HintBuilder, col: color.Spec) !void {
        try h.put(.border_top_color, col);
        try h.put(.border_right_color, col);
        try h.put(.border_bottom_color, col);
        try h.put(.border_left_color, col);
    }

    fn padding(h: *HintBuilder, p: v.Size) !void {
        try h.put(.padding_top, p);
        try h.put(.padding_right, p);
        try h.put(.padding_bottom, p);
        try h.put(.padding_left, p);
    }
};

fn pxSize(x: f64) v.Size {
    return .{ .lp = Numeric.px(x) };
}

fn parseDimension(s_in: []const u8) ?v.Size {
    const s = std.mem.trim(u8, s_in, " \t\n\r\x0C");
    var i: usize = 0;
    while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '.')) i += 1;
    if (i == 0) return null;
    const num = std.fmt.parseFloat(f64, s[0..i]) catch return null;
    if (i < s.len and s[i] == '%') return .{ .lp = .{ .dim = .{ .value = num, .unit = .percent } } };
    return pxSize(num);
}

/// width/height attributes map to aspect-ratio: auto w / h.
fn aspectRatioHint(h: *HintBuilder, e: *const dom.Element) !void {
    const w = parseDimension(e.getAttribute("width") orelse return) orelse return;
    const ht = parseDimension(e.getAttribute("height") orelse return) orelse return;
    if (w.lp.dim.unit != .px or ht.lp.dim.unit != .px) return;
    try h.put(.aspect_ratio, .{ .auto = true, .ratio = .{ @floatCast(w.lp.dim.value), @floatCast(ht.lp.dim.value) } });
}

fn parseNonZeroDimension(s: []const u8) ?v.Size {
    const d = parseDimension(s) orelse return null;
    if (d == .lp and d.lp.dim.value == 0) return null;
    return d;
}

fn parseInt(s: []const u8) ?i32 {
    const t = std.mem.trim(u8, s, " \t\n\r\x0C");
    var end: usize = 0;
    if (end < t.len and (t[end] == '-' or t[end] == '+')) end += 1;
    while (end < t.len and std.ascii.isDigit(t[end])) end += 1;
    return std.fmt.parseInt(i32, t[0..end], 10) catch null;
}

fn legacyColor(s: []const u8) ?color.Spec {
    const c = named_colors.parseLegacy(s) orelse return null;
    return .{ .color = v.CssColor.fromRgba(c) };
}

fn alignToPlainTextAlign(s: []const u8) ?v.TextAlign {
    if (std.ascii.eqlIgnoreCase(s, "left")) return .left;
    if (std.ascii.eqlIgnoreCase(s, "right")) return .right;
    if (std.ascii.eqlIgnoreCase(s, "center")) return .center;
    if (std.ascii.eqlIgnoreCase(s, "justify")) return .justify;
    return null;
}

fn alignToTextAlign(s: []const u8) ?v.TextAlign {
    if (std.ascii.eqlIgnoreCase(s, "left")) return ._webkit_left;
    if (std.ascii.eqlIgnoreCase(s, "right")) return ._webkit_right;
    if (std.ascii.eqlIgnoreCase(s, "center") or std.ascii.eqlIgnoreCase(s, "middle")) return ._webkit_center;
    if (std.ascii.eqlIgnoreCase(s, "justify")) return .justify;
    return null;
}

fn valignToVerticalAlign(s: []const u8) ?v.VerticalAlign {
    if (std.ascii.eqlIgnoreCase(s, "top")) return .top;
    if (std.ascii.eqlIgnoreCase(s, "middle")) return .middle;
    if (std.ascii.eqlIgnoreCase(s, "bottom")) return .bottom;
    if (std.ascii.eqlIgnoreCase(s, "baseline")) return .baseline;
    return null;
}

fn listTypeFromAttr(s: []const u8) ?v.ListStyleType {
    if (s.len == 1) switch (s[0]) {
        '1' => return .{ .keyword = .decimal },
        'a' => return .{ .keyword = .lower_alpha },
        'A' => return .{ .keyword = .upper_alpha },
        'i' => return .{ .keyword = .lower_roman },
        'I' => return .{ .keyword = .upper_roman },
        else => {},
    };
    if (std.ascii.eqlIgnoreCase(s, "disc")) return .{ .keyword = .disc };
    if (std.ascii.eqlIgnoreCase(s, "circle")) return .{ .keyword = .circle };
    if (std.ascii.eqlIgnoreCase(s, "square")) return .{ .keyword = .square };
    if (std.ascii.eqlIgnoreCase(s, "none")) return .{ .keyword = .none };
    return null;
}

fn enclosingTable(node: *Node) ?*Node {
    var p = node.parent;
    while (p) |a| : (p = a.parent) {
        if (a.isHtml(.table)) return a;
    }
    return null;
}

pub fn presentationalHints(c: *Cascader, node: *Node) !void {
    const e = node.asElement() orelse return;
    if (e.namespace != .html) return;
    // A table cell with none of the attributes below gets the hints of its
    // table (cellpadding, border): the block the last such cell of that
    // table got (the one the hints made again would be found to equal).
    var plain_cell_of: ?*Node = null;
    if (e.tag == .td or e.tag == .th) {
        const plain = for (e.attributes.items) |at| {
            if (cellHintAttribute(at.name)) break false;
        } else true;
        if (plain) if (enclosingTable(node)) |table| {
            if (c.cell_hint_table == table) {
                try c.hint_blocks.append(c.gpa, c.cell_hint_block);
                return;
            }
            plain_cell_of = table;
        };
    }
    c.hint_decls.clearRetainingCapacity();
    var h: HintBuilder = .{ .a = c.gpa, .decls = c.hint_decls };
    defer c.hint_decls = h.decls;

    if (e.getAttribute("hidden")) |hv| {
        if (!std.ascii.eqlIgnoreCase(hv, "until-found")) try h.put(.display, .none);
    }
    try tagHints(c, &h, node, e);
    try alignHints(&h, e);
    if (h.decls.items.len == 0) return;
    @setEvalBranchQuota(1000000);
    var hasher = std.hash.Wyhash.init(0);
    diff_mod.deepHash([]const props.Declaration, &hasher, h.decls.items);
    const key = hasher.final();
    if (c.hint_cache.get(key)) |blk| if (diff_mod.deepEql([]const props.Declaration, blk.decls, h.decls.items)) {
        try c.hint_blocks.append(c.gpa, blk);
        if (plain_cell_of) |table| {
            c.cell_hint_table = table;
            c.cell_hint_block = blk;
        }
        return;
    };
    const blk = try c.arena.create(props.Block);
    blk.* = .{ .decls = try c.arena.dupe(props.Declaration, h.decls.items) };
    try c.hint_cache.put(c.gpa, key, blk);
    try c.hint_blocks.append(c.gpa, blk);
    if (plain_cell_of) |table| {
        c.cell_hint_table = table;
        c.cell_hint_block = blk;
    }
}

/// The hints particular to an element's tag.
fn tagHints(c: *const Cascader, h: *HintBuilder, node: *Node, e: *const dom.Element) !void {
    // zlinter-disable-next-line require_exhaustive_enum_switch - most HTML tags have no hints of their own
    switch (e.tag) {
        .img, .video, .iframe, .embed, .object => try replacedHints(h, e),
        .canvas => try aspectRatioHint(h, e),
        .input => {
            const t = e.getAttribute("type") orelse "";
            if (std.ascii.eqlIgnoreCase(t, "image")) {
                if (e.getAttribute("width")) |w| if (parseDimension(w)) |sz| try h.put(.width, sz);
                if (e.getAttribute("height")) |hv| if (parseDimension(hv)) |sz| try h.put(.height, sz);
                try aspectRatioHint(h, e);
            }
        },
        .table => try tableHints(h, e),
        .td, .th => try cellHints(h, node, e),
        .col, .colgroup => {
            if (e.getAttribute("width")) |w| if (parseNonZeroDimension(w)) |sz| try h.put(.width, sz);
        },
        .ol, .ul, .li => {
            if (e.getAttribute("type")) |t| if (listTypeFromAttr(t)) |lt| try h.put(.list_style_type, lt);
        },
        .hr => try hrHints(h, e),
        .body => try bodyHints(h, e),
        .a, .area => {
            if (c.link_color) |col| if (e.hasAttribute("href")) try h.put(.color, .{ .color = col });
        },
        .br => {
            if (e.getAttribute("clear")) |cl| {
                const x: ?v.Clear = if (std.ascii.eqlIgnoreCase(cl, "all") or std.ascii.eqlIgnoreCase(cl, "both")) .both else if (std.ascii.eqlIgnoreCase(cl, "left")) .left else if (std.ascii.eqlIgnoreCase(cl, "right")) .right else null;
                if (x) |y| try h.put(.clear, y);
            }
        },
        .textarea => {
            if (e.getAttribute("wrap")) |w| if (std.ascii.eqlIgnoreCase(w, "off")) {
                try h.put(.white_space_collapse, .preserve);
                try h.put(.text_wrap_mode, .nowrap);
                try h.put(.overflow_wrap, .normal);
            };
        },
        .caption => {
            if (e.getAttribute("align")) |al| {
                if (std.ascii.eqlIgnoreCase(al, "top")) try h.put(.caption_side, .top) else if (std.ascii.eqlIgnoreCase(al, "bottom")) try h.put(.caption_side, .bottom);
            }
        },
        else => {},
    }
}

/// The legacy align, valign and bgcolor hints of table parts, paragraphs and headings.
fn alignHints(h: *HintBuilder, e: *const dom.Element) !void {
    // zlinter-disable-next-line require_exhaustive_enum_switch - the other HTML tags have no such hints
    switch (e.tag) {
        .td, .th, .tr, .thead, .tbody, .tfoot, .col, .colgroup => {
            if (e.getAttribute("align")) |al| if (alignToTextAlign(al)) |ta| try h.put(.text_align, ta);
            if (e.getAttribute("valign")) |va| if (valignToVerticalAlign(va)) |x| try h.put(.vertical_align, x);
            if (e.getAttribute("bgcolor")) |cl| if (legacyColor(cl)) |col| try h.put(.background_color, col);
        },
        .p, .div => {
            if (e.getAttribute("align")) |al| if (alignToTextAlign(al)) |ta| try h.put(.text_align, ta);
        },
        .h1, .h2, .h3, .h4, .h5, .h6, .legend => {
            if (e.getAttribute("align")) |al| if (alignToPlainTextAlign(al)) |ta| try h.put(.text_align, ta);
        },
        else => {},
    }
}

/// Hints of img, video, iframe, embed and object.
fn replacedHints(h: *HintBuilder, e: *const dom.Element) !void {
    if (e.tag == .img or e.tag == .object or e.tag == .embed or e.tag == .iframe) if (e.getAttribute("align")) |al| {
        const va: ?v.VerticalAlign = if (std.ascii.eqlIgnoreCase(al, "middle")) .baseline_middle else if (std.ascii.eqlIgnoreCase(al, "absmiddle")) .middle else if (std.ascii.eqlIgnoreCase(al, "top")) .top else if (std.ascii.eqlIgnoreCase(al, "texttop")) .text_top else if (std.ascii.eqlIgnoreCase(al, "absbottom")) .bottom else if (std.ascii.eqlIgnoreCase(al, "bottom") or std.ascii.eqlIgnoreCase(al, "baseline")) .baseline else null;
        if (va) |x| {
            try h.put(.vertical_align, x);
        } else if (std.ascii.eqlIgnoreCase(al, "left")) {
            try h.put(.float, .left);
            try h.put(.vertical_align, .top);
        } else if (std.ascii.eqlIgnoreCase(al, "right")) {
            try h.put(.float, .right);
            try h.put(.vertical_align, .top);
        }
    };
    if (e.tag == .img or e.tag == .object or e.tag == .embed) {
        if (e.getAttribute("hspace")) |hs| if (parseDimension(hs)) |sz| try h.margins(null, sz, null, sz);
        if (e.getAttribute("vspace")) |vs| if (parseDimension(vs)) |sz| try h.margins(sz, null, sz, null);
    }
    if (e.tag == .img or e.tag == .object) if (e.getAttribute("border")) |b| {
        try h.borderWidth(@floatFromInt(@max(0, parseInt(b) orelse 0)));
        try h.borderStyle(.solid);
    };
    if (e.tag == .iframe) if (e.getAttribute("frameborder")) |fb| {
        if ((parseInt(fb) orelse 0) == 0) try h.borderWidth(0);
    };
    if (e.getAttribute("width")) |w| if (parseDimension(w)) |sz| try h.put(.width, sz);
    if (e.getAttribute("height")) |hv| if (parseDimension(hv)) |sz| try h.put(.height, sz);
    if (e.tag == .img or e.tag == .video) try aspectRatioHint(h, e);
}

/// Hints of a table.
fn tableHints(h: *HintBuilder, e: *const dom.Element) !void {
    if (e.getAttribute("width")) |w| if (parseNonZeroDimension(w)) |sz| try h.put(.width, sz);
    if (e.getAttribute("height")) |hv| if (parseDimension(hv)) |sz| try h.put(.height, sz);
    if (e.getAttribute("cellspacing")) |cs| if (parseInt(cs)) |n| if (n >= 0) {
        const l = Numeric.px(@floatFromInt(n));
        try h.put(.border_spacing, .{ l, l });
    };
    if (e.getAttribute("border")) |b| {
        const n: i32 = if (b.len == 0) 1 else parseInt(b) orelse 1;
        if (n > 0) {
            try h.borderWidth(@floatFromInt(n));
            try h.borderStyle(.outset);
        }
    }
    if (e.getAttribute("bgcolor")) |cl| if (legacyColor(cl)) |col| try h.put(.background_color, col);
    if (e.getAttribute("align")) |al| {
        if (std.ascii.eqlIgnoreCase(al, "center")) {
            try h.put(.margin_left, .auto);
            try h.put(.margin_right, .auto);
        } else if (std.ascii.eqlIgnoreCase(al, "left")) {
            try h.put(.float, .left);
        } else if (std.ascii.eqlIgnoreCase(al, "right")) {
            try h.put(.float, .right);
        }
    }
}

/// Hints of a table cell (some from its table).
fn cellHints(h: *HintBuilder, node: *Node, e: *const dom.Element) !void {
    // Cell padding from the table's cellpadding attribute (default 1px).
    if (enclosingTable(node)) |table| {
        var pad: f64 = 1;
        if (table.data.element.getAttribute("cellpadding")) |cp| {
            if (parseInt(cp)) |n| pad = @floatFromInt(@max(n, 0));
        }
        try h.padding(pxSize(pad));
        if (table.data.element.getAttribute("border")) |b| {
            const n: i32 = if (b.len == 0) 1 else parseInt(b) orelse 1;
            if (n > 0) {
                try h.borderWidth(1);
                try h.borderStyle(.inset);
                try h.wide(.border_top_color, .inherit);
                try h.wide(.border_right_color, .inherit);
                try h.wide(.border_bottom_color, .inherit);
                try h.wide(.border_left_color, .inherit);
            }
        }
    }
    if (e.getAttribute("width")) |w| if (parseNonZeroDimension(w)) |sz| try h.put(.width, sz);
    if (e.getAttribute("height")) |hv| if (parseNonZeroDimension(hv)) |sz| try h.put(.height, sz);
    if (e.hasAttribute("nowrap")) {
        try h.put(.white_space_collapse, .collapse);
        try h.put(.text_wrap_mode, .nowrap);
    }
}

/// Hints of an hr.
fn hrHints(h: *HintBuilder, e: *const dom.Element) !void {
    if (e.getAttribute("align")) |al| {
        const zero = pxSize(0);
        if (std.ascii.eqlIgnoreCase(al, "left")) {
            try h.margins(null, .auto, null, zero);
        } else if (std.ascii.eqlIgnoreCase(al, "right")) {
            try h.margins(null, zero, null, .auto);
        } else {
            try h.margins(null, .auto, null, .auto);
        }
    }
    if (e.getAttribute("width")) |w| {
        if (std.mem.eql(u8, std.mem.trim(u8, w, " \t\n\r\x0C"), "0")) {
            try h.put(.width, pxSize(1));
        } else if (parseNonZeroDimension(w)) |sz| try h.put(.width, sz);
    }
    if (e.getAttribute("color")) |cl| if (legacyColor(cl)) |col| {
        try h.borderStyle(.solid);
        try h.borderColor(col);
        try h.put(.background_color, col);
    };
    if (e.hasAttribute("noshade") and !e.hasAttribute("color")) {
        const gray: color.Spec = .{ .color = v.CssColor.rgb(128, 128, 128) };
        try h.borderStyle(.solid);
        try h.borderColor(gray);
        try h.put(.background_color, gray);
    }
    if (e.getAttribute("size")) |sz| if (parseInt(sz)) |n| {
        if (n <= 1) {
            try h.put(.border_bottom_width, Numeric.px(0));
        } else {
            try h.put(.height, pxSize(@floatFromInt(n - 2)));
        }
    };
}

/// Hints of the body.
fn bodyHints(h: *HintBuilder, e: *const dom.Element) !void {
    if (e.getAttribute("bgcolor")) |cl| if (legacyColor(cl)) |col| try h.put(.background_color, col);
    if (e.getAttribute("text")) |cl| if (legacyColor(cl)) |col| try h.put(.color, col);
    const mw = e.getAttribute("marginwidth") orelse e.getAttribute("leftmargin");
    if (mw) |m| if (parseDimension(m)) |sz| try h.margins(null, sz, null, sz);
    const mh = e.getAttribute("marginheight") orelse e.getAttribute("topmargin");
    if (mh) |m| if (parseDimension(m)) |sz| try h.margins(sz, null, sz, null);
}

/// The attributes of a table cell that presentational hints come from.
fn cellHintAttribute(name: []const u8) bool {
    inline for (.{ "hidden", "width", "height", "nowrap", "align", "valign", "bgcolor" }) |n| {
        if (std.ascii.eqlIgnoreCase(name, n)) return true;
    }
    return false;
}

/// The unvisited link color set by `<body link>`, if any.
pub fn bodyLinkColor(doc: *dom.Document) ?v.CssColor {
    const b = doc.body() orelse return null;
    const e = b.asElement() orelse return null;
    if (e.tag != .body) return null;
    const cl = named_colors.parseLegacy(e.getAttribute("link") orelse return null) orelse return null;
    return v.CssColor.fromRgba(cl);
}
