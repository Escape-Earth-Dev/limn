const std = @import("std");
const limn = @import("limn");
const numeric = limn.css.numeric;
const parser = limn.css.parser;

test "calc" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = try parser.parseComponentValues(a, "calc(10% + 2 * 5px) min(1px, 2px)");
    var s = numeric.Stream.init(items);
    const n = s.lengthPercent(a).?;
    const l = numeric.evalNode(n.calc.*, null, null).?;
    try std.testing.expectEqual(@as(f64, 10), l.pct);
    try std.testing.expectEqual(@as(f64, 10), l.value);
    const m = s.length(a).?;
    try std.testing.expectEqual(@as(f64, 1), numeric.evalConstant(m).?);
}
