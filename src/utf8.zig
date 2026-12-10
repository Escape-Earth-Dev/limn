//! Lenient UTF-8. Text from outside (servers, clipboards, input methods)
//! isn't always valid: Android's JNI hands out modified UTF-8 (a code point
//! past U+FFFF as two encoded surrogates, NUL as C0 80), and text cut at a
//! byte count can end inside a character. What goes into the document is
//! made valid here (text, attribute values, field values), so the rest of
//! Limn can decode it as valid; decoders of raw input use `decode`.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The code point at `bytes[i.*]`, advancing `i.*` past it. A sequence that
/// isn't valid is U+FFFD (one for each maximal invalid part, as the WHATWG
/// decoder does), so this never fails.
pub fn decode(bytes: []const u8, i: *usize) u21 {
    const b0 = bytes[i.*];
    if (b0 < 0x80) {
        i.* += 1;
        return b0;
    }
    // (The second byte's range rules out overlong forms, surrogates and
    // code points past U+10FFFF.)
    const len: usize, const lo: u8, const hi: u8 = switch (b0) {
        0xC2...0xDF => .{ 2, 0x80, 0xBF },
        0xE0 => .{ 3, 0xA0, 0xBF },
        0xE1...0xEC, 0xEE...0xEF => .{ 3, 0x80, 0xBF },
        0xED => .{ 3, 0x80, 0x9F },
        0xF0 => .{ 4, 0x90, 0xBF },
        0xF1...0xF3 => .{ 4, 0x80, 0xBF },
        0xF4 => .{ 4, 0x80, 0x8F },
        else => {
            i.* += 1;
            return 0xFFFD;
        },
    };
    var cp: u21 = b0 & (@as(u8, 0x7F) >> @intCast(len));
    var k: usize = 1;
    while (k < len) : (k += 1) {
        if (i.* + k >= bytes.len) break;
        const b = bytes[i.* + k];
        if (b < (if (k == 1) lo else 0x80) or b > (if (k == 1) hi else 0xBF)) break;
        cp = (cp << 6) | (b & 0x3F);
    }
    i.* += k;
    return if (k == len) cp else 0xFFFD;
}

/// Appends `s` to `list` as valid UTF-8: modified UTF-8's surrogate pairs
/// and C0 80 as the code points they mean, anything else invalid as
/// U+FFFD.
pub fn appendValid(list: *std.ArrayList(u8), gpa: Allocator, s: []const u8) Allocator.Error!void {
    if (std.unicode.utf8ValidateSlice(s)) return list.appendSlice(gpa, s);
    try list.ensureUnusedCapacity(gpa, s.len);
    var i: usize = 0;
    while (i < s.len) {
        var cp: u21 = undefined;
        if (s.len - i >= 2 and s[i] == 0xC0 and s[i + 1] == 0x80) {
            cp = 0;
            i += 2;
        } else if (surrogate(s, i)) |hi| {
            if (surrogate(s, i + 3)) |lo| if (hi < 0xDC00 and lo >= 0xDC00) {
                cp = 0x10000 + ((@as(u21, hi) - 0xD800) << 10) + (lo - 0xDC00);
                i += 6;
            } else {
                cp = 0xFFFD;
                i += 3;
            } else {
                cp = 0xFFFD;
                i += 3;
            }
        } else cp = decode(s, &i);
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        try list.appendSlice(gpa, buf[0..n]);
    }
}

/// `s` as valid UTF-8 (see appendValid): `s` itself when it is, else a copy
/// in `gpa`.
pub fn valid(gpa: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(s)) return s;
    var list: std.ArrayList(u8) = .empty;
    try appendValid(&list, gpa, s);
    return list.toOwnedSlice(gpa);
}

/// `i` (clamped to `s`), back to the start of the character it's in.
pub fn charStart(s: []const u8, i: usize) usize {
    var k = @min(i, s.len);
    while (k > 0 and k < s.len and s[k] & 0xC0 == 0x80) k -= 1;
    return k;
}

/// The surrogate (U+D800 to U+DFFF) encoded at `s[i..]`, if one is.
fn surrogate(s: []const u8, i: usize) ?u16 {
    if (s.len < i + 3 or s[i] != 0xED or s[i + 1] < 0xA0 or s[i + 1] > 0xBF or s[i + 2] & 0xC0 != 0x80) return null;
    return 0xD000 | (@as(u16, s[i + 1] & 0x3F) << 6) | (s[i + 2] & 0x3F);
}

test "decoding invalid UTF-8 as the WHATWG decoder does" {
    const cases = [_]struct { []const u8, []const u21 }{
        .{ "a\x80b", &.{ 'a', 0xFFFD, 'b' } },
        .{ "a\xFFb", &.{ 'a', 0xFFFD, 'b' } },
        .{ "a\xE2\x82", &.{ 'a', 0xFFFD } },
        .{ "a\xF0\x9F\x98b", &.{ 'a', 0xFFFD, 'b' } },
        .{ "\xC0\xAF", &.{ 0xFFFD, 0xFFFD } },
        .{ "\xED\xA0\xBD", &.{ 0xFFFD, 0xFFFD, 0xFFFD } },
        .{ "\xF4\x90\x80\x80", &.{ 0xFFFD, 0xFFFD, 0xFFFD, 0xFFFD } },
        .{ "\u{E9}\u{1F600}", &.{ 0xE9, 0x1F600 } },
    };
    for (cases) |c| {
        var i: usize = 0;
        var k: usize = 0;
        while (i < c[0].len) : (k += 1) try std.testing.expectEqual(c[1][k], decode(c[0], &i));
        try std.testing.expectEqual(c[1].len, k);
    }
}

test "making text valid, modified UTF-8 as what it means" {
    const gpa = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "plain \u{1F600}", "plain \u{1F600}" },
        // (U+1F600 as JNI's GetStringUTFChars gives it, and NUL.)
        .{ "a\xED\xA0\xBD\xED\xB8\x80b", "a\u{1F600}b" },
        .{ "a\xC0\x80b", "a\x00b" },
        .{ "\xED\xA0\xBDx", "\u{FFFD}x" },
        .{ "\xED\xB8\x80\xED\xA0\xBD", "\u{FFFD}\u{FFFD}" },
        .{ "caf\xC3", "caf\u{FFFD}" },
        .{ "\x80\xFF", "\u{FFFD}\u{FFFD}" },
    };
    for (cases) |c| {
        const out = try valid(gpa, c[0]);
        defer if (out.ptr != c[0].ptr) gpa.free(out);
        try std.testing.expectEqualStrings(c[1], out);
        try std.testing.expect(std.unicode.utf8ValidateSlice(out));
    }
}
