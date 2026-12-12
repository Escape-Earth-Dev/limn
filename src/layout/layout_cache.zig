//! Kept content layouts: a box's layout answered again from an earlier
//! one with the same inputs (relayouts, measuring passes).

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("../css/values.zig");
const unit = @import("unit.zig");
const LU = unit.LU;
const Edges = unit.Edges;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const float_mod = @import("float.zig");
const table_mod = @import("table.zig");

const Ctx = @import("layout.zig").Ctx;
const FlowResult = @import("block.zig").FlowResult;
const IntrinsicMemo = @import("sizing.zig").IntrinsicMemo;
const StaticPosition = box_mod.StaticPosition;
const Strut = @import("block.zig").Strut;

/// The inputs of a box's content layout besides its subtree.
pub const LayKey = struct {
    width: LU,
    margin: Edges,
    border: Edges,
    padding: Edges,
    forced: ?LU,
    quirky: bool,
    cb_height: ?LU,
    forced_def: ?LU,
    intrinsic: bool,
    sizing: bool,
    multicol: bool,
    vw: LU,
    vh: LU,
};

/// A box's last content layout: its inputs and what the caller reads.
pub const LayRecord = struct {
    key: LayKey,
    result: FlowResult,
    height: LU,
    intrinsic_content_h: LU,
    first_baseline: ?LU,
    last_baseline: ?LU,
    fieldset_border_offset: LU,
    /// The static positions of out-of-flow descendants it recorded.
    oof: []const OofEntry = &.{},
    /// Tables (layoutTableKept): the table box's own geometry.
    table: ?*const TableGeom = null,
    /// Blocks in a formatting context with floats: the floats around it
    /// and those it placed.
    floats: ?*const FloatIO = null,
};

/// Floats reaching a block's content (their bottom below its tentative
/// top) and the floats its layout placed, relative to its origin in the
/// formatting context (Ctx.origin_x/y): a layout with the same ones around
/// places the same ones.
pub const FloatIO = struct {
    in: []const float_mod.Exclusion,
    in_last_top: LU,
    out: []const float_mod.Exclusion,
    out_last_top: LU,
};

/// The floats around a block's content layout (see FloatIO).
pub const FloatsAround = struct {
    /// The block's origin in the formatting context.
    ox: LU = 0,
    oy: LU = 0,
    /// The space and the floats in it reaching the block's content.
    space: *const float_mod.Space,
    // zlinter-disable-next-line no_undefined - the first `n` are in use (set as they are added)
    idx: [max_floats_in]u16 = undefined,
    n: usize = 0,
    last_top: LU = std.math.minInt(LU),
    /// Floats already in the space (those placed after it are its own).
    start: usize = 0,

    const max_floats_in = 16;

    /// Float `i` relative to the block.
    pub fn rel(fa: *const FloatsAround, i: usize) float_mod.Exclusion {
        const e = fa.space.floats.items[fa.idx[i]];
        return .{ .box = e.box, .side = e.side, .left = e.left - fa.ox, .right = e.right - fa.ox, .top = e.top - fa.oy, .bottom = e.bottom - fa.oy };
    }

    /// Whether a record was made with these floats around.
    pub fn matches(fa: *const FloatsAround, io: ?*const FloatIO) bool {
        const f = io orelse return fa.n == 0 and fa.last_top == std.math.minInt(LU);
        if (f.in.len != fa.n or f.in_last_top != fa.last_top) return false;
        for (f.in, 0..) |x, i| if (!std.meta.eql(x, fa.rel(i))) return false;
        return true;
    }
};

