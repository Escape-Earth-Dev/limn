//! Style sharing and interning: elements with the same inputs get the same
//! computed style object, and styles equal by value are stored once.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const v = @import("../css/values.zig");
const selector = @import("../css/selector.zig");
const props = @import("../css/properties.zig");
const computed = @import("computed.zig");
const stylesheet = @import("stylesheet.zig");
const ComputedStyle = computed.ComputedStyle;
const RareStyle = computed.RareStyle;
const diff_mod = @import("diff.zig");
const Stylesheet = stylesheet.Stylesheet;
const Cascader = @import("cascader.zig").Cascader;

pub const ShareSlot = struct { block: *const props.Block, important: bool };

pub const ShareEntry = struct {
    parent: *const ComputedStyle,
    flags: Flags,
    slots: []const ShareSlot,
    style: *ComputedStyle,
    next: ?u32,
    hash: u64,

    pub const Flags = struct {
        cell: bool = false,
        in_element: bool = false,
        check_or_radio: bool = false,
        has_cw: bool = false,
        has_ch: bool = false,
        cw: u32 = 0,
        ch: u32 = 0,
        /// Pseudo-element styles: the pseudo-element (+ 1).
        pseudo: u8 = 0,
    };
};

/// The style sharing entries of a complete computation (Styles.share),
/// looked up by restyles from it computing with the same inputs (they add
/// none: their styles may not outlive them).
pub const ShareCache = struct {
    heads: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    entries: std.ArrayList(ShareEntry) = .empty,
    inputs: ShareInputs,

    pub fn deinit(sc: *ShareCache, gpa: Allocator) void {
        sc.heads.deinit(gpa);
        sc.entries.deinit(gpa);
    }

    fn find(sc: *const ShareCache, hash: u64, parent: *const ComputedStyle, flags: ShareEntry.Flags, slots: []const ShareSlot) ?*ComputedStyle {
        var next = sc.heads.get(hash);
        while (next) |i| {
            const e = &sc.entries.items[i];
            next = e.next;
            if (e.parent != parent or !std.meta.eql(e.flags, flags) or e.slots.len != slots.len) continue;
            const same = for (e.slots, slots) |a, b| {
                if (a.block != b.block or a.important != b.important) break false;
            } else true;
            if (same) return e.style;
        }
        return null;
    }

    pub fn add(sc: *ShareCache, gpa: Allocator, e: ShareEntry) !void {
        const gop = try sc.heads.getOrPut(gpa, e.hash);
        var x = e;
        x.next = if (gop.found_existing) gop.value_ptr.* else null;
        try sc.entries.append(gpa, x);
        gop.value_ptr.* = @intCast(sc.entries.items.len - 1);
    }
};

/// Style sharing entries of a parallel computation, shared by its workers
/// (lock-free open addressing; entries are never removed).
pub const ShareTable = struct {
    slots: []TSlot,
    used: std.atomic.Value(usize) = .init(0),

    const TSlot = struct {
        hash: std.atomic.Value(u64) = .init(0),
        entry: std.atomic.Value(?*const ShareEntry) = .init(null),
    };

    pub fn init(gpa: Allocator, min_slots: usize) !ShareTable {
        const n = std.math.ceilPowerOfTwo(usize, @max(64, min_slots)) catch return error.OutOfMemory;
        const slots = try gpa.alloc(TSlot, n);
        @memset(slots, .{});
        return .{ .slots = slots };
    }

    pub fn deinit(t: *ShareTable, gpa: Allocator) void {
        gpa.free(t.slots);
    }

    fn key(h: u64) u64 {
        return if (h == 0) 1 else h;
    }

    fn find(t: *const ShareTable, hash: u64, parent: *const ComputedStyle, flags: ShareEntry.Flags, slots: []const ShareSlot) ?*ComputedStyle {
        const h = key(hash);
        const mask = t.slots.len - 1;
        var i: usize = @intCast(h & mask);
        var probes: usize = 0;
        while (probes < t.slots.len) : (probes += 1) {
            const sl = &t.slots[i];
            const sh = sl.hash.load(.acquire);
            if (sh == 0) return null;
            if (sh == h) {
                var p = sl.entry.load(.acquire);
                while (p == null) : (p = sl.entry.load(.acquire)) std.atomic.spinLoopHint();
                const e = p.?;
                if (e.parent == parent and std.meta.eql(e.flags, flags) and e.slots.len == slots.len) {
                    const same = for (e.slots, slots) |a, b| {
                        if (a.block != b.block or a.important != b.important) break false;
                    } else true;
                    if (same) return e.style;
                }
            }
            i = (i + 1) & mask;
        }
        return null;
    }

    fn add(t: *ShareTable, e: *const ShareEntry) void {
        if (t.used.load(.monotonic) >= t.slots.len / 4 * 3) return;
        const h = key(e.hash);
        const mask = t.slots.len - 1;
        var i: usize = @intCast(h & mask);
        while (true) {
            const sl = &t.slots[i];
            if (sl.hash.load(.acquire) == 0 and sl.hash.cmpxchgStrong(0, h, .acq_rel, .acquire) == null) {
                _ = t.used.fetchAdd(1, .monotonic);
                sl.entry.store(e, .release);
                return;
            }
            i = (i + 1) & mask;
        }
    }
};

