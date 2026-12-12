//! Parsing of alignment and grid values.

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("values.zig");
const numeric = @import("numeric.zig");
const Stream = numeric.Stream;
const props = @import("properties.zig");
const Id = props.Id;
const PE = Allocator.Error;
const pp = @import("parse_props.zig");
const Ctx = pp.Ctx;
const lpNonNeg = pp.lpNonNeg;
const isReservedIdent = pp.isReservedIdent;

// --- Alignment

pub fn parseAlign(s: *Stream, id: Id) ?v.Align {
    const eq = std.ascii.eqlIgnoreCase;
    const is_content = id == .justify_content or id == .align_content;
    const is_justify = id == .justify_content or id == .justify_items or id == .justify_self;
    const n = s.ident() orelse return null;
    // Single keywords.
    if (eq(n, "normal")) return .{ .kw = .normal };
    if (eq(n, "auto") and (id == .align_self or id == .justify_self)) return .{ .kw = .auto };
    if (eq(n, "stretch") and id != .justify_content) return .{ .kw = .stretch };
    if (eq(n, "stretch") and id == .justify_content) return .{ .kw = .stretch };
    // anchor-center is only valid in align-self / justify-self.
    if (eq(n, "anchor-center") and (id == .align_self or id == .justify_self)) return .{ .kw = .anchor_center };
    if (eq(n, "baseline")) return .{ .kw = .baseline };
    if (eq(n, "first") and s.eatIdent("baseline")) return .{ .kw = .baseline };
    if (eq(n, "last") and s.eatIdent("baseline")) return .{ .kw = .last_baseline };
    if (is_content) {
        if (eq(n, "space-between")) return .{ .kw = .space_between };
        if (eq(n, "space-around")) return .{ .kw = .space_around };
        if (eq(n, "space-evenly")) return .{ .kw = .space_evenly };
    }
    if (id == .justify_items and eq(n, "legacy")) {
        if (s.keyword(enum { left, right, center })) |k| return .{ .kw = .legacy, .legacy = switch (k) {
            .left => .left,
            .right => .right,
            .center => .center,
        } };
        return .{ .kw = .legacy };
    }
    if (id == .justify_items and (eq(n, "left") or eq(n, "right") or eq(n, "center"))) {
        if (s.eatIdent("legacy")) return .{ .kw = .legacy, .legacy = if (eq(n, "left")) .left else if (eq(n, "right")) .right else .center };
    }
    var overflow: v.OverflowAlign = .default;
    var kwname = n;
    if (eq(n, "safe") or eq(n, "unsafe")) {
        overflow = if (eq(n, "safe")) .safe else .unsafe;
        kwname = s.ident() orelse return null;
    }
    const pos = numeric.keywordFromName(enum { center, start, end, self_start, self_end, flex_start, flex_end, left, right }, kwname) orelse return null;
    if ((pos == .left or pos == .right) and !is_justify) return null;
    if ((pos == .self_start or pos == .self_end) and is_content) return null;
    return .{ .overflow = overflow, .kw = switch (pos) {
        .center => .center,
        .start => .start,
        .end => .end,
        .self_start => .self_start,
        .self_end => .self_end,
        .flex_start => .flex_start,
        .flex_end => .flex_end,
        .left => .left,
        .right => .right,
    } };
}

// --- Grid

fn parseBreadth(ctx: Ctx, s: *Stream, allow_flex: bool) ?v.BreadthT(v.specified) {
    if (s.eatIdent("auto")) return .auto;
    if (s.eatIdent("min-content")) return .min_content;
    if (s.eatIdent("max-content")) return .max_content;
    const m = s.mark();
    if (allow_flex) if (s.numericOf(ctx.arena, &.{.flex}, false)) |f| {
        const val = numeric.evalConstant(f) orelse {
            s.reset(m);
            return null;
        };
        if (val < 0) {
            s.reset(m);
            return null;
        }
        return .{ .fr = @floatCast(val) };
    };
    if (lpNonNeg(ctx, s)) |l| return .{ .lp = l };
    return null;
}

