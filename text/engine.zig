//! A portable font engine: TrueType/OpenType fonts read with stb_truetype
//! from bytes the application provides (registered data, or a loader that
//! reads font files on demand), with metrics computed the way Chromium
//! sees them through DirectWrite, pair kerning, single substitutions and
//! per-character font fallback. It implements the layout's
//! `text.TextBackend`; renderers draw with the same faces (glyphFor(),
//! face()) so that what is measured is what is drawn.
//!
//! Which families exist, the generic families and the fallback fonts come
//! from a `Profile` (`windows.profile`: Edge on Windows), plus families the
//! application registers (addFamily()).

const std = @import("std");
const Allocator = std.mem.Allocator;
const gsub_mod = @import("gsub.zig");
const Gsub = gsub_mod.Gsub;
const c = @import("stbtt");
const lib = @import("limn");
const text = lib.text;
const Kern = @import("kern.zig").Kern;

pub const Face = struct {
    id: text.FontId = 0,
    /// The name the face's data was registered or loaded under.
    key: []const u8,
    /// Face index within a collection (.ttc).
    index: u32 = 0,
    data: []const u8,
    info: c.stbtt_fontinfo,
    upem: f32,
    ascent: f32, // font units
    descent: f32,
    line_gap: f32,
    x_height: f32,
    cap_height: f32 = 0,
    bbox_width: f32,
    underline_position: f32,
    underline_thickness: f32,
    kern: Kern = undefined,
    /// Synthetic faces share the kerning tables (and cache) of their base.
    kern_owner: ?*Face = null,
    /// GSUB single substitutions.
    gsub: Gsub = .{},
    /// Bit n set: the font has an embedded bitmap strike at n ppem.
    bitmap_strikes: u64 = 0,
    /// OS/2 usWeightClass >= 600.
    bold: bool = false,
    /// A regular face used for bold text with DirectWrite bold simulation,
    /// which widens every glyph.
    synthetic_bold: bool = false,
    /// False for synthetic variants sharing another face's data.
    owns_data: bool = true,
    /// Synthetic bold widens advances (DirectWrite simulation) or not
    /// (Skia's fake bold).
    widen: bool = true,
    /// The data came from the loader (given back to it at the end).
    loaded: bool = false,
    /// Glyph index of each BMP code point (0xFFFF: not looked up yet), in
    /// pages of 256 made when first used.
    glyph_pages: [256]?*[256]u16 = @splat(null),

    /// The glyph for `cp` (0 if none), cached for BMP code points.
    pub fn glyphIndex(fc: *Face, cp: u21) c_int {
        if (cp >= 0x10000) return c.stbtt_FindGlyphIndex(&fc.info, @intCast(cp));
        const slot = &fc.glyph_pages[cp >> 8];
        const page = slot.* orelse blk: {
            const t = std.heap.smp_allocator.create([256]u16) catch return c.stbtt_FindGlyphIndex(&fc.info, @intCast(cp));
            @memset(t, 0xFFFF);
            slot.* = t;
            break :blk t;
        };
        const e = page[cp & 0xFF];
        if (e != 0xFFFF) return e;
        const g = c.stbtt_FindGlyphIndex(&fc.info, @intCast(cp));
        if (g >= 0 and g < 0xFFFF) page[cp & 0xFF] = @intCast(g);
        return g;
    }

    /// Advance of `glyph` in px. Like Skia's DirectWrite backend, sizes with
    /// an embedded bitmap strike are measured GDI-classic (whole pixels).
    pub fn advancePx(fc: *const Face, glyph: c_int, size: f32) f32 {
        var adv: c_int = 0;
        var lsb: c_int = 0;
        c.stbtt_GetGlyphHMetrics(&fc.info, glyph, &adv, &lsb);
        const px = @as(f32, @floatFromInt(adv)) * size / fc.upem;
        if (!fc.gdiClassic(size)) return px + (if (fc.synthetic_bold and fc.widen) size / 50 else 0);
        // GDI-compatible bold simulation widens glyphs by a pixel.
        return @round(px) + @as(f32, if (fc.synthetic_bold) 1 else 0);
    }

    fn gdiClassic(fc: *const Face, size: f32) bool {
        if (fc.bitmap_strikes == 0) return false;
        const gdi_size = @round(size * 64) / 64;
        const ppem: u32 = @intFromFloat(@max(1, @trunc(gdi_size)));
        return ppem < 64 and (fc.bitmap_strikes >> @intCast(ppem)) & 1 != 0;
    }
};

/// A face of a family: the name of its data (registered or loaded) and
/// its weight and style.
pub const FaceFile = struct { file: []const u8, weight: u16 = 400, italic: bool = false, index: u32 = 0 };

pub const Family = struct {
    /// Lower-case names the family is known by.
    names: []const []const u8,
    faces: []const FaceFile,
};

