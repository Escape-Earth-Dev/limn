//! Tests of src/css/values.zig.

const std = @import("std");
const limn = @import("limn");
const values = limn.css.values;

test "Easing's declarations compile" {
    std.testing.refAllDecls(values.Easing);
}
