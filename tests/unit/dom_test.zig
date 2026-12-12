//! Tests of src/dom.zig.

const std = @import("std");
const limn = @import("limn");
const Document = limn.Document;

test "insert and remove" {
    const doc = try Document.create(std.testing.allocator);
    defer doc.destroy();
    const a = try doc.createElement(.div, .html, "div");
    const b = try doc.createText("hi");
    const c = try doc.createElement(.span, .html, "span");
    a.appendChild(b);
    a.insertBefore(c, b);
    try std.testing.expect(a.first_child == c);
    try std.testing.expect(a.last_child == b);
    c.remove();
    try std.testing.expect(a.first_child == b);
    try std.testing.expect(b.prev_sibling == null);
}
