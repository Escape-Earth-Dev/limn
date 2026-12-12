//! Tests of text editing in form fields (src/interact/editing.zig), through
//! the View.

const std = @import("std");
const limn = @import("limn");
const testing = std.testing;
const View = limn.View;
const Node = limn.Node;
const Modifiers = limn.interact.input.Modifiers;

/// The caret after `key` (with `mods`) is pressed in `field` holding `value`
/// with the caret at `at`.
fn caretAfter(v: *View, field: *Node, value: []const u8, at: u32, key: []const u8, mods: Modifiers) !u32 {
    try v.setControlValue(field, value);
    _ = try v.focusElement(field);
    const f = try v.doc.formState(field);
    f.selection_start = at;
    f.selection_end = at;
    try v.input(.{ .key_down = .{ .key = key, .mods = mods } });
    try v.input(.{ .key_up = .{ .key = key, .mods = mods } });
    try testing.expectEqual(f.selection_start, f.selection_end);
    return f.selection_start;
}

fn left(v: *View, field: *Node, value: []const u8, at: u32) !u32 {
    return caretAfter(v, field, value, at, "ArrowLeft", .{});
}

fn right(v: *View, field: *Node, value: []const u8, at: u32) !u32 {
    return caretAfter(v, field, value, at, "ArrowRight", .{});
}

test "the caret passes an emoji's sequence whole" {
    var fixed: limn.text.FixedText = .{};
    const v = try View.initHtml(testing.allocator, "<input id=i>", .{ .width = 400, .height = 300, .text = fixed.backend() });
    defer v.deinit();
    _ = try v.frame();
    const i = v.elementById("i").?;
    const family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}";
    const thumb = "\u{1F44D}\u{1F3FD}";
    const heart = "\u{2764}\u{FE0F}";
    const flag = "\u{1F1EC}\u{1F1E7}";
    for ([_][]const u8{ family, thumb, heart, flag, "e\u{0301}", "x" }) |one| {
        var buf: [64]u8 = undefined;
        const s = try std.fmt.bufPrint(&buf, "a{s}b", .{one});
        const end: u32 = @intCast(1 + one.len);
        try testing.expectEqual(@as(u32, 1), try left(v, i, s, end));
        try testing.expectEqual(end, try right(v, i, s, 1));
    }
    // Two flags are two pairs.
    const flags = flag ++ flag;
    try testing.expectEqual(@as(u32, flag.len), try left(v, i, flags, flags.len));
    try testing.expectEqual(@as(u32, 0), try left(v, i, flags, flag.len));
    try testing.expectEqual(@as(u32, flag.len), try right(v, i, flags, 0));
    try testing.expectEqual(@as(u32, flags.len), try right(v, i, flags, flag.len));
    // At the ends.
    try testing.expectEqual(@as(u32, 0), try left(v, i, thumb, thumb.len));
    try testing.expectEqual(@as(u32, thumb.len), try right(v, i, thumb, 0));
    // A selector with nothing before it can't run off the start.
    try testing.expectEqual(@as(u32, 0), try left(v, i, "\u{FE0F}", 3));
}

/// The selection a double click at `x` in `field` (holding `value`, its
/// characters 10px wide from its left edge) makes.
fn wordAt(v: *View, field: *Node, value: []const u8, x: f32) ![2]u32 {
    try v.setControlValue(field, value);
    _ = try v.frame();
    try v.input(.{ .pointer_down = .{ .x = x, .y = 10, .click_count = 2 } });
    try v.input(.{ .pointer_up = .{ .x = x, .y = 10, .click_count = 2 } });
    const f = try v.doc.formState(field);
    return .{ f.selection_start, f.selection_end };
}

test "word boundaries" {
    var fixed: limn.text.FixedText = .{};
    const v = try View.initHtml(testing.allocator, "<style>body{margin:0} input,textarea{display:block;font-size:20px;padding:0;border:0;margin:0;width:300px;height:30px}</style><input id=i><textarea id=t></textarea>", .{ .width = 400, .height = 300, .text = fixed.backend() });
    defer v.deinit();
    _ = try v.frame();
    const i = v.elementById("i").?;
    const ctrl: Modifiers = .{ .ctrl = true };
    const s = "ellzYo worl";
    try testing.expectEqual(@as(u32, 7), try caretAfter(v, i, s, 0, "ArrowRight", ctrl));
    try testing.expectEqual(@as(u32, 0), try caretAfter(v, i, s, 7, "ArrowLeft", ctrl));
    try testing.expectEqual(@as(u32, 11), try caretAfter(v, i, s, 7, "ArrowRight", ctrl));
    // A double click on a word selects it (with the spaces after it).
    try testing.expectEqual([2]u32{ 0, 3 }, try wordAt(v, i, "new", 11));
    try testing.expectEqual(@as(u32, 6), (try wordAt(v, i, "hello world", 21))[1]);
    try testing.expectEqual(@as(u32, 0), try caretAfter(v, v.elementById("t").?, "line1\nline2", 5, "ArrowLeft", ctrl));
}
