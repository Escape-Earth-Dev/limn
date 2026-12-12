//! Software rasterizer for the harness: renders a display list into an RGBA
//! framebuffer (used for PNG screenshots, pixel tests and the GLFW viewer).
//!
//! Drawing happens into premultiplied RGBA8 targets: the canvas itself
//! (always opaque) or an offscreen layer for opacity / blend / filter
//! groups. Shapes are anti-aliased by 4x4 supersampling (with exact
//! coverage for axis-aligned rectangles); clips are coverage masks in
//! device space; transforms are 3x3 projective matrices applied by inverse
//! mapping each device sample.

const std = @import("std");
const lib = @import("limn");
const dl = lib.paint;
const Color = lib.css.values.Color;
const v = lib.css.values;
const fonts_mod = @import("fonts.zig");
const Images = @import("images.zig").Images;
const Image = @import("images.zig").Image;

const RectF = dl.RectF;
const RRect = dl.RRect;

// The rasterizer's other parts (in raster/); what the harness uses is
// reached through this file.
pub const IRect = @import("raster/geom.zig").IRect;
pub const writePng = @import("raster/png.zig").writePng;
pub const writePngIo = @import("raster/png.zig").writePngIo;
const Mat = @import("raster/geom.zig").Mat;
const ident = @import("raster/geom.zig").ident;
const mul = @import("raster/geom.zig").mul;
const deviceBounds = @import("raster/geom.zig").deviceBounds;
const Par = @import("raster/geom.zig").Par;
const snap = @import("raster/fill.zig").snap;
const PreparedShadow = @import("raster/layers.zig").PreparedShadow;
const BandPlan = @import("raster/bands.zig").BandPlan;
const outsetRect = @import("raster/filters.zig").outsetRect;
const filterExtent = @import("raster/filters.zig").filterExtent;

pub const Canvas = struct {
    gpa: std.mem.Allocator,
    width: u32,
    height: u32,
    pixels: []u8, // RGBA8, opaque
    /// Document y coordinate of the canvas's first row (for scrolling).
    origin_y: i32 = 0,

    pub fn init(gpa: std.mem.Allocator, width: u32, height: u32, bg: Color) !Canvas {
        const pixels = try gpa.alloc(u8, @as(usize, width) * height * 4);
        var cv: Canvas = .{ .gpa = gpa, .width = width, .height = height, .pixels = pixels };
        cv.clear(bg);
        return cv;
    }

    pub fn clear(cv: *Canvas, bg: Color) void {
        fillWords(std.mem.bytesAsSlice(u32, cv.pixels), @bitCast([4]u8{ bg.r, bg.g, bg.b, 255 }));
    }

    /// init() with the clearing (and the first touch of the memory) spread
    /// over `io`'s thread pool.
    pub fn initIo(gpa: std.mem.Allocator, width: u32, height: u32, bg: Color, io: ?std.Io) !Canvas {
        const pixels = try gpa.alloc(u8, @as(usize, width) * height * 4);
        const cv: Canvas = .{ .gpa = gpa, .width = width, .height = height, .pixels = pixels };
        const Job = struct {
            px: []u8,
            row: usize,
            val: u32,
            pub fn run(j: *const @This(), lo: usize, hi: usize) void {
                fillWords(std.mem.bytesAsSlice(u32, j.px[lo * j.row .. hi * j.row]), j.val);
            }
        };
        const threads = if (io != null) std.Thread.getCpuCount() catch 1 else 1;
        const p: Par = .{ .io = io, .threads = threads };
        p.range(height, width, &Job{ .px = pixels, .row = @as(usize, width) * 4, .val = @bitCast([4]u8{ bg.r, bg.g, bg.b, 255 }) });
        return cv;
    }

    pub fn deinit(cv: *Canvas) void {
        cv.gpa.free(cv.pixels);
    }
};

extern "ntdll" fn RtlFillMemory(dest: *anyopaque, len: usize, fill: u8) callconv(.winapi) void;

// compiler-rt's memset (weak; what @memset compiles to) stores one byte at
// a time. Executables using the harness get ntdll's vectorized fill.
comptime {
    if (@import("builtin").os.tag == .windows) @export(&fastMemset, .{ .name = "memset", .linkage = .strong });
}

fn fastMemset(dest: ?[*]u8, byte: u8, len: usize) callconv(.c) ?[*]u8 {
    if (len != 0) RtlFillMemory(dest.?, len, byte);
    return dest;
}

