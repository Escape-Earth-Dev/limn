//! Style resolution with container queries: @container rules depend on the
//! laid-out sizes of their query containers, so styles are computed, the
//! document is laid out once to measure the containers, and the styles are
//! computed again with those sizes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const cascade = @import("cascade.zig");
const Stylesheet = @import("stylesheet.zig").Stylesheet;
const layout = @import("../layout/layout.zig");
const unit = @import("../layout/unit.zig");
const text_mod = @import("../text.zig");
const diff = @import("diff.zig");

/// Whether any rule is conditional on a container query.
fn hasContainerRules(sheets: []const *const Stylesheet) bool {
    for (sheets) |s| for (s.rules) |r| {
        if (r.containers.len > 0) return true;
    };
    return false;
}

const SizeMap = std.AutoHashMapUnmanaged(*Node, [2]f32);
/// Containers whose contents can't change any container's size (see
/// layout.LayoutResult.sealed).
/// The value: false for sealed containers, true for subtrees left out of
/// the measurement where no float may appear.
const NodeSet = std.AutoHashMapUnmanaged(*Node, bool);

fn sizeOf(ptr: *const anyopaque, node: *Node) ?[2]f32 {
    const map: *const SizeMap = @ptrCast(@alignCast(ptr));
    return map.get(node);
}

/// Computes the styles of a document, evaluating container queries
/// against a first layout pass. `scratch` holds the container sizes and
/// must outlive the returned styles.
pub fn computeDocument(in: Inputs, ctx_in: cascade.Context) !cascade.Styles {
    const gpa = in.gpa;
    var k = try computeKept(in, ctx_in);
    // The final styles keep pointers to first-pass ones: they take over
    // their memory.
    if (k.owns_index) k.index.?.deinit();
    if (k.owns_measure) k.measure.?.destroy();
    if (k.first) |*f| {
        errdefer k.deinit();
        const s = &k.styles;
        try s.worker_arenas.ensureUnusedCapacity(gpa, f.worker_arenas.items.len + 1);
        s.worker_arenas.appendAssumeCapacity(f.arena);
        s.worker_arenas.appendSliceAssumeCapacity(f.worker_arenas.items);
        f.worker_arenas.deinit(gpa);
    }
    return k.styles;
}

/// The second pass: the first-pass styles with the container-dependent
/// elements' subtrees restyled against the measured sizes (every other
/// element computes the same in both passes). The result keeps pointers
/// into `first`.
fn secondPass(gpa: Allocator, doc: *dom.Document, sheets: []const *const Stylesheet, ctx: cascade.Context, first: *const cascade.Styles) !cascade.Styles {
    if (first.container_dependent) |deps| {
        var seeds: std.ArrayList(cascade.Seed) = .empty;
        defer seeds.deinit(gpa);
        for (deps) |d| try seeds.append(gpa, .{ .node = d, .subtree = false });
        if (try cascade.restyleSeeds(.{ .gpa = gpa, .doc = doc, .sheets = sheets, .ctx = ctx }, first, seeds.items, null)) |s| return s;
    }
    return cascade.computeDocument(gpa, doc, sheets, ctx);
}

/// Styles kept for restyling after state changes: the final styles and,
/// with container queries, the first-pass styles and the measured
/// container sizes they were evaluated against.
pub const Kept = struct {
    styles: cascade.Styles,
    first: ?cascade.Styles = null,
    sizes: ?*SizeMap = null,
    /// The state the styles were computed for.
    state: @import("../css/selector.zig").State = .{},
    /// The selector index of the sheets, shared by the styles restyled
    /// from these (owned by the computeKept() result).
    index: ?*cascade.RuleIndex = null,
    owns_index: bool = false,
    /// For a restyle() result: the elements whose (final) styles differ
    /// from the ones restyled; null when unknown (computed in full).
    changed: ?[]const *dom.Node = null,
    /// Made by an animation frame that changed nothing but the styles of
    /// what animates, taken from the animation cache (set by the View: see
    /// View.dropTickStyles).
    tick: bool = false,
    /// The sealed containers of the measurement of `sizes`.
    sealed: ?*NodeSet = null,
    /// The measuring layout of `sizes` (relaid out after mutations; owned
    /// by the Kept that measured it).
    measure: ?*Measure = null,
    owns_measure: bool = false,
    /// Known: no element's container-type is other than normal (and
    /// `first` is null).
    no_containers: bool = false,

    pub fn deinit(k: *Kept) void {
        if (k.changed) |c| k.styles.arena.child.free(c);
        k.styles.deinit();
        if (k.first) |*f| f.deinit();
        if (k.owns_index) k.index.?.deinit();
        if (k.owns_measure) k.measure.?.destroy();
    }
};

