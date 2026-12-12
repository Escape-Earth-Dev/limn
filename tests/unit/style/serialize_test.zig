//! Tests of src/style/serialize.zig.

const std = @import("std");
const limn = @import("limn");
const serialize = limn.style.serialize;

test "number format" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try serialize.writeNumber(&w, 13.33333333);
    try w.writeByte(' ');
    try serialize.writeNumber(&w, 0.1234567);
    try w.writeByte(' ');
    try serialize.writeNumber(&w, 123456.7);
    try w.writeByte(' ');
    try serialize.writeNumber(&w, 1e7);
    try w.writeByte(' ');
    try serialize.writeNumber(&w, 0.707107);
    try std.testing.expectEqualStrings("13.3333 0.123457 123457 1e+07 0.707107", w.buffered());
}
