//! Block-level layout: block boxes, their margins and heights, and their
//! contents.

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("../css/values.zig");
const unit = @import("unit.zig");
const LU = unit.LU;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const float_mod = @import("float.zig");
const table_mod = @import("table.zig");
const control_mod = @import("control.zig");
const flex_mod = @import("flex.zig");
const grid_mod = @import("grid.zig");
const multicol_mod = @import("multicol.zig");

const BlockFlow = @import("block_flow.zig").BlockFlow;
const Ctx = @import("layout.zig").Ctx;
const FloatIO = @import("layout_cache.zig").FloatIO;
const FloatsAround = @import("layout_cache.zig").FloatsAround;
const LayCache = @import("layout_cache.zig").LayCache;
const LayKey = @import("layout_cache.zig").LayKey;
const LayRecord = @import("layout_cache.zig").LayRecord;
const OofEntry = @import("layout_cache.zig").OofEntry;
const PackedRecord = @import("layout_cache.zig").PackedRecord;
const applyIntrinsicMinMax = @import("sizing.zig").applyIntrinsicMinMax;
const applyIntrinsicMinWidth = @import("sizing.zig").applyIntrinsicMinWidth;
const computeRelOffset = @import("sizing.zig").computeRelOffset;
const floatsAround = @import("layout_cache.zig").floatsAround;
const intrinsicWidths = @import("sizing.zig").intrinsicWidths;
const layoutMarker = @import("atomic.zig").layoutMarker;
const layoutReplaced = @import("atomic.zig").layoutReplaced;
const layoutTableKept = @import("layout_cache.zig").layoutTableKept;
const lu32 = @import("layout_cache.zig").lu32;
const markStale = @import("layout_cache.zig").markStale;
const minMaxConstrainHeight = @import("sizing.zig").minMaxConstrainHeight;
const minMaxConstrainWidth = @import("sizing.zig").minMaxConstrainWidth;
const optLu = @import("layout_cache.zig").optLu;
const ratioContentHeight = @import("sizing.zig").ratioContentHeight;
const renderedLegend = @import("block_flow.zig").renderedLegend;
const resolveBoxModel = @import("sizing.zig").resolveBoxModel;
const sameLayoutAtWidth = @import("layout_cache.zig").sameLayoutAtWidth;
const shiftContent = @import("block_flow.zig").shiftContent;
const specifiedContentHeight = @import("sizing.zig").specifiedContentHeight;
const specifiedContentWidth = @import("sizing.zig").specifiedContentWidth;
const styleRatio = @import("sizing.zig").styleRatio;
const usesCbHeight = @import("layout_cache.zig").usesCbHeight;

/// Margin strut for collapsing (largest positive, most negative).
pub const Strut = struct {
    pos: LU = 0,
    neg: LU = 0,
    /// Quirky (UA `__qem`) positive margins are tracked separately: quirky
    /// containers ignore them at their start and end (like Blink's NGMarginStrut).
    quirky_pos: LU = 0,
    quirky_start: bool = false,

    pub fn add(s: *Strut, m: LU) void {
        s.append(m, false);
    }
    pub fn append(s: *Strut, m: LU, quirky: bool) void {
        if (s.quirky_start and quirky) return;
        if (m < 0) {
            s.neg = @min(s.neg, m);
        } else if (quirky) {
            s.quirky_pos = @max(s.quirky_pos, m);
        } else {
            s.pos = @max(s.pos, m);
        }
    }
    pub fn merge(s: *Strut, o: Strut) void {
        s.pos = @max(s.pos, o.pos);
        s.neg = @min(s.neg, o.neg);
        s.quirky_pos = @max(s.quirky_pos, o.quirky_pos);
    }
    pub fn resolve(s: Strut) LU {
        return @max(s.pos, s.quirky_pos) + s.neg;
    }
    pub fn resolveQuirkyContainer(s: Strut) LU {
        return s.pos + s.neg;
    }
};

/// Body and table cells ignore quirky margins in quirks mode.
fn isQuirkyContainer(ctx: *const Ctx, b: *const Box) bool {
    return ctx.quirks and (b.isTag(.body) or b.isTag(.td) or b.isTag(.th));
}

/// Result of laying out a block-level box in flow, for margin collapsing.
pub const FlowResult = struct {
    /// Margins collapsing through the top edge (own margin-top + first child's).
    top_strut: Strut,
    bottom_strut: Strut,
    /// The box has no content and its top and bottom margins collapse together.
    collapses_through: bool,
};

/// Lays out a block-level box (block container, table, replaced, control)
/// given its containing block width. Sets width/height/box model; the caller
/// positions it.
pub fn layoutBlockLevel(ctx: *Ctx, b: *Box, cb_width: LU) Allocator.Error!void {
    _ = try layoutBlockLevelFlow(ctx, b, cb_width, false);
}

