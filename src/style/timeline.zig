//! A live document's timeline (CSS Animations and Transitions over time):
//! when each element's animations started (and where paused ones are held),
//! and the transitions running, which the cascade consults through
//! `effects()` (cascade.Effects). The View advances it and restyles only the
//! elements whose styles move with time.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const cascade = @import("cascade.zig");
const computed = @import("computed.zig");
const ComputedStyle = computed.ComputedStyle;
const props = @import("../css/properties.zig");
const Id = props.Id;
const v = @import("../css/values.zig");
const animate = @import("animate.zig");
const diff = @import("diff.zig");
const selector = @import("../css/selector.zig");

/// An animation of an element or one of its pseudo-elements (`pseudo`):
/// started at `start` (timeline seconds); paused at local time `hold`.
/// Its active phase is from `delay` to `end` in its local time; once a
/// style pass has seen it past its end (`done`) its effect no longer
/// changes.
pub const Anim = struct {
    index: u32,
    name: []const u8,
    pseudo: Pseudo = element,
    start: f64,
    hold: ?f64 = null,
    delay: f64 = 0,
    end: f64 = std.math.inf(f64),
    done: bool = false,

    /// Whether its effect changes with time now.
    fn running(a: Anim, now: f64) bool {
        return a.hold == null and !a.done and now - a.start >= a.delay;
    }
};

/// Which box of an element an animation or transition is on: the element
/// itself, or a pseudo-element (cascade.pseudoKey()).
const Pseudo = u8;
pub const element: Pseudo = 0;

/// A property transitioning from one computed value to another.
const Transition = struct {
    id: Id,
    pseudo: Pseudo = element,
    start: f64,
    dur: f64,
    easing: v.Easing,
    /// The values (of the property's computed type, in the timeline's
    /// value arena).
    from: *anyopaque,
    to: *anyopaque,
};

fn animatable(comptime id: Id) bool {
    @setEvalBranchQuota(1000000);
    const name = @tagName(id);
    if (std.mem.startsWith(u8, name, "animation_") or std.mem.startsWith(u8, name, "transition_")) return false;
    if (!@hasField(ComputedStyle, name) and !computed.isRare(name)) return false;
    // zlinter-disable-next-line require_exhaustive_enum_switch - every other property is animatable
    return switch (id) {
        .display, .will_change, .direction, .unicode_bidi, .writing_mode, .content, .color_scheme, .font_size => false,
        else => true,
    };
}