pub fn parseTrackSize(ctx: Ctx, s: *Stream) ?v.TrackSizeT(v.specified) {
    if (s.function("minmax")) |fs| {
        var f = fs;
        const mn = parseBreadth(ctx, &f, false) orelse return null;
        if (!f.eatComma()) return null;
        const mx = parseBreadth(ctx, &f, true) orelse return null;
        if (!f.atEnd()) return null;
        return .{ .minmax = .{ mn, mx } };
    }
    if (s.function("fit-content")) |fs| {
        var f = fs;
        const l = lpNonNeg(ctx, &f) orelse return null;
        if (!f.atEnd()) return null;
        return .{ .fit_content = l };
    }
    const b = parseBreadth(ctx, s, true) orelse return null;
    return .{ .breadth = b };
}

pub fn parseLineNames(ctx: Ctx, s: *Stream) PE!?[]const []const u8 {
    const p = s.peek() orelse return null;
    if (!(p == .block and p.block.kind == .bracket)) return null;
    s.i += 1;
    var inner = Stream{ .items = p.block.items };
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(ctx.arena);
    while (inner.ident()) |n| {
        if (std.ascii.eqlIgnoreCase(n, "span") or std.ascii.eqlIgnoreCase(n, "auto") or isReservedIdent(n)) return null;
        try list.append(ctx.arena, n);
    }
    if (!inner.atEnd()) return null;
    return list.items;
}

pub fn parseTrackList(ctx: Ctx, s: *Stream) PE!?v.TrackListT(v.specified) {
    const a = ctx.arena;
    if (s.eatIdent("none")) return .none;
    if (s.eatIdent("masonry")) return .masonry;
    if (s.eatIdent("subgrid")) {
        var names: std.ArrayList([]const []const u8) = .empty;
        while (try parseLineNames(ctx, s)) |n| try names.append(a, n);
        return .{ .subgrid = names.items };
    }
    var list: std.ArrayList(v.TrackEntryT(v.specified)) = .empty;
    errdefer list.deinit(a);
    var tracks: usize = 0;
    var auto_repeat = false;
    while (!s.atEnd()) {
        if (try parseLineNames(ctx, s)) |n| {
            try list.append(a, .{ .names = n });
            continue;
        }
        if (s.function("repeat")) |fs| {
            var f = fs;
            var count: i32 = 0;
            if (f.eatIdent("auto-fill")) {
                count = 0;
            } else if (f.eatIdent("auto-fit")) {
                count = -1;
            } else {
                const n = f.integer(a) orelse return null;
                if (n < 1) return null;
                count = @intCast(@min(n, 10000));
            }
            if (count <= 0) {
                if (auto_repeat) return null;
                auto_repeat = true;
            }
            if (!f.eatComma()) return null;
            var entries: std.ArrayList(v.TrackEntryNoRepeat(v.specified)) = .empty;
            var inner_tracks: usize = 0;
            entries: while (!f.atEnd()) {
                if (try parseLineNames(ctx, &f)) |n| {
                    try entries.append(a, .{ .names = n });
                    continue :entries;
                }
                const ts = parseTrackSize(ctx, &f) orelse return null;
                try entries.append(a, .{ .size = ts });
                inner_tracks += 1;
            }
            if (inner_tracks == 0) return null;
            try list.append(a, .{ .repeat = .{ .count = count, .entries = entries.items } });
            tracks += 1;
            continue;
        }
        const ts = parseTrackSize(ctx, s) orelse return null;
        try list.append(a, .{ .size = ts });
        tracks += 1;
    }
    if (tracks == 0) return null;
    return .{ .list = list.items };
}

