//! Focus: which elements can be focused (HTML's focusable areas), their
//! tabindex, and sequential focus navigation (Tab / Shift+Tab): elements
//! with a positive tabindex first (by value, then document order), then
//! those with tabindex 0 or focusable by default, in document order.

const std = @import("std");
const dom = @import("../dom.zig");
const Node = dom.Node;
const selector = @import("../css/selector.zig");
const cascade = @import("../style/cascade.zig");
const layout = @import("../layout/layout.zig");

/// What focusability depends on beyond the DOM: whether elements are
/// rendered (have boxes) and visible.
pub const Rendering = struct {
    styles: *const cascade.Styles,
    layout: *const layout.LayoutResult,

    /// The element generates boxes, is visible and isn't inside a closed
    /// <details> or an inert subtree.
    pub fn rendered(r: Rendering, n: *Node) bool {
        const st = r.styles.get(n) orelse return false;
        if (st.visibility != .visible) return false;
        if (st.display == .contents) return true;
        const b = r.layout.boxes.get(n) orelse return false;
        var x: ?*const @import("../layout/box.zig").Box = b;
        while (x) |bx| : (x = bx.parent) if (bx.hidden_content) return false;
        return true;
    }
};

/// The tabindex attribute's value, when it is a valid integer.
fn tabindexAttr(e: *const dom.Element) ?i32 {
    const s = e.getAttribute("tabindex") orelse return null;
    return std.fmt.parseInt(i32, std.mem.trim(u8, s, " \t\n\r\x0C"), 10) catch null;
}

fn typeIs(e: *const dom.Element, t: []const u8) bool {
    const v = e.getAttribute("type") orelse return false;
    return std.ascii.eqlIgnoreCase(v, t);
}

/// Inside an element with the inert attribute, or outside the topmost
/// modal dialog.
fn inert(n: *Node) bool {
    var x: ?*Node = n;
    while (x) |p| : (x = p.parent) if (p.asElement()) |e| if (e.hasAttribute("inert")) return true;
    if (topModal(n.document)) |m| if (!m.isInclusiveAncestorOf(n)) return true;
    return false;
}

/// The topmost modal dialog (null: none).
fn topModal(doc: *dom.Document) ?*Node {
    var i = doc.top_layer.items.len;
    while (i > 0) {
        i -= 1;
        if (doc.top_layer.items[i].kind == .modal) return doc.top_layer.items[i].node;
    }
    return null;
}

/// The summary that toggles its parent <details> (its first <summary>
/// child).
pub fn isDetailsSummary(n: *Node) bool {
    if (!n.isHtml(.summary)) return false;
    const p = n.parent orelse return false;
    if (!p.isHtml(.details)) return false;
    var c = p.first_child;
    while (c) |x| : (c = x.next_sibling) if (x.isHtml(.summary)) return x == n;
    return false;
}

/// Focusable without a tabindex attribute.
fn focusableByDefault(n: *Node) bool {
    const e = n.asElement() orelse return false;
    if (e.namespace != .html) return false;
    // zlinter-disable-next-line require_exhaustive_enum_switch - every other HTML tag is focusable only through contenteditable
    return switch (e.tag) {
        .a, .area => e.hasAttribute("href"),
        .button, .select, .textarea => !selector.isDisabledFormControl(n),
        .input => !typeIs(e, "hidden") and !selector.isDisabledFormControl(n),
        .summary => isDetailsSummary(n),
        .iframe => true,
        .audio, .video => e.hasAttribute("controls"),
        else => e.hasAttribute("contenteditable") and !std.ascii.eqlIgnoreCase(e.getAttribute("contenteditable").?, "false"),
    };
}

/// Whether the element can be focused (by a click, a script or Tab).
pub fn isFocusable(n: *Node, r: Rendering) bool {
    const e = n.asElement() orelse return false;
    if (!focusableByDefault(n)) {
        // (A dialog takes the focus when clicked, but not with Tab.)
        if (tabindexAttr(e) == null and !n.isHtml(.dialog)) return false;
        // (Disabled controls stay unfocusable with a tabindex.)
        if (selector.isDisabledFormControl(n)) return false;
    }
    if (inert(n)) return false;
    return r.rendered(n);
}

