//! HTML tokenizer states (13.2.5): data, RCDATA, RAWTEXT, script data and
//! PLAINTEXT, tags and their attributes.

const std = @import("std");
const tokenizer = @import("tokenizer.zig");
const Tokenizer = tokenizer.Tokenizer;
const State = tokenizer.State;
const isAsciiAlpha = Tokenizer.isAsciiAlpha;
const isWs = Tokenizer.isWs;
const lower = Tokenizer.lower;

/// step() in a state of one group: text, raw text and script data, and the start of tags.
pub fn stepData(t: *Tokenizer, comptime s: State) !void {
    // zlinter-disable-next-line require_exhaustive_enum_switch - s is comptime: step() instantiates this only for the states listed here; any other is a compile error
    switch (s) {
        .data => {
            const c = t.consume() orelse return t.emitEof();
            switch (c) {
                '&' => {
                    t.return_state = .data;
                    t.state = .character_reference;
                },
                '<' => t.state = .tag_open,
                else => try t.emitChar(c),
            }
        },
        .rcdata => {
            const c = t.consume() orelse return t.emitEof();
            switch (c) {
                '&' => {
                    t.return_state = .rcdata;
                    t.state = .character_reference;
                },
                '<' => t.state = .rcdata_less_than_sign,
                0 => try t.emitChar(0xFFFD),
                else => try t.emitChar(c),
            }
        },
        .rawtext => {
            const c = t.consume() orelse return t.emitEof();
            switch (c) {
                '<' => t.state = .rawtext_less_than_sign,
                0 => try t.emitChar(0xFFFD),
                else => try t.emitChar(c),
            }
        },
        .script_data => {
            const c = t.consume() orelse return t.emitEof();
            switch (c) {
                '<' => t.state = .script_data_less_than_sign,
                0 => try t.emitChar(0xFFFD),
                else => try t.emitChar(c),
            }
        },
        .plaintext => {
            const c = t.consume() orelse return t.emitEof();
            try t.emitChar(if (c == 0) 0xFFFD else c);
        },
        .tag_open => {
            const c = t.consume() orelse {
                try t.emitChar('<');
                return t.emitEof();
            };
            if (c == '!') {
                t.state = .markup_declaration_open;
            } else if (c == '/') {
                t.state = .end_tag_open;
            } else if (isAsciiAlpha(c)) {
                t.newTag(false);
                t.reconsumeIn(.tag_name);
            } else if (c == '?') {
                t.temp.clearRetainingCapacity();
                if (t.processing_instructions) {
                    t.state = .processing_instruction_open;
                } else {
                    t.newComment();
                    t.reconsumeIn(.bogus_comment);
                }
            } else {
                try t.emitChar('<');
                t.reconsumeIn(.data);
            }
        },
        .end_tag_open => {
            const c = t.consume() orelse {
                try t.emitChar('<');
                try t.emitChar('/');
                return t.emitEof();
            };
            if (isAsciiAlpha(c)) {
                t.newTag(true);
                t.reconsumeIn(.tag_name);
            } else if (c == '>') {
                t.state = .data;
            } else {
                t.newComment();
                t.reconsumeIn(.bogus_comment);
            }
        },
        else => @compileError("stepData: not one of its states"),
    }
}

