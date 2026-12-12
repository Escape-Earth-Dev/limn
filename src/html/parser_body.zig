//! HTML tree construction: the "in body" insertion mode (13.2.6.4.7), with the
//! adoption agency algorithm.

const std = @import("std");
const Allocator = std.mem.Allocator;
const parser = @import("parser.zig");
const Parser = parser.Parser;
const TagToken = parser.TagToken;
const Token = parser.Token;
const isSpecial = Parser.isSpecial;

pub fn inBody(p: *Parser, t: Token) Allocator.Error!void {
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

pub fn inBodyStart(p: *Parser, s: TagToken, t: Token) Allocator.Error!void {
    const a = p.doc.allocator();
    // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the "in body" rules name, the rest go on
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
            while (p.open.items.len > 1) try p.popNode();
            _ = try p.insertHtmlElement(s);
            p.mode = .in_frameset;
        },
        .address, .article, .aside, .blockquote, .center, .details, .dialog, .dir, .div, .dl, .fieldset, .figcaption, .figure, .footer, .header, .hgroup, .main, .menu, .nav, .ol, .p, .search, .section, .summary, .ul => {
            if (p.hasInScope(.p, .button)) try p.closePElement();
            _ = try p.insertHtmlElement(s);
        },
        .h1, .h2, .h3, .h4, .h5, .h6 => {
            if (p.hasInScope(.p, .button)) try p.closePElement();
            const cur = p.currentNode().data.element;
            if (cur.namespace == .html and cur.tag.isHeading()) try p.popNode();
            _ = try p.insertHtmlElement(s);
        },
        .pre, .listing => {
            if (p.hasInScope(.p, .button)) try p.closePElement();
            _ = try p.insertHtmlElement(s);
            p.skip_next_lf = true;
            p.frameset_ok = false;
        },
        .form => {
            if (p.form != null and !p.hasTemplateOnStack()) return;
            if (p.hasInScope(.p, .button)) try p.closePElement();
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
                    try p.generateImpliedEndTags(.li);
                    try p.popUntilTag(.li);
                    break;
                }
                if (isSpecial(node) and !node.isHtml(.address) and !node.isHtml(.div) and !node.isHtml(.p)) break;
            }
            if (p.hasInScope(.p, .button)) try p.closePElement();
            _ = try p.insertHtmlElement(s);
        },
        .dd, .dt => {
            p.frameset_ok = false;
            var i = p.open.items.len;
            while (i > 0) {
                i -= 1;
                const node = p.open.items[i];
                if (node.isHtml(.dd)) {
                    try p.generateImpliedEndTags(.dd);
                    try p.popUntilTag(.dd);
                    break;
                }
                if (node.isHtml(.dt)) {
                    try p.generateImpliedEndTags(.dt);
                    try p.popUntilTag(.dt);
                    break;
                }
                if (isSpecial(node) and !node.isHtml(.address) and !node.isHtml(.div) and !node.isHtml(.p)) break;
            }
            if (p.hasInScope(.p, .button)) try p.closePElement();
            _ = try p.insertHtmlElement(s);
        },
        .plaintext => {
            if (p.hasInScope(.p, .button)) try p.closePElement();
            _ = try p.insertHtmlElement(s);
            p.tok.state = .plaintext;
        },
        else => try p.inBodyStartPhrasing(s),
    }
}

/// inBodyStart(), continued: buttons, links and formatting elements,
/// tables and void elements.
pub fn inBodyStartPhrasing(p: *Parser, s: TagToken) Allocator.Error!void {
    // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the "in body" rules name, the rest go on
    switch (s.tag) {
        .button => {
            if (p.hasInScope(.button, .default)) {
                try p.generateImpliedEndTags(null);
                try p.popUntilTag(.button);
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
            if (p.doc.mode != .quirks and p.hasInScope(.p, .button)) try p.closePElement();
            _ = try p.insertHtmlElement(s);
            p.frameset_ok = false;
            p.mode = .in_table;
        },
        .area, .br, .embed, .img, .keygen, .wbr => {
            try p.reconstructActive();
            _ = try p.insertHtmlElement(s);
            try p.popNode();
            p.frameset_ok = false;
        },
        .input => {
            if (p.context) |ctx| if (ctx.isHtml(.select)) return;
            if (p.hasInScope(.select, .default)) try p.popUntilTag(.select);
            try p.reconstructActive();
            _ = try p.insertHtmlElement(s);
            try p.popNode();
            const ty = s.getAttribute("type");
            if (ty == null or !std.ascii.eqlIgnoreCase(ty.?, "hidden")) p.frameset_ok = false;
        },
        .param, .source, .track => {
            _ = try p.insertHtmlElement(s);
            try p.popNode();
        },
        .hr => {
            if (p.hasInScope(.p, .button)) try p.closePElement();
            if (p.hasInScope(.select, .default)) try p.generateImpliedEndTags(null);
            _ = try p.insertHtmlElement(s);
            try p.popNode();
            p.frameset_ok = false;
        },
        else => try p.inBodyStartRest(s),
    }
}

/// inBodyStart(), continued: raw text, form controls, ruby, foreign
/// content and any other element.
pub fn inBodyStartRest(p: *Parser, s: TagToken) Allocator.Error!void {
    // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: any other tag is an ordinary element
    switch (s.tag) {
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
            if (p.hasInScope(.p, .button)) try p.closePElement();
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
                try p.popUntilTag(.select);
            } else {
                try p.reconstructActive();
                _ = try p.insertHtmlElement(s);
                p.frameset_ok = false;
            }
        },
        .option => {
            if (p.hasInScope(.select, .default)) {
                try p.generateImpliedEndTags(.optgroup);
            } else if (p.currentIs(.option)) {
                try p.popNode();
            }
            try p.reconstructActive();
            _ = try p.insertHtmlElement(s);
        },
        .optgroup => {
            if (p.hasInScope(.select, .default)) {
                try p.generateImpliedEndTags(null);
            } else if (p.currentIs(.option)) {
                try p.popNode();
            }
            try p.reconstructActive();
            _ = try p.insertHtmlElement(s);
        },
        .rb, .rtc => {
            if (p.hasInScope(.ruby, .default)) try p.generateImpliedEndTags(null);
            _ = try p.insertHtmlElement(s);
        },
        .rp, .rt => {
            if (p.hasInScope(.ruby, .default)) try p.generateImpliedEndTags(.rtc);
            _ = try p.insertHtmlElement(s);
        },
        .math => {
            try p.reconstructActive();
            _ = try p.insertForeignElement(s, .mathml);
            if (s.self_closing) try p.popNode();
        },
        .svg => {
            try p.reconstructActive();
            _ = try p.insertForeignElement(s, .svg);
            if (s.self_closing) try p.popNode();
        },
        .caption, .col, .colgroup, .frame, .head, .tbody, .td, .tfoot, .th, .thead, .tr => {},
        else => {
            try p.reconstructActive();
            _ = try p.insertHtmlElement(s);
        },
    }
}