pub fn layoutBlockLevelFlow(ctx: *Ctx, b: *Box, cb_width: LU, quirky_start: bool) Allocator.Error!FlowResult {
    resolveBoxModel(b, cb_width);
    computeRelOffset(b, cb_width, ctx.cb_height);
    if (b.wm_root != .horizontal_tb and b.kind == .block_flow) {
        try layoutVerticalRoot(ctx, b, cb_width);
        resolveBlockMargins(b, cb_width, b.width);
        return marginOnly(b, quirky_start);
    }
    switch (b.kind) {
        .table => {
            try layoutTableKept(ctx, b, cb_width);
            return marginOnly(b, quirky_start);
        },
        .replaced => {
            layoutReplaced(ctx, b, cb_width);
            resolveBlockMargins(b, cb_width, b.width);
            return marginOnly(b, quirky_start);
        },
        .control => {
            try control_mod.layoutControl(ctx, b, cb_width);
            resolveBlockMargins(b, cb_width, b.width);
            return marginOnly(b, quirky_start);
        },
        .block_flow, .inline_box, .text, .line_break, .word_break, .marker, .table_section, .table_row, .table_cell, .table_caption, .table_column_group, .table_column => {},
    }

    // Width (CSS 2.1 10.3.3).
    const s = b.style;
    var content_w: LU = 0;
    const horiz = b.border.horizontal() + b.padding.horizontal();
    if (specifiedContentWidth(b, cb_width)) |w| {
        content_w = minMaxConstrainWidth(b, w, cb_width);
        content_w = try applyIntrinsicMinWidth(ctx, b, content_w);
    } else if (s.width == .fit_content or s.width == .min_content or s.width == .max_content) {
        const intr = try intrinsicWidths(ctx, b);
        const avail = cb_width - b.margin.left - b.margin.right - horiz;
        content_w = switch (s.width) {
            .min_content => intr.min,
            .max_content => intr.max,
            else => @min(@max(intr.min, avail), intr.max),
        };
        content_w = minMaxConstrainWidth(b, content_w, cb_width);
    } else if (blockJustifySelf(b) != null) {
        // justify-self on a block-level box: fit-content width.
        const avail = cb_width - b.margin.left - b.margin.right - horiz;
        const intr = try intrinsicWidths(ctx, b);
        content_w = minMaxConstrainWidth(b, @min(@max(intr.min, avail), intr.max), cb_width);
    } else {
        const ml: LU = if (s.margin_left == .auto) 0 else b.margin.left;
        const mr: LU = if (s.margin_right == .auto) 0 else b.margin.right;
        const avail = cb_width - ml - mr - horiz;
        content_w = minMaxConstrainWidth(b, avail, cb_width);
        content_w = try applyIntrinsicMinMax(ctx, b, content_w, avail);
    }
    b.width = content_w + horiz;
    resolveBlockMargins(b, cb_width, b.width);
    if (blockJustifySelf(b)) |js| if (s.margin_left != .auto and s.margin_right != .auto) {
        const free = cb_width - b.width - b.margin.left - b.margin.right;
        if (free > 0) switch (js) {
            .center => b.margin.left += @divTrunc(free, 2),
            .end, .right, .flex_end, .self_end => b.margin.left += free,
            .auto, .normal, .stretch, .baseline, .last_baseline, .start, .self_start, .flex_start, .left, .space_between, .space_around, .space_evenly, .anchor_center, .legacy => {},
        };
    };

    return layoutBlockContentsQ(ctx, b, null, quirky_start);
}

/// Lays out a vertical writing mode root (orthogonal flow): its content is
/// laid out horizontally with the root's height (or the viewport height)
/// as the inline size, then rotated into the content box by the wrapper's
/// transform. The block size becomes the root's width.
pub fn layoutVerticalRoot(ctx: *Ctx, b: *Box, cb_width: LU) Allocator.Error!void {
    const horiz = b.border.horizontal() + b.padding.horizontal();
    const vert = b.border.vertical() + b.padding.vertical();
    const inline_size: LU = specifiedContentHeight(b, ctx.cb_height) orelse @max(0, ctx.viewport_h - vert);
    const w = b.first_child orelse {
        b.width = (specifiedContentWidth(b, cb_width) orelse 0) + horiz;
        b.height = inline_size + vert;
        return;
    };
    resolveBoxModel(w, inline_size);
    w.width = inline_size;
    const saved_cb = ctx.cb_height;
    ctx.cb_height = null;
    _ = try layoutBlockContents(ctx, w, null);
    ctx.cb_height = saved_cb;
    const block_size = w.height;
    if (b.wm_root == .vertical_lr) flipBlockAxis(w, block_size);
    const content_w = specifiedContentWidth(b, cb_width) orelse block_size;
    b.width = content_w + horiz;
    b.height = inline_size + vert;
    const cl = b.border.left + b.padding.left;
    const ct = b.border.top + b.padding.top;
    switch (b.wm_root) {
        // rotate(-90deg) about the top-left corner.
        .sideways_lr => {
            w.x = cl;
            w.y = ct + inline_size;
        },
        // rotate(90deg): the content's top edge ends up on the right.
        .vertical_lr => {
            w.x = cl + block_size;
            w.y = ct;
        },
        .horizontal_tb, .vertical_rl, .sideways_rl => {
            w.x = cl + content_w;
            w.y = ct;
        },
    }
    w.laid_out = true;
    b.laid_out = true;
}

