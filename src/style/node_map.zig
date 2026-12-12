//! Per-node values of one document in an array indexed by the nodes' ids
//! (`dom.Node.id`): lookups without hashing, and parallel stylers can fill
//! disjoint entries of one table. The array is split in pages shared
//! between a map and its clones until written (copy on write), so cloning a
//! large map to change a few entries is cheap.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;

const page_bits = 8;
const page_len = 1 << page_bits;

// house-rules: allow HR007 a generic type: the body is the struct declaration, whose methods are each short
pub fn NodeMap(comptime V: type) type {
    return struct {
        const Self = @This();

        pub const Slot = struct {
            node: ?*Node = null,
            // zlinter-disable-next-line no_undefined - read only while `node` is set, and put() sets both together
            value: V = undefined,
        };
        const Page = [page_len]Slot;

        doc: ?*const dom.Document = null,
        pages: []*Page = &.{},
        /// Pages this map may write (the others are shared with clones).
        owned: []bool = &.{},
        len: usize = 0,

        pub const empty: Self = .{};

        /// A map with room for every node `doc` has so far.
        pub fn init(a: Allocator, doc: *const dom.Document) !Self {
            var m: Self = .{ .doc = doc };
            try m.grow(a, doc.next_id);
            return m;
        }

        /// Room for ids below `n` (new pages are owned and empty).
        fn grow(m: *Self, a: Allocator, n: usize) !void {
            const want = (n + page_len - 1) >> page_bits;
            if (want <= m.pages.len) return;
            const pages = try a.alloc(*Page, want);
            const owned = try a.alloc(bool, want);
            @memcpy(pages[0..m.pages.len], m.pages);
            @memcpy(owned[0..m.pages.len], m.owned);
            const fresh = try a.alloc(Page, want - m.pages.len);
            for (fresh, pages[m.pages.len..], owned[m.pages.len..]) |*pg, *p, *o| {
                @memset(pg, .{});
                p.* = pg;
                o.* = true;
            }
            m.pages = pages;
            m.owned = owned;
        }

        fn slot(m: *const Self, n: *const Node) ?*Slot {
            if (n.document != m.doc or n.id == 0) return null;
            const p = n.id >> page_bits;
            if (p >= m.pages.len) return null;
            return &m.pages[p][n.id & (page_len - 1)];
        }

        pub fn get(m: *const Self, n: *const Node) ?V {
            const s = m.slot(n) orelse return null;
            return if (s.node != null) s.value else null;
        }

        pub fn contains(m: *const Self, n: *const Node) bool {
            const s = m.slot(n) orelse return false;
            return s.node != null;
        }

        pub fn count(m: *const Self) usize {
            return m.len;
        }

        /// A writable slot for `n` (copying its page if shared).
        fn writable(m: *Self, a: Allocator, n: *Node) !*Slot {
            std.debug.assert(n.id != 0);
            if (m.doc == null) m.doc = n.document;
            std.debug.assert(n.document == m.doc);
            try m.grow(a, @max(n.document.next_id, n.id + 1));
            const p = n.id >> page_bits;
            if (!m.owned[p]) {
                const copy = try a.create(Page);
                copy.* = m.pages[p].*;
                m.pages[p] = copy;
                m.owned[p] = true;
            }
            return &m.pages[p][n.id & (page_len - 1)];
        }

        /// Sets the value of node `n` (of the map's document; the table grows
        /// for nodes created after it).
        pub fn put(m: *Self, a: Allocator, n: *Node, v: V) !void {
            const s = try m.writable(a, n);
            if (s.node == null) m.len += 1;
            s.* = .{ .node = n, .value = v };
        }

        pub fn remove(m: *Self, a: Allocator, n: *Node) !bool {
            const s0 = m.slot(n) orelse return false;
            if (s0.node == null) return false;
            const s = try m.writable(a, n);
            s.* = .{};
            m.len -= 1;
            return true;
        }

        /// A copy sharing the pages until either writes them.
        pub fn clone(m: *const Self, a: Allocator) !Self {
            const pages = try a.dupe(*Page, m.pages);
            const owned = try a.alloc(bool, m.pages.len);
            @memset(owned, false);
            // The original no longer owns them alone either.
            @memset(@constCast(m.owned), false);
            return .{ .doc = m.doc, .pages = pages, .owned = owned, .len = m.len };
        }

        /// Appends the nodes whose entries differ between `new` and `old`
        /// (pages they share are skipped).
        pub fn changedNodes(new: *const Self, old: *const Self, a: Allocator, out: *std.ArrayList(*Node)) !void {
            const n = @max(new.pages.len, old.pages.len);
            for (0..n) |p| {
                const np: ?*Page = if (p < new.pages.len) new.pages[p] else null;
                const op: ?*Page = if (p < old.pages.len) old.pages[p] else null;
                if (np == op) continue;
                slots: for (0..page_len) |i| {
                    const ns: Slot = if (np) |x| x[i] else .{};
                    const os: Slot = if (op) |x| x[i] else .{};
                    if (ns.node == null and os.node == null) continue :slots;
                    if (ns.node != null and os.node != null and std.meta.eql(ns.value, os.value)) continue :slots;
                    try out.append(a, (ns.node orelse os.node).?);
                }
            }
        }

        pub const Entry = struct { key_ptr: *const *Node, value_ptr: *V };

        const Iterator = struct {
            pages: []*Page,
            i: usize = 0,

            pub fn next(it: *Iterator) ?Entry {
                while (it.i < it.pages.len * page_len) {
                    const s = &it.pages[it.i >> page_bits][it.i & (page_len - 1)];
                    it.i += 1;
                    if (s.node != null) return .{ .key_ptr = &(s.node.?), .value_ptr = &s.value };
                }
                return null;
            }
        };

        /// Entries in node creation order.
        pub fn iterator(m: *const Self) Iterator {
            return .{ .pages = m.pages };
        }

        const ValueIterator = struct {
            inner: Iterator,

            pub fn next(it: *ValueIterator) ?*V {
                const e = it.inner.next() orelse return null;
                return e.value_ptr;
            }
        };

        pub fn valueIterator(m: *const Self) ValueIterator {
            return .{ .inner = m.iterator() };
        }
    };
}
