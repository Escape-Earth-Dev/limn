//! Layout entry point and block-level layout (CSS 2.1 visual formatting model
//! as implemented by Blink's LayoutNG, for the features this library supports).

const std = @import("std");
const Allocator = std.mem.Allocator;
const ChunkArena = @import("../chunk_arena.zig").ChunkArena;
const dom = @import("../dom.zig");
const Node = dom.Node;
const v = @import("../css/values.zig");
const computed = @import("../style/computed.zig");
const ComputedStyle = computed.ComputedStyle;
const cascade = @import("../style/cascade.zig");
const stylesheet = @import("../style/stylesheet.zig");
const text_mod = @import("../text.zig");
const unit = @import("unit.zig");
const LU = unit.LU;
const Rect = unit.Rect;
const Edges = unit.Edges;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const inline_mod = @import("inline.zig");
const float_mod = @import("float.zig");
const table_mod = @import("table.zig");
const control_mod = @import("control.zig");
const flex_mod = @import("flex.zig");
const grid_mod = @import("grid.zig");
const multicol_mod = @import("multicol.zig");

pub const FontInfo = struct {
    /// Kerning applies (font-kerning).
    kerning: bool = true,
    /// OpenType features from font-variant-* and font-feature-settings.
    features: []const text_mod.Feature = &.{},
    id: text_mod.FontId,
    size: f32,
    /// Rounded ascent / descent / line gap (Blink rounds these to integers).
    ascent: LU,
    descent: LU,
    line_gap: LU,
    line_spacing: LU,
    x_height: f32,
    space_width: f32,
    zero_width: f32,
    avg_char_width: f32,
    max_char_width: f32,
    raw: text_mod.FontMetrics,
};

/// The OpenType features a style enables (Blink FontFeatures): small caps
/// (when the font has them; otherwise they are synthesized), numeric
/// variants and font-feature-settings.
fn fontFeatures(a: Allocator, tb: text_mod.TextBackend, id: text_mod.FontId, style: *const ComputedStyle) ![]const text_mod.Feature {
    var out: std.ArrayList(text_mod.Feature) = .empty;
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

pub const FallbackMetrics = struct { ascent: LU, descent: LU };

pub const StaticPosition = box_mod.StaticPosition;

pub const Ctx = struct {
    arena: Allocator,
    /// Memory for what only this layout uses (thread-safe, freed when it
    /// returns): inline content prepared while measuring and kept for the
    /// layouts that follow (inline.zig, Kept).
    temp: Allocator,
    text: text_mod.TextBackend,
    images: ?text_mod.ImageBackend,
    viewport_w: LU,
    viewport_h: LU,
    /// @font-face rules of the document.
    font_faces: []const stylesheet.FontFace = &.{},
    font_cache: std.AutoHashMapUnmanaged(*const ComputedStyle, *FontInfo) = .empty,
    font_by_key: std.StringHashMapUnmanaged(*FontInfo) = .empty,
    /// Rounded ascent/descent (with half-leading) of fallback fonts, keyed by
    /// font id and size.
    fallback_metrics: std.AutoHashMapUnmanaged(u64, FallbackMetrics) = .empty,
    /// Forks: the static positions recorded (the main context keeps them
    /// on the boxes: Box.Extra.static_pos).
    static_pos: std.AutoHashMapUnmanaged(*Box, StaticPosition) = .empty,
    /// This layout's generation (stamps of static positions).
    gen: u32 = 0,
    /// Outside markers waiting for the first line of a list item's content.
    markers: std.AutoHashMapUnmanaged(*Box, *Box) = .empty,
    out_of_flow: std.ArrayList(*Box) = .empty,
    /// The document is in quirks mode.
    quirks: bool = false,
    /// Floats of the current block formatting context.
    space: ?*float_mod.Space = null,
    /// Border-box origin of the block container being laid out, in the
    /// coordinates of its BFC root's border box.
    origin_x: LU = 0,
    origin_y: LU = 0,
    /// Set before laying out an in-flow block child: its containing block's
    /// left content edge and its border-box top, in BFC coordinates.
    next_child: ?struct { cb_x: LU, y: LU } = null,
    /// Set while measuring intrinsic sizes (no alignment, no side effects).
    intrinsic_pass: bool = false,
    /// Set while measuring min- and max-content widths (not while measuring
    /// a height at a set width): overflow-wrap: break-word breaks no words.
    sizing_widths: bool = false,
    /// Definite content-box height of the containing block of the box being
    /// laid out (percentage heights resolve against it), or null.
    cb_height: ?LU = null,
    /// A definite content height imposed on the next box laid out by
    /// layoutBlockContents (stretched absolutely positioned boxes).
    forced_def_height: ?LU = null,
    /// The multi-column container whose content is being laid out as one
    /// long column (its contents use normal flow).
    multicol_inner: ?*Box = null,
    /// Intrinsic widths already computed in this layout (with the context
    /// they depend on).
    intrinsic_cache: std.AutoHashMapUnmanaged(IntrinsicKey, Intrinsic) = .empty,
    /// Parallel layout: the thread pool, and (in a forked context) the
    /// context it was forked from, whose memo tables are read (not written)
    /// while the fork runs.
    io: ?std.Io = null,
    parent: ?*const Ctx = null,
    /// Relayouts: this box tree's generation; boxes of older ones were
    /// reused and their content layouts can be kept (see LayRecord).
    reuse_gen: ?u32 = null,
    /// A layout whose caller only reads the box's size and baselines (the
    /// box is laid out again afterwards): it can be answered from any
    /// earlier layout with the same inputs.
    measuring: bool = false,
    /// The out-of-flow boxes whose static positions were recorded, in
    /// order (content layouts keep theirs for being skipped).
    oof_log: std.ArrayList(*Box) = .empty,
    /// Relayouts: the previous layout's intrinsic widths (valid for reused
    /// boxes; copied into this layout's table when used).
    prev_intrinsic: ?*const std.AutoHashMapUnmanaged(IntrinsicKey, Intrinsic) = null,
    /// Temporary memory of inline layouts (Scratch), per thread.
    scratch: ?*Scratch = null,
    /// The style fontFor() was last asked for, and its font (what the font
    /// cache holds for it: forgotten when a fork's entries are merged in).
    last_font_style: ?*const ComputedStyle = null,
    last_font: *const FontInfo = undefined,

    fn fontCacheGet(ctx: *const Ctx, style: *const ComputedStyle) ?*const FontInfo {
        var c: ?*const Ctx = ctx;
        while (c) |x| : (c = x.parent) if (x.font_cache.get(style)) |f| return f;
        return null;
    }

    fn fontByKeyGet(ctx: *const Ctx, key: []const u8) ?*FontInfo {
        var c: ?*const Ctx = ctx;
        while (c) |x| : (c = x.parent) if (x.font_by_key.get(key)) |f| return f;
        return null;
    }

    fn fallbackGet(ctx: *const Ctx, key: u64) ?FallbackMetrics {
        var c: ?*const Ctx = ctx;
        while (c) |x| : (c = x.parent) if (x.fallback_metrics.get(key)) |f| return f;
        return null;
    }

    fn intrinsicGet(ctx: *const Ctx, key: IntrinsicKey) ?Intrinsic {
        var c: ?*const Ctx = ctx;
        while (c) |x| : (c = x.parent) if (x.intrinsic_cache.get(key)) |r| return r;
        return null;
    }

    /// A context for laying out one independent subtree on another thread:
    /// same settings, its own lists and new memo entries.
    pub const Scratch = struct {
        arena: ChunkArena,
        depth: u32 = 0,
    };

    /// Starts using the scratch memory (until the matching scratchEnd();
    /// nested uses share it, and it is reset when the outermost ends).
    pub fn scratchBegin(ctx: *Ctx) !Allocator {
        const sc = ctx.scratch orelse blk: {
            // One per thread, kept between layouts (contexts on a thread
            // use it nested).
            const s = thread_scratch orelse t: {
                const n = try std.heap.page_allocator.create(Scratch);
                n.* = .{ .arena = .{ .child = std.heap.page_allocator, .chunk_size = 64 * 1024, .unshared = true } };
                thread_scratch = n;
                break :t n;
            };
            ctx.scratch = s;
            break :blk s;
        };
        sc.depth += 1;
        return sc.arena.allocator();
    }

    pub fn scratchEnd(ctx: *Ctx) void {
        const sc = ctx.scratch.?;
        sc.depth -= 1;
        if (sc.depth == 0) sc.arena.reset();
    }

    /// Done with the scratch memory (it keeps up to 1 MiB for the next
    /// layout on the thread).
    pub fn deinitScratch(ctx: *Ctx) void {
        if (ctx.scratch) |sc| if (sc.depth == 0) {
            sc.arena.reset();
            sc.arena.trimSpare(1 << 20);
        };
        ctx.scratch = null;
    }

    pub fn fork(ctx: *const Ctx, text: text_mod.TextBackend, images: ?text_mod.ImageBackend) Ctx {
        var w = ctx.*;
        w.scratch = null;
        w.text = text;
        w.images = images;
        w.parent = ctx;
        w.font_cache = .empty;
        w.font_by_key = .empty;
        w.fallback_metrics = .empty;
        w.static_pos = .empty;
        w.markers = .empty;
        w.out_of_flow = .empty;
        w.intrinsic_cache = .empty;
        w.oof_log = .empty;
        return w;
    }

    /// Merges a finished fork back (forks are joined in the order their
    /// subtrees would have been laid out).
    pub fn join(ctx: *Ctx, w: *const Ctx) !void {
        ctx.last_font_style = null;
        try ctx.oof_log.appendSlice(ctx.arena, w.oof_log.items);
        for (w.out_of_flow.items) |b| try ctx.putStaticPosition(b, w.static_pos.get(b).?);
        var mit = w.markers.iterator();
        while (mit.next()) |e| try ctx.markers.put(ctx.arena, e.key_ptr.*, e.value_ptr.*);
        var fit = w.font_cache.iterator();
        while (fit.next()) |e| try ctx.font_cache.put(ctx.arena, e.key_ptr.*, e.value_ptr.*);
        var kit = w.font_by_key.iterator();
        while (kit.next()) |e| {
            const gop = try ctx.font_by_key.getOrPut(ctx.arena, e.key_ptr.*);
            if (!gop.found_existing) gop.value_ptr.* = e.value_ptr.*;
        }
        var bit = w.fallback_metrics.iterator();
        while (bit.next()) |e| try ctx.fallback_metrics.put(ctx.arena, e.key_ptr.*, e.value_ptr.*);
        var iit = w.intrinsic_cache.iterator();
        while (iit.next()) |e| try ctx.intrinsic_cache.put(ctx.arena, e.key_ptr.*, e.value_ptr.*);
    }

    pub fn fontFor(ctx: *Ctx, style: *const ComputedStyle) *const FontInfo {
        // (Asked for the same style over and over.)
        if (ctx.last_font_style == style) return ctx.last_font;
        const f = ctx.fontCacheGet(style) orelse blk: {
            const nf = ctx.resolveFont(style) catch @panic("out of memory");
            ctx.font_cache.put(ctx.arena, style, nf) catch @panic("out of memory");
            break :blk nf;
        };
        ctx.last_font_style = style;
        ctx.last_font = f;
        return f;
    }

    /// The combined height (ascent/descent including each font's own
    /// half-leading) of the fallback fonts among `fonts` (the fonts used to
    /// render text in `f`), or null if there are none (Blink's
    /// InlineBoxState::AccumulateUsedFonts).
    pub fn fallbackMetrics(ctx: *Ctx, f: *const FontInfo, fonts: []const text_mod.FontId) ?FallbackMetrics {
        var result: ?FallbackMetrics = null;
        var last_id: ?text_mod.FontId = null;
        for (fonts) |id| {
            if (id == f.id or id == last_id) continue;
            last_id = id;
            const key = (@as(u64, id) << 32) | @as(u32, @bitCast(f.size));
            const m = ctx.fallbackGet(key) orelse blk: {
                const raw = ctx.text.metrics(id, f.size);
                const asc = unit.fromPx(@round(raw.ascent));
                const desc = unit.fromPx(@round(raw.descent));
                const leading = unit.fromPx(@round(raw.line_gap));
                const asc_leading = unit.floor(@divTrunc(leading, 2));
                const fm: FallbackMetrics = .{ .ascent = asc + asc_leading, .descent = desc + (leading - asc_leading) };
                ctx.fallback_metrics.put(ctx.arena, key, fm) catch {};
                break :blk fm;
            };
            if (result) |*r| {
                r.ascent = @max(r.ascent, m.ascent);
                r.descent = @max(r.descent, m.descent);
            } else result = m;
        }
        return result;
    }

    /// Maps font-family names defined by @font-face rules to the fonts of
    /// their sources: local() names, and url() sources as
    /// text.url_family names.
    fn faceFamilies(ctx: *Ctx, style: *const ComputedStyle, weight: *u16, italic: *bool, size_adjust: *f32) ![]const []const u8 {
        if (ctx.font_faces.len == 0) return style.font_family;
        var out: std.ArrayList([]const u8) = .empty;
        for (style.font_family, 0..) |fam, fi| {
            var face: ?*const stylesheet.FontFace = null;
            var best: f32 = std.math.inf(f32);
            for (ctx.font_faces) |*ff| {
                if (!std.ascii.eqlIgnoreCase(ff.family, fam)) continue;
                // Closest weight range, then a matching style.
                const wt: f32 = @floatFromInt(weight.*);
                var d: f32 = if (wt < ff.weight[0]) ff.weight[0] - wt else if (wt > ff.weight[1]) wt - ff.weight[1] else 0;
                if ((ff.style != .normal) != italic.*) d += 1000;
                if (d < best) {
                    best = d;
                    face = ff;
                }
            }
            const ff = face orelse {
                try out.append(ctx.arena, fam);
                continue;
            };
            for (ff.sources) |src| {
                // url() sources: the text backend loads them when it has
                // their data (text.url_family; else it moves on).
                if (src.url) |url| {
                    try out.append(ctx.arena, try std.mem.concat(ctx.arena, u8, &.{ text_mod.url_family, url }));
                    continue;
                }
                const local = src.local orelse continue;
                // Full names ("Arial Bold") and PostScript names
                // ("Arial-BoldMT") select a face of a family.
                var name = local;
                var bold = false;
                var ital = false;
                if (std.mem.indexOfScalar(u8, name, '-')) |dash| {
                    const sub = name[dash + 1 ..];
                    if (std.ascii.indexOfIgnoreCase(sub, "bold") != null) bold = true;
                    if (std.ascii.indexOfIgnoreCase(sub, "italic") != null or std.ascii.indexOfIgnoreCase(sub, "oblique") != null) ital = true;
                    name = name[0..dash];
                }
                const suffixes = [_]struct { s: []const u8, b: bool, i: bool }{
                    .{ .s = " Bold Italic", .b = true, .i = true },
                    .{ .s = " Bold", .b = true, .i = false },
                    .{ .s = " Italic", .b = false, .i = true },
                    .{ .s = " Regular", .b = false, .i = false },
                };
                for (suffixes) |sf| if (name.len > sf.s.len and std.ascii.endsWithIgnoreCase(name, sf.s)) {
                    name = name[0 .. name.len - sf.s.len];
                    bold = bold or sf.b;
                    ital = ital or sf.i;
                    break;
                };
                try out.append(ctx.arena, name);
                if (fi == 0) {
                    if (bold) weight.* = 700;
                    if (ital) italic.* = true;
                    size_adjust.* = ff.size_adjust;
                }
                break;
            }
        }
        return out.items;
    }

    fn resolveFont(ctx: *Ctx, style: *const ComputedStyle) !*FontInfo {
        // Share FontInfo between styles with the same font.
        var key_buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&key_buf);
        for (style.font_family) |f| w.print("{s},", .{f}) catch {};
        w.print("|{d}|{d}|{}|{}|{}", .{ style.font_size, style.fontWeight(), style.isItalic(), style.font_kerning != .none, style.font_synthesis_weight != .none }) catch {};
        if (style.rare.font_size_adjust) |fa| w.print("|{d}{s}", .{ fa.value, @tagName(fa.metric) }) catch {};
        w.print("|{d}|{d}", .{ @as(u8, @intFromEnum(style.font_variant_caps)), @as(u16, @bitCast(style.font_variant_numeric)) }) catch {};
        for (style.rare.font_feature_settings) |ft| w.print("|{s}={d}", .{ &ft.tag, ft.value }) catch {};
        const key = w.buffered();
        if (ctx.fontByKeyGet(key)) |f| return f;
        var weight = style.fontWeight();
        var italic = style.isItalic();
        var size_adjust: f32 = 1;
        const families = try ctx.faceFamilies(style, &weight, &italic, &size_adjust);
        const id = ctx.text.resolveFont(.{ .families = families, .weight = weight, .italic = italic, .synthesize_bold = style.font_synthesis_weight != .none });
        // Blink keys its font cache by floor(size * 100), so fonts are
        // instantiated (measured and shaped) at that quantized size.
        const platform_size = platformFontSize(usedFontSize(ctx.text, id, style) * size_adjust);
        const m = ctx.text.metrics(id, platform_size);
        const asc = @round(m.ascent);
        const desc = @round(m.descent);
        const gap = @round(m.line_gap);
        const f = try ctx.arena.create(FontInfo);
        f.* = .{
            .id = id,
            .size = platform_size,
            .ascent = unit.fromPx(asc),
            .descent = unit.fromPx(desc),
            .line_gap = unit.fromPx(gap),
            .line_spacing = unit.fromPx(asc + desc + gap),
            .x_height = m.x_height,
            .space_width = m.space_width,
            .zero_width = m.zero_width,
            .avg_char_width = m.avg_char_width,
            .max_char_width = m.max_char_width,
            .raw = m,
            .kerning = style.font_kerning != .none,
            .features = try fontFeatures(ctx.arena, ctx.text, id, style),
        };
        try ctx.font_by_key.put(ctx.arena, try ctx.arena.dupe(u8, key), f);
        return f;
    }

    pub fn recordStaticPosition(ctx: *Ctx, b: *Box, container: *Box, x: LU, y: LU) !void {
        if (ctx.intrinsic_pass) return;
        try ctx.setStaticPosition(b, .{ .container = container, .x = x, .y = y });
    }

    fn setStaticPosition(ctx: *Ctx, b: *Box, pos: StaticPosition) !void {
        try ctx.putStaticPosition(b, pos);
        try ctx.oof_log.append(ctx.arena, b);
    }

    /// Records the static position of `b` (the first time in this
    /// layout, also the box to lay out).
    fn putStaticPosition(ctx: *Ctx, b: *Box, pos: StaticPosition) !void {
        if (ctx.parent != null) {
            const gop = try ctx.static_pos.getOrPut(ctx.arena, b);
            if (!gop.found_existing) try ctx.out_of_flow.append(ctx.arena, b);
            gop.value_ptr.* = pos;
            return;
        }
        const e = try b.extMut(ctx.arena);
        if (e.static_pos_gen != ctx.gen) {
            e.static_pos_gen = ctx.gen;
            try ctx.out_of_flow.append(ctx.arena, b);
        }
        e.static_pos = pos;
    }

    pub fn staticPosition(ctx: *const Ctx, b: *Box) ?StaticPosition {
        if (ctx.parent != null) return ctx.static_pos.get(b);
        const e = b.extra orelse return null;
        return if (e.static_pos_gen == ctx.gen) e.static_pos else null;
    }

    /// Records an aligned static position (flex and grid containers).
    pub fn recordAlignedStaticPosition(ctx: *Ctx, b: *Box, container: *Box, x: LU, y: LU, w: LU, h: LU, fx: f32, fy: f32) !void {
        if (ctx.intrinsic_pass) return;
        try ctx.setStaticPosition(b, .{ .container = container, .x = x, .y = y, .area = .{ w, h }, .fx = fx, .fy = fy });
    }

    pub fn pendingMarker(ctx: *Ctx, container: *Box) ?*Box {
        const kv = ctx.markers.fetchRemove(container) orelse return null;
        return kv.value;
    }

    /// Measures a string in the given style (sum of advances, in px).
    pub fn measureText(ctx: *Ctx, style: *const ComputedStyle, s: []const u8) !f32 {
        const f = ctx.fontFor(style);
        var cps: std.ArrayList(u21) = .empty;
        var it = std.unicode.Utf8View.initUnchecked(s).iterator();
        while (it.nextCodepoint()) |c| try cps.append(ctx.arena, c);
        const adv = try ctx.arena.alloc(f32, cps.items.len);
        if (cps.items.len > 0) ctx.text.shape(f.id, f.size, cps.items, adv, null);
        var sum: f32 = 0;
        for (adv) |a| sum += a;
        return sum;
    }
};

