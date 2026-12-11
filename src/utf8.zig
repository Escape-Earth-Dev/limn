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

/// The code point at `bytes[i.*]` of text known to be valid UTF-8,
/// advancing `i.*` past it.
pub inline fn decodeValid(bytes: []const u8, i: *usize) u21 {
    const b0 = bytes[i.*];
    if (b0 < 0x80) {
        i.* += 1;
        return b0;
    }
    if (b0 < 0xE0) {
        defer i.* += 2;
        return (@as(u21, b0 & 0x1F) << 6) | (bytes[i.* + 1] & 0x3F);
    }
    if (b0 < 0xF0) {
        defer i.* += 3;
        return (@as(u21, b0 & 0x0F) << 12) | (@as(u21, bytes[i.* + 1] & 0x3F) << 6) | (bytes[i.* + 2] & 0x3F);
    }
    defer i.* += 4;
    return (@as(u21, b0 & 0x07) << 18) | (@as(u21, bytes[i.* + 1] & 0x3F) << 12) | (@as(u21, bytes[i.* + 2] & 0x3F) << 6) | (bytes[i.* + 3] & 0x3F);
}

/// Whether `s` is valid UTF-8 (as std.unicode.utf8ValidateSlice: no
/// surrogates, overlong forms or code points past U+10FFFF), 64 bytes at
/// a time.
pub fn isValid(s: []const u8) bool {
    return validBlocks(s, false);
}

/// Whether `s` is valid UTF-8 without a CR (text the HTML tokenizer can
/// take as it is).
pub fn isValidNoCr(s: []const u8) bool {
    return validBlocks(s, true);
}

const vec_len = 32;
const Vec = @Vector(vec_len, u8);
const BoolVec = @Vector(vec_len, bool);

/// Lanes of `v` moved up by `k`, the last `k` of `prev` coming in.
inline fn shifted(prev: Vec, v: Vec, comptime k: comptime_int) Vec {
    const mask = comptime blk: {
        var m: [vec_len]i32 = undefined;
        for (0..vec_len) |j| m[j] = if (j >= k) @intCast(j - k) else ~@as(i32, @intCast(vec_len - k + j));
        break :blk m;
    };
    return @shuffle(u8, v, prev, mask);
}

inline fn splat(b: u8) Vec {
    return @splat(b);
}

/// The bytes of block `v` (after `prev`) that make the text invalid: a
/// continuation byte where none is due or the other way around, bytes that
/// never occur, and second bytes out of their lead's range (overlong
/// forms, surrogates, past U+10FFFF).
inline fn blockErrors(prev: Vec, v: Vec, comptime reject_cr: bool) BoolVec {
    const p1 = shifted(prev, v, 1);
    const p2 = shifted(prev, v, 2);
    const p3 = shifted(prev, v, 3);
    const is_cont = (v >= splat(0x80)) & (v < splat(0xC0));
    const due = (p1 >= splat(0xC0)) | (p2 >= splat(0xE0)) | (p3 >= splat(0xF0));
    var e = is_cont != due;
    e = e | (v == splat(0xC0)) | (v == splat(0xC1)) | (v >= splat(0xF5));
    e = e | ((p1 == splat(0xE0)) & (v < splat(0xA0)));
    e = e | ((p1 == splat(0xED)) & (v > splat(0x9F)));
    e = e | ((p1 == splat(0xF0)) & (v < splat(0x90)));
    e = e | ((p1 == splat(0xF4)) & (v > splat(0x8F)));
    if (reject_cr) e = e | (v == splat('\r'));
    return e;
}

inline fn loadVec(p: []const u8) Vec {
    return @as(*align(1) const Vec, @ptrCast(p.ptr)).*;
}

inline fn anyHigh(v: Vec) bool {
    return @reduce(.Or, @as(@Vector(vec_len, i8), @bitCast(v)) < @as(@Vector(vec_len, i8), @splat(0)));
}

fn validBlocks(s: []const u8, comptime reject_cr: bool) bool {
    var prev: Vec = @splat(0);
    var err: BoolVec = @splat(false);
    // (Whether the last block ended inside a character.)
    var open = false;
    var i: usize = 0;
    while (i + 2 * vec_len <= s.len) : (i += 2 * vec_len) {
        const a = loadVec(s[i..]);
        const b = loadVec(s[i + vec_len ..]);
        const plain = if (reject_cr)
            !anyHigh(a | b) and !@reduce(.Or, (a == splat('\r')) | (b == splat('\r')))
        else
            !anyHigh(a | b);
        if (plain and !open) {
            prev = b;
            continue;
        }
        err = err | blockErrors(prev, a, reject_cr) | blockErrors(a, b, reject_cr);
        prev = b;
        const end = i + 2 * vec_len;
        open = s[end - 1] >= 0xC0 or s[end - 2] >= 0xE0 or s[end - 3] >= 0xF0;
    }
    // The rest, padded with NULs (a character cut off at the end isn't
    // followed by its continuation bytes).
    while (true) {
        var buf: [vec_len]u8 = @splat(0);
        const n = @min(vec_len, s.len - i);
        @memcpy(buf[0..n], s[i..][0..n]);
        const v: Vec = buf;
        err = err | blockErrors(prev, v, reject_cr);
        prev = v;
        i += n;
        if (n < vec_len) break;
    }
    return !@reduce(.Or, err);
}

/// Appends `s` to `list` as valid UTF-8: modified UTF-8's surrogate pairs
/// and C0 80 as the code points they mean, anything else invalid as
/// U+FFFD.
pub fn appendValid(list: *std.ArrayList(u8), gpa: Allocator, s: []const u8) Allocator.Error!void {
    if (isValid(s)) return list.appendSlice(gpa, s);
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
    if (isValid(s)) return s;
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

test "isValid agrees with std.unicode.utf8ValidateSlice" {
    var prng = std.Random.DefaultPrng.init(1);
    const r = prng.random();
    var buf: [200]u8 = undefined;
    const pieces = [_][]const u8{ "a", "\r", "\xE3\x81\x82", "\xF0\x9F\x98\x80", "\xC3\xA9", "\xED\x9F\xBF", "\xED\xA0\x80", "\xE0\x9F\x80", "\xE0\xA0\x80", "\xF0\x8F\xBF\xBF", "\xF0\x90\x80\x80", "\xF4\x8F\xBF\xBF", "\xF4\x90\x80\x80", "\xC0\x80", "\xC1\xBF", "\xC2\x80", "\x80", "\xBF", "\xFF", "\xF5\x80\x80\x80", "\xE3", "\xE3\x81", "\xF0\x9F", "\xF0\x9F\x98" };
    for (0..20_000) |_| {
        var len: usize = 0;
        const target = r.uintLessThan(usize, 150);
        while (len < target) {
            if (r.uintLessThan(u8, 3) != 0) {
                buf[len] = 'x';
                len += 1;
                continue;
            }
            const p = pieces[r.uintLessThan(usize, pieces.len)];
            if (len + p.len > buf.len) break;
            @memcpy(buf[len..][0..p.len], p);
            len += p.len;
        }
        const s = buf[0..len];
        const want = std.unicode.utf8ValidateSlice(s);
        try std.testing.expectEqual(want, isValid(s));
        try std.testing.expectEqual(want and std.mem.indexOfScalar(u8, s, '\r') == null, isValidNoCr(s));
    }
}
