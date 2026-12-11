//! HTML tree construction, following the WHATWG HTML standard (13.2.6).
//!
//! Scripting is always disabled (this library never runs JavaScript), so
//! `<noscript>` is parsed as normal markup. Declarative shadow roots and
//! template content patching are not supported; such templates are parsed as
//! plain `<template>` elements.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const Document = dom.Document;
const Namespace = dom.Namespace;
const Tag = dom.Tag;
const tokenizer = @import("tokenizer.zig");
const Tokenizer = tokenizer.Tokenizer;
const RawToken = tokenizer.Token;

pub const Options = struct {
    /// Treat `<?target data?>` as processing instructions (current spec).
    /// When false, they become bogus comments (pre-2026 behavior).
    processing_instructions: bool = true,
    /// Whether scripting is enabled for the purposes of parsing `<noscript>`.
    scripting: bool = false,
};

pub const FragmentContext = struct {
    tag_name: []const u8,
    namespace: Namespace = .html,
};

/// Parses a complete HTML document.
pub fn parse(gpa: Allocator, html: []const u8, options: Options) !*Document {
    const doc = try Document.create(gpa);
    errdefer doc.destroy();
    const input = try tokenizer.preprocess(gpa, html);
    defer gpa.free(input);
    var p = Parser.init(gpa, doc, input, options);
    defer p.deinit();
    try p.run();
    return doc;
}

/// Parses an HTML fragment as if it were the contents of an element named by
/// `context`. The resulting nodes are the children of the returned fragment node,
/// which is owned by the returned document.
pub fn parseFragment(gpa: Allocator, html: []const u8, context: FragmentContext, options: Options) !struct { document: *Document, fragment: *Node } {
    const doc = try Document.create(gpa);
    errdefer doc.destroy();
    const input = try tokenizer.preprocess(gpa, html);
    defer gpa.free(input);
    var p = Parser.init(gpa, doc, input, options);
    defer p.deinit();

    var lower_buf: [64]u8 = undefined;
    const ctx_tag = Tag.fromName(std.ascii.lowerString(lower_buf[0..@min(context.tag_name.len, lower_buf.len)], context.tag_name[0..@min(context.tag_name.len, lower_buf.len)]));
    const ctx = try doc.createElement(ctx_tag, context.namespace, context.tag_name);
    if (ctx_tag == .template and context.namespace == .html) ctx.data.element.template_contents = try doc.createFragment();
    p.context = ctx;

    if (context.namespace == .html) {
        p.tok.state = switch (ctx_tag) {
            .title, .textarea => .rcdata,
            .style, .xmp, .iframe, .noembed, .noframes => .rawtext,
            .script => .script_data,
            .noscript => if (options.scripting) .rawtext else .data,
            .plaintext => .plaintext,
            else => .data,
        };
    }
    const root = try doc.createElement(.html, .html, "html");
    doc.root().appendChild(root);
    try p.open.append(gpa, root);
    const fragment = try doc.createFragment();
    p.fragment_root = root;
    p.fragment = fragment;
    if (ctx_tag == .template and context.namespace == .html) try p.template_modes.append(gpa, .in_template);
    p.resetInsertionMode();
    try p.run();
    return .{ .document = doc, .fragment = fragment };
}

const InsertionMode = enum {
    initial,
    before_html,
    before_head,
    in_head,
    in_head_noscript,
    after_head,
    in_body,
    text,
    in_table,
    in_table_text,
    in_caption,
    in_column_group,
    in_table_body,
    in_row,
    in_cell,
    in_template,
    after_body,
    in_frameset,
    after_frameset,
    after_after_body,
    after_after_frameset,
};

const Attribute = tokenizer.Attribute;

const TagToken = struct {
    tag: Tag,
    name: []const u8,
    attributes: []const Attribute = &.{},
    self_closing: bool = false,

    fn getAttribute(t: TagToken, name: []const u8) ?[]const u8 {
        for (t.attributes) |a| if (std.mem.eql(u8, a.name, name)) return a.value;
        return null;
    }

    fn synth(tag: Tag) TagToken {
        return .{ .tag = tag, .name = @tagName(tag) };
    }
};

const Token = union(enum) {
    doctype: RawToken.Doctype,
    start: TagToken,
    end: TagToken,
    comment: []const u8,
    pi: struct { target: []const u8, data: []const u8 },
    char: u21,
    eof,

    fn isWhitespaceChar(t: Token) bool {
        return switch (t) {
            .char => |c| c == '\t' or c == '\n' or c == 0x0C or c == '\r' or c == ' ',
            else => false,
        };
    }
};

const Location = struct {
    parent: *Node,
    before: ?*Node = null,
};

const Scope = enum { default, list_item, button, table };

/// The deepest a parsed tree gets (Blink's kMaximumHTMLParserDOMTreeDepth).
const max_tree_depth = 512;