/// Ctx.scratch of the contexts on this thread.
threadlocal var thread_scratch: ?*Ctx.Scratch = null;

/// Ctx.temp of the layouts started on this thread (a layout started while
/// another one runs on the thread gets its own), and the memory it keeps
/// between them.
threadlocal var thread_temp: ?*ChunkArena = null;
threadlocal var thread_temp_busy: bool = false;
const temp_spare = 1 << 20;

/// A parallel layout fork's allocator: chunks of the layout's arena taken
/// under a lock (forks allocating from the arena itself made it grow on
/// several threads at once, each committing a larger buffer).
pub const ForkAllocator = struct {
    parent: Allocator,
    lock: *std.atomic.Value(bool),
    buf: []u8 = &.{},
    used: usize = 0,

    const chunk = 64 * 1024;

    pub fn allocator(f: *ForkAllocator) Allocator {
        return .{ .ptr = f, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn parentAlloc(f: *ForkAllocator, n: usize, alignment: std.mem.Alignment) ?[*]u8 {
        while (f.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
        defer f.lock.store(false, .release);
        return f.parent.rawAlloc(n, alignment, @returnAddress());
    }

    fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        const f: *ForkAllocator = @ptrCast(@alignCast(ctx));
        if (f.buf.len > 0) {
            const base = @intFromPtr(f.buf.ptr);
            const start = alignment.forward(base + f.used) - base;
            if (start + n <= f.buf.len) {
                f.used = start + n;
                return f.buf.ptr + start;
            }
        }
        if (n > chunk / 4) return f.parentAlloc(n, alignment);
        const p = f.parentAlloc(chunk, .@"64") orelse return null;
        f.buf = p[0..chunk];
        const start = alignment.forward(@intFromPtr(p)) - @intFromPtr(p);
        f.used = start + n;
        return p + start;
    }

    /// The last allocation of the chunk grows or shrinks in place; others
    /// only shrink.
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = alignment;
        _ = ret_addr;
        const f: *ForkAllocator = @ptrCast(@alignCast(ctx));
        const base = @intFromPtr(f.buf.ptr);
        const at = @intFromPtr(memory.ptr);
        if (f.buf.len > 0 and at >= base and at + memory.len == base + f.used) {
            if (at - base + new_len > f.buf.len) return false;
            f.used = at - base + new_len;
            return true;
        }
        return new_len <= memory.len;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        _ = alignment;
        _ = ret_addr;
        const f: *ForkAllocator = @ptrCast(@alignCast(ctx));
        const base = @intFromPtr(f.buf.ptr);
        const at = @intFromPtr(memory.ptr);
        if (f.buf.len > 0 and at >= base and at + memory.len == base + f.used) f.used = at - base;
    }
};

pub const LayoutResult = struct {
    root: ?*Box,
    /// Map from DOM nodes to their (principal) box.
    boxes: NodeMap(*Box),
    /// For each element, the boxes whose styles come from it (its own, its
    /// text's, anonymous ones inheriting from it...), chained by
    /// Box.next_same_source.
    source_heads: NodeMap(*Box) = .empty,
    /// By node id: ::first-line fragments derive their styles from the
    /// element (empty when there are none).
    first_line_sources: []bool = &.{},
    /// The block containers with a ::first-line style.
    first_line_boxes: []const *Box = &.{},
    /// The anonymous styles made (relayouts use the same objects).
    anon_styles: std.AutoHashMapUnmanaged(box_mod.AnonKey, *const ComputedStyle) = .empty,
    /// All inline formatting contexts, for geometry queries and painting.
    document_height: LU,
    document_width: LU,
    viewport: Viewport = .{ .width = 0, .height = 0 },
    /// Image backend used for layout (natural sizes, also needed for painting).
    images: ?text_mod.ImageBackend = null,
    /// The allocator of the boxes (for structures built later).
    arena: ?Allocator = null,
    /// The box tree's generation (Box.gen).
    gen: u32 = 0,
    /// The scroll containers' sizes lately worked out (they take a walk of
    /// all they contain, and are asked for several times a frame).
    scroll_sizes: [2]?struct { box: *const Box, size: [2]f32 } = @splat(null),
    /// Whether the tree may have boxes with position: sticky.
    has_sticky: bool = false,
    /// Intrinsic widths computed (kept for relayouts).
    intrinsic_cache: std.AutoHashMapUnmanaged(IntrinsicKey, Intrinsic) = .empty,
    /// Measuring layouts: the containers whose contents were left out and
    /// that are formatting context roots (nothing inside them can change
    /// any container's size).
    sealed: []const *Node = &.{},
    /// ... and the elements left out of it whole (block-level ones beside
    /// the containers; floats inside them could reach out).
    dropped: []const *Node = &.{},
    /// Measuring layouts: the boxes whose children were left out, with
    /// those children's elements...
    drops: []const Drop = &.{},
    /// ... the size containers' boxes...
    containers: []const *Box = &.{},
    /// ... and whether contents were left out (a relayout of it leaves out
    /// the same, or starts over).
    trimmed: bool = false,
};

pub const Drop = box_mod.Drop;

const NodeMap = @import("../style/node_map.zig").NodeMap;

pub const Viewport = struct {
    width: f32,
    height: f32,
    /// When set, independent parts (grid items) are laid out in parallel
    /// on its thread pool (same results).
    io: ?std.Io = null,
    /// A layout that only measures the size containers (container
    /// queries): the contents of innermost containers can be left out.
    measure_containers: bool = false,
};

/// Lays out a styled document.
pub fn layoutDocument(arena: Allocator, doc: *dom.Document, styles: *const cascade.Styles, viewport: Viewport, text: text_mod.TextBackend, images: ?text_mod.ImageBackend) !LayoutResult {
    return layoutWith(arena, doc, styles, viewport, text, images, null);
}

var next_gen = std.atomic.Value(u32).init(1);

/// What a relayout reuses: the previous layout (whose boxes it takes
/// over: `prev` is not valid afterwards) and what changed since.
pub const Relayout = struct {
    prev: *const LayoutResult,
    /// The styles `prev` was laid out with.
    prev_styles: *const cascade.Styles,
    /// Nodes whose children or text changed (parents of inserted and
    /// removed nodes, text nodes).
    touched: []const *Node = &.{},
    /// Filled in with what the relayout reused and couldn't account for,
    /// for updating the display list in place (paint.updateRelayout;
    /// `Track.kept` is empty and `tracked` false when it reused nothing).
    track: ?*Track = null,
};

pub const Track = box_mod.Track;

/// Lays out a document again after changes (`re`): the boxes of
/// unchanged elements (styles and subtrees) are reused, and the content
/// layouts of independent ones (formatting context roots) are kept when
/// laid out with the same inputs. The same result as layoutDocument().
/// The new result uses (and changes) the previous one's boxes: that memory
/// must outlive it.
pub fn relayoutDocument(arena: Allocator, doc: *dom.Document, styles: *const cascade.Styles, viewport: Viewport, text: text_mod.TextBackend, images: ?text_mod.ImageBackend, re: Relayout) !LayoutResult {
    return layoutWith(arena, doc, styles, viewport, text, images, re);
}

/// Profiling (harness): time spent in each phase of layoutWith (0 path,
/// 1 build, 2 measuring-layout trim, 3 layout, 4 positions, 5 index),
/// summed while `dbg_timing` is set, and a hook called at each phase
/// boundary (`k`: the phase starting). Not thread-safe; off by default.
pub var dbg_timing = false;
pub var dbg_phase: [6]i96 = .{ 0, 0, 0, 0, 0, 0 };
var dbg_mark: std.Io.Clock.Timestamp = undefined;
pub var dbg_phase_hook: ?*const fn (k: usize) void = null;
fn dbgPhase(io: ?std.Io, k: usize) void {
    if (dbg_phase_hook) |h| h(k);
    if (!dbg_timing) return;
    const x = io orelse return;
    const now = std.Io.Clock.Timestamp.now(x, .awake);
    if (k > 0) dbg_phase[k - 1] += dbg_mark.durationTo(now).raw.nanoseconds;
    dbg_mark = now;
}

fn layoutWith(arena: Allocator, doc: *dom.Document, styles: *const cascade.Styles, viewport: Viewport, text: text_mod.TextBackend, images: ?text_mod.ImageBackend, re: ?Relayout) !LayoutResult {
    dbgPhase(viewport.io, 0);
    var bld: box_mod.Builder = .{ .arena = arena, .styles = styles, .gen = next_gen.fetchAdd(1, .monotonic) };
    // Relayouts: the changed elements and their ancestors are built anew.
    var path: std.AutoHashMapUnmanaged(*Node, void) = .empty;
    // Relayouts after changes of text only: the previous box tree, laid
    // out again along the changed texts' container chains (textChains()).
    var in_place = false;
    if (re) |rl| if (viewport.measure_containers == rl.prev.viewport.measure_containers) reuse: {
        var dirty: std.ArrayList(*Node) = .empty;
        try styles.map.changedNodes(&rl.prev_styles.map, arena, &dirty);
        try styles.pseudo.changedNodes(&rl.prev_styles.pseudo, arena, &dirty);
        if (dirty.items.len == 0 and !viewport.measure_containers and !rl.prev.trimmed and try textChains(rl, styles, bld.gen)) {
            in_place = true;
            bld.anon_by_parent = rl.prev.anon_styles;
            bld.track = rl.track;
            break :reuse;
        }
        try dirty.appendSlice(arena, rl.touched);
        for (dirty.items) |d| {
            var x: ?*Node = d;
            while (x) |n| : (x = n.parent) {
                const gop = try path.getOrPut(arena, n);
                if (gop.found_existing) break;
            }
        }
        bld.reuse = .{ .boxes = &rl.prev.boxes, .path = &path, .root = rl.prev.root, .drops = rl.prev.drops };
        bld.anon_by_parent = try rl.prev.anon_styles.clone(arena);
        // (Measuring layouts leave boxes out: not tracked.)
        if (!viewport.measure_containers) if (rl.track) |t| {
            t.reset();
            t.tracked = true;
            bld.track = t;
        };
    };
    bld.skip = viewport.measure_containers;
    dbgPhase(viewport.io, 1);
    var root = if (in_place) re.?.prev.root else try bld.build(doc);
    if (bld.track) |t| {
        // (As many wrappers as the previous box had, each in its place.)
        var wit = bld.old_wrappers.iterator();
        while (wit.next()) |e| {
            if ((t.ordinals.get(e.key_ptr.*) orelse 0) != e.value_ptr.items.len) t.lost_wrappers = true;
        }
    }
    dbgPhase(viewport.io, 2);
    var sealed: std.ArrayList(*Node) = .empty;
    var dropped: std.ArrayList(*Node) = .empty;
    var drops: std.ArrayList(Drop) = .empty;
    var containers: std.ArrayList(*Box) = .empty;
    var trimmed = false;
    if (viewport.measure_containers) if (root) |r| {
        var sc: MeasureScan = .{ .arena = arena };
        var visited: std.AutoHashMapUnmanaged(*const Box, void) = .empty;
        const tr = try trimForMeasure(arena, r, &sc, &sealed, &dropped, &drops, &visited);
        // A relayout of a trimmed layout reuses boxes without their
        // contents: valid when trimmed again, with every box whose
        // children were left out reached again.
        var ok = tr != .unsafe;
        const reused_trimmed = if (re) |rl| bld.reuse != null and rl.prev.trimmed else false;
        if (reused_trimmed) {
            if (tr != .trimmed) ok = false;
            if (ok) for (re.?.prev.drops) |d| {
                if (d.parent.gen == bld.gen) continue;
                var top = d.parent;
                while (top.parent) |p| top = p;
                if (top != r) continue;
                if (!visited.contains(d.parent)) {
                    ok = false;
                    break;
                }
                try dropped.appendSlice(arena, d.nodes);
                try drops.append(arena, d);
            };
        }
        // Boxes built without contents must have been left out (they or
        // an ancestor).
        if (bld.skipped_blocks.items.len > 0) {
            var out: std.AutoHashMapUnmanaged(*const Box, void) = .empty;
            for (drops.items) |d| for (d.boxes) |db| try out.put(arena, db, {});
            for (bld.skipped_blocks.items) |sb| {
                var x: ?*const Box = sb;
                const left_out = while (x) |y| : (x = y.parent) {
                    if (out.contains(y)) break true;
                } else false;
                if (tr != .trimmed or !left_out) {
                    ok = false;
                    break;
                }
            }
        }
        if (!ok and (bld.skipped.items.len > 0 or bld.skipped_blocks.items.len > 0 or reused_trimmed)) {
            // Not safe to leave the contents out: build them.
            bld = .{ .arena = arena, .styles = styles, .gen = next_gen.fetchAdd(1, .monotonic) };
            root = try bld.build(doc);
            sealed = .empty;
            dropped = .empty;
            drops = .empty;
            sc = .{ .arena = arena };
            if (root) |nr| _ = try sc.visit(nr, false);
        } else trimmed = tr == .trimmed;
        containers = sc.containers;
    };
    // (Its chunks go back to the system as the layout returns, but for a
    // few the thread keeps for the next one.)
    var own_temp: ChunkArena = .{ .child = std.heap.page_allocator };
    const temp: *ChunkArena = if (thread_temp_busy) &own_temp else blk: {
        const t = thread_temp orelse t: {
            const n = try std.heap.page_allocator.create(ChunkArena);
            n.* = .{ .child = std.heap.page_allocator };
            thread_temp = n;
            break :t n;
        };
        thread_temp_busy = true;
        break :blk t;
    };
    defer if (temp == &own_temp) own_temp.deinit() else {
        temp.reset();
        temp.trimSpare(temp_spare);
        thread_temp_busy = false;
    };
    var ctx: Ctx = .{
        .arena = arena,
        .temp = temp.allocator(),
        .text = text,
        .images = images,
        .viewport_w = unit.fromPx(viewport.width),
        .viewport_h = unit.fromPx(viewport.height),
        .quirks = doc.mode == .quirks,
        .font_faces = styles.font_faces,
        .io = viewport.io,
        .gen = bld.gen,
    };
    defer ctx.deinitScratch();
    if (re) |rl| if (bld.reuse != null or in_place) {
        ctx.reuse_gen = bld.gen;
        // Intrinsic widths of reused boxes stay valid.
        ctx.prev_intrinsic = &rl.prev.intrinsic_cache;
    };
    var result: LayoutResult = .{ .gen = bld.gen, .root = root, .boxes = .empty, .sealed = sealed.items, .dropped = dropped.items, .drops = drops.items, .containers = containers.items, .trimmed = trimmed, .anon_styles = bld.anon_by_parent, .document_height = 0, .document_width = ctx.viewport_w, .viewport = viewport, .images = images, .arena = arena };
    const r = root orelse return result;

    // The root box is laid out in the initial containing block.
    ctx.cb_height = ctx.viewport_h;
    dbgPhase(viewport.io, 3);
    try layoutBlockLevel(&ctx, r, ctx.viewport_w);
    dbgPhase(viewport.io, 4);
    r.x = r.margin.left;
    r.y = r.margin.top;
    r.laid_out = true;
    result.document_height = @max(ctx.viewport_h, r.y + r.height + r.margin.bottom);

    // Relayouts: subtrees whose content layouts were kept and that did
    // not move keep their absolute positions (and sticky offsets).
    const g = ctx.reuse_gen;
    result.has_sticky = bld.saw_sticky or (g != null and re.?.prev.has_sticky);
    // Relayouts: a kept subtree that moved (as a whole) keeps its
    // descendants' positions, with a shift for them on its box (positions
    // are read after resolvePositions()). Not with sticky boxes (their
    // offsets are computed from positions here).
    const lazy = !result.has_sticky;
    // Out-of-flow boxes (absolute/fixed), laid out against their containing
    // blocks. Static positions need absolute coordinates of the in-flow
    // tree; nested out-of-flow boxes are recorded (and laid out) after
    // their ancestors.
    _ = absolute(r, g, lazy);
    var i: usize = 0;
    while (i < ctx.out_of_flow.items.len) : (i += 1) {
        const ob = ctx.out_of_flow.items[i];
        const was = [2]LU{ ob.abs_x, ob.abs_y };
        try layoutOutOfFlow(&ctx, ob);
        // (Shifts left below it: noted on its ancestors.)
        if (absolute(ob, g, lazy)) {
            var p = ob.parent;
            while (p) |a| : (p = a.parent) a.shift_below = true;
        }
        // (A reused one not kept as it was, where it was.)
        if (bld.track) |t| if (ob.gen != bld.gen) {
            if (ob.clean_gen != bld.gen or ob.abs_x != was[0] or ob.abs_y != was[1]) t.oof_changed = true;
        };
    }
    // (Relayouts: out-of-flow layouts move no in-flow box, and their own
    // subtrees were done above.)
    if (g == null) _ = absolute(r, g, lazy);
    // position: sticky at scroll offset 0. (Relayouts: boxes kept from a
    // tree without any add none.)
    if (result.has_sticky and applySticky(&ctx, r, g)) {
        if (bld.track) |t| t.sticky_moved = true;
        _ = absolute(r, g, lazy);
    }
    // Document height includes positioned descendants that extend it.
    if (g != null) {
        // (Every out-of-flow box is laid out again.)
        for (ctx.out_of_flow.items) |ob| result.document_height = @max(result.document_height, positionedBottom(ob));
    } else result.document_height = @max(result.document_height, scrollableBottom(r));
    dbgPhase(viewport.io, 5);
    if (re) |rl| if (g != null) {
        if (in_place) try indexKept(arena, &result, rl, bld.gen) else try indexChanged(arena, r, &result, rl, bld.visited.items, styles, bld.gen, &bld.adopted);
        dbgPhase(viewport.io, 6);
        result.intrinsic_cache = ctx.intrinsic_cache;
        return result;
    };
    result.boxes = try .init(arena, doc);
    result.source_heads = try .init(arena, doc);
    var first_line_boxes: std.ArrayList(*Box) = .empty;
    try indexBoxes(arena, r, &result, null, false, &first_line_boxes);
    result.first_line_boxes = first_line_boxes.items;
    result.intrinsic_cache = ctx.intrinsic_cache;
    return result;
}

fn isContainerBox(b: *const Box) bool {
    const n = b.node orelse return false;
    return n.isElement() and !b.anonymous and b.kind != .text and b.style.container_type != .normal;
}

/// Elements with container-type but no such element below them (where
/// measuring layouts need not build the contents).
fn innermostContainers(arena: Allocator, styles: *const cascade.Styles, el: *Node, out: *std.AutoHashMapUnmanaged(*Node, void)) !bool {
    var below = false;
    var c = el.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.isElement() and try innermostContainers(arena, styles, ch, out)) below = true;
    }
    const st = styles.get(el) orelse return below;
    const is_container = st.container_type != .normal;
    if (is_container and !below) try out.put(arena, el, {});
    return below or is_container;
}

