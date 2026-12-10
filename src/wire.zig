//! The display list as bytes, for renderers in other languages (the C ABI
//! hands these out): a compact little-endian encoding derived from the
//! Command types, described by a schema (`schemaJson()`, `limn schema`)
//! that decoders can be generated from.
//!
//! A list: the header, then the commands:
//!
//!   "LMDL" (4 bytes), version u16, flags u16 (0), schema hash u32,
//!   width f32, height f32, background u32 (RGBA), count u32,
//!   then `count` commands.
//!
//! A patch (frames that replaced part of the list):
//!
//!   "LMDP", version u16, flags u16, schema hash u32, count of parts u32,
//!   then per part: old_start u32, old_end u32, count u32, commands
//!   (commands old_start..old_end of the list before are replaced by these).
//!
//! Encoding of a value by type (no padding, no alignment):
//! - f32 and f64 as is; bool as u8 (0 or 1); integers in the smallest of
//!   u8/u16/u32/u64 (signed alike) that holds them (code points: u32);
//!   packed structs as their backing integer (colors: u32 = r | g<<8 |
//!   b<<16 | a<<24).
//! - enums as u8 (the field index; names in the schema).
//! - optionals: u8 (0: null, 1: present), then the value if present.
//! - []const u8: u32 byte length, then the bytes (UTF-8); other slices:
//!   u32 count, then the items. Arrays: the items.
//! - pointers: the value pointed to.
//! - structs: the fields in order (minus internal ones: links to layout
//!   boxes and DOM nodes, which mean nothing outside).
//! - tagged unions: u8 tag (the variant index), then the variant's value.

const std = @import("std");
const paint = @import("paint/display_list.zig");
const Box = @import("layout/box.zig").Box;
const dom = @import("dom.zig");

pub const version: u16 = 1;

const Error = error{OutOfMemory};

/// Whether a field's type is internal (not encoded).
fn internal(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional => |o| internal(o.child),
        .pointer => |p| p.size == .one and (p.child == Box or p.child == dom.Node),
        else => false,
    };
}

fn intBytes(comptime bits: u16) type {
    return if (bits <= 8) u8 else if (bits <= 16) u16 else if (bits <= 32) u32 else u64;
}

fn put(out: *std.ArrayList(u8), gpa: std.mem.Allocator, comptime I: type, x: I) Error!void {
    var b: [@sizeOf(I)]u8 = undefined;
    std.mem.writeInt(I, &b, x, .little);
    try out.appendSlice(gpa, &b);
}

/// Appends the encoding of `value` (of type T).
pub fn encode(out: *std.ArrayList(u8), gpa: std.mem.Allocator, comptime T: type, value: T) Error!void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool => try out.append(gpa, @intFromBool(value)),
        .float => |f| {
            if (f.bits == 32) try put(out, gpa, u32, @bitCast(value)) else try put(out, gpa, u64, @bitCast(@as(f64, value)));
        },
        .int => |i| {
            const U = intBytes(i.bits);
            const W = std.meta.Int(.unsigned, i.bits);
            try put(out, gpa, U, @as(U, @as(W, @bitCast(value))));
        },
        .@"enum" => try out.append(gpa, @intCast(enumIndex(T, value))),
        .optional => |o| {
            if (value) |x| {
                try out.append(gpa, 1);
                try encode(out, gpa, o.child, x);
            } else try out.append(gpa, 0);
        },
        .array => |a| for (value) |x| try encode(out, gpa, a.child, x),
        .pointer => |p| switch (p.size) {
            .slice => {
                try put(out, gpa, u32, @intCast(value.len));
                if (p.child == u8) {
                    try out.appendSlice(gpa, value);
                } else for (value) |x| try encode(out, gpa, p.child, x);
            },
            .one => try encode(out, gpa, p.child, value.*),
            else => @compileError("can't encode " ++ @typeName(T)),
        },
        .@"struct" => |s| {
            if (s.layout == .@"packed") {
                const B = s.backing_integer.?;
                return encode(out, gpa, B, @bitCast(value));
            }
            inline for (s.fields) |f| {
                if (comptime internal(f.type)) continue;
                try encode(out, gpa, f.type, @field(value, f.name));
            }
        },
        .@"union" => |u| {
            const Tag = u.tag_type orelse @compileError("untagged union " ++ @typeName(T));
            const tag = std.meta.activeTag(value);
            try out.append(gpa, @intCast(enumIndex(Tag, tag)));
            switch (value) {
                inline else => |payload, t| {
                    _ = t;
                    try encode(out, gpa, @TypeOf(payload), payload);
                },
            }
        },
        else => @compileError("can't encode " ++ @typeName(T)),
    }
}

