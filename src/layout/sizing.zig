//! Box model resolution (lengths, margins, min/max constraints, aspect
//! ratios) and intrinsic widths.

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("../css/values.zig");
const unit = @import("unit.zig");
const LU = unit.LU;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const inline_mod = @import("inline.zig");
const table_mod = @import("table.zig");
const control_mod = @import("control.zig");
const flex_mod = @import("flex.zig");
const grid_mod = @import("grid.zig");
const multicol_mod = @import("multicol.zig");

const Ctx = @import("layout.zig").Ctx;
const containedContentWidth = @import("block.zig").containedContentWidth;
const layoutReplaced = @import("atomic.zig").layoutReplaced;
const lu32 = @import("layout_cache.zig").lu32;
const markStale = @import("layout_cache.zig").markStale;
const optIs = @import("layout_cache.zig").optIs;
const optLu32 = @import("layout_cache.zig").optLu32;
const usesCbHeight = @import("layout_cache.zig").usesCbHeight;

pub fn resolveLength(s: v.ComputedSize, basis: LU) LU {
    return switch (s) {
        .px => |p| unit.fromPx(p),
        .percent => |pc| unit.fromPx(unit.toPx(basis) * pc / 100),
        .calc => |n| unit.fromPx(@floatCast(@import("../css/numeric.zig").evalComputed(n.*, unit.toPx(basis)))),
        else => 0,
    };
}

fn resolveMargin(s: v.ComputedSize, basis: LU) LU {
    return resolveLength(s, basis);
}

pub fn resolveBoxModel(b: *Box, cb_width: LU) void {
    b.gutter = 0;
    defer applyScrollbarGutter(b);
    const s = b.style;
    b.border = .{
        .top = unit.fromPx(s.border_top_width),
        .right = unit.fromPx(s.border_right_width),
        .bottom = unit.fromPx(s.border_bottom_width),
        .left = unit.fromPx(s.border_left_width),
    };
    b.padding = .{
        .top = resolveLength(s.padding_top, cb_width),
        .right = resolveLength(s.padding_right, cb_width),
        .bottom = resolveLength(s.padding_bottom, cb_width),
        .left = resolveLength(s.padding_left, cb_width),
    };
    b.margin = .{
        .top = resolveMargin(s.margin_top, cb_width),
        .right = resolveMargin(s.margin_right, cb_width),
        .bottom = resolveMargin(s.margin_bottom, cb_width),
        .left = resolveMargin(s.margin_left, cb_width),
    };
}

/// scrollbar-gutter: stable reserves room for a (15px classic) scrollbar
/// between the border and the padding of a scroll container.
fn applyScrollbarGutter(b: *Box) void {
    const s = b.style;
    if (s.scrollbar_gutter == .auto or b.kind == .inline_box or b.kind == .text) return;
    const scrolls = struct {
        fn f(o: v.Overflow) bool {
            return o == .hidden or o == .auto or o == .scroll;
        }
    }.f;
    if (!scrolls(s.overflow_y) and !scrolls(s.overflow_x)) return;
    if (s.scrollbar_width == .none) return;
    const g = unit.fromInt(if (s.scrollbar_width == .thin) 11 else 15);
    b.padding.right += g;
    b.gutter = g;
    if (s.scrollbar_gutter == .stable_both_edges) {
        b.padding.left += g;
        b.gutter += g;
    }
}

pub fn resolveInlineBoxModel(ctx: *Ctx, b: *Box, cb_width: LU) void {
    resolveBoxModel(b, cb_width);
    computeRelOffset(b, cb_width, ctx.cb_height);
}

/// position: relative offsets (top/left win over bottom/right). Percent
/// top/bottom need a definite containing block height.
pub fn computeRelOffset(b: *Box, cb_w: LU, cb_h: ?LU) void {
    b.rel_x = 0;
    b.rel_y = 0;
    const s = b.style;
    if (s.position != .relative) return;
    if (s.left.isLength()) {
        b.rel_x = resolveLength(s.left, cb_w);
    } else if (s.right.isLength()) b.rel_x = -resolveLength(s.right, cb_w);
    if (resolveHeight(s.top, cb_h)) |t| {
        b.rel_y = t;
    } else if (resolveHeight(s.bottom, cb_h)) |bt| b.rel_y = -bt;
}

/// Content-box width from a specified `width` (handles box-sizing).
pub fn specifiedContentWidth(b: *Box, cb_width: LU) ?LU {
    const s = b.style;
    if (!s.width.isLength()) return null;
    const w = resolveLength(s.width, cb_width);
    if (s.box_sizing == .border_box) return @max(0, w - b.border.horizontal() - b.padding.horizontal());
    // The scrollbar gutter comes out of the content box.
    return @max(0, w - b.gutter);
}

