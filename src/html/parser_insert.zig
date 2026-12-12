//! HTML tree construction: creating and inserting nodes (13.2.6.1), and keeping
//! select elements' selectedcontent up to date.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const Namespace = dom.Namespace;
const utf8 = @import("../utf8.zig");
const parser = @import("parser.zig");
const Parser = parser.Parser;
const TagToken = parser.TagToken;
const Location = parser.Location;
const max_tree_depth = parser.max_tree_depth;
const svgTagName = @import("parser_foreign.zig").svgTagName;
const svgAttributeName = @import("parser_foreign.zig").svgAttributeName;
const foreignAttribute = @import("parser_foreign.zig").foreignAttribute;

// ------------------------------------------------------------------
// Creating and inserting nodes

pub fn appropriatePlace(p: *Parser, override_target: ?*Node) Location {
    var target = override_target orelse p.currentNode();
    var loc: Location = .{ .parent = target };
    if (p.foster_parenting and target.data == .element and target.data.element.namespace == .html) {
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        switch (target.data.element.tag) {
            .table, .tbody, .tfoot, .thead, .tr => {
                var last_template: ?usize = null;
                var last_table: ?usize = null;
                for (p.open.items, 0..) |n, i| {
                    if (n.isHtml(.template)) last_template = i;
                    if (n.isHtml(.table)) last_table = i;
                }
                if (last_template != null and (last_table == null or last_template.? > last_table.?)) {
                    target = p.open.items[last_template.?];
                    loc = .{ .parent = target };
                } else if (last_table == null) {
                    target = p.open.items[0];
                    loc = .{ .parent = target };
                } else {
                    const table = p.open.items[last_table.?];
                    if (table.parent) |tp| {
                        loc = .{ .parent = tp, .before = table };
                        target = tp;
                    } else {
                        target = p.open.items[last_table.? - 1];
                        loc = .{ .parent = target };
                    }
                }
            },
            else => {},
        }
    }
    if (target.isHtml(.template)) {
        if (target.data.element.template_contents) |tc| return .{ .parent = tc };
    }
    return loc;
}

pub fn adjusted(p: *Parser, loc: Location) Location {
    if (p.fragment_root) |root| {
        if (loc.parent == root) return .{ .parent = p.fragment.?, .before = loc.before };
    }
    return loc;
}

pub fn createElementForToken(p: *Parser, t: TagToken, ns: Namespace) Allocator.Error!*Node {
    const local_name = if (ns == .svg) svgTagName(t.name) else t.name;
    const el = try p.doc.createElement(t.tag, ns, local_name);
    const e = &el.data.element;
    const a = p.doc.allocator();
    try e.attributes.ensureTotalCapacityPrecise(a, t.attributes.len);
    for (t.attributes) |attr| {
        var out: dom.Attribute = .{ .name = attr.name, .value = attr.value };
        if (ns == .svg) out.name = svgAttributeName(attr.name);
        if (ns == .mathml and std.mem.eql(u8, attr.name, "definitionurl")) out.name = "definitionURL";
        if (ns != .html) {
            if (foreignAttribute(attr.name)) |fa| {
                out.name = fa.local;
                out.namespace = fa.ns;
            }
        }
        out.name = try a.dupe(u8, out.name);
        out.value = try a.dupe(u8, out.value);
        try e.attributes.append(a, out);
    }
    if (ns == .html) {
        if (t.tag == .template) e.template_contents = try p.doc.createFragment();
        if (t.tag == .option) e.selected = t.getAttribute("selected") != null;
    }
    if (ns == .mathml and t.tag == .annotation_xml) {
        if (t.getAttribute("encoding")) |enc| {
            e.html_integration_point = std.ascii.eqlIgnoreCase(enc, "text/html") or
                std.ascii.eqlIgnoreCase(enc, "application/xhtml+xml");
        }
    }
    return el;
}

pub fn insertElementAt(p: *Parser, el: *Node, override_loc: ?Location) Allocator.Error!void {
    const loc = p.adjusted(override_loc orelse p.appropriatePlace(null));
    if (el.parent != null) return;
    if (el.isInclusiveAncestorOf(loc.parent)) return;
    if (loc.parent.data == .document) {
        if (p.doc.documentElement() != null) return;
    }
    try p.insertNode(loc.parent, el, loc.before);
}

pub fn insertForeignElement(p: *Parser, t: TagToken, ns: Namespace) Allocator.Error!*Node {
    const el = try p.createElementForToken(t, ns);
    try p.insertElementAt(el, null);
    try p.open.append(p.gpa, el);
    return el;
}

pub fn insertHtmlElement(p: *Parser, t: TagToken) Allocator.Error!*Node {
    return p.insertForeignElement(t, .html);
}

/// In body: what character tokens of `text` (UTF-8, no U+0000) would do.
pub fn insertBodyText(p: *Parser, text: []const u8) Allocator.Error!void {
    try p.reconstructActive();
    if (p.frameset_ok) {
        for (text) |c| switch (c) {
            '\t', '\n', 0x0C, '\r', ' ' => {},
            else => {
                p.frameset_ok = false;
                break;
            },
        };
    }
    try p.insertText(text);
}