pub const FallbackFile = struct {
    file: []const u8,
    index: u32 = 0,
    /// Bold variant; without one, bold text uses a simulated bold.
    bold: ?[]const u8 = null,
    /// Bold is simulated by DirectWrite (wider advances) rather than by
    /// Skia (same advances).
    dwrite_bold: bool = false,
};

/// The fonts of a platform.
pub const Profile = struct {
    families: []const Family = &.{},
    /// Maps a generic family name (lower case, e.g. "sans-serif") to a
    /// family name; other names are returned unchanged.
    generic: *const fn (name: []const u8) []const u8 = noGeneric,
    /// Tried in order for characters the primary font lacks (after
    /// script_fallback's).
    fallback_chain: []const FallbackFile = &.{},
    /// The fallback fonts for a character, in order of preference.
    script_fallback: *const fn (cp: u21) []const FallbackFile = noScriptFallback,

    fn noGeneric(name: []const u8) []const u8 {
        return name;
    }
    fn noScriptFallback(_: u21) []const FallbackFile {
        return &.{};
    }
};

/// Reads font data on demand (font files by name). The data must stay
/// valid until `free` (or the engine's end).
pub const Loader = struct {
    ptr: ?*anyopaque = null,
    load: *const fn (ptr: ?*anyopaque, name: []const u8) ?[]const u8,
    free: ?*const fn (ptr: ?*anyopaque, data: []const u8) void = null,
};

/// The family name the layout uses for a font loaded from a URL (an
/// @font-face url() source): the prefix, then the resolved URL. Register the
/// font's bytes under the URL (addFontData) or let the loader read it.
pub const url_prefix = text.url_family;

