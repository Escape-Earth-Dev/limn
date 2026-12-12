//! Atomic inlines, replaced elements and list markers.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const computed = @import("../style/computed.zig");
const ComputedStyle = computed.ComputedStyle;
const text_mod = @import("../text.zig");
const unit = @import("unit.zig");
const LU = unit.LU;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const control_mod = @import("control.zig");

const Ctx = @import("layout.zig").Ctx;
const objectIsImage = @import("box_element.zig").objectIsImage;
const LayoutResult = @import("layout.zig").LayoutResult;
const applyIntrinsicMinMax = @import("sizing.zig").applyIntrinsicMinMax;
const computeRelOffset = @import("sizing.zig").computeRelOffset;
const intrinsicWidths = @import("sizing.zig").intrinsicWidths;
const layoutBlockContents = @import("block.zig").layoutBlockContents;
const layoutTableKept = @import("layout_cache.zig").layoutTableKept;
const layoutVerticalRoot = @import("block.zig").layoutVerticalRoot;
const minMaxConstrainHeight = @import("sizing.zig").minMaxConstrainHeight;
const minMaxConstrainWidth = @import("sizing.zig").minMaxConstrainWidth;
const ratioContentWidth = @import("sizing.zig").ratioContentWidth;
const resolveBoxModel = @import("sizing.zig").resolveBoxModel;
const specifiedContentHeight = @import("sizing.zig").specifiedContentHeight;
const specifiedContentWidth = @import("sizing.zig").specifiedContentWidth;
const styleRatio = @import("sizing.zig").styleRatio;

// ----------------------------------------------------------------------
// List markers

/// Size of an image marker: the image's natural size, or a square of half
/// the ascent for images without one (gradients) — Blink's default.
fn markerImageSize(ctx: *Ctx, m: *Box) Allocator.Error!?[2]LU {
    const img = (m.ext().marker_image orelse return null).resolved();
    const f = try ctx.fontFor(m.style);
    switch (img) {
        .url => |u| {
            const ib = ctx.images orelse return null;
            const sz = ib.naturalSize(ib.ptr, u) orelse return null;
            return .{ unit.fromPx(sz.width), unit.fromPx(sz.height) };
        },
        .gradient => {
            const side = unit.fromInt(@divTrunc(@as(i32, @intFromFloat(unit.toPx(f.ascent))), 2));
            return .{ side, side };
        },
        .none, .image_set => return null,
    }
}

pub fn layoutMarker(ctx: *Ctx, m: *Box, li: *Box) !void {
    const li_style = li.style;
    const f = try ctx.fontFor(m.style);
    if (try markerImageSize(ctx, m)) |sz| {
        m.width = sz[0];
        m.height = sz[1];
        m.margin.left = -sz[0] - unit.fromInt(7);
        m.margin.right = unit.fromInt(7);
        m.first_baseline = sz[1];
        return;
    }
    if (m.extra) |e| e.marker_image = null;
    if (li_style.rare.list_style_type.isSymbol() and m.generated_text == null) {
        const disclosure = li_style.rare.list_style_type.isDisclosure();
        const size: LU = if (disclosure) disclosureSize(m.style) else unit.fromPx((unit.toPx(f.ascent) * 2 / 3 + 1) / 2 + 2);
        m.width = size;
        const offset: LU = if (disclosure) disclosureSize(m.style) else unit.fromPx(unit.toPx(f.ascent) * 2 / 3);
        m.margin.left = -offset - unit.fromInt(7) - unit.fromInt(1);
        m.margin.right = offset + unit.fromInt(8) - size;
    } else {
        const w = try ctx.measureText(m.style, m.generated_text orelse "");
        m.width = unit.fromPxCeil(w);
        m.margin.left = -m.width;
        m.margin.right = 0;
    }
    m.height = f.ascent + f.descent;
    m.first_baseline = f.ascent;
}

pub fn disclosureSize(style: *const ComputedStyle) LU {
    return unit.fromPx(@floatCast(@as(f64, style.font_size) * 0.66));
}

/// Inside markers are laid out as atomic inlines.
fn layoutInsideMarker(ctx: *Ctx, m: *Box) !void {
    const li = m.parent.?;
    const li_style = li.style;
    const f = try ctx.fontFor(m.style);
    if (try markerImageSize(ctx, m)) |sz| {
        m.width = sz[0];
        m.height = sz[1];
        m.margin.left = 0;
        m.margin.right = unit.fromInt(7);
        m.first_baseline = sz[1];
        m.last_baseline = sz[1];
        return;
    }
    if (m.extra) |e| e.marker_image = null;
    if (li_style.rare.list_style_type.isSymbol() and m.generated_text == null) {
        const disclosure = li_style.rare.list_style_type.isDisclosure();
        if (disclosure) {
            m.width = disclosureSize(m.style);
            m.margin.left = 0;
            m.margin.right = unit.fromPx(0.4 * m.style.font_size);
        } else {
            // Blink's integer bullet size: (ascent * 2 / 3 + 1) / 2, plus 2.
            const asc: i32 = @intFromFloat(unit.toPx(f.ascent));
            m.width = unit.fromInt(@divTrunc(@divTrunc(asc * 2, 3) + 1, 2) + 2);
            m.margin.left = unit.fromInt(-1);
            m.margin.right = unit.fromPx(1 * m.style.font_size);
        }
    } else {
        const w = try ctx.measureText(m.style, m.generated_text orelse "");
        m.width = unit.fromPxCeil(w);
    }
    m.height = f.ascent + f.descent;
    m.first_baseline = f.ascent;
    m.last_baseline = f.ascent;
}