pub fn parseAreas(ctx: Ctx, s: *Stream) PE!?v.GridAreas {
    const a = ctx.arena;
    var rows: std.ArrayList([]const u8) = .empty;
    var cells: std.ArrayList([]const []const u8) = .empty;
    errdefer rows.deinit(a);
    errdefer cells.deinit(a);
    while (s.string()) |str| {
        var tokens: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        chars: while (i < str.len) {
            const c = str[i];
            if (c == ' ' or c == '\t' or c == '\n') {
                i += 1;
                continue :chars;
            }
            if (c == '.') {
                while (i < str.len and str[i] == '.') i += 1;
                try tokens.append(a, ".");
                continue :chars;
            }
            const start = i;
            while (i < str.len and str[i] != ' ' and str[i] != '\t' and str[i] != '\n' and str[i] != '.') i += 1;
            if (i == start) return null;
            try tokens.append(a, str[start..i]);
        }
        if (tokens.items.len == 0) return null;
        try rows.append(a, str);
        try cells.append(a, tokens.items);
    }
    if (rows.items.len == 0) return null;
    const ncols = cells.items[0].len;
    for (cells.items) |r| if (r.len != ncols) return null;
    // Each named area must be a rectangle.
    var areas: std.ArrayList(v.GridArea) = .empty;
    errdefer areas.deinit(a);
    for (cells.items, 0..) |r, ri| cols: for (r, 0..) |name_, ci| {
        if (std.mem.eql(u8, name_, ".")) continue :cols;
        var found = false;
        for (areas.items) |*ar| if (std.mem.eql(u8, ar.name, name_)) {
            found = true;
            ar.row_end = @max(ar.row_end, @as(u32, @intCast(ri + 1)));
            ar.col_end = @max(ar.col_end, @as(u32, @intCast(ci + 1)));
            ar.row_start = @min(ar.row_start, @as(u32, @intCast(ri)));
            ar.col_start = @min(ar.col_start, @as(u32, @intCast(ci)));
        };
        if (!found) try areas.append(a, .{ .name = name_, .row_start = @intCast(ri), .row_end = @intCast(ri + 1), .col_start = @intCast(ci), .col_end = @intCast(ci + 1) });
    };
    for (areas.items) |ar| {
        for (ar.row_start..ar.row_end) |ri| for (ar.col_start..ar.col_end) |ci| {
            if (!std.mem.eql(u8, cells.items[ri][ci], ar.name)) return null;
        };
    }
    // Normalize row strings to single-space separated tokens.
    var norm: std.ArrayList([]const u8) = .empty;
    errdefer norm.deinit(a);
    for (cells.items) |r| try norm.append(a, try std.mem.join(a, " ", r));
    return .{ .rows = norm.items, .columns = @intCast(ncols), .areas = areas.items };
}

pub fn parseGridLine(ctx: Ctx, s: *Stream) ?v.GridLine {
    if (s.eatIdent("auto")) return .{};
    var gl: v.GridLine = .{ .auto = false };
    var any = false;
    while (!s.atEnd()) {
        const p = s.peek().?;
        if (p.isDelim('/')) break;
        if (!gl.span and s.eatIdent("span")) {
            gl.span = true;
            any = true;
            continue;
        }
        if (gl.int == 0) if (s.integer(ctx.arena)) |n| {
            if (n == 0) return null;
            gl.int = @intCast(std.math.clamp(n, -10000, 10000));
            any = true;
            continue;
        };
        if (gl.name == null) if (s.ident()) |n| {
            if (isReservedIdent(n) or std.ascii.eqlIgnoreCase(n, "auto") or std.ascii.eqlIgnoreCase(n, "span")) return null;
            gl.name = n;
            any = true;
            continue;
        };
        return null;
    }
    if (!any) return null;
    if (gl.span and gl.int < 0) return null;
    if (gl.span and gl.int == 0 and gl.name == null) return null;
    if (gl.span and gl.int == 0) gl.int = 1;
    return gl;
}