pub const FontEngine = struct {
    gpa: Allocator,
    profile: *const Profile,
    loader: ?Loader,
    faces: std.ArrayList(*Face) = .empty,
    /// Font data registered by name (not owned).
    data: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Names the loader had no data for (not asked again).
    missing: std.StringHashMapUnmanaged(void) = .empty,
    /// Families registered by the application (searched before the
    /// profile's).
    families: std.ArrayList(Family) = .empty,
    /// Owned copies of what `families` refers to.
    family_arena: std.heap.ArenaAllocator,
    /// Scratch: the face chosen for each code point while shaping.
    run_faces: std.ArrayList(*Face) = .empty,
    /// Shaped runs by the hash of their key (a run whose hash is taken
    /// by another key is shaped without the cache).
    shape_cache: std.AutoHashMapUnmanaged(u64, ShapeEntry) = .empty,

    pub fn init(gpa: Allocator, profile: *const Profile, loader: ?Loader) FontEngine {
        return .{ .gpa = gpa, .profile = profile, .loader = loader, .family_arena = .init(gpa) };
    }

    pub fn deinit(f: *FontEngine) void {
        // Glyph pages synthetic faces made after they were copied from
        // their base (while the bases still exist).
        for (f.faces.items) |fc| if (!fc.owns_data) if (fc.kern_owner) |base| {
            for (fc.glyph_pages, base.glyph_pages) |p, bp| if (p) |t| if (bp != t) std.heap.smp_allocator.destroy(t);
        };
        for (f.faces.items) |fc| {
            if (fc.owns_data) {
                for (fc.glyph_pages) |p| if (p) |t| std.heap.smp_allocator.destroy(t);
                fc.kern.deinit(f.gpa);
                fc.gsub.deinit(f.gpa);
                if (fc.loaded) if (f.loader) |l| if (l.free) |free| free(l.ptr, fc.data);
                f.gpa.free(fc.key);
            }
            f.gpa.destroy(fc);
        }
        f.faces.deinit(f.gpa);
        f.run_faces.deinit(f.gpa);
        var sit = f.shape_cache.valueIterator();
        while (sit.next()) |e| {
            f.gpa.free(e.features);
            f.gpa.free(e.data[0 .. 3 * @as(usize, e.len)]);
        }
        f.shape_cache.deinit(f.gpa);
        f.data.deinit(f.gpa);
        f.missing.deinit(f.gpa);
        f.families.deinit(f.gpa);
        f.family_arena.deinit();
    }

    /// Registers font data under a name (a file name a family refers to, or
    /// the URL of an @font-face source). The bytes are not copied: they must
    /// outlive the engine.
    pub fn addFontData(f: *FontEngine, name: []const u8, bytes: []const u8) !void {
        const key = try f.family_arena.allocator().dupe(u8, name);
        try f.data.put(f.gpa, key, bytes);
    }

    /// Registers a family (names are matched case-insensitively), searched
    /// before the profile's families.
    pub fn addFamily(f: *FontEngine, names: []const []const u8, faces: []const FaceFile) !void {
        const a = f.family_arena.allocator();
        const ns = try a.alloc([]const u8, names.len);
        for (names, ns) |n, *o| o.* = try std.ascii.allocLowerString(a, n);
        const fs = try a.alloc(FaceFile, faces.len);
        for (faces, fs) |x, *o| o.* = .{ .file = try a.dupe(u8, x.file), .weight = x.weight, .italic = x.italic, .index = x.index };
        try f.families.append(f.gpa, .{ .names = ns, .faces = fs });
    }

    pub fn face(f: *FontEngine, id: text.FontId) *Face {
        return f.faces.items[id];
    }

    fn loadFile(f: *FontEngine, file: []const u8) ?text.FontId {
        return f.loadFace(file, 0);
    }

    fn dataFor(f: *FontEngine, name: []const u8) ?struct { bytes: []const u8, loaded: bool } {
        if (f.data.get(name)) |d| return .{ .bytes = d, .loaded = false };
        const l = f.loader orelse return null;
        if (f.missing.contains(name)) return null;
        const d = l.load(l.ptr, name) orelse {
            const key = f.family_arena.allocator().dupe(u8, name) catch return null;
            f.missing.put(f.gpa, key, {}) catch {};
            return null;
        };
        return .{ .bytes = d, .loaded = true };
    }

    fn loadFace(f: *FontEngine, file: []const u8, index: u32) ?text.FontId {
        for (f.faces.items, 0..) |fc, i| {
            if (!fc.synthetic_bold and fc.index == index and std.mem.eql(u8, fc.key, file)) return @intCast(i);
        }
        const src = f.dataFor(file) orelse return null;
        const data = src.bytes;
        const key = f.gpa.dupe(u8, file) catch return null;
        const fc = f.gpa.create(Face) catch return null;
        fc.* = .{ .id = @intCast(f.faces.items.len), .key = key, .index = index, .data = data, .loaded = src.loaded, .info = undefined, .upem = 0, .ascent = 0, .descent = 0, .line_gap = 0, .x_height = 0, .bbox_width = 0, .underline_position = 0, .underline_thickness = 0 };
        const offset = c.stbtt_GetFontOffsetForIndex(data.ptr, @intCast(index));
        if (offset < 0 or c.stbtt_InitFont(&fc.info, data.ptr, offset) == 0 or !hasTables(data, @intCast(offset))) {
            if (src.loaded) if (f.loader.?.free) |free| free(f.loader.?.ptr, data);
            f.gpa.free(key);
            f.gpa.destroy(fc);
            return null;
        }
        readMetrics(fc, @intCast(offset));
        if (findTable(data, @intCast(offset), "EBLC")) |eblc| fc.bitmap_strikes = readStrikes(data, eblc);
        const off: usize = @intCast(offset);
        const gpos: ?u32 = if (findTable(data, off, "GPOS")) |t| @intCast(t) else null;
        const kt: ?u32 = if (findTable(data, off, "kern")) |t| @intCast(t) else null;
        fc.kern = Kern.init(f.gpa, data, gpos, kt) catch .{ .data = data };
        fc.gsub = Gsub.init(f.gpa, data, findTable(data, off, "GSUB"));
        f.faces.append(f.gpa, fc) catch return null;
        return @intCast(f.faces.items.len - 1);
    }

    /// A regular face used with bold simulation.
    fn syntheticBold(f: *FontEngine, base: *Face) ?*Face {
        for (f.faces.items) |fc| {
            if (fc.synthetic_bold and fc.data.ptr == base.data.ptr and fc.index == base.index) return fc;
        }
        const fc = f.gpa.create(Face) catch return null;
        fc.* = base.*;
        fc.id = @intCast(f.faces.items.len);
        fc.synthetic_bold = true;
        fc.owns_data = false;
        fc.kern_owner = base.kern_owner orelse base;
        f.faces.append(f.gpa, fc) catch return null;
        return fc;
    }

    fn fallbackFace(f: *FontEngine, ff: FallbackFile, bold: bool) ?*Face {
        if (bold) {
            if (ff.bold) |bf| if (f.loadFace(bf, ff.index)) |id| return f.faces.items[id];
        }
        const id = f.loadFace(ff.file, ff.index) orelse return null;
        const fc = f.faces.items[id];
        return if (bold and !fc.bold and ff.dwrite_bold) f.syntheticBold(fc) else fc;
    }

    /// The system fallback font for `cp` (like DirectWrite's MapCharacters).
    fn systemFallback(f: *FontEngine, cp: u21, bold: bool) ?*Face {
        for (f.profile.script_fallback(cp)) |sf| {
            if (f.fallbackFace(sf, bold)) |fc| if (hasGlyph(fc, cp)) return fc;
        }
        for (f.profile.fallback_chain) |ff| {
            if (f.fallbackFace(ff, bold)) |fc| if (hasGlyph(fc, cp)) return fc;
        }
        return null;
    }

    pub fn resolve(f: *FontEngine, q: text.FontQuery) text.FontId {
        for (q.families) |name| {
            if (std.mem.startsWith(u8, name, url_prefix)) {
                if (f.urlFace(name[url_prefix.len..], q)) |id| return id;
                continue;
            }
            var buf: [64]u8 = undefined;
            if (name.len > buf.len) continue;
            const lower = f.profile.generic(std.ascii.lowerString(&buf, name));
            for (f.families.items) |fam| for (fam.names) |n| {
                if (!std.mem.eql(u8, n, lower)) continue;
                if (f.familyFace(fam, q)) |id| return id;
            };
            for (f.profile.families) |fam| for (fam.names) |n| {
                if (!std.mem.eql(u8, n, lower)) continue;
                if (f.familyFace(fam, q)) |id| return id;
            };
        }
        // Default: the profile's first family (or the application's).
        if (f.profile.families.len > 0) if (f.familyFace(f.profile.families[0], q)) |id| return id;
        if (f.families.items.len > 0) if (f.familyFace(f.families.items[0], q)) |id| return id;
        return 0;
    }

    /// The face of an @font-face url() source.
    fn urlFace(f: *FontEngine, url: []const u8, q: text.FontQuery) ?text.FontId {
        const id = f.loadFile(url) orelse return null;
        if (q.weight >= 600 and !f.faces.items[id].bold and q.synthesize_bold) {
            if (f.syntheticBold(f.faces.items[id])) |sb| {
                sb.widen = false;
                return sb.id;
            }
        }
        return id;
    }

    /// The matched face of a family; a regular face is simulated bold when
    /// a bold weight is wanted but the family has none.
    fn familyFace(f: *FontEngine, fam: Family, q: text.FontQuery) ?text.FontId {
        const ff = matchFace(fam, q.weight, q.italic) orelse return null;
        const id = f.loadFace(ff.file, ff.index) orelse return null;
        if (q.weight >= 600 and ff.weight <= 500 and q.synthesize_bold) {
            // Skia's fake bold: thicker glyphs, same advances.
            if (f.syntheticBold(f.faces.items[id])) |sb| {
                sb.widen = false;
                return sb.id;
            }
        }
        return id;
    }

    pub fn metrics(f: *FontEngine, id: text.FontId, size: f32) text.FontMetrics {
        const fc = f.faces.items[id];
        const s = size / fc.upem;
        return .{
            .ascent = fc.ascent * s,
            .descent = fc.descent * s,
            .line_gap = fc.line_gap * s,
            .x_height = fc.x_height * s,
            .cap_height = fc.cap_height * s,
            // DirectWrite doesn't report an average char width, so Chromium
            // falls back to the advance of "x".
            .avg_char_width = advanceOf(fc, 'x', size),
            .max_char_width = fc.bbox_width * s,
            .zero_width = advanceOf(fc, '0', size),
            .space_width = advanceOf(fc, ' ', size),
            .underline_position = fc.underline_position * s,
            .underline_thickness = fc.underline_thickness * s,
        };
    }

    /// The face that renders `cp` on its own (primary or a fallback) and its
    /// glyph index.
    pub fn glyphFor(f: *FontEngine, id: text.FontId, cp: u21) struct { face: *Face, glyph: c_int } {
        const fc = f.faces.items[id];
        const g = fc.glyphIndex(cp);
        if (g != 0 or cp < 0x20) return .{ .face = fc, .glyph = g };
        if (f.systemFallback(cp, fc.bold or fc.synthetic_bold)) |fb| return .{ .face = fb, .glyph = fb.glyphIndex(cp) };
        return .{ .face = fc, .glyph = 0 };
    }

    /// The glyph a display list text command draws for code point `cp`
    /// shaped with font `font` (the command's per-character font, or its
    /// primary font) and `features`.
    pub fn glyph(f: *FontEngine, font: text.FontId, cp: u21, features: []const text.Feature) struct { face: *Face, glyph: c_int } {
        const fc = f.faces.items[font];
        var g = fc.glyphIndex(cp);
        if (g == 0 and cp >= 0x20) {
            const r = f.glyphFor(font, cp);
            return .{ .face = r.face, .glyph = r.glyph };
        }
        if (features.len > 0 and g != 0) g = f.applyFeatures(fc, g, features);
        return .{ .face = fc, .glyph = g };
    }

    /// Chooses the face for each code point like Blink's HarfBuzzShaper with
    /// FontFallbackIterator: per script segment, characters the primary font
    /// lacks are shaped with the system fallback font for the first such
    /// character; whatever that font lacks moves on to the next fallback.
    fn assignFaces(f: *FontEngine, primary: *Face, cps: []const u21, faces: []*Face) void {
        const bold = primary.bold or primary.synthetic_bold;
        var i: usize = 0;
        while (i < cps.len) {
            // The segment [i, j): common characters join the current run.
            var cls: Segment = .common;
            var j = i;
            while (j < cps.len) : (j += 1) {
                const s = segmentOf(cps[j]);
                if (cls == .emoji and s != .emoji) break;
                if (s == .emoji and cls != .emoji and j > i) break;
                if (s == .common) continue;
                if (cls == .common) {
                    cls = s;
                } else if (s != cls) break;
            }
            for (i..j) |k| faces[k] = primary;
            var resolved: [16]u21 = undefined;
            var n_resolved: usize = 0;
            while (n_resolved < resolved.len) {
                // First character still needing a font (that we have not
                // already failed to find one for).
                var hint: ?u21 = null;
                outer: for (i..j) |k| {
                    if (faces[k] != primary or !needsFallback(primary, cps[k], cls)) continue;
                    for (resolved[0..n_resolved]) |r| if (r == cps[k]) continue :outer;
                    hint = cps[k];
                    break;
                }
                const h = hint orelse break;
                resolved[n_resolved] = h;
                n_resolved += 1;
                const fb = f.systemFallback(h, bold) orelse continue;
                for (i..j) |k| {
                    if (faces[k] == primary and needsFallback(primary, cps[k], cls) and hasGlyph(fb, cps[k])) faces[k] = fb;
                }
            }
            i = j;
        }
    }

    pub fn shape(f: *FontEngine, id: text.FontId, size: f32, cps: []const u21, out: []f32, out_fonts: ?[]text.FontId) void {
        f.shapeOpts(id, size, cps, out, out_fonts, .{});
    }

    /// shapeUncached() memoized: layout shapes the same runs again for
    /// intrinsic sizes, for each container-query pass and each document.
    pub fn shapeOpts(f: *FontEngine, id: text.FontId, size: f32, cps: []const u21, out: []f32, out_fonts: ?[]text.FontId, opts: text.ShapeOptions) void {
        if (cps.len == 0 or cps.len > 512) return f.shapeUncached(id, size, cps, out, out_fonts, opts);
        // The key holds the code points as u32: the padding bits of a u21
        // in memory are undefined (a store may write only 3 of its 4
        // bytes), so the bytes of `cps` can't be hashed: identical runs
        // hashed differently, missed and were added again.
        var key_buf: [512]u32 = undefined;
        const key = key_buf[0..cps.len];
        for (cps, key) |cp, *k| k.* = cp;
        const n = cps.len;
        var seed: u64 = (@as(u64, id) << 32) | @as(u32, @bitCast(size));
        if (opts.kerning) seed ^= 0x9E3779B97F4A7C15;
        if (opts.features.len > 0) seed ^= std.hash.Wyhash.hash(1, std.mem.sliceAsBytes(opts.features));
        const hash = std.hash.Wyhash.hash(seed, std.mem.sliceAsBytes(key));
        const gop = f.shape_cache.getOrPut(f.gpa, hash) catch return f.shapeUncached(id, size, cps, out, out_fonts, opts);
        if (gop.found_existing) {
            const e = gop.value_ptr;
            if (e.len == n and e.id == id and @as(u32, @bitCast(e.size)) == @as(u32, @bitCast(size)) and e.kerning == opts.kerning and
                std.mem.eql(u32, e.data[0..n], key) and std.mem.eql(u8, std.mem.sliceAsBytes(e.features), std.mem.sliceAsBytes(opts.features)))
            {
                @memcpy(out, @as([*]const f32, @ptrCast(e.data + n))[0..n]);
                if (out_fonts) |of| @memcpy(of, e.data[2 * n ..][0..n]);
                return;
            }
            return f.shapeUncached(id, size, cps, out, out_fonts, opts);
        }
        // One block: the key, the advances, the fonts.
        const data = f.gpa.alloc(u32, 3 * n) catch {
            f.shape_cache.removeByPtr(gop.key_ptr);
            return f.shapeUncached(id, size, cps, out, out_fonts, opts);
        };
        const features = f.gpa.dupe(text.Feature, opts.features) catch {
            f.gpa.free(data);
            f.shape_cache.removeByPtr(gop.key_ptr);
            return f.shapeUncached(id, size, cps, out, out_fonts, opts);
        };
        const adv: []f32 = @as([*]f32, @ptrCast(data.ptr + n))[0..n];
        const fonts = data[2 * n ..][0..n];
        f.shapeUncached(id, size, cps, adv, fonts, opts);
        @memcpy(data[0..n], key);
        @memcpy(out, adv);
        if (out_fonts) |of| @memcpy(of, fonts);
        gop.value_ptr.* = .{ .id = id, .size = size, .kerning = opts.kerning, .len = @intCast(n), .features = features, .data = data.ptr };
    }

    pub fn shapeUncached(f: *FontEngine, id: text.FontId, size: f32, cps: []const u21, out: []f32, out_fonts: ?[]text.FontId, opts: text.ShapeOptions) void {
        f.run_faces.resize(f.gpa, cps.len) catch return;
        const faces = f.run_faces.items;
        f.assignFaces(f.faces.items[id], cps, faces);
        var prev_face: ?*Face = null;
        var prev_glyph: c_int = 0;
        for (cps, 0..) |cp, i| {
            var gf: struct { face: *Face, glyph: c_int } = .{ .face = faces[i], .glyph = faces[i].glyphIndex(cp) };
            if (opts.features.len > 0 and gf.glyph != 0) gf.glyph = f.applyFeatures(gf.face, gf.glyph, opts.features);
            if (out_fonts) |of| of[i] = gf.face.id;
            out[i] = gf.face.advancePx(gf.glyph, size);
            if (cp == 0xA0) {
                // No-break space has the width of a space.
                out[i] = advanceOf(gf.face, ' ', size);
            }
            if (opts.kerning and i > 0 and prev_face == gf.face and gf.glyph != 0 and prev_glyph != 0) {
                const kf = gf.face.kern_owner orelse gf.face;
                const k = kf.kern.get(f.gpa, @intCast(prev_glyph), @intCast(gf.glyph));
                out[i - 1] += @as(f32, @floatFromInt(k)) * size / gf.face.upem;
            }
            prev_face = gf.face;
            prev_glyph = gf.glyph;
        }
    }

    /// Applies the single substitutions of the enabled features to a glyph.
    pub fn applyFeatures(f: *FontEngine, fc: *Face, glyph_index: c_int, features: []const text.Feature) c_int {
        const owner = fc.kern_owner orelse fc;
        var g: u16 = @intCast(glyph_index);
        for (features) |ft| {
            if (ft.value == 0) continue;
            g = owner.gsub.substitute(f.gpa, gsub_mod.tagOf(&ft.tag), g);
        }
        return g;
    }

    pub fn backend(f: *FontEngine) text.TextBackend {
        return .{ .ptr = f, .vtable = &vtable };
    }

    const vtable: text.TextBackend.VTable = .{
        .resolveFont = vResolve,
        .metrics = vMetrics,
        .shape = vShape,
        .hasFeature = vHasFeature,
    };

    fn vHasFeature(ptr: *anyopaque, id: text.FontId, tag: [4]u8) bool {
        const f: *FontEngine = @ptrCast(@alignCast(ptr));
        const fc = f.faces.items[id];
        const owner = fc.kern_owner orelse fc;
        return owner.gsub.hasFeature(gsub_mod.tagOf(&tag));
    }

    fn vResolve(ptr: *anyopaque, q: text.FontQuery) text.FontId {
        const f: *FontEngine = @ptrCast(@alignCast(ptr));
        return f.resolve(q);
    }
    fn vMetrics(ptr: *anyopaque, id: text.FontId, size: f32) text.FontMetrics {
        const f: *FontEngine = @ptrCast(@alignCast(ptr));
        return f.metrics(id, size);
    }
    fn vShape(ptr: *anyopaque, id: text.FontId, size: f32, cps: []const u21, out: []f32, out_fonts: ?[]text.FontId, opts: text.ShapeOptions) void {
        const f: *FontEngine = @ptrCast(@alignCast(ptr));
        f.shapeOpts(id, size, cps, out, out_fonts, opts);
    }
};