/// A measuring layout kept for relayouts (layout.relayoutDocument takes
/// over its boxes: `used` then).
const Measure = struct {
    gpa: Allocator,
    arena: @import("../chunk_arena.zig").ChunkArena,
    result: layout.LayoutResult,
    /// The first-pass styles it was laid out with (a view of them).
    styles: cascade.Styles,
    /// Relayouts since a complete one (each holds on to parts of the
    /// earlier ones).
    chain: u32 = 0,
    used: bool = false,

    fn destroy(m: *Measure) void {
        m.arena.deinit();
        m.gpa.destroy(m);
    }
};

/// Relayouts of a measuring layout before one is made anew.
const max_measure_chain = 32;

/// Whether measuring layouts may leave out the contents of innermost
/// containers (layout.Viewport.measure_containers); for testing.
// zlinter-disable-next-line no_global_vars - debug knob the harness sets from its command line (--full-measure)
pub var measure_mode = true;

/// What a style computation reads besides the context.
pub const Inputs = struct {
    gpa: Allocator,
    /// Holds the container sizes; outlives the styles.
    scratch: Allocator,
    doc: *dom.Document,
    sheets: []const *const Stylesheet,
    text: ?text_mod.TextBackend,
    images: ?text_mod.ImageBackend,

    fn measuring(in: Inputs, ctx: cascade.Context, tb: text_mod.TextBackend) Measuring {
        return .{ .gpa = in.gpa, .scratch = in.scratch, .doc = in.doc, .ctx = ctx, .tb = tb, .images = in.images };
    }
};

/// What a measuring layout reads besides the first-pass styles.
const Measuring = struct {
    gpa: Allocator,
    scratch: Allocator,
    doc: *dom.Document,
    ctx: cascade.Context,
    tb: text_mod.TextBackend,
    images: ?text_mod.ImageBackend,
};

/// computeDocument(), keeping what restyle() needs.
pub fn computeKept(in: Inputs, ctx_given: cascade.Context) !Kept {
    var k = try computeKeptIndexed(in, ctx_given);
    k.owns_index = ctx_given.rule_index == null;
    return k;
}

fn computeKeptIndexed(in: Inputs, ctx_given: cascade.Context) !Kept {
    const gpa = in.gpa;
    const doc = in.doc;
    const sheets = in.sheets;
    var ctx_in = ctx_given;
    if (ctx_in.rule_index == null) ctx_in.rule_index = try cascade.RuleIndex.build(gpa, sheets);
    errdefer if (ctx_given.rule_index == null) ctx_in.rule_index.?.deinit();
    const index = ctx_in.rule_index.?;
    var first = try cascade.computeDocument(gpa, doc, sheets, ctx_in);
    const tb = in.text orelse return .{ .styles = first, .state = ctx_in.state, .index = index };
    if (!hasContainerRules(sheets)) {
        var any = false;
        var sit = first.map.valueIterator();
        while (sit.next()) |st| if (st.*.container_type != .normal) {
            any = true;
            break;
        };
        if (!any) return .{ .styles = first, .state = ctx_in.state, .index = index, .no_containers = true };
    }
    // Nothing depends on container sizes: the second pass would compute
    // the same styles.
    if (first.container_dependent) |deps| if (deps.len == 0) return .{ .styles = first, .state = ctx_in.state, .index = index };
    errdefer first.deinit();
    var sealed: ?*NodeSet = null;
    var kept_measure: ?*Measure = null;
    const map = try measureKept(in.measuring(ctx_in, tb), &first, &sealed, null, &.{}, &kept_measure);
    errdefer if (kept_measure) |m| m.destroy();
    var ctx = ctx_in;
    ctx.containers = .{ .ptr = map, .size = sizeOf };
    return .{ .styles = try secondPass(gpa, doc, sheets, ctx, &first), .first = first, .sizes = map, .state = ctx_in.state, .index = index, .sealed = sealed, .measure = kept_measure, .owns_measure = kept_measure != null };
}

