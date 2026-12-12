//! Unit tests of src/html, src/dom.zig, src/utf8.zig, src/chunk_arena.zig.

test {
    _ = @import("html/parser_test.zig");
    _ = @import("html/tag_test.zig");
    _ = @import("html/tokenizer_test.zig");
    _ = @import("dom_test.zig");
    _ = @import("utf8_test.zig");
    _ = @import("chunk_arena_test.zig");
}