/// CSS Fonts 4 §5.2 font-weight matching among a family's faces with the
/// right style (italic faces first when italic is wanted).
fn matchFace(fam: Family, weight: u16, italic: bool) ?FaceFile {
    var best: ?FaceFile = null;
    for ([_]bool{ italic, !italic }) |want_italic| {
        var candidates: [16]FaceFile = undefined;
        var n: usize = 0;
        for (fam.faces) |ff| if (ff.italic == want_italic and n < candidates.len) {
            candidates[n] = ff;
            n += 1;
        };
        if (n == 0) continue;
        const better = struct {
            fn f(w: u16, a: u16, b: u16) bool {
                // Is a a better match than b for desired weight w?
                const rank = struct {
                    fn r(want: u16, x: u16) i32 {
                        const wi: i32 = want;
                        const xi: i32 = x;
                        if (want >= 400 and want <= 500) {
                            if (xi >= wi and xi <= 500) return xi - wi;
                            if (xi < wi) return 1000 + (wi - xi);
                            return 2000 + (xi - wi);
                        }
                        if (want < 400) {
                            if (xi <= wi) return wi - xi;
                            return 1000 + (xi - wi);
                        }
                        if (xi >= wi) return xi - wi;
                        return 1000 + (wi - xi);
                    }
                }.r;
                return rank(w, a) < rank(w, b);
            }
        }.f;
        for (candidates[0..n]) |cand| {
            if (best == null or better(weight, cand.weight, best.?.weight)) best = cand;
        }
        return best;
    }
    return null;
}