// ----------------------------------------------------------------------
// Atomic inlines

pub fn layoutAtomicInline(ctx: *Ctx, b: *Box, cb_width: LU) Allocator.Error!void {
    if (b.kind == .marker) return layoutInsideMarker(ctx, b);
    resolveBoxModel(b, cb_width);
    computeRelOffset(b, cb_width, ctx.cb_height);
    // Auto margins on inline-level boxes are zero.
    if (b.style.margin_left == .auto) b.margin.left = 0;
    if (b.style.margin_right == .auto) b.margin.right = 0;
    if (b.style.margin_top == .auto) b.margin.top = 0;
    if (b.style.margin_bottom == .auto) b.margin.bottom = 0;
    if (b.wm_root != .horizontal_tb and b.kind == .block_flow) {
        try layoutVerticalRoot(ctx, b, cb_width);
        b.first_baseline = null;
        b.last_baseline = null;
        b.laid_out = true;
        return;
    }
    switch (b.kind) {
        .replaced => layoutReplaced(ctx, b, cb_width),
        .control => try control_mod.layoutControl(ctx, b, cb_width),
        .table => try layoutTableKept(ctx, b, cb_width),
        .block_flow, .inline_box, .text, .line_break, .word_break, .marker, .table_section, .table_row, .table_cell, .table_caption, .table_column_group, .table_column => {
            // inline-block: shrink-to-fit width.
            const horiz = b.border.horizontal() + b.padding.horizontal();
            var content_w: LU = 0;
            const avail = cb_width - b.margin.left - b.margin.right - horiz;
            if (specifiedContentWidth(b, cb_width)) |w| {
                content_w = w;
            } else if (styleRatio(b) != null and specifiedContentHeight(b, ctx.cb_height) != null) {
                content_w = ratioContentWidth(b, specifiedContentHeight(b, ctx.cb_height).?, styleRatio(b).?);
            } else {
                const intr = try intrinsicWidths(ctx, b);
                content_w = switch (b.style.width) {
                    .min_content => intr.min,
                    .max_content => intr.max,
                    else => @min(@max(intr.min, avail), intr.max),
                };
            }
            content_w = minMaxConstrainWidth(b, content_w, cb_width);
            content_w = try applyIntrinsicMinMax(ctx, b, content_w, avail);
            b.width = content_w + horiz;
            _ = try layoutBlockContents(ctx, b, null);
        },
    }
}

/// Baseline of an atomic inline, from its border-box top.
pub fn atomicBaseline(b: *const Box) LU {
    switch (b.kind) {
        .replaced => return b.height + b.margin.bottom,
        .control => return control_mod.baseline(b),
        .block_flow => {
            // inline-flex / inline-grid use their first baseline.
            if (b.isFlexOrGridContainer()) return b.first_baseline orelse b.height + b.margin.bottom;
            if (b.style.overflow_x != .visible or b.style.overflow_y != .visible) return b.height + b.margin.bottom;
            if (b.last_baseline) |lb| return lb;
            // A button without lines synthesizes its baseline from its content box.
            if (b.isTag(.button)) return b.height - b.border.bottom - b.padding.bottom;
            return b.height + b.margin.bottom;
        },
        .table => return b.first_baseline orelse b.height,
        .inline_box, .text, .line_break, .word_break, .marker, .table_section, .table_row, .table_cell, .table_caption, .table_column_group, .table_column => return b.height,
    }
}

// ----------------------------------------------------------------------
// Replaced elements

/// The natural size of a replaced box (zoom applied), as layoutReplaced()
/// takes it: an image's from `images` when it has one, the default of what
/// has none.
fn naturalSize(images: ?text_mod.ImageBackend, b: *const Box) [2]?f32 {
    const s = b.style;
    var nat_w: ?f32 = null;
    var nat_h: ?f32 = null;
    if (b.node) |n| {
        const e = &n.data.element;
        // zlinter-disable-next-line require_exhaustive_enum_switch - HTML tag vocabulary: elements not listed take the default
        switch (e.tag) {
            .video => {
                nat_w = 300;
                nat_h = 150;
            },
            .iframe, .embed => {
                nat_w = 300;
                nat_h = 150;
            },
            .audio => {
                nat_w = 300;
                nat_h = 54;
            },
            .object => {
                nat_w = 300;
                nat_h = 150;
                if (objectIsImage(e)) if (images) |ib| if (ib.naturalSize(ib.ptr, e.getAttribute("data").?)) |sz| {
                    nat_w = sz.width;
                    nat_h = sz.height;
                };
            },
            .img, .input => {
                if (e.getAttribute("src")) |src| {
                    if (images) |ib| {
                        if (ib.naturalSize(ib.ptr, src)) |sz| {
                            nat_w = sz.width;
                            nat_h = sz.height;
                        }
                    }
                }
            },
            else => {},
        }
    }
    if (b.ext().image_url) |u| if (images) |ib| if (ib.naturalSize(ib.ptr, u)) |sz| {
        nat_w = sz.width;
        nat_h = sz.height;
    };
    // Natural sizes scale with zoom.
    if (s.effective_zoom != 1) {
        if (nat_w) |*w| w.* *= s.effective_zoom;
        if (nat_h) |*h| h.* *= s.effective_zoom;
    }
    return .{ nat_w, nat_h };
}

