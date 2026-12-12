//! HTML tokenizer states (13.2.5): markup declarations, comments, doctypes,
//! CDATA sections and processing instructions.

const std = @import("std");
const tokenizer = @import("tokenizer.zig");
const Tokenizer = tokenizer.Tokenizer;
const State = tokenizer.State;
const isAsciiAlpha = Tokenizer.isAsciiAlpha;
const isAsciiAlnum = Tokenizer.isAsciiAlnum;
const isWs = Tokenizer.isWs;
const lower = Tokenizer.lower;

/// step() in a state of one group: self-closing tags, markup declarations and comments.
pub fn stepComment(t: *Tokenizer, comptime s: State) !void {
    const gpa = t.gpa;
    // zlinter-disable-next-line require_exhaustive_enum_switch - s is comptime: step() instantiates this only for the states listed here; any other is a compile error
    switch (s) {
        .self_closing_start_tag => {
            const c = t.consume() orelse return t.emitEof();
            if (c == '>') {
                t.tag_self_closing = true;
                t.state = .data;
                try t.emitTag();
            } else t.reconsumeIn(.before_attribute_name);
        },
        .bogus_comment => {
            const c = t.consume() orelse {
                try t.emitComment();
                return t.emitEof();
            };
            switch (c) {
                '>' => {
                    t.state = .data;
                    try t.emitComment();
                },
                0 => try t.appendCp(&t.comment, 0xFFFD),
                else => try t.appendCp(&t.comment, c),
            }
        },
        .markup_declaration_open => {
            if (t.consumeIfMatch("--", false)) {
                t.newComment();
                t.state = .comment_start;
            } else if (t.consumeIfMatch("DOCTYPE", true)) {
                t.state = .doctype;
            } else if (t.consumeIfMatch("[CDATA[", false)) {
                if (t.allow_cdata) {
                    t.state = .cdata_section;
                } else {
                    t.newComment();
                    try t.comment.appendSlice(gpa, "[CDATA[");
                    t.state = .bogus_comment;
                }
            } else {
                t.newComment();
                t.state = .bogus_comment;
            }
        },
        .comment_start => {
            const c = t.consume();
            if (c == '-') {
                t.state = .comment_start_dash;
            } else if (c == '>') {
                t.state = .data;
                try t.emitComment();
            } else t.reconsumeIn(.comment);
        },
        .comment_start_dash => {
            const c = t.consume() orelse {
                try t.emitComment();
                return t.emitEof();
            };
            if (c == '-') {
                t.state = .comment_end;
            } else if (c == '>') {
                t.state = .data;
                try t.emitComment();
            } else {
                try t.comment.append(gpa, '-');
                t.reconsumeIn(.comment);
            }
        },
        .comment => {
            const c = t.consume() orelse {
                try t.emitComment();
                return t.emitEof();
            };
            switch (c) {
                '<' => {
                    try t.comment.append(gpa, '<');
                    t.state = .comment_less_than_sign;
                },
                '-' => t.state = .comment_end_dash,
                0 => try t.appendCp(&t.comment, 0xFFFD),
                else => try t.appendCp(&t.comment, c),
            }
        },
        else => @compileError("stepComment: not one of its states"),
    }
}