/// Emoji=Yes characters with text presentation by default (in the
/// symbol blocks).
pub fn isTextEmoji(cp: u21) bool {
    return switch (cp) {
        0x203C, 0x2049, 0x2122, 0x2139, 0x2194...0x2199, 0x21A9...0x21AA, 0x2328, 0x23CF, 0x23ED...0x23EF, 0x23F1...0x23F2, 0x23F8...0x23FA, 0x24C2, 0x25AA...0x25AB, 0x25B6, 0x25C0, 0x25FB...0x25FC, 0x2600...0x2604, 0x260E, 0x2611, 0x2618, 0x261D, 0x2620, 0x2622...0x2623, 0x2626, 0x262A, 0x262E...0x262F, 0x2638...0x263A, 0x2640, 0x2642, 0x265F...0x2660, 0x2663, 0x2665...0x2666, 0x2668, 0x267B, 0x267E, 0x2692, 0x2694...0x2697, 0x2699, 0x269B...0x269C, 0x26A0, 0x26A7, 0x26B0...0x26B1, 0x26C8, 0x26CF, 0x26D1, 0x26D3, 0x26E9, 0x26F0...0x26F1, 0x26F4, 0x26F7...0x26F9, 0x2702, 0x2708...0x2709, 0x270C...0x270D, 0x270F, 0x2712, 0x2714, 0x2716, 0x271D, 0x2721, 0x2733...0x2734, 0x2744, 0x2747, 0x2763...0x2764, 0x27A1, 0x2934...0x2935, 0x2B05...0x2B07 => true,
        else => false,
    };
}