/// The content-box sizes of the size containers in a layout with the
/// first-pass styles (with `trim`, leaving out what can't change them).
fn measure(mi: Measuring, first: *const cascade.Styles, trim: bool) !*SizeMap {
    return measureSealed(mi, first, trim, null);
}

fn measureSealed(mi: Measuring, first: *const cascade.Styles, trim: bool, sealed_out: ?*?*NodeSet) !*SizeMap {
    var arena = std.heap.ArenaAllocator.init(mi.gpa);
    defer arena.deinit();
    // The trimmed layout is small: threads would cost more than they save.
    const res = try layout.layoutDocument(arena.allocator(), mi.doc, first, .{ .width = mi.ctx.viewport_width, .height = mi.ctx.viewport_height, .io = if (trim) null else mi.ctx.io, .measure_containers = trim }, mi.tb, mi.images);
    return sizesOf(mi.scratch, first, &res, sealed_out);
}

/// measureSealed() (trimmed), keeping the layout (`out`) and, with `prev`
/// (its boxes taken over), relaying it out after the mutations `muts`.
fn measureKept(mi: Measuring, first: *const cascade.Styles, sealed_out: *?*NodeSet, prev: ?*Measure, muts: []const cascade.Mutation, out: *?*Measure) !*SizeMap {
    if (!measure_mode) return measureSealed(mi, first, false, sealed_out);
    const gpa = mi.gpa;
    const doc = mi.doc;
    const tb = mi.tb;
    const images = mi.images;
    const m = try gpa.create(Measure);
    // zlinter-disable-next-line no_undefined - assigned below by layoutDocument or relayoutDocument before any read
    m.* = .{ .gpa = gpa, .arena = .init(gpa), .result = undefined, .styles = first.* };
    errdefer m.destroy();
    const a = m.arena.allocator();
    const vp: layout.Viewport = .{ .width = mi.ctx.viewport_width, .height = mi.ctx.viewport_height, .measure_containers = true, .io = mi.ctx.io };
    const base: ?*Measure = if (prev) |p| (if (!p.used and p.chain < max_measure_chain) p else null) else null;
    if (base) |p| {
        var touched: std.ArrayList(*dom.Node) = .empty;
        for (muts) |mu| switch (mu) {
            .inserted => |n| if (n.parent) |par| try touched.append(a, par),
            .removed => |par| try touched.append(a, par),
            .text => |t| try touched.append(a, t),
        };
        p.used = true;
        m.result = try layout.relayoutDocument(a, .{ .doc = doc, .styles = first, .viewport = vp, .text = tb, .images = images }, .{ .prev = &p.result, .prev_styles = &p.styles, .touched = touched.items });
        m.chain = p.chain + 1;
    } else m.result = try layout.layoutDocument(a, doc, first, vp, tb, images);
    const map = try sizesOf(mi.scratch, first, &m.result, sealed_out);
    out.* = m;
    return map;
}

/// The container sizes of a measuring layout (and its sealed set).
fn sizesOf(scratch: Allocator, first: *const cascade.Styles, res: *const layout.LayoutResult, sealed_out: ?*?*NodeSet) !*SizeMap {
    const map = try scratch.create(SizeMap);
    map.* = .empty;
    if (res.viewport.measure_containers) {
        try map.ensureTotalCapacity(scratch, @intCast(res.containers.len));
        for (res.containers) |b| {
            const n = b.node.?;
            if (res.boxes.get(n) != b) continue;
            try map.put(scratch, n, .{ unit.toPx(b.contentWidth()), unit.toPx(b.contentHeight()) });
        }
    } else {
        var it = res.boxes.iterator();
        while (it.next()) |e| {
            const s = first.get(e.key_ptr.*) orelse continue;
            if (s.container_type == .normal) continue;
            const b = e.value_ptr.*;
            try map.put(scratch, e.key_ptr.*, .{ unit.toPx(b.contentWidth()), unit.toPx(b.contentHeight()) });
        }
    }
    if (sealed_out) |out| {
        const set = try scratch.create(NodeSet);
        set.* = .empty;
        try set.ensureTotalCapacity(scratch, @intCast(res.sealed.len + res.dropped.len));
        for (res.sealed) |n| try set.put(scratch, n, false);
        for (res.dropped) |n| try set.put(scratch, n, true);
        out.* = set;
    }
    return map;
}

