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
        var m: [vec_len]i32 = @splat(0);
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
        const cp: u21 = if (s.len - i >= 2 and s[i] == 0xC0 and s[i + 1] == 0x80) blk: {
            i += 2;
            break :blk 0;
        } else if (surrogate(s, i)) |hi| blk: {
            if (surrogate(s, i + 3)) |lo| {
                if (hi < 0xDC00 and lo >= 0xDC00) {
                    i += 6;
                    break :blk 0x10000 + ((@as(u21, hi) - 0xD800) << 10) + (lo - 0xDC00);
                }
            }
            i += 3;
            break :blk 0xFFFD;
        } else decode(s, &i);
        var buf: [4]u8 = undefined;
        const n = encode(cp, &buf);
        try list.appendSlice(gpa, buf[0..n]);
    }
}

/// `s` as valid UTF-8 (see appendValid): `s` itself when it is, else a copy
/// in `gpa`.
pub fn valid(gpa: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (isValid(s)) return s;
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    try appendValid(&list, gpa, s);
    return list.toOwnedSlice(gpa);
}

/// Encodes `cp` as UTF-8 into `out` and returns its length; what UTF-8
/// can't encode (a surrogate, past U+10FFFF) as U+FFFD.
pub fn encode(cp: u21, out: *[4]u8) u3 {
    return std.unicode.utf8Encode(cp, out) catch {
        out[0..3].* = "\u{FFFD}".*;
        return 3;
    };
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
