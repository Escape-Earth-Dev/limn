//! The painter's spans (subtrees copied from the list built before) and
//! its painting phases (blocks, inline content, outlines).

const std = @import("std");
const Allocator = std.mem.Allocator;
const unit = @import("../layout/unit.zig");
const box_mod = @import("../layout/box.zig");
const Box = box_mod.Box;
const inline_mod = @import("../layout/inline.zig");
const dl = @import("display_list.zig");
const painter = @import("painter.zig");
const Command = dl.Command;
const Painter = painter.Painter;
const RectF = dl.RectF;
const Span = dl.Span;
const SpanPart = dl.SpanPart;
const cbParent = Painter.cbParent;
const clipsContent = Painter.clipsContent;
const isAtomicInline = Painter.isAtomicInline;
const isPositioned = Painter.isPositioned;
const isStackingContext = Painter.isStackingContext;

// ------------------------------------------------------------------
// Spans: what subtrees painted, copied from the list built before
// when they are the same (as Chromium's paint controller copies the
// cached display items of an unchanged subsequence).

/// Where a part began (see SpanPart).
const Mark = struct { cmd: u32, run: u32, unit: u32, seq: u64, depth: u32, taint: u32, floats: u32, entry: []const *Box = &.{}, ok: bool = true };

pub fn mark(p: *const Painter, floats: usize, depth: usize) Mark {
    return .{ .cmd = p.index(), .run = @intCast(p.runs.items.len), .unit = @intCast(p.units.items.len), .seq = p.seq, .depth = @intCast(depth), .taint = p.taint, .floats = @intCast(floats), .ok = depth < 48 };
}

/// Whether what a box's subtree paints is recorded: not leaves (one
/// text or none), nor the root's children (the canvas's background and
/// the viewport's scrolling follow the root's style).
pub fn spanWorthy(b: *const Box) bool {
    const c = b.first_child orelse return false;
    if (c.kind == .text and c.next_sibling == null) return false;
    if (b.kind == .replaced or b.kind == .control) return false;
    const parent = b.parent orelse return false;
    return parent.parent != null;
}

/// The span of `b` in the list copied from.
pub fn oldSpan(p: *const Painter, b: *Box) ?*const Span {
    const old = p.old orelse return null;
    var idx = b.span_idx;
    if (b.span_list == p.list_id) {
        idx = p.spans.items[idx].prev;
    } else if (b.span_list != old.id) return null;
    if (idx >= old.spans.len) return null;
    const s = &old.spans[idx];
    return if (s.box == b) s else null;
}

/// Whether the subtree of `b` is as it was painted in `s`: reused by
/// the layout with its content layout kept (as when it was painted:
/// the list was built from the layout before), as large, painted by a
/// stacking context of the same element (where it stands: see
/// copyPart()).
pub fn sameSubtree(p: *const Painter, b: *Box, s: *const Span) bool {
    if (b.gen == p.gen) return false;
    if (b.width != s.width or b.height != s.height) return false;
    if (s.sc.node != p.sc.node) return false;
    var x: ?*Box = b;
    while (x) |y| : (x = y.parent) {
        if (y.gen == p.gen) return false;
        if (y.clean_gen == p.gen) return true;
    }
    return false;
}

/// The new span of `b` (made when it has none in this list yet).
pub fn spanOf(p: *Painter, b: *Box) !u32 {
    if (b.span_list == p.list_id) return b.span_idx;
    const prev: u32 = if (p.old) |old| (if (b.span_list == old.id) b.span_idx else Span.no_span) else Span.no_span;
    const idx: u32 = @intCast(p.spans.items.len);
    try p.spans.append(p.grow, .{ .box = b, .prev = prev, .abs_x = b.abs_x, .abs_y = b.abs_y, .width = b.width, .height = b.height, .sc = p.sc });
    b.span_list = p.list_id;
    b.span_idx = idx;
    return idx;
}

pub fn dupeBoxes(p: *Painter, items: []const *Box) ![]const *Box {
    if (items.len == 0) return &.{};
    return p.arena.dupe(*Box, items);
}