/// Mirrors a laid-out box's content in the block axis (line boxes and
/// block children), for vertical-lr: after the clockwise rotation the
/// lines then stack from left to right.
fn flipBlockAxis(b: *Box, h: LU) void {
    if (b.ifc) |ifc| {
        for (ifc.lines, 0..) |*ln, i| {
            const new_top = h - ln.top - ln.height;
            const delta = new_top - ln.top;
            for (ifc.fragments) |*f| if (f.line == i) {
                f.rect.y += delta;
                f.baseline += delta;
            };
            ln.top = new_top;
            ln.baseline += delta;
        }
    }
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.kind == .text or ch.kind == .inline_box or ch.inline_level) continue;
        ch.y = h - ch.y - ch.height;
        flipBlockAxis(ch, ch.height);
    }
}

/// The alignment of a block-level box in its block container from
/// justify-self (null for normal/stretch/auto).
fn blockJustifySelf(b: *const Box) ?v.AlignKeyword {
    const p = b.parent orelse return null;
    if (p.isFlexOrGridContainer() or b.kind != .block_flow or b.inline_level) return null;
    const kw = b.style.justify_self.kw;
    return switch (kw) {
        .center, .start, .end, .left, .right, .flex_start, .flex_end, .self_start, .self_end => kw,
        .auto, .normal, .stretch, .baseline, .last_baseline, .space_between, .space_around, .space_evenly, .anchor_center, .legacy => null,
    };
}

fn intrinsicSizeLU(sz: v.IntrinsicSize) LU {
    return switch (sz) {
        .length, .auto_length => |l| unit.fromPx(l),
        else => 0,
    };
}

/// Size containment in the block axis: the content height used for an
/// auto height (contain-intrinsic-height), or null.
fn containedContentHeight(b: *const Box) ?LU {
    const s = b.style;
    if (!(s.contain.size or s.content_visibility == .hidden or s.container_type == .size)) return null;
    return intrinsicSizeLU(s.rare.contain_intrinsic_height);
}

/// Size containment in the inline axis: the intrinsic content width.
pub fn containedContentWidth(b: *const Box) ?LU {
    const s = b.style;
    if (!(s.contain.size or s.contain.inline_size or s.content_visibility == .hidden or s.container_type == .size or s.container_type == .inline_size)) return null;
    return intrinsicSizeLU(s.rare.contain_intrinsic_width);
}

fn marginOnly(b: *Box, quirky_start: bool) FlowResult {
    var top: Strut = .{ .quirky_start = quirky_start };
    top.append(b.margin.top, b.style.margin_top_quirk);
    var bottom: Strut = .{};
    bottom.append(b.margin.bottom, b.style.margin_bottom_quirk);
    return .{ .top_strut = top, .bottom_strut = bottom, .collapses_through = false };
}

/// Resolves auto horizontal margins for a block-level box of border-box width `w`.
fn resolveBlockMargins(b: *Box, cb_width: LU, w: LU) void {
    const s = b.style;
    const free = cb_width - w;
    const ml_auto = s.margin_left == .auto;
    const mr_auto = s.margin_right == .auto;
    if (ml_auto and mr_auto) {
        const m: LU = @max(0, @divTrunc(free, 2));
        b.margin.left = m;
        b.margin.right = free - m;
    } else if (ml_auto) {
        b.margin.left = free - b.margin.right;
    } else if (mr_auto) {
        b.margin.right = free - b.margin.left;
    }
    // -webkit-center alignment of the parent centers block children.
    if (b.parent) |p| {
        // Legacy -webkit-center/-webkit-right alignment also positions block children.
        if (!ml_auto and !mr_auto and free > 0 and b.kind != .table_caption) {
            const extra = free - b.margin.left - b.margin.right;
            switch (p.style.text_align) {
                ._webkit_center => b.margin.left += @divTrunc(extra, 2),
                ._webkit_right => b.margin.left += extra,
                .start, .end, .left, .right, .center, .justify, .match_parent, ._webkit_left, ._internal_center => {},
            }
        }
    }
}

/// Lays out the children of a block container whose width is already set.
/// `forced_height`: used by table cells / stretched boxes (content height).
pub fn layoutBlockContents(ctx: *Ctx, b: *Box, forced_content_height: ?LU) Allocator.Error!FlowResult {
    return layoutBlockContentsQ(ctx, b, forced_content_height, false);
}