/// Resolves a height-like size against a containing block height (null
/// when it depends on an indefinite one).
pub fn resolveHeight(sz: v.ComputedSize, cb_height: ?LU) ?LU {
    return switch (sz) {
        .px => |p| unit.fromPx(p),
        .percent, .calc => if (cb_height) |ch| resolveLength(sz, ch) else null,
        else => null,
    };
}

pub fn specifiedContentHeight(b: *Box, cb_height: ?LU) ?LU {
    const s = b.style;
    const h = resolveHeight(s.height, cb_height) orelse return null;
    if (s.box_sizing == .border_box) return @max(0, h - b.border.vertical() - b.padding.vertical());
    return h;
}

pub fn minMaxConstrainWidth(b: *Box, content_w: LU, cb_width: LU) LU {
    const s = b.style;
    var w = content_w;
    const extra: LU = if (s.box_sizing == .border_box) b.border.horizontal() + b.padding.horizontal() else 0;
    if (s.max_width.isLength()) w = @min(w, resolveLength(s.max_width, cb_width) - extra);
    if (s.min_width.isLength()) w = @max(w, resolveLength(s.min_width, cb_width) - extra);
    return @max(0, w);
}

/// min-width / max-width: min-content, max-content and fit-content (e.g.
/// the UA fieldset rule). `avail` is the content width available for
/// fit-content.
pub fn applyIntrinsicMinWidth(ctx: *Ctx, b: *Box, content_w: LU) !LU {
    return applyIntrinsicMinMax(ctx, b, content_w, content_w);
}

fn isIntrinsicKeyword(sz: v.ComputedSize) bool {
    return sz == .min_content or sz == .max_content or sz == .fit_content;
}

pub fn applyIntrinsicMinMax(ctx: *Ctx, b: *Box, content_w: LU, avail: LU) !LU {
    const s = b.style;
    if (!isIntrinsicKeyword(s.max_width) and !isIntrinsicKeyword(s.min_width)) return content_w;
    const intr = try intrinsicWidths(ctx, b);
    const pick = struct {
        fn f(sz: v.ComputedSize, i: Intrinsic, av: LU) LU {
            return switch (sz) {
                .min_content => i.min,
                .max_content => i.max,
                else => @min(@max(i.min, av), i.max),
            };
        }
    }.f;
    var w = content_w;
    if (isIntrinsicKeyword(s.max_width)) w = @min(w, pick(s.max_width, intr, avail));
    if (isIntrinsicKeyword(s.min_width)) w = @max(w, pick(s.min_width, intr, avail));
    return w;
}

/// The preferred aspect ratio (width / height) from aspect-ratio, if it
/// applies to a non-replaced box.
pub fn styleRatio(b: *const Box) ?f32 {
    const r = b.style.aspect_ratio.ratio orelse return null;
    if (r[0] <= 0 or r[1] <= 0) return null;
    return r[0] / r[1];
}

/// Content height from the aspect ratio for a content width.
pub fn ratioContentHeight(b: *const Box, content_w: LU, ratio: f32) LU {
    if (b.style.box_sizing == .border_box and !b.style.aspect_ratio.auto) {
        const bw = content_w + b.border.horizontal() + b.padding.horizontal();
        return @max(0, unit.fromPx(unit.toPx(bw) / ratio) - b.border.vertical() - b.padding.vertical());
    }
    return unit.fromPx(unit.toPx(content_w) / ratio);
}

/// Content width from the aspect ratio for a content height.
pub fn ratioContentWidth(b: *const Box, content_h: LU, ratio: f32) LU {
    if (b.style.box_sizing == .border_box and !b.style.aspect_ratio.auto) {
        const bh = content_h + b.border.vertical() + b.padding.vertical();
        return @max(0, unit.fromPx(unit.toPx(bh) * ratio) - b.border.horizontal() - b.padding.horizontal());
    }
    return unit.fromPx(unit.toPx(content_h) * ratio);
}

pub fn minMaxConstrainHeight(b: *Box, content_h: LU, cb_height: ?LU) LU {
    const s = b.style;
    var h = content_h;
    const extra: LU = if (s.box_sizing == .border_box) b.border.vertical() + b.padding.vertical() else 0;
    if (resolveHeight(s.max_height, cb_height)) |mx| h = @min(h, mx - extra);
    if (resolveHeight(s.min_height, cb_height)) |mn| h = @max(h, mn - extra);
    return @max(0, h);
}

pub const Intrinsic = struct { min: LU, max: LU };

/// Min/max-content widths of a box's content box.
pub const IntrinsicKey = struct { box: *Box, multicol: bool, cb_height: ?LU, forced: ?LU };

