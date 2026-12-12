const std = @import("std");
const limn = @import("limn");

/// The points of the first polygon clip of a page's display list (the
/// element's clip-path).
fn clipPolygon(v: *limn.View) ![]const [2]f32 {
    const f = try v.frame();
    for (f.list.commands) |c| {
        if (c == .push_clip and c.push_clip == .polygon) return c.push_clip.polygon.points;
    }
    return error.NoPolygon;
}

fn viewOf(fixed: *limn.text.FixedText, path: []const u8) !*limn.View {
    var buf: [256]u8 = undefined;
    const html = try std.fmt.bufPrint(&buf, "<body style='margin:0'><div style=\"width:200px;height:100px;background:red;clip-path:path('{s}')\"></div>", .{path});
    return limn.View.initHtml(std.testing.allocator, html, .{ .width = 400, .height = 300, .text = fixed.backend() });
}

test "flatten" {
    var fixed: limn.text.FixedText = .{};
    const a = try viewOf(&fixed, "M 0 0 L 120 0 L 60 60 Z");
    defer a.deinit();
    const pts = try clipPolygon(a);
    try std.testing.expectEqual(@as(usize, 3), pts.len);
    try std.testing.expectEqual(@as(f32, 60), pts[2][0]);
    // (Subpaths are separated by a NaN point.)
    const b = try viewOf(&fixed, "M0,0h10v10zm20,0h10v10z");
    defer b.deinit();
    const two = try clipPolygon(b);
    try std.testing.expect(std.math.isNan(two[3][0]) and std.math.isNan(two[3][1]));
}