const Parser = struct {
    gpa: Allocator,
    doc: *Document,
    tok: Tokenizer,
    options: Options,

    mode: InsertionMode = .initial,
    original_mode: InsertionMode = .initial,
    template_modes: std.ArrayList(InsertionMode) = .empty,
    open: std.ArrayList(*Node) = .empty,
    /// List of active formatting elements; null entries are markers.
    active: std.ArrayList(?*Node) = .empty,
    head: ?*Node = null,
    form: ?*Node = null,
    frameset_ok: bool = true,
    foster_parenting: bool = false,
    skip_next_lf: bool = false,
    pending_table_chars: std.ArrayList(u21) = .empty,
    /// A run of text being inserted, as UTF-8.
    text_buf: std.ArrayList(u8) = .empty,
    done: bool = false,

    // Fragment parsing.
    context: ?*Node = null,
    fragment_root: ?*Node = null,
    fragment: ?*Node = null,

    /// select elements whose selectedcontent elements need updating once
    /// parsing finishes (stands in for queued microtasks).
    pending_select_updates: std.ArrayList(*Node) = .empty,

    fn init(gpa: Allocator, doc: *Document, input: []const u21, options: Options) Parser {
        var t = Tokenizer.init(gpa, input);
        t.processing_instructions = options.processing_instructions;
        return .{ .gpa = gpa, .doc = doc, .tok = t, .options = options };
    }

    fn deinit(p: *Parser) void {
        p.tok.deinit();
        p.template_modes.deinit(p.gpa);
        p.open.deinit(p.gpa);
        p.active.deinit(p.gpa);
        p.pending_table_chars.deinit(p.gpa);
        p.text_buf.deinit(p.gpa);
        p.pending_select_updates.deinit(p.gpa);
    }

    fn run(p: *Parser) Allocator.Error!void {
        while (!p.done) {
            p.tok.allow_cdata = if (p.adjustedCurrentNode()) |n| n.data.element.namespace != .html else false;
            // Text in body: the characters a run of character tokens would
            // insert, at once.
            // (Cells and captions take characters as in body; table text
            // collects them.)
            const run_mode = switch (p.mode) {
                .in_body, .in_cell, .in_caption, .in_table_text => true,
                else => false,
            };
            if (run_mode and !p.tok.allow_cdata) {
                var text = p.tok.takeTextRun();
                if (p.skip_next_lf and text.len > 0) {
                    p.skip_next_lf = false;
                    if (text[0] == '\n') text = text[1..];
                }
                if (text.len > 0) {
                    if (p.mode == .in_table_text) try p.pending_table_chars.appendSlice(p.gpa, text) else try p.insertBodyText(text);
                    continue;
                }
            }
            // The contents of <style>, <script>, <title>, <textarea>, ...: the
            // characters a run of character tokens would insert, at once.
            // (Not past the depth where nodes go in next to their parent:
            // each character token then makes a text node of its own.)
            if (p.mode == .text and !p.tok.allow_cdata and p.open.items.len <= max_tree_depth) {
                var text = p.tok.takeRawRun();
                if (p.skip_next_lf and text.len > 0) {
                    p.skip_next_lf = false;
                    if (text[0] == '\n') text = text[1..];
                }
                if (text.len > 0) {
                    try p.insertRawText(text);
                    continue;
                }
            }
            const raw = try p.tok.next();
            const t: Token = switch (raw) {
                .doctype => |d| .{ .doctype = d },
                .start_tag => |s| .{ .start = .{ .tag = Tag.fromName(s.name), .name = s.name, .attributes = s.attributes, .self_closing = s.self_closing } },
                .end_tag => |s| .{ .end = .{ .tag = Tag.fromName(s.name), .name = s.name, .attributes = s.attributes, .self_closing = s.self_closing } },
                .comment => |c| .{ .comment = c },
                .processing_instruction => |pi| .{ .pi = .{ .target = pi.target, .data = pi.data } },
                .character => |c| .{ .char = c },
                .eof => .eof,
            };
            if (p.skip_next_lf) {
                p.skip_next_lf = false;
                if (t == .char and t.char == '\n') continue;
            }
            try p.dispatch(t);
            if (t == .eof) break;
        }
        // "Stop parsing": pop everything off the stack.
        while (p.open.items.len > 0) p.popNode();
        for (p.pending_select_updates.items) |select| try p.updateSelectedContents(select);
    }

    // ------------------------------------------------------------------
    // Stack helpers

    fn currentNode(p: *Parser) *Node {
        return p.open.items[p.open.items.len - 1];
    }

    fn adjustedCurrentNode(p: *Parser) ?*Node {
        if (p.open.items.len == 0) return null;
        if (p.context != null and p.open.items.len == 1) return p.context;
        return p.currentNode();
    }

    fn currentIs(p: *Parser, tag: Tag) bool {
        return p.open.items.len > 0 and p.currentNode().isHtml(tag);
    }

    fn popNode(p: *Parser) void {
        const n = p.open.pop().?;
        if (n.isHtml(.option)) p.updateSelectedContentsForOption(n) catch {};
    }

    fn popUntilTag(p: *Parser, tag: Tag) void {
        while (p.open.items.len > 0) {
            const n = p.currentNode();
            p.popNode();
            if (n.isHtml(tag)) return;
        }
    }

    fn popUntilHeading(p: *Parser) void {
        while (p.open.items.len > 0) {
            const n = p.currentNode();
            p.popNode();
            if (n.data == .element and n.data.element.namespace == .html and n.data.element.tag.isHeading()) return;
        }
    }

    fn popUntilNode(p: *Parser, node: *Node) void {
        while (p.open.items.len > 0) {
            const n = p.currentNode();
            p.popNode();
            if (n == node) return;
        }
    }

    fn stackIndexOf(p: *Parser, node: *Node) ?usize {
        var i = p.open.items.len;
        while (i > 0) {
            i -= 1;
            if (p.open.items[i] == node) return i;
        }
        return null;
    }

    fn removeFromStack(p: *Parser, node: *Node) void {
        if (p.stackIndexOf(node)) |i| _ = p.open.orderedRemove(i);
    }

    fn hasTemplateOnStack(p: *Parser) bool {
        for (p.open.items) |n| if (n.isHtml(.template)) return true;
        return false;
    }

    fn isScopeBoundary(n: *Node, scope: Scope) bool {
        const e = &n.data.element;
        switch (e.namespace) {
            .html => {
                switch (scope) {
                    .table => return e.tag == .html or e.tag == .table or e.tag == .template,
                    else => {},
                }
                switch (e.tag) {
                    .applet, .caption, .html, .table, .td, .th, .marquee, .object, .select, .template => return true,
                    .ol, .ul => return scope == .list_item,
                    .button => return scope == .button,
                    else => return false,
                }
            },
            .mathml => return scope != .table and switch (e.tag) {
                .mi, .mo, .mn, .ms, .mtext, .annotation_xml => true,
                else => false,
            },
            .svg => return scope != .table and switch (e.tag) {
                .foreignobject, .desc, .title => true,
                else => false,
            },
        }
    }

    fn hasInScope(p: *Parser, tag: Tag, scope: Scope) bool {
        var i = p.open.items.len;
        while (i > 0) {
            i -= 1;
            const n = p.open.items[i];
            if (n.isHtml(tag)) return true;
            if (isScopeBoundary(n, scope)) return false;
        }
        return false;
    }

    fn hasNodeInScope(p: *Parser, node: *Node, scope: Scope) bool {
        var i = p.open.items.len;
        while (i > 0) {
            i -= 1;
            const n = p.open.items[i];
            if (n == node) return true;
            if (isScopeBoundary(n, scope)) return false;
        }
        return false;
    }

    fn hasHeadingInScope(p: *Parser) bool {
        var i = p.open.items.len;
        while (i > 0) {
            i -= 1;
            const n = p.open.items[i];
            if (n.data.element.namespace == .html and n.data.element.tag.isHeading()) return true;
            if (isScopeBoundary(n, .default)) return false;
        }
        return false;
    }

    fn isSpecial(n: *Node) bool {
        const e = &n.data.element;
        return switch (e.namespace) {
            .html => switch (e.tag) {
                .address, .applet, .area, .article, .aside, .base, .basefont, .bgsound, .blockquote, .body, .br, .button, .caption, .center, .col, .colgroup, .dd, .details, .dir, .div, .dl, .dt, .embed, .fieldset, .figcaption, .figure, .footer, .form, .frame, .frameset, .h1, .h2, .h3, .h4, .h5, .h6, .head, .header, .hgroup, .hr, .html, .iframe, .img, .input, .keygen, .li, .link, .listing, .main, .marquee, .menu, .meta, .nav, .noembed, .noframes, .noscript, .object, .ol, .p, .param, .plaintext, .pre, .script, .search, .section, .select, .source, .style, .summary, .table, .tbody, .td, .template, .textarea, .tfoot, .th, .thead, .title, .tr, .track, .ul, .wbr, .xmp => true,
                else => false,
            },
            .mathml => switch (e.tag) {
                .mi, .mo, .mn, .ms, .mtext, .annotation_xml => true,
                else => false,
            },
            .svg => switch (e.tag) {
                .foreignobject, .desc, .title => true,
                else => false,
            },
        };
    }

    fn generateImpliedEndTags(p: *Parser, except: ?Tag) void {
        while (p.open.items.len > 0) {
            const n = p.currentNode();
            if (n.data.element.namespace != .html) return;
            const tag = n.data.element.tag;
            if (except != null and tag == except.?) return;
            switch (tag) {
                .dd, .dt, .li, .optgroup, .option, .p, .rb, .rp, .rt, .rtc => p.popNode(),
                else => return,
            }
        }
    }

    fn generateImpliedEndTagsThoroughly(p: *Parser) void {
        while (p.open.items.len > 0) {
            const n = p.currentNode();
            if (n.data.element.namespace != .html) return;
            switch (n.data.element.tag) {
                .caption, .colgroup, .dd, .dt, .li, .optgroup, .option, .p, .rb, .rp, .rt, .rtc, .tbody, .td, .tfoot, .th, .thead, .tr => p.popNode(),
                else => return,
            }
        }
    }

    fn closePElement(p: *Parser) void {
        p.generateImpliedEndTags(.p);
        p.popUntilTag(.p);
    }

    // ------------------------------------------------------------------
    // Active formatting elements

    fn activeIndexOf(p: *Parser, node: *Node) ?usize {
        var i = p.active.items.len;
        while (i > 0) {
            i -= 1;
            if (p.active.items[i] == node) return i;
        }
        return null;
    }

    fn pushActive(p: *Parser, node: *Node) Allocator.Error!void {
        // Noah's Ark clause.
        var count: usize = 0;
        var earliest: ?usize = null;
        var i = p.active.items.len;
        while (i > 0) {
            i -= 1;
            const entry = p.active.items[i] orelse break;
            if (sameElementForArk(entry, node)) {
                count += 1;
                earliest = i;
            }
        }
        if (count >= 3) _ = p.active.orderedRemove(earliest.?);
        try p.active.append(p.gpa, node);
    }

    fn sameElementForArk(a: *Node, b: *Node) bool {
        const ea = &a.data.element;
        const eb = &b.data.element;
        if (ea.namespace != eb.namespace or !std.mem.eql(u8, ea.local_name, eb.local_name)) return false;
        if (ea.attributes.items.len != eb.attributes.items.len) return false;
        outer: for (ea.attributes.items) |x| {
            for (eb.attributes.items) |y| {
                if (x.namespace == y.namespace and std.mem.eql(u8, x.name, y.name)) {
                    if (!std.mem.eql(u8, x.value, y.value)) return false;
                    continue :outer;
                }
            }
            return false;
        }
        return true;
    }

    fn insertMarker(p: *Parser) Allocator.Error!void {
        try p.active.append(p.gpa, null);
    }

    fn clearActiveToLastMarker(p: *Parser) void {
        while (p.active.pop()) |entry| {
            if (entry == null) return;
        }
    }

    fn reconstructActive(p: *Parser) Allocator.Error!void {
        if (p.active.items.len == 0) return;
        var i = p.active.items.len - 1;
        const last = p.active.items[i];
        if (last == null or p.stackIndexOf(last.?) != null) return;
        // Rewind.
        while (i > 0) {
            const prev = p.active.items[i - 1];
            if (prev == null or p.stackIndexOf(prev.?) != null) break;
            i -= 1;
        }
        // Advance / create.
        while (i < p.active.items.len) : (i += 1) {
            const entry = p.active.items[i].?;
            const new_el = try p.cloneForToken(entry, p.appropriatePlace(null).parent);
            try p.insertElementAt(new_el, null);
            try p.open.append(p.gpa, new_el);
            p.active.items[i] = new_el;
        }
    }

    /// "Create an element for the token for which `node` was created".
    fn cloneForToken(p: *Parser, node: *Node, intended_parent: *Node) Allocator.Error!*Node {
        _ = intended_parent;
        const e = &node.data.element;
        const c = try p.doc.createElement(e.tag, e.namespace, e.local_name);
        try c.data.element.attributes.appendSlice(p.doc.allocator(), e.attributes.items);
        return c;
    }

    // ------------------------------------------------------------------
    // Creating and inserting nodes

    fn appropriatePlace(p: *Parser, override_target: ?*Node) Location {
        var target = override_target orelse p.currentNode();
        var loc: Location = .{ .parent = target };
        if (p.foster_parenting and target.data == .element and target.data.element.namespace == .html) {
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

    fn adjusted(p: *Parser, loc: Location) Location {
        if (p.fragment_root) |root| {
            if (loc.parent == root) return .{ .parent = p.fragment.?, .before = loc.before };
        }
        return loc;
    }

    fn createElementForToken(p: *Parser, t: TagToken, ns: Namespace) Allocator.Error!*Node {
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

    fn insertElementAt(p: *Parser, el: *Node, override_loc: ?Location) Allocator.Error!void {
        const loc = p.adjusted(override_loc orelse p.appropriatePlace(null));
        if (el.parent != null) return;
        if (el.isInclusiveAncestorOf(loc.parent)) return;
        if (loc.parent.data == .document) {
            if (p.doc.documentElement() != null) return;
        }
        try p.insertNode(loc.parent, el, loc.before);
    }

    fn insertForeignElement(p: *Parser, t: TagToken, ns: Namespace) Allocator.Error!*Node {
        const el = try p.createElementForToken(t, ns);
        try p.insertElementAt(el, null);
        try p.open.append(p.gpa, el);
        return el;
    }

    fn insertHtmlElement(p: *Parser, t: TagToken) Allocator.Error!*Node {
        return p.insertForeignElement(t, .html);
    }

    /// In body: what character tokens of `text` (no U+0000) would do.
    fn insertBodyText(p: *Parser, text: []const u21) Allocator.Error!void {
        try p.reconstructActive();
        p.text_buf.clearRetainingCapacity();
        try p.text_buf.ensureUnusedCapacity(p.gpa, text.len);
        // (Blocks of ASCII at once.)
        var rest = text;
        const V = @Vector(16, u21);
        while (rest.len >= 16) {
            const v: V = rest[0..16].*;
            if (@reduce(.Or, v >= @as(V, @splat(0x80)))) break;
            if (p.frameset_ok) {
                const ws = (v == @as(V, @splat('\t'))) | (v == @as(V, @splat('\n'))) | (v == @as(V, @splat(0x0C))) | (v == @as(V, @splat('\r'))) | (v == @as(V, @splat(' ')));
                if (!@reduce(.And, ws)) p.frameset_ok = false;
            }
            const narrow: [16]u8 = @as(@Vector(16, u8), @truncate(v));
            p.text_buf.appendSliceAssumeCapacity(&narrow);
            rest = rest[16..];
        }
        for (rest, 0..) |c, i| {
            if (c < 0x80) {
                p.text_buf.appendAssumeCapacity(@intCast(c));
                switch (c) {
                    '\t', '\n', 0x0C, '\r', ' ' => {},
                    else => p.frameset_ok = false,
                }
                continue;
            }
            p.frameset_ok = false;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(c, &buf) catch std.unicode.utf8Encode(0xFFFD, &buf) catch unreachable;
            // (Up to 4 bytes where 1 was reserved: room for these and a
            // byte for each code point left.)
            try p.text_buf.ensureUnusedCapacity(p.gpa, n + rest.len - i - 1);
            p.text_buf.appendSliceAssumeCapacity(buf[0..n]);
        }
        try p.insertText(p.text_buf.items);
    }

    /// In the text mode: what character tokens of `text` (no U+0000) would do.
    fn insertRawText(p: *Parser, text: []const u21) Allocator.Error!void {
        p.text_buf.clearRetainingCapacity();
        try p.text_buf.ensureUnusedCapacity(p.gpa, text.len);
        // (Blocks of ASCII at once.)
        var rest = text;
        const V = @Vector(16, u21);
        while (rest.len >= 16) {
            const v: V = rest[0..16].*;
            if (@reduce(.Or, v >= @as(V, @splat(0x80)))) break;
            const narrow: [16]u8 = @as(@Vector(16, u8), @truncate(v));
            p.text_buf.appendSliceAssumeCapacity(&narrow);
            rest = rest[16..];
        }
        for (rest, 0..) |c, i| {
            if (c < 0x80) {
                p.text_buf.appendAssumeCapacity(@intCast(c));
                continue;
            }
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(c, &buf) catch std.unicode.utf8Encode(0xFFFD, &buf) catch unreachable;
            // (Up to 4 bytes where 1 was reserved: room for these and a
            // byte for each code point left.)
            try p.text_buf.ensureUnusedCapacity(p.gpa, n + rest.len - i - 1);
            p.text_buf.appendSliceAssumeCapacity(buf[0..n]);
        }
        try p.insertText(p.text_buf.items);
    }

    fn insertCharacter(p: *Parser, c: u21) Allocator.Error!void {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(c, &buf) catch std.unicode.utf8Encode(0xFFFD, &buf) catch unreachable;
        try p.insertText(buf[0..n]);
    }

    fn insertText(p: *Parser, bytes: []const u8) Allocator.Error!void {
        const loc = p.adjusted(p.appropriatePlace(null));
        if (loc.parent.data == .document) return;
        const prev = if (loc.before) |b| b.prev_sibling else loc.parent.last_child;
        if (prev) |pv| {
            if (pv.data == .text) {
                try p.doc.appendText(pv, bytes);
                return;
            }
        }
        const text = try p.doc.createText(bytes);
        try p.insertNode(loc.parent, text, loc.before);
    }

    fn insertComment(p: *Parser, data: []const u8, override_loc: ?Location) Allocator.Error!void {
        const loc = p.adjusted(override_loc orelse p.appropriatePlace(null));
        const c = try p.doc.createComment(data);
        try p.insertNode(loc.parent, c, loc.before);
    }

    fn insertProcessingInstruction(p: *Parser, target: []const u8, data: []const u8, override_loc: ?Location) Allocator.Error!void {
        const loc = p.adjusted(override_loc orelse p.appropriatePlace(null));
        const n = try p.doc.createProcessingInstruction(target, data);
        try p.insertNode(loc.parent, n, loc.before);
    }

    // ------------------------------------------------------------------
    // DOM insertion with the option / selectedcontent hooks

    fn isConnected(p: *Parser, n: *Node) bool {
        var cur = n;
        while (cur.parent) |par| cur = par;
        return cur == p.doc.root();
    }

    fn insertNode(p: *Parser, parent_in: *Node, node: *Node, before_in: ?*Node) Allocator.Error!void {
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

    fn removeNode(p: *Parser, node: *Node) Allocator.Error!void {
        node.remove();
        // Removing steps for options.
        var it: ?*Node = node;
        while (it) |n| : (it = n.nextInTree(node)) {
            if (n.isHtml(.option)) {
                const selects = try p.updateOptionNearestSelect(n);
                for (selects.slice()) |s| try p.pending_select_updates.append(p.gpa, s);
            }
        }
    }

    fn appendChildMoving(p: *Parser, parent: *Node, child: *Node) Allocator.Error!void {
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

    const SelectList = struct {
        items: [2]*Node = undefined,
        len: usize = 0,
        fn slice(s: *const SelectList) []const *Node {
            return s.items[0..s.len];
        }
    };

    fn updateOptionNearestSelect(p: *Parser, option: *Node) Allocator.Error!SelectList {
        _ = p;
        const e = &option.data.element;
        const old = e.cached_select;
        const new = nearestAncestorSelect(option);
        e.cached_select = new;
        var result: SelectList = .{};
        if (old == new) return result;
        for ([_]?*Node{ old, new }) |s| {
            const select = s orelse continue;
            const changed = selectednessSetting(select);
            if (e.selected or changed) {
                result.items[result.len] = select;
                result.len += 1;
            }
        }
        return result;
    }

    fn updateSelectedContentsForOption(p: *Parser, option: *Node) Allocator.Error!void {
        const e = &option.data.element;
        const select = e.cached_select orelse return;
        if (!e.selected) return;
        try p.updateSelectedContents(select);
    }

    fn updateSelectedContents(p: *Parser, select: *Node) Allocator.Error!void {
        if (select.data.element.hasAttribute("multiple")) return;
        var it: ?*Node = select.first_child;
        while (it) |n| : (it = n.nextInTree(select)) {
            if (n.isHtml(.selectedcontent) and !n.data.element.selectedcontent_disabled) {
                try p.updateSelectedContent(select, n);
            }
        }
    }

    fn updateSelectedContent(p: *Parser, select: *Node, sc: *Node) Allocator.Error!void {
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

    pub fn selectDisplaySize(select: *Node) u32 {
        const e = &select.data.element;
        if (e.getAttribute("size")) |s| {
            if (parseNonNegativeInteger(s)) |v| return v;
        }
        return if (e.hasAttribute("multiple")) 4 else 1;
    }

    // ------------------------------------------------------------------
    // Tree construction dispatcher

    fn dispatch(p: *Parser, t: Token) Allocator.Error!void {
        const acn = p.adjustedCurrentNode() orelse return p.processInMode(p.mode, t);
        const e = &acn.data.element;
        if (e.namespace == .html) return p.processInMode(p.mode, t);
        const mathml_text = e.namespace == .mathml and switch (e.tag) {
            .mi, .mo, .mn, .ms, .mtext => true,
            else => false,
        };
        if (mathml_text) {
            switch (t) {
                .start => |s| if (s.tag != .mglyph and s.tag != .malignmark) return p.processInMode(p.mode, t),
                .char => return p.processInMode(p.mode, t),
                else => {},
            }
        }
        if (e.namespace == .mathml and e.tag == .annotation_xml and t == .start and t.start.tag == .svg)
            return p.processInMode(p.mode, t);
        if (isHtmlIntegrationPoint(acn) and (t == .start or t == .char)) return p.processInMode(p.mode, t);
        if (t == .eof) return p.processInMode(p.mode, t);
        return p.processForeign(t);
    }

    fn isHtmlIntegrationPoint(n: *Node) bool {
        const e = &n.data.element;
        return switch (e.namespace) {
            .mathml => e.tag == .annotation_xml and e.html_integration_point,
            .svg => e.tag == .foreignobject or e.tag == .desc or e.tag == .title,
            .html => false,
        };
    }

    fn reprocess(p: *Parser, t: Token) Allocator.Error!void {
        return p.dispatch(t);
    }

    fn processInMode(p: *Parser, mode: InsertionMode, t: Token) Allocator.Error!void {
        switch (mode) {
            .initial => try p.initial(t),
            .before_html => try p.beforeHtml(t),
            .before_head => try p.beforeHead(t),
            .in_head => try p.inHead(t),
            .in_head_noscript => try p.inHeadNoscript(t),
            .after_head => try p.afterHead(t),
            .in_body => try p.inBody(t),
            .text => try p.textMode(t),
            .in_table => try p.inTable(t),
            .in_table_text => try p.inTableText(t),
            .in_caption => try p.inCaption(t),
            .in_column_group => try p.inColumnGroup(t),
            .in_table_body => try p.inTableBody(t),
            .in_row => try p.inRow(t),
            .in_cell => try p.inCell(t),
            .in_template => try p.inTemplate(t),
            .after_body => try p.afterBody(t),
            .in_frameset => try p.inFrameset(t),
            .after_frameset => try p.afterFrameset(t),
            .after_after_body => try p.afterAfterBody(t),
            .after_after_frameset => try p.afterAfterFrameset(t),
        }
    }

    fn resetInsertionMode(p: *Parser) void {
        var i = p.open.items.len;
        while (i > 0) {
            i -= 1;
            var node = p.open.items[i];
            const last = i == 0;
            if (last) {
                if (p.context) |ctx| node = ctx;
            }
            const e = &node.data.element;
            if (e.namespace == .html) {
                switch (e.tag) {
                    .td, .th => if (!last) {
                        p.mode = .in_cell;
                        return;
                    },
                    .tr => {
                        p.mode = .in_row;
                        return;
                    },
                    .tbody, .thead, .tfoot => {
                        p.mode = .in_table_body;
                        return;
                    },
                    .caption => {
                        p.mode = .in_caption;
                        return;
                    },
                    .colgroup => {
                        p.mode = .in_column_group;
                        return;
                    },
                    .table => {
                        p.mode = .in_table;
                        return;
                    },
                    .template => {
                        p.mode = p.template_modes.getLast();
                        return;
                    },
                    .head => if (!last) {
                        p.mode = .in_head;
                        return;
                    },
                    .body => {
                        p.mode = .in_body;
                        return;
                    },
                    .frameset => {
                        p.mode = .in_frameset;
                        return;
                    },
                    .html => {
                        p.mode = if (p.head == null) .before_head else .after_head;
                        return;
                    },
                    else => {},
                }
            }
            if (last) {
                p.mode = .in_body;
                return;
            }
        }
    }

    // ------------------------------------------------------------------
    // Insertion modes

    fn initial(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .char => if (t.isWhitespaceChar()) return,
            .comment => |c| return p.insertComment(c, .{ .parent = p.doc.root() }),
            .pi => |pi| return p.insertProcessingInstruction(pi.target, pi.data, .{ .parent = p.doc.root() }),
            .doctype => |d| {
                const dt = try p.doc.createDoctype(d.name orelse "", d.public_id orelse "", d.system_id orelse "");
                p.doc.root().appendChild(dt);
                p.doc.mode = doctypeQuirksMode(d);
                p.mode = .before_html;
                return;
            },
            else => {},
        }
        p.doc.mode = .quirks;
        p.mode = .before_html;
        try p.reprocess(t);
    }

    fn beforeHtml(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .doctype => return,
            .comment => |c| return p.insertComment(c, .{ .parent = p.doc.root() }),
            .pi => |pi| return p.insertProcessingInstruction(pi.target, pi.data, .{ .parent = p.doc.root() }),
            .char => if (t.isWhitespaceChar()) return,
            .start => |s| if (s.tag == .html) {
                const el = try p.createElementForToken(s, .html);
                try p.insertElementAt(el, .{ .parent = p.doc.root() });
                try p.open.append(p.gpa, el);
                p.mode = .before_head;
                return;
            },
            .end => |e| switch (e.tag) {
                .head, .body, .html, .br => {},
                else => return,
            },
            else => {},
        }
        const el = try p.doc.createElement(.html, .html, "html");
        try p.insertElementAt(el, .{ .parent = p.doc.root() });
        try p.open.append(p.gpa, el);
        p.mode = .before_head;
        try p.reprocess(t);
    }

    fn beforeHead(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .char => if (t.isWhitespaceChar()) return,
            .comment => |c| return p.insertComment(c, null),
            .pi => |pi| return p.insertProcessingInstruction(pi.target, pi.data, null),
            .doctype => return,
            .start => |s| switch (s.tag) {
                .html => return p.inBody(t),
                .head => {
                    p.head = try p.insertHtmlElement(s);
                    p.mode = .in_head;
                    return;
                },
                else => {},
            },
            .end => |e| switch (e.tag) {
                .head, .body, .html, .br => {},
                else => return,
            },
            else => {},
        }
        p.head = try p.insertHtmlElement(TagToken.synth(.head));
        p.mode = .in_head;
        try p.reprocess(t);
    }

    fn inHead(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .char => |c| if (t.isWhitespaceChar()) return p.insertCharacter(c),
            .comment => |c| return p.insertComment(c, null),
            .pi => |pi| return p.insertProcessingInstruction(pi.target, pi.data, null),
            .doctype => return,
            .start => |s| switch (s.tag) {
                .html => return p.inBody(t),
                .base, .basefont, .bgsound, .link, .meta => {
                    _ = try p.insertHtmlElement(s);
                    p.popNode();
                    return;
                },
                .title => return p.genericTextElement(s, .rcdata),
                .noscript => {
                    if (p.options.scripting) return p.genericTextElement(s, .rawtext);
                    _ = try p.insertHtmlElement(s);
                    p.mode = .in_head_noscript;
                    return;
                },
                .noframes, .style => return p.genericTextElement(s, .rawtext),
                .script => {
                    const loc = p.appropriatePlace(null);
                    const el = try p.createElementForToken(s, .html);
                    try p.insertElementAt(el, loc);
                    try p.open.append(p.gpa, el);
                    p.tok.state = .script_data;
                    p.original_mode = p.mode;
                    p.mode = .text;
                    return;
                },
                .template => {
                    try p.insertMarker();
                    p.frameset_ok = false;
                    p.mode = .in_template;
                    try p.template_modes.append(p.gpa, .in_template);
                    const loc = p.appropriatePlace(null);
                    const el = try p.createElementForToken(s, .html);
                    try p.open.append(p.gpa, el);
                    try p.insertElementAt(el, loc);
                    return;
                },
                .head => return,
                else => {},
            },
            .end => |e| switch (e.tag) {
                .head => {
                    p.popNode();
                    p.mode = .after_head;
                    return;
                },
                .body, .html, .br => {},
                .template => {
                    if (!p.hasTemplateOnStack()) return;
                    p.generateImpliedEndTagsThoroughly();
                    p.popUntilTag(.template);
                    p.clearActiveToLastMarker();
                    _ = p.template_modes.pop();
                    p.resetInsertionMode();
                    return;
                },
                else => return,
            },
            else => {},
        }
        p.popNode();
        p.mode = .after_head;
        try p.reprocess(t);
    }

    fn inHeadNoscript(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .doctype => return,
            .start => |s| switch (s.tag) {
                .html => return p.inBody(t),
                .basefont, .bgsound, .link, .meta, .noframes, .style => return p.inHead(t),
                .head, .noscript => return,
                else => {},
            },
            .end => |e| switch (e.tag) {
                .noscript => {
                    p.popNode();
                    p.mode = .in_head;
                    return;
                },
                .br => {},
                else => return,
            },
            .char, .comment, .pi => {
                if (t != .char or t.isWhitespaceChar()) return p.inHead(t);
            },
            else => {},
        }
        p.popNode();
        p.mode = .in_head;
        try p.reprocess(t);
    }

    fn afterHead(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .char => |c| if (t.isWhitespaceChar()) return p.insertCharacter(c),
            .comment => |c| return p.insertComment(c, null),
            .pi => |pi| return p.insertProcessingInstruction(pi.target, pi.data, null),
            .doctype => return,
            .start => |s| switch (s.tag) {
                .html => return p.inBody(t),
                .body => {
                    _ = try p.insertHtmlElement(s);
                    p.frameset_ok = false;
                    p.mode = .in_body;
                    return;
                },
                .frameset => {
                    _ = try p.insertHtmlElement(s);
                    p.mode = .in_frameset;
                    return;
                },
                .base, .basefont, .bgsound, .link, .meta, .noframes, .script, .style, .template, .title => {
                    const head = p.head.?;
                    try p.open.append(p.gpa, head);
                    try p.inHead(t);
                    p.removeFromStack(head);
                    return;
                },
                .head => return,
                else => {},
            },
            .end => |e| switch (e.tag) {
                .template => return p.inHead(t),
                .body, .html, .br => {},
                else => return,
            },
            else => {},
        }
        _ = try p.insertHtmlElement(TagToken.synth(.body));
        p.frameset_ok = true;
        p.mode = .in_body;
        try p.reprocess(t);
    }

    fn genericTextElement(p: *Parser, s: TagToken, state: tokenizer.State) Allocator.Error!void {
        _ = try p.insertHtmlElement(s);
        p.tok.state = state;
        p.original_mode = p.mode;
        p.mode = .text;
    }

    fn stackHasOnlyAllowedAtEnd(p: *Parser) bool {
        for (p.open.items) |n| {
            const e = &n.data.element;
            if (e.namespace != .html) return false;
            switch (e.tag) {
                .dd, .dt, .li, .optgroup, .option, .p, .rb, .rp, .rt, .rtc, .tbody, .td, .tfoot, .th, .thead, .tr, .body, .html => {},
                else => return false,
            }
        }
        return true;
    }

    fn inBody(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .char => |c| {
                if (c == 0) return;
                try p.reconstructActive();
                try p.insertCharacter(c);
                if (!t.isWhitespaceChar()) p.frameset_ok = false;
            },
            .comment => |c| try p.insertComment(c, null),
            .pi => |pi| try p.insertProcessingInstruction(pi.target, pi.data, null),
            .doctype => {},
            .start => |s| try p.inBodyStart(s, t),
            .end => |e| try p.inBodyEnd(e, t),
            .eof => {
                if (p.template_modes.items.len > 0) return p.inTemplate(t);
                p.done = true;
            },
        }
    }

    fn inBodyStart(p: *Parser, s: TagToken, t: Token) Allocator.Error!void {
        const a = p.doc.allocator();
        switch (s.tag) {
            .html => {
                if (p.hasTemplateOnStack()) return;
                const html = &p.open.items[0].data.element;
                for (s.attributes) |attr| {
                    if (!html.hasAttribute(attr.name)) try html.attributes.append(a, .{ .name = try a.dupe(u8, attr.name), .value = try a.dupe(u8, attr.value) });
                }
            },
            .base, .basefont, .bgsound, .link, .meta, .noframes, .script, .style, .template, .title => try p.inHead(t),
            .body => {
                if (p.open.items.len == 1 or !p.open.items[1].isHtml(.body) or p.hasTemplateOnStack()) return;
                p.frameset_ok = false;
                const body = &p.open.items[1].data.element;
                for (s.attributes) |attr| {
                    if (!body.hasAttribute(attr.name)) try body.attributes.append(a, .{ .name = try a.dupe(u8, attr.name), .value = try a.dupe(u8, attr.value) });
                }
            },
            .frameset => {
                if (p.open.items.len == 1 or !p.open.items[1].isHtml(.body)) return;
                if (!p.frameset_ok) return;
                try p.removeNode(p.open.items[1]);
                while (p.open.items.len > 1) p.popNode();
                _ = try p.insertHtmlElement(s);
                p.mode = .in_frameset;
            },
            .address, .article, .aside, .blockquote, .center, .details, .dialog, .dir, .div, .dl, .fieldset, .figcaption, .figure, .footer, .header, .hgroup, .main, .menu, .nav, .ol, .p, .search, .section, .summary, .ul => {
                if (p.hasInScope(.p, .button)) p.closePElement();
                _ = try p.insertHtmlElement(s);
            },
            .h1, .h2, .h3, .h4, .h5, .h6 => {
                if (p.hasInScope(.p, .button)) p.closePElement();
                const cur = p.currentNode().data.element;
                if (cur.namespace == .html and cur.tag.isHeading()) p.popNode();
                _ = try p.insertHtmlElement(s);
            },
            .pre, .listing => {
                if (p.hasInScope(.p, .button)) p.closePElement();
                _ = try p.insertHtmlElement(s);
                p.skip_next_lf = true;
                p.frameset_ok = false;
            },
            .form => {
                if (p.form != null and !p.hasTemplateOnStack()) return;
                if (p.hasInScope(.p, .button)) p.closePElement();
                const el = try p.insertHtmlElement(s);
                if (!p.hasTemplateOnStack()) p.form = el;
            },
            .li => {
                p.frameset_ok = false;
                var i = p.open.items.len;
                while (i > 0) {
                    i -= 1;
                    const node = p.open.items[i];
                    if (node.isHtml(.li)) {
                        p.generateImpliedEndTags(.li);
                        p.popUntilTag(.li);
                        break;
                    }
                    if (isSpecial(node) and !node.isHtml(.address) and !node.isHtml(.div) and !node.isHtml(.p)) break;
                }
                if (p.hasInScope(.p, .button)) p.closePElement();
                _ = try p.insertHtmlElement(s);
            },
            .dd, .dt => {
                p.frameset_ok = false;
                var i = p.open.items.len;
                while (i > 0) {
                    i -= 1;
                    const node = p.open.items[i];
                    if (node.isHtml(.dd)) {
                        p.generateImpliedEndTags(.dd);
                        p.popUntilTag(.dd);
                        break;
                    }
                    if (node.isHtml(.dt)) {
                        p.generateImpliedEndTags(.dt);
                        p.popUntilTag(.dt);
                        break;
                    }
                    if (isSpecial(node) and !node.isHtml(.address) and !node.isHtml(.div) and !node.isHtml(.p)) break;
                }
                if (p.hasInScope(.p, .button)) p.closePElement();
                _ = try p.insertHtmlElement(s);
            },
            .plaintext => {
                if (p.hasInScope(.p, .button)) p.closePElement();
                _ = try p.insertHtmlElement(s);
                p.tok.state = .plaintext;
            },
            .button => {
                if (p.hasInScope(.button, .default)) {
                    p.generateImpliedEndTags(null);
                    p.popUntilTag(.button);
                }
                try p.reconstructActive();
                _ = try p.insertHtmlElement(s);
                p.frameset_ok = false;
            },
            .a => {
                var i = p.active.items.len;
                while (i > 0) {
                    i -= 1;
                    const entry = p.active.items[i] orelse break;
                    if (entry.isHtml(.a)) {
                        try p.adoptionAgency(.{ .tag = .a, .name = "a" });
                        if (p.activeIndexOf(entry)) |idx| _ = p.active.orderedRemove(idx);
                        p.removeFromStack(entry);
                        break;
                    }
                }
                try p.reconstructActive();
                const el = try p.insertHtmlElement(s);
                try p.pushActive(el);
            },
            .b, .big, .code, .em, .font, .i, .s, .small, .strike, .strong, .tt, .u => {
                try p.reconstructActive();
                const el = try p.insertHtmlElement(s);
                try p.pushActive(el);
            },
            .nobr => {
                try p.reconstructActive();
                if (p.hasInScope(.nobr, .default)) {
                    try p.adoptionAgency(.{ .tag = .nobr, .name = "nobr" });
                    try p.reconstructActive();
                }
                const el = try p.insertHtmlElement(s);
                try p.pushActive(el);
            },
            .applet, .marquee, .object => {
                try p.reconstructActive();
                _ = try p.insertHtmlElement(s);
                try p.insertMarker();
                p.frameset_ok = false;
            },
            .table => {
                if (p.doc.mode != .quirks and p.hasInScope(.p, .button)) p.closePElement();
                _ = try p.insertHtmlElement(s);
                p.frameset_ok = false;
                p.mode = .in_table;
            },
            .area, .br, .embed, .img, .keygen, .wbr => {
                try p.reconstructActive();
                _ = try p.insertHtmlElement(s);
                p.popNode();
                p.frameset_ok = false;
            },
            .input => {
                if (p.context) |ctx| if (ctx.isHtml(.select)) return;
                if (p.hasInScope(.select, .default)) p.popUntilTag(.select);
                try p.reconstructActive();
                _ = try p.insertHtmlElement(s);
                p.popNode();
                const ty = s.getAttribute("type");
                if (ty == null or !std.ascii.eqlIgnoreCase(ty.?, "hidden")) p.frameset_ok = false;
            },
            .param, .source, .track => {
                _ = try p.insertHtmlElement(s);
                p.popNode();
            },
            .hr => {
                if (p.hasInScope(.p, .button)) p.closePElement();
                if (p.hasInScope(.select, .default)) p.generateImpliedEndTags(null);
                _ = try p.insertHtmlElement(s);
                p.popNode();
                p.frameset_ok = false;
            },
            .image => {
                var img = s;
                img.tag = .img;
                img.name = "img";
                try p.reprocess(.{ .start = img });
            },
            .textarea => {
                _ = try p.insertHtmlElement(s);
                p.skip_next_lf = true;
                p.tok.state = .rcdata;
                p.original_mode = p.mode;
                p.frameset_ok = false;
                p.mode = .text;
            },
            .xmp => {
                if (p.hasInScope(.p, .button)) p.closePElement();
                try p.reconstructActive();
                p.frameset_ok = false;
                try p.genericTextElement(s, .rawtext);
            },
            .iframe => {
                p.frameset_ok = false;
                try p.genericTextElement(s, .rawtext);
            },
            .noembed => try p.genericTextElement(s, .rawtext),
            .noscript => {
                if (p.options.scripting) return p.genericTextElement(s, .rawtext);
                try p.reconstructActive();
                _ = try p.insertHtmlElement(s);
            },
            .select => {
                if (p.context) |ctx| if (ctx.isHtml(.select)) return;
                if (p.hasInScope(.select, .default)) {
                    p.popUntilTag(.select);
                } else {
                    try p.reconstructActive();
                    _ = try p.insertHtmlElement(s);
                    p.frameset_ok = false;
                }
            },
            .option => {
                if (p.hasInScope(.select, .default)) {
                    p.generateImpliedEndTags(.optgroup);
                } else if (p.currentIs(.option)) {
                    p.popNode();
                }
                try p.reconstructActive();
                _ = try p.insertHtmlElement(s);
            },
            .optgroup => {
                if (p.hasInScope(.select, .default)) {
                    p.generateImpliedEndTags(null);
                } else if (p.currentIs(.option)) {
                    p.popNode();
                }
                try p.reconstructActive();
                _ = try p.insertHtmlElement(s);
            },
            .rb, .rtc => {
                if (p.hasInScope(.ruby, .default)) p.generateImpliedEndTags(null);
                _ = try p.insertHtmlElement(s);
            },
            .rp, .rt => {
                if (p.hasInScope(.ruby, .default)) p.generateImpliedEndTags(.rtc);
                _ = try p.insertHtmlElement(s);
            },
            .math => {
                try p.reconstructActive();
                _ = try p.insertForeignElement(s, .mathml);
                if (s.self_closing) p.popNode();
            },
            .svg => {
                try p.reconstructActive();
                _ = try p.insertForeignElement(s, .svg);
                if (s.self_closing) p.popNode();
            },
            .caption, .col, .colgroup, .frame, .head, .tbody, .td, .tfoot, .th, .thead, .tr => {},
            else => {
                try p.reconstructActive();
                _ = try p.insertHtmlElement(s);
            },
        }
    }

    fn inBodyEnd(p: *Parser, e: TagToken, t: Token) Allocator.Error!void {
        switch (e.tag) {
            .template => try p.inHead(t),
            .body => {
                if (!p.hasInScope(.body, .default)) return;
                p.mode = .after_body;
            },
            .html => {
                if (!p.hasInScope(.body, .default)) return;
                p.mode = .after_body;
                try p.reprocess(t);
            },
            .address, .article, .aside, .blockquote, .button, .center, .details, .dialog, .dir, .div, .dl, .fieldset, .figcaption, .figure, .footer, .header, .hgroup, .listing, .main, .menu, .nav, .ol, .pre, .search, .section, .select, .summary, .ul => {
                if (!p.hasInScope(e.tag, .default)) return;
                p.generateImpliedEndTags(null);
                p.popUntilTag(e.tag);
            },
            .form => {
                if (!p.hasTemplateOnStack()) {
                    const node = p.form;
                    p.form = null;
                    if (node == null or !p.hasNodeInScope(node.?, .default)) return;
                    p.generateImpliedEndTags(null);
                    p.removeFromStack(node.?);
                } else {
                    if (!p.hasInScope(.form, .default)) return;
                    p.generateImpliedEndTags(null);
                    p.popUntilTag(.form);
                }
            },
            .p => {
                if (!p.hasInScope(.p, .button)) _ = try p.insertHtmlElement(TagToken.synth(.p));
                p.closePElement();
            },
            .li => {
                if (!p.hasInScope(.li, .list_item)) return;
                p.generateImpliedEndTags(.li);
                p.popUntilTag(.li);
            },
            .dd, .dt => {
                if (!p.hasInScope(e.tag, .default)) return;
                p.generateImpliedEndTags(e.tag);
                p.popUntilTag(e.tag);
            },
            .h1, .h2, .h3, .h4, .h5, .h6 => {
                if (!p.hasHeadingInScope()) return;
                p.generateImpliedEndTags(null);
                p.popUntilHeading();
            },
            .a, .b, .big, .code, .em, .font, .i, .nobr, .s, .small, .strike, .strong, .tt, .u => try p.adoptionAgency(e),
            .applet, .marquee, .object => {
                if (!p.hasInScope(e.tag, .default)) return;
                p.generateImpliedEndTags(null);
                p.popUntilTag(e.tag);
                p.clearActiveToLastMarker();
            },
            .br => {
                try p.inBodyStart(.{ .tag = .br, .name = "br" }, .{ .start = .{ .tag = .br, .name = "br" } });
            },
            else => p.anyOtherEndTag(e),
        }
    }

    fn anyOtherEndTag(p: *Parser, e: TagToken) void {
        var i = p.open.items.len;
        while (i > 0) {
            i -= 1;
            const node = p.open.items[i];
            const ne = &node.data.element;
            if (ne.namespace == .html and std.mem.eql(u8, ne.local_name, e.name)) {
                p.generateImpliedEndTagsExceptName(e.name);
                p.popUntilNode(node);
                return;
            }
            if (isSpecial(node)) return;
        }
    }

    fn generateImpliedEndTagsExceptName(p: *Parser, name: []const u8) void {
        while (p.open.items.len > 0) {
            const n = p.currentNode();
            const e = &n.data.element;
            if (e.namespace != .html) return;
            if (std.mem.eql(u8, e.local_name, name)) return;
            switch (e.tag) {
                .dd, .dt, .li, .optgroup, .option, .p, .rb, .rp, .rt, .rtc => p.popNode(),
                else => return,
            }
        }
    }

    fn adoptionAgency(p: *Parser, t: TagToken) Allocator.Error!void {
        const subject = t.name;
        {
            const cur = p.currentNode();
            const ce = &cur.data.element;
            if (ce.namespace == .html and std.mem.eql(u8, ce.local_name, subject) and p.activeIndexOf(cur) == null) {
                p.popNode();
                return;
            }
        }
        var outer: usize = 0;
        while (outer < 8) : (outer += 1) {
            // Find the formatting element.
            var fe_index: ?usize = null;
            var i = p.active.items.len;
            while (i > 0) {
                i -= 1;
                const entry = p.active.items[i] orelse break;
                const ee = &entry.data.element;
                if (ee.namespace == .html and std.mem.eql(u8, ee.local_name, subject)) {
                    fe_index = i;
                    break;
                }
            }
            if (fe_index == null) return p.anyOtherEndTag(t);
            const fe = p.active.items[fe_index.?].?;
            const fe_stack = p.stackIndexOf(fe) orelse {
                _ = p.active.orderedRemove(fe_index.?);
                return;
            };
            if (!p.hasNodeInScope(fe, .default)) return;

            var furthest_index: ?usize = null;
            for (p.open.items[fe_stack + 1 ..], fe_stack + 1..) |n, si| {
                if (isSpecial(n)) {
                    furthest_index = si;
                    break;
                }
            }
            if (furthest_index == null) {
                p.popUntilNode(fe);
                if (p.activeIndexOf(fe)) |idx| _ = p.active.orderedRemove(idx);
                return;
            }
            const furthest = p.open.items[furthest_index.?];
            const common = p.open.items[fe_stack - 1];
            var bookmark = fe_index.?;
            var node_index = furthest_index.?;
            var last_node = furthest;
            var inner: usize = 0;
            while (true) {
                inner += 1;
                node_index -= 1;
                var node = p.open.items[node_index];
                if (node == fe) break;
                if (inner > 3) {
                    if (p.activeIndexOf(node)) |ai| {
                        _ = p.active.orderedRemove(ai);
                        if (ai < bookmark) bookmark -= 1;
                    }
                }
                const ai = p.activeIndexOf(node) orelse {
                    _ = p.open.orderedRemove(node_index);
                    continue;
                };
                const new_el = try p.cloneForToken(node, common);
                p.active.items[ai] = new_el;
                p.open.items[node_index] = new_el;
                node = new_el;
                if (last_node == furthest) bookmark = ai + 1;
                try p.appendChildMoving(node, last_node);
                last_node = node;
            }
            const loc = p.adjusted(p.appropriatePlace(common));
            if (last_node.parent != null) try p.removeNode(last_node);
            try p.insertNode(loc.parent, last_node, loc.before);

            const new_el = try p.cloneForToken(fe, furthest);
            while (furthest.first_child) |c| {
                try p.removeNode(c);
                try p.insertNode(new_el, c, null);
            }
            try p.insertNode(furthest, new_el, null);

            const fe_ai = p.activeIndexOf(fe).?;
            _ = p.active.orderedRemove(fe_ai);
            if (fe_ai < bookmark) bookmark -= 1;
            try p.active.insert(p.gpa, bookmark, new_el);

            p.removeFromStack(fe);
            const fi = p.stackIndexOf(furthest).?;
            try p.open.insert(p.gpa, fi + 1, new_el);
        }
    }

    fn textMode(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .char => |c| try p.insertCharacter(c),
            .eof => {
                p.popNode();
                p.mode = p.original_mode;
                try p.reprocess(t);
            },
            .end => {
                p.popNode();
                p.mode = p.original_mode;
            },
            else => {},
        }
    }

    fn clearStackBackTo(p: *Parser, comptime tags: []const Tag) void {
        while (p.open.items.len > 0) {
            const n = p.currentNode();
            inline for (tags) |tag| if (n.isHtml(tag)) return;
            if (n.isHtml(.html)) return;
            p.popNode();
        }
    }

    fn inTable(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .char => {
                const cur = p.currentNode();
                if (cur.isHtml(.table) or cur.isHtml(.tbody) or cur.isHtml(.template) or cur.isHtml(.tfoot) or cur.isHtml(.thead) or cur.isHtml(.tr)) {
                    p.pending_table_chars.clearRetainingCapacity();
                    p.original_mode = p.mode;
                    p.mode = .in_table_text;
                    return p.reprocess(t);
                }
            },
            .comment => |c| return p.insertComment(c, null),
            .pi => |pi| return p.insertProcessingInstruction(pi.target, pi.data, null),
            .doctype => return,
            .start => |s| switch (s.tag) {
                .caption => {
                    p.clearStackBackTo(&.{ .table, .template });
                    try p.insertMarker();
                    _ = try p.insertHtmlElement(s);
                    p.mode = .in_caption;
                    return;
                },
                .colgroup => {
                    p.clearStackBackTo(&.{ .table, .template });
                    _ = try p.insertHtmlElement(s);
                    p.mode = .in_column_group;
                    return;
                },
                .col => {
                    p.clearStackBackTo(&.{ .table, .template });
                    _ = try p.insertHtmlElement(TagToken.synth(.colgroup));
                    p.mode = .in_column_group;
                    return p.reprocess(t);
                },
                .tbody, .tfoot, .thead => {
                    p.clearStackBackTo(&.{ .table, .template });
                    _ = try p.insertHtmlElement(s);
                    p.mode = .in_table_body;
                    return;
                },
                .td, .th, .tr => {
                    p.clearStackBackTo(&.{ .table, .template });
                    _ = try p.insertHtmlElement(TagToken.synth(.tbody));
                    p.mode = .in_table_body;
                    return p.reprocess(t);
                },
                .table => {
                    if (!p.hasInScope(.table, .table)) return;
                    p.popUntilTag(.table);
                    p.resetInsertionMode();
                    return p.reprocess(t);
                },
                .style, .script, .template => return p.inHead(t),
                .input => {
                    const ty = s.getAttribute("type");
                    if (ty != null and std.ascii.eqlIgnoreCase(ty.?, "hidden")) {
                        _ = try p.insertHtmlElement(s);
                        p.popNode();
                        return;
                    }
                },
                .form => {
                    if (p.form != null and !p.hasTemplateOnStack()) return;
                    const el = try p.insertHtmlElement(s);
                    if (!p.hasTemplateOnStack()) p.form = el;
                    p.popNode();
                    return;
                },
                else => {},
            },
            .end => |e| switch (e.tag) {
                .table => {
                    if (!p.hasInScope(.table, .table)) return;
                    p.popUntilTag(.table);
                    p.resetInsertionMode();
                    return;
                },
                .body, .caption, .col, .colgroup, .html, .tbody, .td, .tfoot, .th, .thead, .tr => return,
                .template => return p.inHead(t),
                else => {},
            },
            .eof => return p.inBody(t),
        }
        p.foster_parenting = true;
        defer p.foster_parenting = false;
        try p.inBody(t);
    }

    fn inTableText(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .char => |c| {
                if (c == 0) return;
                try p.pending_table_chars.append(p.gpa, c);
                return;
            },
            else => {},
        }
        var non_ws = false;
        for (p.pending_table_chars.items) |c| {
            if (!(c == '\t' or c == '\n' or c == 0x0C or c == '\r' or c == ' ')) non_ws = true;
        }
        if (non_ws) {
            p.foster_parenting = true;
            for (p.pending_table_chars.items) |c| try p.inBody(.{ .char = c });
            p.foster_parenting = false;
        } else {
            for (p.pending_table_chars.items) |c| try p.insertCharacter(c);
        }
        p.pending_table_chars.clearRetainingCapacity();
        p.mode = p.original_mode;
        try p.reprocess(t);
    }

    fn inCaption(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .end => |e| switch (e.tag) {
                .caption => {
                    if (!p.hasInScope(.caption, .table)) return;
                    p.generateImpliedEndTags(null);
                    p.popUntilTag(.caption);
                    p.clearActiveToLastMarker();
                    p.mode = .in_table;
                    return;
                },
                .table => {
                    if (!p.hasInScope(.caption, .table)) return;
                    p.generateImpliedEndTags(null);
                    p.popUntilTag(.caption);
                    p.clearActiveToLastMarker();
                    p.mode = .in_table;
                    return p.reprocess(t);
                },
                .body, .col, .colgroup, .html, .tbody, .td, .tfoot, .th, .thead, .tr => return,
                else => {},
            },
            .start => |s| switch (s.tag) {
                .caption, .col, .colgroup, .tbody, .td, .tfoot, .th, .thead, .tr => {
                    if (!p.hasInScope(.caption, .table)) return;
                    p.generateImpliedEndTags(null);
                    p.popUntilTag(.caption);
                    p.clearActiveToLastMarker();
                    p.mode = .in_table;
                    return p.reprocess(t);
                },
                else => {},
            },
            else => {},
        }
        try p.inBody(t);
    }

    fn inColumnGroup(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .char => |c| if (t.isWhitespaceChar()) return p.insertCharacter(c),
            .comment => |c| return p.insertComment(c, null),
            .pi => |pi| return p.insertProcessingInstruction(pi.target, pi.data, null),
            .doctype => return,
            .start => |s| switch (s.tag) {
                .html => return p.inBody(t),
                .col => {
                    _ = try p.insertHtmlElement(s);
                    p.popNode();
                    return;
                },
                .template => return p.inHead(t),
                else => {},
            },
            .end => |e| switch (e.tag) {
                .colgroup => {
                    if (!p.currentIs(.colgroup)) return;
                    p.popNode();
                    p.mode = .in_table;
                    return;
                },
                .col => return,
                .template => return p.inHead(t),
                else => {},
            },
            .eof => return p.inBody(t),
        }
        if (!p.currentIs(.colgroup)) return;
        p.popNode();
        p.mode = .in_table;
        try p.reprocess(t);
    }

    fn inTableBody(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .start => |s| switch (s.tag) {
                .tr => {
                    p.clearStackBackTo(&.{ .tbody, .tfoot, .thead, .template });
                    _ = try p.insertHtmlElement(s);
                    p.mode = .in_row;
                    return;
                },
                .th, .td => {
                    p.clearStackBackTo(&.{ .tbody, .tfoot, .thead, .template });
                    _ = try p.insertHtmlElement(TagToken.synth(.tr));
                    p.mode = .in_row;
                    return p.reprocess(t);
                },
                .caption, .col, .colgroup, .tbody, .tfoot, .thead => {
                    if (!p.hasInScope(.tbody, .table) and !p.hasInScope(.thead, .table) and !p.hasInScope(.tfoot, .table)) return;
                    p.clearStackBackTo(&.{ .tbody, .tfoot, .thead, .template });
                    p.popNode();
                    p.mode = .in_table;
                    return p.reprocess(t);
                },
                else => {},
            },
            .end => |e| switch (e.tag) {
                .tbody, .tfoot, .thead => {
                    if (!p.hasInScope(e.tag, .table)) return;
                    p.clearStackBackTo(&.{ .tbody, .tfoot, .thead, .template });
                    p.popNode();
                    p.mode = .in_table;
                    return;
                },
                .table => {
                    if (!p.hasInScope(.tbody, .table) and !p.hasInScope(.thead, .table) and !p.hasInScope(.tfoot, .table)) return;
                    p.clearStackBackTo(&.{ .tbody, .tfoot, .thead, .template });
                    p.popNode();
                    p.mode = .in_table;
                    return p.reprocess(t);
                },
                .body, .caption, .col, .colgroup, .html, .td, .th, .tr => return,
                else => {},
            },
            else => {},
        }
        try p.inTable(t);
    }

    fn inRow(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .start => |s| switch (s.tag) {
                .th, .td => {
                    p.clearStackBackTo(&.{ .tr, .template });
                    _ = try p.insertHtmlElement(s);
                    p.mode = .in_cell;
                    try p.insertMarker();
                    return;
                },
                .caption, .col, .colgroup, .tbody, .tfoot, .thead, .tr => {
                    if (!p.hasInScope(.tr, .table)) return;
                    p.clearStackBackTo(&.{ .tr, .template });
                    p.popNode();
                    p.mode = .in_table_body;
                    return p.reprocess(t);
                },
                else => {},
            },
            .end => |e| switch (e.tag) {
                .tr => {
                    if (!p.hasInScope(.tr, .table)) return;
                    p.clearStackBackTo(&.{ .tr, .template });
                    p.popNode();
                    p.mode = .in_table_body;
                    return;
                },
                .table => {
                    if (!p.hasInScope(.tr, .table)) return;
                    p.clearStackBackTo(&.{ .tr, .template });
                    p.popNode();
                    p.mode = .in_table_body;
                    return p.reprocess(t);
                },
                .tbody, .tfoot, .thead => {
                    if (!p.hasInScope(e.tag, .table)) return;
                    if (!p.hasInScope(.tr, .table)) return;
                    p.clearStackBackTo(&.{ .tr, .template });
                    p.popNode();
                    p.mode = .in_table_body;
                    return p.reprocess(t);
                },
                .body, .caption, .col, .colgroup, .html, .td, .th => return,
                else => {},
            },
            else => {},
        }
        try p.inTable(t);
    }

    fn closeCell(p: *Parser) void {
        p.generateImpliedEndTags(null);
        while (p.open.items.len > 0) {
            const n = p.currentNode();
            p.popNode();
            if (n.isHtml(.td) or n.isHtml(.th)) break;
        }
        p.clearActiveToLastMarker();
        p.mode = .in_row;
    }

    fn inCell(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .end => |e| switch (e.tag) {
                .td, .th => {
                    if (!p.hasInScope(e.tag, .table)) return;
                    p.generateImpliedEndTags(null);
                    p.popUntilTag(e.tag);
                    p.clearActiveToLastMarker();
                    p.mode = .in_row;
                    return;
                },
                .body, .caption, .col, .colgroup, .html => return,
                .table, .tbody, .tfoot, .thead, .tr => {
                    if (!p.hasInScope(e.tag, .table)) return;
                    p.closeCell();
                    return p.reprocess(t);
                },
                else => {},
            },
            .start => |s| switch (s.tag) {
                .caption, .col, .colgroup, .tbody, .td, .tfoot, .th, .thead, .tr => {
                    if (!p.hasInScope(.td, .table) and !p.hasInScope(.th, .table)) return;
                    p.closeCell();
                    return p.reprocess(t);
                },
                else => {},
            },
            else => {},
        }
        try p.inBody(t);
    }

    fn switchTemplateMode(p: *Parser, mode: InsertionMode, t: Token) Allocator.Error!void {
        _ = p.template_modes.pop();
        try p.template_modes.append(p.gpa, mode);
        p.mode = mode;
        try p.reprocess(t);
    }

    fn inTemplate(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .char, .comment, .pi, .doctype => try p.inBody(t),
            .start => |s| switch (s.tag) {
                .base, .basefont, .bgsound, .link, .meta, .noframes, .script, .style, .template, .title => try p.inHead(t),
                .caption, .colgroup, .tbody, .tfoot, .thead => try p.switchTemplateMode(.in_table, t),
                .col => try p.switchTemplateMode(.in_column_group, t),
                .tr => try p.switchTemplateMode(.in_table_body, t),
                .td, .th => try p.switchTemplateMode(.in_row, t),
                else => try p.switchTemplateMode(.in_body, t),
            },
            .end => |e| if (e.tag == .template) try p.inHead(t),
            .eof => {
                if (!p.hasTemplateOnStack()) {
                    p.done = true;
                    return;
                }
                p.popUntilTag(.template);
                p.clearActiveToLastMarker();
                _ = p.template_modes.pop();
                p.resetInsertionMode();
                try p.reprocess(t);
            },
        }
    }

    fn afterBody(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .char => if (t.isWhitespaceChar()) return p.inBody(t),
            .comment => |c| return p.insertComment(c, .{ .parent = p.open.items[0] }),
            .pi => |pi| return p.insertProcessingInstruction(pi.target, pi.data, .{ .parent = p.open.items[0] }),
            .doctype => return,
            .start => |s| if (s.tag == .html) return p.inBody(t),
            .end => |e| if (e.tag == .html) {
                if (p.context != null) return;
                p.mode = .after_after_body;
                return;
            },
            .eof => {
                p.done = true;
                return;
            },
        }
        p.mode = .in_body;
        try p.reprocess(t);
    }

    fn inFrameset(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .char => |c| if (t.isWhitespaceChar()) try p.insertCharacter(c),
            .comment => |c| try p.insertComment(c, null),
            .pi => |pi| try p.insertProcessingInstruction(pi.target, pi.data, null),
            .doctype => {},
            .start => |s| switch (s.tag) {
                .html => try p.inBody(t),
                .frameset => _ = try p.insertHtmlElement(s),
                .frame => {
                    _ = try p.insertHtmlElement(s);
                    p.popNode();
                },
                .noframes => try p.inHead(t),
                else => {},
            },
            .end => |e| if (e.tag == .frameset) {
                if (p.currentNode() == p.open.items[0]) return;
                p.popNode();
                if (p.context == null and !p.currentIs(.frameset)) p.mode = .after_frameset;
            },
            .eof => p.done = true,
        }
    }

    fn afterFrameset(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .char => |c| if (t.isWhitespaceChar()) try p.insertCharacter(c),
            .comment => |c| try p.insertComment(c, null),
            .pi => |pi| try p.insertProcessingInstruction(pi.target, pi.data, null),
            .doctype => {},
            .start => |s| switch (s.tag) {
                .html => try p.inBody(t),
                .noframes => try p.inHead(t),
                else => {},
            },
            .end => |e| if (e.tag == .html) {
                p.mode = .after_after_frameset;
            },
            .eof => p.done = true,
        }
    }

    fn afterAfterBody(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .comment => |c| return p.insertComment(c, .{ .parent = p.doc.root() }),
            .pi => |pi| return p.insertProcessingInstruction(pi.target, pi.data, .{ .parent = p.doc.root() }),
            .doctype => return p.inBody(t),
            .char => if (t.isWhitespaceChar()) return p.inBody(t),
            .start => |s| if (s.tag == .html) return p.inBody(t),
            .eof => {
                p.done = true;
                return;
            },
            else => {},
        }
        p.mode = .in_body;
        try p.reprocess(t);
    }

    fn afterAfterFrameset(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .comment => |c| try p.insertComment(c, .{ .parent = p.doc.root() }),
            .pi => |pi| try p.insertProcessingInstruction(pi.target, pi.data, .{ .parent = p.doc.root() }),
            .doctype => try p.inBody(t),
            .char => if (t.isWhitespaceChar()) try p.inBody(t),
            .start => |s| switch (s.tag) {
                .html => try p.inBody(t),
                .noframes => try p.inHead(t),
                else => {},
            },
            .eof => p.done = true,
            else => {},
        }
    }

    // ------------------------------------------------------------------
    // Foreign content

    fn processForeign(p: *Parser, t: Token) Allocator.Error!void {
        switch (t) {
            .char => |c| {
                if (c == 0) return p.insertCharacter(0xFFFD);
                try p.insertCharacter(c);
                if (!t.isWhitespaceChar()) p.frameset_ok = false;
            },
            .comment => |c| try p.insertComment(c, null),
            .pi => |pi| try p.insertProcessingInstruction(pi.target, pi.data, null),
            .doctype => {},
            .start => |s| {
                const breakout = switch (s.tag) {
                    .b, .big, .blockquote, .body, .br, .center, .code, .dd, .div, .dl, .dt, .em, .embed, .h1, .h2, .h3, .h4, .h5, .h6, .head, .hr, .i, .img, .li, .listing, .menu, .meta, .nobr, .ol, .p, .pre, .ruby, .s, .small, .span, .strong, .strike, .sub, .sup, .table, .tt, .u, .ul, .@"var" => true,
                    .font => s.getAttribute("color") != null or s.getAttribute("face") != null or s.getAttribute("size") != null,
                    else => false,
                };
                if (breakout) {
                    p.popForeignUntilHtmlOrIntegration();
                    return p.processInMode(p.mode, t);
                }
                const acn = p.adjustedCurrentNode().?;
                const ns = acn.data.element.namespace;
                _ = try p.insertForeignElement(s, ns);
                if (s.self_closing) p.popNode();
            },
            .end => |e| {
                if ((e.tag == .br or e.tag == .p)) {
                    p.popForeignUntilHtmlOrIntegration();
                    return p.processInMode(p.mode, t);
                }
                const cur = p.currentNode();
                if (cur.data.element.namespace == .svg and std.mem.eql(u8, e.name, "script") and std.mem.eql(u8, cur.data.element.local_name, "script")) {
                    p.popNode();
                    return;
                }
                var i = p.open.items.len - 1;
                while (true) {
                    const node = p.open.items[i];
                    if (i == 0) return;
                    if (std.ascii.eqlIgnoreCase(node.data.element.local_name, e.name)) {
                        p.popUntilNode(node);
                        return;
                    }
                    i -= 1;
                    if (p.open.items[i].data.element.namespace == .html) break;
                }
                try p.processInMode(p.mode, t);
            },
            .eof => {},
        }
    }

    fn popForeignUntilHtmlOrIntegration(p: *Parser) void {
        while (p.open.items.len > 0) {
            const n = p.currentNode();
            const e = &n.data.element;
            if (e.namespace == .html) return;
            if (isHtmlIntegrationPoint(n)) return;
            if (e.namespace == .mathml and switch (e.tag) {
                .mi, .mo, .mn, .ms, .mtext => true,
                else => false,
            }) return;
            p.popNode();
        }
    }
};