/// Fills bytes. compiler-rt's memset (what @memset compiles to here)
/// stores one byte at a time; ntdll's is vectorized.
pub fn fillBytes(dst: []u8, val: u8) void {
    if (dst.len == 0) return;
    if (@import("builtin").os.tag == .windows) RtlFillMemory(dst.ptr, dst.len, val) else @memset(dst, val);
}

/// Fills a run of RGBA pixels with one value.
pub fn fillWords(dst: []align(1) u32, val: u32) void {
    const b: [4]u8 = @bitCast(val);
    if (b[0] == b[1] and b[1] == b[2] and b[2] == b[3]) return fillBytes(std.mem.sliceAsBytes(dst), b[0]);
    const V = @Vector(16, u32);
    const vv: V = @splat(val);
    var i: usize = 0;
    while (i + 16 <= dst.len) : (i += 16) dst[i..][0..16].* = vv;
    while (i < dst.len) : (i += 1) dst[i] = val;
}

// ----------------------------------------------------------------------
// Targets, clips and layers

/// Premultiplied RGBA8 surface.
pub const Target = struct {
    w: u32,
    h: u32,
    px: []u8,
    /// Device position of the first pixel (layers cover only the part of
    /// the canvas their content can reach).
    ox: i32 = 0,
    oy: i32 = 0,
    /// Union of the pixels drawn (layers only).
    dirty: IRect = IRect.none,
    owned: bool = false,

    pub fn rect(t: *const Target) IRect {
        return .{ .x0 = t.ox, .y0 = t.oy, .x1 = t.ox + @as(i32, @intCast(t.w)), .y1 = t.oy + @as(i32, @intCast(t.h)) };
    }

    /// Byte offset of device pixel (x, y) (which must be inside rect()).
    pub fn idx(t: *const Target, x: i32, y: i32) usize {
        return (@as(usize, @intCast(y - t.oy)) * t.w + @as(usize, @intCast(x - t.ox))) * 4;
    }
};

pub const Mask = struct {
    bounds: IRect,
    data: []u8,
    /// A clip whose coverage is 255 at every pixel of `bounds` (a rect on
    /// pixel boundaries): it has no data, and drawing is restricted to
    /// the bounds alone (Renderer.clip() is null, clipBounds() the bounds).
    solid: bool = false,

    pub fn at(m: *const Mask, x: i32, y: i32) u8 {
        if (x < m.bounds.x0 or y < m.bounds.y0 or x >= m.bounds.x1 or y >= m.bounds.y1) return 0;
        const w: usize = @intCast(m.bounds.x1 - m.bounds.x0);
        return m.data[@as(usize, @intCast(y - m.bounds.y0)) * w + @as(usize, @intCast(x - m.bounds.x0))];
    }
};

pub const Layer = struct {
    target: Target,
    opacity: f32,
    blend: v.BlendMode,
    filters: []const dl.FilterOp,
    /// Clip stack depth when the layer was pushed (clips below apply at
    /// composite time, not while drawing into the layer).
    clip_base: usize,
    masks: []const dl.MaskLayer = &.{},
    text_mask: []const dl.Command = &.{},
    /// Transform when the layer was pushed (mask geometry is local).
    matrix: Mat = ident,
};

pub const GlyphKey = struct { face: usize, glyph: c_int, size_bits: u32, sub: u8 };

pub const GlyphBitmap = struct {
    w: i32,
    h: i32,
    xoff: i32,
    yoff: i32,
    data: []u8,

    pub const empty: GlyphBitmap = .{ .w = 0, .h = 0, .xoff = 0, .yoff = 0, .data = &.{} };
};

/// Per-pixel color source for fills.
pub const Source = union(enum) {
    solid: Color,
    gradient: struct { g: *const dl.Gradient, tiling: dl.Tiling, lut: *const [lut_size]Color, lo: f32, hi: f32 },
    image: struct { img: Image, dest: RectF, tiling: ?dl.Tiling, pixelated: bool },
    /// Colors already sampled for each pixel of `area` (row-major).
    cached: struct { cols: []const Color, area: IRect },
};

/// Sampled colors of a non-tiled image draw, reused by later draws of the
/// same image whose sample coordinates are bitwise the same.
const ImageCacheEntry = struct {
    pixels: [*]const u8,
    img_w: u32,
    img_h: u32,
    dw: u32,
    dh: u32,
    pixelated: bool,
    us: []f32,
    vs: []f32,
    cols: []Color,
};

pub const image_cache_limit = 256 << 20;