/// Characters with Emoji_Presentation=Yes (rendered with the color emoji
/// font by default).
pub fn isEmojiPresentation(cp: u21) bool {
    return switch (cp) {
        0x231A...0x231B, 0x23E9...0x23EC, 0x23F0, 0x23F3, 0x25FD...0x25FE, 0x2614...0x2615, 0x2648...0x2653, 0x267F, 0x2693, 0x26A1, 0x26AA...0x26AB, 0x26BD...0x26BE, 0x26C4...0x26C5, 0x26CE, 0x26D4, 0x26EA, 0x26F2...0x26F3, 0x26F5, 0x26FA, 0x26FD, 0x2705, 0x270A...0x270B, 0x2728, 0x274C, 0x274E, 0x2753...0x2755, 0x2757, 0x2795...0x2797, 0x27B0, 0x27BF, 0x2B1B...0x2B1C, 0x2B50, 0x2B55 => true,
        0x1F004, 0x1F0CF, 0x1F18E, 0x1F191...0x1F19A, 0x1F201, 0x1F21A, 0x1F22F, 0x1F232...0x1F236, 0x1F238...0x1F23A, 0x1F250...0x1F251 => true,
        0x1F300...0x1F320, 0x1F32D...0x1F335, 0x1F337...0x1F37C, 0x1F37E...0x1F393, 0x1F3A0...0x1F3CA, 0x1F3CF...0x1F3D3, 0x1F3E0...0x1F3F0, 0x1F3F4, 0x1F3F8...0x1F43E, 0x1F440, 0x1F442...0x1F4FC, 0x1F4FF...0x1F53D, 0x1F54B...0x1F54E, 0x1F550...0x1F567, 0x1F57A, 0x1F595...0x1F596, 0x1F5A4, 0x1F5FB...0x1F64F, 0x1F680...0x1F6C5, 0x1F6CC, 0x1F6D0...0x1F6D2, 0x1F6D5...0x1F6D7, 0x1F6DC...0x1F6DF, 0x1F6EB...0x1F6EC, 0x1F6F4...0x1F6FC, 0x1F7E0...0x1F7EB, 0x1F7F0, 0x1F90C...0x1F93A, 0x1F93C...0x1F945, 0x1F947...0x1F9FF, 0x1FA70...0x1FAFF => true,
        else => false,
    };
}

