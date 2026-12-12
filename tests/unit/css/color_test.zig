const std = @import("std");
const limn = @import("limn");
const color = limn.css.color;
const parser = limn.css.parser;

test "colors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "rgba(0,0,0,.123)", "rgba(0, 0, 0, 0.12)" },
        .{ "rgb(10.4, 20.6, 30)", "rgb(10, 21, 30)" },
        .{ "hsl(120 50% 50% / 0.3)", "rgba(64, 191, 64, 0.3)" },
        .{ "oklch(70% 0.1 200)", "oklch(0.7 0.1 200)" },
        .{ "lab(50 20 30)", "lab(50 20 30)" },
        .{ "color(display-p3 1 0 0)", "color(display-p3 1 0 0)" },
        .{ "color-mix(in srgb, red, blue)", "color(srgb 0.5 0 0.5)" },
        .{ "#12345678", "rgba(18, 52, 86, 0.47)" },
        .{ "hwb(200 10% 20%)", "rgb(26, 145, 204)" },
        .{ "rgb(from red r g b / 50%)", "color(srgb 1 0 0 / 0.5)" },
    };
    for (cases) |cs| {
        const items = try parser.parseComponentValues(a, cs[0]);
        var s = limn.css.numeric.Stream.init(items);
        const spec = color.parse(a, &s) orelse return error.ParseFailed;
        var aw: std.Io.Writer.Allocating = .init(a);
        try color.write(&aw.writer, spec.resolve(color.CssColor.black, false));
        try std.testing.expectEqualStrings(cs[1], aw.written());
    }
}