/// The floats around `b`'s content in a formatting context with floats
/// (relative to its origin), or null when they can't be told apart (no
/// tentative position, negative margins pulling content above it, many
/// floats).
pub fn floatsAround(ctx: *const Ctx, b: *const Box, sp: *const float_mod.Space) ?FloatsAround {
    if (b.has_neg_margin) return null;
    const nc = ctx.next_child orelse return null;
    var fa: FloatsAround = .{ .space = sp, .ox = nc.cb_x + b.margin.left, .oy = nc.y, .start = sp.floats.items.len };
    // (A float ending above the tentative top reaches none of the content.)
    if (sp.floats.items.len > 0 and sp.max_bottom > fa.oy) for (sp.floats.items, 0..) |e, i| {
        if (e.bottom <= fa.oy) continue;
        if (fa.n == FloatsAround.max_floats_in or i > std.math.maxInt(u16)) return null;
        fa.idx[fa.n] = @intCast(i);
        fa.n += 1;
    };
    // (Floats inside are placed at or below the top anyway.)
    if (b.has_floats and sp.last_top > fa.oy) fa.last_top = sp.last_top - fa.oy;
    return fa;
}

pub const OofEntry = struct { box: *Box, pos: StaticPosition };

const TableGeom = struct { width: LU, margin: Edges, border: Edges, padding: Edges };

/// A box's last content layouts (Box.lay; a box laid out with a few
/// inputs in turn, as for measuring and then final layouts, keeps them
/// all): `recs[cur]` is the one its subtree's geometry comes from, unless
/// `stale` (the subtree changed since); the others can still answer
/// measuring layouts.
pub const LayCache = struct {
    /// The records, each made when its slot is first used (up to
    /// lay_slots; an array grown in the arena would leave its smaller
    /// copies behind); the first `n` are in use.
    // zlinter-disable-next-line no_undefined - the first `n` are in use (set as they are added)
    recs: [lay_slots]*PackedRecord = undefined,
    /// When each record was stored (the oldest is replaced).
    stamps: [lay_slots]u32 = @splat(0),
    n: u8 = 0,
    cur: u8 = 0,
    clock: u32 = 0,
    stale: bool = false,

    /// Stores `rec` as the current record: in place of one with the same
    /// inputs, else of the oldest one when full. (One whose values don't
    /// fit a PackedRecord is not kept: the subtree no longer holds the
    /// current one.)
    pub fn store(lc: *LayCache, a: Allocator, rec: LayRecord) !void {
        const p = PackedRecord.pack(rec) orelse {
            lc.stale = true;
            return;
        };
        const slot: u8 = for (0..lc.n) |i| {
            if (std.meta.eql(lc.recs[i].key, p.key)) break @intCast(i);
        } else if (lc.n < lay_slots) lc.n else blk: {
            var oldest: u8 = 0;
            for (1..lay_slots) |i| if (lc.stamps[i] < lc.stamps[oldest]) {
                oldest = @intCast(i);
            };
            break :blk oldest;
        };
        if (slot >= lc.n) lc.recs[slot] = try a.create(PackedRecord);
        lc.recs[slot].* = p;
        lc.clock += 1;
        lc.stamps[slot] = lc.clock;
        if (slot >= lc.n) lc.n = slot + 1;
        lc.cur = slot;
        lc.stale = false;
    }
};

/// A length (LU) in 32 bits, as Blink's LayoutUnit holds it (null: out of
/// that range).
pub fn lu32(x: LU) ?i32 {
    return std.math.cast(i32, x);
}

/// (Null: out of range; a null inside: none.)
pub fn optLu32(x: ?LU) ??i32 {
    const y = x orelse return @as(?i32, null);
    const z = lu32(y) orelse return null;
    return z;
}

pub fn optLu(x: ?i32) ?LU {
    const y = x orelse return null;
    return y;
}

fn edges32(e: Edges) ?[4]i32 {
    return .{ lu32(e.top) orelse return null, lu32(e.right) orelse return null, lu32(e.bottom) orelse return null, lu32(e.left) orelse return null };
}

/// Whether a packed length is `b` (compared without packing it).
pub fn optIs(a: ?i32, b: ?LU) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return x == y;
}

fn edgesIs(a: [4]i32, b: Edges) bool {
    return a[0] == b.top and a[1] == b.right and a[2] == b.bottom and a[3] == b.left;
}

fn edgesOf(e: [4]i32) Edges {
    return .{ .top = e[0], .right = e[1], .bottom = e[2], .left = e[3] };
}

