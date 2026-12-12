//! Matching: the rules that apply to an element, ordered into cascade
//! slots, and the winning declaration of each property.

const std = @import("std");
const dom = @import("../dom.zig");
const Node = dom.Node;
const v = @import("../css/values.zig");
const selector = @import("../css/selector.zig");
const props = @import("../css/properties.zig");
const Id = props.Id;
const media = @import("../css/media.zig");
const computed = @import("computed.zig");
const stylesheet = @import("stylesheet.zig");
const ComputedStyle = computed.ComputedStyle;
const Origin = stylesheet.Origin;
const Stylesheet = stylesheet.Stylesheet;
const pseudoKey = @import("cascade.zig").pseudoKey;
const PseudoStyles = @import("cascade.zig").PseudoStyles;
const Band = @import("cascade.zig").Band;
const Matched = @import("cascade.zig").Matched;
const Slot = @import("cascade.zig").Slot;
const Winner = @import("cascade.zig").Winner;
const Cascader = @import("cascader.zig").Cascader;
const Entry = @import("cascade_index.zig").Entry;
const buildSheetIndex = @import("cascade_index.zig").buildSheetIndex;
const presentationalHints = @import("cascade_hints.zig").presentationalHints;

/// Styles.subtree: the node's own (low byte) and its descendants' (high
/// byte) size containers, counter changes (increments, sets, quotes),
/// floats, list items whose list-item counter can reach outside (not under
/// a list-item reset) and pseudo-element effects (counters, quotes,
/// floats).
pub const subtree_flags = struct {
    pub const container: u16 = 1;
    pub const counters: u16 = 2;
    pub const floats: u16 = 4;
    pub const list_item: u16 = 8;
    pub const pseudo: u16 = 16;
    pub fn below(f: u16) u16 {
        return f << 8;
    }
};

/// The quote depth changes of a content value: whether there are any,
/// the net change and the lowest point (from 0).
fn quoteDelta(c: v.Content) struct { any: bool, net: i32, min: i32 } {
    var r: @TypeOf(quoteDelta(c)) = .{ .any = false, .net = 0, .min = 0 };
    if (c != .list) return r;
    for (c.list.items) |it| switch (it) {
        .open_quote, .no_open_quote => {
            r.any = true;
            r.net += 1;
        },
        .close_quote, .no_close_quote => {
            r.any = true;
            r.net -= 1;
            r.min = @min(r.min, r.net);
        },
        else => {},
    };
    return r;
}

pub fn mediaOk(c: *Cascader, list: []const *const media.MediaList) bool {
    for (list) |m| {
        const gop = c.media_cache.getOrPut(c.gpa, m) catch return m.matches(c.env);
        if (!gop.found_existing) gop.value_ptr.* = m.matches(c.env);
        if (!gop.value_ptr.*) return false;
    }
    return true;
}

pub fn containerOk(c: *Cascader, list: []const *const media.ContainerQuery, node: *Node) bool {
    const sizes = c.ctx.containers orelse return false;
    for (list) |q| {
        // The nearest ancestor size container (with a matching name).
        var anc = node.parent;
        var ok = false;
        ancestors: while (anc) |a| : (anc = a.parent) {
            const st = c.styleOf(a) orelse continue :ancestors;
            if (st.container_type == .normal) continue :ancestors;
            if (q.name) |n| {
                var named = false;
                for (st.rare.container_name) |cn| if (std.mem.eql(u8, cn, n)) {
                    named = true;
                };
                if (!named) continue :ancestors;
            }
            const sz = sizes.size(sizes.ptr, a) orelse break;
            const h: ?f32 = if (st.container_type == .size) sz[1] else null;
            ok = media.evalContainer(q.condition, sz[0], h, st.font_size);
            break;
        }
        if (!ok) return false;
    }
    return true;
}