/// step() in a state of one group: tag names, and end tags in RCDATA, raw text and script data.
pub fn stepTagName(t: *Tokenizer, comptime s: State) !void {
    const gpa = t.gpa;
    // zlinter-disable-next-line require_exhaustive_enum_switch - s is comptime: step() instantiates this only for the states listed here; any other is a compile error
    switch (s) {
        .tag_name => {
            const c = t.consume() orelse return t.emitEof();
            switch (c) {
                '\t', '\n', 0x0C, ' ' => t.state = .before_attribute_name,
                '/' => t.state = .self_closing_start_tag,
                '>' => {
                    t.state = .data;
                    try t.emitTag();
                },
                0 => try t.appendCp(&t.tag_name, 0xFFFD),
                else => {
                    try t.appendCp(&t.tag_name, lower(c));
                    try t.appendRun(&t.tag_name, "\t\n\x0C />", true);
                },
            }
        },
        .rcdata_less_than_sign, .rawtext_less_than_sign => {
            const text_state: State = if (t.state == .rcdata_less_than_sign) .rcdata else .rawtext;
            const c = t.consume();
            if (c == '/') {
                t.temp.clearRetainingCapacity();
                t.state = if (text_state == .rcdata) .rcdata_end_tag_open else .rawtext_end_tag_open;
            } else {
                try t.emitChar('<');
                t.reconsumeIn(text_state);
            }
        },
        .rcdata_end_tag_open, .rawtext_end_tag_open, .script_data_end_tag_open, .script_data_escaped_end_tag_open => {
            // zlinter-disable-next-line require_exhaustive_enum_switch - in the four end tag open states: else is the fourth
            const text_state: State, const name_state: State = switch (t.state) {
                .rcdata_end_tag_open => .{ .rcdata, .rcdata_end_tag_name },
                .rawtext_end_tag_open => .{ .rawtext, .rawtext_end_tag_name },
                .script_data_end_tag_open => .{ .script_data, .script_data_end_tag_name },
                else => .{ .script_data_escaped, .script_data_escaped_end_tag_name },
            };
            const c = t.consume();
            if (c != null and isAsciiAlpha(c.?)) {
                t.newTag(true);
                t.reconsumeIn(name_state);
            } else {
                try t.emitChar('<');
                try t.emitChar('/');
                t.reconsumeIn(text_state);
            }
        },
        .rcdata_end_tag_name, .rawtext_end_tag_name, .script_data_end_tag_name, .script_data_escaped_end_tag_name => {
            // zlinter-disable-next-line require_exhaustive_enum_switch - in the four end tag name states: else is the fourth
            const text_state: State = switch (t.state) {
                .rcdata_end_tag_name => .rcdata,
                .rawtext_end_tag_name => .rawtext,
                .script_data_end_tag_name => .script_data,
                else => .script_data_escaped,
            };
            const c = t.consume();
            var anything_else = false;
            if (c) |ch| {
                if (isWs(ch)) {
                    if (t.isAppropriateEndTag()) t.state = .before_attribute_name else anything_else = true;
                } else if (ch == '/') {
                    if (t.isAppropriateEndTag()) t.state = .self_closing_start_tag else anything_else = true;
                } else if (ch == '>') {
                    if (t.isAppropriateEndTag()) {
                        t.state = .data;
                        try t.emitTag();
                    } else anything_else = true;
                } else if (isAsciiAlpha(ch)) {
                    try t.tag_name.append(gpa, @intCast(lower(ch)));
                    try t.temp.append(gpa, @intCast(ch));
                } else anything_else = true;
            } else anything_else = true;
            if (anything_else) {
                try t.emitChar('<');
                try t.emitChar('/');
                try t.emitTemp();
                t.reconsumeIn(text_state);
            }
        },
        else => @compileError("stepTagName: not one of its states"),
    }
}

