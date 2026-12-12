const std = @import("std");
const limn = @import("limn");
const selector = limn.css.selector;

test "parse and match" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const list = try selector.parseListOpts(arena.allocator(), ":is(ol, ul) ul, input[type=\"hidden\" i]", .{});
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqual(@as(u10, 2), list[0].specificity.c);
    try std.testing.expectEqual(@as(u10, 1), list[1].specificity.b);

    const doc = try limn.html.parse(gpa, "<ol><li><ul id=x></ul></ol><input type=HIDDEN id=y><p class=a><b></b></p>", .{});
    defer doc.destroy();
    const body = doc.body().?;
    const ul = body.first_child.?.first_child.?.first_child.?;
    try std.testing.expect(selector.matches(list[0], ul));
    try std.testing.expect(selector.matches(list[1], body.first_child.?.next_sibling.?));
    const has = try selector.parseListOpts(arena.allocator(), "p:has(> b), .\\61 ", .{});
    try std.testing.expect(selector.matches(has[0], body.last_child.?));
    try std.testing.expect(selector.matches(has[1], body.last_child.?));
    const parent = try selector.parseListOpts(arena.allocator(), "p", .{});
    const nested = try selector.parseListOpts(arena.allocator(), "> b, &.a", .{ .nest_parent = parent });
    try std.testing.expect(selector.matches(nested[0], body.last_child.?.first_child.?));
    try std.testing.expect(selector.matches(nested[1], body.last_child.?));
}
