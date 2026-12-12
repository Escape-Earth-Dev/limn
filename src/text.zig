//! Interfaces the consuming project implements so layout can measure text and
//! size images. The library never rasterizes anything itself.

const std = @import("std");

pub const FontId = u32;

/// The prefix of a family name in FontQuery.families that stands for an
/// @font-face url() source: the resolved URL follows it. A backend that
/// has the font at that URL uses it; otherwise it moves on to the next name.
pub const url_family = "\x00url:";

pub const FontQuery = struct {
    /// CSS font-family list (generic families like "monospace" included;
    /// url() sources of @font-face rules as url_family names).
    families: []const []const u8,
    weight: u16,
    italic: bool,
    /// A bold weight may be synthesized when the family has no bold face
    /// (font-synthesis-weight).
    synthesize_bold: bool = true,
};

/// An OpenType feature setting (font-variant-*, font-feature-settings).
pub const Feature = struct { tag: [4]u8, value: u32 = 1 };

/// Shaping options.
pub const ShapeOptions = struct {
    /// Apply the font's kerning (font-kerning).
    kerning: bool = true,
    /// OpenType features to apply (value 0 disables a default feature).
    features: []const Feature = &.{},
};

/// Font metrics in CSS px at the requested size (unrounded).
pub const FontMetrics = struct {
    ascent: f32,
    descent: f32,
    line_gap: f32,
    x_height: f32,
    /// Cap height in px (0 if unavailable).
    cap_height: f32 = 0,
    /// OS/2 xAvgCharWidth in px (0 if unavailable).
    avg_char_width: f32,
    /// Advance width of the widest glyph in px.
    max_char_width: f32,
    /// Advance of "0" in px (for `ch` units).
    zero_width: f32,
    /// Advance of the space character in px.
    space_width: f32,
    underline_position: f32,
    underline_thickness: f32,
};

/// Where shaping writes: `advances[i]` for `text[i]` and, when given,
/// `fonts[i]`.
pub const ShapeOut = struct {
    advances: []f32,
    fonts: ?[]FontId = null,
};

pub const TextBackend = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        resolveFont: *const fn (ptr: *anyopaque, query: FontQuery) FontId,
        metrics: *const fn (ptr: *anyopaque, font: FontId, size: f32) FontMetrics,
        /// Fills `out.advances[i]` with the advance (px) of `text[i]`. Kerning
        /// between adjacent code points is added to the first of the pair.
        /// If `out.fonts` is given, also fills `fonts[i]` with the font that
        /// renders `text[i]` (`font` itself, or a fallback font when it lacks
        /// the glyph). Layout uses this so that lines with
        /// `line-height: normal` grow to fit fallback fonts, and painting
        /// passes it back in text commands.
        shape: *const fn (ptr: *anyopaque, font: FontId, size: f32, text: []const u21, out: ShapeOut, opts: ShapeOptions) void,
        /// Whether the font has an OpenType feature (e.g. "smcp"; when it
        /// lacks small capitals they are synthesized). Optional.
        hasFeature: ?*const fn (ptr: *anyopaque, font: FontId, tag: [4]u8) bool = null,
    };

    pub fn hasFeature(b: TextBackend, font: FontId, tag: [4]u8) bool {
        const f = b.vtable.hasFeature orelse return false;
        return f(b.ptr, font, tag);
    }

    pub fn resolveFont(b: TextBackend, q: FontQuery) FontId {
        return b.vtable.resolveFont(b.ptr, q);
    }
    pub fn metrics(b: TextBackend, font: FontId, size: f32) FontMetrics {
        return b.vtable.metrics(b.ptr, font, size);
    }
    pub fn shape(b: TextBackend, font: FontId, size: f32, text: []const u21, advances: []f32, fonts: ?[]FontId) void {
        b.vtable.shape(b.ptr, font, size, text, .{ .advances = advances, .fonts = fonts }, .{});
    }
    pub fn shapeWith(b: TextBackend, font: FontId, size: f32, text: []const u21, out: ShapeOut, opts: ShapeOptions) void {
        b.vtable.shape(b.ptr, font, size, text, out, opts);
    }
};

pub const ImageSize = struct { width: f32, height: f32 };

