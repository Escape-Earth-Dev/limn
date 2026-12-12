//! CSS counters (CSS Lists 3): counter instances with their scopes, the
//! implicit `list-item` counter of HTML lists, and the predefined counter
//! styles used by list-style-type, counter() and counters().

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("../css/values.zig");

const Instance = struct {
    name: []const u8,
    value: i64,
    /// Tree depth of the sibling level the counter was created at (its
    /// scope: those siblings and their descendants).
    depth: u32,
    reversed: bool = false,
};

pub const Counters = struct {
    list: std.ArrayList(Instance) = .empty,

    /// The innermost instance named `name`.
    pub fn find(c: *Counters, name: []const u8) ?*Instance {
        var i = c.list.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, c.list.items[i].name, name)) return &c.list.items[i];
        }
        return null;
    }

    pub fn reset(c: *Counters, a: Allocator, name: []const u8, value: i64, depth: u32, reversed: bool) !void {
        // A reset on a later sibling replaces the earlier sibling's counter.
        if (c.find(name)) |inst| if (inst.depth == depth) {
            inst.value = value;
            inst.reversed = reversed;
            return;
        };
        try c.list.append(a, .{ .name = name, .value = value, .depth = depth, .reversed = reversed });
    }

    /// The innermost instance, instantiated at 0 when none is in scope.
    pub fn findOrCreate(c: *Counters, a: Allocator, name: []const u8, depth: u32) !*Instance {
        if (c.find(name)) |inst| return inst;
        try c.list.append(a, .{ .name = name, .value = 0, .depth = depth });
        return &c.list.items[c.list.items.len - 1];
    }

    /// Ends the scopes of counters created at `depth` or deeper.
    pub fn leave(c: *Counters, depth: u32) void {
        while (c.list.items.len > 0 and c.list.items[c.list.items.len - 1].depth >= depth) _ = c.list.pop();
    }

    /// Values of all instances named `name`, outermost first.
    pub fn all(c: *Counters, a: Allocator, name: []const u8) ![]i64 {
        var out: std.ArrayList(i64) = .empty;
        errdefer out.deinit(a);
        for (c.list.items) |inst| {
            if (std.mem.eql(u8, inst.name, name)) try out.append(a, inst.value);
        }
        return out.items;
    }
};

// ----------------------------------------------------------------------
// Counter styles

const greek = [_]u21{ 'α', 'β', 'γ', 'δ', 'ε', 'ζ', 'η', 'θ', 'ι', 'κ', 'λ', 'μ', 'ν', 'ξ', 'ο', 'π', 'ρ', 'σ', 'τ', 'υ', 'φ', 'χ', 'ψ', 'ω' };
const hiragana = [_]u21{ 'あ', 'い', 'う', 'え', 'お', 'か', 'き', 'く', 'け', 'こ', 'さ', 'し', 'す', 'せ', 'そ', 'た', 'ち', 'つ', 'て', 'と', 'な', 'に', 'ぬ', 'ね', 'の', 'は', 'ひ', 'ふ', 'へ', 'ほ', 'ま', 'み', 'む', 'め', 'も', 'や', 'ゆ', 'よ', 'ら', 'り', 'る', 'れ', 'ろ', 'わ', 'ゐ', 'ゑ', 'を', 'ん' };
const katakana = [_]u21{ 'ア', 'イ', 'ウ', 'エ', 'オ', 'カ', 'キ', 'ク', 'ケ', 'コ', 'サ', 'シ', 'ス', 'セ', 'ソ', 'タ', 'チ', 'ツ', 'テ', 'ト', 'ナ', 'ニ', 'ヌ', 'ネ', 'ノ', 'ハ', 'ヒ', 'フ', 'ヘ', 'ホ', 'マ', 'ミ', 'ム', 'メ', 'モ', 'ヤ', 'ユ', 'ヨ', 'ラ', 'リ', 'ル', 'レ', 'ロ', 'ワ', 'ヰ', 'ヱ', 'ヲ', 'ン' };
const hiragana_iroha = [_]u21{ 'い', 'ろ', 'は', 'に', 'ほ', 'へ', 'と', 'ち', 'り', 'ぬ', 'る', 'を', 'わ', 'か', 'よ', 'た', 'れ', 'そ', 'つ', 'ね', 'な', 'ら', 'む', 'う', 'ゐ', 'の', 'お', 'く', 'や', 'ま', 'け', 'ふ', 'こ', 'え', 'て', 'あ', 'さ', 'き', 'ゆ', 'め', 'み', 'し', 'ゑ', 'ひ', 'も', 'せ', 'す' };
const katakana_iroha = [_]u21{ 'イ', 'ロ', 'ハ', 'ニ', 'ホ', 'ヘ', 'ト', 'チ', 'リ', 'ヌ', 'ル', 'ヲ', 'ワ', 'カ', 'ヨ', 'タ', 'レ', 'ソ', 'ツ', 'ネ', 'ナ', 'ラ', 'ム', 'ウ', 'ヰ', 'ノ', 'オ', 'ク', 'ヤ', 'マ', 'ケ', 'フ', 'コ', 'エ', 'テ', 'ア', 'サ', 'キ', 'ユ', 'メ', 'ミ', 'シ', 'ヱ', 'ヒ', 'モ', 'セ', 'ス' };