fn layoutBlockContentsQ(ctx: *Ctx, b: *Box, forced_content_height: ?LU, quirky_start: bool) Allocator.Error!FlowResult {
    // (The containing block's height only matters through the box's own
    // percentage heights: its children get its own definite height.)
    const key: LayKey = .{ .width = b.width, .margin = b.margin, .border = b.border, .padding = b.padding, .forced = forced_content_height, .quirky = quirky_start, .cb_height = if (usesCbHeight(b)) ctx.cb_height else null, .forced_def = ctx.forced_def_height, .intrinsic = ctx.intrinsic_pass, .sizing = ctx.sizing_widths, .multicol = ctx.multicol_inner == b, .vw = ctx.viewport_w, .vh = ctx.viewport_h };
    // An independent box (formatting context root) whose subtree was
    // reused and whose last content layout had the same inputs: the same
    // result (its subtree's geometry is the one that layout left).
    // A formatting context root, or a block with no floats inside or
    // around (its content can't interact with the parent's floats). Not
    // table cells (the table aligns their content afterwards) nor content
    // of a multi-column container (it moves it into columns afterwards).
    // In a formatting context with floats: a block whose layout is the
    // same with the same floats around (relative to it), which it adds
    // again (as Blink's exclusion space in its layout cache).
    const bfc = b.establishesBfc();
    const around: ?FloatsAround = if (bfc) null else if (ctx.space) |sp| floatsAround(ctx, b, sp) else null;
    const floats_ok = if (bfc) true else if (ctx.space != null) around != null else !b.has_floats;
    // (Table cells: the table moves their content afterwards; a kept
    // layout is restored first, see content_shift. Content of a
    // multi-column container: what it splits across columns is marked
    // stale, see layoutMulticol.)
    const independent = !b.has_uncontained and floats_ok;
    // (Any box: one laid out earlier in this layout as well, as for measuring
    // and then final layouts with the same inputs.)
    if (independent and ctx.markers.count() == 0) if (b.lay) |p| {
        const lc: *const LayCache = @ptrCast(@alignCast(p));
        // The current layout (if the subtree still holds it), or for a
        // measuring layout any one with the same inputs.
        const measure = ctx.measuring or ctx.intrinsic_pass;
        // (Content of a multi-column container: only the layout the
        // subtree holds, which the container reads back to split it.)
        const in_multicol = ctx.multicol_inner != null and ctx.multicol_inner != b;
        const found: ?*const PackedRecord = for (0..lc.n) |i| {
            const rec = lc.recs[i];
            const usable = if (i == lc.cur) (measure or !lc.stale) else measure;
            if (usable and (!in_multicol or (i == lc.cur and !lc.stale)) and rec.key.is(&key) and (if (around) |*fa| fa.matches(rec.floats) else true)) break rec;
        } else if (!lc.stale and (around == null or around.?.n == 0) and lc.recs[lc.cur].floats == null and sameLayoutAtWidth(b, lc.recs[lc.cur], key)) blk: {
            // (The record holds for the new width too.)
            if (!measure) lc.recs[lc.cur].key.width = lu32(key.width).?;
            break :blk lc.recs[lc.cur];
        } else null;
        if (found) |rec| {
            // (A cell's content moved back within it: not kept in place.)
            const unshifted = b.content_shift != 0;
            if (unshifted) table_mod.shiftCellContent(b, -b.content_shift);
            // The subtree holds this layout (unless only measured).
            if (!measure and !unshifted) if (ctx.reuse_gen) |g| if (b.gen != g) {
                b.clean_gen = g;
            };
            ctx.forced_def_height = null;
            ctx.next_child = null;
            b.height = rec.height;
            b.intrinsic_content_h = rec.intrinsic_content_h;
            b.first_baseline = optLu(rec.first_baseline);
            b.last_baseline = optLu(rec.last_baseline);
            b.fieldset_border_offset = rec.fieldset_border_offset;
            if (!ctx.intrinsic_pass) for (rec.oof) |e| try ctx.setStaticPosition(e.box, e.pos);
            // The floats it placed.
            if (around) |fa| if (rec.floats) |io| if (io.out.len > 0) {
                const sp = ctx.space.?;
                for (io.out) |e| try sp.push(ctx.arena, .{ .box = e.box, .side = e.side, .left = e.left + fa.ox, .right = e.right + fa.ox, .top = e.top + fa.oy, .bottom = e.bottom + fa.oy });
                sp.last_top = io.out_last_top + fa.oy;
            };
            return rec.result();
        }
    };
    // Only its forced heights changed: the same content, resized.
    if (independent and bfc and ctx.markers.count() == 0) if (b.lay) |p| {
        if (try resizeKept(ctx, b, @ptrCast(@alignCast(p)), key)) |r| return r;
    };
    if (!b.isOutOfFlow()) markStale(b.parent);
    b.clean_gen = 0;
    b.content_shift = 0;
    b.laying = true;
    const log_start = ctx.oof_log.items.len;
    // An ancestor's list marker waiting for a first line: this layout may
    // place it (not recorded, see below).
    const marker_pending = ctx.markers.count() != 0;
    // Measuring applies to this box only.
    const saved_measuring = ctx.measuring;
    ctx.measuring = false;
    defer ctx.measuring = saved_measuring;
    const r = layoutBlockContentsInner(ctx, b, forced_content_height, quirky_start) catch |e| {
        b.laying = false;
        return e;
    };
    b.laying = false;
    if (marker_pending) {
        // The subtree no longer holds the recorded layouts.
        if (b.lay) |p| {
            const lc: *LayCache = @ptrCast(@alignCast(p));
            lc.stale = true;
        }
    } else if (independent) {
        const lc: *LayCache = if (b.lay) |p| @ptrCast(@alignCast(p)) else blk: {
            const nl = try ctx.arena.create(LayCache);
            nl.* = .{};
            break :blk nl;
        };
        var oof: std.ArrayList(OofEntry) = .empty;
        for (ctx.oof_log.items[log_start..]) |ob| try oof.append(ctx.arena, .{ .box = ob, .pos = ctx.staticPosition(ob).? });
        var floats: ?*const FloatIO = null;
        if (around) |*fa| {
            const placed = ctx.space.?.floats.items[fa.start..];
            if (fa.n > 0 or fa.last_top != std.math.minInt(LU) or placed.len > 0) {
                const out = try ctx.arena.alloc(float_mod.Exclusion, placed.len);
                for (placed, out) |e, *o| o.* = .{ .box = e.box, .side = e.side, .left = e.left - fa.ox, .right = e.right - fa.ox, .top = e.top - fa.oy, .bottom = e.bottom - fa.oy };
                const io = try ctx.arena.create(FloatIO);
                const in = try ctx.arena.alloc(float_mod.Exclusion, fa.n);
                for (in, 0..) |*x, k| x.* = fa.rel(k);
                io.* = .{ .in = in, .in_last_top = fa.last_top, .out = out, .out_last_top = if (placed.len > 0) ctx.space.?.last_top - fa.oy else std.math.minInt(LU) };
                floats = io;
            }
        }
        const rec: LayRecord = .{ .key = key, .result = r, .height = b.height, .intrinsic_content_h = b.intrinsic_content_h, .first_baseline = b.first_baseline, .last_baseline = b.last_baseline, .fieldset_border_offset = b.fieldset_border_offset, .oof = oof.items, .floats = floats };
        try lc.store(ctx.arena, rec);
        b.lay = lc;
    } else b.lay = null;
    return r;
}

