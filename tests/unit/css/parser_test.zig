const std = @import("std");
const limn = @import("limn");
const parser = limn.css.parser;

test "parse stylesheet" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rules = try parser.parseStylesheet(a,
        \\@import "x.css";
        \\a, b > c { color: red !important; margin: 0 auto; &:hover { color: blue } }
        \\@media (min-width: 100px) { p { x: y } }
        \\--x { }
    );
    try std.testing.expectEqual(@as(usize, 4), rules.len);
    try std.testing.expectEqualStrings("import", rules[0].at.name);
    const q = rules[1].qualified;
    try std.testing.expectEqual(@as(usize, 2), q.decls.len);
    try std.testing.expect(q.decls[0].important);
    try std.testing.expectEqualStrings("margin", q.decls[1].name);
    try std.testing.expectEqual(@as(usize, 1), q.rules.len);
    try std.testing.expect(rules[2].at.block != null);
    var aw: std.Io.Writer.Allocating = .init(a);
    try parser.serialize(&aw.writer, q.decls[1].value);
    try std.testing.expectEqualStrings("0 auto", aw.written());
    // Non-integers: six significant digits, trailing zeros trimmed.
    aw.clearRetainingCapacity();
    try parser.writeNumber(&aw.writer, 1.0 / 3.0);
    try std.testing.expectEqualStrings("0.333333", aw.written());
    aw.clearRetainingCapacity();
    try parser.writeNumber(&aw.writer, 12.5);
    try std.testing.expectEqualStrings("12.5", aw.written());
}