/// A LayKey in 32-bit units (see PackedRecord).
const PackedKey = struct {
    width: i32,
    margin: [4]i32,
    border: [4]i32,
    padding: [4]i32,
    forced: ?i32,
    cb_height: ?i32,
    forced_def: ?i32,
    vw: i32,
    vh: i32,
    quirky: bool,
    intrinsic: bool,
    sizing: bool,
    multicol: bool,

    /// Whether it is `k` (as std.meta.eql of the LayKeys, compared
    /// without packing `k`: lookups are many, and most fail at the width).
    pub fn is(p: *const PackedKey, k: *const LayKey) bool {
        return p.width == k.width and optIs(p.forced, k.forced) and optIs(p.forced_def, k.forced_def) and optIs(p.cb_height, k.cb_height) and
            p.quirky == k.quirky and p.intrinsic == k.intrinsic and p.sizing == k.sizing and p.multicol == k.multicol and
            edgesIs(p.margin, k.margin) and edgesIs(p.border, k.border) and edgesIs(p.padding, k.padding) and p.vw == k.vw and p.vh == k.vh;
    }

    /// Null when a value doesn't fit (no record has such a key).
    fn pack(k: LayKey) ?PackedKey {
        return .{
            .width = lu32(k.width) orelse return null,
            .margin = edges32(k.margin) orelse return null,
            .border = edges32(k.border) orelse return null,
            .padding = edges32(k.padding) orelse return null,
            .forced = optLu32(k.forced) orelse return null,
            .cb_height = optLu32(k.cb_height) orelse return null,
            .forced_def = optLu32(k.forced_def) orelse return null,
            .vw = lu32(k.vw) orelse return null,
            .vh = lu32(k.vh) orelse return null,
            .quirky = k.quirky,
            .intrinsic = k.intrinsic,
            .sizing = k.sizing,
            .multicol = k.multicol,
        };
    }

    fn unpack(p: PackedKey) LayKey {
        return .{ .width = p.width, .margin = edgesOf(p.margin), .border = edgesOf(p.border), .padding = edgesOf(p.padding), .forced = optLu(p.forced), .quirky = p.quirky, .cb_height = optLu(p.cb_height), .forced_def = optLu(p.forced_def), .intrinsic = p.intrinsic, .sizing = p.sizing, .multicol = p.multicol, .vw = p.vw, .vh = p.vh };
    }
};

/// A Strut in 32-bit units.
const PackedStrut = struct {
    pos: i32,
    neg: i32,
    quirky_pos: i32,
    quirky_start: bool,

    fn pack(s: Strut) ?PackedStrut {
        return .{ .pos = lu32(s.pos) orelse return null, .neg = lu32(s.neg) orelse return null, .quirky_pos = lu32(s.quirky_pos) orelse return null, .quirky_start = s.quirky_start };
    }

    fn unpack(p: PackedStrut) Strut {
        return .{ .pos = p.pos, .neg = p.neg, .quirky_pos = p.quirky_pos, .quirky_start = p.quirky_start };
    }
};