// ----------------------------------------------------------------------
// Helpers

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

fn doctypeQuirksMode(d: RawToken.Doctype) dom.QuirksMode {
    if (d.force_quirks) return .quirks;
    const name = d.name orelse return .quirks;
    if (!std.mem.eql(u8, name, "html")) return .quirks;
    const public = d.public_id;
    const system = d.system_id;
    if (public) |pub_id| {
        const exact = [_][]const u8{ "-//W3O//DTD W3 HTML Strict 3.0//EN//", "-/W3C/DTD HTML 4.0 Transitional/EN", "HTML" };
        for (exact) |e| if (std.ascii.eqlIgnoreCase(pub_id, e)) return .quirks;
        for (quirks_public_prefixes) |prefix| if (startsWithIgnoreCase(pub_id, prefix)) return .quirks;
        if (system == null) {
            if (startsWithIgnoreCase(pub_id, "-//W3C//DTD HTML 4.01 Frameset//") or startsWithIgnoreCase(pub_id, "-//W3C//DTD HTML 4.01 Transitional//")) return .quirks;
        }
        if (startsWithIgnoreCase(pub_id, "-//W3C//DTD XHTML 1.0 Frameset//") or startsWithIgnoreCase(pub_id, "-//W3C//DTD XHTML 1.0 Transitional//")) return .limited_quirks;
        if (system != null) {
            if (startsWithIgnoreCase(pub_id, "-//W3C//DTD HTML 4.01 Frameset//") or startsWithIgnoreCase(pub_id, "-//W3C//DTD HTML 4.01 Transitional//")) return .limited_quirks;
        }
    }
    if (system) |sys| {
        if (std.ascii.eqlIgnoreCase(sys, "http://www.ibm.com/data/dtd/v11/ibmxhtml1-transitional.dtd")) return .quirks;
    }
    return .no_quirks;
}