/// The used content height of a block container (not flex, grid or
/// multi-column) whose content is `content_h` high.
fn usedBlockContentHeight(b: *Box, content_h: LU, cb_h: ?LU, ratio_h: ?LU, forced_content_height: ?LU, forced_def: ?LU) LU {
    const spec = specifiedContentHeight(b, cb_h);
    var h = spec orelse content_h;
    if (spec == null) if (ratio_h) |rh| {
        // min-height: auto keeps the content from overflowing (unless it scrolls).
        const visible = b.style.overflow_x == .visible or b.style.overflow_x == .clip;
        h = if (visible and b.style.min_height == .auto) @max(rh, content_h) else rh;
    };
    if (forced_content_height) |fh| h = @max(h, fh);
    h = minMaxConstrainHeight(b, h, cb_h);
    if (forced_def) |fd| h = fd;
    if (b.hidden_content) h = 0;
    return h;
}

/// The aspect-ratio height of a block container with an auto height.
fn blockRatioHeight(b: *const Box) ?LU {
    const r = styleRatio(b) orelse return null;
    if (b.style.height != .auto or b.kind != .block_flow) return null;
    return ratioContentHeight(b, b.contentWidth(), r);
}

/// Whether nothing in `b`'s content reads `b`'s definite height (its
/// children's percentage heights and offsets, replaced and aspect-ratio
/// children; through inline boxes and anonymous blocks).
fn contentIgnoresOwnHeight(b: *const Box) bool {
    const pc = struct {
        fn f(x: v.ComputedSize) bool {
            return x == .percent or x == .calc;
        }
    }.f;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        // (Out-of-flow boxes are laid out against the final size later.)
        if (ch.isOutOfFlow()) continue;
        switch (ch.kind) {
            .text, .line_break, .word_break => continue,
            .block_flow, .inline_box => {},
            .replaced, .control, .marker, .table, .table_section, .table_row, .table_cell, .table_caption, .table_column_group, .table_column => return false,
        }
        if (usesCbHeight(ch) or styleRatio(ch) != null) return false;
        const s = ch.style;
        if (s.position == .relative and (pc(s.top) or pc(s.bottom))) return false;
        if (ch.kind == .inline_box or ch.anonymous) {
            if (!contentIgnoresOwnHeight(ch)) return false;
        }
    }
    return true;
}

