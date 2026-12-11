//! Comparing computed styles: what kind of work a style change needs.
//! A change to paint-only properties keeps the layout valid (only the
//! display list has to be rebuilt); any other change needs a new layout.

const std = @import("std");
const computed = @import("computed.zig");
const ComputedStyle = computed.ComputedStyle;

pub const Change = enum { none, paint, layout };

/// Properties layout never reads (backgrounds with the exceptions in
/// classify()): changing them only changes painting.
const paint_only = [_][]const u8{
    "color",
    "background_color",
    "background_image",
    "background_position_x",
    "background_position_y",
    "background_size",
    "background_repeat",
    "background_origin",
    "background_clip",
    "background_attachment",
    "background_blend_mode",
    "box_shadow",
    "text_shadow",
    "opacity",
    "outline_color",
    "text_decoration_color",
    "caret_color",
    "accent_color",
    "column_rule_color",
    "border_top_color",
    "border_right_color",
    "border_bottom_color",
    "border_left_color",
    // Outlines take no room: drawn over what is there (a focus ring).
    "outline_style",
    "outline_width",
    "outline_offset",
    // Hidden or visible, the box is laid out the same (not collapse: see
    // classify()).
    "visibility",
    // Lines drawn with the text, where it is (a link underlined when
    // hovered); the boxes below repaint with it (layout/restyle.zig).
    "text_decoration_line",
    "text_decoration_style",
    "text_decoration_thickness",
    "text_underline_offset",
    // What the pointer does there: nothing drawn, nothing laid out.
    "cursor",
    "pointer_events",
    "user_select",
};

/// Properties layout only reads for whether they apply (an element with a
/// transform or filter is the containing block of fixed descendants):
/// changing their values otherwise only changes painting.
const paint_while_present = [_][]const u8{
    "transform",
    "translate",
    "rotate",
    "scale",
    "transform_origin",
    "filter",
    "backdrop_filter",
};

fn transformed(s: *const ComputedStyle) bool {
    return s.hasTransform();
}

fn filtered(s: *const ComputedStyle) bool {
    return s.rare.filter.len > 0 or s.rare.backdrop_filter.len > 0;
}

/// Fields that only carry inputs of other computed values.
const ignored = [_][]const u8{"custom"};

fn listed(comptime list: []const []const u8, comptime name: []const u8) bool {
    inline for (list) |n| if (comptime std.mem.eql(u8, n, name)) return true;
    return false;
}

/// How `new` differs from `old`. `control`: the element is a form
/// control (whose backgrounds decide its layout).
pub fn classify(old: *const ComputedStyle, new: *const ComputedStyle, control: bool) Change {
    @setEvalBranchQuota(100_000);
    if (old == new) return .none;
    var change: Change = .none;
    const same_rare = old.rare == new.rare;
    inline for (computed.field_names) |name| {
        if (comptime listed(&ignored, name)) continue;
        if (!(computed.isRare(name) and same_rare) and !deepEql(computed.FieldType(name), old.get(name), new.get(name))) {
            if (comptime listed(&paint_while_present, name)) {
                if (transformed(old) != transformed(new) or filtered(old) != filtered(new)) return .layout;
            } else if (comptime !listed(&paint_only, name)) return .layout;
            if (comptime std.mem.startsWith(u8, name, "background")) {
                if (control) return .layout;
            }
            if (comptime std.mem.eql(u8, name, "visibility")) {
                // Collapsed table rows and columns take no room.
                if (old.visibility == .collapse or new.visibility == .collapse) return .layout;
            }
            if (comptime std.mem.eql(u8, name, "background_color")) {
                // Inline boxes with a background get their own fragments.
                const inline_box = old.display == .@"inline" or old.display == .ruby or old.display == .ruby_text;
                if (inline_box and old.background_color.isTransparent() != new.background_color.isTransparent()) return .layout;
            }
            if (comptime std.mem.startsWith(u8, name, "border_")) {
                // Collapsed table borders are resolved by layout (but their
                // colors are taken at painting).
                if (comptime !std.mem.endsWith(u8, name, "_color")) {
                    if (old.border_collapse == .collapse and (old.display.isTablePart() or old.display == .table or old.display == .inline_table)) return .layout;
                }
            }
            change = .paint;
        }
    }
    return change;
}