const MeasureScan = struct {
    arena: Allocator,
    /// Size containers without containers below them (their contents can
    /// be left out).
    leaves: std.ArrayList(*Box) = .empty,
    /// The size containers.
    containers: std.ArrayList(*Box) = .empty,
    /// A ::first-line block has size containers inside (only there can
    /// leaving boxes out change what is on its first line in a way that
    /// matters: a block without containers is left out whole or kept
    /// whole), or there is a ::first-letter.
    first_line: bool = false,

    const Result = struct {
        /// It is or has a size container (Box.measure_containers).
        containers: bool,
        /// Whether the boxes laid out in the measuring layout (all but the
        /// contents of the leaves) only size widths independently of
        /// block sizes (measureSafeSelf(); no float escaping a leaf).
        safe: bool,
    };

    fn visit(sc: *MeasureScan, b: *Box, in_marker: bool) !Result {
        var below = false;
        var safe_below = true;
        var c = b.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            const r = try sc.visit(ch, in_marker);
            below = below or r.containers;
            safe_below = safe_below and r.safe;
        }
        if (b.marker) |m| {
            const r = try sc.visit(m, true);
            below = below or r.containers;
            safe_below = safe_below and r.safe;
        }
        const is_container = isContainerBox(b);
        if (is_container) try sc.containers.append(sc.arena, b);
        // Inline-size containment makes the intrinsic width of a block
        // container independent of its contents (containedContentWidth).
        const leaf = is_container and !below and b.kind == .block_flow and !b.isFlexOrGridContainer() and b.parent != null;
        if (leaf) try sc.leaves.append(sc.arena, b);
        const has = below or is_container;
        b.measure_containers = has;
        if (!in_marker and ((b.first_line_style != null and has) or b.is_first_letter)) sc.first_line = true;
        const safe = measureSafeSelf(b) and (if (leaf) b.establishesBfc() or !(hasFloat(b) or b.skipped_floats) else safe_below);
        return .{ .containers = has, .safe = safe };
    }
};

/// No box whose width can follow from a height (aspect ratios, replaced
/// elements without a fixed width), no wrapping column flexbox, no float,
/// no vertical writing mode and no block-size container.
fn measureSafeSelf(b: *const Box) bool {
    const s = b.style;
    if (s.float != .none or s.writing_mode != .horizontal_tb or s.container_type == .size) return false;
    if ((s.aspect_ratio.ratio != null or b.kind == .replaced) and widthMayFollowHeight(b)) return false;
    if (b.isFlexOrGridContainer() and s.display.isFlex() and (s.flex_direction == .column or s.flex_direction == .column_reverse) and s.flex_wrap != .nowrap) return false;
    return true;
}


/// Whether a box with an aspect ratio can get its width from a block size
/// that layout makes definite: a percentage of the containing block's
/// height or the insets of a positioned box. (Flex and grid items get
/// their widths before they are stretched.)
fn widthMayFollowHeight(b: *const Box) bool {
    const s = b.style;
    if (s.width.isLength()) return false;
    const pct = struct {
        fn f(x: v.ComputedSize) bool {
            return x == .percent or x == .calc;
        }
    }.f;
    if (pct(s.height) or pct(s.min_height) or pct(s.max_height)) return true;
    if (s.height == .px) return false;
    return s.isOutOfFlowPositioned();
}

fn hasFloat(b: *const Box) bool {
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.style.float != .none or hasFloat(ch)) return true;
    }
    return false;
}

/// Prepares a measuring layout for container queries: an innermost
/// inline-size container's width doesn't depend on its contents
/// (containment), and when no float, aspect ratio, unsized replaced
/// element, wrapping column flexbox, vertical writing mode or block-size
/// container is involved, no block size (which the contents do change)
/// feeds back into any width either. Then the contents of the innermost
/// containers are left out: the containers measure the same.
const Trim = enum { trimmed, nothing, unsafe };

fn trimForMeasure(arena: Allocator, root: *Box, sc: *MeasureScan, sealed: *std.ArrayList(*Node), dropped: *std.ArrayList(*Node), drops: *std.ArrayList(Drop), visited: *std.AutoHashMapUnmanaged(*const Box, void)) !Trim {
    const scan = try sc.visit(root, false);
    if (sc.leaves.items.len == 0) return .nothing;
    if (!scan.safe) return .unsafe;
    for (sc.leaves.items) |l| {
        l.first_child = null;
        l.last_child = null;
        l.marker = null;
        l.children_inline = false;
        // (Not a formatting context root: floats inside could reach out,
        // so it counts as left out, where none may appear.)
        if (l.node) |n| try (if (l.establishesBfc()) sealed else dropped).append(arena, n);
    }
    // What is a first line depends on the boxes before it.
    if (!sc.first_line) try dropUnmeasured(arena, root, sealed, dropped, drops, visited);
    return .trimmed;
}

