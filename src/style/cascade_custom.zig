//! Custom properties: their computed values per element and var()/env()
//! substitution into the declarations that use them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const numeric = @import("../css/numeric.zig");
const parser = @import("../css/parser.zig");
const CV = parser.ComponentValue;
const props = @import("../css/properties.zig");
const Id = props.Id;
const parse_props = @import("../css/parse_props.zig");
const computed = @import("computed.zig");
const stylesheet = @import("stylesheet.zig");
const ComputedStyle = computed.ComputedStyle;
const Origin = stylesheet.Origin;
const Winner = @import("cascade.zig").Winner;
const Cascader = @import("cascader.zig").Cascader;

pub const SubstKey = struct { u: *const props.Unparsed, custom: ?*const computed.CustomProps, id: Id };

pub fn computeCustoms(c: *Cascader, s: *ComputedStyle, parent: *const ComputedStyle) !void {
    const parent_custom = parent.custom;
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(c.arena);
    var values: std.ArrayList(?[]const CV) = .empty;
    errdefer values.deinit(c.arena);
    var any = false;
    // Registered non-inheriting properties do not inherit.
    var drop_inherited = false;
    if (parent_custom) |pc| for (pc.names) |n| {
        if (c.nonInheriting(n)) drop_inherited = true;
    };
    for (c.slots.items) |slot| {
        const m = c.matched.items[slot.m];
        customs: for (m.block.customs) |*d| {
            if (d.important != slot.important) continue :customs;
            if (!any) {
                any = true;
                if (parent_custom) |pc| inherited: for (pc.names, pc.values) |pn, val| {
                    if (c.nonInheriting(pn)) continue :inherited;
                    try names.append(c.arena, pn);
                    try values.append(c.arena, val);
                };
            }
            var idx: ?usize = null;
            for (names.items, 0..) |n, i| if (std.mem.eql(u8, n, d.name)) {
                idx = i;
            };
            var val: ?[]const CV = d.tokens;
            if (d.wide) |w| switch (w) {
                .initial => val = null,
                .inherit, .unset, .revert, .revert_layer => val = if (parent_custom) |pc| pc.get(d.name) else null,
            };
            if (idx) |i| values.items[i] = val else {
                try names.append(c.arena, d.name);
                try values.append(c.arena, val);
            }
        }
    }
    if (!any and drop_inherited) {
        any = true;
        if (parent_custom) |pc| for (pc.names, pc.values) |pn, val| {
            if (c.nonInheriting(pn)) continue;
            try names.append(c.arena, pn);
            try values.append(c.arena, val);
        };
    }
    if (!any) {
        s.custom = parent_custom;
        return;
    }
    // Resolve var() references among the custom properties.
    const n = names.items.len;
    const resolved = try c.arena.alloc(?[]const CV, n);
    const stat = try c.arena.alloc(u8, n); // 0 = todo, 1 = in progress, 2 = done
    @memset(stat, 0);
    for (0..n) |i| _ = try c.resolveCustom(i, names.items, values.items, resolved, stat);
    var out_names: std.ArrayList([]const u8) = .empty;
    errdefer out_names.deinit(c.arena);
    var out_values: std.ArrayList([]const CV) = .empty;
    errdefer out_values.deinit(c.arena);
    for (0..n) |i| if (resolved[i]) |val| {
        try out_names.append(c.arena, names.items[i]);
        try out_values.append(c.arena, val);
    };
    const cp = try c.arena.create(computed.CustomProps);
    cp.* = .{ .names = out_names.items, .values = out_values.items };
    s.custom = cp;
}

