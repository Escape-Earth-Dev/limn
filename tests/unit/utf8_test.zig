//! Tests of src/utf8.zig.

const std = @import("std");
const limn = @import("limn");
const decode = limn.utf8.decode;
const valid = limn.utf8.valid;
const isValid = limn.utf8.isValid;
const isValidNoCr = limn.utf8.isValidNoCr;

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
        fill: while (len < target) {
            if (r.uintLessThan(u8, 3) != 0) {
                buf[len] = 'x';
                len += 1;
                continue :fill;
            }
            const p = pieces[r.uintLessThan(usize, pieces.len)];
            if (len + p.len > buf.len) break;
            @memcpy(buf[len..][0..p.len], p);
            len += p.len;
        }
        const s = buf[0..len];
        const want = std.unicode.utf8ValidateSlice(s);
        try std.testing.expectEqual(want, isValid(s));
        try std.testing.expectEqual(want and std.mem.findScalar(u8, s, '\r') == null, isValidNoCr(s));
    }
}
