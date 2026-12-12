const std = @import("std");
const limn = @import("limn");
const resolve = limn.css.url.resolve;

test "resolve" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("assets/img/x.png", try resolve(a, "assets/style.css", "img/x.png"));
    try std.testing.expectEqualStrings("img/x.png", try resolve(a, "assets/style.css", "../img/x.png"));
    try std.testing.expectEqualStrings("file:///E:/a/b.png", try resolve(a, "file:///E:/a/c/d.html", "../b.png"));
    try std.testing.expectEqualStrings("http://x.org/y.png", try resolve(a, "a.css", "http://x.org/y.png"));
    try std.testing.expectEqualStrings("x.png", try resolve(a, "page.html", "x.png"));
}
