//! The cascade's selector index: each sheet's selectors bucketed by their
//! subject's id, class, type or attribute, and the ancestor Bloom filter
//! that rejects selectors whose ancestors can't match.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const selector = @import("../css/selector.zig");
const stylesheet = @import("stylesheet.zig");
const Stylesheet = stylesheet.Stylesheet;

/// A counting Bloom filter of the tags, ids and classes of the ancestors
/// of the element being styled: a selector whose ancestor compounds need
/// a name no ancestor has can't match (as in browsers' selector filters).
/// Names are hashed lowercased, so it never rejects a match (quirks mode
/// included).
pub const AncestorFilter = struct {
    counts: [1 << 12]u8 = @splat(0),

    fn bump(f: *AncestorFilter, h: u32, up: bool) void {
        for ([2]u32{ h & 0xFFF, (h >> 12) & 0xFFF }) |i| {
            const x = &f.counts[i];
            // Saturated counters stay set.
            if (x.* == 255) continue;
            if (up) x.* += 1 else x.* -= 1;
        }
    }

    fn has(f: *const AncestorFilter, h: u32) bool {
        return f.counts[h & 0xFFF] != 0 and f.counts[(h >> 12) & 0xFFF] != 0;
    }

    /// Adds (or removes) an element's names.
    pub fn element(f: *AncestorFilter, n: *Node, up: bool) void {
        const e = n.asElement() orelse return;
        f.bump(nameHash('t', e.local_name), up);
        for (e.attributes.items) |at| {
            if (at.namespace != .none) continue;
            if (std.mem.eql(u8, at.name, "id")) {
                f.bump(nameHash('#', at.value), up);
            } else if (std.mem.eql(u8, at.name, "class")) {
                var it = std.mem.tokenizeAny(u8, at.value, " \t\n\r\x0C");
                while (it.next()) |tok| f.bump(nameHash('.', tok), up);
            }
        }
    }

    /// Adds (or removes) the ancestors of `n`.
    pub fn ancestors(f: *AncestorFilter, n: *Node, up: bool) void {
        var p = n.parent;
        while (p) |x| : (p = x.parent) f.element(x, up);
    }

    pub fn mayMatch(f: *const AncestorFilter, hashes: *const [4]u32) bool {
        for (hashes) |h| {
            if (h == 0) return true;
            if (!f.has(h)) return false;
        }
        return true;
    }
};

fn nameHash(kind: u8, name: []const u8) u32 {
    var h: u32 = 2166136261 ^ @as(u32, kind);
    for (name) |ch| {
        h ^= std.ascii.toLower(ch);
        h *%= 16777619;
    }
    return h | 1;
}

/// Up to four names (ids, classes, then types, nearest first) that
/// ancestors must have for `sel` to match: those of the compounds joined to
/// the subject by child and descendant combinators.
fn ancestorHashes(sel: selector.Complex) [4]u32 {
    var out: [4]u32 = @splat(0);
    var n: usize = 0;
    for (sel.combinators, 0..) |comb, i| {
        if (comb != .child and comb != .descendant) break;
        const cp = sel.compounds[i + 1];
        for (cp.ids) |id| if (n < 4) {
            out[n] = nameHash('#', id);
            n += 1;
        };
        for (cp.classes) |cl| if (n < 4) {
            out[n] = nameHash('.', cl);
            n += 1;
        };
        if (cp.tag_name) |t| if (n < 4) {
            out[n] = nameHash('t', t);
            n += 1;
        };
        if (n == 4) break;
    }
    return out;
}