/// Records what `b`'s subtree painted in `phase` since `m`.
pub fn endPart(p: *Painter, b: *Box, phase: usize, m: Mark, floats: []const *Box) !void {
    var part: SpanPart = .{
        .cmd = .{ m.cmd, p.index() },
        .run = .{ m.run, @intCast(p.runs.items.len) },
        .unit = .{ m.unit, @intCast(p.units.items.len) },
        .seq = .{ m.seq, p.seq },
        .depth = m.depth,
        .entry = m.entry,
        .ok = m.ok and p.taint == m.taint,
    };
    if (phase == 2) {
        // (Outlines are copied only when there are none.)
        if (part.cmd[0] != part.cmd[1]) part.ok = false;
    } else if (p.clips.items.len < m.depth) {
        part.ok = false;
    } else part.exit = try p.dupeBoxes(p.clips.items[m.depth..]);
    const idx = try p.spanOf(b);
    const s = &p.spans.items[idx];
    s.parts[phase] = part;
    if (phase == 0) s.floats = try p.dupeBoxes(floats[m.floats..]);
}

/// `x` moved by `d` (a whole number of layout units) gives what
/// painting it at its new place would: both in one binade of at most
/// 2^17 px (where `d` is a multiple of two units in the last place, so
/// that rounding a sum to it and moving by `d` commute).
fn moveExact(x: *f32, d: f32) bool {
    if (d == 0) return true;
    const y = x.* + d;
    const ex: u32 = @as(u32, @bitCast(x.*)) >> 23;
    const ey: u32 = @as(u32, @bitCast(y)) >> 23;
    // (Sign and exponent alike; below 2^17.)
    if (ex != ey or (ex & 0xff) > 127 + 16) return false;
    x.* = y;
    return true;
}

fn moveClipAxis(x: *f32, w: f32, d: f32) bool {
    if (x.* == -1e6 and w == 2e6) return true;
    return moveExact(x, d);
}

fn moveRect(r: *RectF, dx: f32, dy: f32) bool {
    return moveExact(&r.x, dx) and moveExact(&r.y, dy);
}

/// Moves a copied command by (dx, dy); false when it can't be (exactly
/// as painting it there would).
fn moveCommand(c: *Command, dx: f32, dy: f32, whole: bool) bool {
    switch (c.*) {
        .rect => |*r| return moveRect(&r.rect, dx, dy),
        .border => |*r| return moveRect(&r.rect, dx, dy),
        .shadow => |*r| return moveRect(&r.shape.rect, dx, dy),
        .text => |*t| return moveExact(&t.x, dx) and moveExact(&t.baseline, dy),
        .line => |*l| return moveExact(&l.x0, dx) and moveExact(&l.x1, dx) and moveExact(&l.y, dy),
        .image => |*r| {
            if (!moveRect(&r.rect, dx, dy)) return false;
            if (r.tiling) |*t| return whole and moveRect(&t.area, dx, dy) and moveRect(&t.tile, dx, dy);
            return true;
        },
        .border_image => |*r| return whole and moveRect(&r.area, dx, dy),
        .gradient => |*g| return whole and moveRect(&g.tiling.area, dx, dy) and moveRect(&g.tiling.tile, dx, dy),
        .video => |*r| return moveRect(&r.rect, dx, dy),
        .marker => |*r| return moveRect(&r.rect, dx, dy),
        .control => |*r| return moveRect(&r.rect, dx, dy),
        .push_clip => |*s| switch (s.*) {
            // (Overflow clips: pixel-snapped; open sides span 2e6 px
            // from -1e6.)
            .rrect => |*r| return whole and moveClipAxis(&r.rect.x, r.rect.w, dx) and moveClipAxis(&r.rect.y, r.rect.h, dy),
            .rrect_outside => |*r| return whole and moveRect(&r.rect, dx, dy),
            .ellipse => |*e| return moveExact(&e.cx, dx) and moveExact(&e.cy, dy),
            .polygon => return false,
        },
        .push_layer => |*l| {
            if (l.masks.len > 0 or l.text_mask.len > 0) return false;
            if (l.backdrop_shape) |*b| return moveRect(&b.rect, dx, dy);
            return true;
        },
        // (Scrolling: no position. Others depend on where the box is.)
        .push_transform => |t| return t.scroller != null and !t.fixed and t.sticky == null,
        .pop_clip, .pop_layer, .pop_transform => return true,
    }
}