/// Testing: measures the containers with and without trimming; the
/// number of containers and of those measuring differently (widths, and
/// heights of block-size containers).
pub fn checkMeasure(gpa: Allocator, doc: *dom.Document, sheets: []const *const Stylesheet, ctx: cascade.Context, tb: text_mod.TextBackend, images: ?text_mod.ImageBackend) ![2]usize {
    var first = try cascade.computeDocument(gpa, doc, sheets, ctx);
    defer first.deinit();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const mi: Measuring = .{ .gpa = gpa, .scratch = scratch.allocator(), .doc = doc, .ctx = ctx, .tb = tb, .images = images };
    const full = try measure(mi, &first, false);
    const trimmed = try measure(mi, &first, true);
    var bad: usize = 0;
    var it = full.iterator();
    while (it.next()) |e| {
        const t = trimmed.get(e.key_ptr.*) orelse {
            bad += 1;
            continue;
        };
        const st = first.get(e.key_ptr.*).?;
        if (t[0] != e.value_ptr[0] or (st.container_type == .size and t[1] != e.value_ptr[1])) bad += 1;
    }
    if (trimmed.count() != full.count()) bad += 1;
    return .{ full.count(), bad };
}

/// One style pass for a new state: incremental when only the dynamic
/// state (hover, active, focus, target) changed (see cascade.restyleState;
/// `changed` then receives the changed elements and the result's
/// `incremental` is set), else complete.
fn pass(gpa: Allocator, doc: *dom.Document, sheets: []const *const Stylesheet, ctx: cascade.Context, prev: *const cascade.Styles, prev_state: anytype, changed: *std.ArrayList(*dom.Node)) !struct { styles: cascade.Styles, incremental: bool } {
    var same_rest = prev_state;
    same_rest.hover = ctx.state.hover;
    same_rest.active = ctx.state.active;
    same_rest.hover_control = ctx.state.hover_control;
    same_rest.active_control = ctx.state.active_control;
    same_rest.focus = ctx.state.focus;
    same_rest.focus_visible = ctx.state.focus_visible;
    same_rest.target = ctx.state.target;
    if (std.meta.eql(same_rest, ctx.state)) {
        if (try cascade.restyleState(.{ .gpa = gpa, .doc = doc, .sheets = sheets, .ctx = ctx }, prev, prev_state, changed)) |s| return .{ .styles = s, .incremental = true };
    }
    return .{ .styles = try cascade.computeDocument(gpa, doc, sheets, ctx), .incremental = false };
}

/// A Kept's `changed` list (allocated with the styles' allocator, freed
/// with the Kept; not in the styles' arena, whose state the returned copy
/// of the styles carries).
fn keptChanged(styles: *const cascade.Styles, changed: []const *dom.Node) !?[]const *dom.Node {
    return try styles.arena.child.dupe(*dom.Node, changed);
}

/// The styles for a new state (`ctx_in.state`) without the measuring
/// layout, when that layout would be the same: the new first-pass styles
/// differ from the kept ones in paint-only properties, so the containers
/// measure the same. Null: compute them in full (computeKept).
pub fn restyle(gpa: Allocator, doc: *dom.Document, sheets: []const *const Stylesheet, ctx_given: cascade.Context, prev: *const Kept) !?Kept {
    var ctx_in = ctx_given;
    if (ctx_in.rule_index == null) ctx_in.rule_index = prev.index;
    var changed: std.ArrayList(*dom.Node) = .empty;
    defer changed.deinit(gpa);
    const prev_first = prev.first orelse {
        // No container queries: one pass, as computeKept does.
        var p = try pass(gpa, doc, sheets, ctx_in, &prev.styles, prev.state, &changed);
        errdefer p.styles.deinit();
        return .{ .styles = p.styles, .state = ctx_in.state, .index = prev.index, .changed = if (p.incremental) try keptChanged(&p.styles, changed.items) else null };
    };
    var p1 = try pass(gpa, doc, sheets, ctx_in, &prev_first, prev.state, &changed);
    errdefer p1.styles.deinit();
    if (!sameLayoutInputs(&prev_first, &p1.styles, if (p1.incremental) changed.items else null)) {
        p1.styles.deinit();
        return null;
    }
    var ctx = ctx_in;
    ctx.containers = .{ .ptr = prev.sizes.?, .size = sizeOf };
    ctx.first_pass = &p1.styles;
    changed.clearRetainingCapacity();
    var p2 = try pass(gpa, doc, sheets, ctx, &prev.styles, prev.state, &changed);
    errdefer p2.styles.deinit();
    return .{ .styles = p2.styles, .first = p1.styles, .sizes = prev.sizes, .state = ctx_in.state, .index = prev.index, .changed = if (p2.incremental) try keptChanged(&p2.styles, changed.items) else null, .sealed = prev.sealed, .measure = prev.measure };
}