/// A LayRecord as LayCache keeps it: its lengths in 32 bits, the range of
/// Blink's LayoutUnit (half the size; a page has a record for about every
/// other box). Records with lengths beyond it are not kept.
pub const PackedRecord = struct {
    key: PackedKey,
    top_strut: PackedStrut,
    bottom_strut: PackedStrut,
    collapses_through: bool,
    height: i32,
    intrinsic_content_h: i32,
    fieldset_border_offset: i32,
    first_baseline: ?i32,
    last_baseline: ?i32,
    oof: []const OofEntry,
    table: ?*const TableGeom,
    floats: ?*const FloatIO,

    fn pack(r: LayRecord) ?PackedRecord {
        return .{
            .key = PackedKey.pack(r.key) orelse return null,
            .top_strut = PackedStrut.pack(r.result.top_strut) orelse return null,
            .bottom_strut = PackedStrut.pack(r.result.bottom_strut) orelse return null,
            .collapses_through = r.result.collapses_through,
            .height = lu32(r.height) orelse return null,
            .intrinsic_content_h = lu32(r.intrinsic_content_h) orelse return null,
            .fieldset_border_offset = lu32(r.fieldset_border_offset) orelse return null,
            .first_baseline = optLu32(r.first_baseline) orelse return null,
            .last_baseline = optLu32(r.last_baseline) orelse return null,
            .oof = r.oof,
            .table = r.table,
            .floats = r.floats,
        };
    }

    pub fn result(p: *const PackedRecord) FlowResult {
        return .{ .top_strut = p.top_strut.unpack(), .bottom_strut = p.bottom_strut.unpack(), .collapses_through = p.collapses_through };
    }

    pub fn unpack(p: *const PackedRecord) LayRecord {
        return .{
            .key = p.key.unpack(),
            .result = p.result(),
            .height = p.height,
            .intrinsic_content_h = p.intrinsic_content_h,
            .first_baseline = optLu(p.first_baseline),
            .last_baseline = optLu(p.last_baseline),
            .fieldset_border_offset = p.fieldset_border_offset,
            .oof = p.oof,
            .table = p.table,
            .floats = p.floats,
        };
    }
};

const lay_slots = 4;

/// table_mod.layoutTable() with the box's layouts kept as for block
/// contents (LayCache: a table laid out again with the same inputs, its
/// subtree unchanged, keeps its layout).
pub fn layoutTableKept(ctx: *Ctx, b: *Box, cb_width: LU) Allocator.Error!void {
    const key: LayKey = .{ .width = cb_width, .margin = .{}, .border = .{}, .padding = .{}, .forced = null, .quirky = false, .cb_height = if (usesCbHeight(b)) ctx.cb_height else null, .forced_def = ctx.forced_def_height, .intrinsic = ctx.intrinsic_pass, .sizing = ctx.sizing_widths, .multicol = false, .vw = ctx.viewport_w, .vh = ctx.viewport_h };
    const in_multicol = ctx.multicol_inner != null and ctx.multicol_inner != b;
    const independent = !b.has_uncontained and !in_multicol;
    if (independent and ctx.markers.count() == 0) if (b.lay) |p| {
        const lc: *const LayCache = @ptrCast(@alignCast(p));
        const measure = ctx.measuring or ctx.intrinsic_pass;
        const found: ?LayRecord = for (0..lc.n) |i| {
            const rec = lc.recs[i];
            const usable = if (i == lc.cur) (measure or !lc.stale) else measure;
            if (usable and rec.key.is(&key)) break rec.unpack();
        } else null;
        if (found) |rec| if (rec.table) |tg| {
            if (!measure) if (ctx.reuse_gen) |g| if (b.gen != g) {
                b.clean_gen = g;
            };
            ctx.forced_def_height = null;
            b.width = tg.width;
            b.margin = tg.margin;
            b.border = tg.border;
            b.padding = tg.padding;
            b.height = rec.height;
            b.first_baseline = rec.first_baseline;
            b.last_baseline = rec.last_baseline;
            if (!ctx.intrinsic_pass) for (rec.oof) |e| try ctx.setStaticPosition(e.box, e.pos);
            return;
        };
    };
    if (!b.isOutOfFlow()) markStale(b.parent);
    b.clean_gen = 0;
    b.laying = true;
    const log_start = ctx.oof_log.items.len;
    // (As in layoutBlockContentsQ: a pending list marker may land inside.)
    const marker_pending = ctx.markers.count() != 0;
    const saved_measuring = ctx.measuring;
    ctx.measuring = false;
    defer ctx.measuring = saved_measuring;
    table_mod.layoutTable(ctx, b, cb_width) catch |e| {
        b.laying = false;
        return e;
    };
    b.laying = false;
    if (!independent or marker_pending) {
        b.lay = null;
        return;
    }
    const lc: *LayCache = if (b.lay) |p| @ptrCast(@alignCast(p)) else blk: {
        const nl = try ctx.arena.create(LayCache);
        nl.* = .{};
        break :blk nl;
    };
    var oof: std.ArrayList(OofEntry) = .empty;
    errdefer oof.deinit(ctx.arena);
    for (ctx.oof_log.items[log_start..]) |ob| try oof.append(ctx.arena, .{ .box = ob, .pos = ctx.staticPosition(ob).? });
    const tg = try ctx.arena.create(TableGeom);
    tg.* = .{ .width = b.width, .margin = b.margin, .border = b.border, .padding = b.padding };
    const rec: LayRecord = .{ .key = key, .result = .{ .top_strut = .{}, .bottom_strut = .{}, .collapses_through = false }, .height = b.height, .intrinsic_content_h = b.intrinsic_content_h, .first_baseline = b.first_baseline, .last_baseline = b.last_baseline, .fieldset_border_offset = 0, .oof = oof.items, .table = tg };
    try lc.store(ctx.arena, rec);
    b.lay = lc;
}