/// In a block container whose width follows from its containing block,
/// block-level children without size containers only change block
/// positions (no floats: measureSafe), so they are left out of the
/// measuring layout, and so are out-of-flow ones; such children whose own
/// width follows from the container are trimmed the same way.
/// (`visited`: the boxes it looked at; `drops`: the ones it left children
/// out of.)
fn dropUnmeasured(arena: Allocator, b: *Box, sealed: *std.ArrayList(*Node), dropped: *std.ArrayList(*Node), drops: *std.ArrayList(Drop), visited: *std.AutoHashMapUnmanaged(*const Box, void)) Allocator.Error!void {
    if (b.kind == .block_flow and b.style.display.isGrid() and !b.hidden_content) return dropGridContents(arena, b, sealed, dropped, drops, visited);
    if (b.kind != .block_flow or b.children_inline or b.isFlexOrGridContainer() or b.hidden_content) return;
    const s = b.style;
    if (s.rare.column_count != null or s.rare.column_width != null) return;
    if (b.node) |n| if (n.isHtml(.fieldset) or n.isHtml(.legend) or n.isHtml(.button) or n.isHtml(.details)) return;
    try visited.put(arena, b, {});
    var mine: std.ArrayList(*Node) = .empty;
    var mine_boxes: std.ArrayList(*Box) = .empty;
    var any = false;
    var c = b.first_child;
    while (c) |ch| {
        const next = ch.next_sibling;
        if (!ch.measure_containers) {
            if (ch.isOutOfFlow() or (!ch.inline_level and ch.style.float == .none)) {
                unlinkChild(b, ch);
                any = true;
                if (ch.node) |n| if (n.isElement() and !ch.anonymous) {
                    try dropped.append(arena, n);
                    try mine.append(arena, n);
                    try mine_boxes.append(arena, ch);
                };
            }
        } else if (widthFromContainingBlock(ch)) try dropUnmeasured(arena, ch, sealed, dropped, drops, visited);
        c = next;
    }
    if (any) try drops.append(arena, .{ .parent = b, .nodes = mine.items, .boxes = mine_boxes.items });
}

/// dropUnmeasured() for a grid container: its items keep their places,
/// and those in columns whose sizes don't follow from contents
/// (stretchedInFixedColumns()) without size containers inside lose their
/// contents (only row heights follow from them); they are formatting
/// context roots, sealed like innermost containers.
fn dropGridContents(arena: Allocator, b: *Box, sealed: *std.ArrayList(*Node), dropped: *std.ArrayList(*Node), drops: *std.ArrayList(Drop), visited: *std.AutoHashMapUnmanaged(*const Box, void)) Allocator.Error!void {
    if (b.style.rare.column_count != null or b.style.rare.column_width != null) return;
    try visited.put(arena, b, {});
    var c = b.first_child;
    while (c) |item| : (c = item.next_sibling) {
        if (item.isOutOfFlow() or item.kind != .block_flow or !stretchedInFixedColumns(item, b)) continue;
        if (item.measure_containers) {
            try dropUnmeasured(arena, item, sealed, dropped, drops, visited);
            continue;
        }
        try visited.put(arena, item, {});
        if (item.node) |n| if (n.isElement() and !item.anonymous) try sealed.append(arena, n);
        if (item.first_child == null and item.marker == null) continue;
        var mine: std.ArrayList(*Node) = .empty;
        var mine_boxes: std.ArrayList(*Box) = .empty;
        var x = item.first_child;
        while (x) |ch| : (x = ch.next_sibling) if (ch.node) |n| if (n.isElement() and !ch.anonymous) {
            try dropped.append(arena, n);
            try mine.append(arena, n);
            try mine_boxes.append(arena, ch);
        };
        item.first_child = null;
        item.last_child = null;
        item.marker = null;
        item.children_inline = false;
        try drops.append(arena, .{ .parent = item, .nodes = mine.items, .boxes = mine_boxes.items });
    }
}

/// An in-flow block-level block container whose width is its containing
/// block's (less margins) or specified, not from its contents.
/// Whether no change of a box's contents can change its width: it and
/// its block ancestors get theirs from their containing blocks (inline
/// boxes between them don't matter). For measuring layouts that were
/// trimmed (no block size feeds back into a width there).
pub fn widthIndependentOfContents(b: *const Box) bool {
    var x: ?*const Box = b;
    while (x) |bx| : (x = bx.parent) {
        const p = bx.parent orelse return true;
        if (bx.kind == .inline_box or bx.kind == .text) continue;
        if (!widthFromContainingBlock(bx)) return false;
        if (p.isFlexOrGridContainer() and !(p.style.display.isGrid() and stretchedInFixedColumns(bx, p))) return false;
        const s = bx.style;
        const plain_min = s.min_width == .auto or s.min_width.isLength();
        const plain_max = s.max_width == .none or s.max_width.isLength();
        if (!plain_min or !plain_max) return false;
    }
    return true;
}

/// A grid item whose width is that of its grid area, in explicit columns
/// whose sizes don't depend on contents (a fixed minimum, a fixed or
/// flexible maximum) of a grid that creates no columns for its items
/// (row flow, no named lines or areas).
fn stretchedInFixedColumns(item: *const Box, grid: *const Box) bool {
    const gs = grid.style;
    const s = item.style;
    if (gs.grid_auto_flow.column or gs.rare.grid_template_areas != null) return false;
    if (s.margin_left == .auto or s.margin_right == .auto) return false;
    const js = if (s.justify_self.kw == .auto) gs.justify_items.kw else s.justify_self.kw;
    if (js != .normal and js != .stretch) return false;
    const list = switch (gs.rare.grid_template_columns) {
        .list => |l| l,
        else => return false,
    };
    // Explicit lines without repetitions (lines past them would make
    // implicit columns).
    var lines: i32 = 1;
    var auto_repeat = false;
    for (list) |e| switch (e) {
        .names => {},
        .size => |ts| {
            if (!fixedTrack(ts)) return false;
            lines += 1;
        },
        .repeat => |r| {
            for (r.entries) |re| switch (re) {
                .size => |ts| if (!fixedTrack(ts)) return false,
                else => {},
            };
            if (r.count <= 0) auto_repeat = true;
        },
    };
    const a = s.grid_column_start;
    const b = s.grid_column_end;
    if (a.name != null or b.name != null) return false;
    // Auto-placed in one column, or from the first line to the last.
    if (a.auto and (b.auto or (b.span and b.int <= 1))) return true;
    if (!a.auto and !a.span and a.int == 1 and !b.auto and !b.span and b.int == -1) return true;
    // Numbered lines within the explicit grid.
    if (auto_repeat or a.auto or a.span or b.auto or b.span) return false;
    return a.int >= 1 and a.int <= lines and b.int >= 1 and b.int <= lines;
}

fn fixedTrack(ts: v.TrackSizeT(v.computed)) bool {
    return switch (ts) {
        .breadth => |br| br == .lp,
        .minmax => |mm| mm[0] == .lp and (mm[1] == .lp or mm[1] == .fr),
        .fit_content => false,
    };
}

fn widthFromContainingBlock(b: *const Box) bool {
    if (b.kind != .block_flow or b.inline_level or b.isOutOfFlow() or b.style.float != .none) return false;
    return b.style.width == .auto or b.style.width.isLength();
}

fn unlinkChild(parent: *Box, ch: *Box) void {
    if (ch.prev_sibling) |p| p.next_sibling = ch.next_sibling else parent.first_child = ch.next_sibling;
    if (ch.next_sibling) |n| n.prev_sibling = ch.prev_sibling else parent.last_child = ch.prev_sibling;
    ch.next_sibling = null;
    ch.prev_sibling = null;
}

/// Fills result.boxes (principal boxes), source_heads (the boxes of each
/// style source: the first element among a box's node, its node's parent
/// for text, or the source of its parent box) and first_line_sources
/// (`first_line`: inside a block with a ::first-line style).
fn indexBoxes(arena: Allocator, b: *Box, res: *LayoutResult, inherited: ?*Node, first_line_in: bool, first_line_boxes: *std.ArrayList(*Box)) !void {
    if (b.first_line_style != null) try first_line_boxes.append(arena, b);
    var source = inherited;
    if (b.node) |n| {
        if (!b.anonymous and b.kind != .marker) {
            if (!res.boxes.contains(n)) try res.boxes.put(arena, n, b);
        }
        if (n.isElement()) {
            source = n;
        } else if (n.parent) |p| if (p.isElement()) {
            source = p;
        };
    }
    if (source) |src| {
        b.next_same_source = res.source_heads.get(src);
        try res.source_heads.put(arena, src, b);
    }
    const first_line = first_line_in or b.first_line_style != null;
    if (first_line) if (b.ifc) |ifc| for (ifc.fragments) |f| {
        if (f.style == null) continue;
        const fs = fragmentSource(f.box) orelse continue;
        if (res.first_line_sources.len == 0) {
            res.first_line_sources = try arena.alloc(bool, fs.document.next_id);
            @memset(res.first_line_sources, false);
        }
        if (fs.id < res.first_line_sources.len) res.first_line_sources[fs.id] = true;
    };
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) try indexBoxes(arena, ch, res, source, first_line, first_line_boxes);
    if (b.marker) |m| try indexBoxes(arena, m, res, source, first_line, first_line_boxes);
}

/// Relayouts after changes of text only (no style changed; `rl.touched`
/// all text nodes): marks the boxes from each text's box up to the root
/// as built anew (markBuilt()), keeping the box tree, and returns true;
/// or false (nothing marked) when a build could make a different tree.
/// As Blink, whose LayoutText::SetTextWithOffset() keeps the layout
/// objects (and the inline node's data where it can) and marks the
/// containing block chain for layout (LayoutObject::SetNeedsLayout(),
/// MarkContainerChainForLayout(), stopping at an ancestor already
/// marked); the layout that follows lays out the chain again, the
/// subtrees beside it keeping their layouts (LayCache, as Blink's layout
/// result cache).
/// Not when: the text isn't one text box in the tree (none, or split by
/// ::first-letter); a build could leave its box out or wrap it
/// differently (empty or white space only: fixBlockContainer() and the
/// other fix-ups only drop white space); ::first-letter, ::first-line or
/// vertical writing modes along the chain (relayouts build those
/// subtrees anew, see Builder.buildChildren()).
fn textChains(rl: Relayout, styles: *const cascade.Styles, gen: u32) !bool {
    const root = rl.prev.root orelse return false;
    if (rl.touched.len == 0) return false;
    for (rl.touched) |t| {
        if (t.nodeType() != .text) return false;
        const data = t.textData();
        if (std.mem.indexOfNone(u8, data, " \t\n\r\x0C") == null) return false;
        const tb = rl.prev.boxes.get(t) orelse return false;
        if (tb.kind != .text or tb.node != t or tb.generated_text != null or tb.text_start != 0 or tb.text_end != std.math.maxInt(u32)) return false;
        var x: *Box = tb;
        while (true) {
            if (x.is_first_letter or x.first_line_style != null or x.wm_root != .horizontal_tb or x.style.writing_mode != .horizontal_tb or x.contents_skipped) return false;
            if (x.node) |n| if (n.isElement()) if (styles.pseudo.get(n)) |ps| if (ps.first_letter != null or ps.first_line != null) return false;
            x = x.parent orelse break;
        }
        if (x != root) return false;
    }
    // (Updating the display list in place: the boxes laid out again
    // and what is beside them, see paint.updateRelayout().)
    const track = rl.track;
    if (track) |t| {
        t.reset();
        t.tracked = true;
        t.in_place = true;
    }
    for (rl.touched) |t| {
        var x: ?*Box = rl.prev.boxes.get(t).?;
        while (x) |b| : (x = b.parent) {
            // (The rest of the chain is marked.)
            if (b.gen == gen) break;
            if (track) |tr| try tr.chain.append(tr.gpa, .{ .box = b, .old = b.* });
            markBuilt(b, gen, track == null);
            if (b.marker) |m| markBuilt(m, gen, track == null);
        }
    }
    if (track) |tr| for (tr.chain.items) |sn| try tr.besideChain(sn.box, gen);
    return true;
}

/// A box of the previous tree as one built anew by generation `gen`: laid
/// out again (its content layouts, intrinsic widths and out-of-flow
/// layout forgotten), not in any display list (`unlist`; else standing
/// for itself in the list, see paint.updateRelayout()).
fn markBuilt(b: *Box, gen: u32, unlist: bool) void {
    b.gen = gen;
    b.lay = null;
    b.imemo = null;
    b.clean_gen = 0;
    b.pos_gen = 0;
    b.laid_out = false;
    if (b.extra) |e| e.oof_memo = null;
    if (!unlist) return;
    b.paint_list = 0;
    b.paint_start = 0;
    b.paint_end = 0;
    b.paint_real = false;
    b.paint_seq = .{ 0, 0 };
    b.run_list = 0;
    b.run_head = 0;
    b.span_list = 0;
    b.span_idx = 0;
}

/// The index of a relayout that kept the box tree (textChains()): the
/// previous one.
fn indexKept(arena: Allocator, res: *LayoutResult, rl: Relayout, gen: u32) !void {
    res.boxes = try rl.prev.boxes.clone(arena);
    res.source_heads = try rl.prev.source_heads.clone(arena);
    res.first_line_boxes = rl.prev.first_line_boxes;
    // (As indexChanged(): fragments on first lines, unless all of those
    // boxes were laid out as before.)
    const kept = for (res.first_line_boxes) |b| {
        if (b.gen == gen or !layoutKept(b, gen)) break false;
    } else true;
    if (kept) res.first_line_sources = rl.prev.first_line_sources else for (res.first_line_boxes) |b| try firstLineSources(arena, b, res);
}

