//! HTML tree construction: the insertion modes other than "in body" and the
//! table modes (13.2.6.4), and the doctype's quirks mode.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const tokenizer = @import("tokenizer.zig");
const RawToken = tokenizer.Token;
const parser = @import("parser.zig");
const Parser = parser.Parser;
const InsertionMode = parser.InsertionMode;
const TagToken = parser.TagToken;
const Token = parser.Token;

pub fn initial(p: *Parser, t: Token) Allocator.Error!void {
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

pub fn beforeHtml(p: *Parser, t: Token) Allocator.Error!void {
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
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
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

pub fn beforeHead(p: *Parser, t: Token) Allocator.Error!void {
    switch (t) {
        .char => if (t.isWhitespaceChar()) return,
        .comment => |c| return p.insertComment(c, null),
        .pi => |pi| return p.insertProcessingInstruction(pi.target, pi.data, null),
        .doctype => return,
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .start => |s| switch (s.tag) {
            .html => return p.inBody(t),
            .head => {
                p.head = try p.insertHtmlElement(s);
                p.mode = .in_head;
                return;
            },
            else => {},
        },
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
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

pub fn inHead(p: *Parser, t: Token) Allocator.Error!void {
    switch (t) {
        .char => |c| if (t.isWhitespaceChar()) return p.insertCharacter(c),
        .comment => |c| return p.insertComment(c, null),
        .pi => |pi| return p.insertProcessingInstruction(pi.target, pi.data, null),
        .doctype => return,
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .start => |s| switch (s.tag) {
            .html => return p.inBody(t),
            .base, .basefont, .bgsound, .link, .meta => {
                _ = try p.insertHtmlElement(s);
                try p.popNode();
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
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .end => |e| switch (e.tag) {
            .head => {
                try p.popNode();
                p.mode = .after_head;
                return;
            },
            .body, .html, .br => {},
            .template => {
                if (!p.hasTemplateOnStack()) return;
                try p.generateImpliedEndTagsThoroughly();
                try p.popUntilTag(.template);
                p.clearActiveToLastMarker();
                _ = p.template_modes.pop();
                p.resetInsertionMode();
                return;
            },
            else => return,
        },
        else => {},
    }
    try p.popNode();
    p.mode = .after_head;
    try p.reprocess(t);
}

pub fn inHeadNoscript(p: *Parser, t: Token) Allocator.Error!void {
    switch (t) {
        .doctype => return,
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .start => |s| switch (s.tag) {
            .html => return p.inBody(t),
            .basefont, .bgsound, .link, .meta, .noframes, .style => return p.inHead(t),
            .head, .noscript => return,
            else => {},
        },
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .end => |e| switch (e.tag) {
            .noscript => {
                try p.popNode();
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
    try p.popNode();
    p.mode = .in_head;
    try p.reprocess(t);
}

pub fn afterHead(p: *Parser, t: Token) Allocator.Error!void {
    switch (t) {
        .char => |c| if (t.isWhitespaceChar()) return p.insertCharacter(c),
        .comment => |c| return p.insertComment(c, null),
        .pi => |pi| return p.insertProcessingInstruction(pi.target, pi.data, null),
        .doctype => return,
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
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
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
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

pub fn genericTextElement(p: *Parser, s: TagToken, state: tokenizer.State) Allocator.Error!void {
    _ = try p.insertHtmlElement(s);
    p.tok.state = state;
    p.original_mode = p.mode;
    p.mode = .text;
}

pub fn textMode(p: *Parser, t: Token) Allocator.Error!void {
    switch (t) {
        .char => |c| try p.insertCharacter(c),
        .eof => {
            try p.popNode();
            p.mode = p.original_mode;
            try p.reprocess(t);
        },
        .end => {
            try p.popNode();
            p.mode = p.original_mode;
        },
        else => {},
    }
}

pub fn switchTemplateMode(p: *Parser, mode: InsertionMode, t: Token) Allocator.Error!void {
    _ = p.template_modes.pop();
    try p.template_modes.append(p.gpa, mode);
    p.mode = mode;
    try p.reprocess(t);
}

pub fn inTemplate(p: *Parser, t: Token) Allocator.Error!void {
    switch (t) {
        .char, .comment, .pi, .doctype => try p.inBody(t),
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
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
            try p.popUntilTag(.template);
            p.clearActiveToLastMarker();
            _ = p.template_modes.pop();
            p.resetInsertionMode();
            try p.reprocess(t);
        },
    }
}

pub fn afterBody(p: *Parser, t: Token) Allocator.Error!void {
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

pub fn inFrameset(p: *Parser, t: Token) Allocator.Error!void {
    switch (t) {
        .char => |c| if (t.isWhitespaceChar()) try p.insertCharacter(c),
        .comment => |c| try p.insertComment(c, null),
        .pi => |pi| try p.insertProcessingInstruction(pi.target, pi.data, null),
        .doctype => {},
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .start => |s| switch (s.tag) {
            .html => try p.inBody(t),
            .frameset => _ = try p.insertHtmlElement(s),
            .frame => {
                _ = try p.insertHtmlElement(s);
                try p.popNode();
            },
            .noframes => try p.inHead(t),
            else => {},
        },
        .end => |e| if (e.tag == .frameset) {
            if (p.currentNode() == p.open.items[0]) return;
            try p.popNode();
            if (p.context == null and !p.currentIs(.frameset)) p.mode = .after_frameset;
        },
        .eof => p.done = true,
    }
}

pub fn afterFrameset(p: *Parser, t: Token) Allocator.Error!void {
    switch (t) {
        .char => |c| if (t.isWhitespaceChar()) try p.insertCharacter(c),
        .comment => |c| try p.insertComment(c, null),
        .pi => |pi| try p.insertProcessingInstruction(pi.target, pi.data, null),
        .doctype => {},
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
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

pub fn afterAfterBody(p: *Parser, t: Token) Allocator.Error!void {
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

pub fn afterAfterFrameset(p: *Parser, t: Token) Allocator.Error!void {
    switch (t) {
        .comment => |c| try p.insertComment(c, .{ .parent = p.doc.root() }),
        .pi => |pi| try p.insertProcessingInstruction(pi.target, pi.data, .{ .parent = p.doc.root() }),
        .doctype => try p.inBody(t),
        .char => if (t.isWhitespaceChar()) try p.inBody(t),
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .start => |s| switch (s.tag) {
            .html => try p.inBody(t),
            .noframes => try p.inHead(t),
            else => {},
        },
        .eof => p.done = true,
        else => {},
    }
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
