//! Unit tests of src/css (parse_props, values, properties, named_colors).

test {
    _ = @import("css/parse_props_test.zig");
    _ = @import("css/values_test.zig");
    _ = @import("css/named_colors_test.zig");
}