/// Structural equality: slices and pointed-to values are compared by
/// content, floats bitwise.
/// A quick hash consistent with deepEql (values it finds equal hash
/// equally) that leaves out what pointers point to (values differing only
/// there collide).
pub fn shallowHash(comptime T: type, v: T) u64 {
    var m: Mixer = .{};
    m.add(T, v);
    return m.h;
}

const Mixer = struct {
    h: u64 = 0x9E3779B97F4A7C15,

    inline fn mix(m: *Mixer, x: u64) void {
        m.h = (m.h ^ x) *% 0xff51afd7ed558ccd;
        m.h ^= m.h >> 32;
    }

    fn add(m: *Mixer, comptime T: type, v: T) void {
        switch (@typeInfo(T)) {
            .float => m.mix(@as(std.meta.Int(.unsigned, @bitSizeOf(T)), @bitCast(v))),
            .int => m.mix(@as(u64, @truncate(@as(u128, @bitCast(@as(i128, v))))) ),
            .@"enum" => m.mix(@intCast(@as(std.meta.Int(.unsigned, @bitSizeOf(@typeInfo(T).@"enum".tag_type)), @bitCast(@intFromEnum(v))))),
            .bool => m.mix(@intFromBool(v)),
            .optional => |o| if (v) |x| {
                m.mix(1);
                m.add(o.child, x);
            } else m.mix(0),
            .array => |arr| for (v) |x| m.add(arr.child, x),
            .vector => |vec| {
                const arr: [vec.len]vec.child = v;
                for (arr) |x| m.add(vec.child, x);
            },
            // (Not what they point to.)
            .pointer => |p| if (p.size == .slice) m.mix(v.len),
            .@"struct" => |s| {
                if (s.layout == .@"packed") {
                    const bits: s.backing_integer.? = @bitCast(v);
                    m.add(s.backing_integer.?, bits);
                } else inline for (s.fields) |f| m.add(f.type, @field(v, f.name));
            },
            .@"union" => |u| {
                if (u.tag_type == null) return;
                m.mix(@intFromEnum(std.meta.activeTag(v)));
                switch (v) {
                    inline else => |pv| m.add(@TypeOf(pv), pv),
                }
            },
            else => {},
        }
    }
};

/// A hash consistent with deepEql (values it finds equal hash equally).
pub fn deepHash(comptime T: type, h: *std.hash.Wyhash, v: T) void {
    switch (@typeInfo(T)) {
        .float => {
            const bits: std.meta.Int(.unsigned, @bitSizeOf(T)) = @bitCast(v);
            h.update(std.mem.asBytes(&bits));
        },
        .int, .@"enum" => h.update(std.mem.asBytes(&v)),
        .bool => h.update(&.{@intFromBool(v)}),
        .void, .null => {},
        .optional => |o| {
            if (v) |x| {
                h.update(&.{1});
                deepHash(o.child, h, x);
            } else h.update(&.{0});
        },
        .array => |arr| {
            if (comptime plainBytes(arr.child)) h.update(std.mem.sliceAsBytes(&v)) else for (v) |x| deepHash(arr.child, h, x);
        },
        .vector => h.update(std.mem.asBytes(&v)),
        .pointer => |p| switch (p.size) {
            .slice => {
                h.update(std.mem.asBytes(&v.len));
                if (comptime plainBytes(p.child)) h.update(std.mem.sliceAsBytes(v)) else for (v) |x| deepHash(p.child, h, x);
            },
            .one => {
                if (comptime (@typeInfo(p.child) == .@"opaque" or @typeInfo(p.child) == .@"fn")) {
                    h.update(std.mem.asBytes(&@intFromPtr(v)));
                } else deepHash(p.child, h, v.*);
            },
            else => h.update(std.mem.asBytes(&@intFromPtr(v))),
        },
        .@"struct" => |s| {
            if (s.layout == .@"packed") {
                const bits: s.backing_integer.? = @bitCast(v);
                h.update(std.mem.asBytes(&bits));
            } else inline for (s.fields) |f| deepHash(f.type, h, @field(v, f.name));
        },
        .@"union" => |u| {
            if (u.tag_type == null) return h.update(std.mem.asBytes(&v));
            const tag = std.meta.activeTag(v);
            h.update(std.mem.asBytes(&tag));
            switch (v) {
                inline else => |pv| deepHash(@TypeOf(pv), h, pv),
            }
        },
        .@"fn" => h.update(std.mem.asBytes(&@intFromPtr(&v))),
        else => @compileError("deepHash: unsupported type " ++ @typeName(T)),
    }
}