/// Collects the rules matching `node` (for pseudo-element `pe`).
pub fn collect(c: *Cascader, node: *Node, pe: selector.PseudoElement) !void {
    c.matched.clearRetainingCapacity();
    const e = node.asElement().?;
    sheets: for (c.sheets, c.index, 0..) |sheet, *ix, si| {
        // The candidate selectors in cascade order (repeats adjacent).
        const cands: []const Entry = if (pe != .none) ix.pseudo[@intFromEnum(pe)].items else merged: {
            const lists = &c.lists;
            lists.clearRetainingCapacity();
            if (ix.universal.items.len > 0) try lists.append(c.gpa, ix.universal.items);
            if (e.getAttribute("id")) |id| if (ix.ids.get(id)) |l| try lists.append(c.gpa, l.items);
            if (e.getAttribute("class")) |cl| {
                var it = std.mem.tokenizeAny(u8, cl, " \t\n\r\x0C");
                while (it.next()) |tok| if (ix.classes.get(tok)) |l| try lists.append(c.gpa, l.items);
            }
            if (ix.tags.get(e.local_name)) |l| try lists.append(c.gpa, l.items);
            if (ix.attrs.count() > 0) for (e.attributes.items) |at| {
                if (ix.attrs.get(at.name)) |l| try lists.append(c.gpa, l.items);
            };
            if (ix.root.items.len > 0 and node.parent != null and node.parent.?.nodeType() == .document) try lists.append(c.gpa, ix.root.items);
            const ls = lists.items;
            if (ls.len == 0) continue :sheets;
            if (ls.len == 1) break :merged ls[0];
            c.candidates.clearRetainingCapacity();
            if (ls.len > 8) {
                // Many buckets: concatenate and sort.
                for (ls) |l| try c.candidates.appendSlice(c.gpa, l);
                std.mem.sort(Entry, c.candidates.items, {}, std.sort.asc(Entry));
            } else {
                while (true) {
                    var best: ?usize = null;
                    for (ls, 0..) |l, k| {
                        if (l.len > 0 and (best == null or l[0] < ls[best.?][0])) best = k;
                    }
                    const k = best orelse break;
                    try c.candidates.append(c.gpa, ls[k][0]);
                    ls[k] = ls[k][1..];
                }
            }
            break :merged c.candidates.items;
        };
        const anc_hashes = ix.ancestors;
        var next: usize = 0;
        rules: while (next < cands.len) {
            // The run of candidate selectors of one rule.
            const ri: usize = @intCast(cands[next] >> 32);
            var end = next + 1;
            while (end < cands.len and (cands[end] >> 32) == ri) end += 1;
            const run = cands[next..end];
            next = end;
            const r = &sheet.rules[ri];
            if (r.quirks_only and !c.quirks) continue :rules;
            if (r.starting_style) continue :rules;
            if (pe != .none and !r.has_pseudo) continue :rules;
            var best: ?u32 = null;
            var proximity: u32 = std.math.maxInt(u32);
            if (r.scope) |sc| {
                // The nearest scoping root (ancestor-or-self) for which
                // the element is in scope and the rule matches.
                var hops: u32 = 0;
                var anc: ?*Node = node;
                roots: while (anc) |root_el| : ({
                    anc = if (root_el.parent) |p| (if (p.isElement()) p else null) else null;
                    hops += 1;
                }) {
                    if (!scopeRootMatches(sc, root_el)) continue :roots;
                    const saved = selector.state.scope_root;
                    selector.state.scope_root = root_el;
                    defer selector.state.scope_root = saved;
                    // Elements matching the limit (below the root) and
                    // their descendants are out of scope.
                    if (sc.limit.len > 0) {
                        var x: ?*Node = node;
                        while (x) |xe| : (x = xe.parent) {
                            if (xe == root_el) break;
                            for (sc.limit) |ls| if (selector.matches(ls, xe)) continue :roots;
                        }
                    }
                    sels: for (run, 0..) |en, x| {
                        if (x > 0 and run[x - 1] == en) continue :sels;
                        const sel = r.selectors[@as(u32, @truncate(en))];
                        if (selector.matches(sel, node)) {
                            const sp = sel.specificity.value();
                            if (best == null or sp > best.?) best = sp;
                        }
                    }
                    if (best != null) {
                        proximity = hops;
                        break;
                    }
                }
            } else sels: for (run, 0..) |en, x| {
                if (x > 0 and run[x - 1] == en) continue :sels;
                const k: u32 = @truncate(en);
                const sel = r.selectors[k];
                if (c.filter) |f| if (!f.mayMatch(&anc_hashes[ri][k])) continue :sels;
                if (selector.matches(sel, node)) {
                    const sp = sel.specificity.value();
                    if (best == null or sp > best.?) best = sp;
                }
            }
            const sp = best orelse continue :rules;
            if (r.media.len > 0 and !c.mediaOk(r.media)) continue :rules;
            // (A rule parses its declarations when it first matches;
            // one without valid declarations adds nothing.)
            r.block.ensure();
            if (r.block.lazy != null and r.block.isEmpty()) continue :rules;
            if (r.containers.len > 0) {
                try c.markDependent(node);
                if (!c.containerOk(r.containers, node)) continue :rules;
            }
            const layer: u32 = if (r.layer) |l| c.layer_ranks[si][l] else c.max_layer;
            try c.matched.append(c.gpa, .{ .block = r.block, .origin = r.origin, .layer = layer, .specificity = sp, .order = r.order + @as(u32, @intCast(si)) * 1_000_000, .proximity = proximity });
        }
    }
}