/// Relayouts: the index of the previous layout (shared until written),
/// with the boxes built anew (gen) entered and the entries of the nodes
/// the build looked at that no longer have them dropped.
fn indexChanged(arena: Allocator, r: *Box, res: *LayoutResult, rl: Relayout, visited: []const *Node, styles: *const cascade.Styles, gen: u32, adopted: *const std.AutoHashMapUnmanaged(*Box, void)) !void {
    res.boxes = try rl.prev.boxes.clone(arena);
    res.source_heads = try rl.prev.source_heads.clone(arena);
    var first_line_boxes: std.ArrayList(*Box) = .empty;
    // The previous ones still in the tree (reused), and new ones.
    for (rl.prev.first_line_boxes) |b| {
        var top = b;
        while (top.parent) |p| top = p;
        if (top == r) try first_line_boxes.append(arena, b);
    }
    const ids: usize = if (res.boxes.doc) |d| d.next_id else if (r.node) |n| n.document.next_id else 0;
    var ix: IndexPass = .{ .arena = arena, .res = res, .gen = gen, .adopted = adopted, .first_line_boxes = &first_line_boxes, .started = try .initEmpty(arena, ids), .put = try .initEmpty(arena, ids) };
    try ix.visit(r, null, false);
    res.first_line_boxes = first_line_boxes.items;
    // Which fragments are on first lines depends on the lines (the same
    // when all of those boxes are the previous ones, laid out as before).
    const kept = first_line_boxes.items.len == rl.prev.first_line_boxes.len and for (first_line_boxes.items) |b| {
        if (b.gen == gen or !layoutKept(b, gen)) break false;
    } else true;
    if (kept) res.first_line_sources = rl.prev.first_line_sources else for (first_line_boxes.items) |b| try firstLineSources(arena, b, res);
    for (visited) |n| {
        try dropStale(arena, res, n, r, &ix);
        // Descendants of an element that stopped generating boxes.
        if (!n.isElement()) continue;
        const st = styles.get(n) orelse continue;
        if (st.display != .none) continue;
        const old = rl.prev_styles.get(n);
        if (old != null and old.?.display == .none) continue;
        var c = n.first_child;
        while (c) |d| : (c = d.nextInTree(n)) try dropStale(arena, res, d, r, &ix);
    }
}

/// Drops the entries of `n` whose boxes are not in the tree under `root`
/// (entries made and source chains started in this pass are current).
fn dropStale(arena: Allocator, res: *LayoutResult, n: *Node, root: *Box, ix: *const IndexPass) !void {
    if (!bitHas(&ix.put, n.id)) if (res.boxes.get(n)) |b| if (!inTree(b, root)) {
        _ = try res.boxes.remove(arena, n);
    };
    if (!bitHas(&ix.started, n.id)) if (res.source_heads.get(n)) |b| if (!inTree(b, root)) {
        _ = try res.source_heads.remove(arena, n);
    };
}

fn bitHas(bs: *const std.DynamicBitSetUnmanaged, i: usize) bool {
    return i < bs.bit_length and bs.isSet(i);
}

fn bitSet(bs: *std.DynamicBitSetUnmanaged, i: usize) void {
    if (i < bs.bit_length) bs.set(i);
}

fn inTree(b: *const Box, root: *const Box) bool {
    var top = b;
    while (top.parent) |p| top = p;
    return top == root;
}

/// indexBoxes for the boxes of generation `gen` and the adopted subtrees
/// (Builder.adopted); a reused box's subtree is indexed as before.
const IndexPass = struct {
    arena: Allocator,
    res: *LayoutResult,
    gen: u32,
    adopted: *const std.AutoHashMapUnmanaged(*Box, void),
    first_line_boxes: *std.ArrayList(*Box),
    /// The sources whose chains this pass started, and the nodes entered
    /// (by node id).
    started: std.DynamicBitSetUnmanaged,
    put: std.DynamicBitSetUnmanaged,

    fn visit(ix: *IndexPass, b: *Box, inherited: ?*Node, forced: bool) !void {
        const res = ix.res;
        if (b.first_line_style != null) try ix.first_line_boxes.append(ix.arena, b);
        var source = inherited;
        if (b.node) |n| {
            if (!b.anonymous and b.kind != .marker) {
                // (The first in tree order among those indexed now.)
                if (!bitHas(&ix.put, n.id)) {
                    bitSet(&ix.put, n.id);
                    try res.boxes.put(ix.arena, n, b);
                }
            }
            if (n.isElement()) {
                source = n;
            } else if (n.parent) |p| if (p.isElement()) {
                source = p;
            };
        }
        if (source) |src| {
            const found = bitHas(&ix.started, src.id);
            bitSet(&ix.started, src.id);
            b.next_same_source = if (found) res.source_heads.get(src) else null;
            try res.source_heads.put(ix.arena, src, b);
        }
        var c = b.first_child;
        while (c) |ch| : (c = ch.next_sibling) {
            const f = forced or ix.adopted.contains(ch);
            if (ch.gen == ix.gen or f) try ix.visit(ch, source, f);
        }
        if (b.marker) |m| if (m.gen == ix.gen or forced) try ix.visit(m, source, forced);
    }
};

/// indexBoxes for the boxes of generation `gen` (a reused box's subtree
/// is indexed as before; the sources of new boxes have only new boxes).
fn indexNew(arena: Allocator, b: *Box, res: *LayoutResult, inherited: ?*Node, gen: u32, first_line_boxes: *std.ArrayList(*Box)) !void {
    if (b.first_line_style != null) try first_line_boxes.append(arena, b);
    var source = inherited;
    if (b.node) |n| {
        if (!b.anonymous and b.kind != .marker) {
            const old = res.boxes.get(n);
            if (old == null or old.?.gen != gen) try res.boxes.put(arena, n, b);
        }
        if (n.isElement()) {
            source = n;
        } else if (n.parent) |p| if (p.isElement()) {
            source = p;
        };
    }
    if (source) |src| {
        const head = res.source_heads.get(src);
        b.next_same_source = if (head != null and head.?.gen == gen) head else null;
        try res.source_heads.put(arena, src, b);
    }
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) if (ch.gen == gen) try indexNew(arena, ch, res, source, gen, first_line_boxes);
    if (b.marker) |m| if (m.gen == gen) try indexNew(arena, m, res, source, gen, first_line_boxes);
}

/// Relayouts: whether the content layout of `b` was kept (it or an
/// ancestor's).
fn layoutKept(b: *const Box, gen: u32) bool {
    var x: ?*const Box = b;
    while (x) |a| : (x = a.parent) if (a.clean_gen == gen) return true;
    return false;
}

/// Enters the sources of the ::first-line fragments below `b`.
fn firstLineSources(arena: Allocator, b: *Box, res: *LayoutResult) !void {
    if (b.ifc) |ifc| for (ifc.fragments) |f| {
        if (f.style == null) continue;
        const fs = fragmentSource(f.box) orelse continue;
        if (res.first_line_sources.len == 0) {
            res.first_line_sources = try arena.alloc(bool, fs.document.next_id);
            @memset(res.first_line_sources, false);
        }
        if (fs.id < res.first_line_sources.len) res.first_line_sources[fs.id] = true;
    };
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) try firstLineSources(arena, ch, res);
    if (b.marker) |m| try firstLineSources(arena, m, res);
}

/// Checks a layout's index (boxes, source_heads, first_line_sources)
/// against one built from its box tree, for the nodes in the document.
/// Returns the number of differences (printed).
pub fn checkIndex(gpa: Allocator, doc: *dom.Document, res: *const LayoutResult) !usize {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const Expect = struct {
        boxes: std.AutoHashMapUnmanaged(*Node, *Box) = .empty,
        sources: std.AutoHashMapUnmanaged(*Node, std.ArrayList(*Box)) = .empty,
        first_line: std.AutoHashMapUnmanaged(*Node, void) = .empty,
        fn walk(e: *@This(), al: Allocator, b: *Box, inherited: ?*Node, first_line_in: bool) !void {
            var source = inherited;
            if (b.node) |n| {
                if (!b.anonymous and b.kind != .marker) {
                    const gop = try e.boxes.getOrPut(al, n);
                    if (!gop.found_existing) gop.value_ptr.* = b;
                }
                if (n.isElement()) {
                    source = n;
                } else if (n.parent) |p| if (p.isElement()) {
                    source = p;
                };
            }
            if (source) |src| {
                const gop = try e.sources.getOrPut(al, src);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(al, b);
            }
            const first_line = first_line_in or b.first_line_style != null;
            if (first_line) if (b.ifc) |ifc| for (ifc.fragments) |f| {
                if (f.style == null) continue;
                const fs = fragmentSource(f.box) orelse continue;
                try e.first_line.put(al, fs, {});
            };
            var c = b.first_child;
            while (c) |ch| : (c = ch.next_sibling) try e.walk(al, ch, source, first_line);
            if (b.marker) |m| try e.walk(al, m, source, first_line);
        }
    };
    var e: Expect = .{};
    if (res.root) |r| try e.walk(a, r, null, false);
    var diffs: usize = 0;
    const root = doc.root();
    var it: ?*Node = root.first_child;
    while (it) |n| : (it = n.nextInTree(root)) {
        const want = e.boxes.get(n);
        const got = res.boxes.get(n);
        if (want != got) {
            diffs += 1;
            if (diffs <= 5) std.debug.print("INDEX boxes differ for node {d} ({s}): want {any} got {any}\n", .{ n.id, if (n.asElement()) |el| el.local_name else "#text", want != null, got != null });
        }
        var chain: std.ArrayList(*Box) = .empty;
        var x = res.source_heads.get(n);
        while (x) |bx| : (x = bx.next_same_source) {
            try chain.append(a, bx);
            if (chain.items.len > 1 << 20) break;
        }
        std.mem.reverse(*Box, chain.items);
        const want_chain: []const *Box = if (e.sources.get(n)) |l| l.items else &.{};
        if (!std.mem.eql(*Box, chain.items, want_chain)) {
            diffs += 1;
            if (diffs <= 5) std.debug.print("INDEX sources differ for node {d} ({s}): want {d} got {d}\n", .{ n.id, if (n.asElement()) |el| el.local_name else "#text", want_chain.len, chain.items.len });
        }
        const fl_got = n.id < res.first_line_sources.len and res.first_line_sources[n.id];
        if (fl_got != e.first_line.contains(n)) {
            diffs += 1;
            if (diffs <= 5) std.debug.print("INDEX first-line differs for node {d}\n", .{n.id});
        }
    }
    return diffs;
}

/// The style source of a box (as indexBoxes finds it).
fn fragmentSource(b: *const Box) ?*Node {
    var x: ?*const Box = b;
    while (x) |bx| : (x = bx.parent) {
        if (bx.node) |n| {
            if (n.isElement()) return n;
            if (n.parent) |p| if (p.isElement()) return p;
        }
    }
    return null;
}

/// Positions; whether shifts are left in the subtree (relayouts).
fn absolute(b: *Box, gen: ?u32, lazy: bool) bool {
    if (gen) |g| return computeAbsoluteKept(b, 0, 0, g, lazy);
    computeAbsolute(b, 0, 0);
    return false;
}

/// computeAbsolute for relayouts: below a box whose content layout was
/// kept (clean_gen), positions moved as much as the box (if at all).
/// `lazy`: they are left as they were, lagging behind by its shift
/// (Box.shift_x/y), and its ancestors note it (Box.shift_below) for
/// resolvePositions(). Returns whether shifts are left in the subtree.
fn computeAbsoluteKept(b: *Box, base_x: LU, base_y: LU, g: u32, lazy: bool) bool {
    const ox = b.abs_x;
    const oy = b.abs_y;
    setAbsolute(b, base_x, base_y);
    if (b.clean_gen == g) {
        if (b.abs_x == ox and b.abs_y == oy) return shiftsLeft(b);
        // (Inline boxes: their content is placed by the container.)
        if (lazy and b.kind != .inline_box) {
            b.shift_x += b.abs_x - ox;
            b.shift_y += b.abs_y - oy;
            b.pos_gen = g;
            // (Its marker moves with it, see resolveBelow().)
            if (b.marker) |m| {
                m.abs_x = b.abs_x + m.x;
                m.abs_y = b.abs_y + m.y;
            }
            return shiftsLeft(b);
        }
    }
    b.pos_gen = g;
    // (The children are placed anew: a shift of this box is used up.)
    b.shift_x = 0;
    b.shift_y = 0;
    const cx = if (b.kind != .inline_box) b.abs_x else base_x;
    const cy = if (b.kind != .inline_box) b.abs_y else base_y;
    var below = false;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        // (The walk is bound by loading boxes: the next one meanwhile.)
        if (ch.next_sibling) |n| prefetchBox(n);
        if (computeAbsoluteKept(ch, cx, cy, g, lazy)) below = true;
    }
    if (b.marker) |m| {
        m.abs_x = cx + m.x;
        m.abs_y = cy + m.y;
    }
    b.shift_below = below;
    return below;
}

fn shiftsLeft(b: *const Box) bool {
    return b.shift_x != 0 or b.shift_y != 0 or b.shift_below;
}

/// The absolute positions of a relayout's boxes: passes the shifts of
/// kept subtrees that moved on to their descendants (as Blink computes
/// paint offsets after layout, in pre-paint), following Box.shift_below
/// from the root. Painting and geometry queries call it first.
pub fn resolvePositions(res: *const LayoutResult) void {
    const r = res.root orelse return;
    if (!shiftsLeft(r)) return;
    const dx = r.shift_x;
    const dy = r.shift_y;
    r.shift_x = 0;
    r.shift_y = 0;
    resolveBelow(r, dx, dy);
}

/// Moves the descendants of `b` by (`dx`, `dy`) plus their ancestors'
/// shifts. (A list marker is placed from its item's position, so it moves
/// with the item.)
fn resolveBelow(b: *Box, dx: LU, dy: LU) void {
    b.shift_below = false;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.next_sibling) |n| prefetchBox(n);
        // (Out-of-flow boxes are placed anew; their subtrees follow
        // their own shifts.)
        const ix = if (ch.isOutOfFlow()) 0 else dx;
        const iy = if (ch.isOutOfFlow()) 0 else dy;
        ch.abs_x += ix;
        ch.abs_y += iy;
        if (ch.marker) |m| {
            m.abs_x += ix;
            m.abs_y += iy;
        }
        const sx = ix + ch.shift_x;
        const sy = iy + ch.shift_y;
        ch.shift_x = 0;
        ch.shift_y = 0;
        if (sx != 0 or sy != 0 or ch.shift_below) resolveBelow(ch, sx, sy);
    }
}

/// A box's absolute position during a relayout, with the shifts of its
/// ancestors (up to an out-of-flow one) not passed on yet.
fn trueAbs(b: *const Box) [2]LU {
    var x = b.abs_x;
    var y = b.abs_y;
    if (b.isOutOfFlow()) return .{ x, y };
    var p = b.parent;
    while (p) |a| : (p = a.parent) {
        x += a.shift_x;
        y += a.shift_y;
        if (a.isOutOfFlow()) break;
    }
    return .{ x, y };
}

fn prefetchBox(b: *const Box) void {
    const p: [*]const u8 = @ptrCast(b);
    inline for (0..@sizeOf(Box) / 64) |k| @prefetch(p + k * 64, .{});
}

