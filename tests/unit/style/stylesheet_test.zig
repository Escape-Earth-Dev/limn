//! Tests of src/style/stylesheet.zig.

const std = @import("std");
const limn = @import("limn");
const Stylesheet = limn.style.Stylesheet;

test "compile stylesheet" {
    var sheet = try Stylesheet.parse(std.testing.allocator,
        \\@layer base, theme;
        \\@media (min-width: 100px) { a { color: red } }
        \\@supports (display: grid) { b { display: grid } }
        \\@supports (display: bogus) { c { display: none } }
        \\.x { color: blue; &:hover { color: green } .y & { margin: 0 } @media print { color: black } }
        \\@layer theme { p { margin: 1px } }
        \\@keyframes spin { from { opacity: 0 } 50%, to { opacity: 1 } }
        \\@font-face { font-family: "Foo Bar"; src: url(foo.woff2) format("woff2"), local(Arial); font-weight: 100 900 }
    , .{ .base_url = "css/main.css" });
    defer sheet.deinit();
    try std.testing.expectEqual(@as(usize, 7), sheet.rules.len);
    try std.testing.expectEqual(@as(usize, 2), sheet.layers.len);
    try std.testing.expectEqual(@as(?u32, 1), sheet.rules[6].layer);
    try std.testing.expectEqual(@as(usize, 1), sheet.keyframes.len);
    try std.testing.expectEqual(@as(usize, 2), sheet.keyframes[0].frames.len);
    try std.testing.expectEqualStrings("css/foo.woff2", sheet.font_faces[0].sources[0].url.?);
}

test "lazy blocks" {
    var sheet = try Stylesheet.parse(std.testing.allocator,
        \\a { color: red; margin: 1px 2px }
        \\@media (min-width: 1px) { b { color: var(--x) } c { bogus: 1 } }
        \\d { color: blue; &:hover { color: green } }
    , .{});
    defer sheet.deinit();
    // (The block of c is kept until it is parsed: it matches and adds
    // nothing.)
    try std.testing.expectEqual(@as(usize, 5), sheet.rules.len);
    const a = sheet.rules[0].block;
    try std.testing.expect(a.lazy != null);
    a.ensure();
    try std.testing.expectEqual(@as(usize, 5), a.decls.len);
    sheet.rules[1].block.ensure();
    try std.testing.expectEqual(@as(usize, 1), sheet.rules[1].block.decls.len);
    try std.testing.expect(sheet.rules[1].block.decls[0].value == .unparsed);
    sheet.rules[2].block.ensure();
    try std.testing.expect(sheet.rules[2].block.isEmpty());
    // A block with nested rules is parsed at once.
    try std.testing.expect(sheet.rules[3].block.lazy == null);
    try std.testing.expectEqual(@as(usize, 1), sheet.rules[3].block.decls.len);
}
