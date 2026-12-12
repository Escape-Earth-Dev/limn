//! Layout entry point: the layout context, results and passes (CSS 2.1 visual formatting model
//! as implemented by Blink's LayoutNG, for the features this library supports).

const std = @import("std");
const Allocator = std.mem.Allocator;
const ChunkArena = @import("../chunk_arena.zig").ChunkArena;
const dom = @import("../dom.zig");
const Node = dom.Node;
const computed = @import("../style/computed.zig");
const ComputedStyle = computed.ComputedStyle;
const cascade = @import("../style/cascade.zig");
const stylesheet = @import("../style/stylesheet.zig");
const text_mod = @import("../text.zig");
const unit = @import("unit.zig");
const LU = unit.LU;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const float_mod = @import("float.zig");

const log = std.log.scoped(.layout);
const Intrinsic = @import("sizing.zig").Intrinsic;
const IntrinsicKey = @import("sizing.zig").IntrinsicKey;
const LeftOut = @import("measure.zig").LeftOut;
const fontFeatures = @import("fonts.zig").fontFeatures;
const indexBoxes = @import("relayout.zig").indexBoxes;
const indexChanged = @import("relayout.zig").indexChanged;
const indexKept = @import("relayout.zig").indexKept;
const positionBoxes = @import("position.zig").positionBoxes;
const startReuse = @import("relayout.zig").startReuse;
const trimMeasuring = @import("measure.zig").trimMeasuring;
pub const atomicBaseline = @import("atomic.zig").atomicBaseline;
pub const checkIndex = @import("relayout.zig").checkIndex;
pub const disclosureSize = @import("atomic.zig").disclosureSize;
pub const imageSizesChanged = @import("atomic.zig").imageSizesChanged;
pub const keepInline = @import("sizing.zig").keepInline;
pub const keptInline = @import("sizing.zig").keptInline;
pub const layoutAtomicInline = @import("atomic.zig").layoutAtomicInline;
pub const layoutBlockInInline = @import("block.zig").layoutBlockInInline;
pub const layoutBlockLevel = @import("block.zig").layoutBlockLevel;
pub const layoutFloat = @import("block_flow.zig").layoutFloat;
pub const minMaxConstrainHeight = @import("sizing.zig").minMaxConstrainHeight;
pub const minMaxConstrainWidth = @import("sizing.zig").minMaxConstrainWidth;
pub const outerIntrinsic = @import("sizing.zig").outerIntrinsic;
pub const platformFontSize = @import("fonts.zig").platformFontSize;
pub const resolveHeight = @import("sizing.zig").resolveHeight;
pub const resolveInlineBoxModel = @import("sizing.zig").resolveInlineBoxModel;
pub const resolveLength = @import("sizing.zig").resolveLength;
pub const resolvePositions = @import("position.zig").resolvePositions;
pub const usedFontSize = @import("fonts.zig").usedFontSize;
pub const widthIndependentOfContents = @import("measure.zig").widthIndependentOfContents;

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

