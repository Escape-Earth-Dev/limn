//! Parsing of font, text, generated content and list values.

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("values.zig");
const numeric = @import("numeric.zig");
const Stream = numeric.Stream;
const props = @import("properties.zig");
const Id = props.Id;
const PE = Allocator.Error;
const pp = @import("parse_props.zig");
const pp_img = @import("parse_images.zig");
const Ctx = pp.Ctx;
const keyword = pp.keyword;
const nonNeg = pp.nonNeg;
const lpNonNeg = pp.lpNonNeg;
const resolveUrl = pp.resolveUrl;
const lower = pp.lower;
const isReservedIdent = pp.isReservedIdent;
const parseImage = pp_img.parseImage;

// --- Fonts

pub fn parseFontFamily(ctx: Ctx, s: *Stream) PE!?[]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(ctx.arena);
    while (true) {
        if (s.string()) |str| {
            try list.append(ctx.arena, str);
        } else {
            // Sequence of identifiers joined by single spaces.
            var name_buf: std.ArrayList(u8) = .empty;
            var nwords: usize = 0;
            while (s.peek()) |p| {
                if (!(p == .token and p.token == .ident)) break;
                if (nwords > 0) try name_buf.append(ctx.arena, ' ');
                try name_buf.appendSlice(ctx.arena, p.token.ident);
                s.i += 1;
                nwords += 1;
            }
            if (nwords == 0) return null;
            const n = name_buf.items;
            if (nwords == 1) {
                if (isReservedIdent(n)) return null;
                // Generic families are case-insensitive keywords.
                const generics = [_][]const u8{ "serif", "sans-serif", "monospace", "cursive", "fantasy", "system-ui", "ui-serif", "ui-sans-serif", "ui-monospace", "ui-rounded", "emoji", "math", "fangsong", "-webkit-body", "-webkit-standard", "-webkit-pictograph" };
                var found = false;
                for (generics) |gname| if (std.ascii.eqlIgnoreCase(n, gname)) {
                    try list.append(ctx.arena, gname);
                    found = true;
                    break;
                };
                if (found) {
                    if (!s.eatComma()) break;
                    continue;
                }
            }
            try list.append(ctx.arena, n);
        }
        if (!s.eatComma()) break;
    }
    return list.items;
}

pub fn parseFontSize(ctx: Ctx, s: *Stream) ?v.FontSize {
    const kws = [_][]const u8{ "xx-small", "x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large" };
    for (kws, 1..) |k, idx| if (s.eatIdent(k)) return .{ .keyword = @intCast(idx) };
    if (s.eatIdent("smaller")) return .smaller;
    if (s.eatIdent("larger")) return .larger;
    if (s.eatIdent("math")) return .math;
    if (s.ua and s.eatIdent("-webkit-small-control")) return .small_control;
    const l = lpNonNeg(ctx, s) orelse return null;
    return .{ .length = l };
}

pub fn parseFontWeight(ctx: Ctx, s: *Stream) ?v.FontWeight {
    if (s.eatIdent("normal")) return .{ .absolute = 400 };
    if (s.eatIdent("bold")) return .{ .absolute = 700 };
    if (s.eatIdent("bolder")) return .bolder;
    if (s.eatIdent("lighter")) return .lighter;
    const m = s.mark();
    const n = s.numericOf(ctx.arena, &.{.number}, false) orelse return null;
    const val = numeric.evalConstant(n) orelse {
        s.reset(m);
        return null;
    };
    if (n == .dim and (val < 1 or val > 1000)) {
        s.reset(m);
        return null;
    }
    return .{ .absolute = @floatCast(std.math.clamp(val, 1, 1000)) };
}

pub fn parseFontStyle(ctx: Ctx, s: *Stream) ?v.FontStyle {
    if (s.eatIdent("normal")) return .{};
    if (s.eatIdent("italic")) return .{ .kind = .italic };
    if (s.eatIdent("oblique")) {
        if (s.angle(ctx.arena, false)) |ang| {
            if (ang < -90 or ang > 90) return null;
            return .{ .kind = .oblique, .angle = @floatCast(ang) };
        }
        return .{ .kind = .oblique };
    }
    return null;
}

pub fn parseFontStretch(ctx: Ctx, s: *Stream) ?f32 {
    const kws = [_]struct { []const u8, f32 }{
        .{ "ultra-condensed", 50 }, .{ "extra-condensed", 62.5 }, .{ "condensed", 75 }, .{ "semi-condensed", 87.5 },
        .{ "normal", 100 },         .{ "semi-expanded", 112.5 },  .{ "expanded", 125 }, .{ "extra-expanded", 150 },
        .{ "ultra-expanded", 200 },
    };
    for (kws) |k| if (s.eatIdent(k[0])) return k[1];
    const m = s.mark();
    const n = s.numericOf(ctx.arena, &.{.percent}, false) orelse return null;
    if (!nonNeg(n)) {
        s.reset(m);
        return null;
    }
    return switch (n) {
        .dim => |d| @floatCast(d.value),
        .calc => |c| blk: {
            const l = numeric.evalNode(c.*, null, null) orelse return null;
            break :blk @floatCast(l.pct);
        },
    };
}

