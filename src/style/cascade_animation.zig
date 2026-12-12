//! CSS animations in the cascade: keyframe values interpolated into an
//! element's style, and the animation cache of a live document.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const v = @import("../css/values.zig");
const props = @import("../css/properties.zig");
const Id = props.Id;
const color = @import("../css/color.zig");
const computed = @import("computed.zig");
const compute = @import("compute.zig");
const stylesheet = @import("stylesheet.zig");
const ComputedStyle = computed.ComputedStyle;
const RareStyle = computed.RareStyle;
const animate = @import("animate.zig");
const anim_cache = @import("anim_cache.zig");
const diff_mod = @import("diff.zig");
const Winner = @import("cascade.zig").Winner;
const Cascader = @import("cascader.zig").Cascader;
const styleEql = @import("cascade_restyle.zig").styleEql;

const Frame = struct { offset: f64, block: *const props.Block };

/// What computing a keyframe's value reads besides the element's base
/// style (see keyframeValue()).
const KeyframeCtx = struct {
    cx: *compute.Cx,
    win: *const [props.count]?Winner,
    parent: *const ComputedStyle,
};

/// An animation at its current progress, for animateProperty().
const AnimationAt = struct {
    frames: []const Frame,
    pr: animate.Progress,
    default_easing: v.Easing,
    composite: v.AnimationComposition,
};

pub fn findKeyframes(c: *Cascader, name: []const u8) ?*const stylesheet.Keyframes {
    var found: ?*const stylesheet.Keyframes = null;
    for (c.sheets) |sh| for (sh.keyframes) |*k| {
        if (std.mem.eql(u8, k.name, name)) found = k;
    };
    return found;
}

fn animatable(comptime id: Id) bool {
    @setEvalBranchQuota(100000);
    const name = @tagName(id);
    if (std.mem.startsWith(u8, name, "animation_") or std.mem.startsWith(u8, name, "transition_")) return false;
    // zlinter-disable-next-line require_exhaustive_enum_switch - every other property is animatable
    return switch (id) {
        .display, .will_change, .direction, .unicode_bidi, .writing_mode, .content, .color_scheme, .font_size => false,
        else => true,
    };
}

pub fn applyAnimations(c: *Cascader, node: ?*Node, s: *ComputedStyle, cx: *compute.Cx, win: *const [props.count]?Winner, parent: *const ComputedStyle) !void {
    // (The values before the animations: the rare ones too, which are
    // written in place.)
    var base = s.*;
    const base_rare = s.rare.*;
    base.rare = &base_rare;
    for (base.rare.animation_name, 0..) |name_opt, i| {
        const name = name_opt orelse continue;
        const kf = c.findKeyframes(name) orelse continue;
        // (The animation's own time on a live document's timeline.)
        const origin = node orelse c.pseudo_origin;
        const pseudo: u8 = if (node != null) 0 else c.pseudo_kind;
        const t = if (c.ctx.effects) |ef| (if (origin) |o| ef.animationTime(ef.ptr, o, pseudo, i, name) orelse c.ctx.time else c.ctx.time) else c.ctx.time;
        const pr = animate.progress(&base, i, t) orelse continue;
        const easing = base.rare.animation_timing_function[i % base.rare.animation_timing_function.len];
        const composite = base.rare.animation_composition[i % base.rare.animation_composition.len];
        var frames: std.ArrayList(Frame) = .empty;
        errdefer frames.deinit(c.arena);
        for (kf.frames) |fr| for (fr.offsets) |o| try frames.append(c.arena, .{ .offset = o, .block = fr.block });
        std.mem.sort(Frame, frames.items, {}, struct {
            fn lt(_: void, a: Frame, b: Frame) bool {
                return a.offset < b.offset;
            }
        }.lt);
        var present = std.StaticBitSet(props.count).initEmpty();
        for (frames.items) |fr| for (fr.block.decls) |d| present.set(@intFromEnum(d.id));
        inline for (@typeInfo(Id).@"enum".fields) |f| {
            const id: Id = @enumFromInt(f.value);
            if (comptime animatable(id)) {
                if (present.isSet(f.value)) try c.animateProperty(id, s, &base, .{ .cx = cx, .win = win, .parent = parent }, .{ .frames = frames.items, .pr = pr, .default_easing = easing, .composite = composite });
            }
        }
    }
    cx.style = s;
}