/// ASCII case-insensitive string keys.
// zlinter-disable-next-line declaration_naming - a hash map context type (instantiated, with no fields), not a namespace
const CaseInsensitive = struct {
    pub fn hash(_: CaseInsensitive, key: []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        var buf: [64]u8 = undefined;
        var i: usize = 0;
        while (i < key.len) {
            const n = @min(buf.len, key.len - i);
            for (buf[0..n], key[i .. i + n]) |*d, ch| d.* = std.ascii.toLower(ch);
            h.update(buf[0..n]);
            i += n;
        }
        return h.final();
    }
    pub fn eql(_: CaseInsensitive, a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

/// A selector of a sheet: its rule's index (high half) and its index in
/// the rule's list (low half), so entries sort in cascade order.
pub const Entry = u64;
const EntryList = std.ArrayList(Entry);
const KeyMap = std.HashMapUnmanaged([]const u8, EntryList, CaseInsensitive, std.hash_map.default_max_load_percentage);

pub const SheetIndex = struct {
    /// Selectors without pseudo-element, by the id, else class, else type
    /// of their subject compound, or none (universal).
    ids: KeyMap = .empty,
    classes: KeyMap = .empty,
    tags: KeyMap = .empty,
    /// ... else by an attribute the subject needs, or :root.
    attrs: KeyMap = .empty,
    root: EntryList = .empty,
    universal: EntryList = .empty,
    /// Selectors of each pseudo-element.
    pseudo: [@typeInfo(selector.PseudoElement).@"enum".fields.len]EntryList = @splat(.empty),
    /// Per rule, per selector: ancestorHashes().
    ancestors: []const []const [4]u32 = &.{},
};

pub const IndexKey = struct { kind: enum { id, class, tag, attr, root }, name: []const u8 = "" };

/// The buckets of a selector (an element it matches has one of their
/// keys): its subject's first id, else first class, else type, else an
/// attribute (without namespace prefix) it needs, else :root, else each
/// alternative of an :is()/:where() whose alternatives all have one. False
/// for anything else (universal).
pub fn indexKeys(sel: selector.Complex, out: *std.ArrayList(IndexKey), a: Allocator) !bool {
    return compoundKeys(sel.compounds[0], out, a);
}

pub fn compoundKeys(cp: selector.Compound, out: *std.ArrayList(IndexKey), a: Allocator) Allocator.Error!bool {
    if (cp.ids.len > 0) return add(out, a, .{ .kind = .id, .name = cp.ids[0] });
    if (cp.classes.len > 0) return add(out, a, .{ .kind = .class, .name = cp.classes[0] });
    if (cp.tag_name) |t| return add(out, a, .{ .kind = .tag, .name = t });
    for (cp.attrs) |at| if (at.ns == .unspecified) return add(out, a, .{ .kind = .attr, .name = at.name });
    for (cp.pseudos) |pc| if (pc == .root) return add(out, a, .{ .kind = .root });
    for (cp.pseudos) |pc| switch (pc) {
        .is, .where => |list| {
            const mark = out.items.len;
            const all = for (list) |alt| {
                if (!try compoundKeys(alt.compounds[0], out, a)) break false;
            } else true;
            if (all) return true;
            out.shrinkRetainingCapacity(mark);
        },
        else => {},
    };
    return false;
}

fn add(out: *std.ArrayList(IndexKey), a: Allocator, k: IndexKey) !bool {
    try out.append(a, k);
    return true;
}

/// Buckets each sheet's selectors by the key of their subject compound
/// (see SheetIndex). Keys compare ASCII case-insensitively, so the
/// candidates are a superset of the matches in quirks mode too.
/// Builds the selector index of a sheet into it (kept with the sheet).
pub fn indexSheet(sheet: *Stylesheet) !void {
    const one = [_]*const Stylesheet{sheet};
    const ix = try buildSheetIndex(sheet.arena.allocator(), &one);
    sheet.index = &ix[0];
}

pub fn buildSheetIndex(a: Allocator, sheets: []const *const Stylesheet) ![]SheetIndex {
    const index = try a.alloc(SheetIndex, sheets.len);
    var keys: std.ArrayList(IndexKey) = .empty;
    errdefer keys.deinit(a);
    for (sheets, index) |sh, *ix| {
        if (sh.index) |p| {
            ix.* = @as(*const SheetIndex, @ptrCast(@alignCast(p))).*;
            continue;
        }
        ix.* = .{};
        const anc = try a.alloc([]const [4]u32, sh.rules.len);
        ix.ancestors = anc;
        for (sh.rules, 0..) |*r, i| {
            const hs = try a.alloc([4]u32, r.selectors.len);
            for (r.selectors, hs) |sel, *h| h.* = ancestorHashes(sel);
            anc[i] = hs;
            sels: for (r.selectors, 0..) |sel, k| {
                const en: Entry = (@as(u64, i) << 32) | k;
                const pe = sel.pseudoElement();
                if (pe != .none) {
                    try ix.pseudo[@intFromEnum(pe)].append(a, en);
                    continue :sels;
                }
                keys.clearRetainingCapacity();
                if (!try indexKeys(sel, &keys, a)) {
                    try ix.universal.append(a, en);
                    continue :sels;
                }
                for (keys.items) |key| {
                    const list = switch (key.kind) {
                        .root => &ix.root,
                        .id, .class, .tag, .attr => blk: {
                            const map = switch (key.kind) {
                                .id => &ix.ids,
                                .class => &ix.classes,
                                .tag => &ix.tags,
                                .attr, .root => &ix.attrs,
                            };
                            const gop = try map.getOrPut(a, key.name);
                            if (!gop.found_existing) gop.value_ptr.* = .empty;
                            break :blk gop.value_ptr;
                        },
                    };
                    // An entry once per bucket.
                    if (list.items.len == 0 or list.items[list.items.len - 1] != en) try list.append(a, en);
                }
            }
        }
    }
    return index;
}