/// step() in a state of one group: the ends of comments.
pub fn stepCommentEnd(t: *Tokenizer, comptime s: State) !void {
    const gpa = t.gpa;
    // zlinter-disable-next-line require_exhaustive_enum_switch - s is comptime: step() instantiates this only for the states listed here; any other is a compile error
    switch (s) {
        .comment_less_than_sign => {
            const c = t.consume();
            if (c == '!') {
                try t.comment.append(gpa, '!');
                t.state = .comment_less_than_sign_bang;
            } else if (c == '<') {
                try t.comment.append(gpa, '<');
            } else t.reconsumeIn(.comment);
        },
        .comment_less_than_sign_bang => {
            const c = t.consume();
            if (c == '-') t.state = .comment_less_than_sign_bang_dash else t.reconsumeIn(.comment);
        },
        .comment_less_than_sign_bang_dash => {
            const c = t.consume();
            if (c == '-') t.state = .comment_less_than_sign_bang_dash_dash else t.reconsumeIn(.comment_end_dash);
        },
        .comment_less_than_sign_bang_dash_dash => {
            _ = t.consume();
            t.reconsumeIn(.comment_end);
        },
        .comment_end_dash => {
            const c = t.consume() orelse {
                try t.emitComment();
                return t.emitEof();
            };
            if (c == '-') {
                t.state = .comment_end;
            } else {
                try t.comment.append(gpa, '-');
                t.reconsumeIn(.comment);
            }
        },
        .comment_end => {
            const c = t.consume() orelse {
                try t.emitComment();
                return t.emitEof();
            };
            switch (c) {
                '>' => {
                    t.state = .data;
                    try t.emitComment();
                },
                '!' => t.state = .comment_end_bang,
                '-' => try t.comment.append(gpa, '-'),
                else => {
                    try t.comment.appendSlice(gpa, "--");
                    t.reconsumeIn(.comment);
                },
            }
        },
        .comment_end_bang => {
            const c = t.consume() orelse {
                try t.emitComment();
                return t.emitEof();
            };
            if (c == '-') {
                try t.comment.appendSlice(gpa, "--!");
                t.state = .comment_end_dash;
            } else if (c == '>') {
                t.state = .data;
                try t.emitComment();
            } else {
                try t.comment.appendSlice(gpa, "--!");
                t.reconsumeIn(.comment);
            }
        },
        else => @compileError("stepCommentEnd: not one of its states"),
    }
}

/// step() in a state of one group: DOCTYPE names and keywords.
pub fn stepDoctype(t: *Tokenizer, comptime s: State) !void {
    // zlinter-disable-next-line require_exhaustive_enum_switch - s is comptime: step() instantiates this only for the states listed here; any other is a compile error
    switch (s) {
        .doctype => {
            const c = t.consume() orelse {
                t.newDoctype();
                t.dt_force_quirks = true;
                try t.emitDoctype();
                return t.emitEof();
            };
            if (isWs(c)) {
                t.state = .before_doctype_name;
            } else {
                t.reconsumeIn(.before_doctype_name);
            }
        },
        .before_doctype_name => {
            const c = t.consume() orelse {
                t.newDoctype();
                t.dt_force_quirks = true;
                try t.emitDoctype();
                return t.emitEof();
            };
            if (isWs(c)) return;
            t.newDoctype();
            if (c == '>') {
                t.dt_force_quirks = true;
                t.state = .data;
                try t.emitDoctype();
            } else {
                t.dt_has_name = true;
                try t.appendCp(&t.dt_name, if (c == 0) 0xFFFD else lower(c));
                t.state = .doctype_name;
            }
        },
        .doctype_name => {
            const c = t.consume() orelse {
                t.dt_force_quirks = true;
                try t.emitDoctype();
                return t.emitEof();
            };
            if (isWs(c)) {
                t.state = .after_doctype_name;
            } else if (c == '>') {
                t.state = .data;
                try t.emitDoctype();
            } else {
                try t.appendCp(&t.dt_name, if (c == 0) 0xFFFD else lower(c));
            }
        },
        .after_doctype_name => {
            const c = t.consume() orelse {
                t.dt_force_quirks = true;
                try t.emitDoctype();
                return t.emitEof();
            };
            if (isWs(c)) return;
            if (c == '>') {
                t.state = .data;
                try t.emitDoctype();
            } else {
                t.reconsume_flag = true;
                if (t.consumeIfMatch("PUBLIC", true)) {
                    t.state = .after_doctype_public_keyword;
                } else if (t.consumeIfMatch("SYSTEM", true)) {
                    t.state = .after_doctype_system_keyword;
                } else {
                    t.dt_force_quirks = true;
                    t.reconsumeIn(.bogus_doctype);
                }
            }
        },
        .after_doctype_public_keyword, .after_doctype_system_keyword => {
            const public = t.state == .after_doctype_public_keyword;
            const c = t.consume() orelse {
                t.dt_force_quirks = true;
                try t.emitDoctype();
                return t.emitEof();
            };
            if (isWs(c)) {
                t.state = if (public) .before_doctype_public_identifier else .before_doctype_system_identifier;
            } else if (c == '"' or c == '\'') {
                t.startIdentifier(public, c);
            } else if (c == '>') {
                t.dt_force_quirks = true;
                t.state = .data;
                try t.emitDoctype();
            } else {
                t.dt_force_quirks = true;
                t.reconsumeIn(.bogus_doctype);
            }
        },
        else => @compileError("stepDoctype: not one of its states"),
    }
}