/// Enters `s`, the style of `node` before its animations and
/// transitions apply, in the animation cache, with the computed values
/// of its animations' keyframes (what applyAnimations() computes from
/// them at any time).
pub fn cacheAnimated(c: *Cascader, node: *Node, s: *const ComputedStyle, cx: *compute.Cx, win: *const [props.count]?Winner, parent: *const ComputedStyle) !void {
    const ac = c.ctx.anim_cache orelse return;
    // (Complete computations run on several threads: each enters its
    // elements from its own styles' memory.)
    const a = if (c.cache_full) c.arena else ac.arena.allocator();
    const e = try ac.begin(node);
    e.base = s.*;
    // (`s` is being resolved: its rare part is rare_buf.)
    const base_rare = try a.create(RareStyle);
    base_rare.* = s.rare.*;
    e.base.rare = base_rare;
    // (Computing every keyframe's values, not only the current ones,
    // must leave no trace a computation in full wouldn't: such
    // elements aren't cached.)
    const cq_before = c.cq_hit;
    const inherits_before = @atomicLoad(bool, &c.styles.inherits_own, .monotonic);
    c.cq_hit = false;
    defer c.cq_hit = cq_before;
    var anims: std.ArrayList(anim_cache.Anim) = .empty;
    errdefer anims.deinit(a);
    var frames: std.ArrayList(Frame) = .empty;
    defer frames.deinit(c.gpa);
    for (e.base.rare.animation_name, 0..) |name_opt, i| {
        const name = name_opt orelse continue;
        const kf = c.findKeyframes(name) orelse continue;
        frames.clearRetainingCapacity();
        for (kf.frames) |fr| for (fr.offsets) |o| try frames.append(c.gpa, .{ .offset = o, .block = fr.block });
        std.mem.sort(Frame, frames.items, {}, struct {
            fn lt(_: void, x: Frame, y: Frame) bool {
                return x.offset < y.offset;
            }
        }.lt);
        var present = std.StaticBitSet(props.count).initEmpty();
        for (frames.items) |fr| for (fr.block.decls) |d| present.set(@intFromEnum(d.id));
        var tracks: std.ArrayList(anim_cache.Track) = .empty;
        inline for (@typeInfo(Id).@"enum".fields) |f| {
            const id: Id = @enumFromInt(f.value);
            if (comptime animatable(id)) {
                if (present.isSet(f.value)) if (try c.cacheTrack(id, a, &e.base, .{ .cx = cx, .win = win, .parent = parent }, frames.items)) |t| try tracks.append(a, t);
            }
        }
        try anims.append(a, .{ .index = @intCast(i), .name = name, .tracks = tracks.items });
    }
    if (c.cq_hit) return;
    if (!inherits_before and @atomicLoad(bool, &c.styles.inherits_own, .monotonic)) {
        @atomicStore(bool, &c.styles.inherits_own, false, .monotonic);
        return;
    }
    e.anims = anims.items;
    e.valid = true;
}