/// What resolve() depends on besides an entry's key.
const ShareInputs = struct {
    sheets: [*]const *const Stylesheet,
    n_sheets: usize,
    vw: f32,
    vh: f32,
    dpr: f32,
    dark: bool,
    reduced_motion: bool,
    print: bool,
    time: f64,
    quirks: bool,
    default_size: f32,
    fixed_size: f32,
    family: []const u8,
    root_style: ?*const ComputedStyle,
    root_font_size: f32,
    link_color: ?v.CssColor,
};

/// Computed styles by value (diff.deepEql), shared by the workers of one
/// computation: elements (styled by any worker) whose styles come out
/// equal get one object. A lock-free open-addressing table.
pub const Interner = struct {
    slots: []ISlot,
    /// Slots taken (no new entries past three quarters).
    used: std.atomic.Value(usize) = .init(0),
    /// The rare parts of the styles (ComputedStyle.rare), interned the
    /// same way: styles differing only in common properties share theirs.
    rares: InternTable(RareStyle) = .{ .slots = &.{} },

    const ISlot = struct {
        hash: std.atomic.Value(u64) = .init(0),
        style: std.atomic.Value(?*ComputedStyle) = .init(null),
    };

    pub fn init(gpa: Allocator, min_slots: usize) !Interner {
        const n = std.math.ceilPowerOfTwo(usize, @max(64, min_slots)) catch return error.OutOfMemory;
        const slots = try gpa.alloc(ISlot, n);
        @memset(slots, .{});
        errdefer gpa.free(slots);
        // (Rare parts are far fewer than styles: most are a parent's or
        // the initial one, which keepRare() finds without the table. A
        // large table costs more to set up than it saves.)
        return .{ .slots = slots, .rares = try .init(gpa, @min(min_slots / 32, 512)) };
    }

    pub fn deinit(it: *Interner, gpa: Allocator) void {
        gpa.free(it.slots);
        it.rares.deinit(gpa);
    }

    /// The style equal to `tmp` (a copy in `arena` when there is none yet).
    /// Its rare part must be interned (rares.intern()): it is compared by
    /// pointer.
    fn intern(it: *Interner, arena: Allocator, tmp: *const ComputedStyle) !*ComputedStyle {
        @setEvalBranchQuota(100000);
        var h = diff_mod.shallowHash(ComputedStyle, tmp.*);
        h = (h ^ @intFromPtr(tmp.rare)) *% 0xff51afd7ed558ccd;
        if (h == 0) h = 1;
        const mask = it.slots.len - 1;
        var i: usize = @intCast(h & mask);
        var probes: usize = 0;
        while (probes < it.slots.len) {
            const sl = &it.slots[i];
            const sh = sl.hash.load(.acquire);
            if (sh == 0) {
                if (it.used.load(.monotonic) >= it.slots.len / 4 * 3) break;
                if (sl.hash.cmpxchgStrong(0, h, .acq_rel, .acquire) == null) {
                    _ = it.used.fetchAdd(1, .monotonic);
                    const st = try arena.create(ComputedStyle);
                    st.* = tmp.*;
                    sl.style.store(st, .release);
                    return st;
                }
                // Taken meanwhile: look at it again.
                continue;
            }
            if (sh == h) {
                var p = sl.style.load(.acquire);
                while (p == null) : (p = sl.style.load(.acquire)) std.atomic.spinLoopHint();
                if (diff_mod.deepEql(ComputedStyle, p.?.*, tmp.*)) return p.?;
            }
            i = (i + 1) & mask;
            probes += 1;
        }
        const st = try arena.create(ComputedStyle);
        st.* = tmp.*;
        return st;
    }
};