fn enumIndex(comptime E: type, value: E) usize {
    inline for (@typeInfo(E).@"enum".fields, 0..) |f, i| {
        if (@intFromEnum(value) == f.value) return i;
    }
    unreachable;
}

/// Encodes a whole list (header and commands).
pub fn encodeList(out: *std.ArrayList(u8), gpa: std.mem.Allocator, list: *const paint.DisplayList) Error!void {
    try out.appendSlice(gpa, "LMDL");
    try put(out, gpa, u16, version);
    try put(out, gpa, u16, 0);
    try put(out, gpa, u32, schema_hash);
    try encode(out, gpa, f32, list.width);
    try encode(out, gpa, f32, list.height);
    try encode(out, gpa, @TypeOf(list.background), list.background);
    try put(out, gpa, u32, @intCast(list.commands.len));
    for (list.commands) |c| try encode(out, gpa, paint.Command, c);
}

/// A part of a list replaced by an update.
pub const Part = struct { old_start: u32, old_end: u32, commands: []const paint.Command };

/// Encodes a patch: parts of the list before replaced by new commands.
pub fn encodePatch(out: *std.ArrayList(u8), gpa: std.mem.Allocator, parts: []const Part) Error!void {
    try out.appendSlice(gpa, "LMDP");
    try put(out, gpa, u16, version);
    try put(out, gpa, u16, 0);
    try put(out, gpa, u32, schema_hash);
    try put(out, gpa, u32, @intCast(parts.len));
    for (parts) |p| {
        try put(out, gpa, u32, p.old_start);
        try put(out, gpa, u32, p.old_end);
        try put(out, gpa, u32, @intCast(p.commands.len));
        for (p.commands) |c| try encode(out, gpa, paint.Command, c);
    }
}

// ----------------------------------------------------------------------
// The schema

/// The named types the schema defines (structs, unions, enums), reachable
/// from Command.
fn collect(comptime T: type, comptime seen: []const type) []const type {
    comptime {
        switch (@typeInfo(T)) {
            .optional => |o| return collect(o.child, seen),
            .array => |a| return collect(a.child, seen),
            .pointer => |p| return if (p.child == u8 and p.size == .slice) seen else collect(p.child, seen),
            .@"struct" => |s| {
                if (s.layout == .@"packed") return seen;
                for (seen) |x| if (x == T) return seen;
                var acc: []const type = seen ++ [_]type{T};
                for (s.fields) |f| {
                    if (internal(f.type)) continue;
                    acc = collect(f.type, acc);
                }
                return acc;
            },
            .@"union" => |u| {
                for (seen) |x| if (x == T) return seen;
                var acc: []const type = seen ++ [_]type{T};
                for (u.fields) |f| acc = collect(f.type, acc);
                return acc;
            },
            .@"enum" => {
                for (seen) |x| if (x == T) return seen;
                return seen ++ [_]type{T};
            },
            else => return seen,
        }
    }
}

const named = blk: {
    @setEvalBranchQuota(1_000_000);
    break :blk collect(paint.Command, &.{});
};

/// A short name for a type: its declaration name, with the names of the
/// anonymous structs of Command's variants (Command.<variant>).
fn nameOf(comptime T: type) []const u8 {
    comptime {
        if (T == paint.Command) return "Command";
        for (@typeInfo(paint.Command).@"union".fields) |f| {
            if (f.type == T) return "Command." ++ f.name;
        }
        // Anonymous types: named after where they are (Parent.field).
        if (std.mem.indexOf(u8, @typeName(T), "__struct_") != null or std.mem.indexOf(u8, @typeName(T), "__union_") != null) {
            for (named) |P| switch (@typeInfo(P)) {
                inline .@"struct", .@"union" => |info| for (info.fields) |f| {
                    if (f.type == T) return nameOf(P) ++ "." ++ f.name;
                },
                else => {},
            };
        }
        // The declaration's name, with its file's when another type has
        // the same name.
        const short = lastPart(@typeName(T), 1);
        for (named) |O| {
            if (O != T and std.mem.eql(u8, lastPart(@typeName(O), 1), short)) return lastPart(@typeName(T), 2);
        }
        return short;
    }
}

/// The last `n` dot-separated parts of a type name.
fn lastPart(comptime full: []const u8, comptime n: usize) []const u8 {
    comptime {
        var i = full.len;
        var left = n;
        while (i > 0) : (i -= 1) {
            if (full[i - 1] == '.') {
                left -= 1;
                if (left == 0) break;
            }
        }
        return full[i..];
    }
}