pub const Timeline = struct {
    gpa: Allocator,
    now: f64 = 0,
    anims: std.AutoHashMapUnmanaged(*Node, std.ArrayList(Anim)) = .empty,
    transitions: std.AutoHashMapUnmanaged(*Node, std.ArrayList(Transition)) = .empty,
    /// Transition values (reset when nothing transitions; compacted when
    /// it has grown while transitions overlap: compactValues).
    values: std.heap.ArenaAllocator,
    /// The values' size when last compacted.
    values_kept: usize = 0,
    /// Animation names (kept: animations outlive transitions), each once.
    names: std.StringHashMapUnmanaged(void) = .empty,
    names_arena: std.heap.ArenaAllocator,

    pub fn init(gpa: Allocator) Timeline {
        return .{ .gpa = gpa, .values = .init(gpa), .names_arena = .init(gpa) };
    }

    /// A copy of an animation name that lasts as long as the timeline.
    fn intern(t: *Timeline, name: []const u8) ![]const u8 {
        if (t.names.getKey(name)) |k| return k;
        const copy = try t.names_arena.allocator().dupe(u8, name);
        try t.names.put(t.gpa, copy, {});
        return copy;
    }

    pub fn deinit(t: *Timeline) void {
        var it = t.anims.valueIterator();
        while (it.next()) |l| l.deinit(t.gpa);
        t.anims.deinit(t.gpa);
        var tt = t.transitions.valueIterator();
        while (tt.next()) |l| l.deinit(t.gpa);
        t.transitions.deinit(t.gpa);
        t.values.deinit();
        t.names.deinit(t.gpa);
        t.names_arena.deinit();
    }

    pub fn effects(t: *const Timeline) cascade.Effects {
        return .{ .ptr = t, .animationTime = animationTime, .affects = affects, .applyTransitions = applyTransitions };
    }

    fn animationTime(ptr: *const anyopaque, node: *Node, pseudo: Pseudo, index: usize, name: []const u8) ?f64 {
        const t: *const Timeline = @ptrCast(@alignCast(ptr));
        const list = t.anims.get(node) orelse return 0;
        for (list.items) |a| if (a.pseudo == pseudo and a.index == index and std.mem.eql(u8, a.name, name)) {
            return a.hold orelse t.now - a.start;
        };
        // (Not seen yet: it starts now.)
        return 0;
    }

    fn affects(ptr: *const anyopaque, node: *Node) bool {
        const t: *const Timeline = @ptrCast(@alignCast(ptr));
        return t.anims.contains(node) or t.transitions.contains(node);
    }

    /// The running transitions: a property whose cascaded value is still
    /// the transition's target shows the interpolated value (a different
    /// cascaded value is a new target: left as it is, see restart()).
    fn applyTransitions(ptr: *const anyopaque, node: *Node, pseudo: Pseudo, s: *ComputedStyle, arena: Allocator) Allocator.Error!void {
        const t: *const Timeline = @ptrCast(@alignCast(ptr));
        const list = t.transitions.get(node) orelse return;
        for (list.items) |*tr| {
            if (tr.pseudo != pseudo) continue;
            const p = progressOf(tr, t.now);
            switch (tr.id) {
                inline else => |id| if (comptime animatable(id)) {
                    const name = @tagName(id);
                    const T = computed.FieldType(name);
                    const to: *const T = @ptrCast(@alignCast(tr.to));
                    if (diff.deepEql(T, s.get(name), to.*)) {
                        const from: *const T = @ptrCast(@alignCast(tr.from));
                        // (A copy in the style's arena: the transition's values go when
                        // transitions end, interp() can return them as they are.)
                        s.ptr(name).* = try deepCopy(T, try animate.interp(T, from.*, to.*, p, arena), arena);
                    }
                },
            }
        }
    }

    fn progressOf(tr: *const Transition, now: f64) f64 {
        if (now < tr.start) return 0;
        if (tr.dur <= 0) return 1;
        const x = std.math.clamp((now - tr.start) / tr.dur, 0, 1);
        return tr.easing.apply(x, false);
    }

    /// The elements whose styles change with time (for a style pass at
    /// `now`): those with running animations or transitions. Animations
    /// past their end are included once more (their effect ends, or stays
    /// as it is), then no longer.
    /// Marks the animations that have ended as done (after styles were
    /// computed anew at `now`, which shows them ended).
    pub fn markEnded(t: *Timeline) void {
        var it = t.anims.valueIterator();
        while (it.next()) |l| for (l.items) |*a| {
            if (a.running(t.now) and t.now - a.start >= a.end) a.done = true;
        };
    }

    pub fn moving(t: *Timeline, out: *std.ArrayList(*Node), gpa: Allocator) !void {
        var it = t.anims.iterator();
        while (it.next()) |e| {
            var any = false;
            for (e.value_ptr.items) |*a| if (a.running(t.now)) {
                any = true;
                if (t.now - a.start >= a.end) a.done = true;
            };
            if (any) try out.append(gpa, e.key_ptr.*);
        }
        const animated = out.items.len;
        if (t.transitions.count() == 0) return;
        // (Many of both: the animated ones in a set.)
        var seen: std.AutoHashMapUnmanaged(*Node, void) = .empty;
        defer seen.deinit(gpa);
        if (animated > 16 and t.transitions.count() > 16) {
            try seen.ensureTotalCapacity(gpa, @intCast(animated));
            for (out.items[0..animated]) |x| seen.putAssumeCapacity(x, {});
        }
        var tt = t.transitions.keyIterator();
        while (tt.next()) |n| {
            if (seen.count() > 0) {
                if (!seen.contains(n.*)) try out.append(gpa, n.*);
                continue;
            }
            for (out.items[0..animated]) |x| {
                if (x == n.*) break;
            } else try out.append(gpa, n.*);
        }
    }

    /// Whether styles change with time now (the host should keep making
    /// frames).
    pub fn active(t: *const Timeline) bool {
        if (t.transitions.count() > 0) return true;
        var it = t.anims.valueIterator();
        while (it.next()) |l| for (l.items) |a| if (a.running(t.now)) return true;
        return false;
    }

    /// The next time (timeline seconds) after `now` at which a style
    /// starts changing although nothing does now: a delayed animation
    /// starting. Null: none.
    pub fn nextWake(t: *const Timeline) ?f64 {
        var next: ?f64 = null;
        var it = t.anims.valueIterator();
        while (it.next()) |l| {
            anims: for (l.items) |a| {
                if (a.hold != null or a.done) continue :anims;
                const at = a.start + a.delay;
                if (at > t.now and (next == null or at < next.?)) next = at;
            }
        }
        return next;
    }

    /// Notes the animations of elements after a style pass (`nodes`):
    /// new ones start now, paused ones are held, removed ones dropped.
    pub fn syncAnimations(t: *Timeline, styles: *const cascade.Styles, nodes: []const *Node) !void {
        for (nodes) |n| try t.syncNode(styles, n);
    }

    /// Notes the animations of elements just inserted into the document
    /// (`nodes`, after a style pass): they start now, even where an element
    /// was in the document before (CSS Animations 1 §3).
    pub fn syncInserted(t: *Timeline, styles: *const cascade.Styles, nodes: []const *Node) !void {
        for (nodes) |n| {
            t.drop(n);
            try t.syncNode(styles, n);
        }
    }

    /// Drops the animations and transitions of an element removed from the
    /// document, and of its descendants.
    pub fn dropSubtree(t: *Timeline, n: *Node) void {
        var it: ?*Node = n;
        while (it) |x| : (it = x.nextInTree(n)) {
            t.drop(x);
            if (t.transitions.fetchRemove(x)) |kv| {
                var l = kv.value;
                l.deinit(t.gpa);
            }
        }
    }

    /// Drops the animations of elements no longer in the document (no
    /// longer styled).
    fn dropRemoved(t: *Timeline, styles: *const cascade.Styles) !void {
        var stale: std.ArrayList(*Node) = .empty;
        defer stale.deinit(t.gpa);
        var it = t.anims.keyIterator();
        while (it.next()) |n| if (styles.get(n.*) == null) try stale.append(t.gpa, n.*);
        for (stale.items) |n| t.drop(n);
    }

    /// syncAnimations() for every element (after a complete computation).
    pub fn syncAll(t: *Timeline, styles: *const cascade.Styles) !void {
        try t.dropRemoved(styles);
        var sit = styles.map.iterator();
        while (sit.next()) |e| {
            if (hasAnimations(styles, e.key_ptr.*) or t.anims.contains(e.key_ptr.*)) try t.syncNode(styles, e.key_ptr.*);
        }
    }

    /// Whether an element or one of its pseudo-elements names animations.
    fn hasAnimations(styles: *const cascade.Styles, n: *Node) bool {
        const s = styles.get(n) orelse return false;
        if (named(s)) return true;
        const ps = styles.pseudoOf(n);
        inline for (std.meta.fields(cascade.PseudoStyles)) |f| {
            if (@field(ps, f.name)) |x| if (named(x)) return true;
        }
        return false;
    }

    fn named(s: *const ComputedStyle) bool {
        for (s.rare.animation_name) |nm| if (nm != null) return true;
        return false;
    }

    /// Whether an element isn't rendered: it or an ancestor has display:
    /// none (its animations are cancelled, CSS Animations 1 §3).
    fn undisplayed(styles: *const cascade.Styles, n: *Node) bool {
        var it: ?*Node = n;
        while (it) |x| : (it = x.parent) {
            if (!x.isElement()) continue;
            const s = styles.get(x) orelse return false;
            if (s.display == .none) return true;
        }
        return false;
    }

    fn drop(t: *Timeline, n: *Node) void {
        if (t.anims.fetchRemove(n)) |kv| {
            var l = kv.value;
            l.deinit(t.gpa);
        }
    }

    fn syncNode(t: *Timeline, styles: *const cascade.Styles, n: *Node) !void {
        if (!hasAnimations(styles, n) or undisplayed(styles, n)) return t.drop(n);
        const gop = try t.anims.getOrPut(t.gpa, n);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        const list = gop.value_ptr;
        var keep: std.ArrayList(Anim) = .empty;
        errdefer keep.deinit(t.gpa);
        try t.syncStyle(list.items, &keep, styles.get(n).?, element);
        const ps = styles.pseudoOf(n);
        inline for (std.meta.fields(cascade.PseudoStyles)) |f| {
            if (@field(ps, f.name)) |x| try t.syncStyle(list.items, &keep, x, cascade.pseudoKey(@field(selector.PseudoElement, f.name)));
        }
        list.deinit(t.gpa);
        list.* = keep;
    }

    /// The animations of one style (an element's or a pseudo-element's),
    /// kept from `old` or starting now.
    fn syncStyle(t: *Timeline, old: []const Anim, keep: *std.ArrayList(Anim), s: *const ComputedStyle, pseudo: Pseudo) !void {
        for (s.rare.animation_name, 0..) |nm, i| {
            const name = nm orelse continue;
            const paused = s.rare.animation_play_state[i % s.rare.animation_play_state.len] == .paused;
            var found: ?Anim = null;
            for (old) |a| if (a.pseudo == pseudo and a.index == i and std.mem.eql(u8, a.name, name)) {
                found = a;
            };
            var a = found orelse Anim{ .index = @intCast(i), .name = try t.intern(name), .pseudo = pseudo, .start = t.now };
            if (paused and a.hold == null) a.hold = t.now - a.start;
            if (!paused) if (a.hold) |h| {
                a.start = t.now - h;
                a.hold = null;
            };
            const ph = animate.phases(s, i);
            a.delay = ph.delay;
            a.end = ph.end;
            if (t.now - a.start < a.end) a.done = false;
            try keep.append(t.gpa, a);
        }
    }

    /// Drops the transitions that have ended (their elements show their
    /// targets from now on); returns whether any did.
    pub fn expire(t: *Timeline, ended: *std.ArrayList(*Node), gpa: Allocator) !void {
        var it = t.transitions.iterator();
        while (it.next()) |e| {
            const l = e.value_ptr;
            var k: usize = 0;
            while (k < l.items.len) {
                if (t.now >= l.items[k].start + l.items[k].dur) {
                    _ = l.orderedRemove(k);
                    try ended.append(gpa, e.key_ptr.*);
                } else k += 1;
            }
        }
        for (ended.items) |n| if (t.transitions.getPtr(n)) |l| if (l.items.len == 0) {
            l.deinit(t.gpa);
            _ = t.transitions.remove(n);
        };
        if (t.transitions.count() == 0) {
            _ = t.values.reset(.retain_capacity);
            t.values_kept = 0;
        } else if (t.values.queryCapacity() > @max(256 * 1024, 4 * t.values_kept)) try t.compactValues();
    }

    /// The running transitions' values copied into a new arena (the old one,
    /// with the values of transitions gone, freed).
    fn compactValues(t: *Timeline) !void {
        var fresh: std.heap.ArenaAllocator = .init(t.gpa);
        errdefer fresh.deinit();
        const a = fresh.allocator();
        var it = t.transitions.valueIterator();
        while (it.next()) |l| for (l.items) |*tr| switch (tr.id) {
            inline else => |id| if (comptime animatable(id)) {
                const T = computed.FieldType(@tagName(id));
                const fp = try a.create(T);
                fp.* = try deepCopy(T, @as(*const T, @ptrCast(@alignCast(tr.from))).*, a);
                const tp = try a.create(T);
                tp.* = try deepCopy(T, @as(*const T, @ptrCast(@alignCast(tr.to))).*, a);
                tr.from = @ptrCast(fp);
                tr.to = @ptrCast(tp);
            },
        };
        t.values.deinit();
        t.values = fresh;
        t.values_kept = t.values.queryCapacity();
    }

    /// Starts (or retargets) the transitions of an element whose style
    /// changed from `old` to `new` (both as computed with the running
    /// transitions applied). Returns whether any started.
    pub fn startTransitions(t: *Timeline, n: *Node, pseudo: Pseudo, old: *const ComputedStyle, new: *const ComputedStyle) !bool {
        var started = false;
        const list = new.rare.transition_property;
        if (list.len == 0) return false;
        // (No duration: none starts, and with none running for the element
        // none ends. The usual case, cheaper than comparing every
        // animatable property.)
        if (!t.transitions.contains(n)) {
            for (new.rare.transition_duration) |d| {
                if (d > 0) break;
            } else return false;
        }
        // Every property that changed and that a transition-property entry
        // names (the last entry naming it wins).
        inline for (comptime std.meta.tags(Id)) |id| if (comptime animatable(id)) {
            const name = @tagName(id);
            const T = computed.FieldType(name);
            const running = t.find(n, pseudo, id);
            const before = old.get(name);
            const after = new.get(name);
            // The target: the new cascaded value (a running transition's
            // when it still applies).
            const changed = if (running) |tr| blk: {
                // (The transition still showing: same target.)
                const interp_now = try animate.interp(T, @as(*const T, @ptrCast(@alignCast(tr.from))).*, @as(*const T, @ptrCast(@alignCast(tr.to))).*, progressOf(tr, t.now), t.values.allocator());
                break :blk !diff.deepEql(T, after, interp_now) and !diff.deepEql(T, after, @as(*const T, @ptrCast(@alignCast(tr.to))).*);
            } else !diff.deepEql(T, before, after);
            if (changed) {
                if (timing(new, id)) |tm| {
                    const from_v: T = if (running) |tr| try animate.interp(T, @as(*const T, @ptrCast(@alignCast(tr.from))).*, @as(*const T, @ptrCast(@alignCast(tr.to))).*, progressOf(tr, t.now), t.values.allocator()) else before;
                    try t.put(n, pseudo, id, .{ from_v, after }, tm);
                    started = true;
                } else if (running != null) t.remove(n, pseudo, id);
            }
        };
        return started;
    }

    const Timing = struct { dur: f64, delay: f64, easing: v.Easing };

    /// The transition timing for a property (null: it doesn't transition).
    fn timing(s: *const ComputedStyle, comptime id: Id) ?Timing {
        var result: ?Timing = null;
        for (s.rare.transition_property, 0..) |tp, i| {
            const applies = switch (tp) {
                .none => false,
                .all => true,
                .name => |nm| namesProperty(nm, id),
            };
            if (!applies) continue;
            const dur: f64 = s.rare.transition_duration[i % s.rare.transition_duration.len];
            const delay: f64 = s.rare.transition_delay[i % s.rare.transition_delay.len];
            const easing = s.rare.transition_timing_function[i % s.rare.transition_timing_function.len];
            result = if (dur + delay > 0 and dur > 0) .{ .dur = dur, .delay = delay, .easing = easing } else null;
        }
        return result;
    }

    fn namesProperty(name: []const u8, comptime id: Id) bool {
        if (props.fromName(name)) |x| if (x == id) return true;
        if (props.shorthandFromName(name)) |sh| for (props.longhands(sh)) |l| if (l == id) return true;
        return false;
    }

    fn find(t: *const Timeline, n: *Node, pseudo: Pseudo, id: Id) ?*const Transition {
        const l = t.transitions.getPtr(n) orelse return null;
        for (l.items) |*tr| if (tr.id == id and tr.pseudo == pseudo) return tr;
        return null;
    }

    fn remove(t: *Timeline, n: *Node, pseudo: Pseudo, id: Id) void {
        const l = t.transitions.getPtr(n) orelse return;
        for (l.items, 0..) |tr, k| if (tr.id == id and tr.pseudo == pseudo) {
            _ = l.orderedRemove(k);
            break;
        };
        // (An element with none left isn't transitioning: kept, it would
        // keep the clock going.)
        if (l.items.len == 0) {
            l.deinit(t.gpa);
            _ = t.transitions.remove(n);
        }
    }

    /// Starts a transition of property `id` between `ends` (from, to).
    fn put(t: *Timeline, n: *Node, pseudo: Pseudo, comptime id: Id, ends: [2]computed.FieldType(@tagName(id)), tm: Timing) !void {
        const T = computed.FieldType(@tagName(id));
        t.remove(n, pseudo, id);
        const a = t.values.allocator();
        const fp = try a.create(T);
        fp.* = try deepCopy(T, ends[0], a);
        const tp = try a.create(T);
        tp.* = try deepCopy(T, ends[1], a);
        const gop = try t.transitions.getOrPut(t.gpa, n);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(t.gpa, .{ .id = id, .pseudo = pseudo, .start = t.now + tm.delay, .dur = tm.dur, .easing = tm.easing, .from = @ptrCast(fp), .to = @ptrCast(tp) });
    }
};