/// Values of type T by content (diff.deepEql), lock-free (as Interner).
fn InternTable(comptime T: type) type {
    return struct {
        const Self = @This();
        slots: []TSlot,
        used: std.atomic.Value(usize) = .init(0),

        const TSlot = struct {
            hash: std.atomic.Value(u64) = .init(0),
            value: std.atomic.Value(?*const T) = .init(null),
        };

        fn init(gpa: Allocator, min_slots: usize) !Self {
            const n = std.math.ceilPowerOfTwo(usize, @max(64, min_slots)) catch return error.OutOfMemory;
            const slots = try gpa.alloc(TSlot, n);
            @memset(slots, .{});
            return .{ .slots = slots };
        }

        fn deinit(t: *Self, gpa: Allocator) void {
            gpa.free(t.slots);
        }

        /// The value equal to `tmp` (a copy in `arena` when there is none
        /// yet).
        fn intern(t: *Self, arena: Allocator, tmp: *const T) !*const T {
            @setEvalBranchQuota(100000);
            var h = diff_mod.shallowHash(T, tmp.*);
            if (h == 0) h = 1;
            const mask = t.slots.len - 1;
            var i: usize = @intCast(h & mask);
            var probes: usize = 0;
            while (probes < t.slots.len) {
                const sl = &t.slots[i];
                const sh = sl.hash.load(.acquire);
                if (sh == 0) {
                    if (t.used.load(.monotonic) >= t.slots.len / 4 * 3) break;
                    if (sl.hash.cmpxchgStrong(0, h, .acq_rel, .acquire) == null) {
                        _ = t.used.fetchAdd(1, .monotonic);
                        const x = try arena.create(T);
                        x.* = tmp.*;
                        sl.value.store(x, .release);
                        return x;
                    }
                    continue;
                }
                if (sh == h) {
                    var p = sl.value.load(.acquire);
                    while (p == null) : (p = sl.value.load(.acquire)) std.atomic.spinLoopHint();
                    if (diff_mod.deepEql(T, p.?.*, tmp.*)) return p.?;
                }
                i = (i + 1) & mask;
                probes += 1;
            }
            const x = try arena.create(T);
            x.* = tmp.*;
            return x;
        }
    };
}

/// The element-specific inputs of resolve() besides the matched blocks
/// and the parent style.
pub fn shareFlags(c: *const Cascader, node: *Node) ShareEntry.Flags {
    const csz = c.containerSize(node.parent);
    var flags: ShareEntry.Flags = .{
        .cell = node.isHtml(.th) or node.isHtml(.td),
        .in_element = node.parent != null and node.parent.?.isElement(),
        .cw = if (csz[0]) |x| @bitCast(x) else 0,
        .ch = if (csz[1]) |x| @bitCast(x) else 0,
        .has_cw = csz[0] != null,
        .has_ch = csz[1] != null,
    };
    if (node.isHtml(.input)) {
        const t = node.data.element.getAttribute("type") orelse "";
        flags.check_or_radio = std.ascii.eqlIgnoreCase(t, "checkbox") or std.ascii.eqlIgnoreCase(t, "radio");
    }
    return flags;
}

/// Builds the sharing key of the current slots in `share_slots`; null
/// when the element can't share (root or presentational hints: their
/// blocks are per element).
pub fn shareKey(c: *Cascader, node: *Node, parent: ?*const ComputedStyle) !?u64 {
    const p = parent orelse return null;
    return try c.shareKeyFlags(p, c.shareFlags(node));
}

pub fn shareKeyFlags(c: *Cascader, p: *const ComputedStyle, flags: ShareEntry.Flags) !u64 {
    c.share_slots.clearRetainingCapacity();
    for (c.slots.items) |slot| {
        const m = c.matched.items[slot.m];
        // Hint blocks and style attribute blocks are shared by equal
        // contents (hint_cache, style_attrs).
        try c.share_slots.append(c.gpa, .{ .block = m.block, .important = slot.important });
    }
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.asBytes(&p));
    h.update(std.mem.asBytes(&flags));
    for (c.share_slots.items) |sl| {
        h.update(std.mem.asBytes(&sl.block));
        h.update(&.{@intFromBool(sl.important)});
    }
    c.share_flags = flags;
    return h.final();
}

/// sharedStyle() for a pseudo-element of `origin` (resolved without
/// a node: only the matches, the element's style and container sizes
/// count).
pub fn sharedPseudo(c: *Cascader, origin: *Node, parent: *const ComputedStyle, pe: selector.PseudoElement) !?*ComputedStyle {
    const csz = c.containerSize(origin);
    const flags: ShareEntry.Flags = .{
        .in_element = true,
        .pseudo = @as(u8, @intFromEnum(pe)) + 1,
        .cw = if (csz[0]) |x| @bitCast(x) else 0,
        .ch = if (csz[1]) |x| @bitCast(x) else 0,
        .has_cw = csz[0] != null,
        .has_ch = csz[1] != null,
    };
    c.share_hash = try c.shareKeyFlags(parent, flags);
    c.share_parent = parent;
    return c.findShared(parent);
}

pub fn sharedStyle(c: *Cascader, node: *Node, parent: ?*const ComputedStyle) !?*ComputedStyle {
    c.share_hash = try c.shareKey(node, parent);
    c.share_parent = parent;
    return c.findShared(parent);
}