pub fn resolveCustom(c: *Cascader, i: usize, names: []const []const u8, values: []const ?[]const CV, resolved: []?[]const CV, stat: []u8) Allocator.Error!?[]const CV {
    if (stat[i] == 2) return resolved[i];
    if (stat[i] == 1) {
        // Cycle: invalid.
        resolved[i] = null;
        return null;
    }
    stat[i] = 1;
    const raw = values[i] orelse {
        stat[i] = 2;
        resolved[i] = null;
        return null;
    };
    const Lookup = struct {
        c: *Cascader,
        names: []const []const u8,
        values: []const ?[]const CV,
        resolved: []?[]const CV,
        stat: []u8,
        fn get(self: *const @This(), name: []const u8) Allocator.Error!?[]const CV {
            for (self.names, 0..) |n, k| if (std.mem.eql(u8, n, name)) {
                if (try self.c.resolveCustom(k, self.names, self.values, self.resolved, self.stat)) |r| return r;
                return self.c.registeredInitial(name);
            };
            return self.c.registeredInitial(name);
        }
    };
    const lk: Lookup = .{ .c = c, .names = names, .values = values, .resolved = resolved, .stat = stat };
    var out: std.ArrayList(CV) = .empty;
    errdefer out.deinit(c.arena);
    const ok = try substitute(c.arena, raw, &lk, Lookup.get, &out);
    if (stat[i] == 2) return resolved[i]; // marked invalid by a cycle
    resolved[i] = if (ok) out.items else null;
    stat[i] = 2;
    return resolved[i];
}

pub const Cascaded = union(enum) {
    none,
    wide: props.CssWide,
    specified: props.Specified,
};

/// The cascaded value of a property for this element, with var()
/// substitution and revert applied.
pub fn cascaded(c: *Cascader, id: Id, w_in: ?Winner, s: *const ComputedStyle) !Cascaded {
    var w = w_in orelse return .none;
    var guard: usize = 0;
    while (guard < 8) : (guard += 1) {
        switch (w.decl.value) {
            .specified => |sp| return .{ .specified = sp },
            .unparsed => |u| return try c.substituteValue(id, u, s),
            .wide => |wide| switch (wide) {
                .revert, .revert_layer => {
                    const slot = c.slots.items[w.slot];
                    const m = c.matched.items[slot.m];
                    const origin: Origin = if (m.is_hint) .author else m.origin;
                    if (origin == .user_agent and wide == .revert) return .{ .wide = .unset };
                    const next = c.findWinner(id, w.slot, .{ .origin = origin, .layer = if (wide == .revert_layer) slot.layer else null, .important = slot.important }) orelse return .{ .wide = .unset };
                    w = next;
                },
                .initial, .inherit, .unset => return .{ .wide = wide },
            },
        }
    }
    return .{ .wide = .unset };
}

pub fn substituteValue(c: *Cascader, id: Id, u: *const props.Unparsed, s: *const ComputedStyle) !Cascaded {
    const key: SubstKey = .{ .u = u, .custom = s.custom, .id = id };
    if (c.subst_cache.get(key)) |hit| return hit;
    const res = try c.substituteValueUncached(id, u, s);
    try c.subst_cache.put(c.gpa, key, res);
    return res;
}

pub fn substituteValueUncached(c: *Cascader, id: Id, u: *const props.Unparsed, s: *const ComputedStyle) !Cascaded {
    const Lookup = struct {
        c: *const Cascader,
        custom: ?*const computed.CustomProps,
        fn get(self: *const @This(), name: []const u8) Allocator.Error!?[]const CV {
            if (self.custom) |cp| if (cp.get(name)) |val| return val;
            return self.c.registeredInitial(name);
        }
    };
    const lk: Lookup = .{ .c = c, .custom = s.custom };
    var out: std.ArrayList(CV) = .empty;
    errdefer out.deinit(c.arena);
    if (!try substitute(c.arena, u.tokens, &lk, Lookup.get, &out)) return .{ .wide = .unset };
    const items = parser.trimWs(out.items);
    if (parse_props.cssWide(items)) |w| return .{ .wide = w };
    const pctx: parse_props.Ctx = .{ .arena = c.arena, .base_url = u.base_url };
    if (u.shorthand) |sh| {
        var decls: std.ArrayList(props.Declaration) = .empty;
        if (!try parse_props.parseShorthand(pctx, sh, items, &decls)) return .{ .wide = .unset };
        var found: Cascaded = .{ .wide = .unset };
        for (decls.items) |d| {
            const r: Cascaded = switch (d.value) {
                .specified => |sp| .{ .specified = sp },
                .wide => |ww| .{ .wide = ww },
                .unparsed => .{ .wide = .unset },
            };
            if (d.id == id) {
                found = r;
            } else {
                // The other longhands of this shorthand declaration.
                const gop = try c.subst_cache.getOrPut(c.gpa, .{ .u = u, .custom = s.custom, .id = d.id });
                if (!gop.found_existing) gop.value_ptr.* = r;
            }
        }
        return found;
    }
    const sp = try parse_props.parseLonghandFull(pctx, id, items) orelse return .{ .wide = .unset };
    return .{ .specified = sp };
}