pub fn inBodyEnd(p: *Parser, e: TagToken, t: Token) Allocator.Error!void {
    // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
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
            try p.generateImpliedEndTags(null);
            try p.popUntilTag(e.tag);
        },
        .form => {
            if (!p.hasTemplateOnStack()) {
                const node = p.form;
                p.form = null;
                if (node == null or !p.hasNodeInScope(node.?, .default)) return;
                try p.generateImpliedEndTags(null);
                p.removeFromStack(node.?);
            } else {
                if (!p.hasInScope(.form, .default)) return;
                try p.generateImpliedEndTags(null);
                try p.popUntilTag(.form);
            }
        },
        .p => {
            if (!p.hasInScope(.p, .button)) _ = try p.insertHtmlElement(TagToken.synth(.p));
            try p.closePElement();
        },
        .li => {
            if (!p.hasInScope(.li, .list_item)) return;
            try p.generateImpliedEndTags(.li);
            try p.popUntilTag(.li);
        },
        .dd, .dt => {
            if (!p.hasInScope(e.tag, .default)) return;
            try p.generateImpliedEndTags(e.tag);
            try p.popUntilTag(e.tag);
        },
        .h1, .h2, .h3, .h4, .h5, .h6 => {
            if (!p.hasHeadingInScope()) return;
            try p.generateImpliedEndTags(null);
            try p.popUntilHeading();
        },
        .a, .b, .big, .code, .em, .font, .i, .nobr, .s, .small, .strike, .strong, .tt, .u => try p.adoptionAgency(e),
        .applet, .marquee, .object => {
            if (!p.hasInScope(e.tag, .default)) return;
            try p.generateImpliedEndTags(null);
            try p.popUntilTag(e.tag);
            p.clearActiveToLastMarker();
        },
        .br => {
            try p.inBodyStart(.{ .tag = .br, .name = "br" }, .{ .start = .{ .tag = .br, .name = "br" } });
        },
        else => try p.anyOtherEndTag(e),
    }
}

pub fn anyOtherEndTag(p: *Parser, e: TagToken) Allocator.Error!void {
    var i = p.open.items.len;
    while (i > 0) {
        i -= 1;
        const node = p.open.items[i];
        const ne = &node.data.element;
        if (ne.namespace == .html and std.mem.eql(u8, ne.local_name, e.name)) {
            try p.generateImpliedEndTagsExceptName(e.name);
            try p.popUntilNode(node);
            return;
        }
        if (isSpecial(node)) return;
    }
}

pub fn generateImpliedEndTagsExceptName(p: *Parser, name: []const u8) Allocator.Error!void {
    while (p.open.items.len > 0) {
        const n = p.currentNode();
        const e = &n.data.element;
        if (e.namespace != .html) return;
        if (std.mem.eql(u8, e.local_name, name)) return;
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        switch (e.tag) {
            .dd, .dt, .li, .optgroup, .option, .p, .rb, .rp, .rt, .rtc => try p.popNode(),
            else => return,
        }
    }
}

pub fn adoptionAgency(p: *Parser, t: TagToken) Allocator.Error!void {
    const subject = t.name;
    {
        const cur = p.currentNode();
        const ce = &cur.data.element;
        if (ce.namespace == .html and std.mem.eql(u8, ce.local_name, subject) and p.activeIndexOf(cur) == null) {
            try p.popNode();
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
        if (fe_index == null) return try p.anyOtherEndTag(t);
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
            try p.popUntilNode(fe);
            if (p.activeIndexOf(fe)) |idx| _ = p.active.orderedRemove(idx);
            return;
        }
        const furthest = p.open.items[furthest_index.?];
        const common = p.open.items[fe_stack - 1];
        var bookmark = fe_index.?;
        var node_index = furthest_index.?;
        var last_node = furthest;
        var inner: usize = 0;
        inner_loop: while (true) {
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
                continue :inner_loop;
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