pub fn parseLineHeight(ctx: Ctx, s: *Stream) ?v.LineHeight {
    if (s.eatIdent("normal")) return .normal;
    const m = s.mark();
    if (s.numericOf(ctx.arena, &.{.number}, false)) |n| {
        if (!nonNeg(n)) {
            s.reset(m);
            return null;
        }
        return .{ .number = n };
    }
    const l = lpNonNeg(ctx, s) orelse return null;
    return .{ .length = l };
}

pub fn parseVariantNumeric(s: *Stream) ?v.FontVariantNumeric {
    var r: v.FontVariantNumeric = .{};
    if (s.eatIdent("normal")) return r;
    var any = false;
    while (s.ident()) |n| {
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(n, "lining-nums") and !r.lining_nums and !r.oldstyle_nums) r.lining_nums = true else if (eq(n, "oldstyle-nums") and !r.lining_nums and !r.oldstyle_nums) r.oldstyle_nums = true else if (eq(n, "proportional-nums") and !r.proportional_nums and !r.tabular_nums) r.proportional_nums = true else if (eq(n, "tabular-nums") and !r.proportional_nums and !r.tabular_nums) r.tabular_nums = true else if (eq(n, "diagonal-fractions") and !r.diagonal_fractions and !r.stacked_fractions) r.diagonal_fractions = true else if (eq(n, "stacked-fractions") and !r.diagonal_fractions and !r.stacked_fractions) r.stacked_fractions = true else if (eq(n, "ordinal") and !r.ordinal) r.ordinal = true else if (eq(n, "slashed-zero") and !r.slashed_zero) r.slashed_zero = true else return null;
        any = true;
    }
    return if (any) r else null;
}

pub fn parseVariantLigatures(s: *Stream) ?v.FontVariantLigatures {
    var r: v.FontVariantLigatures = .{};
    if (s.eatIdent("normal")) return r;
    if (s.eatIdent("none")) return .{ .none = true };
    var any = false;
    while (s.ident()) |n| {
        const eq = std.ascii.eqlIgnoreCase;
        if ((eq(n, "common-ligatures") or eq(n, "no-common-ligatures")) and r.common == null) r.common = !eq(n, "no-common-ligatures") else if ((eq(n, "discretionary-ligatures") or eq(n, "no-discretionary-ligatures")) and r.discretionary == null) r.discretionary = !eq(n, "no-discretionary-ligatures") else if ((eq(n, "historical-ligatures") or eq(n, "no-historical-ligatures")) and r.historical == null) r.historical = !eq(n, "no-historical-ligatures") else if ((eq(n, "contextual") or eq(n, "no-contextual")) and r.contextual == null) r.contextual = !eq(n, "no-contextual") else return null;
        any = true;
    }
    return if (any) r else null;
}

pub fn parseFeatureList(ctx: Ctx, s: *Stream, variation: bool) PE!?[]const v.FeatureTag {
    var list: std.ArrayList(v.FeatureTag) = .empty;
    errdefer list.deinit(ctx.arena);
    while (true) {
        const tag = s.string() orelse return null;
        if (tag.len != 4) return null;
        for (tag) |c| if (c < 0x20 or c > 0x7E) return null;
        var val: f32 = 1;
        if (variation) {
            val = @floatCast(s.number(ctx.arena) orelse return null);
        } else if (s.eatIdent("on")) {
            val = 1;
        } else if (s.eatIdent("off")) {
            val = 0;
        } else if (s.integer(ctx.arena)) |n| {
            if (n < 0) return null;
            val = @floatFromInt(n);
        }
        try list.append(ctx.arena, .{ .tag = tag[0..4].*, .value = val });
        if (!s.eatComma()) break;
    }
    return list.items;
}

pub fn parseDecorationLine(s: *Stream) ?v.TextDecorationLine {
    var r: v.TextDecorationLine = .{};
    if (s.eatIdent("none")) return r;
    var any = false;
    while (s.ident()) |n| {
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(n, "underline") and !r.underline) r.underline = true else if (eq(n, "overline") and !r.overline) r.overline = true else if (eq(n, "line-through") and !r.line_through) r.line_through = true else if (eq(n, "blink") and !r.blink) r.blink = true else if (eq(n, "spelling-error") and !r.spelling_error) r.spelling_error = true else if (eq(n, "grammar-error") and !r.grammar_error) r.grammar_error = true else {
            s.i -= 1;
            break;
        }
        any = true;
    }
    return if (any) r else null;
}

pub fn parseTextBoxEdge(s: *Stream) ?v.TextBoxEdge {
    if (s.eatIdent("auto")) return .{};
    const over = keyword(v.TextEdge, s) orelse return null;
    var r: v.TextBoxEdge = .{ .auto = false, .over = over };
    if (keyword(v.TextEdge, s)) |u| r.under = u;
    return r;
}