/// Whether two style sets differ at most in paint-only properties (only
/// the elements `changed` can differ, when given).
fn sameLayoutInputs(a: *const cascade.Styles, b: *const cascade.Styles, changed: ?[]const *dom.Node) bool {
    if (a.map.count() != b.map.count()) return false;
    if (changed) |list| {
        for (list) |n| if (!sameLayoutInputsOf(a, b, n)) return false;
        return true;
    }
    var it = a.map.iterator();
    while (it.next()) |e| if (!sameLayoutInputsOf(a, b, e.key_ptr.*)) return false;
    return true;
}

fn sameLayoutInputsOf(a: *const cascade.Styles, b: *const cascade.Styles, n: *dom.Node) bool {
    const sa = a.get(n) orelse return b.get(n) == null;
    const sb = b.get(n) orelse return false;
    const control = n.isHtml(.input) or n.isHtml(.button) or n.isHtml(.select) or n.isHtml(.textarea) or n.isHtml(.meter) or n.isHtml(.progress) or n.isHtml(.option) or n.isHtml(.optgroup);
    if (diff.classify(sa, sb, control) == .layout) return false;
    const pa = a.pseudoOf(n);
    const pb = b.pseudoOf(n);
    inline for (.{ "before", "after", "marker", "placeholder", "first_line", "first_letter", "selection", "file_selector_button", "details_content", "backdrop" }) |name| {
        const x = @field(pa, name);
        const y = @field(pb, name);
        if ((x == null) != (y == null)) return false;
        if (x) |px| if (diff.classify(px, y.?, control) == .layout) return false;
    }
    return true;
}

/// A change of what styles depend on, restyled by restyleChange().
pub const Change = union(enum) {
    /// DOM mutations (cascade.restyleMutations).
    muts: []const cascade.Mutation,
    /// An attribute whose only effect on styles is through selectors and
    /// the element's own declarations: class, id, style, data-*...
    /// (cascade.restyleAttribute).
    /// `old`: the value before, when known (see
    /// cascade.restyleAttributeFrom).
    attr: struct { element: *dom.Node, name: []const u8, old: ?[]const u8 = null },
    /// Several such attribute changes, restyled together
    /// (cascade.restyleAttributes).
    attrs: []const cascade.AttrChange,
    /// Anything below these elements (cascade.restyleRoots).
    roots: []const *dom.Node,
    /// The animations and transitions of these elements have moved on: their
    /// own declarations apply differently, no selector matches differently.
    moving: []const *dom.Node,
    /// The dynamic state changed from this one to the context's
    /// (cascade.restyleState).
    state: @import("../css/selector.zig").State,
    /// Form controls whose state (checkedness, value) changed
    /// (cascade.restyleFormState).
    form: []const *dom.Node,

    fn restyle(ch: Change, in: Inputs, ctx: cascade.Context, prev: *const cascade.Styles, changed: ?*std.ArrayList(*dom.Node)) !?cascade.Styles {
        const gpa = in.gpa;
        const ri: cascade.RestyleInputs = .{ .gpa = gpa, .doc = in.doc, .sheets = in.sheets, .ctx = ctx };
        return switch (ch) {
            .muts => |m| cascade.restyleMutations(ri, prev, m, changed),
            .attr => |a| cascade.restyleAttributeFrom(ri, prev, a.element, a.name, a.old, changed),
            .attrs => |l| cascade.restyleAttributes(ri, prev, l, changed),
            .roots => |r| blk: {
                var seeds: std.ArrayList(cascade.Seed) = .empty;
                defer seeds.deinit(gpa);
                for (r) |n| try seeds.append(gpa, .{ .node = n, .subtree = true });
                break :blk cascade.restyleSeeds(ri, prev, seeds.items, changed);
            },
            .moving => |r| blk: {
                var seeds: std.ArrayList(cascade.Seed) = .empty;
                defer seeds.deinit(gpa);
                for (r) |n| try seeds.append(gpa, .{ .node = n, .subtree = false });
                break :blk cascade.restyleSeeds(ri, prev, seeds.items, changed);
            },
            .state => |old| cascade.restyleState(ri, prev, old, changed),
            .form => |els| cascade.restyleFormState(ri, prev, els, changed),
        };
    }

    fn mutations(ch: Change) []const cascade.Mutation {
        return if (ch == .muts) ch.muts else &.{};
    }
};