/// In the text mode: what character tokens of `text` (UTF-8, no U+0000)
/// would do.
pub fn insertRawText(p: *Parser, text: []const u8) Allocator.Error!void {
    try p.insertText(text);
}

/// In table text: collects the characters of `text` (UTF-8, no U+0000).
pub fn appendTableText(p: *Parser, text: []const u8) Allocator.Error!void {
    try p.pending_table_chars.ensureUnusedCapacity(p.gpa, text.len);
    var i: usize = 0;
    while (i < text.len) p.pending_table_chars.appendAssumeCapacity(utf8.decodeValid(text, &i));
}

pub fn insertCharacter(p: *Parser, c: u21) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    const n = utf8.encode(c, &buf);
    try p.insertText(buf[0..n]);
}

/// Inserts `bytes`, valid UTF-8 (the tokenizer's input is).
pub fn insertText(p: *Parser, bytes: []const u8) Allocator.Error!void {
    const loc = p.adjusted(p.appropriatePlace(null));
    if (loc.parent.data == .document) return;
    const prev = if (loc.before) |b| b.prev_sibling else loc.parent.last_child;
    if (prev) |pv| {
        if (pv.data == .text) {
            try p.doc.appendValidText(pv, bytes);
            return;
        }
    }
    const text = try p.doc.createValidText(bytes);
    try p.insertNode(loc.parent, text, loc.before);
}

pub fn insertComment(p: *Parser, data: []const u8, override_loc: ?Location) Allocator.Error!void {
    const loc = p.adjusted(override_loc orelse p.appropriatePlace(null));
    const c = try p.doc.createComment(data);
    try p.insertNode(loc.parent, c, loc.before);
}

pub fn insertProcessingInstruction(p: *Parser, target: []const u8, data: []const u8, override_loc: ?Location) Allocator.Error!void {
    const loc = p.adjusted(override_loc orelse p.appropriatePlace(null));
    const n = try p.doc.createProcessingInstruction(target, data);
    try p.insertNode(loc.parent, n, loc.before);
}

// ------------------------------------------------------------------
// DOM insertion with the option / selectedcontent hooks

pub fn isConnected(p: *Parser, n: *Node) bool {
    var cur = n;
    while (cur.parent) |par| cur = par;
    return cur == p.doc.root();
}

pub fn insertNode(p: *Parser, parent_in: *Node, node: *Node, before_in: ?*Node) Allocator.Error!void {
    if (node.parent != null) try p.removeNode(node);
    // Past a depth, nodes go in next to their parent, as Blink's parser
    // does: styling and layout recurse a level per level, and a page
    // mustn't overflow the stack. (The open elements stay as they are.)
    var parent = parent_in;
    var before = before_in;
    if (p.open.items.len > max_tree_depth) if (parent.parent) |gp| {
        parent = gp;
        before = null;
    };
    parent.insertBefore(node, before);
    // (What follows is for <option> and <selectedcontent> elements in
    // what was inserted: nothing to do for a node without children,
    // as the parser's mostly are.)
    if (node.first_child == null and !node.isHtml(.option) and !node.isHtml(.selectedcontent)) return;
    // Insertion steps.
    var it: ?*Node = node;
    while (it) |n| : (it = n.nextInTree(node)) {
        if (n.isHtml(.option)) {
            _ = try p.updateOptionNearestSelect(n);
        } else if (n.isHtml(.selectedcontent)) {
            _ = recalculateSelectedContentDisabled(n);
        }
    }
    // Post-connection steps.
    if (!p.isConnected(node)) return;
    it = node;
    while (it) |n| : (it = n.nextInTree(node)) {
        if (n.isHtml(.option)) {
            try p.updateSelectedContentsForOption(n);
        } else if (n.isHtml(.selectedcontent)) {
            const select = recalculateSelectedContentDisabled(n) orelse continue;
            if (n.data.element.selectedcontent_disabled or select.data.element.hasAttribute("multiple")) continue;
            try p.updateSelectedContent(select, n);
        }
    }
}

pub fn removeNode(p: *Parser, node: *Node) Allocator.Error!void {
    node.remove();
    // Removing steps for options.
    var it: ?*Node = node;
    while (it) |n| : (it = n.nextInTree(node)) {
        if (n.isHtml(.option)) {
            const selects = try p.updateOptionNearestSelect(n);
            for (selects) |s| if (s) |select| try p.pending_select_updates.append(p.gpa, select);
        }
    }
}

pub fn appendChildMoving(p: *Parser, parent: *Node, child: *Node) Allocator.Error!void {
    try p.insertNode(parent, child, null);
}

// ------------------------------------------------------------------
// select / option / selectedcontent

