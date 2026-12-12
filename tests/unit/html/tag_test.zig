//! Tests of src/html/tag.zig.

const std = @import("std");
const limn = @import("limn");
const Tag = limn.Tag;

test "tag lookup" {
    try std.testing.expectEqual(Tag.div, Tag.fromName("div"));
    try std.testing.expectEqual(Tag.@"var", Tag.fromName("var"));
    try std.testing.expectEqual(Tag.annotation_xml, Tag.fromName("annotation-xml"));
    try std.testing.expectEqual(Tag.unknown, Tag.fromName("custom-thing"));
}