/// step() in a state of one group: DOCTYPE public and system identifiers.
pub fn stepDoctypeIds(t: *Tokenizer, comptime s: State) !void {
    // zlinter-disable-next-line require_exhaustive_enum_switch - s is comptime: step() instantiates this only for the states listed here; any other is a compile error
    switch (s) {
        .before_doctype_public_identifier, .before_doctype_system_identifier => {
            const public = t.state == .before_doctype_public_identifier;
            const c = t.consume() orelse {
                t.dt_force_quirks = true;
                try t.emitDoctype();
                return t.emitEof();
            };
            if (isWs(c)) return;
            if (c == '"' or c == '\'') {
                t.startIdentifier(public, c);
            } else if (c == '>') {
                t.dt_force_quirks = true;
                t.state = .data;
                try t.emitDoctype();
            } else {
                t.dt_force_quirks = true;
                t.reconsumeIn(.bogus_doctype);
            }
        },
        .doctype_public_identifier_double_quoted,
        .doctype_public_identifier_single_quoted,
        .doctype_system_identifier_double_quoted,
        .doctype_system_identifier_single_quoted,
        => {
            const public = t.state == .doctype_public_identifier_double_quoted or t.state == .doctype_public_identifier_single_quoted;
            const quote: u21 = if (t.state == .doctype_public_identifier_double_quoted or t.state == .doctype_system_identifier_double_quoted) '"' else '\'';
            const list = if (public) &t.dt_public else &t.dt_system;
            const c = t.consume() orelse {
                t.dt_force_quirks = true;
                try t.emitDoctype();
                return t.emitEof();
            };
            if (c == quote) {
                t.state = if (public) .after_doctype_public_identifier else .after_doctype_system_identifier;
            } else if (c == 0) {
                try t.appendCp(list, 0xFFFD);
            } else if (c == '>') {
                t.dt_force_quirks = true;
                t.state = .data;
                try t.emitDoctype();
            } else {
                try t.appendCp(list, c);
            }
        },
        .after_doctype_public_identifier, .between_doctype_public_and_system_identifiers => {
            const after = t.state == .after_doctype_public_identifier;
            const c = t.consume() orelse {
                t.dt_force_quirks = true;
                try t.emitDoctype();
                return t.emitEof();
            };
            if (isWs(c)) {
                if (after) t.state = .between_doctype_public_and_system_identifiers;
            } else if (c == '>') {
                t.state = .data;
                try t.emitDoctype();
            } else if (c == '"' or c == '\'') {
                t.startIdentifier(false, c);
            } else {
                t.dt_force_quirks = true;
                t.reconsumeIn(.bogus_doctype);
            }
        },
        .after_doctype_system_identifier => {
            const c = t.consume() orelse {
                t.dt_force_quirks = true;
                try t.emitDoctype();
                return t.emitEof();
            };
            if (isWs(c)) return;
            if (c == '>') {
                t.state = .data;
                try t.emitDoctype();
            } else t.reconsumeIn(.bogus_doctype);
        },
        .bogus_doctype => {
            const c = t.consume() orelse {
                try t.emitDoctype();
                return t.emitEof();
            };
            if (c == '>') {
                t.state = .data;
                try t.emitDoctype();
            }
        },
        else => @compileError("stepDoctypeIds: not one of its states"),
    }
}