const Additive = struct { weight: i64, sym: []const u8 };

const armenian = [_]Additive{
    .{ .weight = 9000, .sym = "Ք" },
    .{ .weight = 8000, .sym = "Փ" },
    .{ .weight = 7000, .sym = "Ւ" },
    .{ .weight = 6000, .sym = "Ց" },
    .{ .weight = 5000, .sym = "Ր" },
    .{ .weight = 4000, .sym = "Տ" },
    .{ .weight = 3000, .sym = "Վ" },
    .{ .weight = 2000, .sym = "Ս" },
    .{ .weight = 1000, .sym = "Ռ" },
    .{ .weight = 900, .sym = "Ջ" },
    .{ .weight = 800, .sym = "Պ" },
    .{ .weight = 700, .sym = "Չ" },
    .{ .weight = 600, .sym = "Ո" },
    .{ .weight = 500, .sym = "Շ" },
    .{ .weight = 400, .sym = "Ն" },
    .{ .weight = 300, .sym = "Յ" },
    .{ .weight = 200, .sym = "Մ" },
    .{ .weight = 100, .sym = "Ճ" },
    .{ .weight = 90, .sym = "Ղ" },
    .{ .weight = 80, .sym = "Ձ" },
    .{ .weight = 70, .sym = "Հ" },
    .{ .weight = 60, .sym = "Կ" },
    .{ .weight = 50, .sym = "Ծ" },
    .{ .weight = 40, .sym = "Խ" },
    .{ .weight = 30, .sym = "Լ" },
    .{ .weight = 20, .sym = "Ի" },
    .{ .weight = 10, .sym = "Ժ" },
    .{ .weight = 9, .sym = "Թ" },
    .{ .weight = 8, .sym = "Ը" },
    .{ .weight = 7, .sym = "Է" },
    .{ .weight = 6, .sym = "Զ" },
    .{ .weight = 5, .sym = "Ե" },
    .{ .weight = 4, .sym = "Դ" },
    .{ .weight = 3, .sym = "Գ" },
    .{ .weight = 2, .sym = "Բ" },
    .{ .weight = 1, .sym = "Ա" },
};

const georgian = [_]Additive{
    .{ .weight = 10000, .sym = "ჵ" },
    .{ .weight = 9000, .sym = "ჰ" },
    .{ .weight = 8000, .sym = "ჯ" },
    .{ .weight = 7000, .sym = "ჴ" },
    .{ .weight = 6000, .sym = "ხ" },
    .{ .weight = 5000, .sym = "ჭ" },
    .{ .weight = 4000, .sym = "წ" },
    .{ .weight = 3000, .sym = "ძ" },
    .{ .weight = 2000, .sym = "ც" },
    .{ .weight = 1000, .sym = "ჩ" },
    .{ .weight = 900, .sym = "შ" },
    .{ .weight = 800, .sym = "ყ" },
    .{ .weight = 700, .sym = "ღ" },
    .{ .weight = 600, .sym = "ქ" },
    .{ .weight = 500, .sym = "ფ" },
    .{ .weight = 400, .sym = "ჳ" },
    .{ .weight = 300, .sym = "ტ" },
    .{ .weight = 200, .sym = "ს" },
    .{ .weight = 100, .sym = "რ" },
    .{ .weight = 90, .sym = "ჟ" },
    .{ .weight = 80, .sym = "პ" },
    .{ .weight = 70, .sym = "ო" },
    .{ .weight = 60, .sym = "ჲ" },
    .{ .weight = 50, .sym = "ნ" },
    .{ .weight = 40, .sym = "მ" },
    .{ .weight = 30, .sym = "ლ" },
    .{ .weight = 20, .sym = "კ" },
    .{ .weight = 10, .sym = "ი" },
    .{ .weight = 9, .sym = "თ" },
    .{ .weight = 8, .sym = "ჱ" },
    .{ .weight = 7, .sym = "ზ" },
    .{ .weight = 6, .sym = "ვ" },
    .{ .weight = 5, .sym = "ე" },
    .{ .weight = 4, .sym = "დ" },
    .{ .weight = 3, .sym = "გ" },
    .{ .weight = 2, .sym = "ბ" },
    .{ .weight = 1, .sym = "ა" },
};

