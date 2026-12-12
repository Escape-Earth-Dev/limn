//! Case mapping for text-transform (uppercase, lowercase, capitalize),
//! covering Latin, Greek, Cyrillic, Armenian, fullwidth Latin and the Latin
//! ligatures, including the multi-character mappings browsers apply
//! (ß → SS, ﬁ → FI / Fi).

const std = @import("std");

pub const Mapped = struct {
    buf: [3]u21 = @splat(0),
    len: u8 = 0,

    pub fn slice(m: *const Mapped) []const u21 {
        return m.buf[0..m.len];
    }

    fn one(c: u21) Mapped {
        var m: Mapped = .{ .len = 1 };
        m.buf[0] = c;
        return m;
    }

    fn many(cs: []const u21) Mapped {
        var m: Mapped = .{ .len = @intCast(cs.len) };
        @memcpy(m.buf[0..cs.len], cs);
        return m;
    }
};

/// Simple (1:1) uppercase mapping, or null if unchanged.
fn upperSimple(c: u21) ?u21 {
    return switch (c) {
        'a'...'z' => c - 32,
        0xB5 => 0x39C,
        0xE0...0xF6, 0xF8...0xFE => c - 32,
        0xFF => 0x178,
        0x100...0x12F, 0x132...0x137, 0x14A...0x177 => if (c % 2 == 1) c - 1 else null,
        0x131 => 'I',
        0x139...0x148, 0x179...0x17E => if (c % 2 == 0) c - 1 else null,
        0x17F => 'S',
        0x1C5, 0x1C6 => 0x1C4,
        0x1C8, 0x1C9 => 0x1C7,
        0x1CB, 0x1CC => 0x1CA,
        0x1F2, 0x1F3 => 0x1F1,
        0x1CD...0x1DC => if (c % 2 == 0) c - 1 else null,
        0x1DE...0x1EF, 0x1F8...0x21F, 0x222...0x233 => if (c % 2 == 1) c - 1 else null,
        0x3AC => 0x386,
        0x3AD...0x3AF => c - 37,
        0x3B1...0x3C1, 0x3C3...0x3CB => c - 32,
        0x3C2 => 0x3A3,
        0x3CC => 0x38C,
        0x3CD, 0x3CE => c - 63,
        0x430...0x44F => c - 32,
        0x450...0x45F => c - 80,
        0x460...0x481, 0x48A...0x4BF, 0x4D0...0x52F => if (c % 2 == 1) c - 1 else null,
        0x4C2...0x4CE => if (c % 2 == 0) c - 1 else null,
        0x4CF => 0x4C0,
        0x561...0x586 => c - 48,
        0x1E00...0x1E95, 0x1EA0...0x1EFF => if (c % 2 == 1) c - 1 else null,
        0x24D0...0x24E9 => c - 26,
        0xFF41...0xFF5A => c - 32,
        else => null,
    };
}

/// Simple (1:1) lowercase mapping, or null if unchanged.
fn lowerSimple(c: u21) ?u21 {
    return switch (c) {
        'A'...'Z' => c + 32,
        0xC0...0xD6, 0xD8...0xDE => c + 32,
        0x100...0x12F, 0x132...0x137, 0x14A...0x177 => if (c % 2 == 0) c + 1 else null,
        0x178 => 0xFF,
        0x139...0x148, 0x179...0x17E => if (c % 2 == 1) c + 1 else null,
        0x1C4, 0x1C5 => 0x1C6,
        0x1C7, 0x1C8 => 0x1C9,
        0x1CA, 0x1CB => 0x1CC,
        0x1F1, 0x1F2 => 0x1F3,
        0x1CD...0x1DC => if (c % 2 == 1) c + 1 else null,
        0x1DE...0x1EF, 0x1F8...0x21F, 0x222...0x233 => if (c % 2 == 0) c + 1 else null,
        0x386 => 0x3AC,
        0x388...0x38A => c + 37,
        0x38C => 0x3CC,
        0x38E, 0x38F => c + 63,
        0x391...0x3A1, 0x3A3...0x3AB => c + 32,
        0x400...0x40F => c + 80,
        0x410...0x42F => c + 32,
        0x460...0x481, 0x48A...0x4BF, 0x4D0...0x52F => if (c % 2 == 0) c + 1 else null,
        0x4C1...0x4CD => if (c % 2 == 1) c + 1 else null,
        0x4C0 => 0x4CF,
        0x531...0x556 => c + 48,
        0x1E00...0x1E95, 0x1EA0...0x1EFF => if (c % 2 == 0) c + 1 else null,
        0x24B6...0x24CF => c + 26,
        0xFF21...0xFF3A => c + 32,
        else => null,
    };
}

pub fn upper(c: u21) Mapped {
    switch (c) {
        0xDF => return Mapped.many(&.{ 'S', 'S' }),
        0xFB00 => return Mapped.many(&.{ 'F', 'F' }),
        0xFB01 => return Mapped.many(&.{ 'F', 'I' }),
        0xFB02 => return Mapped.many(&.{ 'F', 'L' }),
        0xFB03 => return Mapped.many(&.{ 'F', 'F', 'I' }),
        0xFB04 => return Mapped.many(&.{ 'F', 'F', 'L' }),
        0xFB05, 0xFB06 => return Mapped.many(&.{ 'S', 'T' }),
        0x149 => return Mapped.many(&.{ 0x2BC, 'N' }),
        else => {},
    }
    return Mapped.one(upperSimple(c) orelse c);
}

pub fn lower(c: u21) Mapped {
    if (c == 0x130) return Mapped.many(&.{ 'i', 0x307 });
    return Mapped.one(lowerSimple(c) orelse c);
}

/// Titlecase (the first letter of a word with capitalize).
pub fn title(c: u21) Mapped {
    switch (c) {
        0x1C4, 0x1C5, 0x1C6 => return Mapped.one(0x1C5),
        0x1C7, 0x1C8, 0x1C9 => return Mapped.one(0x1C8),
        0x1CA, 0x1CB, 0x1CC => return Mapped.one(0x1CB),
        0x1F1, 0x1F2, 0x1F3 => return Mapped.one(0x1F2),
        // Blink capitalizes with the simple (1:1) titlecase mapping.
        0xDF, 0xFB00...0xFB06 => return Mapped.one(c),
        else => {},
    }
    return Mapped.one(upperSimple(c) orelse c);
}

/// Letters and digits continue a word (for capitalize).
pub fn isWordChar(c: u21) bool {
    if (c < 0x80) return std.ascii.isAlphanumeric(@intCast(c)) or c == '\'' or c == '_';
    if (c == 0x2019) return true; // right single quotation mark (apostrophe)
    if (c >= 0x2000 and c <= 0x206F) return false; // general punctuation
    if (c >= 0x3000 and c <= 0x303F) return false; // CJK punctuation
    if (c == 0xA0 or c == 0xD7 or c == 0xF7 or (c >= 0xA1 and c <= 0xBF)) return false;
    if (c >= 0xFF00 and c <= 0xFF0F) return false;
    return true;
}