/// Whether a box's own heights resolve against its containing block's.
pub fn usesCbHeight(b: *const Box) bool {
    const pc = struct {
        fn f(x: v.ComputedSize) bool {
            return x == .percent or x == .calc;
        }
    }.f;
    return pc(b.style.height) or pc(b.style.min_height) or pc(b.style.max_height);
}

/// Marks the content layouts of `b` and its ancestors (up to one being
/// laid out, which records itself again) as no longer what the boxes hold.
pub fn markStale(b: ?*Box) void {
    var x = b;
    while (x) |y| : (x = y.parent) {
        if (y.laying) return;
        if (y.lay) |p| {
            const lc: *LayCache = @ptrCast(@alignCast(p));
            lc.stale = true;
        }
        // An out-of-flow box's layout is not part of its ancestors'.
        if (y.isOutOfFlow()) return;
    }
}

/// Whether the content layout of `rec` (the current one of `b`) is the
/// one of `key`, whose inputs differ only in the box's width: inline
/// content on one line (or none) that fits both widths, aligned to the
/// start, with nothing sized by percentages of the width (table cells
/// whose columns changed, mostly).
pub fn sameLayoutAtWidth(b: *const Box, rec: *const PackedRecord, key: LayKey) bool {
    // (The record's inputs with the new width are the key's.)
    var k = key;
    k.width = rec.key.width;
    if (key.width == rec.key.width or !rec.key.is(&k)) return false;
    // (A width the record can hold.)
    if (lu32(key.width) == null) return false;
    if (!b.children_inline or b.has_floats or b.marker != null) return false;
    const ifc = b.ifc orelse return false;
    if (ifc.lines.len > 1) return false;
    const s = b.style;
    if (s.direction != .ltr or s.text_align_last != .auto) return false;
    if (s.text_align != .start and s.text_align != .left) return false;
    if (s.rare.text_indent.len == .percent or s.rare.text_indent.len == .calc) return false;
    // (Both content widths hold the max-content width.)
    const edges = key.border.horizontal() + key.padding.horizontal();
    const fit = @min(@as(LU, rec.key.width), key.width) - edges;
    const p = b.imemo orelse return false;
    const m: *const IntrinsicMemo = @ptrCast(@alignCast(p));
    if (m.n == 0 or m.left_out) return false;
    for (m.vals[0..m.n]) |r| if (r[1] > fit) return false;
    return inlineWidthFree(b);
}

/// Inline content without atomic inlines, out-of-flow boxes or percentage
/// edges (only text and inline boxes).
fn inlineWidthFree(b: *const Box) bool {
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) switch (ch.kind) {
        .text, .line_break, .word_break => {},
        .inline_box => {
            const s = ch.style;
            inline for (.{ s.padding_left, s.padding_right, s.margin_left, s.margin_right }) |x| if (x == .percent or x == .calc) return false;
            if (!inlineWidthFree(ch)) return false;
        },
        .block_flow, .replaced, .control, .marker, .table, .table_section, .table_row, .table_cell, .table_caption, .table_column_group, .table_column => return false,
    };
    return true;
}