/// The content height of a flex container laid out with the forced
/// heights of `key` (the other inputs those of its layout `rec`), when
/// that layout is the same as `rec`'s: its definite height is the same;
/// or it was indefinite and is now the content height that layout found
/// (a measured item given its own height: lines, flexing, stretch and
/// alignment come out the same); or, in a single-line column whose items
/// don't grow and are packed at the start, it is now taller. And nothing
/// else in it reads the definite height (percentage gaps; in a column,
/// percentage flex bases; what contentIgnoresOwnHeight checks).
fn flexKeptContentHeight(b: *Box, rec: *const LayRecord, key: LayKey, cb_h: ?LU) ?LU {
    if (styleRatio(b) != null or containedContentHeight(b) != null or b.hidden_content) return null;
    const spec: ?LU = if (specifiedContentHeight(b, cb_h)) |sh| minMaxConstrainHeight(b, sh, cb_h) else null;
    const old_def = rec.key.forced_def orelse spec;
    const new_def = key.forced_def orelse spec;
    if (std.meta.eql(old_def, new_def)) return rec.intrinsic_content_h;
    const nd = new_def orelse return null;
    if (old_def != null or nd < rec.intrinsic_content_h) return null;
    const s = b.style;
    if (s.row_gap) |g| if (g != .px) return null;
    const row = s.flex_direction.isRow();
    const taller = nd != rec.intrinsic_content_h;
    if (taller) {
        // (Without max-height the old main size held the items: they
        // didn't shrink, and don't grow now.)
        if (row or s.flex_direction.isReverse() or s.flex_wrap != .nowrap or s.max_height != .none) return null;
        switch (s.justify_content.kw) {
            .normal, .start, .flex_start, .stretch, .left, .right => {},
            .auto, .baseline, .last_baseline, .center, .end, .self_start, .self_end, .flex_end, .space_between, .space_around, .space_evenly, .anchor_center, .legacy => return null,
        }
    }
    if (!row) {
        var c = b.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            // (Static positions are in the content box.)
            if (ch.isOutOfFlow()) {
                if (taller) return null;
                continue;
            }
            const st = ch.style;
            if (st.flex_basis == .percent or st.flex_basis == .calc) return null;
            if (taller and (st.flex_grow != 0 or st.margin_top == .auto or st.margin_bottom == .auto)) return null;
        }
    }
    return nd;
}

/// As flexKeptContentHeight for a grid container: the same definite
/// height, or an indefinite one made definite at the content height when
/// its rows are sized the same (grid.rowsIgnoreDefiniteHeight).
fn gridKeptContentHeight(b: *Box, rec: *const LayRecord, key: LayKey, cb_h: ?LU) ?LU {
    if (styleRatio(b) != null or containedContentHeight(b) != null or b.hidden_content) return null;
    const spec: ?LU = if (specifiedContentHeight(b, cb_h)) |sh| minMaxConstrainHeight(b, sh, cb_h) else null;
    const old_def = rec.key.forced_def orelse spec;
    const new_def = key.forced_def orelse spec;
    if (std.meta.eql(old_def, new_def)) return rec.intrinsic_content_h;
    const nd = new_def orelse return null;
    if (old_def != null or nd != rec.intrinsic_content_h) return null;
    if (!grid_mod.rowsIgnoreDefiniteHeight(b)) return null;
    return nd;
}

/// A block formatting context root laid out before with inputs that
/// differ only in its forced heights, whose content doesn't depend on its
/// height: the same content layout, the box resized (as Blink's layout
/// cache for a block-size-only change). The record must be the one the
/// subtree holds.
fn resizeKept(ctx: *Ctx, b: *Box, lc: *LayCache, key: LayKey) Allocator.Error!?FlowResult {
    if (lc.n == 0 or lc.stale) return null;
    const prec = lc.recs[lc.cur];
    if (prec.floats != null or prec.table != null) return null;
    if (prec.key.is(&key)) return null;
    // (The record's inputs with the key's forced heights are the key's.)
    var k = key;
    k.forced = optLu(prec.key.forced);
    k.forced_def = optLu(prec.key.forced_def);
    if (!prec.key.is(&k)) return null;
    const rec = prec.unpack();
    if (b.kind != .block_flow or b.marker != null or b.content_shift != 0) return null;
    if (ctx.multicol_inner != null or multicol_mod.isMulticol(b)) return null;
    if (b.isTag(.fieldset)) return null;
    const flex = flex_mod.isFlexContainer(b);
    const grid = grid_mod.isGridContainer(b);
    // (align-content moves the content by the free space.)
    if (!flex and !grid) switch (b.style.align_content.kw) {
        .center, .space_around, .space_evenly, .end, .flex_end => return null,
        .auto, .normal, .stretch, .baseline, .last_baseline, .start, .self_start, .self_end, .flex_start, .left, .right, .space_between, .anchor_center, .legacy => {},
    };
    if (!contentIgnoresOwnHeight(b)) return null;
    const cb_h = ctx.cb_height;
    const content_h = if (flex) flexKeptContentHeight(b, &rec, key, cb_h) orelse return null else if (grid) gridKeptContentHeight(b, &rec, key, cb_h) orelse return null else rec.intrinsic_content_h;
    ctx.forced_def_height = null;
    ctx.next_child = null;
    const h = usedBlockContentHeight(b, content_h, cb_h, blockRatioHeight(b), key.forced, key.forced_def);
    if (!b.isOutOfFlow()) markStale(b.parent);
    b.clean_gen = 0;
    b.height = h + b.border.vertical() + b.padding.vertical();
    b.intrinsic_content_h = content_h;
    b.first_baseline = rec.first_baseline;
    b.last_baseline = rec.last_baseline;
    b.fieldset_border_offset = rec.fieldset_border_offset;
    if (!ctx.intrinsic_pass) for (rec.oof) |e| try ctx.setStaticPosition(e.box, e.pos);
    var nr = rec;
    nr.key = key;
    nr.height = b.height;
    nr.intrinsic_content_h = content_h;
    try lc.store(ctx.arena, nr);
    return rec.result;
}