/// A box's intrinsic widths by the other inputs (Box.imemo), in 32-bit
/// units as Blink's LayoutUnit (widths or inputs beyond them are not
/// kept).
pub const IntrinsicMemo = struct {
    // zlinter-disable-next-line no_undefined - the first `n` are in use (set as they are added)
    keys: [3]Packed = undefined,
    /// Min- and max-content widths.
    // zlinter-disable-next-line no_undefined - the first `n` are in use (set with the keys)
    vals: [3][2]i32 = undefined,
    n: u8 = 0,
    next: u8 = 0,
    /// Widths were left out (not in 32 bits).
    left_out: bool = false,
    /// Inline content prepared while measuring it (inline.zig, Kept).
    kept: ?*const anyopaque = null,
    /// The layout (Ctx.gen) that kept it (in that layout's Ctx.temp: freed
    /// with it, so only that layout reads it).
    kept_gen: u32 = 0,

    const Inputs = struct { multicol: bool, cb_height: ?LU, forced: ?LU };
    const Packed = struct { multicol: bool, cb_height: ?i32, forced: ?i32 };

    fn pack(k: Inputs) ?Packed {
        return .{ .multicol = k.multicol, .cb_height = optLu32(k.cb_height) orelse return null, .forced = optLu32(k.forced) orelse return null };
    }

    fn get(m: *const IntrinsicMemo, k: Inputs) ?Intrinsic {
        for (m.keys[0..m.n], m.vals[0..m.n]) |x, r| {
            if (x.multicol == k.multicol and optIs(x.cb_height, k.cb_height) and optIs(x.forced, k.forced)) return .{ .min = r[0], .max = r[1] };
        }
        return null;
    }

    fn put(m: *IntrinsicMemo, k: Inputs, r: Intrinsic) void {
        const pk = pack(k);
        const lo = lu32(r.min);
        const hi = lu32(r.max);
        if (pk == null or lo == null or hi == null) {
            m.left_out = true;
            return;
        }
        const w: [2]i32 = .{ lo.?, hi.? };
        const i = if (m.n < 3) m.n else m.next;
        m.keys[i] = pk.?;
        m.vals[i] = w;
        if (m.n < 3) m.n += 1 else m.next = (m.next + 1) % 3;
    }
};

/// The inline content of `b` prepared while measuring it (inline.zig, Kept).
pub fn keptInline(ctx: *const Ctx, b: *const Box) ?*const anyopaque {
    const p = b.imemo orelse return null;
    const m: *const IntrinsicMemo = @ptrCast(@alignCast(p));
    return if (m.kept_gen == ctx.gen) m.kept else null;
}

pub fn keepInline(ctx: *Ctx, b: *Box, k: *const anyopaque) !void {
    const m: *IntrinsicMemo = if (b.imemo) |p| @ptrCast(@alignCast(p)) else blk: {
        const nm = try ctx.arena.create(IntrinsicMemo);
        nm.* = .{};
        b.imemo = nm;
        break :blk nm;
    };
    m.kept = k;
    m.kept_gen = ctx.gen;
}

/// Min- and max-content widths of a box's content box (memoized: flex,
/// grid, tables and shrink-to-fit ask for the same boxes repeatedly).
pub fn intrinsicWidths(ctx: *Ctx, b: *Box) Allocator.Error!Intrinsic {
    const key: IntrinsicMemo.Inputs = .{ .multicol = ctx.multicol_inner == b, .cb_height = if (usesCbHeight(b) or b.kind == .replaced or styleRatio(b) != null) ctx.cb_height else null, .forced = ctx.forced_def_height };
    // (Kept on the box: valid as long as it is, its subtree being the
    // same; reused boxes keep them from layout to layout.)
    if (b.imemo) |p| {
        const m: *const IntrinsicMemo = @ptrCast(@alignCast(p));
        if (m.get(key)) |r| return r;
    }
    // Measuring changes the subtree's boxes.
    markStale(b);
    const r = try intrinsicWidthsUncached(ctx, b);
    const m: *IntrinsicMemo = if (b.imemo) |p| @ptrCast(@alignCast(p)) else blk: {
        const nm = try ctx.arena.create(IntrinsicMemo);
        nm.* = .{};
        b.imemo = nm;
        break :blk nm;
    };
    m.put(key, r);
    return r;
}