/// The element's tab index: its tabindex attribute, else 0 for elements
/// focusable by default and -1 for others.
fn tabIndex(n: *Node) i32 {
    const e = n.asElement() orelse return -1;
    if (tabindexAttr(e)) |t| return t;
    return if (focusableByDefault(n)) 0 else -1;
}

/// The element a click on `n` focuses: the nearest inclusive ancestor that
/// is focusable (null: none, the focus goes to the document).
pub fn clickFocusTarget(n: *Node, r: Rendering) ?*Node {
    var x: ?*Node = n;
    while (x) |p| : (x = p.parent) {
        if (!p.isElement()) continue;
        if (isFocusable(p, r)) return p;
    }
    return null;
}

/// The element sequential navigation moves the focus to from `from` (the
/// focused element, or the starting point: where the user last clicked;
/// null: the start of the document), forward or backward. Wraps around.
pub fn next(doc: *dom.Document, r: Rendering, from: ?*Node, forward: bool) ?*Node {
    // The candidates in navigation order: positive tabindex (by value,
    // then document order), then tabindex 0 in document order.
    var order: std.ArrayList(Item) = .empty;
    defer order.deinit(std.heap.page_allocator);
    const root = doc.root();
    var it: ?*Node = root.first_child;
    var pos: u32 = 0;
    var from_pos: ?u32 = null;
    while (it) |n| : (it = n.nextInTree(root)) {
        pos += 1;
        if (from == n) from_pos = pos;
        if (!n.isElement()) continue;
        const ti = tabIndex(n);
        if (ti < 0 or !isFocusable(n, r)) continue;
        order.append(std.heap.page_allocator, .{ .node = n, .tab = ti, .pos = pos }) catch return null;
    }
    if (order.items.len == 0) return null;
    std.mem.sort(Item, order.items, {}, Item.lt);
    const items = order.items;
    // Where `from` is in the order (as a candidate, or as a starting point
    // that sorts like tabindex 0 at its place in the document).
    const fnode = from orelse return if (forward) items[0].node else items[items.len - 1].node;
    const key: Item = blk: {
        for (items) |c| if (c.node == fnode) break :blk c;
        break :blk .{ .node = fnode, .tab = if (fnode.isElement() and tabIndex(fnode) > 0) tabIndex(fnode) else 0, .pos = from_pos orelse 0 };
    };
    if (forward) {
        for (items) |c| if (Item.lt({}, key, c)) return c.node;
        return items[0].node;
    }
    var i = items.len;
    while (i > 0) {
        i -= 1;
        if (Item.lt({}, items[i], key)) return items[i].node;
    }
    return items[items.len - 1].node;
}

const Item = struct {
    node: *Node,
    tab: i32,
    pos: u32,

    fn rank(t: i32) u64 {
        // Positive tabindex values first (ascending), then 0.
        return if (t > 0) @intCast(t) else std.math.maxInt(u32);
    }

    fn lt(_: void, a: Item, b: Item) bool {
        const ra = rank(a.tab);
        const rb = rank(b.tab);
        if (ra != rb) return ra < rb;
        return a.pos < b.pos;
    }
};

/// Whether the element is a text-entry control (where the focus always
/// shows, and typing edits).
pub fn isTextEntry(n: *Node) bool {
    const e = n.asElement() orelse return false;
    if (n.isHtml(.textarea)) return true;
    if (!n.isHtml(.input)) {
        if (e.getAttribute("contenteditable")) |ce| return !std.ascii.eqlIgnoreCase(ce, "false");
        return false;
    }
    const t = e.getAttribute("type") orelse return true;
    const text_types = [_][]const u8{ "", "text", "search", "url", "tel", "email", "password", "number", "date", "time", "datetime-local", "month", "week" };
    for (text_types) |tt| if (std.ascii.eqlIgnoreCase(t, tt)) return true;
    // Unknown types are text fields.
    const known = [_][]const u8{ "hidden", "checkbox", "radio", "file", "submit", "image", "reset", "button", "range", "color" };
    for (known) |k| if (std.ascii.eqlIgnoreCase(t, k)) return false;
    return true;
}
