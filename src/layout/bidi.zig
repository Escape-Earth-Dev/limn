//! A simplified Unicode Bidirectional Algorithm (UAX #9) for one line:
//! character types, weak and neutral resolution, implicit levels and
//! reordering of runs (no explicit embeddings or isolates).

const std = @import("std");

pub const Type = enum { l, r, en, ws, on };

pub fn typeOf(c: u21) Type {
    return switch (c) {
        '0'...'9' => .en,
        ' ', '\t', 0xA0, 0x2000...0x200A => .ws,
        0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF => .r,
        'A'...'Z', 'a'...'z', 0xC0...0x2AF, 0x370...0x58F, 0x900...0x1FFF, 0x2C00...0x2DFF, 0x3040...0x9FFF, 0xAC00...0xD7FF, 0xF900...0xFAFF => .l,
        else => .on,
    };
}

/// Resolves the embedding level of each character of a line with base
/// level `base` (0 = ltr, 1 = rtl). Trailing whitespace takes the base
/// level (rule L1).
pub fn resolveLevels(types: []const Type, base: u8, out: []u8) void {
    const n = types.len;
    const base_dir: Type = if (base == 1) .r else .l;
    // W7: European numbers after L (or sos L) become L.
    var t: [4096]Type = undefined;
    const m = @min(n, t.len);
    var last_strong = base_dir;
    for (0..m) |i| {
        t[i] = types[i];
        switch (types[i]) {
            .l, .r => last_strong = types[i],
            .en => if (last_strong == .l) {
                t[i] = .l;
            },
            else => {},
        }
    }
    // N1/N2: neutrals between strong types of the same direction (numbers
    // count as R) take it; others take the embedding direction.
    var i: usize = 0;
    while (i < m) {
        if (t[i] != .ws and t[i] != .on) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < m and (t[j] == .ws or t[j] == .on)) j += 1;
        const before: Type = if (i == 0) base_dir else dirOf(t[i - 1]);
        const after: Type = if (j >= m) base_dir else dirOf(t[j]);
        const d: Type = if (before == after) before else base_dir;
        for (i..j) |k| t[k] = d;
        i = j;
    }
    // I1/I2: implicit levels.
    for (0..m) |k| {
        out[k] = if (base == 0) switch (t[k]) {
            .r => 1,
            .en => 2,
            else => 0,
        } else switch (t[k]) {
            .l, .en => 2,
            else => 1,
        };
    }
    // L1: trailing whitespace at the base level.
    var k = m;
    while (k > 0 and types[k - 1] == .ws) : (k -= 1) out[k - 1] = base;
    for (m..n) |x| out[x] = base;
}

fn dirOf(t: Type) Type {
    return switch (t) {
        .l => .l,
        else => .r,
    };
}

/// L2: the visual order of runs with the given levels (indices into
/// `levels`), written to `order`.
pub fn reorder(levels: []const u8, order: []usize) void {
    for (order, 0..) |*o, k| o.* = k;
    var max: u8 = 0;
    var min_odd: u8 = 255;
    for (levels) |l| {
        max = @max(max, l);
        if (l % 2 == 1) min_odd = @min(min_odd, l);
    }
    if (min_odd == 255) return;
    var lvl = max;
    while (lvl >= min_odd) : (lvl -= 1) {
        var i: usize = 0;
        while (i < order.len) {
            if (levels[order[i]] < lvl) {
                i += 1;
                continue;
            }
            var j = i;
            while (j < order.len and levels[order[j]] >= lvl) j += 1;
            std.mem.reverse(usize, order[i..j]);
            i = j;
        }
        if (lvl == 0) break;
    }
}

test "bidi" {
    const types = [_]Type{ .l, .l, .l, .on };
    var lv: [4]u8 = undefined;
    resolveLevels(&types, 1, &lv);
    try std.testing.expectEqualSlices(u8, &.{ 2, 2, 2, 1 }, &lv);
    var order: [2]usize = undefined;
    reorder(&.{ 2, 1 }, &order);
    try std.testing.expectEqualSlices(usize, &.{ 1, 0 }, &order);
}