/// A copied run's clips: `prefix` in place of the first `depth`.
pub fn remapClips(p: *Painter, clips: []const *Box, depth: u32, prefix: []const *Box) ![]const *Box {
    if (clips.ptr == p.remap_from.ptr and clips.len == p.remap_from.len) return p.remap_to;
    if (depth == prefix.len and std.mem.eql(*Box, clips[0..depth], prefix)) return clips;
    const out = try p.arena.alloc(*Box, prefix.len + clips.len - depth);
    @memcpy(out[0..prefix.len], prefix);
    @memcpy(out[prefix.len..], clips[depth..]);
    p.remap_from = clips;
    p.remap_to = out;
    return out;
}

/// Copies what `b`'s subtree painted in `phase` (`s`, of the list
/// copied from): its commands, its runs (given back to their boxes,
/// the clips `prefix` in place of the ones it began with) and units;
/// the sequence moves on past them. False (nothing done) when its
/// units aren't that list's.
pub fn copyPart(p: *Painter, b: *Box, s: *const Span, phase: usize, prefix: []const *Box) !bool {
    const old = p.old.?;
    const part = s.parts[phase];
    const units = old.units[part.unit[0]..part.unit[1]];
    for (units) |u| if (u.paint_list != old.id) return false;
    // (The part's own runs began with the clips it began with, the
    // first `depth` of them replaced by `prefix`; in the outline phase
    // they are just those. Anything else isn't the part recorded.)
    for (old.runs.items[part.run[0]..part.run[1]]) |r| if (r.sc == s.sc) {
        if (r.clips.len < part.depth or (phase == 2 and r.clips.len != part.depth)) return false;
    };
    const start = p.index();
    const off: i64 = @as(i64, start) - @as(i64, part.cmd[0]);
    const len0 = p.cmds.items.len;
    try p.cmds.appendSlice(p.grow, old.commands[part.cmd[0]..part.cmd[1]]);
    // Moved (as a whole: its content layout was kept): the commands
    // too, when that comes out exactly as painting them there would.
    if (b.abs_x != s.abs_x or b.abs_y != s.abs_y) {
        if (!dl.reuse_moved) {
            p.cmds.shrinkRetainingCapacity(len0);
            return false;
        }
        const dx = unit.toPx(b.abs_x - s.abs_x);
        const dy = unit.toPx(b.abs_y - s.abs_y);
        // (Pixel-snapped rectangles move with whole pixels only.)
        const whole = dx == @round(dx) and dy == @round(dy);
        for (p.cmds.items[len0..]) |*c| if (!moveCommand(c, dx, dy, whole)) {
            p.cmds.shrinkRetainingCapacity(len0);
            dl.reuse_stats.not_moved += 1;
            return false;
        };
        dl.reuse_stats.moved += 1;
    }
    const seq0 = p.seq;
    const run0: u32 = @intCast(p.runs.items.len);
    const unit0: u32 = @intCast(p.units.items.len);
    p.remap_from = &.{};
    const runs = old.runs.items[part.run[0]..part.run[1]];
    try p.runs.ensureUnusedCapacity(p.grow, runs.len);
    for (runs) |r0| {
        var r = r0;
        r.start = @intCast(@as(i64, r.start) + off);
        r.end = @intCast(@as(i64, r.end) + off);
        r.seq = .{ seq0 + (r.seq[0] - part.seq[0]), seq0 + (r.seq[1] - part.seq[0]) };
        if (r.sc == s.sc) {
            r.sc = p.sc;
            r.clips = try p.remapClips(r.clips, part.depth, prefix);
        }
        r.next = if (r.box.run_list == p.list_id) r.box.run_head else 0;
        p.runs.appendAssumeCapacity(r);
        r.box.run_list = p.list_id;
        r.box.run_head = @intCast(p.runs.items.len);
    }
    // Fieldsets' decorations (their indices in order).
    if (phase == 0) for (old.fieldset_runs.items) |ri| {
        if (ri >= part.run[0] and ri < part.run[1]) try p.fieldset_runs.append(p.grow, run0 + (ri - part.run[0]));
    };
    for (units) |u| {
        try p.units.append(p.grow, u);
        u.paint_list = p.list_id;
        u.paint_start = @intCast(@as(i64, u.paint_start) + off);
        u.paint_end = @intCast(@as(i64, u.paint_end) + off);
        u.paint_seq = .{ seq0 + (u.paint_seq[0] - part.seq[0]), seq0 + (u.paint_seq[1] - part.seq[0]) };
    }
    p.seq = seq0 + (part.seq[1] - part.seq[0]);
    if (phase != 2) {
        p.clips.shrinkRetainingCapacity(part.depth);
        try p.clips.appendSlice(p.grow, part.exit);
    }
    const idx = try p.spanOf(b);
    const ns = &p.spans.items[idx];
    ns.parts[phase] = .{
        .cmd = .{ start, p.index() },
        .run = .{ run0, @intCast(p.runs.items.len) },
        .unit = .{ unit0, @intCast(p.units.items.len) },
        .seq = .{ seq0, p.seq },
        // (The clips it began with now: the outline phase's are all
        // those pushed, as many as there are now.)
        .depth = @intCast(prefix.len),
        .entry = part.entry,
        .exit = part.exit,
        .ok = true,
    };
    if (phase == 0) ns.floats = s.floats;
    dl.reuse_stats.copied_cmds += part.cmd[1] - part.cmd[0];
    dl.reuse_stats.spans += 1;
    return true;
}