/// step() in a state of one group: CDATA sections and processing instructions.
pub fn stepCdataPi(t: *Tokenizer, comptime s: State) !void {
    const gpa = t.gpa;
    // zlinter-disable-next-line require_exhaustive_enum_switch - s is comptime: step() instantiates this only for the states listed here; any other is a compile error
    switch (s) {
        .cdata_section => {
            const c = t.consume() orelse return t.emitEof();
            if (c == ']') t.state = .cdata_section_bracket else try t.emitChar(c);
        },
        .cdata_section_bracket => {
            const c = t.consume();
            if (c == ']') {
                t.state = .cdata_section_end;
            } else {
                try t.emitChar(']');
                t.reconsumeIn(.cdata_section);
            }
        },
        .cdata_section_end => {
            const c = t.consume();
            if (c == ']') {
                try t.emitChar(']');
            } else if (c == '>') {
                t.state = .data;
            } else {
                try t.emitChar(']');
                try t.emitChar(']');
                t.reconsumeIn(.cdata_section);
            }
        },
        .processing_instruction_open => {
            const c = t.consume() orelse return t.emitEof();
            if (isAsciiAlpha(c) or c == '_') {
                t.reconsumeIn(.processing_instruction_target);
            } else {
                try t.tempToComment();
                t.reconsumeIn(.bogus_comment);
            }
        },
        .processing_instruction_target => {
            const c = t.consume() orelse return t.emitEof();
            if (isWs(c) or c == '?' or c == '>') {
                if (std.ascii.eqlIgnoreCase(t.temp.items, "xml") or std.ascii.eqlIgnoreCase(t.temp.items, "xml-stylesheet")) {
                    try t.tempToComment();
                    t.reconsumeIn(.bogus_comment);
                } else {
                    t.pi_target.clearRetainingCapacity();
                    try t.pi_target.appendSlice(gpa, t.temp.items);
                    t.comment.clearRetainingCapacity(); // PI data
                    t.reconsumeIn(.after_processing_instruction_target);
                }
            } else if (isAsciiAlnum(c) or c == '-' or c == '_') {
                try t.temp.append(gpa, @intCast(c));
            } else {
                try t.tempToComment();
                t.reconsumeIn(.bogus_comment);
            }
        },
        .after_processing_instruction_target => {
            const c = t.consume();
            if (c != null and isWs(c.?)) return;
            t.reconsumeIn(.processing_instruction_data);
        },
        .processing_instruction_data => {
            const c = t.consume() orelse return t.emitEof();
            if (c == '?') {
                t.state = .processing_instruction_questionable;
            } else if (c == '>') {
                t.state = .data;
                try t.emit(.{ .processing_instruction = .{ .target = t.pi_target.items, .data = t.comment.items } });
            } else {
                try t.appendCp(&t.comment, c);
            }
        },
        .processing_instruction_questionable => {
            const c = t.consume() orelse return t.emitEof();
            if (c == '>') {
                t.state = .data;
                try t.emit(.{ .processing_instruction = .{ .target = t.pi_target.items, .data = t.comment.items } });
            } else {
                try t.comment.append(gpa, '?');
                t.reconsumeIn(.processing_instruction_data);
            }
        },
        else => @compileError("stepCdataPi: not one of its states"),
    }
}

pub fn startIdentifier(t: *Tokenizer, public: bool, quote: u21) void {
    if (public) {
        t.dt_has_public = true;
        t.dt_public.clearRetainingCapacity();
        t.state = if (quote == '"') .doctype_public_identifier_double_quoted else .doctype_public_identifier_single_quoted;
    } else {
        t.dt_has_system = true;
        t.dt_system.clearRetainingCapacity();
        t.state = if (quote == '"') .doctype_system_identifier_double_quoted else .doctype_system_identifier_single_quoted;
    }
}