const hebrew = [_]Additive{
    .{ .weight = 400, .sym = "ת" },
    .{ .weight = 300, .sym = "ש" },
    .{ .weight = 200, .sym = "ר" },
    .{ .weight = 100, .sym = "ק" },
    .{ .weight = 90, .sym = "צ" },
    .{ .weight = 80, .sym = "פ" },
    .{ .weight = 70, .sym = "ע" },
    .{ .weight = 60, .sym = "ס" },
    .{ .weight = 50, .sym = "נ" },
    .{ .weight = 40, .sym = "מ" },
    .{ .weight = 30, .sym = "ל" },
    .{ .weight = 20, .sym = "כ" },
    .{ .weight = 19, .sym = "יט" },
    .{ .weight = 18, .sym = "יח" },
    .{ .weight = 17, .sym = "יז" },
    .{ .weight = 16, .sym = "טז" },
    .{ .weight = 15, .sym = "טו" },
    .{ .weight = 10, .sym = "י" },
    .{ .weight = 9, .sym = "ט" },
    .{ .weight = 8, .sym = "ח" },
    .{ .weight = 7, .sym = "ז" },
    .{ .weight = 6, .sym = "ו" },
    .{ .weight = 5, .sym = "ה" },
    .{ .weight = 4, .sym = "ד" },
    .{ .weight = 3, .sym = "ג" },
    .{ .weight = 2, .sym = "ב" },
    .{ .weight = 1, .sym = "א" },
};

fn appendCp(out: *std.ArrayList(u8), a: Allocator, cp: u21) !void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return;
    try out.appendSlice(a, buf[0..n]);
}

fn alphabetic(out: *std.ArrayList(u8), a: Allocator, n_in: i64, syms: []const u21) !bool {
    if (n_in < 1) return false;
    var n = n_in;
    var digit_buf: [32]u21 = undefined;
    var k: usize = 0;
    const len: i64 = @intCast(syms.len);
    while (n > 0 and k < digit_buf.len) {
        n -= 1;
        digit_buf[k] = syms[@intCast(@mod(n, len))];
        k += 1;
        n = @divFloor(n, len);
    }
    while (k > 0) {
        k -= 1;
        try appendCp(out, a, digit_buf[k]);
    }
    return true;
}

fn additive(out: *std.ArrayList(u8), a: Allocator, n_in: i64, table: []const Additive, max: i64) !bool {
    if (n_in < 1 or n_in > max) return false;
    var n = n_in;
    for (table) |t| {
        while (n >= t.weight) {
            try out.appendSlice(a, t.sym);
            n -= t.weight;
        }
    }
    return true;
}

fn roman(out: *std.ArrayList(u8), a: Allocator, n_in: i64, upper: bool) !bool {
    if (n_in < 1 or n_in > 3999) return false;
    const vals = [_]i64{ 1000, 900, 500, 400, 100, 90, 50, 40, 10, 9, 5, 4, 1 };
    const up = [_][]const u8{ "M", "CM", "D", "CD", "C", "XC", "L", "XL", "X", "IX", "V", "IV", "I" };
    const lo = [_][]const u8{ "m", "cm", "d", "cd", "c", "xc", "l", "xl", "x", "ix", "v", "iv", "i" };
    var n = n_in;
    for (vals, 0..) |val, i| {
        while (n >= val) {
            try out.appendSlice(a, if (upper) up[i] else lo[i]);
            n -= val;
        }
    }
    return true;
}

/// Chinese informal numbering (cjk-ideographic / trad-chinese-informal).
fn cjkIdeographic(out: *std.ArrayList(u8), a: Allocator, n_in: i64) !bool {
    if (n_in < 0 or n_in > 9999) return false;
    const digits = [_][]const u8{ "零", "一", "二", "三", "四", "五", "六", "七", "八", "九" };
    if (n_in == 0) {
        try out.appendSlice(a, digits[0]);
        return true;
    }
    const units = [_][]const u8{ "", "十", "百", "千" };
    var digit_buf: [4]u8 = undefined;
    var n = n_in;
    var count: usize = 0;
    while (n > 0) : (count += 1) {
        digit_buf[count] = @intCast(@mod(n, 10));
        n = @divFloor(n, 10);
    }
    var pending_zero = false;
    var i = count;
    while (i > 0) {
        i -= 1;
        const d = digit_buf[i];
        if (d == 0) {
            pending_zero = true;
            continue;
        }
        if (pending_zero) {
            try out.appendSlice(a, digits[0]);
            pending_zero = false;
        }
        // 10-19: no leading 一 before 十.
        if (!(d == 1 and i == 1 and count == 2)) try out.appendSlice(a, digits[d]);
        try out.appendSlice(a, units[i]);
    }
    return true;
}