const LutCacheEntry = struct {
    stops: []dl.GradientStop,
    space: @FieldType(dl.Gradient, "space"),
    hue: @FieldType(dl.Gradient, "hue"),
    lo: f32,
    hi: f32,
    lut: *[lut_size]Color,
};

pub const lut_size = 1024;

pub const Renderer = struct {
    gpa: std.mem.Allocator,
    fonts: *fonts_mod.Fonts,
    images: *Images,
    glyphs: std.AutoHashMapUnmanaged(GlyphKey, GlyphBitmap) = .empty,
    /// Skip text, text decorations and list markers (for pixel comparison
    /// against screenshots with text hidden).
    hide_text: bool = false,

    // Per-render state.
    base: Target = .{ .w = 0, .h = 0, .px = &.{} },
    layers: std.ArrayList(Layer) = .empty,
    clips: std.ArrayList(?Mask) = .empty,
    transforms: std.ArrayList(Mat) = .empty,
    /// Device bounds of each layer of the display list (in push order) and
    /// the next one to use.
    layer_bounds: []IRect = &.{},
    next_layer: usize = 0,
    /// Print the share of time per command kind after rendering.
    profile: bool = false,
    image_cache: std.ArrayList(ImageCacheEntry) = .empty,
    /// Band-parallel rendering: set on the band renderers (commands use the
    /// plan's prepared resources and shared caches are only read).
    plan: ?*const BandPlan = null,
    /// LUTs a band renderer had to build itself (freed with the band).
    band_luts: std.ArrayList(*[lut_size]Color) = .empty,
    /// Outer shadows prepared before drawing (by command index).
    prepared: []PreparedShadow = &.{},
    next_prepared: usize = 0,
    cmd_index: usize = 0,
    lut_cache: std.ArrayList(LutCacheEntry) = .empty,
    image_cache_bytes: usize = 0,
    /// pow(a / 255, 0.8) for each glyph coverage byte (gamma boost).
    gamma: [256]f32 = @splat(0),
    gamma_ready: bool = false,
    /// Large pixel loops run on this I/O implementation's thread pool
    /// (null: everything on the calling thread).
    io: ?std.Io = null,
    /// Band rendering: prepare (and draw) only what reaches these rows
    /// (and, narrower than the canvas, columns: see renderBand)...
    region: ?IRect = null,
    /// ... and the background they are drawn on.
    region_bg: [4]u8 = .{ 0, 0, 0, 0 },
    /// Keep the damage bounds of the last list drawn (see renderDamage()).
    retain_bounds: bool = false,
    bounds: []?IRect = &.{},
    threads: usize = 1,

    pub fn deinit(r: *Renderer) void {
        r.gpa.free(r.bounds);
        for (r.image_cache.items) |e| {
            r.gpa.free(e.us);
            r.gpa.free(e.vs);
            r.gpa.free(e.cols);
        }
        r.image_cache.deinit(r.gpa);
        for (r.lut_cache.items) |e| {
            r.gpa.free(e.stops);
            r.gpa.destroy(e.lut);
        }
        r.lut_cache.deinit(r.gpa);
        var it = r.glyphs.valueIterator();
        while (it.next()) |g| r.gpa.free(g.data);
        r.glyphs.deinit(r.gpa);
        r.layers.deinit(r.gpa);
        r.clips.deinit(r.gpa);
        r.transforms.deinit(r.gpa);
    }

    pub fn target(r: *Renderer) *Target {
        if (r.layers.items.len > 0) return &r.layers.items[r.layers.items.len - 1].target;
        return &r.base;
    }

    pub fn matrix(r: *Renderer) Mat {
        return r.transforms.items[r.transforms.items.len - 1];
    }

    fn clipBase(r: *Renderer) usize {
        if (r.layers.items.len > 0) return r.layers.items[r.layers.items.len - 1].clip_base;
        return 0;
    }

    /// The active clip (null: unclipped).
    fn topClip(r: *Renderer) ?*const Mask {
        if (r.clips.items.len <= r.clipBase()) return null;
        if (r.clips.items[r.clips.items.len - 1]) |*m| return m;
        return null;
    }

    /// The active clip's coverage mask (null: coverage 1 everywhere inside
    /// clipBounds(), which every drawing loop is restricted to).
    pub fn clip(r: *Renderer) ?*const Mask {
        const m = r.topClip() orelse return null;
        return if (m.solid) null else m;
    }

    pub fn clipBounds(r: *Renderer) IRect {
        const t = r.target();
        const full = t.rect();
        if (r.topClip()) |m| return m.bounds.intersect(full);
        return full;
    }

    fn setup(r: *Renderer, cv: *Canvas, list: dl.DisplayList) !void {
        r.base = .{ .w = cv.width, .h = cv.height, .px = cv.pixels };
        r.layers.clearRetainingCapacity();
        r.clips.clearRetainingCapacity();
        r.transforms.clearRetainingCapacity();
        try r.transforms.append(r.gpa, .{ 1, 0, 0, 0, 1, -@as(f32, @floatFromInt(cv.origin_y)), 0, 0, 1 });
        if (r.io != null and r.threads <= 1) r.threads = std.Thread.getCpuCount() catch 1;
        if (!r.gamma_ready) {
            for (&r.gamma, 0..) |*e, a| e.* = std.math.pow(f32, @as(f32, @floatFromInt(a)) / 255.0, 0.8);
            r.gamma_ready = true;
        }
        r.layer_bounds = try r.layerBounds(list.commands, r.matrix(), r.base.rect());
        r.next_layer = 0;
    }

    fn teardown(r: *Renderer) void {
        for (r.clips.items) |m| if (m) |mm| r.gpa.free(mm.data);
        r.clips.clearRetainingCapacity();
        for (r.layers.items) |l| r.gpa.free(l.target.px);
        r.layers.clearRetainingCapacity();
        r.gpa.free(r.layer_bounds);
        r.layer_bounds = &.{};
        for (r.prepared) |*p| if (p.cols) |*cm| cm.deinit(r.gpa);
        r.gpa.free(r.prepared);
        r.prepared = &.{};
    }

    /// Draws `list` over `cv`, which shows the list it was updated from
    /// (paint.update() reporting `damage`), with `old_bounds` the damage
    /// bounds of that list (`bounds` of the renderer that drew it with
    /// retain_bounds): only the rows the changed commands reach (before or
    /// after) are cleared to `bg` and drawn again, which gives the pixels
    /// a full render gives. False (nothing done) when that isn't known to
    /// hold: render in full.
    pub fn renderDamage(r: *Renderer, cv: *Canvas, list: dl.DisplayList, old_bounds: []const ?IRect, damage: []const dl.Damage, bg: Color) !bool {
        if (r.io == null or r.profile) return false;
        if (damage.len == 0) {
            // Unchanged.
            if (r.retain_bounds) {
                if (old_bounds.len != list.commands.len) return false;
                r.gpa.free(r.bounds);
                r.bounds = try r.gpa.dupe(?IRect, old_bounds);
            }
            return true;
        }
        // Colors only (same commands at the same places): the old bounds
        // stay right, and nothing needs drawing outside the canvas.
        const same_geometry = for (damage) |d| {
            if (!d.same_geometry or d.old_start != d.new_start) break false;
        } else old_bounds.len == list.commands.len;
        var geo_region: ?IRect = null;
        if (same_geometry) {
            var region = IRect.none;
            var known = true;
            for (damage) |d| for (old_bounds[d.old_start..d.old_end]) |b| {
                if (b) |bb| region = region.unite(bb) else known = false;
            };
            const visible = region.intersect(.{ .x0 = 0, .y0 = 0, .x1 = @intCast(cv.width), .y1 = @intCast(cv.height) });
            if (known and visible.empty()) {
                if (r.retain_bounds) {
                    r.gpa.free(r.bounds);
                    r.bounds = try r.gpa.dupe(?IRect, old_bounds);
                }
                return true;
            }
            if (known) geo_region = region;
        }
        try r.setup(cv, list);
        defer r.teardown();
        // The damage bounds of the new list (nothing prepared).
        var plan1: BandPlan = .{ .base = r.matrix() };
        defer plan1.deinit(r.gpa);
        var region = IRect.none;
        if (geo_region) |gr| region = gr else {
            r.region = IRect.none;
            const ok = try r.planBands(&plan1, list.commands);
            r.region = null;
            if (!ok) return false;
            for (damage) |d| {
                if (d.old_end > old_bounds.len or d.new_end > plan1.damage.len) return false;
                for (old_bounds[d.old_start..d.old_end]) |b| region = region.unite(b orelse return false);
                for (plan1.damage[d.new_start..d.new_end]) |b| region = region.unite(b orelse return false);
            }
        }
        const rows: IRect = .{ .x0 = @max(0, region.x0), .x1 = @min(@as(i32, @intCast(cv.width)), region.x1), .y0 = @max(0, region.y0), .y1 = @min(@as(i32, @intCast(cv.height)), region.y1) };
        if (!region.empty() and rows.y0 < rows.y1 and rows.x0 < rows.x1) {
            // The area drawn again from the background (rows of the canvas
            // here; a narrower area band by band, see renderBand).
            r.region_bg = .{ bg.r, bg.g, bg.b, 255 };
            if (rows.x0 == 0 and rows.x1 == cv.width) {
                const stride = @as(usize, cv.width) * 4;
                fillWords(std.mem.bytesAsSlice(u32, cv.pixels[@as(usize, @intCast(rows.y0)) * stride .. @as(usize, @intCast(rows.y1)) * stride]), @bitCast(r.region_bg));
            }
            r.region = rows;
            defer r.region = null;
            if (!try r.renderBands(list.commands)) return error.Unexpected;
        } else if (r.retain_bounds) {
            r.gpa.free(r.bounds);
            r.bounds = try r.gpa.dupe(?IRect, if (geo_region != null) old_bounds else plan1.damage);
        }
        return true;
    }

    /// Draws the part of `list` inside `rect` (canvas pixels) over `cv`,
    /// after clearing it to `bg`: what a full render gives there.
    pub fn renderRect(r: *Renderer, cv: *Canvas, list: dl.DisplayList, rect: IRect, bg: Color) !void {
        const rows: IRect = .{ .x0 = @max(0, rect.x0), .x1 = @min(@as(i32, @intCast(cv.width)), rect.x1), .y0 = @max(0, rect.y0), .y1 = @min(@as(i32, @intCast(cv.height)), rect.y1) };
        if (rows.empty() or rows.y0 >= rows.y1 or rows.x0 >= rows.x1) return;
        if (r.io == null) return error.NeedsThreads;
        try r.setup(cv, list);
        defer r.teardown();
        r.region_bg = .{ bg.r, bg.g, bg.b, 255 };
        if (rows.x0 == 0 and rows.x1 == cv.width) {
            const stride = @as(usize, cv.width) * 4;
            fillWords(std.mem.bytesAsSlice(u32, cv.pixels[@as(usize, @intCast(rows.y0)) * stride .. @as(usize, @intCast(rows.y1)) * stride]), @bitCast(r.region_bg));
        }
        r.region = rows;
        defer r.region = null;
        if (try r.renderBands(list.commands)) return;
        // (Lists band rendering can't do, e.g. backdrop filters: rendered in
        // full, the rect copied.)
        r.region = null;
        var full = try Canvas.initIo(r.gpa, cv.width, cv.height, bg, r.io);
        defer full.deinit();
        full.origin_y = cv.origin_y;
        r.teardown();
        try r.render(&full, list);
        try r.setup(cv, list);
        const stride = @as(usize, cv.width) * 4;
        var y: usize = @intCast(rows.y0);
        while (y < rows.y1) : (y += 1) {
            const a = y * stride + @as(usize, @intCast(rows.x0)) * 4;
            const b = y * stride + @as(usize, @intCast(rows.x1)) * 4;
            @memcpy(cv.pixels[a..b], full.pixels[a..b]);
        }
    }

    /// renderRect() for the areas `rects` (a frame's damage), merged first:
    /// rects whose rows overlap make a row, and within a row those less than
    /// 64 px apart become one rect of the row's height. Each renderRect()
    /// goes through the whole list, so hundreds of small rects (as many
    /// animated boxes) cost far more than the few rows they lie in.
    pub fn renderRects(r: *Renderer, cv: *Canvas, list: dl.DisplayList, rects: []const IRect, bg: Color) !void {
        if (rects.len <= 2) {
            for (rects) |x| try r.renderRect(cv, list, x, bg);
            return;
        }
        const sorted = try r.gpa.dupe(IRect, rects);
        defer r.gpa.free(sorted);
        const less_than = struct {
            fn y(_: void, a: IRect, b: IRect) bool {
                return a.y0 < b.y0;
            }
            fn x(_: void, a: IRect, b: IRect) bool {
                return a.x0 < b.x0;
            }
        };
        std.mem.sort(IRect, sorted, {}, less_than.y);
        const gap = 64;
        var i: usize = 0;
        while (i < sorted.len) {
            const y0 = sorted[i].y0;
            var y1 = sorted[i].y1;
            var j = i + 1;
            while (j < sorted.len and sorted[j].y0 < y1) : (j += 1) y1 = @max(y1, sorted[j].y1);
            const row = sorted[i..j];
            std.mem.sort(IRect, row, {}, less_than.x);
            var x0 = row[0].x0;
            var x1 = row[0].x1;
            boxes: for (row[1..]) |b| {
                if (b.x0 <= x1 + gap) {
                    x1 = @max(x1, b.x1);
                    continue :boxes;
                }
                try r.renderRect(cv, list, .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 }, bg);
                x0 = b.x0;
                x1 = b.x1;
            }
            try r.renderRect(cv, list, .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 }, bg);
            i = j;
        }
    }

    pub fn render(r: *Renderer, cv: *Canvas, list: dl.DisplayList) !void {
        try r.setup(cv, list);
        defer {
            for (r.clips.items) |m| if (m) |mm| r.gpa.free(mm.data);
            r.clips.clearRetainingCapacity();
            for (r.layers.items) |l| r.gpa.free(l.target.px);
            r.layers.clearRetainingCapacity();
            r.gpa.free(r.layer_bounds);
            r.layer_bounds = &.{};
            for (r.prepared) |*p| if (p.cols) |*cm| cm.deinit(r.gpa);
            r.gpa.free(r.prepared);
            r.prepared = &.{};
        }
        if (r.io != null and !r.profile) {
            if (try r.renderBands(list.commands)) return;
        }
        if (!r.hide_text and r.io != null) try r.prerasterGlyphs(list.commands, r.matrix());
        if (r.io != null) try r.prepareShadows(list.commands, r.matrix());
        if (!r.profile) {
            for (list.commands, 0..) |cmd, ci| {
                r.cmd_index = ci;
                try r.exec(cmd);
            }
            return;
        }
        // Profiling: time per command kind (CPU cycles).
        var acc = [_]u64{0} ** 32;
        var cnt = [_]u64{0} ** 32;
        for (list.commands, 0..) |cmd, ci| {
            r.cmd_index = ci;
            const t0 = rdtsc();
            try r.exec(cmd);
            const k = @intFromEnum(std.meta.activeTag(cmd));
            acc[k] += rdtsc() - t0;
            cnt[k] += 1;
        }
        var total: u64 = 0;
        for (acc) |a| total += a;
        inline for (std.meta.fields(dl.Command), 0..) |fld, k| if (cnt[k] > 0) std.debug.print("  {s:<14} n={d:<7} {d:>5.1}%\n", .{ fld.name, cnt[k], @as(f64, @floatFromInt(acc[k])) * 100 / @as(f64, @floatFromInt(@max(total, 1))) });
    }

    /// The device area each layer's content can reach (drawn content plus
    /// the spread of its filters, within the canvas), so layers are
    /// allocated at that size instead of the whole canvas. Conservative:
    /// command bounds are generous (glyphs, shadows, controls).
    fn layerBounds(r: *Renderer, cmds: []const dl.Command, base: Mat, canvas: IRect) ![]IRect {
        var n: usize = 0;
        for (cmds) |cmd| if (cmd == .push_layer) {
            n += 1;
        };
        const out = try r.gpa.alloc(IRect, n);
        errdefer r.gpa.free(out);
        var mats: std.ArrayList(Mat) = .empty;
        defer mats.deinit(r.gpa);
        try mats.append(r.gpa, base);
        const Open = struct { index: usize, acc: IRect, filters: []const dl.FilterOp };
        var open: std.ArrayList(Open) = .empty;
        defer open.deinit(r.gpa);
        var next: usize = 0;
        for (cmds) |cmd| {
            const m = mats.items[mats.items.len - 1];
            const local: ?RectF = switch (cmd) {
                .rect => |x| x.rect,
                .border => |x| x.rect,
                .shadow => |x| outsetRect(x.shape.rect, @abs(x.spread) + @abs(x.dx) + @abs(x.dy) + x.blur * 2 + 4),
                .text => |x| blk: {
                    var width: f32 = 0;
                    for (x.advances) |a| width += @abs(a);
                    const s = @max(x.size, 1);
                    break :blk outsetRect(.{ .x = x.x, .y = x.baseline - 3 * s, .w = width, .h = 5 * s }, 2 * s + x.blur * 2 + 4);
                },
                .line => |x| blk: {
                    const th = @max(x.thickness, 1);
                    break :blk RectF{ .x = x.x0 - 2 * th - 2, .y = x.y - 6 * th - 2, .w = x.x1 - x.x0 + 4 * th + 4, .h = 12 * th + 4 };
                },
                .image => |x| if (x.tiling) |t| t.area else x.rect,
                .gradient => |x| x.tiling.area,
                .video => |x| x.rect,
                .border_image => |x| x.area,
                .marker => |x| x.rect,
                .control => |x| outsetRect(x.rect, 16),
                .push_transform => |pm| {
                    try mats.append(r.gpa, mul(m, pm.m));
                    continue;
                },
                .pop_transform => {
                    if (mats.items.len > 1) _ = mats.pop();
                    continue;
                },
                .push_layer => |x| {
                    var acc = IRect.none;
                    if (x.backdrop.len > 0) if (x.backdrop_shape) |s| {
                        acc = deviceBounds(m, s.rect).outset(2);
                    };
                    try open.append(r.gpa, .{ .index = next, .acc = acc, .filters = x.filters });
                    next += 1;
                    continue;
                },
                .pop_layer => {
                    const o = open.pop() orelse continue;
                    const b = filterExtent(o.acc, o.filters, canvas).intersect(canvas);
                    out[o.index] = b;
                    if (open.items.len > 0) {
                        const top = &open.items[open.items.len - 1];
                        top.acc = top.acc.unite(b);
                    }
                    continue;
                },
                .push_clip, .pop_clip => null,
            };
            if (open.items.len == 0) continue;
            const lb = local orelse continue;
            const top = &open.items[open.items.len - 1];
            top.acc = top.acc.unite(deviceBounds(m, lb).outset(2).intersect(canvas.outset(64)));
        }
        // Unbalanced pushes: whatever was accumulated.
        while (open.pop()) |o| out[o.index] = filterExtent(o.acc, o.filters, canvas).intersect(canvas);
        return out;
    }

    pub fn exec(r: *Renderer, cmd: dl.Command) !void {
        switch (cmd) {
            .rect => |x| {
                const rr: RRect = .{ .rect = snap(x.rect), .radii = x.radii };
                try r.fill(if (rr.isRect()) .{ .rect = rr.rect } else .{ .rrect = rr }, .{ .solid = x.color });
            },
            .border => |x| try r.drawBorder(.{ .rect = snap(x.rect), .radii = x.radii }, x.sides),
            .shadow => |x| {
                if (r.plan) |p| return r.drawPreparedShadow(p, x);
                var sh = x;
                sh.shape.rect = snap(x.shape.rect);
                try r.drawShadow(sh);
            },
            .text => |x| if (!r.hide_text) {
                if (r.plan) |p| return r.drawPlannedText(p, x);
                try r.drawText(x);
            },
            .line => |x| if (!r.hide_text or x.ua_marker) try r.drawLine(x),
            .image => |x| {
                const img = r.images.get(x.url) orelse return;
                if (img.pixels == null) return;
                if (x.tiling) |t| {
                    try r.fill(.{ .rect = t.area }, .{ .image = .{ .img = img, .dest = t.tile, .tiling = t, .pixelated = x.pixelated } });
                } else {
                    const d = snap(x.rect);
                    if (r.plan) |p| {
                        if (p.images.get(@intCast(r.cmd_index))) |cc| return r.fill(.{ .rect = d }, .{ .cached = cc });
                        return r.fill(.{ .rect = d }, .{ .image = .{ .img = img, .dest = d, .tiling = null, .pixelated = x.pixelated } });
                    }
                    if (try r.imageColors(img, d, x.pixelated)) |cc| {
                        try r.fill(.{ .rect = d }, .{ .cached = cc });
                    } else try r.fill(.{ .rect = d }, .{ .image = .{ .img = img, .dest = d, .tiling = null, .pixelated = x.pixelated } });
                }
            },
            .gradient => |x| {
                const stops = x.gradient.stops;
                if (stops.len == 0) return;
                var lo = stops[0].offset;
                var hi = stops[stops.len - 1].offset;
                if (!x.gradient.repeating) {
                    lo = @min(lo, 0);
                    hi = @max(hi, 1);
                }
                if (hi - lo < 1e-6) hi = lo + 1e-6;
                const lut = try r.gradientLut(x.gradient, lo, hi);
                try r.fill(.{ .rect = x.tiling.area }, .{ .gradient = .{ .g = x.gradient, .tiling = x.tiling, .lut = lut, .lo = lo, .hi = hi } });
            },
            .video => |x| try r.fill(.{ .rect = snap(x.rect) }, .{ .solid = Color.black }),
            .border_image => |x| try r.drawBorderImage(x),
            .marker => |x| if (!r.hide_text) try r.drawMarker(x.rect, x.kind, x.color),
            .control => |x| {
                var ctl = x;
                ctl.rect = snap(x.rect);
                try r.drawControl(ctl);
            },
            .push_clip => |shape| try r.pushClip(shape),
            .pop_clip => {
                if (r.clips.pop()) |m| if (m) |mm| r.gpa.free(mm.data);
            },
            .push_transform => |t| try r.transforms.append(r.gpa, mul(r.matrix(), t.m)),
            .pop_transform => {
                if (r.transforms.items.len > 1) _ = r.transforms.pop();
            },
            .push_layer => |x| try r.pushLayer(x),
            .pop_layer => try r.popLayer(),
        }
    }

    // Methods in raster/fill.zig.
    pub const gradientLut = @import("raster/fill.zig").gradientLut;
    pub const planLut = @import("raster/fill.zig").planLut;
    pub const fillLuts = @import("raster/fill.zig").fillLuts;
    pub const imageColors = @import("raster/fill.zig").imageColors;
    pub const fill = @import("raster/fill.zig").fill;
    pub const forRows = @import("raster/fill.zig").forRows;
    pub const par = @import("raster/fill.zig").par;
    pub const sample = @import("raster/fill.zig").sample;

    // Methods in raster/layers.zig.
    pub const prepareShadows = @import("raster/layers.zig").prepareShadows;
    pub const takePrepared = @import("raster/layers.zig").takePrepared;
    pub const pushClip = @import("raster/layers.zig").pushClip;
    pub const pushLayer = @import("raster/layers.zig").pushLayer;
    pub const popLayer = @import("raster/layers.zig").popLayer;
    pub const finishLayer = @import("raster/layers.zig").finishLayer;
    pub const compositeLayer = @import("raster/layers.zig").compositeLayer;
    pub const applyTextMask = @import("raster/layers.zig").applyTextMask;
    pub const applyMasks = @import("raster/layers.zig").applyMasks;
    pub const drawShadow = @import("raster/layers.zig").drawShadow;
    pub const coverageMask = @import("raster/layers.zig").coverageMask;
    pub const blendMask = @import("raster/layers.zig").blendMask;
    pub const forRowsWeighted = @import("raster/layers.zig").forRowsWeighted;

    // Methods in raster/bands.zig.
    pub const renderBands = @import("raster/bands.zig").renderBands;
    pub const renderBand = @import("raster/bands.zig").renderBand;
    pub const planBands = @import("raster/bands.zig").planBands;
    pub const planCommands = @import("raster/bands.zig").planCommands;
    pub const runBandTasks = @import("raster/bands.zig").runBandTasks;
    pub const planCommand = @import("raster/bands.zig").planCommand;
    pub const placeGlyphs = @import("raster/bands.zig").placeGlyphs;
    pub const drawPlannedText = @import("raster/bands.zig").drawPlannedText;
    pub const drawPreparedShadow = @import("raster/bands.zig").drawPreparedShadow;
    pub const prepareLayer = @import("raster/bands.zig").prepareLayer;

    // Methods in raster/borders.zig.
    pub const drawBorderImage = @import("raster/borders.zig").drawBorderImage;
    pub const drawSlice = @import("raster/borders.zig").drawSlice;
    pub const drawBorder = @import("raster/borders.zig").drawBorder;
    pub const fillFn = @import("raster/borders.zig").fillFn;

    // Methods in raster/text.zig.
    pub const glyph = @import("raster/text.zig").glyph;
    pub const rasterGlyph = @import("raster/text.zig").rasterGlyph;
    pub const prerasterGlyphs = @import("raster/text.zig").prerasterGlyphs;
    pub const drawText = @import("raster/text.zig").drawText;
    pub const blitGlyph = @import("raster/text.zig").blitGlyph;
    pub const drawGlyphTransformed = @import("raster/text.zig").drawGlyphTransformed;
    pub const drawBlurredText = @import("raster/text.zig").drawBlurredText;
    pub const drawLine = @import("raster/text.zig").drawLine;
    pub const fillRRect = @import("raster/text.zig").fillRRect;
    pub const fillTrackPart = @import("raster/text.zig").fillTrackPart;
    pub const strokeRRect = @import("raster/text.zig").strokeRRect;
    pub const fillEllipse = @import("raster/text.zig").fillEllipse;
    pub const fillPolygon = @import("raster/text.zig").fillPolygon;
    pub const drawMarker = @import("raster/text.zig").drawMarker;
    pub const drawControl = @import("raster/text.zig").drawControl;
};

fn rdtsc() u64 {
    if (@import("builtin").cpu.arch != .x86_64) return 0;
    var lo: u32 = 0;
    var hi: u32 = 0;
    asm volatile ("rdtsc"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
    );
    return (@as(u64, hi) << 32) | lo;
}