// ------------------------------------------------------------------
// Phases

/// Phase 3: backgrounds and borders of in-flow block-level descendants,
/// collecting floats for phase 4.
/// content-visibility: hidden: the contents are laid out (for geometry
/// queries) but not painted.
pub fn skipsContents(b: *const Box) bool {
    return b.style.content_visibility == .hidden and b.kind != .text and b.kind != .inline_box;
}

pub fn paintBlocks(p: *Painter, b: *Box, floats: *std.ArrayList(*Box)) Allocator.Error!void {
    if (skipsContents(b)) return;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.hidden_content) continue;
        if (ch.kind == .text or ch.kind == .line_break or ch.kind == .word_break or ch.kind == .marker) continue;
        if (isStackingContext(ch) or isPositioned(ch)) continue;
        if (ch.isFloat()) {
            if (ch.laid_out) try floats.append(p.arena, ch);
            continue;
        }
        if (ch.kind == .inline_box) {
            // Floats and block-in-inline inside inline boxes.
            try p.paintBlocks(ch, floats);
            continue;
        }
        if (isAtomicInline(ch)) continue; // painted with the inline content
        if (!ch.laid_out) continue;
        try p.applyClipChain(cbParent(ch));
        if (p.record and spanWorthy(ch)) {
            if (p.oldSpan(ch)) |s| if (s.parts[0].ok and s.parts[0].depth == p.clips.items.len and p.sameSubtree(ch, s)) {
                if (try p.copyPart(ch, s, 0, p.clips.items)) {
                    try floats.appendSlice(p.arena, s.floats);
                    continue;
                }
            };
            const m = p.mark(floats.items.len, p.clips.items.len);
            try p.paintDecorations(ch);
            try p.paintBlocks(ch, floats);
            try p.endPart(ch, 0, m, floats.items);
            continue;
        }
        try p.paintDecorations(ch);
        if (ch.kind == .replaced) {
            try p.applyClipChain(ch);
            try p.paintReplaced(ch);
            continue;
        }
        if (ch.kind == .control) continue;
        try p.paintBlocks(ch, floats);
    }
}

/// Phase 5: inline content of the block containers in the subtree.
pub fn paintInline(p: *Painter, b: *Box) Allocator.Error!void {
    if (b.kind == .control or b.kind == .replaced) return;
    if (skipsContents(b)) return;
    if (b.ifc) |ifc| {
        try p.paintIfc(b, ifc, b);
        return;
    }
    if (b.marker) |m| if (m.laid_out) {
        try p.applyClipChain(b);
        try p.paintMarker(m, b);
    };
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.hidden_content) continue;
        if (ch.kind == .text or ch.kind == .marker) continue;
        if (isStackingContext(ch) or isPositioned(ch) or ch.isFloat()) continue;
        if (isAtomicInline(ch)) continue;
        if (!p.record) {
            try p.paintInline(ch);
            continue;
        }
        try p.paintInlineChild(ch);
    }
}