/// The keyframes of property `id` in an animation's `frames`, as
/// animateProperty() lays them out, with their computed values.
pub fn cacheTrack(c: *Cascader, comptime id: Id, a: Allocator, base: *const ComputedStyle, kc: KeyframeCtx, frames: []const Frame) !?anim_cache.Track {
    const T = computed.Computed(id);
    const cx = kc.cx;
    var offs_buf: [64]f64 = undefined;
    var decls_buf: [64]?*const props.Declaration = undefined;
    var blocks_buf: [64]?*const props.Block = undefined;
    var n: usize = 0;
    for (frames) |fr| {
        for (fr.block.decls) |*d| if (d.id == id and n < 62) {
            if (n == 0 and fr.offset > 0) {
                offs_buf[0] = 0;
                decls_buf[0] = null;
                blocks_buf[0] = null;
                n = 1;
            }
            offs_buf[n] = fr.offset;
            decls_buf[n] = d;
            blocks_buf[n] = fr.block;
            n += 1;
        };
    }
    if (n == 0) return null;
    if (offs_buf[n - 1] < 1) {
        offs_buf[n] = 1;
        decls_buf[n] = null;
        blocks_buf[n] = null;
        n += 1;
    }
    if (n == 1) {
        offs_buf[1] = offs_buf[0];
        decls_buf[1] = decls_buf[0];
        blocks_buf[1] = blocks_buf[0];
        n = 2;
    }
    const offs_out = try a.dupe(f64, offs_buf[0..n]);
    const easings = try a.alloc(?v.Easing, n - 1);
    const vals = try a.alloc(T, n);
    for (0..n - 1) |k| {
        // The keyframe's own timing function.
        var own: ?v.Easing = null;
        if (blocks_buf[k]) |blk| for (blk.decls) |d| {
            if (d.id == .animation_timing_function and d.value == .specified) {
                const list = try compute.computeValue(.animation_timing_function, cx, d.value.specified.animation_timing_function);
                if (list.len > 0) own = list[0];
            }
        };
        easings[k] = own;
    }
    for (0..n) |k| vals[k] = try c.keyframeValue(id, base, kc, decls_buf[k]);
    return .{ .id = id, .n = @intCast(n), .offs = offs_out.ptr, .easings = easings.ptr, .vals = @ptrCast(vals.ptr) };
}

/// The style of `node` at the context's time from its cache entry: its
/// base with the animations and transitions applied, as resolve()
/// would (applyAnimations() and animateProperty() on the entry's
/// values), entered in the styles. Only for an element itself whose
/// matching, parent's style and context are what the entry was made
/// with. A style equal to `old` (the element's previous one) is `old`
/// itself: an animation that holds still takes no memory.
pub fn tickAnimated(c: *Cascader, e: *const anim_cache.Entry, node: *Node, old: *ComputedStyle) !*ComputedStyle {
    c.resolved += 1;
    if (c.ctx.anim_cache) |ac| ac.hits += 1;
    const s = &c.tmp_buf;
    s.* = e.base;
    s.ownRare(&c.rare_buf);
    const base = &e.base;
    for (e.anims) |an| {
        const i: usize = an.index;
        const t = if (c.ctx.effects) |ef| (ef.animationTime(ef.ptr, node, 0, i, an.name) orelse c.ctx.time) else c.ctx.time;
        const pr = animate.progress(base, i, t) orelse continue;
        const default_easing = base.rare.animation_timing_function[i % base.rare.animation_timing_function.len];
        const composite = base.rare.animation_composition[i % base.rare.animation_composition.len];
        for (an.tracks) |tr| {
            const n: usize = tr.n;
            // The interval containing the progress.
            const p = pr.p;
            var k: usize = 0;
            while (k + 2 < n and p >= tr.offs[k + 1]) k += 1;
            const span = tr.offs[k + 1] - tr.offs[k];
            const local = if (span > 0) (p - tr.offs[k]) / span else 1;
            const easing = tr.easings[k] orelse default_easing;
            const eased = easing.apply(local, pr.before);
            switch (tr.id) {
                inline else => |id| if (comptime animatable(id)) {
                    const name = @tagName(id);
                    const T = computed.FieldType(name);
                    const vals: [*]const T = @ptrCast(@alignCast(tr.vals));
                    var out: T = try animate.interp(T, vals[k], vals[k + 1], eased, c.arena);
                    out = try animate.compose(T, base.get(name), out, composite, c.arena);
                    s.ptr(name).* = out;
                },
            }
        }
    }
    if (c.ctx.effects) |ef| try ef.applyTransitions(ef.ptr, node, 0, s, c.arena);
    const st = if (styleEql(old, s)) old else blk: {
        const new = try c.arena.create(ComputedStyle);
        new.* = s.*;
        new.rare = if (diff_mod.deepEql(RareStyle, old.rare.*, s.rare.*)) old.rare else if (diff_mod.deepEql(RareStyle, base.rare.*, s.rare.*)) base.rare else try c.keepRare(s.rare, null);
        break :blk new;
    };
    try c.styles.map.put(c.arena, node, st);
    c.noteSubtree(node, st, &.{});
    return st;
}