fn layoutBlockContentsInner(ctx: *Ctx, b: *Box, forced_content_height: ?LU, quirky_start: bool) Allocator.Error!FlowResult {
    // Percentage heights: this box's containing block height, and our own
    // definite height for the children.
    const cb_h = ctx.cb_height;
    const forced_def = ctx.forced_def_height;
    ctx.forced_def_height = null;
    const ratio_h: ?LU = if (styleRatio(b)) |r| (if (b.style.height == .auto and b.kind == .block_flow) ratioContentHeight(b, b.contentWidth(), r) else null) else null;
    const own_def_h: ?LU = forced_def orelse if (specifiedContentHeight(b, cb_h)) |sh| minMaxConstrainHeight(b, sh, cb_h) else if (ratio_h) |rh| minMaxConstrainHeight(b, rh, cb_h) else null;
    ctx.cb_height = own_def_h;
    defer ctx.cb_height = cb_h;
    if (multicol_mod.isMulticol(b) and ctx.multicol_inner != b) {
        ctx.next_child = null;
        const content_h = containedContentHeight(b) orelse try multicol_mod.layoutMulticol(ctx, b, own_def_h);
        setOtherHeight(b, content_h, cb_h, forced_content_height, forced_def);
        return marginOnly(b, quirky_start);
    }
    if (flex_mod.isFlexContainer(b) or grid_mod.isGridContainer(b)) {
        const saved_space = ctx.space;
        ctx.space = null;
        defer ctx.space = saved_space;
        ctx.next_child = null;
        var content_h = if (grid_mod.isGridContainer(b)) try grid_mod.layoutGrid(ctx, b, own_def_h, cb_h) else try flex_mod.layoutFlex(ctx, b, own_def_h, cb_h);
        if (containedContentHeight(b)) |ch| content_h = ch;
        setOtherHeight(b, content_h, cb_h, forced_content_height, forced_def);
        return marginOnly(b, quirky_start);
    }
    const content_w = b.contentWidth();
    const content_x = b.border.left + b.padding.left;
    var content_y = b.border.top + b.padding.top;
    const bfc = b.establishesBfc();

    // Floats: a BFC root starts a new exclusion space with its border box as
    // the origin; other blocks find their origin within their BFC.
    const saved_space = ctx.space;
    const saved_ox = ctx.origin_x;
    const saved_oy = ctx.origin_y;
    var own_space: float_mod.Space = .{};
    if (bfc or ctx.space == null) {
        ctx.space = &own_space;
        ctx.origin_x = 0;
        ctx.origin_y = 0;
    } else if (ctx.next_child) |nc| {
        ctx.origin_x = nc.cb_x + b.margin.left;
        ctx.origin_y = nc.y;
    }
    ctx.next_child = null;
    defer {
        ctx.space = saved_space;
        ctx.origin_x = saved_ox;
        ctx.origin_y = saved_oy;
    }
    const my_ox = ctx.origin_x;
    const my_oy = ctx.origin_y;

    const legend = try layoutLegend(ctx, b, content_w, content_x, &content_y);
    const collapse_top = !bfc and b.border.top == 0 and b.padding.top == 0;
    const collapse_bottom = !bfc and b.border.bottom == 0 and b.padding.bottom == 0 and b.style.height == .auto;

    if (b.marker) |m| {
        if (b.style.list_style_position == .outside) {
            try layoutMarker(ctx, m, b);
        }
    }

    var result: FlowResult = .{ .top_strut = .{}, .bottom_strut = .{}, .collapses_through = false };
    var own_top: Strut = .{ .quirky_start = quirky_start };
    own_top.append(b.margin.top, b.style.margin_top_quirk);
    const quirky_container = isQuirkyContainer(ctx, b);

    b.first_baseline = null;
    b.last_baseline = null;

    const flow: BlockFlow = .{ .ctx = ctx, .b = b, .cb_h = cb_h, .forced_content_height = forced_content_height, .ratio_h = ratio_h, .quirky_start = quirky_start, .content_w = content_w, .content_x = content_x, .content_y = content_y, .my_ox = my_ox, .my_oy = my_oy, .collapse_top = collapse_top, .collapse_bottom = collapse_bottom, .quirky_container = quirky_container, .legend = legend, .own_top = own_top };
    var content_h = (if (b.children_inline) try flow.inlineContent(&result) else try flow.blockContent(&result)) orelse return result;

    if (b.children_inline) {
        var bottom: Strut = .{};
        const trailing = b.ifc.?.trailing_margin;
        if (collapse_bottom) {
            bottom.add(trailing);
        } else {
            content_h += trailing;
        }
        bottom.add(b.margin.bottom);
        result.bottom_strut = bottom;
    }
    // A BFC root's auto height includes its floats.
    if (bfc) if (ctx.space.?.maxBottom()) |fb| {
        content_h = @max(content_h, fb - content_y);
    };
    content_h += content_y - (b.border.top + b.padding.top);

    if (containedContentHeight(b)) |ch| content_h = ch;
    b.intrinsic_content_h = content_h;
    const h = usedBlockContentHeight(b, content_h, cb_h, ratio_h, forced_content_height, forced_def);
    b.height = h + b.border.vertical() + b.padding.vertical();
    // align-content on a block container shifts its content in the block axis.
    if (h > content_h and !ctx.intrinsic_pass) {
        const free = h - content_h;
        const off: LU = switch (b.style.align_content.kw) {
            .center, .space_around, .space_evenly => @divTrunc(free, 2),
            .end, .flex_end => free,
            .auto, .normal, .stretch, .baseline, .last_baseline, .start, .self_start, .self_end, .flex_start, .left, .right, .space_between, .anchor_center, .legacy => 0,
        };
        if (off != 0) shiftContent(b, off);
    }
    return result;
}