/// How a type is written in the schema.
fn typeRef(comptime T: type) []const u8 {
    comptime {
        return switch (@typeInfo(T)) {
            .void => "\"void\"",
            .bool => "\"bool\"",
            .float => |f| if (f.bits == 32) "\"f32\"" else "\"f64\"",
            .int => |i| switch (intBytes(i.bits)) {
                u8 => if (i.signedness == .signed) "\"i8\"" else "\"u8\"",
                u16 => if (i.signedness == .signed) "\"i16\"" else "\"u16\"",
                u32 => if (i.signedness == .signed) "\"i32\"" else "\"u32\"",
                else => if (i.signedness == .signed) "\"i64\"" else "\"u64\"",
            },
            .optional => |o| "{\"optional\": " ++ typeRef(o.child) ++ "}",
            .array => |a| std.fmt.comptimePrint("{{\"array\": {s}, \"len\": {d}}}", .{ typeRef(a.child), a.len }),
            .pointer => |p| if (p.size == .slice)
                (if (p.child == u8) "\"string\"" else "{\"list\": " ++ typeRef(p.child) ++ "}")
            else
                typeRef(p.child),
            .@"struct" => |s| if (s.layout == .@"packed") typeRef(s.backing_integer.?) else "\"" ++ nameOf(T) ++ "\"",
            .@"union", .@"enum" => "\"" ++ nameOf(T) ++ "\"",
            else => @compileError("no schema for " ++ @typeName(T)),
        };
    }
}

fn definition(comptime T: type) []const u8 {
    comptime {
        var s: []const u8 = "\"" ++ nameOf(T) ++ "\": ";
        switch (@typeInfo(T)) {
            .@"struct" => |st| {
                s = s ++ "{\"struct\": [";
                var first = true;
                for (st.fields) |f| {
                    if (internal(f.type)) continue;
                    s = s ++ (if (first) "" else ", ") ++ "{\"name\": \"" ++ f.name ++ "\", \"type\": " ++ typeRef(f.type) ++ "}";
                    first = false;
                }
                s = s ++ "]}";
            },
            .@"union" => |u| {
                s = s ++ "{\"union\": [";
                for (u.fields, 0..) |f, i| s = s ++ (if (i > 0) ", " else "") ++ "{\"name\": \"" ++ f.name ++ "\", \"type\": " ++ typeRef(f.type) ++ "}";
                s = s ++ "]}";
            },
            .@"enum" => |e| {
                s = s ++ "{\"enum\": [";
                for (e.fields, 0..) |f, i| s = s ++ (if (i > 0) ", " else "") ++ "\"" ++ f.name ++ "\"";
                s = s ++ "]}";
            },
            else => unreachable,
        }
        return s;
    }
}

/// The schema of the encoding, as JSON: {"version", "hash", "root":
/// "Command", "types": {name: {"struct": [{name, type}...]} |
/// {"union": [{name, type}...]} | {"enum": [names...]}}}. Types are
/// "bool", "u8".."u64", "i8".."i64", "f32", "f64", "string", "void", a
/// type name, {"optional": t}, {"list": t} or {"array": t, "len": n}.
pub const schema_types: []const u8 = blk: {
    @setEvalBranchQuota(10_000_000);
    var s: []const u8 = "";
    for (named, 0..) |T, i| s = s ++ (if (i > 0) ",\n  " else "") ++ definition(T);
    break :blk s;
};

pub const schema_hash: u32 = blk: {
    @setEvalBranchQuota(10_000_000);
    break :blk std.hash.Crc32.hash(schema_types);
};

pub fn schemaJson(w: *std.Io.Writer) !void {
    try w.print("{{\"version\": {d}, \"hash\": {d}, \"root\": \"Command\", \"types\": {{\n  {s}\n}}}}\n", .{ version, schema_hash, schema_types });
}

test "a list encodes" {
    const gpa = std.testing.allocator;
    var cmds = [_]paint.Command{
        .{ .rect = .{ .rect = .{ .x = 1, .y = 2, .w = 3, .h = 4 }, .color = .rgb(255, 0, 0) } },
        .pop_clip,
    };
    const list: paint.DisplayList = .{ .commands = &cmds, .width = 10, .height = 20 };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try encodeList(&out, gpa, &list);
    try std.testing.expectEqualStrings("LMDL", out.items[0..4]);
    // Header (4 + 2 + 2 + 4 + 4 + 4 + 4 + 4 = 28), then the rect: tag, 4
    // floats, color, 8 radii floats; then pop_clip: its tag.
    try std.testing.expectEqual(@as(usize, 28 + 1 + 16 + 4 + 32 + 1), out.items.len);
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, out.items[24..28], .little));
}