pub fn animateProperty(c: *Cascader, comptime id: Id, s: *ComputedStyle, base: *const ComputedStyle, kc: KeyframeCtx, anim: AnimationAt) !void {
    const frames = anim.frames;
    const pr = anim.pr;
    const name = @tagName(id);
    const T = computed.FieldType(name);
    // Keyframes specifying the property (null: the underlying value).
    var offs_buf: [64]f64 = undefined;
    var decls_buf: [64]?*const props.Declaration = undefined;
    var blocks_buf: [64]?*const props.Block = undefined;
    var n: usize = 0;
    for (frames) |fr| {
        for (fr.block.decls) |*d| if (d.id == id and n < 62) {
            if (n == 0 and fr.offset > 0) {
                offs_buf[0] = 0;
                decls_buf[0] = null;
                blocks_buf[0] = null;
                n = 1;
            }
            offs_buf[n] = fr.offset;
            decls_buf[n] = d;
            blocks_buf[n] = fr.block;
            n += 1;
        };
    }
    if (n == 0) return;
    if (offs_buf[n - 1] < 1) {
        offs_buf[n] = 1;
        decls_buf[n] = null;
        blocks_buf[n] = null;
        n += 1;
    }
    if (n == 1) {
        offs_buf[1] = offs_buf[0];
        decls_buf[1] = decls_buf[0];
        blocks_buf[1] = blocks_buf[0];
        n = 2;
    }
    // The interval containing the progress.
    const p = pr.p;
    var k: usize = 0;
    while (k + 2 < n and p >= offs_buf[k + 1]) k += 1;
    const span = offs_buf[k + 1] - offs_buf[k];
    const local = if (span > 0) (p - offs_buf[k]) / span else 1;
    // The keyframe's own timing function, else the animation's.
    var easing = anim.default_easing;
    if (blocks_buf[k]) |blk| for (blk.decls) |d| {
        if (d.id == .animation_timing_function and d.value == .specified) {
            const list = try compute.computeValue(.animation_timing_function, kc.cx, d.value.specified.animation_timing_function);
            if (list.len > 0) easing = list[0];
        }
    };
    const eased = easing.apply(local, pr.before);
    const va = try c.keyframeValue(id, base, kc, decls_buf[k]);
    const vb = try c.keyframeValue(id, base, kc, decls_buf[k + 1]);
    var out: T = try animate.interp(T, va, vb, eased, c.arena);
    out = try animate.compose(T, base.get(name), out, anim.composite, c.arena);
    s.ptr(name).* = out;
}

/// The computed value of `id` with a keyframe declaration applied over
/// the element's own cascade (null: the underlying value).
pub fn keyframeValue(c: *Cascader, comptime id: Id, base: *const ComputedStyle, kc: KeyframeCtx, decl: ?*const props.Declaration) !computed.Computed(id) {
    const cx = kc.cx;
    const parent = kc.parent;
    const d = decl orelse return base.get(@tagName(id));
    if (d.value == .wide and (d.value.wide == .revert or d.value.wide == .revert_layer)) return base.get(@tagName(id));
    var tmp = base.*;
    // (A rare value goes in a rare part of its own.)
    var rare_buf: RareStyle = undefined;
    if (comptime computed.isRare(@tagName(id))) tmp.ownRare(&rare_buf);
    const saved = cx.style;
    cx.style = &tmp;
    defer cx.style = saved;
    var w2 = kc.win.*;
    w2[@intFromEnum(id)] = .{ .decl = d, .slot = 0 };
    if (id == .color) {
        return switch (try c.cascaded(.color, w2[@intFromEnum(Id.color)], &tmp)) {
            .specified => |sp| switch (sp.color) {
                .current => parent.color,
                else => sp.color.resolve(parent.color, tmp.dark),
            },
            .wide => |w| if (w == .initial) color.System.canvastext.color(tmp.dark) else parent.color,
            .none => base.color,
        };
    }
    try c.computeOne(id, cx, &w2, parent);
    return tmp.get(@tagName(id));
}
