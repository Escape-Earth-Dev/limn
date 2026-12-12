const std = @import("std");
const limn = @import("limn");

/// The lines a textarea's text is painted in: [start, end) of each, in
/// characters of the value (the text commands show slices of one array).
fn paintedLines(list: *const limn.paint.DisplayList, out: *[4][2]usize) usize {
    var n: usize = 0;
    var first: ?[*]const u21 = null;
    for (list.commands) |c| {
        if (c != .text) continue;
        const t = c.text.text;
        const base = first orelse t.ptr;
        first = base;
        const start = t.ptr - base;
        if (n < out.len) out[n] = .{ start, start + t.len };
        n += 1;
    }
    return n;
}

test "wrapping" {
    // Every character 10px wide (16px * 0.625); a 35px wide field.
    var fixed: limn.text.FixedText = .{ .advance = 0.625 };
    const v = try limn.View.initHtml(std.testing.allocator, "<body style='margin:0'><textarea style='width:35px;padding:0;border:0;font-size:16px'>ab cd\ne</textarea>", .{ .width = 400, .height = 300, .text = fixed.backend() });
    defer v.deinit();
    const f = try v.frame();
    var lines: [4][2]usize = undefined;
    try std.testing.expectEqual(@as(usize, 3), paintedLines(f.list, &lines));
    try std.testing.expectEqual([2]usize{ 0, 3 }, lines[0]);
    try std.testing.expectEqual([2]usize{ 3, 5 }, lines[1]);
    try std.testing.expectEqual([2]usize{ 6, 7 }, lines[2]);
}
