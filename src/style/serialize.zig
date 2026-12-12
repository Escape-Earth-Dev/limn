//! Serialization of computed values the way Blink's getComputedStyle prints
//! them (resolved values). Values that depend on layout (used margins,
//! transform matrices, origins) take the box geometry from `Resolved`.

const std = @import("std");
const v = @import("../css/values.zig");
const numeric = @import("../css/numeric.zig");
const color = @import("../css/color.zig");
const props = @import("../css/properties.zig");
const Id = props.Id;
const tokenizer = @import("../css/tokenizer.zig");
const ComputedStyle = @import("computed.zig").ComputedStyle;

const W = *std.Io.Writer;
const E = std.Io.Writer.Error;
const writeProp = @import("serialize_props.zig").writeProp;

pub const transformMatrix = @import("serialize_transform.zig").transformMatrix;

/// Layout information for resolved values.
pub const Resolved = struct {
    /// The element has a layout box (not display: none / contents, not a
    /// non-atomic inline): margins and paddings are reported as used px.
    has_box: bool = false,
    /// Border-box size (for transforms and origins).
    width: f32 = 0,
    height: f32 = 0,
    /// Used margins and paddings (top, right, bottom, left).
    margin: [4]f32 = .{ 0, 0, 0, 0 },
    padding: [4]f32 = .{ 0, 0, 0, 0 },
    /// The element is a flex or grid item (min-width/height: auto stays auto).
    flex_or_grid_item: bool = false,
    /// The element is rendered at all (for origins without a box).
    rendered: bool = false,
    /// Base URL that relative url()s are written relative to (unused: urls
    /// are printed as resolved).
    grid_columns: ?[]const f32 = null,
    grid_rows: ?[]const f32 = null,
    /// Explicit grid line names (one list per line), for the resolved value.
    grid_column_names: []const []const []const u8 = &.{},
    grid_row_names: []const []const []const u8 = &.{},
};

/// Formats like C's "%g" with 6 significant digits (Blink's number
/// serialization).
pub fn writeNumber(w: W, x_in: f64) E!void {
    var x = x_in;
    if (std.math.isNan(x)) return w.writeAll("NaN");
    if (std.math.isInf(x)) return w.writeAll(if (x > 0) "infinity" else "-infinity");
    if (x == 0) return w.writeAll("0");
    // Round to 6 significant digits.
    const exp = @floor(std.math.log10(@abs(x)));
    const scale = std.math.pow(f64, 10, 5 - exp);
    // (Below about 1e-303 the scale is infinite: as good as 0.)
    if (!std.math.isFinite(scale)) return w.writeAll("0");
    x = @round(x * scale) / scale;
    const exp2 = @floor(std.math.log10(@abs(x)));
    if (exp2 >= 6 or exp2 < -4) {
        // Exponent form: d.ddddde+XX
        const mant = x / std.math.pow(f64, 10, exp2);
        var buf: [32]u8 = undefined;
        var s = std.fmt.bufPrint(&buf, "{d:.5}", .{mant}) catch "0";
        if (std.mem.findScalar(u8, s, '.') != null) {
            while (s[s.len - 1] == '0') s = s[0 .. s.len - 1];
            if (s[s.len - 1] == '.') s = s[0 .. s.len - 1];
        }
        const e: i32 = @intFromFloat(exp2);
        try w.writeAll(s);
        try w.print("e{s}{d:0>2}", .{ if (e < 0) "-" else "+", @abs(e) });
        return;
    }
    var buf: [64]u8 = undefined;
    const decimals: usize = @intCast(@max(0, @as(i64, 5) - @as(i64, @intFromFloat(exp2))));
    var s = switch (@min(decimals, 12)) {
        inline 0...11 => |d| std.fmt.bufPrint(&buf, "{d:." ++ std.fmt.comptimePrint("{d}", .{d}) ++ "}", .{x}) catch "0",
        else => std.fmt.bufPrint(&buf, "{d:.12}", .{x}) catch "0",
    };
    if (std.mem.findScalar(u8, s, '.') != null) {
        while (s[s.len - 1] == '0') s = s[0 .. s.len - 1];
        if (s[s.len - 1] == '.') s = s[0 .. s.len - 1];
    }
    if (std.mem.eql(u8, s, "-0")) s = "0";
    try w.writeAll(s);
}

/// The effective zoom of the element being serialized: computed lengths
/// are reported unzoomed.
// zlinter-disable-next-line no_global_vars - set by write() around one property; passing it instead would add a parameter to every writer below
threadlocal var ser_zoom: f32 = 1;

pub fn px(w: W, x: f32) E!void {
    try writeNumber(w, if (ser_zoom != 1 and ser_zoom > 0) x / ser_zoom else x);
    try w.writeAll("px");
}

pub fn pct(w: W, x: f32) E!void {
    try writeNumber(w, x);
    try w.writeByte('%');
}

pub fn lp(w: W, l: v.LP) E!void {
    switch (l) {
        .px => |p| try px(w, p),
        .percent => |p| try pct(w, p),
        .calc => |n| try numeric.writeComputed(w, n.*),
    }
}

pub fn size(w: W, s: v.ComputedSize) E!void {
    switch (s) {
        .auto => try w.writeAll("auto"),
        .none => try w.writeAll("none"),
        .px => |p| try px(w, p),
        .percent => |p| try pct(w, p),
        .calc => |n| try numeric.writeComputed(w, n.*),
        .min_content => try w.writeAll("min-content"),
        .max_content => try w.writeAll("max-content"),
        .fit_content => try w.writeAll("fit-content"),
        .stretch => try w.writeAll("-webkit-fill-available"),
        .content => try w.writeAll("content"),
        .calc_size_fit_content => try w.writeAll("calc-size(fit-content, 1 * size)"),
    }
}

pub fn kw(w: W, e: anytype) E!void {
    const name = @tagName(e);
    var start: usize = 0;
    if (name.len > 0 and name[0] == '_') {
        try w.writeByte('-');
        start = 1;
    }
    for (name[start..]) |ch| try w.writeByte(if (ch == '_') '-' else ch);
}

pub fn col(w: W, c: v.CssColor) E!void {
    try color.write(w, c);
}

pub fn str(w: W, s: []const u8) E!void {
    try tokenizer.writeString(w, s);
}

pub fn url(w: W, u: []const u8) E!void {
    try w.writeAll("url(");
    try str(w, u);
    try w.writeByte(')');
}

pub fn list(w: W, items: anytype, comptime f: anytype) E!void {
    for (items, 0..) |x, i| {
        if (i > 0) try w.writeAll(", ");
        try f(w, x);
    }
}

/// A layer list repeated to `n` layers (background-* longhands are
/// reported per background-image layer).
pub fn layers(w: W, items: anytype, n: usize, comptime f: anytype) E!void {
    if (items.len == 0) return;
    const count = if (n > 0) n else items.len;
    for (0..count) |i| {
        if (i > 0) try w.writeAll(", ");
        try f(w, items[i % items.len]);
    }
}

/// Writes the resolved value of property `id`.
pub fn write(w: W, s: *const ComputedStyle, id: Id, r: Resolved) E!void {
    const saved = ser_zoom;
    ser_zoom = s.effective_zoom;
    defer ser_zoom = saved;
    switch (id) {
        inline else => |pid| try writeProp(pid, w, s, r),
    }
}
