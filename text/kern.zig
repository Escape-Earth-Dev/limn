//! Pair kerning from OpenType GPOS ('kern' feature, PairPos lookups including
//! extension lookups) with a fallback to the legacy 'kern' table, matching what
//! HarfBuzz applies by default.

const std = @import("std");

pub const Kern = struct {
    data: []const u8 = &.{},
    /// Offsets of PairPos subtables (in lookup order).
    subtables: std.ArrayList(u32) = .empty,
    /// Start index into `subtables` of each lookup (lookup i = [starts[i], starts[i+1])).
    lookup_starts: std.ArrayList(u32) = .empty,
    /// Legacy kern table format 0 subtable offset (if no GPOS kerning).
    legacy: ?u32 = null,
    cache: std.AutoHashMapUnmanaged(u32, i16) = .empty,

    pub fn deinit(k: *Kern, gpa: std.mem.Allocator) void {
        k.subtables.deinit(gpa);
        k.lookup_starts.deinit(gpa);
        k.cache.deinit(gpa);
    }

    fn u16at(k: *const Kern, o: usize) u16 {
        if (o + 2 > k.data.len) return 0;
        return std.mem.readInt(u16, k.data[o..][0..2], .big);
    }
    fn i16at(k: *const Kern, o: usize) i16 {
        if (o + 2 > k.data.len) return 0;
        return std.mem.readInt(i16, k.data[o..][0..2], .big);
    }
    fn u32at(k: *const Kern, o: usize) u32 {
        if (o + 4 > k.data.len) return 0;
        return std.mem.readInt(u32, k.data[o..][0..4], .big);
    }

    pub fn init(gpa: std.mem.Allocator, data: []const u8, gpos: ?u32, kern_table: ?u32) !Kern {
        var k: Kern = .{ .data = data };
        errdefer k.deinit(gpa);
        if (gpos) |g| try k.loadGpos(gpa, g);
        if (k.subtables.items.len == 0) {
            if (kern_table) |kt| {
                // Version 0 header: version, nTables; first subtable header 6 bytes.
                if (k.u16at(kt) == 0 and k.u16at(kt + 2) > 0) {
                    const sub = kt + 4;
                    const coverage = k.u16at(sub + 4);
                    if (coverage >> 8 == 0) k.legacy = sub + 6;
                }
            }
        }
        return k;
    }

    fn loadGpos(k: *Kern, gpa: std.mem.Allocator, g: u32) !void {
        const feature_list = g + k.u16at(g + 6);
        const lookup_list = g + k.u16at(g + 8);
        var lookups: std.ArrayList(u16) = .empty;
        defer lookups.deinit(gpa);
        const nfeat = k.u16at(feature_list);
        for (0..nfeat) |i| {
            const rec = feature_list + 2 + i * 6;
            if (!std.mem.eql(u8, k.data[rec .. rec + 4], "kern")) continue;
            const feat = feature_list + k.u16at(rec + 4);
            const n = k.u16at(feat + 2);
            for (0..n) |j| {
                const li = k.u16at(feat + 4 + j * 2);
                var dup = false;
                for (lookups.items) |x| if (x == li) {
                    dup = true;
                };
                if (!dup) try lookups.append(gpa, li);
            }
        }
        std.mem.sort(u16, lookups.items, {}, std.sort.asc(u16));
        const nlookups = k.u16at(lookup_list);
        for (lookups.items) |li| {
            if (li >= nlookups) continue;
            const lookup = lookup_list + k.u16at(lookup_list + 2 + @as(usize, li) * 2);
            const ltype = k.u16at(lookup);
            try k.lookup_starts.append(gpa, @intCast(k.subtables.items.len));
            const nsub = k.u16at(lookup + 4);
            for (0..nsub) |s| {
                var sub: u32 = lookup + k.u16at(lookup + 6 + s * 2);
                var stype = ltype;
                if (stype == 9) {
                    // Extension: format, extensionLookupType, extensionOffset32
                    stype = k.u16at(sub + 2);
                    sub = sub + k.u32at(sub + 4);
                }
                if (stype == 2) try k.subtables.append(gpa, sub);
            }
        }
    }

    fn coverageIndex(k: *const Kern, cov: u32, glyph: u16) ?u16 {
        const fmt = k.u16at(cov);
        if (fmt == 1) {
            const n = k.u16at(cov + 2);
            var lo: usize = 0;
            var hi: usize = n;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const gm = k.u16at(cov + 4 + mid * 2);
                if (gm == glyph) return @intCast(mid);
                if (gm < glyph) lo = mid + 1 else hi = mid;
            }
            return null;
        } else if (fmt == 2) {
            const n = k.u16at(cov + 2);
            var lo: usize = 0;
            var hi: usize = n;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const rec = cov + 4 + mid * 6;
                const start = k.u16at(rec);
                const end = k.u16at(rec + 2);
                if (glyph < start) {
                    hi = mid;
                } else if (glyph > end) {
                    lo = mid + 1;
                } else return k.u16at(rec + 4) + (glyph - start);
            }
            return null;
        }
        return null;
    }

    fn classOf(k: *const Kern, cd: u32, glyph: u16) u16 {
        const fmt = k.u16at(cd);
        if (fmt == 1) {
            const start = k.u16at(cd + 2);
            const n = k.u16at(cd + 4);
            if (glyph >= start and glyph < start + n) return k.u16at(cd + 6 + (glyph - start) * 2);
            return 0;
        } else if (fmt == 2) {
            const n = k.u16at(cd + 2);
            var lo: usize = 0;
            var hi: usize = n;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const rec = cd + 4 + mid * 6;
                const start = k.u16at(rec);
                const end = k.u16at(rec + 2);
                if (glyph < start) {
                    hi = mid;
                } else if (glyph > end) {
                    lo = mid + 1;
                } else return k.u16at(rec + 4);
            }
        }
        return 0;
    }

    fn valueSize(fmt: u16) usize {
        return @as(usize, @popCount(fmt)) * 2;
    }

    /// X-advance adjustment of value record 1 (in font units).
    fn xAdvance(k: *const Kern, rec: usize, fmt: u16) i16 {
        if (fmt & 0x0004 == 0) return 0;
        var o = rec;
        if (fmt & 0x0001 != 0) o += 2;
        if (fmt & 0x0002 != 0) o += 2;
        return k.i16at(o);
    }

    fn pairPos(k: *const Kern, sub: u32, g1: u16, g2: u16) ?i16 {
        const fmt = k.u16at(sub);
        const cov_index = k.coverageIndex(sub + k.u16at(sub + 2), g1) orelse return null;
        const vf1 = k.u16at(sub + 4);
        const vf2 = k.u16at(sub + 6);
        if (fmt == 1) {
            const nsets = k.u16at(sub + 8);
            if (cov_index >= nsets) return null;
            const set = sub + k.u16at(sub + 10 + @as(usize, cov_index) * 2);
            const n = k.u16at(set);
            const rec_size = 2 + valueSize(vf1) + valueSize(vf2);
            var lo: usize = 0;
            var hi: usize = n;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const rec = set + 2 + mid * rec_size;
                const second = k.u16at(rec);
                if (second == g2) return k.xAdvance(rec + 2, vf1);
                if (second < g2) lo = mid + 1 else hi = mid;
            }
            return null;
        } else if (fmt == 2) {
            const cd1 = sub + k.u16at(sub + 8);
            const cd2 = sub + k.u16at(sub + 10);
            const n1 = k.u16at(sub + 12);
            const n2 = k.u16at(sub + 14);
            const c1 = k.classOf(cd1, g1);
            const c2 = k.classOf(cd2, g2);
            if (c1 >= n1 or c2 >= n2) return null;
            const rec_size = valueSize(vf1) + valueSize(vf2);
            const rec = sub + 16 + (@as(usize, c1) * n2 + c2) * rec_size;
            return k.xAdvance(rec, vf1);
        }
        return null;
    }

    /// Kerning adjustment (font units) applied to the advance of `g1`.
    pub fn get(k: *Kern, gpa: std.mem.Allocator, g1: u16, g2: u16) i16 {
        const key = (@as(u32, g1) << 16) | g2;
        if (k.cache.get(key)) |v| return v;
        var total: i16 = 0;
        if (k.subtables.items.len > 0) {
            // Every lookup applies; within a lookup the first subtable whose
            // coverage contains g1 wins.
            for (k.lookup_starts.items, 0..) |start, li| {
                const end = if (li + 1 < k.lookup_starts.items.len) k.lookup_starts.items[li + 1] else @as(u32, @intCast(k.subtables.items.len));
                for (k.subtables.items[start..end]) |sub| {
                    if (k.pairPos(sub, g1, g2)) |v| {
                        total +|= v;
                        break;
                    }
                }
            }
        } else if (k.legacy) |sub| {
            const n = k.u16at(sub);
            var lo: usize = 0;
            var hi: usize = n;
            const want = key;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const rec = sub + 8 + mid * 6;
                const pair = k.u32at(rec);
                if (pair == want) {
                    total = k.i16at(rec + 4);
                    break;
                }
                if (pair < want) lo = mid + 1 else hi = mid;
            }
        }
        // Not cached when the cache can't grow: computed again next time.
        k.cache.put(gpa, key, total) catch return total;
        return total;
    }
};