/// computeKept() after the mutations `muts` of the document, from `prev`
/// (computed before them): see restyleChange().
pub fn restyleMutations(in: Inputs, ctx_given: cascade.Context, prev: *const Kept, muts: []const cascade.Mutation) !Kept {
    return restyleChange(in, ctx_given, prev, .{ .muts = muts });
}

/// computeKept() after a change, from `prev` (computed before it): the
/// styles are restyled incrementally, the containers measured again (their
/// measuring layout relaid out) and the second pass restyled from the
/// previous one when no container changed size (else from the new first
/// pass). Never null (computed in full when needed). For state changes,
/// `ctx_given.state` is the new state. The result's `changed` lists the
/// elements whose styles changed when known.
pub fn restyleChange(in: Inputs, ctx_given: cascade.Context, prev: *const Kept, change: Change) !Kept {
    const gpa = in.gpa;
    const sheets = in.sheets;
    const doc = in.doc;
    const text = in.text;
    const muts = change.mutations();
    var ctx_in = ctx_given;
    if (ctx_in.rule_index == null) ctx_in.rule_index = prev.index;
    var changed2: std.ArrayList(*dom.Node) = .empty;
    defer changed2.deinit(gpa);
    const prev_first = prev.first orelse {
        if (try change.restyle(in, ctx_in, &prev.styles, &changed2)) |s| {
            // Container queries may have appeared (new container-type).
            const appeared = blk: {
                if (hasContainerRules(sheets)) break :blk true;
                for (changed2.items) |n| if (s.get(n)) |st| if (st.container_type != .normal) break :blk true;
                // (Inserted elements aren't all among the changed ones.)
                if (muts.len > 0) {
                    if (prev.no_containers) {
                        // (The others are styled as before, or changed.)
                        for (muts) |m| if (m == .inserted) {
                            const top = m.inserted;
                            var x: ?*dom.Node = top;
                            while (x) |n| : (x = n.nextInTree(top)) if (s.get(n)) |st| if (st.container_type != .normal) break :blk true;
                        };
                    } else {
                        var sit = s.map.valueIterator();
                        while (sit.next()) |st| if (st.*.container_type != .normal) break :blk true;
                    }
                }
                break :blk false;
            };
            if (!appeared) {
                var s1 = s;
                errdefer s1.deinit();
                return .{ .styles = s1, .state = ctx_in.state, .index = prev.index, .changed = try keptChanged(&s1, changed2.items), .no_containers = muts.len > 0 or prev.no_containers };
            }
            var s2 = s;
            s2.deinit();
        }
        return computeFull(in, ctx_in, prev.index);
    };
    const tb = text orelse return computeFull(in, ctx_in, prev.index);
    var changed1: std.ArrayList(*dom.Node) = .empty;
    defer changed1.deinit(gpa);
    // (The first pass is restyled from the previous first pass in the
    // previous state for mutations and attributes: the same context.)
    var first = (try change.restyle(in, ctx_in, &prev_first, &changed1)) orelse return computeFull(in, ctx_in, prev.index);
    errdefer first.deinit();
    // Everything that changed is inside sealed containers (contents left
    // out of the measurement), and no container was inserted: the
    // containers measure as before.
    const unmeasured = if (prev.sealed) |sealed| (prev.sizes != null and insideSealed(sealed, &first, muts, changed1.items, prev.measure)) else false;
    var sealed_new: ?*NodeSet = null;
    var new_measure: ?*Measure = null;
    const map = if (unmeasured) prev.sizes.? else try measureKept(in.measuring(ctx_in, tb), &first, &sealed_new, prev.measure, muts, &new_measure);
    errdefer if (new_measure) |m| m.destroy();
    if (unmeasured) sealed_new = prev.sealed;
    // (Unmeasured: the previous measuring layout stays the one to relay
    // out.)
    const measure_ref = new_measure orelse prev.measure;
    var ctx = ctx_in;
    ctx.containers = .{ .ptr = map, .size = sizeOf };
    const same_sizes = blk: {
        const old = prev.sizes orelse break :blk false;
        if (old.count() != map.count()) break :blk false;
        var it = map.iterator();
        while (it.next()) |e| {
            const o = old.get(e.key_ptr.*) orelse break :blk false;
            // Heights only count for block-size containers.
            const size = if (first.get(e.key_ptr.*)) |st| st.container_type == .size else true;
            if (o[0] != e.value_ptr[0] or (size and o[1] != e.value_ptr[1])) break :blk false;
        }
        break :blk true;
    };
    if (same_sizes) {
        // No first-pass style changed and nothing new: the final styles are
        // the same too.
        const inserted = for (muts) |m| {
            if (m == .inserted) break true;
        } else false;
        // (Mutations only: a changed attribute or state can make an element
        // match a rule inside an @container rule, which the first pass
        // leaves out.)
        if (changed1.items.len == 0 and !inserted and change == .muts) if (try cascade.restyleSeeds(.{ .gpa = gpa, .doc = doc, .sheets = sheets, .ctx = ctx }, &prev.styles, &.{}, null)) |s2| {
            var s = s2;
            errdefer s.deinit();
            return .{ .styles = s2, .first = first, .sizes = map, .state = ctx_in.state, .index = prev.index, .sealed = sealed_new, .measure = measure_ref, .owns_measure = new_measure != null, .changed = try keptChanged(&s, &.{}) };
        };
        var ctx2 = ctx;
        ctx2.first_pass = &first;
        if (try change.restyle(in, ctx2, &prev.styles, &changed2)) |s2| {
            var s = s2;
            errdefer s.deinit();
            return .{ .styles = s2, .first = first, .sizes = map, .state = ctx_in.state, .index = prev.index, .sealed = sealed_new, .measure = measure_ref, .owns_measure = new_measure != null, .changed = try keptChanged(&s, changed2.items) };
        }
    }
    return .{ .styles = try secondPass(gpa, doc, sheets, ctx, &first), .first = first, .sizes = map, .state = ctx_in.state, .index = prev.index, .sealed = sealed_new, .measure = measure_ref, .owns_measure = new_measure != null };
}