pub const ImageBackend = struct {
    ptr: *anyopaque,
    /// Returns the natural size of the image at `url` (relative to the
    /// document), or null if it is not available.
    naturalSize: *const fn (ptr: *anyopaque, url: []const u8) ?ImageSize,
};

/// A text backend whose calls are serialized, for code running on several
/// threads with a backend that is not thread-safe.
pub const LockedText = struct {
    inner: TextBackend,
    busy: std.atomic.Value(bool) = .init(false),

    pub fn backend(l: *LockedText) TextBackend {
        return .{ .ptr = l, .vtable = &vtable };
    }

    const vtable: TextBackend.VTable = .{ .resolveFont = resolveFont, .metrics = metrics, .shape = shape, .hasFeature = hasFeature };

    fn acquire(l: *LockedText) void {
        while (l.busy.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn release(l: *LockedText) void {
        l.busy.store(false, .release);
    }

    fn resolveFont(ptr: *anyopaque, q: FontQuery) FontId {
        const l: *LockedText = @ptrCast(@alignCast(ptr));
        l.acquire();
        defer l.release();
        return l.inner.resolveFont(q);
    }

    fn metrics(ptr: *anyopaque, font: FontId, size: f32) FontMetrics {
        const l: *LockedText = @ptrCast(@alignCast(ptr));
        l.acquire();
        defer l.release();
        return l.inner.metrics(font, size);
    }

    fn shape(ptr: *anyopaque, font: FontId, size: f32, t: []const u21, out: ShapeOut, opts: ShapeOptions) void {
        const l: *LockedText = @ptrCast(@alignCast(ptr));
        l.acquire();
        defer l.release();
        l.inner.vtable.shape(l.inner.ptr, font, size, t, out, opts);
    }

    fn hasFeature(ptr: *anyopaque, font: FontId, tag: [4]u8) bool {
        const l: *LockedText = @ptrCast(@alignCast(ptr));
        l.acquire();
        defer l.release();
        return l.inner.hasFeature(font, tag);
    }
};

/// An image backend whose calls are serialized (see LockedText).
pub const LockedImages = struct {
    inner: ImageBackend,
    busy: std.atomic.Value(bool) = .init(false),

    pub fn backend(l: *LockedImages) ImageBackend {
        return .{ .ptr = l, .naturalSize = naturalSize };
    }

    fn naturalSize(ptr: *anyopaque, url: []const u8) ?ImageSize {
        const l: *LockedImages = @ptrCast(@alignCast(ptr));
        while (l.busy.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
        defer l.busy.store(false, .release);
        return l.inner.naturalSize(l.inner.ptr, url);
    }
};

/// A text backend without fonts: every character is `advance` em wide
/// (for tests, and for measuring without fonts).
// house-rules: allow HR012 API for applications that measure without fonts
pub const FixedText = struct {
    advance: f32 = 0.5,

    pub fn backend(f: *FixedText) TextBackend {
        return .{ .ptr = f, .vtable = &vtable };
    }

    const vtable: TextBackend.VTable = .{ .resolveFont = resolveFont, .metrics = metrics, .shape = shape };

    fn resolveFont(_: *anyopaque, _: FontQuery) FontId {
        return 0;
    }

    fn metrics(ptr: *anyopaque, _: FontId, size: f32) FontMetrics {
        const f: *FixedText = @ptrCast(@alignCast(ptr));
        const w = f.advance * size;
        return .{ .ascent = size * 0.8, .descent = size * 0.2, .line_gap = 0, .x_height = size * 0.5, .cap_height = size * 0.7, .avg_char_width = w, .max_char_width = w, .zero_width = w, .space_width = w, .underline_position = -size * 0.1, .underline_thickness = size / 16 };
    }

    fn shape(ptr: *anyopaque, font: FontId, size: f32, t: []const u21, out: ShapeOut, _: ShapeOptions) void {
        const f: *FixedText = @ptrCast(@alignCast(ptr));
        for (t, out.advances) |cp, *a| a.* = if (cp == 0x200B or cp == 0xAD) 0 else f.advance * size;
        if (out.fonts) |fs| @memset(fs, font);
    }
};
