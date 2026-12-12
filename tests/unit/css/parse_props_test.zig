//! Tests of src/css/parse_props.zig.

const std = @import("std");
const limn = @import("limn");
const parser = limn.css.parser;
const props = limn.css.properties;
const parse_props = limn.css.parse_props;

test "parse declarations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rules = try parser.parseStylesheet(a,
        \\x { margin: 1px 2px; border: 1px solid red; background: url(a.png) center / cover no-repeat, linear-gradient(to right, red 10%, blue);
        \\ font: italic bold 12px/1.5 "Segoe UI", sans-serif; flex: 1; grid-template: "a b" 10px "c d" / 1fr 2fr;
        \\ transition: opacity 1s ease-in 2s; animation: spin 2s infinite linear; transform: rotate(45deg) translate(10px, 50%);
        \\ color: var(--x); box-shadow: inset 0 0 3px 4px rgba(0,0,0,.5); grid-area: a / b; place-items: center;
        \\ list-style: square inside; text-decoration: underline wavy red; inset: 0; gap: 10px 20px; columns: 3 100px;
        \\ content: "a" counter(x, upper-roman) attr(title); width: calc(100% - 2em); --y: foo bar; display: inline flex; }
    );
    var decls: std.ArrayList(props.Declaration) = .empty;
    var customs: std.ArrayList(props.CustomDeclaration) = .empty;
    const q = rules[0].qualified;
    for (if (q.lazy) |body| try parser.parseLazyDeclarations(a, a, body) else q.decls) |d| {
        const before = decls.items.len;
        try parse_props.parseDeclaration(.{ .arena = a }, d, .{ .decls = &decls, .customs = &customs });
        if (decls.items.len == before and !std.mem.startsWith(u8, d.name, "--")) {
            std.log.err("failed to parse: {s}", .{d.name});
            return error.ParseFailed;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), customs.items.len);
}