fn setAbsolute(b: *Box, base_x: LU, base_y: LU) void {
    if (b.isOutOfFlow()) {
        b.abs_x = b.x;
        b.abs_y = b.y;
    } else if (b.kind == .inline_box or b.kind == .text) {
        b.abs_x = base_x + b.x;
        b.abs_y = base_y + b.y;
    } else {
        b.abs_x = base_x + b.x + b.rel_x;
        b.abs_y = base_y + b.y + b.rel_y;
    }
}

/// Converts relative positions to absolute ones. Every box's (x, y) is
/// relative to its "position parent": the nearest ancestor block container
/// for in-flow boxes, or the initial containing block for out-of-flow ones.
fn computeAbsolute(b: *Box, base_x: LU, base_y: LU) void {
    b.shift_x = 0;
    b.shift_y = 0;
    b.shift_below = false;
    if (b.isOutOfFlow()) {
        b.abs_x = b.x;
        b.abs_y = b.y;
    } else if (b.kind == .inline_box or b.kind == .text) {
        // Inline content is positioned by its fragments (offsets applied there).
        b.abs_x = base_x + b.x;
        b.abs_y = base_y + b.y;
    } else {
        b.abs_x = base_x + b.x + b.rel_x;
        b.abs_y = base_y + b.y + b.rel_y;
    }
    // Children of block containers / tables are relative to this box; children
    // of inline boxes are relative to the enclosing container (same base).
    const is_container = switch (b.kind) {
        .inline_box => false,
        else => true,
    };
    const cx = if (is_container) b.abs_x else base_x;
    const cy = if (is_container) b.abs_y else base_y;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) computeAbsolute(ch, cx, cy);
    if (b.marker) |m| {
        m.abs_x = cx + m.x;
        m.abs_y = cy + m.y;
    }
}

// ----------------------------------------------------------------------
// Helpers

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
fn applyIntrinsicMinWidth(ctx: *Ctx, b: *Box, content_w: LU) !LU {
    return applyIntrinsicMinMax(ctx, b, content_w, content_w);
}

fn isIntrinsicKeyword(sz: v.ComputedSize) bool {
    return sz == .min_content or sz == .max_content or sz == .fit_content;
}

fn applyIntrinsicMinMax(ctx: *Ctx, b: *Box, content_w: LU, avail: LU) !LU {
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
fn styleRatio(b: *const Box) ?f32 {
    const r = b.style.aspect_ratio.ratio orelse return null;
    if (r[0] <= 0 or r[1] <= 0) return null;
    return r[0] / r[1];
}

/// Content height from the aspect ratio for a content width.
fn ratioContentHeight(b: *const Box, content_w: LU, ratio: f32) LU {
    if (b.style.box_sizing == .border_box and !b.style.aspect_ratio.auto) {
        const bw = content_w + b.border.horizontal() + b.padding.horizontal();
        return @max(0, unit.fromPx(unit.toPx(bw) / ratio) - b.border.vertical() - b.padding.vertical());
    }
    return unit.fromPx(unit.toPx(content_w) / ratio);
}

/// Content width from the aspect ratio for a content height.
fn ratioContentWidth(b: *const Box, content_h: LU, ratio: f32) LU {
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

// ----------------------------------------------------------------------
// Block-level layout

/// Margin strut for collapsing (largest positive, most negative).
const Strut = struct {
    pos: LU = 0,
    neg: LU = 0,
    /// Quirky (UA `__qem`) positive margins are tracked separately: quirky
    /// containers ignore them at their start and end (like Blink's NGMarginStrut).
    quirky_pos: LU = 0,
    quirky_start: bool = false,

    fn add(s: *Strut, m: LU) void {
        s.append(m, false);
    }
    fn append(s: *Strut, m: LU, quirky: bool) void {
        if (s.quirky_start and quirky) return;
        if (m < 0) {
            s.neg = @min(s.neg, m);
        } else if (quirky) {
            s.quirky_pos = @max(s.quirky_pos, m);
        } else {
            s.pos = @max(s.pos, m);
        }
    }
    fn merge(s: *Strut, o: Strut) void {
        s.pos = @max(s.pos, o.pos);
        s.neg = @min(s.neg, o.neg);
        s.quirky_pos = @max(s.quirky_pos, o.quirky_pos);
    }
    fn resolve(s: Strut) LU {
        return @max(s.pos, s.quirky_pos) + s.neg;
    }
    fn resolveQuirkyContainer(s: Strut) LU {
        return s.pos + s.neg;
    }
};

/// Body and table cells ignore quirky margins in quirks mode.
fn isQuirkyContainer(ctx: *const Ctx, b: *const Box) bool {
    return ctx.quirks and (b.isTag(.body) or b.isTag(.td) or b.isTag(.th));
}

/// Result of laying out a block-level box in flow, for margin collapsing.
const FlowResult = struct {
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

fn layoutBlockLevelFlow(ctx: *Ctx, b: *Box, cb_width: LU, quirky_start: bool) Allocator.Error!FlowResult {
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
        else => {},
    }

    // Width (CSS 2.1 10.3.3).
    const s = b.style;
    var content_w: LU = undefined;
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
            else => {},
        };
    };

    return layoutBlockContentsQ(ctx, b, null, quirky_start);
}

/// Lays out a vertical writing mode root (orthogonal flow): its content is
/// laid out horizontally with the root's height (or the viewport height)
/// as the inline size, then rotated into the content box by the wrapper's
/// transform. The block size becomes the root's width.
fn layoutVerticalRoot(ctx: *Ctx, b: *Box, cb_width: LU) Allocator.Error!void {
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
        else => {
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
        else => null,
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
fn containedContentWidth(b: *const Box) ?LU {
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
                else => {},
            }
        }
    }
}

/// Lays out the children of a block container whose width is already set.
/// `forced_height`: used by table cells / stretched boxes (content height).
fn layoutBlockContents(ctx: *Ctx, b: *Box, forced_content_height: ?LU) Allocator.Error!FlowResult {
    return layoutBlockContentsQ(ctx, b, forced_content_height, false);
}

