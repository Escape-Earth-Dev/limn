const std = @import("std");
const limn = @import("limn");
const media = limn.css.media;
const parser = limn.css.parser;

test "media" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env: media.Env = .{ .width = 800, .height = 600 };
    const cases = [_]struct { []const u8, bool }{
        .{ "screen and (min-width: 600px)", true },
        .{ "(max-width: 600px)", false },
        .{ "(width >= 800px)", true },
        .{ "(400px < width < 700px)", false },
        .{ "print", false },
        .{ "not print", true },
        .{ "(orientation: landscape)", true },
        .{ "(prefers-color-scheme: dark)", false },
        .{ "(min-width: 40em) and (hover)", true },
        .{ "(foo: bar), screen", true },
        .{ "only screen and (min-aspect-ratio: 4/3)", true },
    };
    for (cases) |c| {
        const items = try parser.parseComponentValues(a, c[0]);
        const ml = try media.parseMediaList(a, items);
        try std.testing.expectEqual(c[1], ml.matches(env));
    }
}