/// After images came or changed (their sizes; nothing else about the
/// document): the elements with a box laid out with an image's size that
/// isn't the size the image has now, for a relayout's `touched`. The same
/// layout as a new one's comes of building and laying out those again:
/// nothing else reads an image's size (images that are only painted,
/// backgrounds and the like, decide no layout).
pub fn imageSizesChanged(gpa: Allocator, result: *const LayoutResult, images: ?text_mod.ImageBackend, out: *std.ArrayList(*Node)) !void {
    var it: ?*Box = result.root;
    while (it) |b| {
        var changed = switch (b.kind) {
            .replaced => blk: {
                const nat = naturalSize(images, b);
                break :blk !sameSize(nat[0], b.natural_width) or !sameSize(nat[1], b.natural_height);
            },
            // (A marker's image is looked for as the marker is built and
            // laid out, and forgotten when it isn't there: all of them.)
            .marker => b.style.rare.list_style_image != .none,
            .block_flow, .inline_box, .text, .control, .line_break, .word_break, .table, .table_section, .table_row, .table_cell, .table_caption, .table_column_group, .table_column => false,
        };
        // (A marker outside its list item isn't among the item's children.)
        if (b.marker) |m| if (m.style.rare.list_style_image != .none) {
            changed = true;
        };
        if (changed) {
            var x: ?*Box = b;
            while (x) |bx| : (x = bx.parent) if (bx.node) |n| {
                try out.append(gpa, n);
                break;
            };
        }
        // (The next box of the tree.)
        if (b.first_child) |c| {
            it = c;
            continue;
        }
        var up: ?*Box = b;
        it = null;
        while (up) |u| : (up = u.parent) if (u.next_sibling) |sib| {
            it = sib;
            break;
        };
    }
}

fn sameSize(a: ?f32, b: ?f32) bool {
    if (a == null or b == null) return a == null and b == null;
    return a.? == b.?;
}

pub fn layoutReplaced(ctx: *Ctx, b: *Box, cb_width: LU) void {
    const s = b.style;
    const nat = naturalSize(ctx.images, b);
    var nat_w = nat[0];
    var nat_h = nat[1];
    b.natural_width = nat_w;
    b.natural_height = nat_h;
    var has_ratio = if (b.node) |n| n.isHtml(.img) or n.isHtml(.input) else b.ext().image_url != null;
    if (has_ratio and (nat_w == null or nat_h == null or nat_h.? == 0)) has_ratio = false;
    // aspect-ratio: an explicit ratio wins unless `auto` and a natural ratio exists.
    if (s.aspect_ratio.ratio) |r| if (r[0] > 0 and r[1] > 0 and !(s.aspect_ratio.auto and has_ratio)) {
        if (nat_w == null) nat_w = 300;
        nat_h = nat_w.? * r[1] / r[0];
        has_ratio = true;
    };
    const horiz = b.border.horizontal() + b.padding.horizontal();
    const vert = b.border.vertical() + b.padding.vertical();
    var w = specifiedContentWidth(b, cb_width);
    var h = specifiedContentHeight(b, ctx.cb_height);
    if (w == null and h == null) {
        w = unit.fromPx(nat_w orelse 0);
        h = unit.fromPx(nat_h orelse 0);
    } else if (w == null) {
        // Default object sizes (video/iframe placeholders) have no aspect ratio.
        if (has_ratio and nat_w != null and nat_h != null and nat_h.? > 0) {
            w = unit.fromPx(unit.toPx(h.?) * nat_w.? / nat_h.?);
        } else w = unit.fromPx(nat_w orelse 300);
    } else if (h == null) {
        if (has_ratio and nat_w != null and nat_h != null and nat_w.? > 0) {
            h = unit.fromPx(unit.toPx(w.?) * nat_h.? / nat_w.?);
        } else h = unit.fromPx(nat_h orelse 150);
    }
    const cw = minMaxConstrainWidth(b, w.?, cb_width);
    const ch = minMaxConstrainHeight(b, h.?, ctx.cb_height);
    b.width = cw + horiz;
    b.height = ch + vert;
    b.first_baseline = b.height;
    b.last_baseline = b.height;
}