/// The index of the sheets: the context's, or one built for this pass.
pub fn buildIndex(c: *Cascader) !void {
    if (c.ctx.rule_index) |ri| if (ri.matches(c.sheets)) {
        c.index = ri.index;
        return;
    };
    c.index_arena = .init(c.gpa);
    c.index = try buildSheetIndex(c.index_arena.?.allocator(), c.sheets);
}

/// Whether a matched block declares one of `ids`.
pub fn matchedDeclares(c: *const Cascader, ids: []const Id) bool {
    for (c.matched.items) |m| for (m.block.decls) |d| {
        for (ids) |id| if (d.id == id) return true;
    };
    return false;
}

fn scopeRootMatches(sc: *const stylesheet.Scope, el: *Node) bool {
    if (sc.root.len == 0) return el.parent != null and el.parent.?.data == .document;
    for (sc.root) |rs| if (selector.matches(rs, el)) return true;
    return false;
}

fn bandOf(m: Matched, important: bool) Band {
    if (m.is_hint) return .hints;
    return switch (m.origin) {
        .user_agent => if (important) .ua_important else .ua_normal,
        .author => if (important) .author_important else .author_normal,
    };
}

/// Builds the ordered slot list (increasing precedence).
pub fn buildSlots(c: *Cascader) !void {
    c.slots.clearRetainingCapacity();
    for (c.matched.items, 0..) |m, i| {
        passes: for ([_]bool{ false, true }) |imp| {
            // An important pass of a block without !important
            // declarations would contribute nothing.
            if (imp and (m.is_hint or !m.block.any_important)) continue :passes;
            var layer = m.layer;
            if (m.style_attr) layer = c.max_layer + 1;
            // Important declarations: earlier layers win; unlayered lose.
            if (imp and m.origin == .author and !m.style_attr) layer = c.max_layer - m.layer;
            try c.slots.append(c.gpa, .{ .m = @intCast(i), .important = imp, .band = bandOf(m, imp), .layer = layer });
        }
    }
    const Sorter = struct {
        matched: []const Matched,
        fn lt(self: @This(), a: Slot, b: Slot) bool {
            if (a.band != b.band) return @intFromEnum(a.band) < @intFromEnum(b.band);
            if (a.layer != b.layer) return a.layer < b.layer;
            const ma = self.matched[a.m];
            const mb = self.matched[b.m];
            if (ma.specificity != mb.specificity) return ma.specificity < mb.specificity;
            if (ma.proximity != mb.proximity) return ma.proximity > mb.proximity;
            return ma.order < mb.order;
        }
    };
    // Stable (as std.mem.sort): equal slots keep their order.
    if (c.slots.items.len <= 32) {
        std.sort.insertion(Slot, c.slots.items, Sorter{ .matched = c.matched.items }, Sorter.lt);
    } else std.mem.sort(Slot, c.slots.items, Sorter{ .matched = c.matched.items }, Sorter.lt);
}

