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
const parser_insert = @import("parser_insert.zig");
const parser_modes = @import("parser_modes.zig");
const parser_body = @import("parser_body.zig");
const parser_table = @import("parser_table.zig");
const parser_foreign = @import("parser_foreign.zig");

pub const Options = struct {
    /// Treat `<?target data?>` as processing instructions (current spec).
    /// When false, they become bogus comments (pre-2026 behavior).
    processing_instructions: bool = true,
    /// Whether scripting is enabled for the purposes of parsing `<noscript>`.
    scripting: bool = false,
};

const FragmentContext = struct {
    tag_name: []const u8,
    namespace: Namespace = .html,
};

/// Parses a complete HTML document.
pub fn parse(gpa: Allocator, html: []const u8, options: Options) !*Document {
    const doc = try Document.create(gpa);
    errdefer doc.destroy();
    const input = try tokenizer.preprocess(gpa, html);
    defer input.deinit(gpa);
    var p = Parser.init(gpa, doc, input.text, options);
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
    defer input.deinit(gpa);
    var p = Parser.init(gpa, doc, input.text, options);
    defer p.deinit();

    var lower_buf: [64]u8 = undefined;
    const ctx_tag = Tag.fromName(std.ascii.lowerString(lower_buf[0..@min(context.tag_name.len, lower_buf.len)], context.tag_name[0..@min(context.tag_name.len, lower_buf.len)]));
    const ctx = try doc.createElement(ctx_tag, context.namespace, context.tag_name);
    if (ctx_tag == .template and context.namespace == .html) ctx.data.element.template_contents = try doc.createFragment();
    p.context = ctx;

    if (context.namespace == .html) {
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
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

pub const InsertionMode = enum {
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

pub const Attribute = tokenizer.Attribute;

pub const TagToken = struct {
    tag: Tag,
    name: []const u8,
    attributes: []const Attribute = &.{},
    self_closing: bool = false,

    pub fn getAttribute(t: TagToken, name: []const u8) ?[]const u8 {
        for (t.attributes) |a| if (std.mem.eql(u8, a.name, name)) return a.value;
        return null;
    }

    pub fn synth(tag: Tag) TagToken {
        return .{ .tag = tag, .name = @tagName(tag) };
    }
};

pub const Token = union(enum) {
    doctype: RawToken.Doctype,
    start: TagToken,
    end: TagToken,
    comment: []const u8,
    pi: struct { target: []const u8, data: []const u8 },
    char: u21,
    eof,

    pub fn isWhitespaceChar(t: Token) bool {
        return switch (t) {
            .char => |c| c == '\t' or c == '\n' or c == 0x0C or c == '\r' or c == ' ',
            else => false,
        };
    }
};

pub const Location = struct {
    parent: *Node,
    before: ?*Node = null,
};

const Scope = enum { default, list_item, button, table };

/// The deepest a parsed tree gets (Blink's kMaximumHTMLParserDOMTreeDepth).
pub const max_tree_depth = 512;

pub const Parser = struct {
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
    done: bool = false,

    // Fragment parsing.
    context: ?*Node = null,
    fragment_root: ?*Node = null,
    fragment: ?*Node = null,

    /// select elements whose selectedcontent elements need updating once
    /// parsing finishes (stands in for queued microtasks).
    pending_select_updates: std.ArrayList(*Node) = .empty,

    fn init(gpa: Allocator, doc: *Document, input: []const u8, options: Options) Parser {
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
                .initial, .before_html, .before_head, .in_head, .in_head_noscript, .after_head, .text, .in_table, .in_column_group, .in_table_body, .in_row, .in_template, .after_body, .in_frameset, .after_frameset, .after_after_body, .after_after_frameset => false,
            };
            if (run_mode and !p.tok.allow_cdata) {
                var text = p.tok.takeTextRun();
                if (p.skip_next_lf and text.len > 0) {
                    p.skip_next_lf = false;
                    if (text[0] == '\n') text = text[1..];
                }
                if (text.len > 0) {
                    if (p.mode == .in_table_text) try p.appendTableText(text) else try p.insertBodyText(text);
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
        while (p.open.items.len > 0) try p.popNode();
        for (p.pending_select_updates.items) |select| try p.updateSelectedContents(select);
    }

    // ------------------------------------------------------------------
    // Stack helpers

    pub fn currentNode(p: *Parser) *Node {
        return p.open.items[p.open.items.len - 1];
    }

    pub fn adjustedCurrentNode(p: *Parser) ?*Node {
        if (p.open.items.len == 0) return null;
        if (p.context != null and p.open.items.len == 1) return p.context;
        return p.currentNode();
    }

    pub fn currentIs(p: *Parser, tag: Tag) bool {
        return p.open.items.len > 0 and p.currentNode().isHtml(tag);
    }

    pub fn popNode(p: *Parser) Allocator.Error!void {
        const n = p.open.pop().?;
        if (n.isHtml(.option)) try p.updateSelectedContentsForOption(n);
    }

    pub fn popUntilTag(p: *Parser, tag: Tag) Allocator.Error!void {
        while (p.open.items.len > 0) {
            const n = p.currentNode();
            try p.popNode();
            if (n.isHtml(tag)) return;
        }
    }

    pub fn popUntilHeading(p: *Parser) Allocator.Error!void {
        while (p.open.items.len > 0) {
            const n = p.currentNode();
            try p.popNode();
            if (n.data == .element and n.data.element.namespace == .html and n.data.element.tag.isHeading()) return;
        }
    }

    pub fn popUntilNode(p: *Parser, node: *Node) Allocator.Error!void {
        while (p.open.items.len > 0) {
            const n = p.currentNode();
            try p.popNode();
            if (n == node) return;
        }
    }

    pub fn stackIndexOf(p: *Parser, node: *Node) ?usize {
        var i = p.open.items.len;
        while (i > 0) {
            i -= 1;
            if (p.open.items[i] == node) return i;
        }
        return null;
    }

    pub fn removeFromStack(p: *Parser, node: *Node) void {
        if (p.stackIndexOf(node)) |i| _ = p.open.orderedRemove(i);
    }

    pub fn hasTemplateOnStack(p: *Parser) bool {
        for (p.open.items) |n| if (n.isHtml(.template)) return true;
        return false;
    }

    fn stackHasOnlyAllowedAtEnd(p: *Parser) bool {
        for (p.open.items) |n| {
            const e = &n.data.element;
            if (e.namespace != .html) return false;
            // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
            switch (e.tag) {
                .dd, .dt, .li, .optgroup, .option, .p, .rb, .rp, .rt, .rtc, .tbody, .td, .tfoot, .th, .thead, .tr, .body, .html => {},
                else => return false,
            }
        }
        return true;
    }

    fn isScopeBoundary(n: *Node, scope: Scope) bool {
        const e = &n.data.element;
        switch (e.namespace) {
            .html => {
                switch (scope) {
                    .table => return e.tag == .html or e.tag == .table or e.tag == .template,
                    .default, .list_item, .button => {},
                }
                // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
                switch (e.tag) {
                    .applet, .caption, .html, .table, .td, .th, .marquee, .object, .select, .template => return true,
                    .ol, .ul => return scope == .list_item,
                    .button => return scope == .button,
                    else => return false,
                }
            },
            // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
            .mathml => return scope != .table and switch (e.tag) {
                .mi, .mo, .mn, .ms, .mtext, .annotation_xml => true,
                else => false,
            },
            // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
            .svg => return scope != .table and switch (e.tag) {
                .foreignobject, .desc, .title => true,
                else => false,
            },
        }
    }

    pub fn hasInScope(p: *Parser, tag: Tag, scope: Scope) bool {
        var i = p.open.items.len;
        while (i > 0) {
            i -= 1;
            const n = p.open.items[i];
            if (n.isHtml(tag)) return true;
            if (isScopeBoundary(n, scope)) return false;
        }
        return false;
    }

    pub fn hasNodeInScope(p: *Parser, node: *Node, scope: Scope) bool {
        var i = p.open.items.len;
        while (i > 0) {
            i -= 1;
            const n = p.open.items[i];
            if (n == node) return true;
            if (isScopeBoundary(n, scope)) return false;
        }
        return false;
    }

    pub fn hasHeadingInScope(p: *Parser) bool {
        var i = p.open.items.len;
        while (i > 0) {
            i -= 1;
            const n = p.open.items[i];
            if (n.data.element.namespace == .html and n.data.element.tag.isHeading()) return true;
            if (isScopeBoundary(n, .default)) return false;
        }
        return false;
    }

    pub fn isSpecial(n: *Node) bool {
        const e = &n.data.element;
        return switch (e.namespace) {
            // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
            .html => switch (e.tag) {
                .address, .applet, .area, .article, .aside, .base, .basefont, .bgsound, .blockquote, .body, .br, .button, .caption, .center, .col, .colgroup, .dd, .details, .dir, .div, .dl, .dt, .embed, .fieldset, .figcaption, .figure, .footer, .form, .frame, .frameset, .h1, .h2, .h3, .h4, .h5, .h6, .head, .header, .hgroup, .hr, .html, .iframe, .img, .input, .keygen, .li, .link, .listing, .main, .marquee, .menu, .meta, .nav, .noembed, .noframes, .noscript, .object, .ol, .p, .param, .plaintext, .pre, .script, .search, .section, .select, .source, .style, .summary, .table, .tbody, .td, .template, .textarea, .tfoot, .th, .thead, .title, .tr, .track, .ul, .wbr, .xmp => true,
                else => false,
            },
            // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
            .mathml => switch (e.tag) {
                .mi, .mo, .mn, .ms, .mtext, .annotation_xml => true,
                else => false,
            },
            // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
            .svg => switch (e.tag) {
                .foreignobject, .desc, .title => true,
                else => false,
            },
        };
    }

    pub fn generateImpliedEndTags(p: *Parser, except: ?Tag) Allocator.Error!void {
        while (p.open.items.len > 0) {
            const n = p.currentNode();
            if (n.data.element.namespace != .html) return;
            const tag = n.data.element.tag;
            if (except != null and tag == except.?) return;
            // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
            switch (tag) {
                .dd, .dt, .li, .optgroup, .option, .p, .rb, .rp, .rt, .rtc => try p.popNode(),
                else => return,
            }
        }
    }

    pub fn generateImpliedEndTagsThoroughly(p: *Parser) Allocator.Error!void {
        while (p.open.items.len > 0) {
            const n = p.currentNode();
            if (n.data.element.namespace != .html) return;
            // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
            switch (n.data.element.tag) {
                .caption, .colgroup, .dd, .dt, .li, .optgroup, .option, .p, .rb, .rp, .rt, .rtc, .tbody, .td, .tfoot, .th, .thead, .tr => try p.popNode(),
                else => return,
            }
        }
    }

    pub fn closePElement(p: *Parser) Allocator.Error!void {
        try p.generateImpliedEndTags(.p);
        try p.popUntilTag(.p);
    }

    // ------------------------------------------------------------------
    // Active formatting elements

    pub fn activeIndexOf(p: *Parser, node: *Node) ?usize {
        var i = p.active.items.len;
        while (i > 0) {
            i -= 1;
            if (p.active.items[i] == node) return i;
        }
        return null;
    }

    pub fn pushActive(p: *Parser, node: *Node) Allocator.Error!void {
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

    pub fn insertMarker(p: *Parser) Allocator.Error!void {
        try p.active.append(p.gpa, null);
    }

    pub fn clearActiveToLastMarker(p: *Parser) void {
        while (p.active.pop()) |entry| {
            if (entry == null) return;
        }
    }

    pub fn reconstructActive(p: *Parser) Allocator.Error!void {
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
    pub fn cloneForToken(p: *Parser, node: *Node, _: *Node) Allocator.Error!*Node {
        const e = &node.data.element;
        const c = try p.doc.createElement(e.tag, e.namespace, e.local_name);
        try c.data.element.attributes.appendSlice(p.doc.allocator(), e.attributes.items);
        return c;
    }

    // Creating and inserting nodes, and select's selectedcontent (parser_insert.zig)
    pub const appropriatePlace = parser_insert.appropriatePlace;
    pub const adjusted = parser_insert.adjusted;
    pub const createElementForToken = parser_insert.createElementForToken;
    pub const insertElementAt = parser_insert.insertElementAt;
    pub const insertForeignElement = parser_insert.insertForeignElement;
    pub const insertHtmlElement = parser_insert.insertHtmlElement;
    const insertBodyText = parser_insert.insertBodyText;
    const insertRawText = parser_insert.insertRawText;
    const appendTableText = parser_insert.appendTableText;
    pub const insertCharacter = parser_insert.insertCharacter;
    pub const insertText = parser_insert.insertText;
    pub const insertComment = parser_insert.insertComment;
    pub const insertProcessingInstruction = parser_insert.insertProcessingInstruction;
    pub const isConnected = parser_insert.isConnected;
    pub const insertNode = parser_insert.insertNode;
    pub const removeNode = parser_insert.removeNode;
    pub const appendChildMoving = parser_insert.appendChildMoving;
    pub const updateOptionNearestSelect = parser_insert.updateOptionNearestSelect;
    pub const updateSelectedContentsForOption = parser_insert.updateSelectedContentsForOption;
    pub const updateSelectedContents = parser_insert.updateSelectedContents;
    pub const updateSelectedContent = parser_insert.updateSelectedContent;

    // ------------------------------------------------------------------
    // Tree construction dispatcher

    fn dispatch(p: *Parser, t: Token) Allocator.Error!void {
        const acn = p.adjustedCurrentNode() orelse return p.processInMode(p.mode, t);
        const e = &acn.data.element;
        if (e.namespace == .html) return p.processInMode(p.mode, t);
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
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

    pub fn isHtmlIntegrationPoint(n: *Node) bool {
        const e = &n.data.element;
        return switch (e.namespace) {
            .mathml => e.tag == .annotation_xml and e.html_integration_point,
            .svg => e.tag == .foreignobject or e.tag == .desc or e.tag == .title,
            .html => false,
        };
    }

    pub fn reprocess(p: *Parser, t: Token) Allocator.Error!void {
        return p.dispatch(t);
    }

    pub fn processInMode(p: *Parser, mode: InsertionMode, t: Token) Allocator.Error!void {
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

    pub fn resetInsertionMode(p: *Parser) void {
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
                // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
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

    // The other insertion modes (parser_modes.zig)
    const initial = parser_modes.initial;
    const beforeHtml = parser_modes.beforeHtml;
    const beforeHead = parser_modes.beforeHead;
    pub const inHead = parser_modes.inHead;
    const inHeadNoscript = parser_modes.inHeadNoscript;
    const afterHead = parser_modes.afterHead;
    pub const genericTextElement = parser_modes.genericTextElement;
    const textMode = parser_modes.textMode;
    pub const switchTemplateMode = parser_modes.switchTemplateMode;
    pub const inTemplate = parser_modes.inTemplate;
    const afterBody = parser_modes.afterBody;
    const inFrameset = parser_modes.inFrameset;
    const afterFrameset = parser_modes.afterFrameset;
    const afterAfterBody = parser_modes.afterAfterBody;
    const afterAfterFrameset = parser_modes.afterAfterFrameset;

    // The "in body" insertion mode (parser_body.zig)
    pub const inBody = parser_body.inBody;
    pub const inBodyStart = parser_body.inBodyStart;
    pub const inBodyStartPhrasing = parser_body.inBodyStartPhrasing;
    pub const inBodyStartRest = parser_body.inBodyStartRest;
    pub const inBodyEnd = parser_body.inBodyEnd;
    pub const anyOtherEndTag = parser_body.anyOtherEndTag;
    pub const generateImpliedEndTagsExceptName = parser_body.generateImpliedEndTagsExceptName;
    pub const adoptionAgency = parser_body.adoptionAgency;

    // The table insertion modes (parser_table.zig)
    pub const clearStackBackTo = parser_table.clearStackBackTo;
    pub const inTable = parser_table.inTable;
    const inTableText = parser_table.inTableText;
    const inCaption = parser_table.inCaption;
    const inColumnGroup = parser_table.inColumnGroup;
    const inTableBody = parser_table.inTableBody;
    const inRow = parser_table.inRow;
    pub const closeCell = parser_table.closeCell;
    const inCell = parser_table.inCell;

    // Foreign content (parser_foreign.zig)
    const processForeign = parser_foreign.processForeign;
    pub const popForeignUntilHtmlOrIntegration = parser_foreign.popForeignUntilHtmlOrIntegration;
};
