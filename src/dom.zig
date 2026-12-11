//! A minimal DOM: the node tree produced by the HTML parser.
//!
//! All nodes and strings of a document live in the document's arena and are
//! freed together with it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const utf8 = @import("utf8.zig");
const ChunkArena = @import("chunk_arena.zig").ChunkArena;
pub const Tag = @import("html/tag.zig").Tag;

pub const Namespace = enum {
    html,
    svg,
    mathml,

    pub fn uri(ns: Namespace) []const u8 {
        return switch (ns) {
            .html => "http://www.w3.org/1999/xhtml",
            .svg => "http://www.w3.org/2000/svg",
            .mathml => "http://www.w3.org/1998/Math/MathML",
        };
    }
};

pub const AttributeNamespace = enum { none, xlink, xml, xmlns };

pub const Attribute = struct {
    /// Local name (for namespaced attributes, without the prefix).
    name: []const u8,
    value: []const u8,
    namespace: AttributeNamespace = .none,
};

pub const QuirksMode = enum { no_quirks, limited_quirks, quirks };

pub const Element = struct {
    tag: Tag,
    namespace: Namespace,
    local_name: []const u8,
    attributes: std.ArrayList(Attribute) = .empty,
    /// The contents of a `<template>` element (a document fragment).
    template_contents: ?*Node = null,

    // Form control state.
    /// option: selectedness.
    selected: bool = false,
    /// option: cached nearest ancestor select element.
    cached_select: ?*Node = null,
    /// selectedcontent: whether it is disabled from mirroring the selected option.
    selectedcontent_disabled: bool = false,
    /// annotation-xml: whether the start tag had an HTML encoding (HTML integration point).
    html_integration_point: bool = false,
    /// Form control state changed since the element was made (by the user
    /// or the application): null while everything comes from the
    /// attributes (Document.formState() makes it).
    form: ?*FormState = null,
    /// How far the element's content is scrolled (px; scroll containers).
    /// The root element's are the viewport's.
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,

    /// A checkbox's or radio button's checkedness: the `checked` attribute
    /// until it is changed (FormState.checked).
    pub fn isChecked(e: *const Element) bool {
        if (e.form) |f| if (f.checked) |c| return c;
        return e.hasAttribute("checked");
    }

    /// An <input>'s value: the `value` attribute until it is edited
    /// (FormState.value; null: no value attribute either).
    pub fn currentValue(e: *const Element) ?[]const u8 {
        if (e.form) |f| if (f.value) |val| return val.items;
        return e.getAttribute("value");
    }

    pub fn getAttribute(e: *const Element, name: []const u8) ?[]const u8 {
        for (e.attributes.items) |a| {
            if (a.namespace == .none and std.mem.eql(u8, a.name, name)) return a.value;
        }
        return null;
    }

    /// Sets (or adds) an attribute without namespace; the value is copied
    /// into the document (as valid UTF-8).
    pub fn setAttribute(e: *Element, doc: *Document, name: []const u8, value: []const u8) !void {
        const checked = try utf8.valid(doc.allocator(), value);
        const v = if (checked.ptr == value.ptr) try doc.allocator().dupe(u8, value) else checked;
        for (e.attributes.items) |*at| {
            if (at.namespace == .none and std.mem.eql(u8, at.name, name)) {
                at.value = v;
                return;
            }
        }
        try e.attributes.append(doc.allocator(), .{ .name = try doc.allocator().dupe(u8, name), .value = v, .namespace = .none });
    }

    /// Removes an attribute without namespace (false if it wasn't set).
    pub fn removeAttribute(e: *Element, name: []const u8) bool {
        for (e.attributes.items, 0..) |at, k| {
            if (at.namespace == .none and std.mem.eql(u8, at.name, name)) {
                _ = e.attributes.orderedRemove(k);
                return true;
            }
        }
        return false;
    }

    pub fn hasAttribute(e: *const Element, name: []const u8) bool {
        return e.getAttribute(name) != null;
    }

    pub fn is(e: *const Element, tag: Tag) bool {
        return e.namespace == .html and e.tag == tag;
    }
};