fn startsWithIgnoreCase(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

const quirks_public_prefixes = [_][]const u8{
    "+//Silmaril//dtd html Pro v0r11 19970101//",
    "-//AS//DTD HTML 3.0 asWedit + extensions//",
    "-//AdvaSoft Ltd//DTD HTML 3.0 asWedit + extensions//",
    "-//IETF//DTD HTML 2.0 Level 1//",
    "-//IETF//DTD HTML 2.0 Level 2//",
    "-//IETF//DTD HTML 2.0 Strict Level 1//",
    "-//IETF//DTD HTML 2.0 Strict Level 2//",
    "-//IETF//DTD HTML 2.0 Strict//",
    "-//IETF//DTD HTML 2.0//",
    "-//IETF//DTD HTML 2.1E//",
    "-//IETF//DTD HTML 3.0//",
    "-//IETF//DTD HTML 3.2 Final//",
    "-//IETF//DTD HTML 3.2//",
    "-//IETF//DTD HTML 3//",
    "-//IETF//DTD HTML Level 0//",
    "-//IETF//DTD HTML Level 1//",
    "-//IETF//DTD HTML Level 2//",
    "-//IETF//DTD HTML Level 3//",
    "-//IETF//DTD HTML Strict Level 0//",
    "-//IETF//DTD HTML Strict Level 1//",
    "-//IETF//DTD HTML Strict Level 2//",
    "-//IETF//DTD HTML Strict Level 3//",
    "-//IETF//DTD HTML Strict//",
    "-//IETF//DTD HTML//",
    "-//Metrius//DTD Metrius Presentational//",
    "-//Microsoft//DTD Internet Explorer 2.0 HTML Strict//",
    "-//Microsoft//DTD Internet Explorer 2.0 HTML//",
    "-//Microsoft//DTD Internet Explorer 2.0 Tables//",
    "-//Microsoft//DTD Internet Explorer 3.0 HTML Strict//",
    "-//Microsoft//DTD Internet Explorer 3.0 HTML//",
    "-//Microsoft//DTD Internet Explorer 3.0 Tables//",
    "-//Netscape Comm. Corp.//DTD HTML//",
    "-//Netscape Comm. Corp.//DTD Strict HTML//",
    "-//O'Reilly and Associates//DTD HTML 2.0//",
    "-//O'Reilly and Associates//DTD HTML Extended 1.0//",
    "-//O'Reilly and Associates//DTD HTML Extended Relaxed 1.0//",
    "-//SQ//DTD HTML 2.0 HoTMetaL + extensions//",
    "-//SoftQuad Software//DTD HoTMetaL PRO 6.0::19990601::extensions to HTML 4.0//",
    "-//SoftQuad//DTD HoTMetaL PRO 4.0::19971010::extensions to HTML 4.0//",
    "-//Spyglass//DTD HTML 2.0 Extended//",
    "-//Sun Microsystems Corp.//DTD HotJava HTML//",
    "-//Sun Microsystems Corp.//DTD HotJava Strict HTML//",
    "-//W3C//DTD HTML 3 1995-03-24//",
    "-//W3C//DTD HTML 3.2 Draft//",
    "-//W3C//DTD HTML 3.2 Final//",
    "-//W3C//DTD HTML 3.2//",
    "-//W3C//DTD HTML 3.2S Draft//",
    "-//W3C//DTD HTML 4.0 Frameset//",
    "-//W3C//DTD HTML 4.0 Transitional//",
    "-//W3C//DTD HTML Experimental 19960712//",
    "-//W3C//DTD HTML Experimental 970421//",
    "-//W3C//DTD W3 HTML//",
    "-//W3O//DTD W3 HTML 3.0//",
    "-//WebTechs//DTD Mozilla HTML 2.0//",
    "-//WebTechs//DTD Mozilla HTML//",
};

const svg_tag_names = std.StaticStringMap([]const u8).initComptime(.{
    .{ "altglyph", "altGlyph" },
    .{ "altglyphdef", "altGlyphDef" },
    .{ "altglyphitem", "altGlyphItem" },
    .{ "animatecolor", "animateColor" },
    .{ "animatemotion", "animateMotion" },
    .{ "animatetransform", "animateTransform" },
    .{ "clippath", "clipPath" },
    .{ "feblend", "feBlend" },
    .{ "fecolormatrix", "feColorMatrix" },
    .{ "fecomponenttransfer", "feComponentTransfer" },
    .{ "fecomposite", "feComposite" },
    .{ "feconvolvematrix", "feConvolveMatrix" },
    .{ "fediffuselighting", "feDiffuseLighting" },
    .{ "fedisplacementmap", "feDisplacementMap" },
    .{ "fedistantlight", "feDistantLight" },
    .{ "fedropshadow", "feDropShadow" },
    .{ "feflood", "feFlood" },
    .{ "fefunca", "feFuncA" },
    .{ "fefuncb", "feFuncB" },
    .{ "fefuncg", "feFuncG" },
    .{ "fefuncr", "feFuncR" },
    .{ "fegaussianblur", "feGaussianBlur" },
    .{ "feimage", "feImage" },
    .{ "femerge", "feMerge" },
    .{ "femergenode", "feMergeNode" },
    .{ "femorphology", "feMorphology" },
    .{ "feoffset", "feOffset" },
    .{ "fepointlight", "fePointLight" },
    .{ "fespecularlighting", "feSpecularLighting" },
    .{ "fespotlight", "feSpotLight" },
    .{ "fetile", "feTile" },
    .{ "feturbulence", "feTurbulence" },
    .{ "foreignobject", "foreignObject" },
    .{ "glyphref", "glyphRef" },
    .{ "lineargradient", "linearGradient" },
    .{ "radialgradient", "radialGradient" },
    .{ "textpath", "textPath" },
});

fn svgTagName(name: []const u8) []const u8 {
    return svg_tag_names.get(name) orelse name;
}

const svg_attribute_names = std.StaticStringMap([]const u8).initComptime(.{
    .{ "attributename", "attributeName" },
    .{ "attributetype", "attributeType" },
    .{ "basefrequency", "baseFrequency" },
    .{ "baseprofile", "baseProfile" },
    .{ "calcmode", "calcMode" },
    .{ "clippathunits", "clipPathUnits" },
    .{ "diffuseconstant", "diffuseConstant" },
    .{ "edgemode", "edgeMode" },
    .{ "filterunits", "filterUnits" },
    .{ "glyphref", "glyphRef" },
    .{ "gradienttransform", "gradientTransform" },
    .{ "gradientunits", "gradientUnits" },
    .{ "kernelmatrix", "kernelMatrix" },
    .{ "kernelunitlength", "kernelUnitLength" },
    .{ "keypoints", "keyPoints" },
    .{ "keysplines", "keySplines" },
    .{ "keytimes", "keyTimes" },
    .{ "lengthadjust", "lengthAdjust" },
    .{ "limitingconeangle", "limitingConeAngle" },
    .{ "markerheight", "markerHeight" },
    .{ "markerunits", "markerUnits" },
    .{ "markerwidth", "markerWidth" },
    .{ "maskcontentunits", "maskContentUnits" },
    .{ "maskunits", "maskUnits" },
    .{ "numoctaves", "numOctaves" },
    .{ "pathlength", "pathLength" },
    .{ "patterncontentunits", "patternContentUnits" },
    .{ "patterntransform", "patternTransform" },
    .{ "patternunits", "patternUnits" },
    .{ "pointsatx", "pointsAtX" },
    .{ "pointsaty", "pointsAtY" },
    .{ "pointsatz", "pointsAtZ" },
    .{ "preservealpha", "preserveAlpha" },
    .{ "preserveaspectratio", "preserveAspectRatio" },
    .{ "primitiveunits", "primitiveUnits" },
    .{ "refx", "refX" },
    .{ "refy", "refY" },
    .{ "repeatcount", "repeatCount" },
    .{ "repeatdur", "repeatDur" },
    .{ "requiredextensions", "requiredExtensions" },
    .{ "requiredfeatures", "requiredFeatures" },
    .{ "specularconstant", "specularConstant" },
    .{ "specularexponent", "specularExponent" },
    .{ "spreadmethod", "spreadMethod" },
    .{ "startoffset", "startOffset" },
    .{ "stddeviation", "stdDeviation" },
    .{ "stitchtiles", "stitchTiles" },
    .{ "surfacescale", "surfaceScale" },
    .{ "systemlanguage", "systemLanguage" },
    .{ "tablevalues", "tableValues" },
    .{ "targetx", "targetX" },
    .{ "targety", "targetY" },
    .{ "textlength", "textLength" },
    .{ "viewbox", "viewBox" },
    .{ "viewtarget", "viewTarget" },
    .{ "xchannelselector", "xChannelSelector" },
    .{ "ychannelselector", "yChannelSelector" },
    .{ "zoomandpan", "zoomAndPan" },
});

fn svgAttributeName(name: []const u8) []const u8 {
    return svg_attribute_names.get(name) orelse name;
}

const ForeignAttribute = struct { local: []const u8, ns: dom.AttributeNamespace };

fn foreignAttribute(name: []const u8) ?ForeignAttribute {
    const table = [_]struct { []const u8, ForeignAttribute }{
        .{ "xlink:actuate", .{ .local = "actuate", .ns = .xlink } },
        .{ "xlink:arcrole", .{ .local = "arcrole", .ns = .xlink } },
        .{ "xlink:href", .{ .local = "href", .ns = .xlink } },
        .{ "xlink:role", .{ .local = "role", .ns = .xlink } },
        .{ "xlink:show", .{ .local = "show", .ns = .xlink } },
        .{ "xlink:title", .{ .local = "title", .ns = .xlink } },
        .{ "xlink:type", .{ .local = "type", .ns = .xlink } },
        .{ "xml:lang", .{ .local = "lang", .ns = .xml } },
        .{ "xml:space", .{ .local = "space", .ns = .xml } },
        .{ "xmlns", .{ .local = "xmlns", .ns = .xmlns } },
        .{ "xmlns:xlink", .{ .local = "xlink", .ns = .xmlns } },
    };
    for (table) |entry| if (std.mem.eql(u8, entry[0], name)) return entry[1];
    return null;
}

test "parse basic document" {
    const gpa = std.testing.allocator;
    const doc = try parse(gpa, "<!DOCTYPE html><p>Hello<p>World", .{});
    defer doc.destroy();
    const body = doc.body().?;
    try std.testing.expect(body.first_child.?.isHtml(.p));
    try std.testing.expect(body.last_child.?.isHtml(.p));
}

test "a parsed tree is no deeper than 512" {
    const gpa = std.testing.allocator;
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(gpa);
    for (0..5000) |_| try html.appendSlice(gpa, "<div>");
    try html.appendSlice(gpa, "x");
    const doc = try parse(gpa, html.items, .{});
    defer doc.destroy();
    var deepest: usize = 0;
    var it: ?*Node = doc.root();
    while (it) |n| : (it = n.nextInTree(doc.root())) {
        var d: usize = 0;
        var x = n;
        while (x.parent) |up| : (x = up) d += 1;
        deepest = @max(deepest, d);
    }
    try std.testing.expect(deepest <= max_tree_depth + 1);
}

test "text with multi-byte characters before ASCII" {
    // (A code point takes up to 4 bytes: the ASCII after one mustn't run
    // past the room reserved for the text.)
    const gpa = std.testing.allocator;
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(gpa);
    for ([_]usize{ 1, 10, 100 }) |wide| {
        html.clearRetainingCapacity();
        try html.appendSlice(gpa, "<p>");
        for (0..wide) |_| try html.appendSlice(gpa, "\u{1F600}");
        for (0..400) |_| {
            try html.append(gpa, 'a');
            const parsed = try parseFragment(gpa, html.items, .{ .tag_name = "div" }, .{});
            defer parsed.document.destroy();
            const text = parsed.fragment.first_child.?.first_child.?.data.text.items;
            try std.testing.expectEqual(html.items.len - "<p>".len, text.len);
        }
    }
}
