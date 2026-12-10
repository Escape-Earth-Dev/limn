//! Line break opportunities, mirroring Blink's LazyLineBreakIterator for
//! `word-break: normal`: breaks after runs of spaces, Blink's fast pair table
//! for ASCII, and UAX #14 pair rules (as ICU applies them) elsewhere.

const std = @import("std");

/// Spaces that Blink treats as breakable (space, tab, line feed).
pub fn isBreakableSpace(c: u21) bool {
    return c == ' ' or c == '\t' or c == '\n';
}

/// Whether a line may break before `cur`, given the two preceding characters.
/// Callers handle spaces: there is never a break before a breakable space, and
/// always one after a run of them.
pub fn canBreakBefore(last_last: u21, last: u21, cur: u21) bool {
    if (last < 0x21 or cur < 0x21) return false;
    if (last == '-') {
        if (cur <= 0x7F) {
            if (std.ascii.isDigit(@intCast(cur))) {
                return last_last <= 0x7F and std.ascii.isAlphanumeric(@intCast(last_last));
            }
        } else {
            return pairBreak(classOf(last), classOf(cur));
        }
    }
    if (last <= 0x7F and cur <= 0x7F) return asciiPair(@intCast(last), @intCast(cur));
    return pairBreak(classOf(last), classOf(cur));
}

/// Blink's `LineBreakData::FillAscii()` table.
fn asciiPair(a: u8, b: u8) bool {
    // Rows that never allow a break after them.
    switch (a) {
        '$', '\'', '(', '/', '<', '@', '[', '{', 0x7F => return false,
        '0'...'9', 'A'...'Z', 'a'...'z', '^'...'`' => {
            return false;
        },
        else => {},
    }
    // Columns that never allow a break before them.
    switch (b) {
        '!', ')', ',', '.', '/', ':', ';', '?', ']', '}' => return false,
        else => {},
    }
    if (a == '-') {
        if (b == '$') return false;
        if (b >= '0' and b <= '9') return false;
        return true;
    }
    if (a == '?') {
        if (b == '"' or b == '\'') return false;
        return true;
    }
    return b == '(' or b == '<' or b == '[' or b == '{';
}

pub const Class = enum {
    AL, BA, BB, B2, BK, CB, CL, CM, CP, CR, EX, GL, HL, HY, ID, IN, IS, LF,
    NS, NU, OP, PO, PR, QU, SP, SY, WJ, ZW, ZWJ, RI, EB, EM, H2, H3, JL, JV, JT,
};

pub fn classOf(c: u21) Class {
    // CJK brackets and fullwidth punctuation (inside the ideograph ranges below).
    switch (c) {
        0x3008, 0x300A, 0x300C, 0x300E, 0x3010, 0x3014, 0x3016, 0x3018, 0x301A, 0x301D, 0xFF08, 0xFF3B, 0xFF5B, 0xFF5F, 0xFF62 => return .OP,
        0x3009, 0x300B, 0x300D, 0x300F, 0x3011, 0x3015, 0x3017, 0x3019, 0x301B, 0x301E, 0x301F, 0xFF09, 0xFF3D, 0xFF5D, 0xFF60, 0xFF63 => return .CL,
        0xFF01, 0xFF1F => return .EX,
        0xFF1A, 0xFF1B => return .NS,
        else => {},
    }
    return switch (c) {
        0x09 => .BA,
        0x0A => .LF,
        0x0D => .CR,
        0x0B, 0x0C, 0x2028, 0x2029 => .BK,
        0x20 => .SP,
        '!', '?' => .EX,
        '"', '\'' => .QU,
        '#', '&', '*', '=', '>', '@', '^', '_', '`', '~', '<' => .AL,
        '$', '+', '\\' => .PR,
        '%' => .PO,
        '(', '[', '{' => .OP,
        ')', ']' => .CP,
        '}' => .CL,
        ',', '.', ':', ';' => .IS,
        '-' => .HY,
        '/' => .SY,
        '0'...'9' => .NU,
        '|' => .BA,
        0xA0, 0x202F, 0x2007, 0x2011, 0x0F0C => .GL,
        0xA1, 0xBF => .OP,
        0xA2, 0xB0, 0x2030, 0x2031, 0x2032, 0x2033, 0x2103, 0x2109 => .PO,
        0xA3, 0xA4, 0xA5, 0xB1, 0x20A0...0x20CF, 0x2116, 0x2212, 0x2213 => .PR,
        0xAB, 0xBB, 0x2018, 0x2019, 0x201B, 0x201C, 0x201D, 0x201F, 0x2039, 0x203A, 0x275B...0x275E => .QU,
        0xAD, 0x2010, 0x2012, 0x2013, 0x1680, 0x2000...0x2006, 0x2008...0x200A, 0x205F => .BA,
        0xB4, 0x2C8, 0x2CC, 0x2DF => .BB,
        0x2014 => .B2,
        0x200B => .ZW,
        0x200D => .ZWJ,
        0x2060, 0xFEFF => .WJ,
        0x2024, 0x2025, 0x2026, 0xFE19 => .IN,
        0x203C, 0x203D, 0x2047...0x2049, 0x3005, 0x301C, 0x303B, 0x30FB, 0x30FD => .NS,
        0x0300...0x036F, 0x1AB0...0x1AFF, 0x1DC0...0x1DFF, 0x20D0...0x20FF, 0xFE20...0xFE2F => .CM,
        0xFFFC => .CB,
        0x3001, 0x3002, 0xFF0C, 0xFF0E => .CL,
        0x2E80...0x3000, 0x3003...0x3004, 0x3006...0x301B, 0x301D...0x303A, 0x303C...0x30FA, 0x30FC, 0x30FE...0x4DBF, 0x4E00...0x9FFF, 0xA000...0xA4CF, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF01...0xFF0B, 0xFF0D, 0xFF0F...0xFF60, 0xFFE0...0xFFE6, 0x20000...0x3FFFD => .ID,
        0xAC00...0xD7A3 => .H2,
        0x1F1E6...0x1F1FF => .RI,
        else => .AL,
    };
}

