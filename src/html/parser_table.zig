//! HTML tree construction: the table insertion modes (13.2.6.4.9 to 13.2.6.4.15).

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Tag = dom.Tag;
const parser = @import("parser.zig");
const Parser = parser.Parser;
const TagToken = parser.TagToken;
const Token = parser.Token;

pub fn clearStackBackTo(p: *Parser, comptime tags: []const Tag) Allocator.Error!void {
    while (p.open.items.len > 0) {
        const n = p.currentNode();
        inline for (tags) |tag| if (n.isHtml(tag)) return;
        if (n.isHtml(.html)) return;
        try p.popNode();
    }
}

pub fn inTable(p: *Parser, t: Token) Allocator.Error!void {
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
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .start => |s| switch (s.tag) {
            .caption => {
                try p.clearStackBackTo(&.{ .table, .template });
                try p.insertMarker();
                _ = try p.insertHtmlElement(s);
                p.mode = .in_caption;
                return;
            },
            .colgroup => {
                try p.clearStackBackTo(&.{ .table, .template });
                _ = try p.insertHtmlElement(s);
                p.mode = .in_column_group;
                return;
            },
            .col => {
                try p.clearStackBackTo(&.{ .table, .template });
                _ = try p.insertHtmlElement(TagToken.synth(.colgroup));
                p.mode = .in_column_group;
                return p.reprocess(t);
            },
            .tbody, .tfoot, .thead => {
                try p.clearStackBackTo(&.{ .table, .template });
                _ = try p.insertHtmlElement(s);
                p.mode = .in_table_body;
                return;
            },
            .td, .th, .tr => {
                try p.clearStackBackTo(&.{ .table, .template });
                _ = try p.insertHtmlElement(TagToken.synth(.tbody));
                p.mode = .in_table_body;
                return p.reprocess(t);
            },
            .table => {
                if (!p.hasInScope(.table, .table)) return;
                try p.popUntilTag(.table);
                p.resetInsertionMode();
                return p.reprocess(t);
            },
            .style, .script, .template => return p.inHead(t),
            .input => {
                const ty = s.getAttribute("type");
                if (ty != null and std.ascii.eqlIgnoreCase(ty.?, "hidden")) {
                    _ = try p.insertHtmlElement(s);
                    try p.popNode();
                    return;
                }
            },
            .form => {
                if (p.form != null and !p.hasTemplateOnStack()) return;
                const el = try p.insertHtmlElement(s);
                if (!p.hasTemplateOnStack()) p.form = el;
                try p.popNode();
                return;
            },
            else => {},
        },
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .end => |e| switch (e.tag) {
            .table => {
                if (!p.hasInScope(.table, .table)) return;
                try p.popUntilTag(.table);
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

pub fn inTableText(p: *Parser, t: Token) Allocator.Error!void {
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

pub fn inCaption(p: *Parser, t: Token) Allocator.Error!void {
    switch (t) {
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .end => |e| switch (e.tag) {
            .caption => {
                if (!p.hasInScope(.caption, .table)) return;
                try p.generateImpliedEndTags(null);
                try p.popUntilTag(.caption);
                p.clearActiveToLastMarker();
                p.mode = .in_table;
                return;
            },
            .table => {
                if (!p.hasInScope(.caption, .table)) return;
                try p.generateImpliedEndTags(null);
                try p.popUntilTag(.caption);
                p.clearActiveToLastMarker();
                p.mode = .in_table;
                return p.reprocess(t);
            },
            .body, .col, .colgroup, .html, .tbody, .td, .tfoot, .th, .thead, .tr => return,
            else => {},
        },
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .start => |s| switch (s.tag) {
            .caption, .col, .colgroup, .tbody, .td, .tfoot, .th, .thead, .tr => {
                if (!p.hasInScope(.caption, .table)) return;
                try p.generateImpliedEndTags(null);
                try p.popUntilTag(.caption);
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

pub fn inColumnGroup(p: *Parser, t: Token) Allocator.Error!void {
    switch (t) {
        .char => |c| if (t.isWhitespaceChar()) return p.insertCharacter(c),
        .comment => |c| return p.insertComment(c, null),
        .pi => |pi| return p.insertProcessingInstruction(pi.target, pi.data, null),
        .doctype => return,
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .start => |s| switch (s.tag) {
            .html => return p.inBody(t),
            .col => {
                _ = try p.insertHtmlElement(s);
                try p.popNode();
                return;
            },
            .template => return p.inHead(t),
            else => {},
        },
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .end => |e| switch (e.tag) {
            .colgroup => {
                if (!p.currentIs(.colgroup)) return;
                try p.popNode();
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
    try p.popNode();
    p.mode = .in_table;
    try p.reprocess(t);
}

pub fn inTableBody(p: *Parser, t: Token) Allocator.Error!void {
    switch (t) {
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .start => |s| switch (s.tag) {
            .tr => {
                try p.clearStackBackTo(&.{ .tbody, .tfoot, .thead, .template });
                _ = try p.insertHtmlElement(s);
                p.mode = .in_row;
                return;
            },
            .th, .td => {
                try p.clearStackBackTo(&.{ .tbody, .tfoot, .thead, .template });
                _ = try p.insertHtmlElement(TagToken.synth(.tr));
                p.mode = .in_row;
                return p.reprocess(t);
            },
            .caption, .col, .colgroup, .tbody, .tfoot, .thead => {
                if (!p.hasInScope(.tbody, .table) and !p.hasInScope(.thead, .table) and !p.hasInScope(.tfoot, .table)) return;
                try p.clearStackBackTo(&.{ .tbody, .tfoot, .thead, .template });
                try p.popNode();
                p.mode = .in_table;
                return p.reprocess(t);
            },
            else => {},
        },
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .end => |e| switch (e.tag) {
            .tbody, .tfoot, .thead => {
                if (!p.hasInScope(e.tag, .table)) return;
                try p.clearStackBackTo(&.{ .tbody, .tfoot, .thead, .template });
                try p.popNode();
                p.mode = .in_table;
                return;
            },
            .table => {
                if (!p.hasInScope(.tbody, .table) and !p.hasInScope(.thead, .table) and !p.hasInScope(.tfoot, .table)) return;
                try p.clearStackBackTo(&.{ .tbody, .tfoot, .thead, .template });
                try p.popNode();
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

pub fn inRow(p: *Parser, t: Token) Allocator.Error!void {
    switch (t) {
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .start => |s| switch (s.tag) {
            .th, .td => {
                try p.clearStackBackTo(&.{ .tr, .template });
                _ = try p.insertHtmlElement(s);
                p.mode = .in_cell;
                try p.insertMarker();
                return;
            },
            .caption, .col, .colgroup, .tbody, .tfoot, .thead, .tr => {
                if (!p.hasInScope(.tr, .table)) return;
                try p.clearStackBackTo(&.{ .tr, .template });
                try p.popNode();
                p.mode = .in_table_body;
                return p.reprocess(t);
            },
            else => {},
        },
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .end => |e| switch (e.tag) {
            .tr => {
                if (!p.hasInScope(.tr, .table)) return;
                try p.clearStackBackTo(&.{ .tr, .template });
                try p.popNode();
                p.mode = .in_table_body;
                return;
            },
            .table => {
                if (!p.hasInScope(.tr, .table)) return;
                try p.clearStackBackTo(&.{ .tr, .template });
                try p.popNode();
                p.mode = .in_table_body;
                return p.reprocess(t);
            },
            .tbody, .tfoot, .thead => {
                if (!p.hasInScope(e.tag, .table)) return;
                if (!p.hasInScope(.tr, .table)) return;
                try p.clearStackBackTo(&.{ .tr, .template });
                try p.popNode();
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

pub fn closeCell(p: *Parser) Allocator.Error!void {
    try p.generateImpliedEndTags(null);
    while (p.open.items.len > 0) {
        const n = p.currentNode();
        try p.popNode();
        if (n.isHtml(.td) or n.isHtml(.th)) break;
    }
    p.clearActiveToLastMarker();
    p.mode = .in_row;
}

pub fn inCell(p: *Parser, t: Token) Allocator.Error!void {
    switch (t) {
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .end => |e| switch (e.tag) {
            .td, .th => {
                if (!p.hasInScope(e.tag, .table)) return;
                try p.generateImpliedEndTags(null);
                try p.popUntilTag(e.tag);
                p.clearActiveToLastMarker();
                p.mode = .in_row;
                return;
            },
            .body, .caption, .col, .colgroup, .html => return,
            .table, .tbody, .tfoot, .thead, .tr => {
                if (!p.hasInScope(e.tag, .table)) return;
                try p.closeCell();
                return p.reprocess(t);
            },
            else => {},
        },
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        .start => |s| switch (s.tag) {
            .caption, .col, .colgroup, .tbody, .td, .tfoot, .th, .thead, .tr => {
                if (!p.hasInScope(.td, .table) and !p.hasInScope(.th, .table)) return;
                try p.closeCell();
                return p.reprocess(t);
            },
            else => {},
        },
        else => {},
    }
    try p.inBody(t);
}
