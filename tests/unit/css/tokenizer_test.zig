const std = @import("std");
const limn = @import("limn");
const tokenizer = limn.css.tokenizer;

test "tokenize" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const toks = try tokenizer.Tokenizer.all(arena.allocator(), "a{color:#f00;width:calc(10px + 5%)} /* c */ @media url(x.png) -1.5e2em \\31 23");
    try std.testing.expectEqualStrings("a", toks[0].ident);
    try std.testing.expect(toks[1] == .lbrace);
    try std.testing.expect(toks[4] == .hash);
    try std.testing.expectEqualStrings("calc", toks[8].function);
    var found_url = false;
    for (toks) |t| if (t == .url) {
        found_url = true;
        try std.testing.expectEqualStrings("x.png", t.url);
    };
    try std.testing.expect(found_url);
    const last = toks[toks.len - 1];
    try std.testing.expectEqualStrings("123", last.ident);
    var dim_ok = false;
    for (toks) |t| if (t == .dimension and std.mem.eql(u8, t.dimension.unit, "em")) {
        try std.testing.expectEqual(@as(f64, -150), t.dimension.num.value);
        dim_ok = true;
    };
    try std.testing.expect(dim_ok);
}

/// Where a lazy tokenizer ends the block whose contents are `s` (the index of
/// its `}` in `s`): it gives them as one `lazy_block` token after the `{`,
/// else null.
fn lazyEnd(s: []const u8) !?usize {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = try std.mem.concat(arena.allocator(), u8, &.{ "{", s });
    var t = tokenizer.Tokenizer.init(arena.allocator(), text);
    t.lazy = true;
    try std.testing.expect(try t.next() == .lbrace);
    const tok = try t.next();
    return if (tok == .lazy_block) tok.lazy_block.len else null;
}

test "lazy block end" {
    try std.testing.expectEqual(@as(?usize, 10), try lazyEnd("color: red} x"));
    try std.testing.expectEqual(@as(?usize, 30), try lazyEnd("b: url(a.b) c(d) [e] \"}\" /*}*/}"));
    try std.testing.expectEqual(@as(?usize, null), try lazyEnd("b: url(a}b) }"));
    try std.testing.expectEqual(@as(?usize, 21), try lazyEnd("background:url(a.png)}"));
    try std.testing.expectEqual(@as(?usize, null), try lazyEnd("  \n }"));
    try std.testing.expectEqual(@as(?usize, null), try lazyEnd("a { b } }"));
    try std.testing.expectEqual(@as(?usize, null), try lazyEnd("content: \"\\}\" }"));
    try std.testing.expectEqual(@as(?usize, null), try lazyEnd("a: (b } c) }"));
    try std.testing.expectEqual(@as(?usize, null), try lazyEnd("a: [b) }"));
    try std.testing.expectEqual(@as(?usize, null), try lazyEnd("@media x }"));
    try std.testing.expectEqual(@as(?usize, null), try lazyEnd("a: b /* } "));
    // `x-url(` is a function: its parentheses pair as usual.
    try std.testing.expectEqual(@as(?usize, 11), try lazyEnd("a: x-url(b)}"));
    // Long runs (the 16-byte scan).
    try std.testing.expectEqual(@as(?usize, 39), try lazyEnd("padding:0 0 0 0;margin:1px 2px 3px 4px;}"));
}