/// Integers, enums and such whose bytes are their value (no padding).
fn plainBytes(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int => @bitSizeOf(T) == @sizeOf(T) * 8,
        else => false,
    };
}

/// Properties that (unless a descendant says `inherit`) don't matter to what's
/// below the element: not inherited, and nothing refers to them.
pub fn affectsOnlyOwn(comptime name: []const u8) bool {
    return std.mem.eql(u8, name, "opacity") or std.mem.eql(u8, name, "transform") or
        std.mem.eql(u8, name, "translate") or std.mem.eql(u8, name, "rotate") or std.mem.eql(u8, name, "scale");
}

/// Whether two styles of an element differ in those properties alone.
pub fn differsOnlyInOwn(a: *const ComputedStyle, b: *const ComputedStyle) bool {
    @setEvalBranchQuota(1000000);
    const same_rare = a.rare == b.rare;
    inline for (computed.field_names) |name| {
        if (comptime affectsOnlyOwn(name)) continue;
        if (!(computed.isRare(name) and same_rare) and !deepEql(computed.FieldType(name), a.get(name), b.get(name))) return false;
    }
    return true;
}

pub fn deepEql(comptime T: type, a: T, b: T) bool {
    switch (@typeInfo(T)) {
        .float => return @as(std.meta.Int(.unsigned, @bitSizeOf(T)), @bitCast(a)) == @as(std.meta.Int(.unsigned, @bitSizeOf(T)), @bitCast(b)),
        .int, .bool, .@"enum", .comptime_int, .void, .null, .enum_literal => return a == b,
        .optional => |o| {
            if (a == null or b == null) return a == null and b == null;
            return deepEql(o.child, a.?, b.?);
        },
        .array => |arr| {
            for (a, b) |x, y| if (!deepEql(arr.child, x, y)) return false;
            return true;
        },
        .vector => return @reduce(.And, a == b),
        .pointer => |p| switch (p.size) {
            .slice => {
                if (a.len != b.len) return false;
                if (a.ptr == b.ptr) return true;
                for (a, b) |x, y| if (!deepEql(p.child, x, y)) return false;
                return true;
            },
            .one => {
                if (a == b) return true;
                if (@typeInfo(p.child) == .@"opaque" or @typeInfo(p.child) == .@"fn") return false;
                return deepEql(p.child, a.*, b.*);
            },
            else => return a == b,
        },
        .@"struct" => |s| {
            if (s.layout == .@"packed") return std.meta.eql(a, b);
            inline for (s.fields) |f| {
                if (!deepEql(f.type, @field(a, f.name), @field(b, f.name))) return false;
            }
            return true;
        },
        .@"union" => |u| {
            if (u.tag_type == null) return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            switch (a) {
                inline else => |pa, tag| return deepEql(@TypeOf(pa), pa, @field(b, @tagName(tag))),
            }
        },
        .@"fn" => return a == b,
        else => @compileError("deepEql: unsupported type " ++ @typeName(T)),
    }
}
