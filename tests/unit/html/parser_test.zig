//! Tests of src/html/parser.zig.

const std = @import("std");
const limn = @import("limn");
const Node = limn.Node;
const parse = limn.html.parse;
const parseFragment = limn.html.parseFragment;
const max_tree_depth = limn.html.parser.max_tree_depth;

test "parse basic document" {
    const gpa = std.testing.allocator;
    const doc = try parse(gpa, "<!DOCTYPE html><p>Hello<p>World", .{});
    defer doc.destroy();
    const body = doc.body().?;
    try std.testing.expect(body.first_child.?.isHtml(.p));
    try std.testing.expect(body.last_child.?.isHtml(.p));
}

test "a parsed tree is no deeper than 512" {
    const gpa = std.testing.allocator;
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(gpa);
    for (0..5000) |_| try html.appendSlice(gpa, "<div>");
    try html.appendSlice(gpa, "x");
    const doc = try parse(gpa, html.items, .{});
    defer doc.destroy();
    var deepest: usize = 0;
    var it: ?*Node = doc.root();
    while (it) |n| : (it = n.nextInTree(doc.root())) {
        var d: usize = 0;
        var x = n;
        while (x.parent) |up| : (x = up) d += 1;
        deepest = @max(deepest, d);
    }
    try std.testing.expect(deepest <= max_tree_depth + 1);
}

test "text with multi-byte characters before ASCII" {
    // (A code point takes up to 4 bytes: the ASCII after one mustn't run
    // past the room reserved for the text.)
    const gpa = std.testing.allocator;
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(gpa);
    for ([_]usize{ 1, 10, 100 }) |wide| {
        html.clearRetainingCapacity();
        try html.appendSlice(gpa, "<p>");
        for (0..wide) |_| try html.appendSlice(gpa, "\u{1F600}");
        for (0..400) |_| {
            try html.append(gpa, 'a');
            const parsed = try parseFragment(gpa, html.items, .{ .tag_name = "div" }, .{});
            defer parsed.document.destroy();
            const text = parsed.fragment.first_child.?.first_child.?.data.text.items;
            try std.testing.expectEqual(html.items.len - "<p>".len, text.len);
        }
    }
}