pub fn computeElement(c: *Cascader, node: *Node, parent: ?*const ComputedStyle) !*ComputedStyle {
    try c.collect(node, .none);
    // Presentational hints act as author-level declarations that precede
    // all other author rules.
    c.hint_blocks.clearRetainingCapacity();
    try presentationalHints(c, node);
    for (c.hint_blocks.items) |h| {
        try c.matched.append(c.gpa, .{ .block = h, .origin = .author, .layer = 0, .specificity = 0, .order = 0, .is_hint = true });
    }
    // A style attribute parsed now (not seen before in this computation)
    // has a block of its own: no other style can be shared with this
    // one, and an entry for it would never be found.
    var own_block = false;
    if (node.asElement()) |e| if (e.getAttribute("style")) |st| {
        const gop = try c.style_attrs.getOrPut(c.gpa, st);
        if (!gop.found_existing) {
            gop.value_ptr.* = try Stylesheet.parseStyleAttribute(c.arena, st, c.ctx.base_url);
            own_block = true;
        }
        const blk = gop.value_ptr.*;
        try c.matched.append(c.gpa, .{ .block = blk, .origin = .author, .layer = c.max_layer + 1, .specificity = std.math.maxInt(u32), .order = std.math.maxInt(u32), .style_attr = true });
    };
    try c.buildSlots();

    // (Elements with animations or transitions of their own aren't
    // shared: their styles depend on their timelines.)
    const own_effects = if (c.ctx.effects) |ef| ef.affects(ef.ptr, node) else false;
    // (Only styles with animations or transitions are cached.)
    if (!own_effects) c.cache_node = null else if (c.cache_full and parent != null) c.cache_node = node;
    const shared_style = if (!own_effects and !own_block) (if (try c.sharedStyle(node, parent)) |shared| shared else null) else null;
    const style = shared_style orelse blk: {
        c.cq_hit = false;
        const st = try c.resolveInterned(node, parent);
        // (Not with cq units: the element is noted as depending on
        // containers each time it is computed.)
        if (c.cq_hit and c.cache_node == node) {
            c.ctx.anim_cache.?.drop(node);
            c.cache_node = null;
        }
        // Styles using cq* units are not shared, so each element using
        // them is resolved (and recorded) itself.
        if (c.cq_hit) try c.markDependent(node) else if (!own_effects and !own_block) try c.rememberShared(st);
        break :blk st;
    };
    try c.styles.map.put(c.arena, node, style);

    // Pseudo-elements.
    c.pseudo_origin = node;
    var pseudos: PseudoStyles = .{};
    var any = false;
    const e = node.asElement().?;
    inline for (.{ .before, .after, .marker, .placeholder, .first_line, .first_letter, .selection, .file_selector_button, .details_content, .backdrop }) |pe_tag| {
        const pe: selector.PseudoElement = pe_tag;
        const applies = switch (pe) {
            .marker => style.display.isListItem() or e.tag == .summary,
            .placeholder => e.tag == .input or e.tag == .textarea,
            .file_selector_button => e.tag == .input,
            .details_content => e.tag == .details,
            .backdrop => node.document.topLayerKind(node) != null,
            .none, .before, .after, .first_line, .first_letter, .selection, .other => true,
        };
        if (applies) {
            try c.collect(node, pe);
            // ::before/::after only exist with a `content` value (its
            // initial value is `normal` and it doesn't inherit), so
            // matches that never declare it (`*::before { box-sizing:
            // border-box }`) are not resolved.
            const skip = (pe == .before or pe == .after) and !c.matchedDeclares(&.{ .content, .animation_name });
            if (c.matched.items.len > 0 and !skip) {
                try c.buildSlots();
                c.cq_hit = false;
                c.pseudo_kind = pseudoKey(pe);
                defer c.pseudo_kind = 0;
                // (Pseudo-elements of elements with animations or
                // transitions aren't shared either.)
                const shared_ps = if (!own_effects) try c.sharedPseudo(node, style, pe) else null;
                const ps = shared_ps orelse blk: {
                    const r = try c.resolveInterned(null, style);
                    if (c.cq_hit) try c.markDependent(node) else if (!own_effects) try c.rememberShared(r);
                    break :blk r;
                };
                const keep = switch (pe) {
                    .before, .after => ps.rare.content != .normal and ps.rare.content != .none and ps.display != .none,
                    .none, .marker, .first_line, .first_letter, .placeholder, .selection, .file_selector_button, .backdrop, .details_content, .other => true,
                };
                if (keep) {
                    @field(pseudos, @tagName(pe_tag)) = ps;
                    any = true;
                }
            }
        }
    }
    if (any) {
        const p = try c.arena.create(PseudoStyles);
        p.* = pseudos;
        try c.styles.pseudo.put(c.arena, node, p);
        // (Pseudo-element styles follow the element's: computed in
        // full each frame.)
        if (c.cache_node == node) c.ctx.anim_cache.?.drop(node);
    }
    c.cache_node = null;
    c.noteSubtree(node, style, &pseudos);
    return style;
}

