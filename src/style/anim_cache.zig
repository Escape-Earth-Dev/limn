//! What the style of an animated element is made from at each animation
//! frame, kept between the frames of a live document (View): the element's
//! style before its animations and transitions apply (its "base": the
//! cascade's result, which time doesn't change) and its keyframes' computed
//! values. A frame's style is the base with the values interpolated at the
//! frame's time (cascade_animation.zig: tickAnimated), the same operations on
//! the same values as computing the style in full, without the selector
//! matching, the cascade and the keyframes computed again.
//!
//! An entry is made when the style of an element with animations or
//! transitions is computed in full: by a complete computation the view
//! starts over with (on all its threads), or by an incremental restyle
//! (Restyler.visit), which first drops the entry the element had: whatever
//! can change the base (the element's matching, its parent's style, the
//! root's) makes a restyle visit the element. Everything is dropped with
//! the styles (View.dropStyles) and when styles were computed anew without
//! the view starting over.
//!
//! Not cached: the root element, elements with pseudo-element styles (they
//! follow the element's), styles using container query units, and documents
//! with container queries (styled in two passes).

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const ComputedStyle = @import("computed.zig").ComputedStyle;
const props = @import("../css/properties.zig");
const v = @import("../css/values.zig");
const ChunkArena = @import("../chunk_arena.zig").ChunkArena;

/// One property of one animation: its keyframes' offsets, computed values
/// (`n` of the property's computed type) and own timing functions (of the
/// `n - 1` intervals; null: the animation's).
pub const Track = struct {
    id: props.Id,
    n: u32,
    offs: [*]const f64,
    easings: [*]const ?v.Easing,
    vals: *const anyopaque,
};

/// Animation `index` of the base style's animation-name list.
pub const Anim = struct {
    index: u32,
    name: []const u8,
    /// In the order the properties are applied.
    tracks: []const Track,
};

pub const Entry = struct {
    /// Dropped entries stay in the map (their memory is used again when
    /// the element's entry is made anew).
    valid: bool = false,
    base: ComputedStyle,
    anims: []const Anim,
};

pub const AnimCache = struct {
    gpa: Allocator,
    /// The entries (their styles' and values' slices are in the arenas of
    /// the styles they were made with, which outlive the entries).
    arena: ChunkArena,
    map: std.AutoHashMapUnmanaged(*Node, *Entry) = .empty,
    /// The restyle under way only moves time on: entries may be used.
    tick: bool = false,
    /// Styles made from entries (for tests and benchmarks).
    hits: u64 = 0,
    /// Styles computed in full by restyles that only move time on (`tick`):
    /// such a restyle's styles can be used by what the cascade keeps (entries
    /// here, inherited values below the element), not only by the document's
    /// style map (see View.dropTickStyles).
    misses: u64 = 0,
    /// Guards the map (the workers of a complete computation enter their
    /// elements at once).
    locked: std.atomic.Value(bool) = .init(false),

    fn lock(ac: *AnimCache) void {
        while (ac.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn unlock(ac: *AnimCache) void {
        ac.locked.store(false, .release);
    }

    pub fn init(gpa: Allocator) AnimCache {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(ac: *AnimCache) void {
        ac.map.deinit(ac.gpa);
        ac.arena.deinit();
    }

    pub fn clear(ac: *AnimCache) void {
        if (ac.map.count() == 0 and ac.arena.queryUsed() == 0) return;
        ac.map.clearRetainingCapacity();
        ac.arena.reset();
    }

    /// The entry of `n`, if it has a valid one.
    pub fn get(ac: *AnimCache, n: *Node) ?*const Entry {
        ac.lock();
        defer ac.unlock();
        const e = ac.map.get(n) orelse return null;
        return if (e.valid) e else null;
    }

    pub fn drop(ac: *AnimCache, n: *Node) void {
        ac.lock();
        defer ac.unlock();
        if (ac.map.get(n)) |e| e.valid = false;
    }

    pub fn dropSubtree(ac: *AnimCache, n: *Node) void {
        if (ac.map.count() == 0) return;
        var it: ?*Node = n;
        while (it) |x| : (it = x.nextInTree(n)) ac.drop(x);
    }

    /// The entry of `n` to fill in (not valid yet).
    pub fn begin(ac: *AnimCache, n: *Node) !*Entry {
        ac.lock();
        defer ac.unlock();
        const gop = try ac.map.getOrPut(ac.gpa, n);
        if (!gop.found_existing) {
            gop.value_ptr.* = ac.arena.allocator().create(Entry) catch |err| {
                _ = ac.map.remove(n);
                return err;
            };
        }
        const e = gop.value_ptr.*;
        e.valid = false;
        e.anims = &.{};
        return e;
    }

    /// The memory the entries hold.
    pub fn bytes(ac: *const AnimCache) usize {
        return ac.arena.queryCapacity();
    }
};