const FallbackMetrics = struct { ascent: LU, descent: LU };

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
    // zlinter-disable-next-line no_undefined - read only when last_font_style matches, which is set together with it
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
    const Scratch = struct {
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
                // zlinter-disable-next-line no_hidden_allocations - kept by the thread between layouts: outlives the caller's allocator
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

    pub fn fontFor(ctx: *Ctx, style: *const ComputedStyle) Allocator.Error!*const FontInfo {
        // (Asked for the same style over and over.)
        if (ctx.last_font_style == style) return ctx.last_font;
        const f = ctx.fontCacheGet(style) orelse blk: {
            const nf = try ctx.resolveFont(style);
            try ctx.font_cache.put(ctx.arena, style, nf);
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
                ctx.fallback_metrics.put(ctx.arena, key, fm) catch |err| log.debug("fallback metrics not cached: {t}", .{err});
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
        errdefer out.deinit(ctx.arena);
        for (style.font_family, 0..) |fam, fi| {
            var face: ?*const stylesheet.FontFace = null;
            var best: f32 = std.math.inf(f32);
            faces: for (ctx.font_faces) |*ff| {
                if (!std.ascii.eqlIgnoreCase(ff.family, fam)) continue :faces;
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
            sources: for (ff.sources) |src| {
                // url() sources: the text backend loads them when it has
                // their data (text.url_family; else it moves on).
                if (src.url) |url| {
                    try out.append(ctx.arena, try std.mem.concat(ctx.arena, u8, &.{ text_mod.url_family, url }));
                    continue :sources;
                }
                const local = src.local orelse continue :sources;
                // Full names ("Arial Bold") and PostScript names
                // ("Arial-BoldMT") select a face of a family.
                var name = local;
                var bold = false;
                var ital = false;
                if (std.mem.findScalar(u8, name, '-')) |dash| {
                    const sub = name[dash + 1 ..];
                    if (std.ascii.findIgnoreCase(sub, "bold") != null) bold = true;
                    if (std.ascii.findIgnoreCase(sub, "italic") != null or std.ascii.findIgnoreCase(sub, "oblique") != null) ital = true;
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
        // (A key that doesn't fit is not shared: the font is resolved anew.)
        var fits = true;
        for (style.font_family) |f| w.print("{s},", .{f}) catch {
            fits = false;
        };
        w.print("|{d}|{d}|{}|{}|{}", .{ style.font_size, style.fontWeight(), style.isItalic(), style.font_kerning != .none, style.font_synthesis_weight != .none }) catch {
            fits = false;
        };
        if (style.rare.font_size_adjust) |fa| w.print("|{d}{s}", .{ fa.value, @tagName(fa.metric) }) catch {
            fits = false;
        };
        w.print("|{d}|{d}", .{ @as(u8, @intFromEnum(style.font_variant_caps)), @as(u16, @bitCast(style.font_variant_numeric)) }) catch {
            fits = false;
        };
        for (style.rare.font_feature_settings) |ft| w.print("|{s}={d}", .{ &ft.tag, ft.value }) catch {
            fits = false;
        };
        const key = w.buffered();
        if (fits) if (ctx.fontByKeyGet(key)) |f| return f;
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
        if (fits) try ctx.font_by_key.put(ctx.arena, try ctx.arena.dupe(u8, key), f);
        return f;
    }

    pub fn recordStaticPosition(ctx: *Ctx, b: *Box, container: *Box, x: LU, y: LU) !void {
        if (ctx.intrinsic_pass) return;
        try ctx.setStaticPosition(b, .{ .container = container, .x = x, .y = y });
    }

    pub fn setStaticPosition(ctx: *Ctx, b: *Box, pos: StaticPosition) !void {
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

    /// Records an aligned static position (flex and grid containers:
    /// `pos.area` set).
    pub fn recordAlignedStaticPosition(ctx: *Ctx, b: *Box, pos: StaticPosition) !void {
        if (ctx.intrinsic_pass) return;
        try ctx.setStaticPosition(b, pos);
    }

    pub fn pendingMarker(ctx: *Ctx, container: *Box) ?*Box {
        const kv = ctx.markers.fetchRemove(container) orelse return null;
        return kv.value;
    }

    /// Measures a string in the given style (sum of advances, in px).
    pub fn measureText(ctx: *Ctx, style: *const ComputedStyle, s: []const u8) !f32 {
        const f = try ctx.fontFor(style);
        var cps: std.ArrayList(u21) = .empty;
        errdefer cps.deinit(ctx.arena);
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
// zlinter-disable-next-line no_global_vars - per-thread memory cache kept between layouts
threadlocal var thread_scratch: ?*Ctx.Scratch = null;

/// Ctx.temp of the layouts started on this thread (a layout started while
/// another one runs on the thread gets its own), and the memory it keeps
/// between them.
// zlinter-disable-next-line no_global_vars - per-thread memory cache kept between layouts
threadlocal var thread_temp: ?*ChunkArena = null;
// zlinter-disable-next-line no_global_vars - whether thread_temp is in use by a layout on this thread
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

    fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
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
    fn resize(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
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

    fn free(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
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
    return layoutWith(arena, .{ .doc = doc, .styles = styles, .viewport = viewport, .text = text, .images = images }, null);
}

// zlinter-disable-next-line no_global_vars - layout generations are numbered across the process (boxes of every layout carry one)
pub var next_gen = std.atomic.Value(u32).init(1);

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
pub fn relayoutDocument(arena: Allocator, in: LayoutInputs, re: Relayout) !LayoutResult {
    return layoutWith(arena, in, re);
}

/// Profiling (harness): time spent in each phase of layoutWith (0 path,
/// 1 build, 2 measuring-layout trim, 3 layout, 4 positions, 5 index),
/// summed while `dbg_timing` is set, and a hook called at each phase
/// boundary (`k`: the phase starting). Not thread-safe; off by default.
// zlinter-disable-next-line no_global_vars - profiling knob the harness sets
pub var dbg_timing = false;
// zlinter-disable-next-line no_global_vars - profiling totals the harness reads
pub var dbg_phase: [6]i96 = .{ 0, 0, 0, 0, 0, 0 };
// zlinter-disable-next-line no_global_vars no_undefined - profiling state: set by dbgPhase(_, 0) at the start of each layout, before later phases read it
var dbg_mark: std.Io.Clock.Timestamp = undefined;
// zlinter-disable-next-line no_global_vars - profiling hook the harness sets
pub var dbgPhaseHook: ?*const fn (k: usize) void = null;
fn dbgPhase(io: ?std.Io, k: usize) void {
    if (dbgPhaseHook) |h| h(k);
    if (!dbg_timing) return;
    const x = io orelse return;
    const now = std.Io.Clock.Timestamp.now(x, .awake);
    if (k > 0) dbg_phase[k - 1] += dbg_mark.durationTo(now).raw.nanoseconds;
    dbg_mark = now;
}

/// What layoutWith() lays out.
pub const LayoutInputs = struct {
    doc: *dom.Document,
    styles: *const cascade.Styles,
    viewport: Viewport,
    text: text_mod.TextBackend,
    images: ?text_mod.ImageBackend,
};

fn layoutWith(arena: Allocator, in: LayoutInputs, re: ?Relayout) !LayoutResult {
    const doc = in.doc;
    const styles = in.styles;
    const viewport = in.viewport;
    dbgPhase(viewport.io, 0);
    var bld: box_mod.Builder = .{ .arena = arena, .styles = styles, .gen = next_gen.fetchAdd(1, .monotonic) };
    // Relayouts: the changed elements and their ancestors are built anew.
    var path: std.AutoHashMapUnmanaged(*Node, void) = .empty;
    errdefer path.deinit(arena);
    const in_place = if (re) |rl| try startReuse(arena, in, rl, &bld, &path) else false;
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
    var lo: LeftOut = .{ .arena = arena };
    errdefer lo.deinit();
    var containers: std.ArrayList(*Box) = .empty;
    errdefer containers.deinit(arena);
    const trimmed = viewport.measure_containers and root != null and try trimMeasuring(&lo, in, re, &bld, &root, &containers);
    // (Its chunks go back to the system as the layout returns, but for a
    // few the thread keeps for the next one.)
    var own_temp: ChunkArena = .{ .child = std.heap.page_allocator };
    const temp: *ChunkArena = if (thread_temp_busy) &own_temp else blk: {
        const t = thread_temp orelse t: {
            // zlinter-disable-next-line no_hidden_allocations - kept by the thread between layouts: outlives the caller's allocator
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
        .text = in.text,
        .images = in.images,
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
    var result: LayoutResult = .{ .gen = bld.gen, .root = root, .boxes = .empty, .sealed = lo.sealed.items, .dropped = lo.dropped.items, .drops = lo.drops.items, .containers = containers.items, .trimmed = trimmed, .anon_styles = bld.anon_by_parent, .document_height = 0, .document_width = ctx.viewport_w, .viewport = viewport, .images = in.images, .arena = arena };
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
    try positionBoxes(&ctx, r, &bld, re, &result);
    dbgPhase(viewport.io, 5);
    if (re) |rl| if (ctx.reuse_gen != null) {
        if (in_place) try indexKept(arena, &result, rl, bld.gen) else try indexChanged(arena, r, &result, .{ .rl = rl, .visited = bld.visited.items, .styles = styles, .gen = bld.gen, .adopted = &bld.adopted });
        dbgPhase(viewport.io, 6);
        result.intrinsic_cache = ctx.intrinsic_cache;
        return result;
    };
    result.boxes = try .init(arena, doc);
    result.source_heads = try .init(arena, doc);
    var first_line_boxes: std.ArrayList(*Box) = .empty;
    errdefer first_line_boxes.deinit(arena);
    try indexBoxes(arena, r, &result, null, false, &first_line_boxes);
    result.first_line_boxes = first_line_boxes.items;
    result.intrinsic_cache = ctx.intrinsic_cache;
    return result;
}
