//! Tests of src/html/tokenizer.zig.

const std = @import("std");
const limn = @import("limn");
const preprocess = limn.html.tokenizer.preprocess;
const Tokenizer = limn.html.tokenizer.Tokenizer;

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
