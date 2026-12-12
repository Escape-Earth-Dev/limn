//! HTML tokenizer, following the WHATWG HTML standard (13.2.5 Tokenization).
//!
//! The tokenizer works on preprocessed UTF-8 (valid, newlines normalized):
//! every character that means something to it is ASCII, so runs of text
//! are taken as the bytes they are and other characters decoded as they
//! come. The tree builder pulls tokens with `next()` and may switch the
//! tokenizer state in between (e.g. for RCDATA/RAWTEXT elements).

const std = @import("std");
const Allocator = std.mem.Allocator;
const utf8 = @import("../utf8.zig");
const tokenizer_tags = @import("tokenizer_tags.zig");
const tokenizer_markup = @import("tokenizer_markup.zig");
const tokenizer_charref = @import("tokenizer_charref.zig");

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
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    script_data_escaped_less_than_sign,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    script_data_escaped_end_tag_open,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    script_data_escaped_end_tag_name,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    script_data_double_escape_start,
    script_data_double_escaped,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    script_data_double_escaped_dash,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    script_data_double_escaped_dash_dash,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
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
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    comment_less_than_sign_bang_dash,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    comment_less_than_sign_bang_dash_dash,
    comment_end_dash,
    comment_end,
    comment_end_bang,
    doctype,
    before_doctype_name,
    doctype_name,
    after_doctype_name,
    after_doctype_public_keyword,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    before_doctype_public_identifier,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    doctype_public_identifier_double_quoted,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    doctype_public_identifier_single_quoted,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    after_doctype_public_identifier,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    between_doctype_public_and_system_identifiers,
    after_doctype_system_keyword,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    before_doctype_system_identifier,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    doctype_system_identifier_double_quoted,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    doctype_system_identifier_single_quoted,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    after_doctype_system_identifier,
    bogus_doctype,
    cdata_section,
    cdata_section_bracket,
    cdata_section_end,
    processing_instruction_open,
    processing_instruction_target,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    after_processing_instruction_target,
    processing_instruction_data,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    processing_instruction_questionable,
    character_reference,
    named_character_reference,
    ambiguous_ampersand,
    numeric_character_reference,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    hexadecimal_character_reference_start,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    decimal_character_reference_start,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
    hexadecimal_character_reference,
    decimal_character_reference,
    // zlinter-disable-next-line field_naming - the HTML spec's name for this tokenizer state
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
        const end = std.mem.findScalarPos(u8, bytes, i, '\r') orelse bytes.len;
        const part = bytes[i..end];
        if (utf8.isValid(part)) {
            try out.appendSlice(gpa, part);
        } else {
            var k: usize = 0;
            while (k < part.len) {
                const cp = utf8.decode(part, &k);
                var buf: [4]u8 = undefined;
                const n = utf8.encode(cp, &buf);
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
    fn setLastStartTag(t: *Tokenizer, name: []const u8) !void {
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
        // zlinter-disable-next-line require_exhaustive_enum_switch - over every tokenizer state: only the four text states have runs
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

    pub fn consume(t: *Tokenizer) ?u21 {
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

    pub fn reconsumeIn(t: *Tokenizer, s: State) void {
        t.reconsume_flag = true;
        t.state = s;
    }

    /// Position of the next input character, accounting for a pending reconsume.
    pub fn nextPos(t: *Tokenizer) usize {
        if (t.reconsume_flag and t.current != null) return t.cur_start;
        return t.pos;
    }

    /// If the upcoming input matches `s` (optionally ASCII case-insensitively),
    /// consumes it and returns true.
    pub fn consumeIfMatch(t: *Tokenizer, s: []const u8, case_insensitive: bool) bool {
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

    pub fn emit(t: *Tokenizer, tok: Token) !void {
        try t.queue.append(t.gpa, tok);
    }

    pub fn emitChar(t: *Tokenizer, c: u21) !void {
        try t.emit(.{ .character = c });
    }

    pub fn emitEof(t: *Tokenizer) !void {
        try t.emit(.eof);
    }

    pub fn emitTemp(t: *Tokenizer) !void {
        var it = std.unicode.Utf8View.initUnchecked(t.temp.items).iterator();
        while (it.nextCodepoint()) |c| try t.emitChar(c);
    }

    /// Consumes the characters that follow up to one of `stops` (ASCII) or
    /// U+0000, appending them to `list` (as the state they are in would
    /// one by one; lower-casing changes only ASCII letters).
    pub fn appendRun(t: *Tokenizer, list: *std.ArrayList(u8), comptime stops: []const u8, comptime lower_case: bool) !void {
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

    pub fn appendCp(t: *Tokenizer, list: *std.ArrayList(u8), c: u21) !void {
        var buf: [4]u8 = undefined;
        // (Surrogates can't be encoded in UTF-8: stored as U+FFFD.)
        const n = utf8.encode(c, &buf);
        try list.appendSlice(t.gpa, buf[0..n]);
    }

    pub fn newTag(t: *Tokenizer, is_end: bool) void {
        t.tag_is_end = is_end;
        t.tag_name.clearRetainingCapacity();
        t.tag_self_closing = false;
        t.attr_count = 0;
    }

    pub fn startAttribute(t: *Tokenizer) !void {
        if (t.attr_count == t.attrs.items.len) try t.attrs.append(t.gpa, .{});
        const a = &t.attrs.items[t.attr_count];
        a.name.clearRetainingCapacity();
        a.value.clearRetainingCapacity();
        a.dropped = false;
        t.attr_count += 1;
    }

    pub fn currentAttr(t: *Tokenizer) *RawAttribute {
        return &t.attrs.items[t.attr_count - 1];
    }

    /// Called when leaving the attribute name state: drop duplicate attributes.
    pub fn checkDuplicateAttribute(t: *Tokenizer) void {
        if (t.attr_count == 0) return;
        const cur = t.currentAttr();
        for (t.attrs.items[0 .. t.attr_count - 1]) |*a| {
            if (!a.dropped and std.mem.eql(u8, a.name.items, cur.name.items)) {
                cur.dropped = true;
                return;
            }
        }
    }

    pub fn emitTag(t: *Tokenizer) !void {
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

    pub fn isAppropriateEndTag(t: *Tokenizer) bool {
        return t.last_start_tag.items.len > 0 and std.mem.eql(u8, t.tag_name.items, t.last_start_tag.items);
    }

    pub fn newComment(t: *Tokenizer) void {
        t.comment.clearRetainingCapacity();
    }

    pub fn emitComment(t: *Tokenizer) !void {
        try t.emit(.{ .comment = t.comment.items });
    }

    pub fn newDoctype(t: *Tokenizer) void {
        t.dt_name.clearRetainingCapacity();
        t.dt_public.clearRetainingCapacity();
        t.dt_system.clearRetainingCapacity();
        t.dt_has_name = false;
        t.dt_has_public = false;
        t.dt_has_system = false;
        t.dt_force_quirks = false;
    }

    pub fn emitDoctype(t: *Tokenizer) !void {
        try t.emit(.{ .doctype = .{
            .name = if (t.dt_has_name) t.dt_name.items else null,
            .public_id = if (t.dt_has_public) t.dt_public.items else null,
            .system_id = if (t.dt_has_system) t.dt_system.items else null,
            .force_quirks = t.dt_force_quirks,
        } });
    }

    /// "Convert the temporary buffer to a comment".
    pub fn tempToComment(t: *Tokenizer) !void {
        t.comment.clearRetainingCapacity();
        try t.comment.append(t.gpa, '?');
        try t.comment.appendSlice(t.gpa, t.temp.items);
    }

    pub fn consumedAsAttribute(t: *Tokenizer) bool {
        // zlinter-disable-next-line require_exhaustive_enum_switch - over every tokenizer state: only the three attribute value states are true
        return switch (t.return_state) {
            .attribute_value_double_quoted, .attribute_value_single_quoted, .attribute_value_unquoted => true,
            else => false,
        };
    }

    pub fn flushCharRef(t: *Tokenizer) !void {
        if (t.consumedAsAttribute()) {
            try t.currentAttr().value.appendSlice(t.gpa, t.temp.items);
        } else {
            try t.emitTemp();
        }
    }

    // ----------------------------------------------------------------------
    // The state machine

    pub fn isAsciiAlpha(c: u21) bool {
        return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
    }
    pub fn isAsciiUpper(c: u21) bool {
        return c >= 'A' and c <= 'Z';
    }
    fn isAsciiLower(c: u21) bool {
        return c >= 'a' and c <= 'z';
    }
    pub fn isAsciiDigit(c: u21) bool {
        return c >= '0' and c <= '9';
    }
    pub fn isAsciiAlnum(c: u21) bool {
        return isAsciiAlpha(c) or isAsciiDigit(c);
    }
    pub fn isAsciiHex(c: u21) bool {
        return isAsciiDigit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
    }
    pub fn isWs(c: u21) bool {
        return c == '\t' or c == '\n' or c == 0x0C or c == ' ';
    }
    pub fn lower(c: u21) u21 {
        return if (isAsciiUpper(c)) c + 0x20 else c;
    }

    /// Runs the state machine until at least one token was emitted.
    fn step(t: *Tokenizer) !void {
        while (t.queue.items.len == 0) {
            // (By group of states, each inlined: as one switch.)
            switch (t.state) {
                inline .data, .rcdata, .rawtext, .script_data, .plaintext, .tag_open, .end_tag_open => |s| try @call(.always_inline, stepData, .{ t, s }),
                inline .tag_name, .rcdata_less_than_sign, .rawtext_less_than_sign, .rcdata_end_tag_open, .rawtext_end_tag_open, .script_data_end_tag_open, .script_data_escaped_end_tag_open, .rcdata_end_tag_name, .rawtext_end_tag_name, .script_data_end_tag_name, .script_data_escaped_end_tag_name => |s| try @call(.always_inline, stepTagName, .{ t, s }),
                inline .script_data_less_than_sign, .script_data_escape_start, .script_data_escape_start_dash, .script_data_escaped, .script_data_escaped_dash, .script_data_escaped_dash_dash, .script_data_escaped_less_than_sign, .script_data_double_escape_start, .script_data_double_escape_end => |s| try @call(.always_inline, stepScriptEscaped, .{ t, s }),
                inline .script_data_double_escaped, .script_data_double_escaped_dash, .script_data_double_escaped_dash_dash, .script_data_double_escaped_less_than_sign => |s| try @call(.always_inline, stepScriptDoubleEscaped, .{ t, s }),
                inline .before_attribute_name, .attribute_name, .after_attribute_name, .before_attribute_value, .attribute_value_double_quoted, .attribute_value_single_quoted, .attribute_value_unquoted, .after_attribute_value_quoted => |s| try @call(.always_inline, stepAttribute, .{ t, s }),
                inline .self_closing_start_tag, .bogus_comment, .markup_declaration_open, .comment_start, .comment_start_dash, .comment => |s| try @call(.always_inline, stepComment, .{ t, s }),
                inline .comment_less_than_sign, .comment_less_than_sign_bang, .comment_less_than_sign_bang_dash, .comment_less_than_sign_bang_dash_dash, .comment_end_dash, .comment_end, .comment_end_bang => |s| try @call(.always_inline, stepCommentEnd, .{ t, s }),
                inline .doctype, .before_doctype_name, .doctype_name, .after_doctype_name, .after_doctype_public_keyword, .after_doctype_system_keyword => |s| try @call(.always_inline, stepDoctype, .{ t, s }),
                inline .before_doctype_public_identifier, .before_doctype_system_identifier, .doctype_public_identifier_double_quoted, .doctype_public_identifier_single_quoted, .doctype_system_identifier_double_quoted, .doctype_system_identifier_single_quoted, .after_doctype_public_identifier, .between_doctype_public_and_system_identifiers, .after_doctype_system_identifier, .bogus_doctype => |s| try @call(.always_inline, stepDoctypeIds, .{ t, s }),
                inline .cdata_section, .cdata_section_bracket, .cdata_section_end, .processing_instruction_open, .processing_instruction_target, .after_processing_instruction_target, .processing_instruction_data, .processing_instruction_questionable => |s| try @call(.always_inline, stepCdataPi, .{ t, s }),
                inline .character_reference, .named_character_reference, .ambiguous_ampersand, .numeric_character_reference, .hexadecimal_character_reference_start, .decimal_character_reference_start, .hexadecimal_character_reference, .decimal_character_reference, .numeric_character_reference_end => |s| try @call(.always_inline, stepCharRef, .{ t, s }),
            }
        }
    }

    // The states of text, tags and attributes (tokenizer_tags.zig)
    const stepData = tokenizer_tags.stepData;
    const stepTagName = tokenizer_tags.stepTagName;
    const stepScriptEscaped = tokenizer_tags.stepScriptEscaped;
    const stepScriptDoubleEscaped = tokenizer_tags.stepScriptDoubleEscaped;
    const stepAttribute = tokenizer_tags.stepAttribute;

    // The states of comments, doctypes, CDATA and processing instructions (tokenizer_markup.zig)
    const stepComment = tokenizer_markup.stepComment;
    const stepCommentEnd = tokenizer_markup.stepCommentEnd;
    const stepDoctype = tokenizer_markup.stepDoctype;
    const stepDoctypeIds = tokenizer_markup.stepDoctypeIds;
    const stepCdataPi = tokenizer_markup.stepCdataPi;
    pub const startIdentifier = tokenizer_markup.startIdentifier;

    // The character reference states (tokenizer_charref.zig)
    const stepCharRef = tokenizer_charref.stepCharRef;
    pub const namedCharacterReference = tokenizer_charref.namedCharacterReference;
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