/// Script classes that split text into separately fallen-back runs (a
/// coarse version of Blink's RunSegmenter).
const Segment = enum { common, han, emoji, other };

fn segmentOf(cp: u21) Segment {
    if (isEmojiPresentation(cp)) return .emoji;
    return switch (cp) {
        0x200D, 0xFE0F => .emoji,
        0x1F000...0x1FAFF => if (isEmojiPresentation(cp)) .emoji else .common,
        0x1100...0x11FF, 0x2E80...0x2FDF, 0x3040...0x30FF, 0x3130...0x318F, 0x3190...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x2FFFF => .han,
        'a'...'z', 'A'...'Z', 0xC0...0x24F, 0x370...0x3FF, 0x400...0x4FF => .other,
        else => .common,
    };
}

fn hasGlyph(fc: *Face, cp: u21) bool {
    return fc.glyphIndex(cp) != 0;
}

fn needsFallback(primary: *Face, cp: u21, cls: Segment) bool {
    if (cp < 0x20 or cp == 0x200B) return false;
    // Emoji runs prefer the emoji font even if the primary has the glyph.
    if (cls == .emoji) return true;
    return !hasGlyph(primary, cp);
}

fn advanceOf(fc: *Face, cp: u21, size: f32) f32 {
    return fc.advancePx(fc.glyphIndex(cp), size);
}

