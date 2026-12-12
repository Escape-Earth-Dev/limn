//! OpenType GSUB: single substitutions (lookup type 1, also through
//! extension lookups) for the features CSS enables (font-variant-*,
//! font-feature-settings): smcp, c2sc, onum, tnum, ...

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Gsub = struct {
    data: []const u8 = &.{},
    /// Offset of the GSUB table (0: none).
    table: usize = 0,
    /// Lookup indices per feature tag (default language system).
    features: std.AutoHashMapUnmanaged(u32, []const u16) = .empty,
    /// Cache of (feature tag, glyph) -> substitute (0xFFFF: none).
    cache: std.AutoHashMapUnmanaged(u64, u16) = .empty,

    fn u16at(g: *const Gsub, off: usize) u16 {
        if (off + 2 > g.data.len) return 0;
        return std.mem.readInt(u16, g.data[off..][0..2], .big);
    }

    fn u32at(g: *const Gsub, off: usize) u32 {
        if (off + 4 > g.data.len) return 0;
        return std.mem.readInt(u32, g.data[off..][0..4], .big);
    }

    pub fn init(gpa: Allocator, data: []const u8, table: ?usize) Gsub {
        var g: Gsub = .{ .data = data };
        const t = table orelse return g;
        g.table = t;
        g.parseFeatures(gpa) catch {
            // Out of memory: the font is used without substitutions.
            g.deinit(gpa);
            return .{ .data = data };
        };
        return g;
    }

    pub fn deinit(g: *Gsub, gpa: Allocator) void {
        var it = g.features.valueIterator();
        while (it.next()) |v| gpa.free(v.*);
        g.features.deinit(gpa);
        g.cache.deinit(gpa);
    }

    /// The features of the default language system of the DFLT or latn
    /// script.
    fn parseFeatures(g: *Gsub, gpa: Allocator) !void {
        const t = g.table;
        const script_list = t + g.u16at(t + 4);
        const feature_list = t + g.u16at(t + 6);
        const n_scripts = g.u16at(script_list);
        var langsys: ?usize = null;
        for (0..n_scripts) |i| {
            const rec = script_list + 2 + i * 6;
            const tag = g.data[rec..][0..4];
            const script = script_list + g.u16at(rec + 4);
            const dflt = g.u16at(script);
            if (dflt == 0) continue;
            if (std.mem.eql(u8, tag, "DFLT") or std.mem.eql(u8, tag, "latn")) {
                langsys = script + dflt;
                if (std.mem.eql(u8, tag, "latn")) break;
            }
        }
        const ls = langsys orelse return;
        const n_feat = g.u16at(ls + 4);
        const n_all = g.u16at(feature_list);
        for (0..n_feat) |k| {
            const fi = g.u16at(ls + 6 + k * 2);
            if (fi >= n_all) continue;
            const rec = feature_list + 2 + @as(usize, fi) * 6;
            const tag = std.mem.readInt(u32, g.data[rec..][0..4], .big);
            const feat = feature_list + g.u16at(rec + 4);
            const n_lookups = g.u16at(feat + 2);
            const list = try gpa.alloc(u16, n_lookups);
            errdefer gpa.free(list);
            for (0..n_lookups) |j| list[j] = g.u16at(feat + 4 + j * 2);
            const gop = try g.features.getOrPut(gpa, tag);
            if (gop.found_existing) gpa.free(gop.value_ptr.*);
            gop.value_ptr.* = list;
        }
    }

    pub fn hasFeature(g: *const Gsub, tag: u32) bool {
        return g.features.contains(tag);
    }

    /// Applies feature `tag`'s single substitutions to `glyph`.
    pub fn substitute(g: *Gsub, gpa: Allocator, tag: u32, glyph: u16) u16 {
        const lookups = g.features.get(tag) orelse return glyph;
        const key = (@as(u64, tag) << 16) | glyph;
        if (g.cache.get(key)) |v| return if (v == 0xFFFF) glyph else v;
        // A substitution done by one lookup feeds the next.
        var out = glyph;
        const lookup_list = g.table + g.u16at(g.table + 8);
        const n = g.u16at(lookup_list);
        for (lookups) |li| {
            if (li >= n) continue;
            const lookup = lookup_list + g.u16at(lookup_list + 2 + @as(usize, li) * 2);
            var ltype = g.u16at(lookup);
            const n_sub = g.u16at(lookup + 4);
            subtables: for (0..n_sub) |si| {
                var sub = lookup + g.u16at(lookup + 6 + si * 2);
                if (ltype == 7) {
                    // Extension: the real lookup type and a 32-bit offset.
                    ltype = g.u16at(sub + 2);
                    sub = sub + g.u32at(sub + 4);
                }
                if (ltype != 1) continue :subtables;
                const fmt = g.u16at(sub);
                const cov = g.coverageIndex(sub + g.u16at(sub + 2), out) orelse continue :subtables;
                if (fmt == 1) {
                    const delta: i16 = @bitCast(g.u16at(sub + 4));
                    out = @bitCast(@as(i16, @bitCast(out)) +% delta);
                } else if (fmt == 2) {
                    const count = g.u16at(sub + 4);
                    if (cov < count) out = g.u16at(sub + 6 + @as(usize, cov) * 2);
                }
                break;
            }
        }
        // Not cached when the cache can't grow: looked up again next time.
        g.cache.put(gpa, key, if (out == glyph) 0xFFFF else out) catch return out;
        return out;
    }

    fn coverageIndex(g: *const Gsub, cov: usize, glyph: u16) ?u16 {
        const fmt = g.u16at(cov);
        const count = g.u16at(cov + 2);
        if (fmt == 1) {
            var lo: usize = 0;
            var hi: usize = count;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const gm = g.u16at(cov + 4 + mid * 2);
                if (gm == glyph) return @intCast(mid);
                if (gm < glyph) lo = mid + 1 else hi = mid;
            }
            return null;
        }
        if (fmt == 2) {
            for (0..count) |i| {
                const rec = cov + 4 + i * 6;
                const start = g.u16at(rec);
                const end = g.u16at(rec + 2);
                if (glyph >= start and glyph <= end) return g.u16at(rec + 4) + (glyph - start);
            }
        }
        return null;
    }
};

pub fn tagOf(s: *const [4]u8) u32 {
    return std.mem.readInt(u32, s, .big);
}