fn symbolFor(k: v.ListStyleKeyword) ?[]const u8 {
    // zlinter-disable-next-line require_exhaustive_enum_switch - every other list-style keyword is a counter, not a symbol
    return switch (k) {
        .disc => "\u{2022}",
        .circle => "\u{25E6}",
        .square => "\u{25AA}",
        .disclosure_open => "\u{25BE}",
        .disclosure_closed => "\u{25B8}",
        else => null,
    };
}

/// The representation of `n` in a counter style (without suffix).
pub fn format(a: Allocator, style: v.ListStyleType, n: i64) ![]const u8 {
    const k: v.ListStyleKeyword = switch (style) {
        .keyword => |kw| kw,
        .string => |s| return s,
        .custom => .decimal,
    };
    if (k == .none) return "";
    if (symbolFor(k)) |s| return s;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const neg = n < 0;
    const m: i64 = if (neg) (std.math.negate(n) catch std.math.maxInt(i64)) else n;
    var ok = true;
    // Negative numbers: decimal-like systems get a '-' prefix; others fall back.
    switch (k) {
        // Decimal, and the styles without their own system here (decimal
        // fallback); none and the symbols returned above.
        .decimal, .decimal_leading_zero, .cjk_decimal, .cjk_earthly_branch, .cjk_heavenly_stem, .arabic_indic, .bengali, .devanagari, .persian, .thai => {},
        .none, .disc, .circle, .square, .disclosure_open, .disclosure_closed => {},
        .lower_roman, .upper_roman => ok = !neg and try roman(&out, a, m, k == .upper_roman),
        .lower_alpha, .lower_latin => ok = !neg and try alphabetic(&out, a, m, &[_]u21{ 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l', 'm', 'n', 'o', 'p', 'q', 'r', 's', 't', 'u', 'v', 'w', 'x', 'y', 'z' }),
        .upper_alpha, .upper_latin => ok = !neg and try alphabetic(&out, a, m, &[_]u21{ 'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K', 'L', 'M', 'N', 'O', 'P', 'Q', 'R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z' }),
        .lower_greek => ok = !neg and try alphabetic(&out, a, m, &greek),
        .hiragana => ok = !neg and try alphabetic(&out, a, m, &hiragana),
        .katakana => ok = !neg and try alphabetic(&out, a, m, &katakana),
        .hiragana_iroha => ok = !neg and try alphabetic(&out, a, m, &hiragana_iroha),
        .katakana_iroha => ok = !neg and try alphabetic(&out, a, m, &katakana_iroha),
        .armenian, .upper_armenian => ok = !neg and try additive(&out, a, m, &armenian, 9999),
        .lower_armenian => {
            ok = !neg and try additive(&out, a, m, &armenian, 9999);
            if (ok) {
                // Lowercase Armenian letters are 0x30 above the capitals.
                var low: std.ArrayList(u8) = .empty;
                var it = std.unicode.Utf8View.initUnchecked(out.items).iterator();
                while (it.nextCodepoint()) |cp| try appendCp(&low, a, if (cp >= 0x531 and cp <= 0x556) cp + 0x30 else cp);
                return low.items;
            }
        },
        .georgian => ok = !neg and try additive(&out, a, m, &georgian, 19999),
        .hebrew => ok = !neg and try additive(&out, a, m, &hebrew, 10999),
        .cjk_ideographic => ok = !neg and try cjkIdeographic(&out, a, m),
    }
    if (out.items.len > 0 and ok) return out.items;
    // decimal (also the fallback).
    if (k == .decimal_leading_zero and !neg and n < 10) return std.fmt.allocPrint(a, "0{d}", .{n});
    if (k == .decimal_leading_zero and neg and m < 10) return std.fmt.allocPrint(a, "-0{d}", .{m});
    return std.fmt.allocPrint(a, "{d}", .{n});
}

/// The suffix of a marker in a counter style.
pub fn suffix(style: v.ListStyleType) []const u8 {
    const k: v.ListStyleKeyword = switch (style) {
        .keyword => |kw| kw,
        .string => return "",
        .custom => .decimal,
    };
    if (symbolFor(k) != null) return " ";
    // zlinter-disable-next-line require_exhaustive_enum_switch - every other counter style takes the default ". " suffix
    return switch (k) {
        .cjk_ideographic, .hiragana, .katakana, .hiragana_iroha, .katakana_iroha, .cjk_decimal, .cjk_earthly_branch, .cjk_heavenly_stem => "\u{3001}",
        else => ". ",
    };
}

/// Marker text: the representation plus the suffix.
pub fn markerText(a: Allocator, style: v.ListStyleType, n: i64) ![]const u8 {
    if (style == .string) return style.string;
    return std.fmt.allocPrint(a, "{s}{s}", .{ try format(a, style, n), suffix(style) });
}