/// The state of a form control that the user (or the application)
/// changed: its checkedness or value, and its text selection.
pub const FormState = struct {
    /// Checkboxes and radio buttons (null: the `checked` attribute).
    checked: ?bool = null,
    /// Text fields (null: the `value` attribute, or a <textarea>'s text).
    value: ?std.ArrayListUnmanaged(u8) = null,
    /// The text selection (byte offsets into the value; equal: a caret)
    /// and which end moves.
    selection_start: u32 = 0,
    selection_end: u32 = 0,
    selection_backward: bool = false,
    /// The value when the control was last focused (a change event fires
    /// when it differs at blur).
    value_at_focus: ?[]u8 = null,
    /// Text fields: focused (the selection and the caret are shown), the
    /// caret's blink phase, and how far the text is scrolled (px).
    focused: bool = false,
    caret_on: bool = true,
    /// The touch caret handle shows under the caret (fieldtext.handleAt).
    handle: bool = false,
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
    /// The x a caret moving up and down keeps (px; null: where it is).
    goal_x: ?f32 = null,
};

/// Why an element is in the top layer (rendered above everything, in the
/// order they entered it).
pub const TopLayerKind = enum {
    /// A dialog opened with showModal() (:modal; the rest is inert).
    modal,
    /// A popover showing (:popover-open).
    popover,
};

pub const TopLayerEntry = struct {
    node: *Node,
    kind: TopLayerKind,
    /// Where the focus goes back to when it leaves (if the focus is in it).
    return_focus: ?*Node = null,
};

pub const Doctype = struct {
    name: []const u8,
    public_id: []const u8,
    system_id: []const u8,
};

pub const ProcessingInstruction = struct {
    target: []const u8,
    data: []const u8,
};

pub const NodeType = enum {
    document,
    document_fragment,
    doctype,
    element,
    text,
    comment,
    processing_instruction,
};

pub const Node = struct {
    document: *Document,
    /// A number unique in the document, from 1 in creation order (indexes
    /// per-node tables such as computed styles); 0 for the document.
    id: u32 = 0,
    parent: ?*Node = null,
    first_child: ?*Node = null,
    last_child: ?*Node = null,
    prev_sibling: ?*Node = null,
    next_sibling: ?*Node = null,
    data: Data,

    pub const Data = union(NodeType) {
        document: void,
        document_fragment: void,
        doctype: Doctype,
        element: Element,
        text: std.ArrayList(u8),
        comment: []const u8,
        processing_instruction: ProcessingInstruction,
    };

    pub fn nodeType(n: *const Node) NodeType {
        return n.data;
    }

    pub fn asElement(n: *Node) ?*Element {
        return switch (n.data) {
            .element => |*e| e,
            else => null,
        };
    }

    pub fn asElementConst(n: *const Node) ?*const Element {
        return switch (n.data) {
            .element => |*e| e,
            else => null,
        };
    }

    /// True if this is an HTML-namespace element with the given tag.
    pub fn isHtml(n: *const Node, tag: Tag) bool {
        return switch (n.data) {
            .element => |e| e.namespace == .html and e.tag == tag,
            else => false,
        };
    }

    pub fn isElement(n: *const Node) bool {
        return n.data == .element;
    }

    pub fn textData(n: *const Node) []const u8 {
        return switch (n.data) {
            .text => |t| t.items,
            .comment => |c| c,
            else => "",
        };
    }

    /// Inserts `child` into `parent` before `ref` (or at the end if `ref` is null).
    /// `child` must not currently have a parent.
    pub fn insertBefore(parent: *Node, child: *Node, ref: ?*Node) void {
        std.debug.assert(child.parent == null);
        child.parent = parent;
        if (ref) |r| {
            std.debug.assert(r.parent == parent);
            child.next_sibling = r;
            child.prev_sibling = r.prev_sibling;
            if (r.prev_sibling) |p| p.next_sibling = child else parent.first_child = child;
            r.prev_sibling = child;
        } else {
            child.prev_sibling = parent.last_child;
            child.next_sibling = null;
            if (parent.last_child) |l| l.next_sibling = child else parent.first_child = child;
            parent.last_child = child;
        }
    }

    pub fn appendChild(parent: *Node, child: *Node) void {
        parent.insertBefore(child, null);
    }

    /// Detaches the node from its parent (no-op if it has none).
    pub fn remove(n: *Node) void {
        const parent = n.parent orelse return;
        if (n.prev_sibling) |p| p.next_sibling = n.next_sibling else parent.first_child = n.next_sibling;
        if (n.next_sibling) |nx| nx.prev_sibling = n.prev_sibling else parent.last_child = n.prev_sibling;
        n.parent = null;
        n.prev_sibling = null;
        n.next_sibling = null;
    }

    /// Next node in tree order (pre-order), staying within `root`'s subtree.
    pub fn nextInTree(n: *Node, root: *Node) ?*Node {
        if (n.first_child) |c| return c;
        var cur = n;
        while (cur != root) {
            if (cur.next_sibling) |s| return s;
            cur = cur.parent orelse return null;
        }
        return null;
    }

    /// Next node in tree order that skips this node's children.
    pub fn nextSkippingChildren(n: *Node, root: *Node) ?*Node {
        var cur = n;
        while (cur != root) {
            if (cur.next_sibling) |s| return s;
            cur = cur.parent orelse return null;
        }
        return null;
    }

    pub fn isInclusiveAncestorOf(n: *const Node, other: *const Node) bool {
        var cur: ?*const Node = other;
        while (cur) |c| : (cur = c.parent) {
            if (c == n) return true;
        }
        return false;
    }

    /// Concatenated text of all descendant text nodes.
    pub fn textContent(n: *Node, gpa: Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var cur: ?*Node = n.first_child;
        while (cur) |c| : (cur = c.nextInTree(n)) {
            if (c.data == .text) try out.appendSlice(gpa, c.data.text.items);
        }
        return out.toOwnedSlice(gpa);
    }
};

