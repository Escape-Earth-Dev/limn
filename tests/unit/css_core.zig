//! Unit tests of src/css (the rest).

test {
    _ = @import("css/color_test.zig");
    _ = @import("css/media_test.zig");
    _ = @import("css/numeric_test.zig");
    _ = @import("css/parser_test.zig");
    _ = @import("css/regex_test.zig");
    _ = @import("css/selector_test.zig");
    _ = @import("css/tokenizer_test.zig");
    _ = @import("css/url_test.zig");
}
