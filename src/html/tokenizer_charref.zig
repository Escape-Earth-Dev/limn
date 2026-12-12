//! HTML tokenizer states (13.2.5): character references, named and numeric.

const entities = @import("entities.zig");
const tokenizer = @import("tokenizer.zig");
const Tokenizer = tokenizer.Tokenizer;
const State = tokenizer.State;
const isAsciiUpper = Tokenizer.isAsciiUpper;
const isAsciiDigit = Tokenizer.isAsciiDigit;
const isAsciiAlnum = Tokenizer.isAsciiAlnum;
const isAsciiHex = Tokenizer.isAsciiHex;

/// step() in a state of one group: character references.
pub fn stepCharRef(t: *Tokenizer, comptime s: State) !void {
    const gpa = t.gpa;
    // zlinter-disable-next-line require_exhaustive_enum_switch - s is comptime: step() instantiates this only for the states listed here; any other is a compile error
    switch (s) {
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
        else => @compileError("stepCharRef: not one of its states"),
    }
}

pub fn namedCharacterReference(t: *Tokenizer) !void {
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