/// The inputs of a box's content layout besides its subtree.
const LayKey = struct {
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
const LayRecord = struct {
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
const FloatIO = struct {
    in: []const float_mod.Exclusion,
    in_last_top: LU,
    out: []const float_mod.Exclusion,
    out_last_top: LU,
};

/// The floats around a block's content layout (see FloatIO).
const FloatsAround = struct {
    /// The block's origin in the formatting context.
    ox: LU = 0,
    oy: LU = 0,
    /// The space and the floats in it reaching the block's content.
    space: *const float_mod.Space,
    idx: [max_floats_in]u16 = undefined,
    n: usize = 0,
    last_top: LU = std.math.minInt(LU),
    /// Floats already in the space (those placed after it are its own).
    start: usize = 0,

    const max_floats_in = 16;

    /// Float `i` relative to the block.
    fn rel(fa: *const FloatsAround, i: usize) float_mod.Exclusion {
        const e = fa.space.floats.items[fa.idx[i]];
        return .{ .box = e.box, .side = e.side, .left = e.left - fa.ox, .right = e.right - fa.ox, .top = e.top - fa.oy, .bottom = e.bottom - fa.oy };
    }

    /// Whether a record was made with these floats around.
    fn matches(fa: *const FloatsAround, io: ?*const FloatIO) bool {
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
fn floatsAround(ctx: *const Ctx, b: *const Box, sp: *const float_mod.Space) ?FloatsAround {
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

const OofEntry = struct { box: *Box, pos: StaticPosition };

const TableGeom = struct { width: LU, margin: Edges, border: Edges, padding: Edges };

/// A box's last content layouts (Box.lay; a box laid out with a few
/// inputs in turn, as for measuring and then final layouts, keeps them
/// all): `recs[cur]` is the one its subtree's geometry comes from, unless
/// `stale` (the subtree changed since); the others can still answer
/// measuring layouts.
const LayCache = struct {
    /// The records, each made when its slot is first used (up to
    /// lay_slots; an array grown in the arena would leave its smaller
    /// copies behind); the first `n` are in use.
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
    fn store(lc: *LayCache, a: Allocator, rec: LayRecord) !void {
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
fn lu32(x: LU) ?i32 {
    return std.math.cast(i32, x);
}

/// (Null: out of range; a null inside: none.)
fn optLu32(x: ?LU) ??i32 {
    const y = x orelse return @as(?i32, null);
    const z = lu32(y) orelse return null;
    return z;
}

fn optLu(x: ?i32) ?LU {
    const y = x orelse return null;
    return y;
}

fn edges32(e: Edges) ?[4]i32 {
    return .{ lu32(e.top) orelse return null, lu32(e.right) orelse return null, lu32(e.bottom) orelse return null, lu32(e.left) orelse return null };
}

/// Whether a packed length is `b` (compared without packing it).
fn optIs(a: ?i32, b: ?LU) bool {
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
    fn is(p: *const PackedKey, k: *const LayKey) bool {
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
const PackedRecord = struct {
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

    fn result(p: *const PackedRecord) FlowResult {
        return .{ .top_strut = p.top_strut.unpack(), .bottom_strut = p.bottom_strut.unpack(), .collapses_through = p.collapses_through };
    }

    fn unpack(p: *const PackedRecord) LayRecord {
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
fn layoutTableKept(ctx: *Ctx, b: *Box, cb_width: LU) Allocator.Error!void {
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
    table_mod.layoutTable(ctx, b, cb_width, null) catch |e| {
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
    for (ctx.oof_log.items[log_start..]) |ob| try oof.append(ctx.arena, .{ .box = ob, .pos = ctx.staticPosition(ob).? });
    const tg = try ctx.arena.create(TableGeom);
    tg.* = .{ .width = b.width, .margin = b.margin, .border = b.border, .padding = b.padding };
    const rec: LayRecord = .{ .key = key, .result = .{ .top_strut = .{}, .bottom_strut = .{}, .collapses_through = false }, .height = b.height, .intrinsic_content_h = b.intrinsic_content_h, .first_baseline = b.first_baseline, .last_baseline = b.last_baseline, .fieldset_border_offset = 0, .oof = oof.items, .table = tg };
    try lc.store(ctx.arena, rec);
    b.lay = lc;
}

/// Whether a box's own heights resolve against its containing block's.
fn usesCbHeight(b: *const Box) bool {
    const pc = struct {
        fn f(x: v.ComputedSize) bool {
            return x == .percent or x == .calc;
        }
    }.f;
    return pc(b.style.height) or pc(b.style.min_height) or pc(b.style.max_height);
}

/// Relayouts: `b` is a reused box holding a content layout (that a
/// layout with the same inputs keeps).
pub fn hasKeptLayout(ctx: *const Ctx, b: *const Box) bool {
    const g = ctx.reuse_gen orelse return false;
    if (b.gen == g) return false;
    const p = b.lay orelse return false;
    const lc: *const LayCache = @ptrCast(@alignCast(p));
    return lc.n > 0 and !lc.stale;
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
fn sameLayoutAtWidth(b: *const Box, rec: *const PackedRecord, key: LayKey) bool {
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
        else => return false,
    };
    return true;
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
            else => return false,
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
            else => return null,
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
        else => {},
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
        const content_h = containedContentHeight(b) orelse try multicol_mod.layoutMulticol(ctx, b, own_def_h, cb_h);
        b.intrinsic_content_h = content_h;
        var h = specifiedContentHeight(b, cb_h) orelse content_h;
        if (forced_content_height) |fh| h = @max(h, fh);
        h = minMaxConstrainHeight(b, h, cb_h);
        if (forced_def) |fd| h = fd;
        b.height = h + b.border.vertical() + b.padding.vertical();
        return marginOnly(b, quirky_start);
    }
    if (flex_mod.isFlexContainer(b) or grid_mod.isGridContainer(b)) {
        const saved_space = ctx.space;
        ctx.space = null;
        defer ctx.space = saved_space;
        ctx.next_child = null;
        var content_h = if (grid_mod.isGridContainer(b)) try grid_mod.layoutGrid(ctx, b, own_def_h, cb_h) else try flex_mod.layoutFlex(ctx, b, own_def_h, cb_h);
        if (containedContentHeight(b)) |ch| content_h = ch;
        b.intrinsic_content_h = content_h;
        var h = specifiedContentHeight(b, cb_h) orelse content_h;
        if (forced_content_height) |fh| h = @max(h, fh);
        h = minMaxConstrainHeight(b, h, cb_h);
        if (forced_def) |fd| h = fd;
        b.height = h + b.border.vertical() + b.padding.vertical();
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

    // A fieldset's rendered legend sits in the block-start border.
    var legend: ?*Box = null;
    if (b.isTag(.fieldset)) {
        legend = renderedLegend(b);
        if (legend) |lg| {
            resolveBoxModel(lg, content_w);
            const horiz = lg.border.horizontal() + lg.padding.horizontal();
            var lw: LU = undefined;
            if (specifiedContentWidth(lg, content_w)) |w| {
                lw = w;
            } else {
                const intr = try intrinsicWidths(ctx, lg);
                const avail = content_w - lg.margin.left - lg.margin.right - horiz;
                lw = @min(@max(intr.min, avail), intr.max);
            }
            lg.width = minMaxConstrainWidth(lg, lw, content_w) + horiz;
            _ = try layoutBlockContents(ctx, lg, null);
            const legend_h = lg.margin.top + lg.height + lg.margin.bottom;
            const border_top = b.border.top;
            if (legend_h > border_top) {
                lg.y = lg.margin.top;
                content_y = legend_h + b.padding.top;
                b.fieldset_border_offset = @divTrunc(legend_h - border_top, 2);
            } else {
                lg.y = @divTrunc(border_top - legend_h, 2) + lg.margin.top;
            }
            // The legend's own text-align places it (Blink ComputeLegendInlineOffset).
            lg.x = switch (lg.style.text_align) {
                .center, ._webkit_center => content_x + @divTrunc(content_w - lg.width, 2),
                .right, ._webkit_right, .end => content_x + content_w - lg.width - lg.margin.right,
                else => content_x + lg.margin.left,
            };
            lg.laid_out = true;
        }
    }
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

    var content_h: LU = 0;
    b.first_baseline = null;
    b.last_baseline = null;

    if (b.children_inline) {
        if (b.marker) |m| {
            if (b.style.list_style_position == .outside) try ctx.markers.put(ctx.arena, b, m);
        }
        const ifc = try inline_mod.layoutInline(ctx, b, content_w, content_x, content_y, collapse_top);
        b.ifc = ifc;
        const unplaced_marker: ?*Box = if (ctx.markers.fetchRemove(b)) |kv| kv.value else null;
        content_h = ifc.content_height;
        // text-box-trim: trim the first line's over edge and the last
        // line's under edge to the text-box-edge metrics.
        if (b.style.text_box_trim != .none and ifc.lines.len > 0 and !ctx.intrinsic_pass) {
            const trims = textBoxTrims(ctx, b, ifc);
            if (trims[0] != 0) {
                shiftContent(b, -trims[0]);
                content_h -= trims[0];
            }
            content_h -= trims[1];
        }
        if (unplaced_marker) |um| content_h = @max(content_h, placeMarkerWithoutLines(ctx, b, um, content_y));
        b.first_baseline = ifc.first_baseline;
        b.last_baseline = ifc.last_baseline;
        const has_lines = ifc.has_content;
        // An IFC without lines lets margins collapse through.
        result.top_strut = own_top;
        if (ifc.leading_margin) |lm| result.top_strut.add(lm);
        if (!has_lines and unplaced_marker == null and collapse_top and collapse_bottom and content_h == 0 and forced_content_height == null and b.style.min_height == .auto and (ratio_h orelse 0) == 0) {
            var through = own_top;
            through.add(b.margin.bottom);
            result.top_strut = through;
            result.bottom_strut = through;
            result.collapses_through = true;
            b.height = b.border.vertical() + b.padding.vertical();
            return result;
        }
    } else {
        var cursor: LU = 0; // relative to content top
        var strut: Strut = .{};
        var at_top = collapse_top;
        var top_strut = own_top;
        var last_child_bottom: LU = 0;
        var any_content = false;
        var child = b.first_child;
        // Marker for a list item whose first child is a block: hand it to the first IFC.
        var pending_marker: ?*Box = if (b.marker != null and b.style.list_style_position == .outside) b.marker else null;
        while (child) |c| : (child = c.next_sibling) {
            if (legend != null and c == legend.?) continue;
            if (c.isOutOfFlow()) {
                const y = cursor + (if (at_top) @as(LU, 0) else strut.resolve());
                try ctx.recordStaticPosition(c, b, content_x, content_y + y);
                continue;
            }
            if (c.isFloat()) {
                const y_rel = content_y + cursor + (if (at_top) @as(LU, 0) else strut.resolve());
                try layoutFloat(ctx, c, content_w, my_ox + content_x, my_oy + y_rel, my_ox, my_oy);
                continue;
            }
            if (pending_marker) |pm| {
                if (firstInlineContainer(c)) |ic| {
                    try ctx.markers.put(ctx.arena, ic, pm);
                    pending_marker = null;
                }
            }
            {
                // Tentative border-box position, for floats inside the child
                // (below the floats it clears).
                var tent = strut;
                tent.merge(leadingMargin(c, content_w));
                var child_y = if (at_top) content_y else content_y + cursor + tent.resolve();
                if (c.style.clear != .none) if (ctx.space.?.clearance(c.style.clear)) |cy| {
                    child_y = @max(child_y, cy - my_oy);
                };
                ctx.next_child = .{ .cb_x = my_ox + content_x, .y = my_oy + child_y };
            }
            // At the start of a quirky container (directly, or through
            // collapsing ancestors), quirky top margins are ignored.
            const child_qs = at_top and !any_content and (quirky_container or (quirky_start and collapse_top));
            const r = try layoutBlockLevelFlow(ctx, c, content_w, child_qs);
            ctx.next_child = null;
            c.laid_out = true;
            c.x = content_x + c.margin.left;
            if (r.collapses_through) {
                strut.merge(r.top_strut);
                // Position: as if it had a bottom border (CSS 2.1 8.3.1).
                c.y = content_y + cursor + (if (at_top) @as(LU, 0) else strut.resolve()) + 0;
                if (at_top) {
                    // Still collapsing with the parent's top.
                }
                c.y -= c.margin.top;
                c.y += c.margin.top;
                continue;
            }
            strut.merge(r.top_strut);
            if (at_top) {
                top_strut.merge(strut);
                strut = .{};
                at_top = false;
                c.y = content_y + cursor;
            } else {
                cursor += strut.resolve();
                strut = .{};
                c.y = content_y + cursor;
            }
            // Clearance: below the floats on the cleared side(s).
            if (c.style.clear != .none) if (ctx.space.?.clearance(c.style.clear)) |cy| {
                c.y = @max(c.y, cy - my_oy);
            };
            // A BFC root (table, overflow, ...) must not overlap floats.
            if (c.establishesBfc() and !ctx.space.?.isEmpty()) try avoidFloats(ctx, c, content_w, my_ox + content_x, my_ox, my_oy);
            // c.y is the border-box top; FlowResult struts include its own margin-top.
            cursor = c.y - content_y + c.height;
            strut = r.bottom_strut;
            any_content = true;
            last_child_bottom = cursor;
            if (b.first_baseline == null) {
                if (c.first_baseline) |fb| b.first_baseline = c.y + fb;
            }
            if (c.last_baseline) |lb| b.last_baseline = c.y + lb;
        }
        var marker_h: LU = 0;
        if (pending_marker) |pm| marker_h = placeMarkerWithoutLines(ctx, b, pm, content_y);

        if (marker_h == 0 and !any_content and at_top and collapse_bottom and forced_content_height == null and b.style.min_height == .auto and (specifiedContentHeight(b, cb_h) orelse 0) == 0 and (ratio_h orelse 0) == 0) {
            // Empty box: margins collapse through.
            var through = top_strut;
            through.merge(strut);
            through.add(b.margin.bottom);
            result.top_strut = through;
            result.bottom_strut = through;
            result.collapses_through = true;
            b.height = b.border.vertical() + b.padding.vertical();
            return result;
        }
        result.top_strut = top_strut;
        if (collapse_bottom) {
            var bottom = strut;
            bottom.append(b.margin.bottom, b.style.margin_bottom_quirk);
            result.bottom_strut = bottom;
            content_h = cursor;
        } else {
            content_h = cursor + (if (quirky_container) strut.resolveQuirkyContainer() else strut.resolve());
            var bottom: Strut = .{};
            bottom.append(b.margin.bottom, b.style.margin_bottom_quirk);
            result.bottom_strut = bottom;
        }
        if (!any_content and at_top) {
            // Margins of empty children collapsed with our top margin.
            result.top_strut = top_strut;
            result.top_strut.merge(strut);
        }
        content_h = @max(content_h, marker_h);
    }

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
            else => 0,
        };
        if (off != 0) shiftContent(b, off);
    }
    return result;
}

/// The amounts trimmed by text-box-trim at the start and end (px from
/// the line box edges to the text-box-edge metrics of the root font).
fn textBoxTrims(ctx: *Ctx, b: *Box, ifc: *const inline_mod.InlineLayout) [2]LU {
    const s = b.style;
    const f = ctx.fontFor(s);
    const first = ifc.lines[0];
    const last = ifc.lines[ifc.lines.len - 1];
    const edge = s.text_box_edge;
    const over: v.TextEdge = if (edge.auto) .text else edge.over;
    const under: v.TextEdge = if (edge.auto) .text else (edge.under orelse (if (edge.over == .text) .text else .alphabetic));
    const metricAbove = struct {
        fn get(fi: *const FontInfo, e: v.TextEdge) LU {
            return switch (e) {
                .cap => unit.fromPx(fi.raw.cap_height),
                .ex => unit.fromPx(fi.raw.x_height),
                .alphabetic => 0,
                else => fi.ascent,
            };
        }
    }.get;
    var trims: [2]LU = .{ 0, 0 };
    if (s.text_box_trim == .trim_start or s.text_box_trim == .trim_both) {
        const over_y = first.baseline - metricAbove(f, over);
        trims[0] = @max(0, over_y - first.top);
    }
    if (s.text_box_trim == .trim_end or s.text_box_trim == .trim_both) {
        const under_y = if (under == .alphabetic) last.baseline else last.baseline + f.descent;
        trims[1] = @max(0, last.top + last.height - under_y);
    }
    return trims;
}

/// Moves a block container's in-flow content down by `dy`.
fn shiftContent(b: *Box, dy: LU) void {
    if (b.ifc) |ifc| {
        for (ifc.fragments) |*f| {
            f.rect.y += dy;
            f.baseline += dy;
        }
        for (ifc.lines) |*l| {
            l.top += dy;
            l.baseline += dy;
        }
    }
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.isOutOfFlow() or ch.kind == .text or ch.kind == .inline_box) continue;
        ch.y += dy;
    }
    if (b.first_baseline) |*fb| fb.* += dy;
    if (b.last_baseline) |*lb| lb.* += dy;
}

/// Lays out a float and places it in the current exclusion space at or
/// below `y_min` (BFC coordinates), within the containing block content
/// range starting at `cb_left` (BFC) with width `cb_w`. Its position is
/// stored relative to the box whose BFC origin is (`ox`, `oy`).
pub fn layoutFloat(ctx: *Ctx, c: *Box, cb_w: LU, cb_left: LU, y_min: LU, ox: LU, oy: LU) Allocator.Error!void {
    try layoutAtomicInline(ctx, c, cb_w);
    const w = c.margin.left + c.width + c.margin.right;
    const h = c.margin.top + c.height + c.margin.bottom;
    const p = try ctx.space.?.place(ctx.arena, c, c.style.float, w, h, y_min, cb_left, cb_left + cb_w);
    c.x = p.x - ox + c.margin.left;
    c.y = p.y - oy + c.margin.top;
    c.laid_out = true;
}

/// Moves (and, for auto widths, narrows) a BFC root so that its border box
/// does not overlap floats.
fn avoidFloats(ctx: *Ctx, c: *Box, cb_w: LU, cb_left: LU, ox: LU, oy: LU) Allocator.Error!void {
    const space = ctx.space.?;
    const cb_right = cb_left + cb_w;
    var y = oy + c.y;
    var guard: usize = 0;
    while (guard < 100) : (guard += 1) {
        const o = space.opportunity(y, y + c.height, cb_left, cb_right);
        if (o.left == cb_left and o.right == cb_right) break;
        const auto_w = c.style.width == .auto and (c.kind == .block_flow or c.kind == .table);
        if (auto_w and o.width() < cb_w and o.width() > 0) {
            // Lay out again in the space beside the floats.
            _ = try layoutBlockLevelFlow(ctx, c, o.width(), false);
        }
        const need = c.width + @max(c.margin.left, 0) + @max(c.margin.right, 0);
        if (need <= o.width() or (c.style.margin_left == .auto and c.width <= o.width())) {
            const both_auto = c.style.margin_left == .auto and c.style.margin_right == .auto;
            const x = if (both_auto) o.left + @divTrunc(o.width() - c.width, 2) else o.left + c.margin.left;
            c.x = x - ox;
            // Used margins fill the containing block around the box (as
            // getComputedStyle reports them).
            c.margin.left = x - cb_left;
            c.margin.right = cb_right - (x + c.width);
            break;
        }
        y = space.nextBottom(y) orelse break;
    }
    c.y = y - oy;
}

/// Margins that collapse through the top of `c` (its own and its first
/// in-flow descendants' when nothing separates them), resolved before layout.
fn leadingMargin(c: *Box, cb_w: LU) Strut {
    var s: Strut = .{};
    var cur: *Box = c;
    var guard: usize = 0;
    while (guard < 64) : (guard += 1) {
        const mt: LU = switch (cur.style.margin_top) {
            .px => |p| unit.fromPx(p),
            .percent => |p| unit.fromPx(unit.toPx(cb_w) * p / 100),
            else => 0,
        };
        s.append(mt, cur.style.margin_top_quirk);
        if (cur.kind != .block_flow or cur.children_inline or cur.establishesBfc()) break;
        if (cur.style.border_top_style != .none and cur.style.border_top_width > 0) break;
        switch (cur.style.padding_top) {
            .px => |p| if (p != 0) break,
            .percent => |p| if (p != 0) break,
            else => {},
        }
        var ch = cur.first_child;
        while (ch) |x| : (ch = x.next_sibling) {
            if (!x.isOutOfFlow() and !x.isFloat()) break;
        }
        cur = ch orelse break;
    }
    return s;
}

/// A list item without line boxes: its outside marker sits at the content
/// top, and the item is at least as tall as the marker's line (Blink
/// PositionListMarkerWithoutLineBoxes). Returns the marker's block size.
fn placeMarkerWithoutLines(ctx: *Ctx, b: *Box, m: *Box, content_y: LU) LU {
    const f = ctx.fontFor(m.style);
    const lh = inline_mod.lineHeightLU(f, m.style);
    m.x = b.border.left + b.padding.left + m.margin.left;
    m.y = content_y;
    m.laid_out = true;
    return lh;
}

/// The first legend child of a fieldset (if not floated or positioned).
fn renderedLegend(fieldset: *Box) ?*Box {
    var c = fieldset.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.isTag(.legend) and !ch.isOutOfFlow() and ch.style.float == .none) return ch;
    }
    return null;
}

fn firstInlineContainer(b: *Box) ?*Box {
    if (b.kind != .block_flow) return null;
    if (b.children_inline) return b;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.isOutOfFlow()) continue;
        return firstInlineContainer(ch);
    }
    return null;
}

/// Lays out a table cell (or other block container) whose width is already set.
/// Lays out a multi-column container's content as one column (normal flow).
pub fn layoutMulticolFlow(ctx: *Ctx, b: *Box) !void {
    const saved = ctx.multicol_inner;
    ctx.multicol_inner = b;
    defer ctx.multicol_inner = saved;
    _ = try layoutBlockContents(ctx, b, null);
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

// ----------------------------------------------------------------------
// List markers

/// Size of an image marker: the image's natural size, or a square of half
/// the ascent for images without one (gradients) — Blink's default.
fn markerImageSize(ctx: *Ctx, m: *Box) ?[2]LU {
    const img = (m.ext().marker_image orelse return null).resolved();
    const f = ctx.fontFor(m.style);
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

fn layoutMarker(ctx: *Ctx, m: *Box, li: *Box) !void {
    const li_style = li.style;
    const f = ctx.fontFor(m.style);
    if (markerImageSize(ctx, m)) |sz| {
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
    const f = ctx.fontFor(m.style);
    if (markerImageSize(ctx, m)) |sz| {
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
        else => {
            // inline-block: shrink-to-fit width.
            const horiz = b.border.horizontal() + b.padding.horizontal();
            var content_w: LU = undefined;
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
        else => return b.height,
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
                if (box_mod.objectIsImage(e)) if (images) |ib| if (ib.naturalSize(ib.ptr, e.getAttribute("data").?)) |sz| {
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
            else => false,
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

// ----------------------------------------------------------------------
// Intrinsic sizes

pub const Intrinsic = struct { min: LU, max: LU };

/// Min/max-content widths of a box's content box.
const IntrinsicKey = struct { box: *Box, multicol: bool, cb_height: ?LU, forced: ?LU };

/// A box's intrinsic widths by the other inputs (Box.imemo), in 32-bit
/// units as Blink's LayoutUnit (widths or inputs beyond them are not
/// kept).
const IntrinsicMemo = struct {
    keys: [3]Packed = undefined,
    /// Min- and max-content widths.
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
        else => {},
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
    var inner: Intrinsic = undefined;
    if (b.kind == .table) {
        inner = try table_mod.intrinsicWidths(ctx, b);
        // Table intrinsic widths already include borders.
        return .{ .min = inner.min + ml + mr, .max = inner.max + ml + mr };
    }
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
            else => f.rect.x + f.rect.w,
        };
        w = @max(w, right - content_x);
    }
    return w;
}

// ----------------------------------------------------------------------
// Out-of-flow positioning (absolute / fixed against the initial containing block)

/// The box establishing the containing block of an out-of-flow box (null:
/// the initial containing block / viewport).
fn containingBlockOf(b: *Box) ?*Box {
    var p = b.parent;
    while (p) |a| : (p = a.parent) {
        const s = a.style;
        const establishes_fixed = s.hasTransform() or s.rare.filter.len > 0 or s.rare.backdrop_filter.len > 0 or s.contain.paint or s.contain.layout or s.rare.perspective != null;
        if (b.style.position == .fixed) {
            if (establishes_fixed and a.parent != null) return a;
            continue;
        }
        if (s.position != .static or establishes_fixed) return a;
    }
    return null;
}

const CbRect = struct { x: LU, y: LU, w: LU, h: LU };

/// Padding box of the containing block in absolute coordinates.
fn containingRect(ctx: *Ctx, cb: ?*Box) CbRect {
    const a = cb orelse return .{ .x = 0, .y = 0, .w = ctx.viewport_w, .h = ctx.viewport_h };
    if (a.kind == .inline_box) {
        // The bounding box of the inline's first and last fragments.
        if (geometryContainer(a)) |container| if (container.ifc) |ifc| {
            var first: ?inline_mod.Fragment = null;
            var last: ?inline_mod.Fragment = null;
            for (ifc.fragments) |f| {
                if (f.box != a or f.kind != .inline_box) continue;
                if (first == null) first = f;
                last = f;
            }
            if (first) |f0| {
                const l = last.?;
                const ca = trueAbs(container);
                const x0 = ca[0] + f0.rect.x + a.border.left;
                const y0 = ca[1] + f0.rect.y + a.border.top;
                const x1 = ca[0] + l.rect.x + l.rect.w - a.border.right;
                const y1 = ca[1] + l.rect.y + l.rect.h - a.border.bottom;
                return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
            }
        };
        const aa = trueAbs(a);
        return .{ .x = aa[0], .y = aa[1], .w = 0, .h = 0 };
    }
    const aa = trueAbs(a);
    return .{ .x = aa[0] + a.border.left, .y = aa[1] + a.border.top, .w = a.width - a.border.horizontal(), .h = a.height - a.border.vertical() };
}

fn geometryContainer(b: *Box) ?*Box {
    var p = b.parent;
    while (p) |x| : (p = x.parent) {
        if (x.kind != .inline_box) return x;
    }
    return null;
}

/// Applies position: sticky offsets for an unscrolled viewport.
/// True if a box moved. Relayouts (gen): subtrees kept in place
/// (computeAbsoluteKept) keep their offsets.
fn applySticky(ctx: *Ctx, b: *Box, gen: ?u32) bool {
    var moved = false;
    if (b.style.position == .sticky and b.parent != null) {
        const s = b.style;
        var dy: LU = 0;
        const top = trueAbs(b)[1] - b.rel_y;
        if (resolveHeight(s.top, ctx.viewport_h)) |t| {
            if (top < t) dy = t - top;
        } else if (resolveHeight(s.bottom, ctx.viewport_h)) |bt| {
            const limit = ctx.viewport_h - bt;
            if (top + b.height > limit) dy = limit - (top + b.height);
        }
        if (dy != 0) {
            // Stay inside the parent's content box.
            const p = b.parent.?;
            const p_abs_y = trueAbs(p)[1];
            const p_top = p_abs_y + p.border.top + p.padding.top;
            const p_bottom = p_abs_y + p.height - p.border.bottom - p.padding.bottom;
            if (dy > 0) dy = @max(0, @min(dy, p_bottom - (top + b.height + b.margin.bottom)));
            if (dy < 0) dy = @min(0, @max(dy, p_top - (top - b.margin.top)));
            if (b.rel_y != dy) moved = true;
            b.rel_y = dy;
        }
    }
    if (gen) |g| if (b.clean_gen == g and b.pos_gen != g) return moved;
    if (!b.sticky_below) return moved;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (applySticky(ctx, ch, gen)) moved = true;
    }
    return moved;
}

fn positionedBottom(b: *const Box) LU {
    return if (b.isOutOfFlow() and b.laid_out and b.style.position == .absolute) b.abs_y + b.height + b.margin.bottom else 0;
}

/// The bottom of the scrollable overflow from positioned boxes.
fn scrollableBottom(b: *Box) LU {
    var m: LU = 0;
    if (b.isOutOfFlow() and b.laid_out and b.style.position == .absolute) m = b.abs_y + b.height + b.margin.bottom;
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) m = @max(m, scrollableBottom(ch));
    return m;
}

/// What an out-of-flow box's layout depends on besides its subtree...
const OofKey = struct { cbr: CbRect, sx: LU, sy: LU, area: ?[2]LU, fx: f32, fy: f32, style: *const ComputedStyle, vw: LU, vh: LU };

/// ... and what it produced (Box.Extra.oof_memo).
const OofMemo = struct {
    key: OofKey,
    x: LU,
    y: LU,
    width: LU,
    height: LU,
    margin: Edges,
    border: Edges,
    padding: Edges,
    /// The out-of-flow boxes inside it, where they were recorded.
    nested: []const OofEntry,
};

fn oofKey(ctx: *const Ctx, b: *const Box, cbr: CbRect, sp: ?StaticPosition) OofKey {
    const s = b.style;
    var k: OofKey = .{ .cbr = cbr, .sx = 0, .sy = 0, .area = null, .fx = 0, .fy = 0, .style = s, .vw = ctx.viewport_w, .vh = ctx.viewport_h };
    // (The static position counts along an axis without insets.)
    const p = sp orelse return k;
    const need_x = !s.left.isLength() and !s.right.isLength();
    const need_y = !s.top.isLength() and !s.bottom.isLength();
    if (need_x) k.sx = trueAbs(p.container)[0] + p.x;
    if (need_y) k.sy = trueAbs(p.container)[1] + p.y;
    if (need_x or need_y) {
        k.area = p.area;
        k.fx = p.fx;
        k.fy = p.fy;
    }
    return k;
}

fn layoutOutOfFlow(ctx: *Ctx, b: *Box) !void {
    const cb_box = containingBlockOf(b);
    const cbr = containingRect(ctx, cb_box);
    // Relayouts: a box kept (its subtree the same) with the same inputs
    // keeps its layout.
    const key = oofKey(ctx, b, cbr, ctx.staticPosition(b));
    if (ctx.reuse_gen) |g| if (b.gen != g and b.laid_out) if (b.extra) |e| if (e.oof_memo) |p| {
        const m: *const OofMemo = @ptrCast(@alignCast(p));
        if (std.meta.eql(m.key, key)) {
            b.x = m.x;
            b.y = m.y;
            b.width = m.width;
            b.height = m.height;
            b.margin = m.margin;
            b.border = m.border;
            b.padding = m.padding;
            b.clean_gen = g;
            for (m.nested) |ne| try ctx.setStaticPosition(ne.box, ne.pos);
            return;
        }
    };
    const log_start = ctx.oof_log.items.len;
    try layoutOutOfFlowUncached(ctx, b, cb_box, cbr);
    var nested: std.ArrayList(OofEntry) = .empty;
    for (ctx.oof_log.items[log_start..]) |ob| try nested.append(ctx.arena, .{ .box = ob, .pos = ctx.staticPosition(ob).? });
    const m = try ctx.arena.create(OofMemo);
    m.* = .{ .key = key, .x = b.x, .y = b.y, .width = b.width, .height = b.height, .margin = b.margin, .border = b.border, .padding = b.padding, .nested = nested.items };
    (try b.extMut(ctx.arena)).oof_memo = m;
}

fn layoutOutOfFlowUncached(ctx: *Ctx, b: *Box, cb_box: ?*Box, cbr: CbRect) !void {
    _ = cb_box;
    const cb_w = cbr.w;
    const cb_h = cbr.h;
    ctx.cb_height = cb_h;
    defer ctx.cb_height = null;
    resolveBoxModel(b, cb_w);
    const s = b.style;
    const horiz = b.border.horizontal() + b.padding.horizontal();
    const vert = b.border.vertical() + b.padding.vertical();
    const left: ?LU = if (s.left.isLength()) resolveLength(s.left, cb_w) else null;
    const right: ?LU = if (s.right.isLength()) resolveLength(s.right, cb_w) else null;
    const top: ?LU = if (s.top.isLength()) resolveLength(s.top, cb_h) else null;
    const bottom: ?LU = if (s.bottom.isLength()) resolveLength(s.bottom, cb_h) else null;
    const ml: LU = if (s.margin_left == .auto) 0 else b.margin.left;
    const mr: LU = if (s.margin_right == .auto) 0 else b.margin.right;
    const mt: LU = if (s.margin_top == .auto) 0 else b.margin.top;
    const mb: LU = if (s.margin_bottom == .auto) 0 else b.margin.bottom;
    // Static position relative to the containing block.
    const sp = ctx.staticPosition(b);
    const static_x: LU = if (sp) |p| trueAbs(p.container)[0] + p.x - cbr.x else 0;
    const static_y: LU = if (sp) |p| trueAbs(p.container)[1] + p.y - cbr.y else 0;

    // --- Width.
    if (b.kind == .replaced or b.kind == .control or b.kind == .table) {
        switch (b.kind) {
            .replaced => layoutReplaced(ctx, b, cb_w),
            .control => try control_mod.layoutControl(ctx, b, cb_w),
            else => try layoutTableKept(ctx, b, cb_w),
        }
    } else {
        var content_w: LU = undefined;
        if (specifiedContentWidth(b, cb_w)) |w| {
            content_w = w;
        } else if (left != null and right != null and s.width == .auto) {
            content_w = cb_w - left.? - right.? - ml - mr - horiz;
        } else {
            const used_left = left orelse (if (right == null) static_x else 0);
            const avail = cb_w - used_left - (right orelse 0) - ml - mr - horiz;
            const intr = try intrinsicWidths(ctx, b);
            content_w = switch (s.width) {
                .min_content => intr.min,
                .max_content => intr.max,
                else => @min(@max(intr.min, avail), intr.max),
            };
        }
        content_w = minMaxConstrainWidth(b, content_w, cb_w);
        content_w = try applyIntrinsicMinWidth(ctx, b, content_w);
        b.width = content_w + horiz;
    }

    // --- Horizontal position.
    var x: LU = 0;
    if (left != null and right != null) {
        const free = cb_w - left.? - right.? - b.width - ml - mr;
        if (s.margin_left == .auto and s.margin_right == .auto) {
            if (free < 0) {
                b.margin.left = 0;
                b.margin.right = free;
            } else {
                b.margin.left = @divTrunc(free, 2);
                b.margin.right = free - b.margin.left;
            }
        } else if (s.margin_left == .auto) {
            b.margin.left = free;
        } else if (s.margin_right == .auto) {
            b.margin.right = free + mr - mr;
            b.margin.right = cb_w - left.? - right.? - b.width - b.margin.left;
        } else {
            // Over-constrained: right is ignored (ltr).
            b.margin.right = cb_w - left.? - right.? - b.width - b.margin.left;
        }
        x = left.? + b.margin.left;
    } else if (left) |l| {
        if (s.margin_left == .auto) b.margin.left = 0;
        if (s.margin_right == .auto) b.margin.right = 0;
        x = l + b.margin.left;
    } else if (right) |r| {
        if (s.margin_left == .auto) b.margin.left = 0;
        if (s.margin_right == .auto) b.margin.right = 0;
        x = cb_w - r - b.margin.right - b.width;
    } else {
        if (s.margin_left == .auto) b.margin.left = 0;
        if (s.margin_right == .auto) b.margin.right = 0;
        x = static_x + b.margin.left;
        if (sp) |p| if (p.area) |ar| if (p.fx != 0) {
            const free = ar[0] - b.width - b.margin.left - b.margin.right;
            x += unit.fromPx(unit.toPx(free) * p.fx);
        };
    }

    // --- Height and contents.
    if (b.kind == .block_flow) {
        if (specifiedContentHeight(b, cb_h) == null and s.height == .auto and top != null and bottom != null) {
            const stretched = minMaxConstrainHeight(b, @max(0, cb_h - top.? - bottom.? - mt - mb - vert), cb_h);
            ctx.forced_def_height = stretched;
        }
        _ = try layoutBlockContents(ctx, b, null);
        ctx.forced_def_height = null;
    }

    // --- Vertical position.
    var y: LU = 0;
    if (top != null and bottom != null) {
        const free = cb_h - top.? - bottom.? - b.height - mt - mb;
        if (s.margin_top == .auto and s.margin_bottom == .auto) {
            b.margin.top = @divTrunc(free, 2);
            b.margin.bottom = free - b.margin.top;
        } else if (s.margin_top == .auto) {
            b.margin.top = free;
        } else if (s.margin_bottom == .auto) {
            b.margin.bottom = free;
        }
        y = top.? + b.margin.top;
    } else if (top) |t| {
        if (s.margin_top == .auto) b.margin.top = 0;
        if (s.margin_bottom == .auto) b.margin.bottom = 0;
        y = t + b.margin.top;
    } else if (bottom) |bt| {
        if (s.margin_top == .auto) b.margin.top = 0;
        if (s.margin_bottom == .auto) b.margin.bottom = 0;
        y = cb_h - bt - b.margin.bottom - b.height;
    } else {
        if (s.margin_top == .auto) b.margin.top = 0;
        if (s.margin_bottom == .auto) b.margin.bottom = 0;
        y = static_y + b.margin.top;
        if (sp) |p| if (p.area) |ar| if (p.fy != 0) {
            const free = ar[1] - b.height - b.margin.top - b.margin.bottom;
            y += unit.fromPx(unit.toPx(free) * p.fy);
        };
    }
    b.x = cbr.x + x;
    b.y = cbr.y + y;
    b.laid_out = true;
}

/// Absolute positions must be known for static positions of out-of-flow
/// boxes; compute them for the in-flow tree before laying those out.
pub fn prepareAbsolute(root: *Box) void {
    computeAbsolute(root, 0, 0);
}
