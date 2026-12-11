//! HTML tokenizer, following the WHATWG HTML standard (13.2.5 Tokenization).
//!
//! The tokenizer works on preprocessed UTF-8 (valid, newlines normalized):
//! every character that means something to it is ASCII, so runs of text
//! are taken as the bytes they are and other characters decoded as they
//! come. The tree builder pulls tokens with `next()` and may switch the
//! tokenizer state in between (e.g. for RCDATA/RAWTEXT elements).

const std = @import("std");
const Allocator = std.mem.Allocator;
const entities = @import("entities.zig");
const utf8 = @import("../utf8.zig");

pub const State = enum {
    data,
    rcdata,
    rawtext,
    script_data,
    plaintext,
    tag_open,
    end_tag_open,
    tag_name,
    rcdata_less_than_sign,
    rcdata_end_tag_open,
    rcdata_end_tag_name,
    rawtext_less_than_sign,
    rawtext_end_tag_open,
    rawtext_end_tag_name,
    script_data_less_than_sign,
    script_data_end_tag_open,
    script_data_end_tag_name,
    script_data_escape_start,
    script_data_escape_start_dash,
    script_data_escaped,
    script_data_escaped_dash,
    script_data_escaped_dash_dash,
    script_data_escaped_less_than_sign,
    script_data_escaped_end_tag_open,
    script_data_escaped_end_tag_name,
    script_data_double_escape_start,
    script_data_double_escaped,
    script_data_double_escaped_dash,
    script_data_double_escaped_dash_dash,
    script_data_double_escaped_less_than_sign,
    script_data_double_escape_end,
    before_attribute_name,
    attribute_name,
    after_attribute_name,
    before_attribute_value,
    attribute_value_double_quoted,
    attribute_value_single_quoted,
    attribute_value_unquoted,
    after_attribute_value_quoted,
    self_closing_start_tag,
    bogus_comment,
    markup_declaration_open,
    comment_start,
    comment_start_dash,
    comment,
    comment_less_than_sign,
    comment_less_than_sign_bang,
    comment_less_than_sign_bang_dash,
    comment_less_than_sign_bang_dash_dash,
    comment_end_dash,
    comment_end,
    comment_end_bang,
    doctype,
    before_doctype_name,
    doctype_name,
    after_doctype_name,
    after_doctype_public_keyword,
    before_doctype_public_identifier,
    doctype_public_identifier_double_quoted,
    doctype_public_identifier_single_quoted,
    after_doctype_public_identifier,
    between_doctype_public_and_system_identifiers,
    after_doctype_system_keyword,
    before_doctype_system_identifier,
    doctype_system_identifier_double_quoted,
    doctype_system_identifier_single_quoted,
    after_doctype_system_identifier,
    bogus_doctype,
    cdata_section,
    cdata_section_bracket,
    cdata_section_end,
    processing_instruction_open,
    processing_instruction_target,
    after_processing_instruction_target,
    processing_instruction_data,
    processing_instruction_questionable,
    character_reference,
    named_character_reference,
    ambiguous_ampersand,
    numeric_character_reference,
    hexadecimal_character_reference_start,
    decimal_character_reference_start,
    hexadecimal_character_reference,
    decimal_character_reference,
    numeric_character_reference_end,
};

pub const Attribute = struct {
    name: []const u8,
    value: []const u8,
};

pub const Token = union(enum) {
    doctype: Doctype,
    start_tag: Tag,
    end_tag: Tag,
    comment: []const u8,
    processing_instruction: struct { target: []const u8, data: []const u8 },
    character: u21,
    eof,

    pub const Doctype = struct {
        name: ?[]const u8,
        public_id: ?[]const u8,
        system_id: ?[]const u8,
        force_quirks: bool,
    };

    pub const Tag = struct {
        name: []const u8,
        attributes: []const Attribute,
        self_closing: bool,

        pub fn getAttribute(t: Tag, name: []const u8) ?[]const u8 {
            for (t.attributes) |a| if (std.mem.eql(u8, a.name, name)) return a.value;
            return null;
        }
    };
};

