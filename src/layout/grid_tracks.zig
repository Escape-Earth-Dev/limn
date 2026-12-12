//! The grid track sizing algorithm: intrinsic sizes, spanning items,
//! maximize, flexible `fr` tracks and stretched auto tracks.

const v = @import("../css/values.zig");
const unit = @import("unit.zig");
const LU = unit.LU;

const inf: LU = unit.max;
const computed = v.computed;
const Breadth = v.BreadthT(computed);
const Item = @import("grid.zig").Item;
const Track = @import("grid.zig").Track;
const breadthLen = @import("grid_placement.zig").breadthLen;

const Axis = enum { cols, rows };

fn isIntrinsic(b: Breadth) bool {
    return b == .auto or b == .min_content or b == .max_content;
}

const SizingMode = enum { normal, min_content, max_content };

const TrackSizing = struct {
    /// 12.8: stretch auto tracks into definite free space.
    stretch: bool = false,
    /// Sizing under a min-content / max-content constraint for intrinsic sizes.
    mode: SizingMode = .normal,
};

/// The track sizing algorithm (CSS Grid 12.3-12.8) for one axis.
/// `avail`: definite free space (content size) or null.
pub fn sizeTracks(tracks: []Track, items: []Item, axis: Axis, avail: ?LU, gap: LU, opts: TrackSizing) void {
    // Gaps between collapsed tracks disappear; count non-collapsed gaps.
    var n_gaps: LU = 0;
    {
        var n_live: LU = 0;
        for (tracks) |t| {
            if (!t.collapsed) n_live += 1;
        }
        n_gaps = @max(0, n_live - 1);
    }
    const sz: Sizer = .{ .tracks = tracks, .items = items, .axis = axis, .avail = avail, .gap = gap, .gaps = gap * n_gaps, .mode = opts.mode };
    // 12.4: initialize.
    for (tracks) |*t| {
        if (t.collapsed) {
            t.base = 0;
            t.limit = 0;
            continue;
        }
        t.base = breadthLen(t.min, avail) orelse 0;
        t.limit = if (t.max == .fr) inf else breadthLen(t.max, avail) orelse inf;
        if (t.limit != inf and t.limit < t.base) t.limit = t.base;
    }
    sz.intrinsicSizes();
    sz.maximize();
    sz.expandFlexible();
    if (opts.stretch and opts.mode == .normal) sz.stretchAuto();
}