fn in(c: Class, comptime set: []const Class) bool {
    inline for (set) |s| if (c == s) return true;
    return false;
}

pub const Mode = enum { normal, break_all, keep_all };

/// Like canBreakBefore, for word-break: break-all (letters and digits break
/// like ideographs) and keep-all (no breaks between ideographs).
pub fn canBreakBeforeMode(last_last: u21, last: u21, cur: u21, mode: Mode) bool {
    if (mode == .normal) return canBreakBefore(last_last, last, cur);
    if (last < 0x21 or cur < 0x21) return false;
    const map = struct {
        fn f(c: Class, m: Mode) Class {
            return switch (m) {
                .break_all => switch (c) {
                    .AL, .HL, .NU, .H2, .H3, .JL, .JV, .JT => .ID,
                    else => c,
                },
                .keep_all => switch (c) {
                    .ID, .H2, .H3, .JL, .JV, .JT => .AL,
                    else => c,
                },
                .normal => c,
            };
        }
    }.f;
    return pairBreak(map(classOf(last), mode), map(classOf(cur), mode));
}

/// UAX #14 pair rules without space context (spaces are handled by the caller).
pub fn pairBreak(a: Class, b: Class) bool {
    if (in(b, &.{ .BK, .CR, .LF })) return false;
    if (in(a, &.{ .BK, .CR, .LF })) return true;
    if (b == .ZW) return false;
    if (a == .ZW) return true;
    if (a == .ZWJ) return false;
    if (b == .CM or b == .ZWJ) return false;
    if (a == .WJ or b == .WJ) return false;
    if (a == .GL) return false;
    if (b == .GL and !in(a, &.{ .BA, .HY })) return false;
    if (in(b, &.{ .CL, .CP, .EX, .IS, .SY })) return false;
    if (a == .OP) return false;
    if (a == .QU and b == .OP) return false;
    if (in(a, &.{ .CL, .CP }) and b == .NS) return false;
    if (a == .B2 and b == .B2) return false;
    if (a == .QU or b == .QU) return false;
    if (a == .CB or b == .CB) return true;
    if (in(b, &.{ .BA, .HY, .NS }) or a == .BB) return false;
    if (b == .IN) return false;
    if (in(a, &.{ .AL, .HL }) and b == .NU) return false;
    if (a == .NU and in(b, &.{ .AL, .HL })) return false;
    if (a == .PR and in(b, &.{ .ID, .EB, .EM })) return false;
    if (in(a, &.{ .ID, .EB, .EM }) and b == .PO) return false;
    if (in(a, &.{ .PR, .PO }) and in(b, &.{ .AL, .HL })) return false;
    if (in(a, &.{ .AL, .HL }) and in(b, &.{ .PR, .PO })) return false;
    if (in(a, &.{ .PR, .PO, .OP, .HY, .NU, .SY, .IS }) and b == .NU) return false;
    if (a == .NU and in(b, &.{ .NU, .SY, .IS, .CL, .CP, .PO, .PR })) return false;
    if (in(a, &.{ .CL, .CP }) and in(b, &.{ .PO, .PR })) return false;
    if (in(a, &.{ .AL, .HL }) and in(b, &.{ .AL, .HL })) return false;
    if (a == .IS and in(b, &.{ .AL, .HL })) return false;
    if (in(a, &.{ .AL, .HL, .NU }) and b == .OP) return false;
    if (a == .CP and in(b, &.{ .AL, .HL, .NU })) return false;
    if (a == .RI and b == .RI) return false;
    return true;
}

test "ascii pairs" {
    try std.testing.expect(canBreakBefore('d', '-', 'w'));
    try std.testing.expect(!canBreakBefore('a', '/', 'p'));
    try std.testing.expect(!canBreakBefore('h', 'a', '/'));
    try std.testing.expect(!canBreakBefore('x', 'a', 'b'));
    try std.testing.expect(!canBreakBefore(' ', '-', '1'));
    try std.testing.expect(canBreakBefore('a', '-', '1'));
}