/// paintInline() of a child of the box whose containing block chain
/// is `ichain` (copied, or recorded, when it can be).
pub fn paintInlineChild(p: *Painter, ch: *Box) Allocator.Error!void {
    const chain_ok = p.ichain_ok;
    const m: ?Mark = if (spanWorthy(ch)) blk: {
        const chain = p.ichain.items[p.ichain_base..];
        const e = p.clips.items;
        // (The clips pushed begin with the chain: what the part pushes
        // and pops is its own.)
        const starts = chain_ok and e.len >= chain.len and std.mem.eql(*Box, e[0..chain.len], chain);
        if (starts) if (p.oldSpan(ch)) |s| {
            const part = s.parts[1];
            if (part.ok and part.depth == chain.len and std.mem.eql(*Box, e[chain.len..], part.entry) and p.sameSubtree(ch, s)) {
                if (try p.copyPart(ch, s, 1, chain)) return;
            }
        };
        var mk = p.mark(0, chain.len);
        if (!starts) mk.ok = false else mk.entry = try p.dupeBoxes(e[chain.len..]);
        break :blk mk;
    } else null;
    // The chain of its children.
    const pushes = chain_ok and clipsContent(ch);
    if (pushes) {
        if (p.ichain.items.len - p.ichain_base >= 60) p.ichain_ok = false else try p.ichain.append(p.grow, ch);
    }
    try p.paintInline(ch);
    if (pushes) {
        if (p.ichain_ok) p.ichain.items.len -= 1;
        p.ichain_ok = chain_ok;
    }
    if (m) |mk| try p.endPart(ch, 1, mk, &.{});
}

/// Paints the fragments of `container`'s inline formatting context that
/// belong to `root` (the container itself, or a positioned inline box).
pub fn paintIfcRaw(p: *Painter, container: *Box, ifc: *inline_mod.InlineLayout, root: *Box) Allocator.Error!void {
    const ox = container.abs_x;
    const oy = container.abs_y;
    // Inline box backgrounds and borders.
    for (ifc.fragments) |f| {
        if (f.kind != .inline_box or f.culled) continue;
        if (!owned(f.box, root)) continue;
        try p.applyClipChain(container);
        try p.paintInlineDecorations(f, ox, oy);
    }
    for (ifc.fragments) |f| {
        switch (f.kind) {
            .text => {
                if (!owned(f.box, root)) continue;
                try p.applyClipChain(container);
                try p.paintText(container, f);
            },
            .marker => {
                if (root != container) continue;
                try p.applyClipChain(container);
                try p.paintMarker(f.box, f.box.parent.?);
            },
            .atomic => {
                const ab = f.box;
                if (isStackingContext(ab) or isPositioned(ab) or ab.isFloat()) continue;
                if (!owned(ab, root)) continue;
                if (isAtomicInline(ab)) {
                    try p.paintAtomic(ab);
                } else {
                    // Block-in-inline: its own inline content (its
                    // chain isn't followed).
                    const saved_ok = p.ichain_ok;
                    p.ichain_ok = false;
                    defer p.ichain_ok = saved_ok;
                    try p.paintInline(ab);
                }
            },
            .inline_box, .line_break => {},
        }
    }
}

/// Whether `b` is painted as part of `root` (not inside a nested
/// positioned or stacking-context inline box).
fn owned(b: *Box, root: *Box) bool {
    var x: ?*Box = b;
    while (x) |a| : (x = a.parent) {
        if (a == root) return true;
        if (a.kind == .inline_box and (isStackingContext(a) or isPositioned(a))) return false;
    }
    return false;
}

pub fn paintOutlines(p: *Painter, b: *Box) Allocator.Error!void {
    if (b.laid_out or b.kind == .inline_box) try p.paintOutline(b);
    try p.paintChildOutlines(b);
}

pub fn paintChildOutlines(p: *Painter, b: *Box) Allocator.Error!void {
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.hidden_content) continue;
        if (ch.kind == .text or ch.kind == .marker or ch.kind == .line_break or ch.kind == .word_break) continue;
        if (isStackingContext(ch) or isPositioned(ch) or ch.isFloat() or isAtomicInline(ch)) continue;
        if (p.record and spanWorthy(ch)) {
            // (Copied when it painted no outline: its runs, with the
            // clips pushed now.)
            if (p.oldSpan(ch)) |s| {
                const part = s.parts[2];
                if (part.ok and part.cmd[0] == part.cmd[1] and p.sameSubtree(ch, s)) {
                    if (try p.copyPart(ch, s, 2, p.clips.items)) continue;
                }
            }
            const m = p.mark(0, p.clips.items.len);
            if (ch.laid_out or ch.kind == .inline_box) try p.paintOutline(ch);
            try p.paintChildOutlines(ch);
            try p.endPart(ch, 2, m, &.{});
            continue;
        }
        if (ch.laid_out or ch.kind == .inline_box) try p.paintOutline(ch);
        if (ch.kind == .control or ch.kind == .replaced) continue;
        try p.paintChildOutlines(ch);
    }
}