// --- Generated content and lists

pub fn parseListStyleType(s: *Stream) ?v.ListStyleType {
    if (s.string()) |str| return .{ .string = str };
    if (keyword(v.ListStyleKeyword, s)) |k| return .{ .keyword = k };
    if (s.ident()) |n| {
        if (isReservedIdent(n)) return null;
        return .{ .custom = n };
    }
    return null;
}

fn parseCounterStyle(s: *Stream) ?v.ListStyleType {
    if (keyword(v.ListStyleKeyword, s)) |k| return .{ .keyword = k };
    if (s.ident()) |n| return .{ .custom = n };
    return null;
}

fn parseContentItems(ctx: Ctx, s: *Stream, out: *std.ArrayList(v.ContentItem)) PE!bool {
    const a = ctx.arena;
    while (s.peek()) |p| {
        if (p.isDelim('/')) break;
        if (s.string()) |str| {
            try out.append(a, .{ .string = str });
            continue;
        }
        if (s.url()) |u| {
            try out.append(a, .{ .url = resolveUrl(ctx, u) });
            continue;
        }
        if (keyword(enum { open_quote, close_quote, no_open_quote, no_close_quote }, s)) |k| {
            try out.append(a, switch (k) {
                .open_quote => .open_quote,
                .close_quote => .close_quote,
                .no_open_quote => .no_open_quote,
                .no_close_quote => .no_close_quote,
            });
            continue;
        }
        if (s.function("counter")) |fs| {
            var f = fs;
            const n = f.ident() orelse return false;
            var style: v.ListStyleType = .{ .keyword = .decimal };
            if (f.eatComma()) style = parseCounterStyle(&f) orelse return false;
            if (!f.atEnd()) return false;
            try out.append(a, .{ .counter = .{ .name = n, .style = style } });
            continue;
        }
        if (s.function("counters")) |fs| {
            var f = fs;
            const n = f.ident() orelse return false;
            if (!f.eatComma()) return false;
            const sep = f.string() orelse return false;
            var style: v.ListStyleType = .{ .keyword = .decimal };
            if (f.eatComma()) style = parseCounterStyle(&f) orelse return false;
            if (!f.atEnd()) return false;
            try out.append(a, .{ .counters = .{ .name = n, .sep = sep, .style = style } });
            continue;
        }
        if (s.function("attr")) |fs| {
            var f = fs;
            const n = f.ident() orelse return false;
            if (!f.atEnd()) return false;
            try out.append(a, .{ .attr = try lower(a, n) });
            continue;
        }
        if (try parseImage(ctx, s)) |img| {
            if (img == .url) try out.append(a, .{ .url = img.url }) else try out.append(a, .{ .url = "" });
            continue;
        }
        return false;
    }
    return true;
}

pub fn parseContent(ctx: Ctx, s: *Stream) PE!?v.Content {
    if (s.eatIdent("normal")) return .normal;
    if (s.eatIdent("none")) return .none;
    var items: std.ArrayList(v.ContentItem) = .empty;
    errdefer items.deinit(ctx.arena);
    if (!try parseContentItems(ctx, s, &items)) return null;
    if (items.items.len == 0) return null;
    var alt: std.ArrayList(v.ContentItem) = .empty;
    errdefer alt.deinit(ctx.arena);
    if (s.eatDelim('/')) {
        if (!try parseContentItems(ctx, s, &alt)) return null;
    }
    return .{ .list = .{ .items = items.items, .alt = alt.items } };
}

pub fn parseCounterList(ctx: Ctx, s: *Stream, id: Id) PE!?[]const v.CounterEntry {
    var list: std.ArrayList(v.CounterEntry) = .empty;
    errdefer list.deinit(ctx.arena);
    const default: i32 = if (id == .counter_increment) 1 else 0;
    while (!s.atEnd()) {
        var e: v.CounterEntry = .{ .name = "", .value = default, .implicit = true };
        if (id == .counter_reset) if (s.function("reversed")) |fs| {
            var f = fs;
            e.name = f.ident() orelse return null;
            if (!f.atEnd()) return null;
            // Blink supports reversed() for the list-item counter only.
            if (!std.mem.eql(u8, e.name, "list-item")) return null;
            e.reversed = true;
            if (s.integer(ctx.arena)) |n| {
                e.value = @intCast(std.math.clamp(n, std.math.minInt(i32), std.math.maxInt(i32)));
                e.implicit = false;
            }
            try list.append(ctx.arena, e);
            continue;
        };
        const n = s.ident() orelse return null;
        if (isReservedIdent(n) or std.ascii.eqlIgnoreCase(n, "none")) return null;
        e.name = n;
        if (s.integer(ctx.arena)) |x| {
            e.value = @intCast(std.math.clamp(x, std.math.minInt(i32), std.math.maxInt(i32)));
            e.implicit = false;
        }
        try list.append(ctx.arena, e);
    }
    if (list.items.len == 0) return null;
    return list.items;
}