/// Enters the flags of `node` into Styles.subtree, and below-flags
/// into its ancestors (list items only up to a list-item reset).
pub fn noteSubtree(c: *const Cascader, node: *Node, style: *const ComputedStyle, ps: *const PseudoStyles) void {
    const bits = subtree_flags;
    const flags = c.styles.subtree;
    var self: u16 = 0;
    if (style.container_type != .normal) self |= bits.container;
    // (Increments by 0 change nothing; one of list-item replaces the
    // list item's own.)
    var increments_list_item = false;
    for (style.rare.counter_increment) |e| {
        if (std.mem.eql(u8, e.name, "list-item")) increments_list_item = true;
        if (e.value != 0) self |= bits.counters;
    }
    if (style.rare.counter_set.len > 0) self |= bits.counters;
    if (style.float != .none) self |= bits.floats;
    if (style.display.isListItem() and !increments_list_item) self |= bits.list_item;
    inline for (.{ ps.before, ps.after, ps.marker }) |p| if (p) |x| {
        if (x.rare.counter_reset.len > 0 or x.rare.counter_increment.len > 0 or x.rare.counter_set.len > 0 or x.float != .none) self |= bits.pseudo;
    };
    // (Quotes opened and closed in the element's own ::before and
    // ::after leave the depth as it was.)
    {
        const before = quoteDelta(if (ps.before) |x| x.rare.content else .normal);
        const after = quoteDelta(if (ps.after) |x| x.rare.content else .normal);
        const marker = quoteDelta(if (ps.marker) |x| x.rare.content else .normal);
        if (before.any or after.any or marker.any) {
            if (marker.any or before.min < 0 or before.net + after.min < 0 or before.net + after.net != 0) self |= bits.pseudo;
        }
    }
    if (ps.first_letter) |fl| if (fl.float != .none) {
        self |= bits.pseudo;
    };
    if (self == 0) return;
    if (node.id < flags.len) _ = @atomicRmw(u16, &flags[node.id], .Or, self, .monotonic);
    var up = self;
    var p = node.parent;
    while (p) |x| : (p = x.parent) {
        if (!x.isElement() or x.id >= flags.len) break;
        const old = @atomicRmw(u16, &flags[x.id], .Or, bits.below(up), .monotonic);
        // (A list-item reset holds the items below: ol, ul and menu
        // have one of their own, see box.zig applyCounters.)
        if (up & bits.list_item != 0) {
            if (x.isHtml(.ol) or x.isHtml(.ul) or x.isHtml(.menu)) up &= ~bits.list_item;
            if (c.styleOf(x)) |xs| for (xs.rare.counter_reset) |r| {
                if (std.mem.eql(u8, r.name, "list-item")) up &= ~bits.list_item;
            };
        }
        if (up == 0 or old & bits.below(up) == bits.below(up)) break;
    }
}

/// The winning declaration of `id` among slots up to `limit` (exclusive),
/// skipping slots rejected by `skip`.
pub fn findWinner(c: *Cascader, id: Id, limit: usize, skip: ?struct { origin: Origin, layer: ?u32, important: bool }) ?Winner {
    var k = limit;
    slots: while (k > 0) {
        k -= 1;
        const slot = c.slots.items[k];
        const m = c.matched.items[slot.m];
        if (skip) |sk| {
            const origin: Origin = if (m.is_hint) .author else m.origin;
            if (origin == sk.origin) {
                // revert: the whole origin; revert-layer: the same layer.
                if (sk.layer == null) continue :slots;
                if (slot.layer == sk.layer.? and slot.important == sk.important) continue :slots;
            }
        }
        const decls = m.block.decls;
        var j = decls.len;
        while (j > 0) {
            j -= 1;
            const d = &decls[j];
            if (d.id == id and d.important == slot.important) return .{ .decl = d, .slot = @intCast(k) };
        }
    }
    return null;
}

/// Winners for all longhands (one pass over the slots).
pub fn winners(c: *Cascader, out: *[props.count]?Winner) void {
    @memset(out, null);
    for (c.slots.items, 0..) |slot, k| {
        const m = c.matched.items[slot.m];
        decls: for (m.block.decls) |*d| {
            if (d.important != slot.important) continue :decls;
            out[@intFromEnum(d.id)] = .{ .decl = d, .slot = @intCast(k) };
        }
    }
}