pub const Document = struct {
    arena: ChunkArena,
    node: Node,
    mode: QuirksMode = .no_quirks,
    /// The id of the next node created (Node.id).
    next_id: u32 = 1,
    /// The form states made (their values are heap memory).
    forms: std.ArrayListUnmanaged(*FormState) = .empty,
    /// The top layer, bottom first.
    top_layer: std.ArrayListUnmanaged(TopLayerEntry) = .empty,
    /// The HTML <style> and <link> elements made in the document (in the
    /// tree or not): style sheets are looked for in the tree only when
    /// there is more than one (style.documentStylesheets).
    sheet_elements: std.ArrayListUnmanaged(*Node) = .empty,

    /// Why an element is in the top layer (null: it isn't).
    pub fn topLayerKind(doc: *const Document, n: *const Node) ?TopLayerKind {
        for (doc.top_layer.items) |e| if (e.node == n) return e.kind;
        return null;
    }

    pub fn create(gpa: Allocator) !*Document {
        const doc = try gpa.create(Document);
        doc.* = .{
            .arena = .init(gpa),
            .node = .{ .document = undefined, .data = .document },
        };
        doc.node.document = doc;
        return doc;
    }

    pub fn destroy(doc: *Document) void {
        const gpa = doc.arena.child;
        for (doc.forms.items) |f| {
            if (f.value) |*val| val.deinit(gpa);
            if (f.value_at_focus) |vf| gpa.free(vf);
        }
        doc.forms.deinit(gpa);
        doc.top_layer.deinit(gpa);
        doc.sheet_elements.deinit(gpa);
        doc.arena.deinit();
        gpa.destroy(doc);
    }

    pub fn allocator(doc: *Document) Allocator {
        return doc.arena.allocator();
    }

    /// The heap allocator behind the document (for memory that is freed
    /// before the document is: form values).
    pub fn heap(doc: *Document) Allocator {
        return doc.arena.child;
    }

    /// The form state of an element (made on first use).
    pub fn formState(doc: *Document, el: *Node) !*FormState {
        const e = el.asElement() orelse return error.NotAnElement;
        if (e.form) |f| return f;
        const f = try doc.allocator().create(FormState);
        f.* = .{};
        try doc.forms.append(doc.heap(), f);
        e.form = f;
        return f;
    }

    pub fn root(doc: *Document) *Node {
        return &doc.node;
    }

    /// The `<html>` element, if any.
    pub fn documentElement(doc: *Document) ?*Node {
        var c = doc.node.first_child;
        while (c) |n| : (c = n.next_sibling) {
            if (n.isElement()) return n;
        }
        return null;
    }

    /// The `<body>` element, if any.
    pub fn body(doc: *Document) ?*Node {
        const html = doc.documentElement() orelse return null;
        var c = html.first_child;
        while (c) |n| : (c = n.next_sibling) {
            if (n.isHtml(.body)) return n;
        }
        return null;
    }

    fn newNode(doc: *Document, data: Node.Data) !*Node {
        const n = try doc.allocator().create(Node);
        n.* = .{ .document = doc, .data = data, .id = doc.next_id };
        doc.next_id += 1;
        return n;
    }

    pub fn createElement(doc: *Document, tag: Tag, ns: Namespace, local_name: []const u8) !*Node {
        // (A known tag's name is the static one, not a copy.)
        const known = tag != .unknown and std.mem.eql(u8, @tagName(tag), local_name);
        const n = try doc.newNode(.{ .element = .{
            .tag = tag,
            .namespace = ns,
            .local_name = if (known) @tagName(tag) else try doc.allocator().dupe(u8, local_name),
        } });
        if (ns == .html and (tag == .style or tag == .link)) try doc.sheet_elements.append(doc.heap(), n);
        return n;
    }

    /// (Text set from outside the parser is made valid UTF-8, as the parser
    /// makes its input.)
    pub fn createText(doc: *Document, text: []const u8) !*Node {
        var list: std.ArrayList(u8) = .empty;
        try utf8.appendValid(&list, doc.allocator(), text);
        return doc.newNode(.{ .text = list });
    }

    /// createText for `text` known to be valid UTF-8 (the parser's).
    pub fn createValidText(doc: *Document, text: []const u8) !*Node {
        if (std.debug.runtime_safety) std.debug.assert(utf8.isValid(text));
        var list: std.ArrayList(u8) = .empty;
        try list.appendSlice(doc.allocator(), text);
        return doc.newNode(.{ .text = list });
    }

    pub fn createComment(doc: *Document, text: []const u8) !*Node {
        return doc.newNode(.{ .comment = try doc.allocator().dupe(u8, text) });
    }

    pub fn createProcessingInstruction(doc: *Document, target: []const u8, data: []const u8) !*Node {
        return doc.newNode(.{ .processing_instruction = .{
            .target = try doc.allocator().dupe(u8, target),
            .data = try doc.allocator().dupe(u8, data),
        } });
    }

    pub fn createDoctype(doc: *Document, name: []const u8, public_id: []const u8, system_id: []const u8) !*Node {
        const a = doc.allocator();
        return doc.newNode(.{ .doctype = .{
            .name = try a.dupe(u8, name),
            .public_id = try a.dupe(u8, public_id),
            .system_id = try a.dupe(u8, system_id),
        } });
    }

    pub fn createFragment(doc: *Document) !*Node {
        return doc.newNode(.document_fragment);
    }

    pub fn appendText(doc: *Document, text_node: *Node, text: []const u8) !void {
        try utf8.appendValid(&text_node.data.text, doc.allocator(), text);
    }

    /// appendText for `text` known to be valid UTF-8 (the parser's).
    pub fn appendValidText(doc: *Document, text_node: *Node, text: []const u8) !void {
        if (std.debug.runtime_safety) std.debug.assert(utf8.isValid(text));
        try text_node.data.text.appendSlice(doc.allocator(), text);
    }

    /// Replaces a text node's data.
    pub fn setText(doc: *Document, text_node: *Node, text: []const u8) !void {
        text_node.data.text.clearRetainingCapacity();
        try utf8.appendValid(&text_node.data.text, doc.allocator(), text);
    }

    /// Deep-clones a node (and its subtree) within this document.
    pub fn cloneNode(doc: *Document, n: *Node, deep: bool) Allocator.Error!*Node {
        const copy: *Node = switch (n.data) {
            .element => |e| blk: {
                const c = try doc.createElement(e.tag, e.namespace, e.local_name);
                const ce = &c.data.element;
                try ce.attributes.appendSlice(doc.allocator(), e.attributes.items);
                ce.selected = e.selected;
                ce.html_integration_point = e.html_integration_point;
                if (e.template_contents) |tc| {
                    ce.template_contents = try doc.createFragment();
                    if (deep) {
                        var child = tc.first_child;
                        while (child) |ch| : (child = ch.next_sibling) {
                            ce.template_contents.?.appendChild(try doc.cloneNode(ch, true));
                        }
                    }
                }
                break :blk c;
            },
            .text => |t| try doc.createText(t.items),
            .comment => |t| try doc.createComment(t),
            .processing_instruction => |pi| try doc.createProcessingInstruction(pi.target, pi.data),
            .doctype => |d| try doc.createDoctype(d.name, d.public_id, d.system_id),
            .document_fragment => try doc.createFragment(),
            .document => unreachable, // documents are never cloned
        };
        if (deep) {
            var child = n.first_child;
            while (child) |ch| : (child = ch.next_sibling) {
                copy.appendChild(try doc.cloneNode(ch, true));
            }
        }
        return copy;
    }
};

test "insert and remove" {
    const doc = try Document.create(std.testing.allocator);
    defer doc.destroy();
    const a = try doc.createElement(.div, .html, "div");
    const b = try doc.createText("hi");
    const c = try doc.createElement(.span, .html, "span");
    a.appendChild(b);
    a.insertBefore(c, b);
    try std.testing.expect(a.first_child == c);
    try std.testing.expect(a.last_child == b);
    c.remove();
    try std.testing.expect(a.first_child == b);
    try std.testing.expect(b.prev_sibling == null);
}