fn intrinsicWidthsUncached(ctx: *Ctx, b: *Box) Allocator.Error!Intrinsic {
    switch (b.kind) {
        .replaced => {
            resolveBoxModel(b, 0);
            layoutReplaced(ctx, b, 0);
            const w = b.width - b.border.horizontal() - b.padding.horizontal();
            return .{ .min = w, .max = w };
        },
        .control => {
            resolveBoxModel(b, 0);
            try control_mod.layoutControl(ctx, b, 0);
            const w = b.width - b.border.horizontal() - b.padding.horizontal();
            return .{ .min = w, .max = w };
        },
        .table => {
            const t = try table_mod.intrinsicWidths(ctx, b);
            return t;
        },
        .block_flow, .inline_box, .text, .line_break, .word_break, .marker, .table_section, .table_row, .table_cell, .table_caption, .table_column_group, .table_column => {},
    }
    if (containedContentWidth(b)) |cw| if (b.kind == .block_flow) return .{ .min = cw, .max = cw };
    if (flex_mod.isFlexContainer(b)) return flex_mod.intrinsicWidths(ctx, b);
    if (grid_mod.isGridContainer(b)) return grid_mod.intrinsicWidths(ctx, b);
    if (multicol_mod.isMulticol(b) and ctx.multicol_inner != b) {
        const saved = ctx.multicol_inner;
        ctx.multicol_inner = b;
        defer ctx.multicol_inner = saved;
        var r = try intrinsicWidths(ctx, b);
        const s = b.style;
        const gap: LU = if (s.column_gap) |g| @max(0, unit.fromPx(g.resolve(0))) else unit.fromPx(s.font_size);
        if (s.rare.column_width) |cw| {
            r.min = @min(r.min, unit.fromPx(cw));
            const n: LU = if (s.rare.column_count) |cc| @max(1, cc) else 1;
            r.max = @max(r.max, unit.fromPx(cw)) * n + gap * (n - 1);
        } else if (s.rare.column_count) |cc| {
            const n: LU = @max(1, cc);
            r.max = r.max * n + gap * (n - 1);
            r.min = r.min * n + gap * (n - 1);
        }
        return r;
    }
    if (b.children_inline) return inlineIntrinsic(ctx, b);
    var r: Intrinsic = .{ .min = 0, .max = 0 };
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.isOutOfFlow() or ch.hidden_content) continue;
        const ci = try outerIntrinsic(ctx, ch);
        r.min = @max(r.min, ci.min);
        r.max = @max(r.max, ci.max);
    }
    return r;
}

/// Intrinsic widths of a box's margin box (as a child contributes them).
pub fn outerIntrinsic(ctx: *Ctx, b: *Box) Allocator.Error!Intrinsic {
    resolveBoxModel(b, 0);
    const s = b.style;
    const ml: LU = if (s.margin_left == .auto or s.margin_left == .percent) 0 else b.margin.left;
    const mr: LU = if (s.margin_right == .auto or s.margin_right == .percent) 0 else b.margin.right;
    const horiz = b.border.horizontal() + b.padding.horizontal();
    if (b.kind == .table) {
        const t = try table_mod.intrinsicWidths(ctx, b);
        // Table intrinsic widths already include borders.
        return .{ .min = t.min + ml + mr, .max = t.max + ml + mr };
    }
    var inner: Intrinsic = .{ .min = 0, .max = 0 };
    if (b.kind == .replaced or b.kind == .control) {
        inner = try intrinsicWidths(ctx, b);
        resolveBoxModel(b, 0);
    } else if (s.width == .px) {
        const w = specifiedContentWidth(b, 0).?;
        inner = .{ .min = w, .max = w };
    } else {
        inner = try intrinsicWidths(ctx, b);
        inner.min = minMaxConstrainWidth(b, inner.min, 0);
        inner.max = minMaxConstrainWidth(b, inner.max, 0);
    }
    return .{ .min = inner.min + horiz + ml + mr, .max = inner.max + horiz + ml + mr };
}

fn inlineIntrinsic(ctx: *Ctx, b: *Box) Allocator.Error!Intrinsic {
    // Lay out with "infinite" width for max-content, and with zero width for
    // min-content; widths of the resulting lines give the intrinsic sizes.
    const content_x = b.border.left + b.padding.left;
    const saved = ctx.intrinsic_pass;
    ctx.intrinsic_pass = true;
    defer ctx.intrinsic_pass = saved;
    const saved_sizing = ctx.sizing_widths;
    ctx.sizing_widths = true;
    defer ctx.sizing_widths = saved_sizing;
    // (The layouts are only measured: kept in scratch memory.)
    _ = try ctx.scratchBegin();
    defer ctx.scratchEnd();
    const ifcs = try inline_mod.layoutInlineMinMax(ctx, b, unit.max / 4, content_x);
    b.ifc = null;
    return .{ .min = linesWidth(ifcs[1], content_x), .max = linesWidth(ifcs[0], content_x) };
}

fn linesWidth(ifc: *inline_mod.InlineLayout, content_x: LU) LU {
    var w: LU = 0;
    for (ifc.fragments) |f| {
        const right = switch (f.kind) {
            .atomic => f.rect.x + f.rect.w + f.box.margin.right,
            .marker => continue,
            .inline_box => f.rect.x + f.rect.w + (if (f.has_end) f.box.margin.right else 0),
            .text, .line_break => f.rect.x + f.rect.w,
        };
        w = @max(w, right - content_x);
    }
    return w;
}
