// Generated from https://html.spec.whatwg.org/entities.json - do not edit.
// Named character references (without the leading "&"), including legacy forms without ";".
// The table is in four parts, by first letter, combined here in their order.

const std = @import("std");

pub const max_name_len = 32;

/// A name and its code points (the second is 0 for a single code point).
pub const Entry = struct { []const u8, [2]u21 };

pub const map = std.StaticStringMap([2]u21).initComptime(
    @import("entities_upper.zig").entries ++
        @import("entities_a_k.zig").entries ++
        @import("entities_l_r.zig").entries ++
        @import("entities_s_z.zig").entries,
);