/// step() in a state of one group: escaped script data (inside `<!--` in a script).
pub fn stepScriptEscaped(t: *Tokenizer, comptime s: State) !void {
    const gpa = t.gpa;
    // zlinter-disable-next-line require_exhaustive_enum_switch - s is comptime: step() instantiates this only for the states listed here; any other is a compile error
    switch (s) {
        .script_data_less_than_sign => {
            const c = t.consume();
            if (c == '/') {
                t.temp.clearRetainingCapacity();
                t.state = .script_data_end_tag_open;
            } else if (c == '!') {
                t.state = .script_data_escape_start;
                try t.emitChar('<');
                try t.emitChar('!');
            } else {
                try t.emitChar('<');
                t.reconsumeIn(.script_data);
            }
        },
        .script_data_escape_start => {
            const c = t.consume();
            if (c == '-') {
                t.state = .script_data_escape_start_dash;
                try t.emitChar('-');
            } else t.reconsumeIn(.script_data);
        },
        .script_data_escape_start_dash => {
            const c = t.consume();
            if (c == '-') {
                t.state = .script_data_escaped_dash_dash;
                try t.emitChar('-');
            } else t.reconsumeIn(.script_data);
        },
        .script_data_escaped => {
            const c = t.consume() orelse return t.emitEof();
            switch (c) {
                '-' => {
                    t.state = .script_data_escaped_dash;
                    try t.emitChar('-');
                },
                '<' => t.state = .script_data_escaped_less_than_sign,
                0 => try t.emitChar(0xFFFD),
                else => try t.emitChar(c),
            }
        },
        .script_data_escaped_dash => {
            const c = t.consume() orelse return t.emitEof();
            switch (c) {
                '-' => {
                    t.state = .script_data_escaped_dash_dash;
                    try t.emitChar('-');
                },
                '<' => t.state = .script_data_escaped_less_than_sign,
                0 => {
                    t.state = .script_data_escaped;
                    try t.emitChar(0xFFFD);
                },
                else => {
                    t.state = .script_data_escaped;
                    try t.emitChar(c);
                },
            }
        },
        .script_data_escaped_dash_dash => {
            const c = t.consume() orelse return t.emitEof();
            switch (c) {
                '-' => try t.emitChar('-'),
                '<' => t.state = .script_data_escaped_less_than_sign,
                '>' => {
                    t.state = .script_data;
                    try t.emitChar('>');
                },
                0 => {
                    t.state = .script_data_escaped;
                    try t.emitChar(0xFFFD);
                },
                else => {
                    t.state = .script_data_escaped;
                    try t.emitChar(c);
                },
            }
        },
        .script_data_escaped_less_than_sign => {
            const c = t.consume();
            if (c == '/') {
                t.temp.clearRetainingCapacity();
                t.state = .script_data_escaped_end_tag_open;
            } else if (c != null and isAsciiAlpha(c.?)) {
                t.temp.clearRetainingCapacity();
                try t.emitChar('<');
                t.reconsumeIn(.script_data_double_escape_start);
            } else {
                try t.emitChar('<');
                t.reconsumeIn(.script_data_escaped);
            }
        },
        .script_data_double_escape_start, .script_data_double_escape_end => {
            const is_start = t.state == .script_data_double_escape_start;
            const c = t.consume();
            if (c != null and (isWs(c.?) or c.? == '/' or c.? == '>')) {
                const is_script = std.mem.eql(u8, t.temp.items, "script");
                if (is_start) {
                    t.state = if (is_script) .script_data_double_escaped else .script_data_escaped;
                } else {
                    t.state = if (is_script) .script_data_escaped else .script_data_double_escaped;
                }
                try t.emitChar(c.?);
            } else if (c != null and isAsciiAlpha(c.?)) {
                try t.temp.append(gpa, @intCast(lower(c.?)));
                try t.emitChar(c.?);
            } else {
                t.reconsumeIn(if (is_start) .script_data_escaped else .script_data_double_escaped);
            }
        },
        else => @compileError("stepScriptEscaped: not one of its states"),
    }
}

/// step() in a state of one group: double-escaped script data (a `<script>` inside escaped script data).
pub fn stepScriptDoubleEscaped(t: *Tokenizer, comptime s: State) !void {
    // zlinter-disable-next-line require_exhaustive_enum_switch - s is comptime: step() instantiates this only for the states listed here; any other is a compile error
    switch (s) {
        .script_data_double_escaped => {
            const c = t.consume() orelse return t.emitEof();
            switch (c) {
                '-' => {
                    t.state = .script_data_double_escaped_dash;
                    try t.emitChar('-');
                },
                '<' => {
                    t.state = .script_data_double_escaped_less_than_sign;
                    try t.emitChar('<');
                },
                0 => try t.emitChar(0xFFFD),
                else => try t.emitChar(c),
            }
        },
        .script_data_double_escaped_dash => {
            const c = t.consume() orelse return t.emitEof();
            switch (c) {
                '-' => {
                    t.state = .script_data_double_escaped_dash_dash;
                    try t.emitChar('-');
                },
                '<' => {
                    t.state = .script_data_double_escaped_less_than_sign;
                    try t.emitChar('<');
                },
                0 => {
                    t.state = .script_data_double_escaped;
                    try t.emitChar(0xFFFD);
                },
                else => {
                    t.state = .script_data_double_escaped;
                    try t.emitChar(c);
                },
            }
        },
        .script_data_double_escaped_dash_dash => {
            const c = t.consume() orelse return t.emitEof();
            switch (c) {
                '-' => try t.emitChar('-'),
                '<' => {
                    t.state = .script_data_double_escaped_less_than_sign;
                    try t.emitChar('<');
                },
                '>' => {
                    t.state = .script_data;
                    try t.emitChar('>');
                },
                0 => {
                    t.state = .script_data_double_escaped;
                    try t.emitChar(0xFFFD);
                },
                else => {
                    t.state = .script_data_double_escaped;
                    try t.emitChar(c);
                },
            }
        },
        .script_data_double_escaped_less_than_sign => {
            const c = t.consume();
            if (c == '/') {
                t.temp.clearRetainingCapacity();
                t.state = .script_data_double_escape_end;
                try t.emitChar('/');
            } else t.reconsumeIn(.script_data_double_escaped);
        },
        else => @compileError("stepScriptDoubleEscaped: not one of its states"),
    }
}

