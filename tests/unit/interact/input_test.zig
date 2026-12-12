//! Tests of the input a host gives the View (src/interact/input.zig).

const std = @import("std");
const limn = @import("limn");
const ReplaceText = limn.interact.input.ReplaceText;

test "replacements between texts" {
    const t = std.testing;
    // Autocorrect: "teh" becomes "the".
    var r = ReplaceText.between("teh cat", 3, "the cat", 3, 3);
    try t.expectEqual(@as(u32, 1), r.start);
    try t.expectEqual(@as(u32, 3), r.end);
    try t.expectEqualStrings("he", r.text);
    // Typing "a" into "aa" at the caret, not at the end.
    r = ReplaceText.between("aa", 1, "aaa", 2, 2);
    try t.expectEqual(@as(u32, 1), r.start);
    try t.expectEqual(@as(u32, 1), r.end);
    try t.expectEqualStrings("a", r.text);
    // A deleted multi-byte character goes whole.
    r = ReplaceText.between("caf\u{e9}\u{e9}", 7, "caf\u{e9}", 5, 5);
    try t.expectEqual(@as(u32, 5), r.start);
    try t.expectEqual(@as(u32, 7), r.end);
    try t.expectEqualStrings("", r.text);
    // Code points sharing a lead byte: the change takes the whole one.
    r = ReplaceText.between("x\u{e9}", 3, "x\u{e8}", 3, 3);
    try t.expectEqual(@as(u32, 1), r.start);
    try t.expectEqualStrings("\u{e8}", r.text);
    // Nothing changed.
    r = ReplaceText.between("same", 2, "same", 0, 4);
    try t.expectEqual(r.start, r.end);
    try t.expectEqualStrings("", r.text);
}
