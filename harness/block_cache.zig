//! An allocator for one thread's short-lived buffers (stb_truetype's working
//! memory while the raster threads rasterize glyphs): freed blocks are kept
//! by size class and handed out again, most recently freed first, so that
//! after its first items a worker thread no longer calls the shared heap
//! (whose lock the workers otherwise queue for, and which maps and unmaps
//! its larger blocks each time). Not thread-safe: one per thread. deinit()
//! gives the blocks back.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const BlockCache = struct {
    child: Allocator,
    /// Free blocks of each size class (min_size << class bytes).
    free_lists: [classes]?*Node = @splat(null),

    const min_shift = 6;
    const classes = 26;
    const block_align: Alignment = .@"64";
    const Node = struct { next: ?*Node };

    pub fn init(child: Allocator) BlockCache {
        return .{ .child = child };
    }

    pub fn deinit(c: *BlockCache) void {
        for (&c.free_lists, 0..) |*list, class| {
            var n = list.*;
            while (n) |node| {
                n = node.next;
                c.child.rawFree(@as([*]u8, @ptrCast(node))[0..sizeOf(class)], block_align, @returnAddress());
            }
            list.* = null;
        }
    }

    pub fn allocator(c: *BlockCache) Allocator {
        return .{ .ptr = c, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn sizeOf(class: usize) usize {
        return @as(usize, 1) << @intCast(class + min_shift);
    }

    /// The size class of a request (null: not cached).
    fn classOf(n: usize, al: Alignment) ?usize {
        if (al.compare(.gt, block_align)) return null;
        const bits = std.math.log2_int_ceil(usize, @max(n, 1));
        const class = if (bits <= min_shift) 0 else bits - min_shift;
        return if (class < classes) class else null;
    }

    fn alloc(ctx: *anyopaque, n: usize, al: Alignment, ret_addr: usize) ?[*]u8 {
        const c: *BlockCache = @ptrCast(@alignCast(ctx));
        const class = classOf(n, al) orelse return c.child.rawAlloc(n, al, ret_addr);
        if (c.free_lists[class]) |node| {
            c.free_lists[class] = node.next;
            return @ptrCast(node);
        }
        return c.child.rawAlloc(sizeOf(class), block_align, ret_addr);
    }

    /// In place while the size class stays the same.
    fn resize(ctx: *anyopaque, m: []u8, al: Alignment, new_len: usize, ret_addr: usize) bool {
        const c: *BlockCache = @ptrCast(@alignCast(ctx));
        const class = classOf(m.len, al) orelse return c.child.rawResize(m, al, new_len, ret_addr);
        return classOf(new_len, al) == class;
    }

    fn remap(ctx: *anyopaque, m: []u8, al: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return if (resize(ctx, m, al, new_len, ret_addr)) m.ptr else null;
    }

    fn free(ctx: *anyopaque, m: []u8, al: Alignment, ret_addr: usize) void {
        const c: *BlockCache = @ptrCast(@alignCast(ctx));
        const class = classOf(m.len, al) orelse return c.child.rawFree(m, al, ret_addr);
        const node: *Node = @ptrCast(@alignCast(m.ptr));
        node.next = c.free_lists[class];
        c.free_lists[class] = node;
    }
};

test "blocks are reused by size class" {
    var cache = BlockCache.init(std.testing.allocator);
    defer cache.deinit();
    const a = cache.allocator();
    const x = try a.alloc(u8, 1000);
    const px = x.ptr;
    a.free(x);
    const y = try a.alloc(u8, 600);
    try std.testing.expect(y.ptr == px);
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(a);
    for (0..5000) |i| try list.append(a, @intCast(i));
    for (list.items, 0..) |v, i| try std.testing.expect(v == i);
    a.free(y);
    const z = try a.alloc(u64, 1 << 20);
    a.free(z);
}