/// step() in a state of one group: attribute names and values.
pub fn stepAttribute(t: *Tokenizer, comptime s: State) !void {
    const gpa = t.gpa;
    // zlinter-disable-next-line require_exhaustive_enum_switch - s is comptime: step() instantiates this only for the states listed here; any other is a compile error
    switch (s) {
        .before_attribute_name => {
            const c = t.consume();
            if (c) |ch| {
                if (isWs(ch)) return;
                if (ch == '/' or ch == '>') {
                    t.reconsumeIn(.after_attribute_name);
                } else if (ch == '=') {
                    try t.startAttribute();
                    try t.currentAttr().name.append(gpa, '=');
                    t.state = .attribute_name;
                } else {
                    try t.startAttribute();
                    t.reconsumeIn(.attribute_name);
                }
            } else t.reconsumeIn(.after_attribute_name);
        },
        .attribute_name => {
            const c = t.consume();
            if (c == null or isWs(c.?) or c.? == '/' or c.? == '>') {
                t.checkDuplicateAttribute();
                t.reconsumeIn(.after_attribute_name);
            } else if (c.? == '=') {
                t.checkDuplicateAttribute();
                t.state = .before_attribute_value;
            } else if (c.? == 0) {
                try t.appendCp(&t.currentAttr().name, 0xFFFD);
            } else {
                try t.appendCp(&t.currentAttr().name, lower(c.?));
                try t.appendRun(&t.currentAttr().name, "\t\n\x0C />=", true);
            }
        },
        .after_attribute_name => {
            const c = t.consume() orelse return t.emitEof();
            switch (c) {
                '\t', '\n', 0x0C, ' ' => {},
                '/' => t.state = .self_closing_start_tag,
                '=' => t.state = .before_attribute_value,
                '>' => {
                    t.state = .data;
                    try t.emitTag();
                },
                else => {
                    try t.startAttribute();
                    t.reconsumeIn(.attribute_name);
                },
            }
        },
        .before_attribute_value => {
            const c = t.consume();
            if (c) |ch| {
                switch (ch) {
                    '\t', '\n', 0x0C, ' ' => {},
                    '"' => t.state = .attribute_value_double_quoted,
                    '\'' => t.state = .attribute_value_single_quoted,
                    '>' => {
                        t.state = .data;
                        try t.emitTag();
                    },
                    else => t.reconsumeIn(.attribute_value_unquoted),
                }
            } else t.reconsumeIn(.attribute_value_unquoted);
        },
        .attribute_value_double_quoted, .attribute_value_single_quoted => {
            const quote: u21 = if (t.state == .attribute_value_double_quoted) '"' else '\'';
            const c = t.consume() orelse return t.emitEof();
            if (c == quote) {
                t.state = .after_attribute_value_quoted;
            } else if (c == '&') {
                t.return_state = t.state;
                t.state = .character_reference;
            } else if (c == 0) {
                try t.appendCp(&t.currentAttr().value, 0xFFFD);
            } else {
                try t.appendCp(&t.currentAttr().value, c);
                if (quote == '"') try t.appendRun(&t.currentAttr().value, "\"&", false) else try t.appendRun(&t.currentAttr().value, "'&", false);
            }
        },
        .attribute_value_unquoted => {
            const c = t.consume() orelse return t.emitEof();
            switch (c) {
                '\t', '\n', 0x0C, ' ' => t.state = .before_attribute_name,
                '&' => {
                    t.return_state = .attribute_value_unquoted;
                    t.state = .character_reference;
                },
                '>' => {
                    t.state = .data;
                    try t.emitTag();
                },
                0 => try t.appendCp(&t.currentAttr().value, 0xFFFD),
                else => {
                    try t.appendCp(&t.currentAttr().value, c);
                    try t.appendRun(&t.currentAttr().value, "\t\n\x0C &>", false);
                },
            }
        },
        .after_attribute_value_quoted => {
            const c = t.consume() orelse return t.emitEof();
            switch (c) {
                '\t', '\n', 0x0C, ' ' => t.state = .before_attribute_name,
                '/' => t.state = .self_closing_start_tag,
                '>' => {
                    t.state = .data;
                    try t.emitTag();
                },
                else => t.reconsumeIn(.before_attribute_name),
            }
        },
        else => @compileError("stepAttribute: not one of its states"),
    }
}