/// Square EBLC bitmap strikes covering at least 4 glyphs (Skia's
/// has_bitmap_strike), as a bit set of ppem sizes.
fn readStrikes(d: []const u8, eblc: usize) u64 {
    var mask: u64 = 0;
    if (eblc + 8 > d.len) return 0;
    const n = be32(d, eblc + 4);
    for (0..n) |i| {
        const rec = eblc + 8 + i * 48;
        if (rec + 48 > d.len) break;
        const start = be16(d, rec + 40);
        const end = be16(d, rec + 42);
        const ppem_x = d[rec + 44];
        const ppem_y = d[rec + 45];
        if (ppem_x == ppem_y and ppem_x < 64 and end >= start + 3) mask |= @as(u64, 1) << @intCast(ppem_x);
    }
    return mask;
}

fn be16(d: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, d[o..][0..2], .big);
}
fn bei16(d: []const u8, o: usize) i16 {
    return std.mem.readInt(i16, d[o..][0..2], .big);
}
fn be32(d: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, d[o..][0..4], .big);
}

fn findTable(d: []const u8, font_offset: usize, tag: *const [4]u8) ?usize {
    if (font_offset + 12 > d.len) return null;
    const n = be16(d, font_offset + 4);
    for (0..n) |i| {
        const rec = font_offset + 12 + i * 16;
        if (rec + 16 > d.len) return null;
        if (std.mem.eql(u8, d[rec .. rec + 4], tag)) {
            const at = be32(d, rec + 8);
            return if (at < d.len) at else null;
        }
    }
    return null;
}

/// The tables readMetrics() needs.
fn hasTables(d: []const u8, off: usize) bool {
    const head = findTable(d, off, "head") orelse return false;
    const hhea = findTable(d, off, "hhea") orelse return false;
    return head + 54 <= d.len and hhea + 36 <= d.len;
}

/// Reads the metrics DirectWrite reports: win ascent/descent (or typo metrics
/// with USE_TYPO_METRICS), and a line gap that preserves the hhea line spacing.
fn readMetrics(fc: *Face, off: usize) void {
    const d = fc.data;
    const head = findTable(d, off, "head").?;
    fc.upem = @floatFromInt(be16(d, head + 18));
    const x_min = bei16(d, head + 36);
    const x_max = bei16(d, head + 40);
    fc.bbox_width = @floatFromInt(@as(i32, x_max) - x_min);

    const hhea = findTable(d, off, "hhea").?;
    const hh_asc: f32 = @floatFromInt(bei16(d, hhea + 4));
    const hh_desc: f32 = @floatFromInt(bei16(d, hhea + 6));
    const hh_gap: f32 = @floatFromInt(bei16(d, hhea + 8));

    fc.ascent = hh_asc;
    fc.descent = -hh_desc;
    fc.line_gap = hh_gap;
    if (findTable(d, off, "OS/2")) |os2| if (os2 + 78 <= d.len) {
        const version = be16(d, os2);
        const fs_selection = be16(d, os2 + 62);
        const typo_asc: f32 = @floatFromInt(bei16(d, os2 + 68));
        const typo_desc: f32 = @floatFromInt(bei16(d, os2 + 70));
        const typo_gap: f32 = @floatFromInt(bei16(d, os2 + 72));
        const win_asc: f32 = @floatFromInt(be16(d, os2 + 74));
        const win_desc: f32 = @floatFromInt(be16(d, os2 + 76));
        if (fs_selection & 0x80 != 0) {
            fc.ascent = typo_asc;
            fc.descent = -typo_desc;
            fc.line_gap = typo_gap;
        } else {
            fc.ascent = win_asc;
            fc.descent = win_desc;
            fc.line_gap = @max(0, (hh_asc - hh_desc + hh_gap) - (win_asc + win_desc));
        }
        if (version >= 2 and os2 + 90 <= d.len) {
            fc.x_height = @floatFromInt(bei16(d, os2 + 86));
            fc.cap_height = @floatFromInt(bei16(d, os2 + 88));
        }
        fc.bold = be16(d, os2 + 4) >= 600;
    };
    if (fc.x_height == 0) {
        var x0: c_int = 0;
        var y0: c_int = 0;
        var x1: c_int = 0;
        var y1: c_int = 0;
        _ = c.stbtt_GetCodepointBox(&fc.info, 'x', &x0, &y0, &x1, &y1);
        fc.x_height = @floatFromInt(y1);
    }
    if (findTable(d, off, "post")) |post| if (post + 12 <= d.len) {
        fc.underline_position = @floatFromInt(bei16(d, post + 8));
        fc.underline_thickness = @floatFromInt(bei16(d, post + 10));
    };
}

const ShapeEntry = struct {
    id: text.FontId,
    size: f32,
    kerning: bool,
    len: u32,
    features: []text.Feature,
    /// The code points, then the advances (f32), then the fonts: `len` each.
    data: [*]u32,
};

test "an engine without fonts resolves to nothing" {
    var f = FontEngine.init(std.testing.allocator, &.{}, null);
    defer f.deinit();
    try std.testing.expectEqual(@as(text.FontId, 0), f.resolve(.{ .families = &.{"arial"}, .weight = 400, .italic = false }));
    try std.testing.expectEqual(@as(usize, 0), f.faces.items.len);
}