/// A copy of a computed value whose slices and pointers are copied too
/// (transition values outlive the styles they came from).
fn deepCopy(comptime T: type, val: T, a: Allocator) Allocator.Error!T {
    switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => {
                if (p.child == u8) return try a.dupe(u8, val);
                const out = try a.alloc(p.child, val.len);
                for (val, out) |x, *o| o.* = try deepCopy(p.child, x, a);
                return out;
            },
            .one => {
                if (@typeInfo(p.child) == .@"opaque" or @typeInfo(p.child) == .@"fn") return val;
                const o = try a.create(p.child);
                o.* = try deepCopy(p.child, val.*, a);
                return o;
            },
            .many, .c => return val,
        },
        .optional => |o| return if (val) |x| try deepCopy(o.child, x, a) else null,
        .array => |arr| {
            var out: T = val;
            for (val, 0..) |x, i| out[i] = try deepCopy(arr.child, x, a);
            return out;
        },
        .@"struct" => |s| {
            if (s.layout == .@"packed") return val;
            var out: T = val;
            inline for (s.fields) |f| @field(out, f.name) = try deepCopy(f.type, @field(val, f.name), a);
            return out;
        },
        .@"union" => |u| {
            if (u.tag_type == null) return val;
            switch (val) {
                inline else => |x, tag| return @unionInit(T, @tagName(tag), try deepCopy(@TypeOf(x), x, a)),
            }
        },
        else => return val,
    }
}
