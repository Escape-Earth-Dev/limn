//! An arena allocator that grows by small chunks. `std.heap.ArenaAllocator`
//! makes each new buffer half again as large as all the earlier ones, so
//! its last buffer is committed but mostly unused (a layout of 18 MB asked
//! for 42 MB). Here a new chunk is a quarter of what the arena holds, from
//! `min_chunk` up to `chunk_size`, and only the last one is partly filled.
//! Thread-safe: a chunk is filled with an atomic bump; a new one is taken
//! under a lock. Allocations larger than a quarter of `chunk_size` get a
//! chunk of their own.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const ChunkArena = struct {
    child: Allocator,
    /// Bytes per chunk at most and at first (header included).
    chunk_size: usize = 256 * 1024,
    min_chunk: usize = 16 * 1024,
    /// Only ever used by one thread at a time (a thread's own scratch
    /// memory): allocations skip the atomic bump.
    unshared: bool = false,
    /// Bytes of the regular chunks (all of them, spare ones included).
    total: usize = 0,
    /// The chunk being filled.
    cur: std.atomic.Value(?*Chunk) = .init(null),
    /// Every chunk (newest first) and, after reset(), the regular ones kept
    /// for reuse.
    list: ?*Chunk = null,
    spare: ?*Chunk = null,
    lock: std.atomic.Value(bool) = .init(false),

    const Chunk = struct {
        next: ?*Chunk,
        /// Bytes of the chunk, header included.
        len: usize,
        /// Bytes used after the header.
        used: std.atomic.Value(usize),
        /// Made for one large allocation.
        dedicated: bool,

        fn data(c: *Chunk) [*]u8 {
            return @as([*]u8, @ptrCast(c)) + @sizeOf(Chunk);
        }

        fn cap(c: *const Chunk) usize {
            return c.len - @sizeOf(Chunk);
        }

        /// `n` bytes at `al` from the chunk, or null when they don't fit.
        fn bump(c: *Chunk, n: usize, al: Alignment, unshared: bool) ?[*]u8 {
            const base = @intFromPtr(c.data());
            if (unshared) {
                // (One thread: no atomic operation.)
                const start = al.forward(base + c.used.raw) - base;
                if (start + n > c.cap()) return null;
                c.used.raw = start + n;
                return @ptrFromInt(base + start);
            }
            var off = c.used.load(.monotonic);
            while (true) {
                const start = al.forward(base + off) - base;
                if (start + n > c.cap()) return null;
                // (One atomic operation unless another thread got in.)
                off = c.used.cmpxchgWeak(off, start + n, .monotonic, .monotonic) orelse return @ptrFromInt(base + start);
            }
        }

        fn holds(c: *Chunk, m: []u8) bool {
            const base = @intFromPtr(c.data());
            const at = @intFromPtr(m.ptr);
            return at >= base and at + m.len <= base + c.cap();
        }
    };

    pub fn init(child: Allocator) ChunkArena {
        return .{ .child = child };
    }

    pub fn deinit(a: *ChunkArena) void {
        freeList(a.child, a.list);
        freeList(a.child, a.spare);
        a.* = .{ .child = a.child, .chunk_size = a.chunk_size, .min_chunk = a.min_chunk, .unshared = a.unshared };
    }

    /// Frees everything allocated, keeping the regular chunks for reuse.
    pub fn reset(a: *ChunkArena) void {
        var c = a.list;
        while (c) |ch| {
            c = ch.next;
            if (!ch.dedicated) {
                ch.next = a.spare;
                a.spare = ch;
            } else a.child.rawFree(@as([*]u8, @ptrCast(ch))[0..ch.len], .of(Chunk), @returnAddress());
        }
        a.list = null;
        a.cur.store(null, .monotonic);
    }

    /// Whether the address is in one of the chunks in use.
    pub fn owns(a: *const ChunkArena, addr: usize) bool {
        var c = a.list;
        while (c) |ch| : (c = ch.next) {
            const base = @intFromPtr(ch);
            if (addr >= base and addr < base + ch.len) return true;
        }
        return false;
    }

    /// Bytes of the chunks in use.
    pub fn queryCapacity(a: *const ChunkArena) usize {
        var n: usize = 0;
        var c = a.list;
        while (c) |ch| : (c = ch.next) n += ch.len;
        return n;
    }

    /// Bytes allocated from the chunks in use (what queryCapacity() holds,
    /// minus what is unused).
    pub fn queryUsed(a: *const ChunkArena) usize {
        var n: usize = 0;
        var c = a.list;
        while (c) |ch| : (c = ch.next) n += ch.used.load(.monotonic);
        return n;
    }

    /// Frees spare chunks beyond `max_bytes` of them.
    pub fn trimSpare(a: *ChunkArena, max_bytes: usize) void {
        var kept: usize = 0;
        var prev: ?*Chunk = null;
        var c = a.spare;
        while (c) |ch| {
            const next = ch.next;
            if (kept + ch.len <= max_bytes) {
                kept += ch.len;
                prev = ch;
            } else {
                if (prev) |p| p.next = next else a.spare = next;
                a.total -= ch.len;
                a.child.rawFree(@as([*]u8, @ptrCast(ch))[0..ch.len], .of(Chunk), @returnAddress());
            }
            c = next;
        }
    }

    fn freeList(child: Allocator, first: ?*Chunk) void {
        var c = first;
        while (c) |ch| {
            c = ch.next;
            child.rawFree(@as([*]u8, @ptrCast(ch))[0..ch.len], .of(Chunk), @returnAddress());
        }
    }

    pub fn allocator(a: *ChunkArena) Allocator {
        return .{ .ptr = a, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn acquire(a: *ChunkArena) void {
        while (a.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn release(a: *ChunkArena) void {
        a.lock.store(false, .release);
    }

    /// A new chunk in the list (the lock held): a dedicated one of `len`
    /// bytes, or a regular one of at least `len`.
    fn newChunk(a: *ChunkArena, len: usize, dedicated: bool) ?*Chunk {
        // (Any spare chunk large enough.)
        if (!dedicated) {
            var prev: ?*Chunk = null;
            var it = a.spare;
            while (it) |s| : ({
                prev = s;
                it = s.next;
            }) if (s.len >= len) {
                if (prev) |p| p.next = s.next else a.spare = s.next;
                s.next = a.list;
                s.used = .init(0);
                a.list = s;
                return s;
            };
        }
        const size = if (dedicated) len else @max(len, std.math.clamp(std.mem.alignForward(usize, a.total / 4, 4096), a.min_chunk, a.chunk_size));
        const c: *Chunk = @ptrCast(@alignCast(a.child.rawAlloc(size, .of(Chunk), @returnAddress()) orelse return null));
        c.* = .{ .next = a.list, .len = size, .used = .init(0), .dedicated = dedicated };
        if (!dedicated) a.total += size;
        a.list = c;
        return c;
    }

    fn alloc(ctx: *anyopaque, n: usize, al: Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        const a: *ChunkArena = @ptrCast(@alignCast(ctx));
        const need = n + al.toByteUnits();
        if (need > (a.chunk_size - @sizeOf(Chunk)) / 4) {
            // A chunk of its own (the current one stays current).
            a.acquire();
            defer a.release();
            const c = a.newChunk(std.mem.alignForward(usize, @sizeOf(Chunk) + need, 4096), true) orelse return null;
            return c.bump(n, al, a.unshared);
        }
        while (true) {
            const c = a.cur.load(.acquire);
            if (c) |ch| if (ch.bump(n, al, a.unshared)) |p| return p;
            a.acquire();
            defer a.release();
            // (Another thread may have taken a new chunk meanwhile.)
            if (a.cur.load(.acquire) != c) continue;
            const nc = a.newChunk(std.mem.alignForward(usize, @sizeOf(Chunk) + need, 4096), false) orelse return null;
            a.cur.store(nc, .release);
        }
    }

    /// Shrinks in place; grows the last allocation of the current chunk in
    /// place when it fits.
    fn resize(ctx: *anyopaque, m: []u8, al: Alignment, new_len: usize, ret_addr: usize) bool {
        _ = al;
        _ = ret_addr;
        const a: *ChunkArena = @ptrCast(@alignCast(ctx));
        if (new_len <= m.len) return true;
        const c = a.cur.load(.acquire) orelse return false;
        if (!c.holds(m)) return false;
        const base = @intFromPtr(c.data());
        const end = @intFromPtr(m.ptr) - base + m.len;
        const new_end = end - m.len + new_len;
        if (new_end > c.cap()) return false;
        return c.used.cmpxchgStrong(end, new_end, .monotonic, .monotonic) == null;
    }

    fn remap(ctx: *anyopaque, m: []u8, al: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return if (resize(ctx, m, al, new_len, ret_addr)) m.ptr else null;
    }

    /// Takes back the last allocation of the current chunk.
    fn free(ctx: *anyopaque, m: []u8, al: Alignment, ret_addr: usize) void {
        _ = al;
        _ = ret_addr;
        const a: *ChunkArena = @ptrCast(@alignCast(ctx));
        const c = a.cur.load(.acquire) orelse return;
        if (!c.holds(m)) return;
        const base = @intFromPtr(c.data());
        const start = @intFromPtr(m.ptr) - base;
        _ = c.used.cmpxchgStrong(start + m.len, start, .monotonic, .monotonic);
    }
};

test "chunk arena" {
    var a = ChunkArena.init(std.testing.allocator);
    defer a.deinit();
    const al = a.allocator();
    var list: std.ArrayList(u32) = .empty;
    for (0..100_000) |i| try list.append(al, @intCast(i));
    for (list.items, 0..) |x, i| try std.testing.expectEqual(@as(u32, @intCast(i)), x);
    const big = try al.alloc(u8, 1 << 20);
    @memset(big, 7);
    const small = try al.create(u64);
    small.* = 9;
    try std.testing.expectEqual(@as(u8, 7), big[big.len - 1]);
    a.reset();
    const again = try al.alloc(u8, 100);
    @memset(again, 1);
}