pub fn findShared(c: *Cascader, parent: ?*const ComputedStyle) ?*ComputedStyle {
    const hash = c.share_hash orelse return null;
    if (c.base_share) |bs| if (bs.find(hash, parent.?, c.share_flags, c.share_slots.items)) |st| return st;
    if (c.share_table) |t| return t.find(hash, parent.?, c.share_flags, c.share_slots.items);
    var next = c.share_heads.get(hash);
    while (next) |i| {
        const e = &c.share_entries.items[i];
        next = e.next;
        if (e.parent != parent.? or !std.meta.eql(e.flags, c.share_flags) or e.slots.len != c.share_slots.items.len) continue;
        const same = for (e.slots, c.share_slots.items) |a, b| {
            if (a.block != b.block or a.important != b.important) break false;
        } else true;
        if (same) return e.style;
    }
    return null;
}

pub fn rememberShared(c: *Cascader, style: *ComputedStyle) !void {
    const hash = c.share_hash orelse return;
    const a = c.arena;
    if (c.share_table) |t| {
        const e = try a.create(ShareEntry);
        e.* = .{ .parent = c.share_parent.?, .flags = c.share_flags, .slots = try a.dupe(ShareSlot, c.share_slots.items), .style = style, .next = null, .hash = hash };
        t.add(e);
        return;
    }
    const gop = try c.share_heads.getOrPut(c.gpa, hash);
    try c.share_entries.append(c.gpa, .{
        .parent = c.share_parent.?,
        .flags = c.share_flags,
        .slots = try a.dupe(ShareSlot, c.share_slots.items),
        .style = style,
        .next = if (gop.found_existing) gop.value_ptr.* else null,
        .hash = hash,
    });
    gop.value_ptr.* = @intCast(c.share_entries.items.len - 1);
}

pub fn shareInputs(c: *const Cascader) ShareInputs {
    return .{
        .sheets = c.sheets.ptr,
        .n_sheets = c.sheets.len,
        .vw = c.ctx.viewport_width,
        .vh = c.ctx.viewport_height,
        .dpr = c.ctx.device_pixel_ratio,
        .dark = c.ctx.prefers_dark,
        .reduced_motion = c.ctx.prefers_reduced_motion,
        .print = c.ctx.print,
        .time = c.ctx.time,
        .quirks = c.quirks,
        .default_size = c.ctx.settings.default_size,
        .fixed_size = c.ctx.settings.default_fixed_size,
        .family = c.ctx.settings.standard_family,
        .root_style = c.root_style,
        .root_font_size = c.styles.root_font_size,
        .link_color = c.link_color,
    };
}

/// Moves the sharing entries to the result (computeDocument).
pub fn keepShares(c: *Cascader) !void {
    const sc = try c.gpa.create(ShareCache);
    sc.* = .{ .heads = c.share_heads, .entries = c.share_entries, .inputs = c.shareInputs() };
    c.share_heads = .empty;
    c.share_entries = .empty;
    if (c.share_table) |t| for (t.slots) |*sl| if (sl.entry.load(.acquire)) |e| try sc.add(c.gpa, e.*);
    c.styles.share = sc;
    c.styles.owns_share = true;
}

/// Computes the style of `node` (or of the pseudo-element being
/// collected, `node` null) into `s`.
/// resolve() into a new style, or with an interner the one equal to it.
pub fn resolveInterned(c: *Cascader, node: ?*Node, parent: ?*const ComputedStyle) !*ComputedStyle {
    c.resolved += 1;
    if (c.interner == null) if (c.lazy_interner) |li| if (c.resolved > 64) {
        li.* = try Interner.init(c.gpa, c.lazy_interner_slots);
        c.interner = li;
    };
    const in = c.interner orelse {
        const st = try c.arena.create(ComputedStyle);
        try c.resolve(st, node, parent);
        st.rare = try c.keepRare(st.rare, parent);
        return st;
    };
    try c.resolve(&c.tmp_buf, node, parent);
    c.tmp_buf.rare = try c.keepRare(c.tmp_buf.rare, parent);
    return in.intern(c.arena, &c.tmp_buf);
}

/// A lasting rare part equal to `r` (the parent's, the initial one, an
/// interned one or a copy): `r` may be rare_buf.
pub fn keepRare(c: *Cascader, r: *const RareStyle, parent: ?*const ComputedStyle) !*const RareStyle {
    if (r != &c.rare_buf) return r;
    @setEvalBranchQuota(100000);
    // (Most elements have their parent's rare values, or the initial ones.)
    if (parent) |p| if (diff_mod.deepEql(RareStyle, p.rare.*, r.*)) return p.rare;
    if (diff_mod.deepEql(RareStyle, computed.initial_rare, r.*)) return &computed.initial_rare;
    if (c.interner) |in| return in.rares.intern(c.arena, r);
    const x = try c.arena.create(RareStyle);
    x.* = r.*;
    return x;
}