/// The input as the tokenizer takes it: valid UTF-8 (invalid sequences as
/// U+FFFD, as browsers decode them) without a leading BOM, CR / CRLF
/// newlines as LF.
pub const Input = struct {
    text: []const u8,
    /// The buffer `text` is in when it isn't the original bytes.
    owned: ?[]u8 = null,

    pub fn deinit(in: Input, gpa: Allocator) void {
        if (in.owned) |o| gpa.free(o);
    }
};

/// Decodes UTF-8 (invalid sequences become U+FFFD), strips a leading BOM and
/// normalizes CR / CRLF newlines to LF. Input that is valid UTF-8 without a
/// CR (most of it) is taken as it is.
pub fn preprocess(gpa: Allocator, bytes_in: []const u8) !Input {
    var bytes = bytes_in;
    if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) bytes = bytes[3..];
    if (utf8.isValidNoCr(bytes)) return .{ .text = bytes };
    var out: std.ArrayList(u8) = try .initCapacity(gpa, bytes.len);
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < bytes.len) {
        // Up to the next CR: as it is when it's valid, else character by
        // character. (A CR never continues a character, so each part
        // decodes as it does in the whole.)
        const end = std.mem.indexOfScalarPos(u8, bytes, i, '\r') orelse bytes.len;
        const part = bytes[i..end];
        if (utf8.isValid(part)) {
            try out.appendSlice(gpa, part);
        } else {
            var k: usize = 0;
            while (k < part.len) {
                const cp = utf8.decode(part, &k);
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
                try out.appendSlice(gpa, buf[0..n]);
            }
        }
        i = end;
        if (i < bytes.len) {
            try out.append(gpa, '\n');
            i += 1;
            if (i < bytes.len and bytes[i] == '\n') i += 1;
        }
    }
    const owned = try out.toOwnedSlice(gpa);
    return .{ .text = owned, .owned = owned };
}

const RawAttribute = struct {
    name: std.ArrayList(u8) = .empty,
    value: std.ArrayList(u8) = .empty,
    dropped: bool = false,
};