/// Content-box width and height of the nearest ancestor (from `start`
/// up) size containers, for cq* units.
pub fn containerSize(c: *const Cascader, start: ?*Node) [2]?f32 {
    var out: [2]?f32 = .{ null, null };
    const sizes = c.ctx.containers orelse return out;
    var anc = start;
    while (anc) |a| : (anc = a.parent) {
        const st = c.styleOf(a) orelse continue;
        if (st.container_type == .normal) continue;
        const sz = sizes.size(sizes.ptr, a) orelse continue;
        if (out[0] == null) out[0] = sz[0];
        if (out[1] == null and st.container_type == .size) out[1] = sz[1];
        if (out[0] != null and out[1] != null) break;
    }
    return out;
}

/// Substitutes var() and env() in `items`. Returns false if a reference is
/// invalid without a fallback.
fn substitute(a: Allocator, items: []const CV, lookup: anytype, comptime get: anytype, out: *std.ArrayList(CV)) Allocator.Error!bool {
    for (items) |cv| switch (cv) {
        .function => |f| {
            if (std.ascii.eqlIgnoreCase(f.name, "var")) {
                // var(--name [, fallback])
                var k: usize = 0;
                while (k < f.args.len and f.args[k].isWs()) k += 1;
                if (k >= f.args.len or !(f.args[k] == .token and f.args[k].token == .ident)) return false;
                const name = f.args[k].token.ident;
                if (!std.mem.startsWith(u8, name, "--")) return false;
                k += 1;
                while (k < f.args.len and f.args[k].isWs()) k += 1;
                var fallback: ?[]const CV = null;
                if (k < f.args.len) {
                    if (!(f.args[k] == .token and f.args[k].token == .comma)) return false;
                    fallback = f.args[k + 1 ..];
                }
                if (try get(lookup, name)) |val| {
                    try out.appendSlice(a, val);
                } else if (fallback) |fb| {
                    if (!try substitute(a, parser.trimWs(fb), lookup, get, out)) return false;
                } else return false;
                continue;
            }
            if (std.ascii.eqlIgnoreCase(f.name, "env")) {
                var s = numeric.Stream.init(f.args);
                const name = s.ident() orelse return false;
                const known = [_][]const u8{ "safe-area-inset-top", "safe-area-inset-right", "safe-area-inset-bottom", "safe-area-inset-left", "titlebar-area-x", "titlebar-area-y", "keyboard-inset-top", "keyboard-inset-left", "keyboard-inset-bottom", "keyboard-inset-right", "keyboard-inset-width", "keyboard-inset-height" };
                var is_known = false;
                for (known) |kn| if (std.ascii.eqlIgnoreCase(kn, name)) {
                    is_known = true;
                };
                if (is_known and std.mem.startsWith(u8, name, "safe-area") or (is_known and std.mem.startsWith(u8, name, "keyboard"))) {
                    try out.append(a, .{ .token = .{ .dimension = .{ .num = .{ .value = 0, .int = true }, .unit = "px" } } });
                    continue;
                }
                if (s.eatComma()) {
                    if (!try substitute(a, parser.trimWs(s.items[s.i..]), lookup, get, out)) return false;
                    continue;
                }
                return false;
            }
            var args: std.ArrayList(CV) = .empty;
            if (!try substitute(a, f.args, lookup, get, &args)) return false;
            try out.append(a, .{ .function = .{ .name = f.name, .args = args.items } });
        },
        .block => |b| {
            var items2: std.ArrayList(CV) = .empty;
            if (!try substitute(a, b.items, lookup, get, &items2)) return false;
            try out.append(a, .{ .block = .{ .kind = b.kind, .items = items2.items } });
        },
        .token => try out.append(a, cv),
    };
    return true;
}