fn nearestAncestorSelect(el: *Node) ?*Node {
    var ancestor_optgroup = false;
    var cur = el.parent;
    while (cur) |a| : (cur = a.parent) {
        if (a.data != .element) continue;
        const e = &a.data.element;
        if (e.namespace != .html) continue;
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        switch (e.tag) {
            .datalist, .hr, .option => return null,
            .optgroup => {
                if (ancestor_optgroup) return null;
                ancestor_optgroup = true;
            },
            .select => return a,
            else => {},
        }
    }
    return null;
}

/// Updates the option's nearest ancestor select. Returns the selects
/// (before and after; null: none) whose selectedness setting it changed.
pub fn updateOptionNearestSelect(_: *Parser, option: *Node) Allocator.Error![2]?*Node {
    const e = &option.data.element;
    const old = e.cached_select;
    const new = nearestAncestorSelect(option);
    e.cached_select = new;
    var result: [2]?*Node = .{ null, null };
    if (old == new) return result;
    for ([_]?*Node{ old, new }, &result) |s, *r| {
        const select = s orelse continue;
        const changed = selectednessSetting(select);
        if (e.selected or changed) r.* = select;
    }
    return result;
}

pub fn updateSelectedContentsForOption(p: *Parser, option: *Node) Allocator.Error!void {
    const e = &option.data.element;
    const select = e.cached_select orelse return;
    if (!e.selected) return;
    try p.updateSelectedContents(select);
}

pub fn updateSelectedContents(p: *Parser, select: *Node) Allocator.Error!void {
    if (select.data.element.hasAttribute("multiple")) return;
    var it: ?*Node = select.first_child;
    while (it) |n| : (it = n.nextInTree(select)) {
        if (n.isHtml(.selectedcontent) and !n.data.element.selectedcontent_disabled) {
            try p.updateSelectedContent(select, n);
        }
    }
}

pub fn updateSelectedContent(p: *Parser, select: *Node, sc: *Node) Allocator.Error!void {
    if (sc.data.element.selectedcontent_disabled) return;
    const option = firstSelectedOption(select);
    // Replace all children of sc.
    while (sc.first_child) |c| try p.removeNode(c);
    const opt = option orelse return;
    var child = opt.first_child;
    while (child) |c| : (child = c.next_sibling) {
        const clone = try p.doc.cloneNode(c, true);
        try p.insertNode(sc, clone, null);
    }
}

fn recalculateSelectedContentDisabled(sc: *Node) ?*Node {
    const e = &sc.data.element;
    e.selectedcontent_disabled = false;
    var nearest: ?*Node = null;
    var cur = sc.parent;
    while (cur) |a| : (cur = a.parent) {
        if (a.data != .element) continue;
        if (a.isHtml(.select)) {
            if (nearest == null) {
                nearest = a;
                continue;
            }
            e.selectedcontent_disabled = true;
            break;
        }
        if (a.isHtml(.option) or a.isHtml(.selectedcontent)) {
            e.selectedcontent_disabled = true;
            break;
        }
    }
    return nearest;
}

fn firstSelectedOption(select: *Node) ?*Node {
    var it: ?*Node = select.first_child;
    while (it) |n| : (it = n.nextInTree(select)) {
        if (n.isHtml(.option) and n.data.element.cached_select == select and n.data.element.selected) return n;
    }
    return null;
}

fn optionDisabled(option: *Node) bool {
    if (option.data.element.hasAttribute("disabled")) return true;
    if (option.parent) |par| {
        if (par.isHtml(.optgroup) and par.data.element.hasAttribute("disabled")) return true;
    }
    return false;
}

/// The selectedness setting algorithm. Returns whether anything changed.
fn selectednessSetting(select: *Node) bool {
    const se = &select.data.element;
    if (se.hasAttribute("multiple")) return false;
    var changed = false;
    var first_enabled: ?*Node = null;
    var last_selected: ?*Node = null;
    var it: ?*Node = select.first_child;
    while (it) |n| : (it = n.nextInTree(select)) {
        if (!n.isHtml(.option) or n.data.element.cached_select != select) continue;
        if (n.data.element.selected) {
            if (last_selected) |ls| {
                ls.data.element.selected = false;
                changed = true;
            }
            last_selected = n;
        }
        if (first_enabled == null and !optionDisabled(n)) first_enabled = n;
    }
    if (last_selected == null and first_enabled != null and selectDisplaySize(select) == 1) {
        first_enabled.?.data.element.selected = true;
        changed = true;
    }
    return changed;
}

fn selectDisplaySize(select: *Node) u32 {
    const e = &select.data.element;
    if (e.getAttribute("size")) |s| {
        if (parseNonNegativeInteger(s)) |v| return v;
    }
    return if (e.hasAttribute("multiple")) 4 else 1;
}

fn parseNonNegativeInteger(s: []const u8) ?u32 {
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n' or s[i] == 0x0C or s[i] == '\r')) i += 1;
    if (i < s.len and s[i] == '+') i += 1;
    if (i >= s.len or !std.ascii.isDigit(s[i])) return null;
    var v: u64 = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
        v = @min(v * 10 + (s[i] - '0'), std.math.maxInt(u32));
    }
    return @intCast(v);
}