pub const Tokenizer = struct {
    gpa: Allocator,
    input: []const u8,
    pos: usize = 0,
    /// Where `current` starts in `input`.
    cur_start: usize = 0,
    state: State = .data,
    return_state: State = .data,
    /// Current input character (null = EOF).
    current: ?u21 = null,
    reconsume_flag: bool = false,

    /// Set by the tree builder: the adjusted current node is a foreign element,
    /// so `<![CDATA[` starts a CDATA section.
    allow_cdata: bool = false,
    /// When false, `<?` is always a bogus comment (pre-2026 behavior).
    processing_instructions: bool = true,

    queue: std.ArrayList(Token) = .empty,
    queue_head: usize = 0,

    temp: std.ArrayList(u8) = .empty, // temporary buffer (UTF-8)
    last_start_tag: std.ArrayList(u8) = .empty,

    // Current tag token.
    tag_is_end: bool = false,
    tag_name: std.ArrayList(u8) = .empty,
    tag_self_closing: bool = false,
    attrs: std.ArrayList(RawAttribute) = .empty,
    attr_count: usize = 0,
    emitted_attrs: std.ArrayList(Attribute) = .empty,

    // Current comment / doctype / processing instruction token.
    comment: std.ArrayList(u8) = .empty,
    dt_name: std.ArrayList(u8) = .empty,
    dt_public: std.ArrayList(u8) = .empty,
    dt_system: std.ArrayList(u8) = .empty,
    dt_has_name: bool = false,
    dt_has_public: bool = false,
    dt_has_system: bool = false,
    dt_force_quirks: bool = false,
    pi_target: std.ArrayList(u8) = .empty,

    char_ref_code: u32 = 0,

    pub fn init(gpa: Allocator, input: []const u8) Tokenizer {
        return .{ .gpa = gpa, .input = input };
    }

    pub fn deinit(t: *Tokenizer) void {
        const gpa = t.gpa;
        t.queue.deinit(gpa);
        t.temp.deinit(gpa);
        t.last_start_tag.deinit(gpa);
        t.tag_name.deinit(gpa);
        for (t.attrs.items) |*a| {
            a.name.deinit(gpa);
            a.value.deinit(gpa);
        }
        t.attrs.deinit(gpa);
        t.emitted_attrs.deinit(gpa);
        t.comment.deinit(gpa);
        t.dt_name.deinit(gpa);
        t.dt_public.deinit(gpa);
        t.dt_system.deinit(gpa);
        t.pi_target.deinit(gpa);
    }

    /// Sets the name of the last start tag (used in the fragment case to make
    /// the context element's end tag "appropriate").
    pub fn setLastStartTag(t: *Tokenizer, name: []const u8) !void {
        t.last_start_tag.clearRetainingCapacity();
        try t.last_start_tag.appendSlice(t.gpa, name);
    }

    /// Returns the next token. Strings in the token remain valid until the next
    /// call that has to run the state machine again.
    pub fn next(t: *Tokenizer) !Token {
        while (t.queue_head >= t.queue.items.len) {
            t.queue.clearRetainingCapacity();
            t.queue_head = 0;
            try t.step();
        }
        const tok = t.queue.items[t.queue_head];
        t.queue_head += 1;
        return tok;
    }

    /// In the data state with no token pending: consumes the run of input
    /// characters that it would emit as character tokens one by one (up to
    /// a character reference, a tag or U+0000), else returns nothing.
    pub fn takeTextRun(t: *Tokenizer) []const u8 {
        if (t.state != .data or t.reconsume_flag or t.queue_head < t.queue.items.len) return &.{};
        return t.takeRun('&', '<');
    }

    /// In the RAWTEXT, script data, RCDATA or PLAINTEXT state with no token
    /// pending (the contents of <style>, <script>, <title>, <textarea>, ...):
    /// consumes the run of input characters that it would emit as they are
    /// as character tokens one by one (up to `<`, U+0000, or a character
    /// reference in RCDATA), else returns nothing.
    pub fn takeRawRun(t: *Tokenizer) []const u8 {
        if (t.reconsume_flag or t.queue_head < t.queue.items.len) return &.{};
        return switch (t.state) {
            .rawtext, .script_data => t.takeRun('<', '<'),
            .rcdata => t.takeRun('&', '<'),
            .plaintext => t.takeRun(0, 0),
            else => &.{},
        };
    }

    /// Consumes the input up to `a`, `b` or U+0000 (all ASCII, so the run
    /// ends between characters) and returns it.
    fn takeRun(t: *Tokenizer, comptime a: u8, comptime b: u8) []const u8 {
        const start = t.pos;
        const end = runEnd(t.input, start, a, b);
        if (end == start) return &.{};
        t.pos = end;
        t.setCurrentBefore(end);
        return t.input[start..end];
    }

    /// Makes the character that ends at `end` the current one.
    fn setCurrentBefore(t: *Tokenizer, end: usize) void {
        var k = end - 1;
        while (t.input[k] & 0xC0 == 0x80) k -= 1;
        t.cur_start = k;
        t.current = utf8.decodeValid(t.input, &k);
    }

    // ----------------------------------------------------------------------
    // Input helpers

    fn consume(t: *Tokenizer) ?u21 {
        if (t.reconsume_flag) {
            t.reconsume_flag = false;
            return t.current;
        }
        if (t.pos < t.input.len) {
            t.cur_start = t.pos;
            t.current = utf8.decodeValid(t.input, &t.pos);
        } else {
            t.current = null;
        }
        return t.current;
    }

    fn reconsumeIn(t: *Tokenizer, s: State) void {
        t.reconsume_flag = true;
        t.state = s;
    }

    /// Position of the next input character, accounting for a pending reconsume.
    fn nextPos(t: *Tokenizer) usize {
        if (t.reconsume_flag and t.current != null) return t.cur_start;
        return t.pos;
    }

    /// If the upcoming input matches `s` (optionally ASCII case-insensitively),
    /// consumes it and returns true.
    fn consumeIfMatch(t: *Tokenizer, s: []const u8, case_insensitive: bool) bool {
        const start = t.nextPos();
        if (start + s.len > t.input.len) return false;
        for (s, 0..) |ch, i| {
            const a = t.input[start + i];
            if (case_insensitive) {
                if (std.ascii.toLower(a) != std.ascii.toLower(ch)) return false;
            } else if (a != ch) return false;
        }
        t.reconsume_flag = false;
        t.pos = start + s.len;
        t.cur_start = t.pos - 1;
        t.current = t.input[t.pos - 1];
        return true;
    }

    // ----------------------------------------------------------------------
    // Emitting

    fn emit(t: *Tokenizer, tok: Token) !void {
        try t.queue.append(t.gpa, tok);
    }

    fn emitChar(t: *Tokenizer, c: u21) !void {
        try t.emit(.{ .character = c });
    }

    fn emitEof(t: *Tokenizer) !void {
        try t.emit(.eof);
    }

    fn emitTemp(t: *Tokenizer) !void {
        var it = std.unicode.Utf8View.initUnchecked(t.temp.items).iterator();
        while (it.nextCodepoint()) |c| try t.emitChar(c);
    }

    /// Consumes the characters that follow up to one of `stops` (ASCII) or
    /// U+0000, appending them to `list` (as the state they are in would
    /// one by one; lower-casing changes only ASCII letters).
    fn appendRun(t: *Tokenizer, list: *std.ArrayList(u8), comptime stops: []const u8, comptime lower_case: bool) !void {
        if (t.reconsume_flag) return;
        var i = t.pos;
        scan: while (i < t.input.len) : (i += 1) {
            const c = t.input[i];
            if (c == 0) break;
            inline for (stops) |st| if (c == st) break :scan;
        }
        if (i == t.pos) return;
        try list.ensureUnusedCapacity(t.gpa, i - t.pos);
        if (lower_case) {
            for (t.input[t.pos..i]) |c| list.appendAssumeCapacity(std.ascii.toLower(c));
        } else list.appendSliceAssumeCapacity(t.input[t.pos..i]);
        t.pos = i;
        t.setCurrentBefore(i);
    }

    fn appendCp(t: *Tokenizer, list: *std.ArrayList(u8), c: u21) !void {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(c, &buf) catch blk: {
            // Surrogates cannot be encoded in UTF-8; store U+FFFD.
            break :blk std.unicode.utf8Encode(0xFFFD, &buf) catch unreachable;
        };
        try list.appendSlice(t.gpa, buf[0..n]);
    }

    fn newTag(t: *Tokenizer, is_end: bool) void {
        t.tag_is_end = is_end;
        t.tag_name.clearRetainingCapacity();
        t.tag_self_closing = false;
        t.attr_count = 0;
    }

    fn startAttribute(t: *Tokenizer) !void {
        if (t.attr_count == t.attrs.items.len) try t.attrs.append(t.gpa, .{});
        const a = &t.attrs.items[t.attr_count];
        a.name.clearRetainingCapacity();
        a.value.clearRetainingCapacity();
        a.dropped = false;
        t.attr_count += 1;
    }

    fn currentAttr(t: *Tokenizer) *RawAttribute {
        return &t.attrs.items[t.attr_count - 1];
    }

    /// Called when leaving the attribute name state: drop duplicate attributes.
    fn checkDuplicateAttribute(t: *Tokenizer) void {
        if (t.attr_count == 0) return;
        const cur = t.currentAttr();
        for (t.attrs.items[0 .. t.attr_count - 1]) |*a| {
            if (!a.dropped and std.mem.eql(u8, a.name.items, cur.name.items)) {
                cur.dropped = true;
                return;
            }
        }
    }

    fn emitTag(t: *Tokenizer) !void {
        t.emitted_attrs.clearRetainingCapacity();
        for (t.attrs.items[0..t.attr_count]) |*a| {
            if (a.dropped) continue;
            try t.emitted_attrs.append(t.gpa, .{ .name = a.name.items, .value = a.value.items });
        }
        const tag: Token.Tag = .{
            .name = t.tag_name.items,
            .attributes = t.emitted_attrs.items,
            .self_closing = t.tag_self_closing,
        };
        if (t.tag_is_end) {
            try t.emit(.{ .end_tag = tag });
        } else {
            try t.setLastStartTag(t.tag_name.items);
            try t.emit(.{ .start_tag = tag });
        }
    }

    fn isAppropriateEndTag(t: *Tokenizer) bool {
        return t.last_start_tag.items.len > 0 and std.mem.eql(u8, t.tag_name.items, t.last_start_tag.items);
    }

    fn newComment(t: *Tokenizer) void {
        t.comment.clearRetainingCapacity();
    }

    fn emitComment(t: *Tokenizer) !void {
        try t.emit(.{ .comment = t.comment.items });
    }

    fn newDoctype(t: *Tokenizer) void {
        t.dt_name.clearRetainingCapacity();
        t.dt_public.clearRetainingCapacity();
        t.dt_system.clearRetainingCapacity();
        t.dt_has_name = false;
        t.dt_has_public = false;
        t.dt_has_system = false;
        t.dt_force_quirks = false;
    }

    fn emitDoctype(t: *Tokenizer) !void {
        try t.emit(.{ .doctype = .{
            .name = if (t.dt_has_name) t.dt_name.items else null,
            .public_id = if (t.dt_has_public) t.dt_public.items else null,
            .system_id = if (t.dt_has_system) t.dt_system.items else null,
            .force_quirks = t.dt_force_quirks,
        } });
    }

    /// "Convert the temporary buffer to a comment".
    fn tempToComment(t: *Tokenizer) !void {
        t.comment.clearRetainingCapacity();
        try t.comment.append(t.gpa, '?');
        try t.comment.appendSlice(t.gpa, t.temp.items);
    }

    fn consumedAsAttribute(t: *Tokenizer) bool {
        return switch (t.return_state) {
            .attribute_value_double_quoted, .attribute_value_single_quoted, .attribute_value_unquoted => true,
            else => false,
        };
    }

    fn flushCharRef(t: *Tokenizer) !void {
        if (t.consumedAsAttribute()) {
            try t.currentAttr().value.appendSlice(t.gpa, t.temp.items);
        } else {
            try t.emitTemp();
        }
    }

    // ----------------------------------------------------------------------
    // The state machine

    fn isAsciiAlpha(c: u21) bool {
        return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
    }
    fn isAsciiUpper(c: u21) bool {
        return c >= 'A' and c <= 'Z';
    }
    fn isAsciiLower(c: u21) bool {
        return c >= 'a' and c <= 'z';
    }
    fn isAsciiDigit(c: u21) bool {
        return c >= '0' and c <= '9';
    }
    fn isAsciiAlnum(c: u21) bool {
        return isAsciiAlpha(c) or isAsciiDigit(c);
    }
    fn isAsciiHex(c: u21) bool {
        return isAsciiDigit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
    }
    fn isWs(c: u21) bool {
        return c == '\t' or c == '\n' or c == 0x0C or c == ' ';
    }
    fn lower(c: u21) u21 {
        return if (isAsciiUpper(c)) c + 0x20 else c;
    }

    /// Runs the state machine until at least one token was emitted.
    fn step(t: *Tokenizer) !void {
        const gpa = t.gpa;
        while (t.queue.items.len == 0) {
            switch (t.state) {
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
                .before_attribute_name => {
                    const c = t.consume();
                    if (c) |ch| {
                        if (isWs(ch)) continue;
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
                    if (isWs(c)) continue;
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
                    if (isWs(c)) continue;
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
                .before_doctype_public_identifier, .before_doctype_system_identifier => {
                    const public = t.state == .before_doctype_public_identifier;
                    const c = t.consume() orelse {
                        t.dt_force_quirks = true;
                        try t.emitDoctype();
                        return t.emitEof();
                    };
                    if (isWs(c)) continue;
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
                    if (isWs(c)) continue;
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
                    if (c != null and isWs(c.?)) continue;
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
                .character_reference => {
                    t.temp.clearRetainingCapacity();
                    try t.temp.append(gpa, '&');
                    const c = t.consume();
                    if (c != null and isAsciiAlnum(c.?)) {
                        t.reconsumeIn(.named_character_reference);
                    } else if (c == '#') {
                        try t.temp.append(gpa, '#');
                        t.state = .numeric_character_reference;
                    } else {
                        try t.flushCharRef();
                        t.reconsumeIn(t.return_state);
                    }
                },
                .named_character_reference => try t.namedCharacterReference(),
                .ambiguous_ampersand => {
                    const c = t.consume();
                    if (c != null and isAsciiAlnum(c.?)) {
                        if (t.consumedAsAttribute()) {
                            try t.currentAttr().value.append(gpa, @intCast(c.?));
                        } else {
                            try t.emitChar(c.?);
                        }
                    } else {
                        t.reconsumeIn(t.return_state);
                    }
                },
                .numeric_character_reference => {
                    t.char_ref_code = 0;
                    const c = t.consume();
                    if (c == 'x' or c == 'X') {
                        try t.temp.append(gpa, @intCast(c.?));
                        t.state = .hexadecimal_character_reference_start;
                    } else {
                        t.reconsumeIn(.decimal_character_reference_start);
                    }
                },
                .hexadecimal_character_reference_start, .decimal_character_reference_start => {
                    const hex = t.state == .hexadecimal_character_reference_start;
                    const c = t.consume();
                    if (c != null and (if (hex) isAsciiHex(c.?) else isAsciiDigit(c.?))) {
                        t.reconsumeIn(if (hex) .hexadecimal_character_reference else .decimal_character_reference);
                    } else {
                        try t.flushCharRef();
                        t.reconsumeIn(t.return_state);
                    }
                },
                .hexadecimal_character_reference => {
                    const c = t.consume();
                    if (c != null and isAsciiHex(c.?)) {
                        const v: u32 = @intCast(c.?);
                        const d: u32 = if (isAsciiDigit(c.?)) v - 0x30 else if (isAsciiUpper(c.?)) v - 0x37 else v - 0x57;
                        t.char_ref_code = @min(t.char_ref_code *| 16 +| d, 0x110000);
                    } else if (c == ';') {
                        t.state = .numeric_character_reference_end;
                    } else {
                        t.reconsumeIn(.numeric_character_reference_end);
                    }
                },
                .decimal_character_reference => {
                    const c = t.consume();
                    if (c != null and isAsciiDigit(c.?)) {
                        t.char_ref_code = @min(t.char_ref_code *| 10 +| (@as(u32, c.?) - 0x30), 0x110000);
                    } else if (c == ';') {
                        t.state = .numeric_character_reference_end;
                    } else {
                        t.reconsumeIn(.numeric_character_reference_end);
                    }
                },
                .numeric_character_reference_end => {
                    var code = t.char_ref_code;
                    if (code == 0 or code > 0x10FFFF or (code >= 0xD800 and code <= 0xDFFF)) {
                        code = 0xFFFD;
                    } else if (code >= 0x80 and code <= 0x9F) {
                        code = c1Replacement(code);
                    }
                    t.temp.clearRetainingCapacity();
                    try t.appendCp(&t.temp, @intCast(code));
                    try t.flushCharRef();
                    t.state = t.return_state;
                },
            }
        }
    }

    fn startIdentifier(t: *Tokenizer, public: bool, quote: u21) void {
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

    fn namedCharacterReference(t: *Tokenizer) !void {
        const start = t.nextPos();
        t.reconsume_flag = false;
        var buf: [entities.max_name_len]u8 = undefined;
        var n: usize = 0;
        while (n < buf.len and start + n < t.input.len) : (n += 1) {
            const c = t.input[start + n];
            if (c > 0x7F) break;
            buf[n] = c;
            if (c == ';') {
                n += 1;
                break;
            }
            if (!isAsciiAlnum(c)) break;
        }
        var len = n;
        while (len > 0) : (len -= 1) {
            if (entities.map.get(buf[0..len])) |cps| {
                t.pos = start + len;
                t.cur_start = t.pos - 1;
                t.current = t.input[t.pos - 1];
                try t.temp.appendSlice(t.gpa, buf[0..len]);
                const last = buf[len - 1];
                const next_char: ?u21 = if (t.pos < t.input.len) t.input[t.pos] else null;
                if (t.consumedAsAttribute() and last != ';' and next_char != null and
                    (next_char.? == '=' or isAsciiAlnum(next_char.?)))
                {
                    try t.flushCharRef();
                    t.state = t.return_state;
                    return;
                }
                t.temp.clearRetainingCapacity();
                try t.appendCp(&t.temp, cps[0]);
                if (cps[1] != 0) try t.appendCp(&t.temp, cps[1]);
                try t.flushCharRef();
                t.state = t.return_state;
                return;
            }
        }
        // No match: nothing beyond "&" was consumed.
        t.pos = start;
        try t.flushCharRef();
        t.state = .ambiguous_ampersand;
    }
};

/// The first `a`, `b` or NUL in `s` from `from` on (or the end).
fn runEnd(s: []const u8, from: usize, comptime a: u8, comptime b: u8) usize {
    const n = 32;
    const V = @Vector(n, u8);
    var i = from;
    while (i + n <= s.len) : (i += n) {
        const v = @as(*align(1) const V, @ptrCast(s[i..].ptr)).*;
        const stop = (v == @as(V, @splat(a))) | (v == @as(V, @splat(b))) | (v == @as(V, @splat(0)));
        const bits: u32 = @bitCast(stop);
        if (bits != 0) return i + @ctz(bits);
    }
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == a or c == b or c == 0) break;
    }
    return i;
}

fn c1Replacement(code: u32) u32 {
    return switch (code) {
        0x80 => 0x20AC,
        0x82 => 0x201A,
        0x83 => 0x0192,
        0x84 => 0x201E,
        0x85 => 0x2026,
        0x86 => 0x2020,
        0x87 => 0x2021,
        0x88 => 0x02C6,
        0x89 => 0x2030,
        0x8A => 0x0160,
        0x8B => 0x2039,
        0x8C => 0x0152,
        0x8E => 0x017D,
        0x91 => 0x2018,
        0x92 => 0x2019,
        0x93 => 0x201C,
        0x94 => 0x201D,
        0x95 => 0x2022,
        0x96 => 0x2013,
        0x97 => 0x2014,
        0x98 => 0x02DC,
        0x99 => 0x2122,
        0x9A => 0x0161,
        0x9B => 0x203A,
        0x9C => 0x0153,
        0x9E => 0x017E,
        0x9F => 0x0178,
        else => code,
    };
}

test "tokenize simple tag" {
    const gpa = std.testing.allocator;
    const input = try preprocess(gpa, "<a href='x&amp;y'>hi</a>");
    defer input.deinit(gpa);
    var t = Tokenizer.init(gpa, input.text);
    defer t.deinit();
    const tok = try t.next();
    try std.testing.expectEqualStrings("a", tok.start_tag.name);
    try std.testing.expectEqualStrings("x&y", tok.start_tag.attributes[0].value);
    try std.testing.expectEqual(@as(u21, 'h'), (try t.next()).character);
}

test "preprocess: BOM, newlines and invalid UTF-8" {
    const gpa = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "\xEF\xBB\xBF\u{65E5}\u{672C}", "\u{65E5}\u{672C}" },
        .{ "a\r\nb\rc\r\r\nd\r", "a\nb\nc\n\nd\n" },
        .{ "\xE3\x81\r\n\xE3", "\u{FFFD}\n\u{FFFD}" },
        .{ "\xED\xA0\x80x\xF0\x9F\x98\x80\xC0\xAF", "\u{FFFD}\u{FFFD}\u{FFFD}x\u{1F600}\u{FFFD}\u{FFFD}" },
    };
    for (cases) |c| {
        const in = try preprocess(gpa, c[0]);
        defer in.deinit(gpa);
        try std.testing.expectEqualStrings(c[1], in.text);
    }
    // (Clean input is taken as it is.)
    const in = try preprocess(gpa, "<p>\u{65E5}</p>");
    try std.testing.expect(in.owned == null);
}