/// computeKept() in full, sharing the selector index `index` (not owned).
fn computeFull(in: Inputs, ctx: cascade.Context, index: ?*cascade.RuleIndex) !Kept {
    var k = try computeKeptIndexed(in, ctx);
    k.index = index;
    return k;
}

/// Whether the mutations happened inside sealed containers (or to their
/// children) or inside display: none elements, every changed element is
/// inside one of those, and no inserted element is a container. (An
/// element whose display changed is itself among the changed ones.)
/// (Also: text changed in an element of the measuring layout (`measure`, trimmed) whose width
/// no contents change can change.)
fn insideSealed(sealed: *const NodeSet, first: *const cascade.Styles, muts: []const cascade.Mutation, changed: []const *dom.Node, kept_measure: ?*const Measure) bool {
    const walk = struct {
        /// The nearest sealed or left-out ancestor (inclusive or not).
        fn within(set: *const NodeSet, n: *dom.Node, inclusive: bool) ?bool {
            var x: ?*dom.Node = if (inclusive) n else n.parent;
            while (x) |p| : (x = p.parent) if (set.get(p)) |no_floats| return no_floats;
            return null;
        }
        /// Counter or quote changes inside the nearest sealed or left-out
        /// ancestor (inclusive) can reach past it (Styles.subtree; unknown:
        /// they can).
        fn leaks(st: *const cascade.Styles, set: *const NodeSet, n: *dom.Node) bool {
            const flags = cascade.subtree_flags;
            var x: ?*dom.Node = n;
            while (x) |p| : (x = p.parent) if (set.get(p) != null) {
                if (p.id >= st.subtree.len) return true;
                return st.subtree[p.id] & flags.below(flags.counters | flags.list_item | flags.pseudo) != 0;
            };
            return true;
        }
        fn floats(st: *const cascade.Styles, n: *dom.Node) bool {
            const s = st.get(n) orelse return false;
            return s.float != .none;
        }
        /// Inside an element that generates no boxes (inclusive or not).
        fn hidden(st: *const cascade.Styles, n: *dom.Node, inclusive: bool) bool {
            var x: ?*dom.Node = if (inclusive) n else n.parent;
            while (x) |p| : (x = p.parent) if (st.get(p)) |ps| if (ps.display == .none) return true;
            return false;
        }
    };
    for (muts) |m| {
        const parent = switch (m) {
            .inserted => |n| n.parent,
            .removed => |p| p,
            .text => |t| t.parent,
        } orelse return false;
        if (walk.hidden(first, parent, true)) continue;
        // (Inserted or removed counter or quote changes reach the rest.)
        if (m != .text and walk.within(sealed, parent, true) != null and walk.leaks(first, sealed, parent)) return false;
        const no_floats = walk.within(sealed, parent, true) orelse blk: {
            // (Text only: inserted elements can change counters, quotes
            // or what is on a first line elsewhere.)
            if (m != .text) return false;
            const ms = kept_measure orelse return false;
            if (!ms.result.trimmed) return false;
            const pb = ms.result.boxes.get(parent) orelse return false;
            // (Text in a flex or grid container makes items.)
            if (pb.isFlexOrGridContainer()) return false;
            // (A first line it is on could move: none above it.)
            var fl: ?*const @TypeOf(pb.*) = pb;
            while (fl) |x| : (fl = x.parent) if (x.first_line_style != null) return false;
            if (!layout.widthIndependentOfContents(pb)) return false;
            // (No float may appear: see the inserted elements below.)
            break :blk true;
        };
        if (m == .inserted) {
            // No container among the inserted elements (nor, where floats
            // could reach out, a float).
            const n = m.inserted;
            var it: ?*dom.Node = n;
            while (it) |x| : (it = x.nextInTree(n)) {
                if (first.get(x)) |st| if (st.container_type != .normal or (no_floats and st.float != .none)) return false;
            }
        }
    }
    for (changed) |n| {
        if (walk.hidden(first, n, false)) continue;
        const no_floats = walk.within(sealed, n, false) orelse return false;
        if (no_floats and walk.floats(first, n)) return false;
    }
    return true;
}

