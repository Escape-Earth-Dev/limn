//! Font selection helpers: OpenType features and used font sizes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const computed = @import("../style/computed.zig");
const ComputedStyle = computed.ComputedStyle;
const text_mod = @import("../text.zig");

/// The OpenType features a style enables (Blink FontFeatures): small caps
/// (when the font has them; otherwise they are synthesized), numeric
/// variants and font-feature-settings.
pub fn fontFeatures(a: Allocator, tb: text_mod.TextBackend, id: text_mod.FontId, style: *const ComputedStyle) ![]const text_mod.Feature {
    var out: std.ArrayList(text_mod.Feature) = .empty;
    errdefer out.deinit(a);
    switch (style.font_variant_caps) {
        .small_caps => if (tb.hasFeature(id, "smcp".*)) try out.append(a, .{ .tag = "smcp".* }),
        .all_small_caps => if (tb.hasFeature(id, "smcp".*) and tb.hasFeature(id, "c2sc".*)) {
            try out.append(a, .{ .tag = "c2sc".* });
            try out.append(a, .{ .tag = "smcp".* });
        },
        .petite_caps => if (tb.hasFeature(id, "pcap".*)) try out.append(a, .{ .tag = "pcap".* }) else if (tb.hasFeature(id, "smcp".*)) try out.append(a, .{ .tag = "smcp".* }),
        .all_petite_caps => if (tb.hasFeature(id, "pcap".*) and tb.hasFeature(id, "c2pc".*)) {
            try out.append(a, .{ .tag = "c2pc".* });
            try out.append(a, .{ .tag = "pcap".* });
        } else if (tb.hasFeature(id, "smcp".*) and tb.hasFeature(id, "c2sc".*)) {
            try out.append(a, .{ .tag = "c2sc".* });
            try out.append(a, .{ .tag = "smcp".* });
        },
        .unicase => if (tb.hasFeature(id, "unic".*)) try out.append(a, .{ .tag = "unic".* }),
        .titling_caps => try out.append(a, .{ .tag = "titl".* }),
        .normal => {},
    }
    const n = style.font_variant_numeric;
    if (n.lining_nums) try out.append(a, .{ .tag = "lnum".* });
    if (n.oldstyle_nums) try out.append(a, .{ .tag = "onum".* });
    if (n.proportional_nums) try out.append(a, .{ .tag = "pnum".* });
    if (n.tabular_nums) try out.append(a, .{ .tag = "tnum".* });
    if (n.diagonal_fractions) try out.append(a, .{ .tag = "frac".* });
    if (n.stacked_fractions) try out.append(a, .{ .tag = "afrc".* });
    if (n.ordinal) try out.append(a, .{ .tag = "ordn".* });
    if (n.slashed_zero) try out.append(a, .{ .tag = "zero".* });
    for (style.rare.font_feature_settings) |ft| {
        // A later setting of the same tag wins.
        for (out.items, 0..) |o, k| if (std.mem.eql(u8, &o.tag, &ft.tag)) {
            _ = out.orderedRemove(k);
            break;
        };
        try out.append(a, .{ .tag = ft.tag, .value = @intFromFloat(@max(0, ft.value)) });
    }
    return out.items;
}

/// The size a font is actually instantiated at (Blink FontCacheKey precision).
/// The used font size: font-size-adjust scales the size so the chosen
/// metric (x-height, cap height, ...) is the given fraction of font-size.
pub fn usedFontSize(text: text_mod.TextBackend, id: text_mod.FontId, style: *const ComputedStyle) f32 {
    const fa = style.rare.font_size_adjust orelse return style.font_size;
    if (style.font_size <= 0) return style.font_size;
    const m = text.metrics(id, 100);
    const ratio: f32 = switch (fa.metric) {
        .ex_height => m.x_height,
        .cap_height => m.cap_height,
        .ch_width => m.zero_width,
        .ic_width, .ic_height => 100,
    } / 100;
    if (ratio <= 0) return style.font_size;
    return style.font_size * fa.value / ratio;
}

pub fn platformFontSize(size: f32) f32 {
    const scaled: f32 = size * 100;
    // (Sizes beyond what hundredths of a point hold, and NaN, aren't cut.)
    if (!(scaled >= 0)) return 0;
    if (scaled >= 4.0e9) return size;
    return @as(f32, @floatFromInt(@as(u32, @intFromFloat(scaled)))) / 100;
}