/// Sets the height of a multi-column, flex or grid container from its
/// content height.
fn setOtherHeight(b: *Box, content_h: LU, cb_h: ?LU, forced_content_height: ?LU, forced_def: ?LU) void {
    b.intrinsic_content_h = content_h;
    var h = specifiedContentHeight(b, cb_h) orelse content_h;
    if (forced_content_height) |fh| h = @max(h, fh);
    h = minMaxConstrainHeight(b, h, cb_h);
    if (forced_def) |fd| h = fd;
    b.height = h + b.border.vertical() + b.padding.vertical();
}

/// A fieldset's rendered legend, laid out in the block-start border
/// (`content_y` moves below it when it is taller than the border).
fn layoutLegend(ctx: *Ctx, b: *Box, content_w: LU, content_x: LU, content_y: *LU) Allocator.Error!?*Box {
    if (!b.isTag(.fieldset)) return null;
    const lg = renderedLegend(b) orelse return null;
    resolveBoxModel(lg, content_w);
    const horiz = lg.border.horizontal() + lg.padding.horizontal();
    const lw: LU = if (specifiedContentWidth(lg, content_w)) |w| w else blk: {
        const intr = try intrinsicWidths(ctx, lg);
        const avail = content_w - lg.margin.left - lg.margin.right - horiz;
        break :blk @min(@max(intr.min, avail), intr.max);
    };
    lg.width = minMaxConstrainWidth(lg, lw, content_w) + horiz;
    _ = try layoutBlockContents(ctx, lg, null);
    const legend_h = lg.margin.top + lg.height + lg.margin.bottom;
    const border_top = b.border.top;
    if (legend_h > border_top) {
        lg.y = lg.margin.top;
        content_y.* = legend_h + b.padding.top;
        b.fieldset_border_offset = @divTrunc(legend_h - border_top, 2);
    } else {
        lg.y = @divTrunc(border_top - legend_h, 2) + lg.margin.top;
    }
    // The legend's own text-align places it (Blink ComputeLegendInlineOffset).
    lg.x = switch (lg.style.text_align) {
        .center, ._webkit_center => content_x + @divTrunc(content_w - lg.width, 2),
        .right, ._webkit_right, .end => content_x + content_w - lg.width - lg.margin.right,
        .start, .left, .justify, .match_parent, ._webkit_left, ._internal_center => content_x + lg.margin.left,
    };
    lg.laid_out = true;
    return lg;
}

pub fn layoutControlPublic(ctx: *Ctx, b: *Box, cb_width: LU) !void {
    try control_mod.layoutControl(ctx, b, cb_width);
}

pub fn layoutTablePublic(ctx: *Ctx, b: *Box, cb_width: LU) !void {
    try layoutTableKept(ctx, b, cb_width);
}

pub fn layoutBlockContentsPublic(ctx: *Ctx, b: *Box) !void {
    _ = try layoutBlockContents(ctx, b, null);
}

/// Lays out a block box inside an inline (block-in-inline).
/// Returns the collapsed top and bottom margins of the block.
pub fn layoutBlockInInline(ctx: *Ctx, b: *Box, cb_width: LU) !struct { top: LU, bottom: LU } {
    const r = try layoutBlockLevelFlow(ctx, b, cb_width, false);
    if (r.collapses_through) return .{ .top = r.top_strut.resolve(), .bottom = 0 };
    return .{ .top = r.top_strut.resolve(), .bottom = r.bottom_strut.resolve() };
}