/// restyle() after a class, style or data-* attribute change of `element`
/// (the state stays that of `prev`). Null: compute in full.
pub fn restyleAttribute(in: cascade.RestyleInputs, prev: *const Kept, element: *dom.Node, attr: []const u8) !?Kept {
    const gpa = in.gpa;
    const doc = in.doc;
    const sheets = in.sheets;
    if (!std.meta.eql(in.ctx.state, prev.state)) return null;
    var ctx_in = in.ctx;
    if (ctx_in.rule_index == null) ctx_in.rule_index = prev.index;
    var changed: std.ArrayList(*dom.Node) = .empty;
    defer changed.deinit(gpa);
    const prev_first = prev.first orelse {
        var s = (try cascade.restyleAttribute(.{ .gpa = gpa, .doc = doc, .sheets = sheets, .ctx = ctx_in }, &prev.styles, element, attr, &changed)) orelse return null;
        errdefer s.deinit();
        return .{ .styles = s, .state = ctx_in.state, .index = prev.index, .changed = try keptChanged(&s, changed.items) };
    };
    var first = (try cascade.restyleAttribute(.{ .gpa = gpa, .doc = doc, .sheets = sheets, .ctx = ctx_in }, &prev_first, element, attr, &changed)) orelse return null;
    errdefer first.deinit();
    if (!sameLayoutInputs(&prev_first, &first, changed.items)) {
        first.deinit();
        return null;
    }
    var ctx = ctx_in;
    ctx.containers = .{ .ptr = prev.sizes.?, .size = sizeOf };
    ctx.first_pass = &first;
    changed.clearRetainingCapacity();
    var second = (try cascade.restyleAttribute(.{ .gpa = gpa, .doc = doc, .sheets = sheets, .ctx = ctx }, &prev.styles, element, attr, &changed)) orelse {
        first.deinit();
        return null;
    };
    errdefer second.deinit();
    return .{ .styles = second, .first = first, .sizes = prev.sizes, .state = ctx_in.state, .index = prev.index, .changed = try keptChanged(&second, changed.items), .sealed = prev.sealed, .measure = prev.measure };
}