/// One run of the track sizing algorithm over the tracks of one axis.
const Sizer = struct {
    tracks: []Track,
    items: []Item,
    axis: Axis,
    avail: ?LU,
    gap: LU,
    /// The gaps between non-collapsed tracks, in total.
    gaps: LU,
    mode: SizingMode,

    /// 12.5: intrinsic track sizes. Single-span items first.
    fn intrinsicSizes(sz: *const Sizer) void {
        const tracks = sz.tracks;
        const axis = sz.axis;
        const mode = sz.mode;
        var max_span: u32 = 1;
        for (sz.items) |*it| {
            const span = if (axis == .cols) it.col_span else it.row_span;
            max_span = @max(max_span, span);
            if (span != 1) continue;
            const idx: usize = @intCast(if (axis == .cols) it.col else it.row);
            if (idx >= tracks.len) continue;
            const t = &tracks[idx];
            if (t.collapsed) continue;
            const min_c = if (axis == .cols) it.min_w else it.height;
            const max_c = if (axis == .cols) it.max_w else it.height;
            const auto_c = if (axis == .cols) it.min_auto_w else it.height;
            switch (t.min) {
                .auto => t.base = @max(t.base, if (mode == .max_content) max_c else if (mode == .min_content) min_c else auto_c),
                .min_content => t.base = @max(t.base, min_c),
                .max_content => t.base = @max(t.base, max_c),
                else => {},
            }
            const lim_or0 = if (t.limit == inf) 0 else t.limit;
            if (t.fit_limit) |fl| {
                const l = unit.fromPx(fl.resolve(unit.toPx(sz.avail orelse 0)));
                t.limit = @max(lim_or0, @max(min_c, @min(max_c, l)));
                t.limit = @max(t.limit, t.base);
                continue;
            }
            switch (t.max) {
                .min_content => t.limit = @max(lim_or0, min_c),
                .max_content, .auto => t.limit = @max(lim_or0, max_c),
                else => {},
            }
        }
        // Intrinsic max sizes not set by items: their base.
        for (tracks) |*t| {
            if (t.limit == inf and t.max != .fr) t.limit = t.base;
            if (t.limit != inf and t.limit < t.base) t.limit = t.base;
        }
        var span: u32 = 2;
        while (span <= max_span) : (span += 1) sz.distributeSpanning(span);
        sz.flexibleMinimums();
    }

    /// Spanning items of `span` tracks (not crossing flexible tracks):
    /// distribute the extra.
    fn distributeSpanning(sz: *const Sizer, span: u32) void {
        const tracks = sz.tracks;
        const axis = sz.axis;
        for (sz.items) |*it| {
            const sp = if (axis == .cols) it.col_span else it.row_span;
            if (sp != span) continue;
            const start: usize = @intCast(if (axis == .cols) it.col else it.row);
            const end = @min(tracks.len, start + sp);
            var has_flex = false;
            var sum_base: LU = 0;
            var n_int_min: LU = 0;
            var n_int_max: LU = 0;
            for (tracks[start..end]) |*t| {
                if (t.max == .fr) has_flex = true;
                sum_base += t.base;
                if (isIntrinsic(t.min)) n_int_min += 1;
                if (isIntrinsic(t.max)) n_int_max += 1;
            }
            if (has_flex) continue;
            const span_gaps = sz.gap * @as(LU, @intCast(sp - 1));
            const min_c = if (axis == .cols) it.min_w else it.height;
            const max_c = if (axis == .cols) it.max_w else it.height;
            const extra = min_c - span_gaps - sum_base;
            if (extra > 0 and n_int_min > 0) {
                const each = @divTrunc(extra, n_int_min);
                for (tracks[start..end]) |*t| if (isIntrinsic(t.min)) {
                    t.base += each;
                    if (t.limit != inf and t.limit < t.base) t.limit = t.base;
                };
            }
            // Growth limits are compared after the base sizes grew (limits
            // below a base were raised to it).
            var sum_limit: LU = 0;
            for (tracks[start..end]) |t| sum_limit += if (t.limit == inf) t.base else t.limit;
            const extra2 = max_c - span_gaps - sum_limit;
            if (extra2 > 0 and n_int_max > 0) {
                const each = @divTrunc(extra2, n_int_max);
                for (tracks[start..end]) |*t| if (isIntrinsic(t.max)) {
                    t.limit = (if (t.limit == inf) t.base else t.limit) + each;
                };
            }
        }
    }

    /// Items in flexible tracks contribute to their (auto) minimum.
    fn flexibleMinimums(sz: *const Sizer) void {
        const tracks = sz.tracks;
        const axis = sz.axis;
        for (sz.items) |*it| {
            const sp = if (axis == .cols) it.col_span else it.row_span;
            const start: usize = @intCast(if (axis == .cols) it.col else it.row);
            const end = @min(tracks.len, start + sp);
            if (start >= tracks.len) continue;
            var n_flex: LU = 0;
            var sum_base: LU = 0;
            for (tracks[start..end]) |*t| {
                if (t.max == .fr) n_flex += 1;
                sum_base += t.base;
            }
            if (n_flex == 0) continue;
            const min_c = if (axis == .cols) (if (sz.mode == .normal) it.min_auto_w else it.min_w) else it.height;
            const extra = min_c - sz.gap * @as(LU, @intCast(sp - 1)) - sum_base;
            if (extra > 0) {
                const each = @divTrunc(extra, n_flex);
                for (tracks[start..end]) |*t| if (t.max == .fr and t.min == .auto) {
                    t.base += each;
                };
            }
        }
    }

    /// 12.6: maximize tracks. The free space is infinite under a max-content
    /// constraint and when the available size is indefinite (e.g. rows of an
    /// auto-height grid), so tracks grow to their growth limits.
    fn maximize(sz: *const Sizer) void {
        const tracks = sz.tracks;
        if (sz.mode == .max_content or (sz.mode == .normal and sz.avail == null)) {
            for (tracks) |*t| if (t.limit != inf) {
                t.base = t.limit;
            };
        } else if (sz.mode == .normal) if (sz.avail) |av| {
            var free = av - sz.gaps;
            for (tracks) |t| free -= t.base;
            var guard: usize = 0;
            while (free > 0 and guard < 32) : (guard += 1) {
                var n: LU = 0;
                for (tracks) |t| {
                    if (t.limit != inf and t.limit > t.base) n += 1;
                }
                if (n == 0) break;
                const each = @max(1, @divTrunc(free, n));
                for (tracks) |*t| if (t.limit != inf and t.limit > t.base) {
                    const add = @min(each, @min(t.limit - t.base, free));
                    t.base += add;
                    free -= add;
                };
            }
        };
    }

    /// 12.7: flexible tracks.
    fn expandFlexible(sz: *const Sizer) void {
        var sum_flex: f32 = 0;
        for (sz.tracks) |t| if (t.flexFactor()) |f| {
            sum_flex += f;
        };
        if (!(sum_flex > 0)) return;
        if (sz.avail != null and sz.mode == .normal) {
            sz.expandFlexibleDefinite(sum_flex);
        } else {
            sz.expandFlexibleIndefinite();
        }
    }

    /// 12.7.1: the flex fraction of definite free space, distributed.
    fn expandFlexibleDefinite(sz: *const Sizer, sum_flex: f32) void {
        const tracks = sz.tracks;
        var fr: f32 = 0;
        var leftover: f32 = unit.toPx(sz.avail.? - sz.gaps);
        var flex_set: [256]bool = @splat(true);
        var guard: usize = 0;
        var sf = sum_flex;
        for (tracks, 0..) |t, i| {
            if (t.flexFactor() == null) leftover -= unit.toPx(t.base);
            if (i < flex_set.len) flex_set[i] = t.flexFactor() != null;
        }
        while (guard < 16) : (guard += 1) {
            fr = if (sf < 1) leftover else leftover / sf;
            var changed = false;
            for (tracks, 0..) |t, i| if (i < flex_set.len and flex_set[i]) {
                const f = t.flexFactor().?;
                if (unit.toPx(t.base) > fr * f) {
                    flex_set[i] = false;
                    leftover -= unit.toPx(t.base);
                    sf -= f;
                    changed = true;
                }
            };
            if (!changed) break;
        }
        // Distribute the flexible space exactly (cumulative flooring,
        // like LayoutUnit accumulation in Blink).
        var all_flex_fit = true;
        for (tracks, 0..) |t, i| if (i < flex_set.len and flex_set[i]) {
            if (t.base > unit.fromPx(fr * t.flexFactor().?)) all_flex_fit = false;
        };
        if (all_flex_fit and sf >= 1) {
            const space: f64 = @floatFromInt(unit.fromPx(leftover));
            var acc: f64 = 0;
            var prev: LU = 0;
            for (tracks, 0..) |*t, i| if (i < flex_set.len and flex_set[i]) {
                acc += t.flexFactor().?;
                const cum: LU = @intFromFloat(@floor(space * acc / sf));
                t.base = @max(t.base, cum - prev);
                prev = cum;
            };
        } else for (tracks, 0..) |*t, i| if (i < flex_set.len and flex_set[i]) {
            t.base = @max(t.base, unit.fromPx(fr * t.flexFactor().?));
        };
    }

    /// Indefinite: the largest base / flex ratio and item contributions.
    fn expandFlexibleIndefinite(sz: *const Sizer) void {
        const tracks = sz.tracks;
        const axis = sz.axis;
        var fr: f32 = 0;
        for (tracks) |t| if (t.flexFactor()) |f| {
            const r = if (f > 1) unit.toPx(t.base) / f else unit.toPx(t.base);
            fr = @max(fr, r);
        };
        for (sz.items) |*it| {
            const sp = if (axis == .cols) it.col_span else it.row_span;
            const start: usize = @intCast(if (axis == .cols) it.col else it.row);
            const end = @min(tracks.len, start + sp);
            var sf: f32 = 0;
            var fixed: LU = 0;
            for (tracks[start..end]) |t| {
                if (t.flexFactor()) |f| sf += f else fixed += t.base;
            }
            if (sf == 0) continue;
            const contrib = (if (axis == .cols) (if (sz.mode == .min_content) it.min_w else it.max_w) else it.height) - fixed - sz.gap * @as(LU, @intCast(sp - 1));
            fr = @max(fr, unit.toPx(contrib) / @max(sf, 1));
        }
        for (tracks) |*t| if (t.flexFactor()) |f| {
            t.base = @max(t.base, unit.fromPx(fr * f));
        };
    }

    /// 12.8: stretch auto tracks.
    fn stretchAuto(sz: *const Sizer) void {
        const av = sz.avail orelse return;
        const tracks = sz.tracks;
        var free = av - sz.gaps;
        for (tracks) |t| free -= t.base;
        var n: LU = 0;
        for (tracks) |t| {
            if (t.max == .auto and !t.collapsed) n += 1;
        }
        if (free > 0 and n > 0) {
            const each = @divTrunc(free, n);
            for (tracks) |*t| if (t.max == .auto and !t.collapsed) {
                t.base += each;
            };
        }
    }
};
