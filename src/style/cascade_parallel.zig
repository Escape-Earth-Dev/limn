//! Parallel styling: large documents' subtrees styled by workers on the
//! context's thread pool (same results as styling in tree order).

const std = @import("std");
const Allocator = std.mem.Allocator;
const ChunkArena = @import("../chunk_arena.zig").ChunkArena;
const dom = @import("../dom.zig");
const Node = dom.Node;
const selector = @import("../css/selector.zig");
const computed = @import("computed.zig");
const text_mod = @import("../text.zig");
const ComputedStyle = computed.ComputedStyle;
const Styles = @import("cascade.zig").Styles;
const Cascader = @import("cascader.zig").Cascader;
const AncestorFilter = @import("cascade_index.zig").AncestorFilter;
const ShareCache = @import("cascade_share.zig").ShareCache;

/// A text backend whose calls are serialized (styling workers resolve
/// fonts for font-relative units; backends need not be thread-safe).
const LockedText = struct {
    inner: text_mod.TextBackend,
    busy: std.atomic.Value(bool) = .init(false),

    fn backend(l: *LockedText) text_mod.TextBackend {
        return .{ .ptr = l, .vtable = &vtable };
    }

    const vtable: text_mod.TextBackend.VTable = .{ .resolveFont = resolveFont, .metrics = metrics, .shape = shape, .hasFeature = hasFeature };

    fn acquire(l: *LockedText) void {
        while (l.busy.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn release(l: *LockedText) void {
        l.busy.store(false, .release);
    }

    fn resolveFont(ptr: *anyopaque, q: text_mod.FontQuery) text_mod.FontId {
        const l: *LockedText = @ptrCast(@alignCast(ptr));
        l.acquire();
        defer l.release();
        return l.inner.resolveFont(q);
    }

    fn metrics(ptr: *anyopaque, font: text_mod.FontId, size: f32) text_mod.FontMetrics {
        const l: *LockedText = @ptrCast(@alignCast(ptr));
        l.acquire();
        defer l.release();
        return l.inner.metrics(font, size);
    }

    fn shape(ptr: *anyopaque, font: text_mod.FontId, size: f32, t: []const u21, out: text_mod.ShapeOut, opts: text_mod.ShapeOptions) void {
        const l: *LockedText = @ptrCast(@alignCast(ptr));
        l.acquire();
        defer l.release();
        l.inner.vtable.shape(l.inner.ptr, font, size, t, out, opts);
    }

    fn hasFeature(ptr: *anyopaque, font: text_mod.FontId, tag: [4]u8) bool {
        const l: *LockedText = @ptrCast(@alignCast(ptr));
        l.acquire();
        defer l.release();
        return l.inner.hasFeature(font, tag);
    }
};

/// Elements in the subtree of `n` (`n` included), counting no further
/// than `limit`.
fn countElements(n: *Node, limit: usize) usize {
    var total: usize = 1;
    var ch = n.first_child;
    while (ch) |x| : (ch = x.next_sibling) {
        if (total > limit) break;
        if (x.isElement()) total += countElements(x, limit - total);
    }
    return total;
}

/// A run of `count` sibling elements from `node`, with their subtrees
/// (see sibling_runs): a task of computeParallel().
const StyleTask = struct { node: *Node, parent: *const ComputedStyle, count: u32 };

/// computeParallel()'s shared queue of tasks.
const TaskQueue = struct {
    busy: std.atomic.Value(bool) = .init(false),
    tasks: std.ArrayList(StyleTask) = .empty,
    /// tasks.items.len, read without the lock.
    queued: std.atomic.Value(usize) = .init(0),
    /// Tasks queued or being styled.
    pending: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
    grain: usize,
    gpa: Allocator,

    fn acquire(q: *TaskQueue) void {
        // (Waiting workers read the flag, not write it: the
        // worker holding the lock keeps its cache line.)
        while (q.busy.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            while (q.busy.load(.monotonic)) std.atomic.spinLoopHint();
        }
    }
    fn release(q: *TaskQueue) void {
        q.busy.store(false, .release);
    }
    fn take(q: *TaskQueue) ?StyleTask {
        var spins: usize = 0;
        while (true) {
            if (q.queued.load(.acquire) > 0) {
                q.acquire();
                const t = q.tasks.pop();
                q.queued.store(q.tasks.items.len, .release);
                q.release();
                if (t) |x| return x;
            } else if (q.pending.load(.acquire) == 0 or q.failed.load(.acquire)) return null;
            spins += 1;
            // (A yield the OS refuses: spin instead.)
            if (spins % 64 == 0) std.Thread.yield() catch std.atomic.spinLoopHint() else std.atomic.spinLoopHint();
        }
    }
    /// A task is done, having queued `children` (and kept one more
    /// for its worker when `kept`).
    fn finish(q: *TaskQueue, children: []const StyleTask, kept: bool) void {
        if (children.len > 0) {
            q.acquire();
            defer q.release();
            q.tasks.appendSlice(q.gpa, children) catch {
                q.failed.store(true, .release);
                return;
            };
            q.queued.store(q.tasks.items.len, .release);
            _ = q.pending.fetchAdd(children.len, .release);
        }
        if (!kept) _ = q.pending.fetchSub(1, .acq_rel);
    }
    fn fail(q: *TaskQueue) void {
        q.failed.store(true, .release);
    }
};

// Siblings are handed out in runs of about 16 elements (with their
// subtrees), not one by one: a long list of small siblings would
// otherwise be a task per element, and the workers would spend
// their time on the queue's lock and on each other's cache lines
// (Stylo hands out work units of up to 16 nodes the same way,
// style_traversal.rs WORK_UNIT_MAX).
const sibling_runs = struct {
    const elements = 16;
    /// Appends the children of `parent` as runs of siblings of
    /// about `elements` elements (with their descendants, counted
    /// up to `elements`), last run first (the queue pops the
    /// first).
    fn split(out: *std.ArrayList(StyleTask), gpa: Allocator, parent: *Node, style: *const ComputedStyle) !void {
        var first: ?*Node = null;
        var count: u32 = 0;
        var size: usize = 0;
        var ch = parent.last_child;
        while (ch) |x| : (ch = x.prev_sibling) {
            if (!x.isElement()) continue;
            const n = countElements(x, elements);
            if (count > 0 and size + n > elements) {
                try out.append(gpa, .{ .node = first.?, .parent = style, .count = count });
                count = 0;
                size = 0;
            }
            first = x;
            count += 1;
            size += n;
        }
        if (count > 0) try out.append(gpa, .{ .node = first.?, .parent = style, .count = count });
    }
};

/// A thread of computeParallel().
const Worker = struct {
    c: Cascader,
    styles: Styles,
    arena: ChunkArena,
    filter: AncestorFilter,
    children: std.ArrayList(StyleTask),
    err: ?anyerror,
    /// Set up (each worker sets itself up on its own thread).
    ready: bool,

    /// What every worker starts from.
    const Setup = struct {
        main: *const Cascader,
        text: ?text_mod.TextBackend,
        state: selector.State,
        q: *TaskQueue,
    };

    fn init(w: *Worker, s: *const Setup) void {
        const m = s.main;
        w.* = .{ .c = m.*, .styles = .{ .arena = .init(m.gpa) }, .arena = .init(m.gpa), .filter = .{}, .children = .empty, .err = null, .ready = true };
        w.styles.root_font_size = m.styles.root_font_size;
        w.styles.keyframes = m.styles.keyframes;
        w.styles.font_faces = m.styles.font_faces;
        w.styles.counter_styles = m.styles.counter_styles;
        // The tables are shared: workers fill disjoint entries.
        w.styles.map = m.styles.map;
        w.styles.pseudo = m.styles.pseudo;
        w.styles.subtree = m.styles.subtree;
        const wc = &w.c;
        wc.arena = w.arena.allocator();
        wc.styles = &w.styles;
        wc.filter = &w.filter;
        wc.shared = m.styles;
        wc.ctx.text = s.text;
        wc.matched = .empty;
        wc.slots = .empty;
        wc.hint_blocks = .empty;
        wc.hint_cache = .empty;
        wc.hint_decls = .empty;
        wc.cell_hint_table = null;
        wc.media_cache = .empty;
        wc.candidates = .empty;
        wc.lists = .empty;
        wc.dependent = .empty;
        wc.style_attrs = .empty;
        wc.subst_cache = .empty;
        wc.share_heads = .empty;
        wc.share_entries = .empty;
        wc.share_slots = .empty;
        wc.index_arena = null;
        wc.pseudo_origin = null;
    }
    fn run(w: *Worker, s: *const Setup) void {
        init(w, s);
        const saved = selector.state;
        selector.state = s.state;
        defer selector.state = saved;
        var next: ?StyleTask = null;
        while (next orelse s.q.take()) |t| {
            next = step(w, s.q, t) catch |e| {
                w.err = e;
                s.q.fail();
                return;
            };
        }
    }
    /// Styles a task; returns the task to style next (the first run
    /// of children it splits off: the worker carries on down the
    /// tree, as Stylo's tail-call dispatch does).
    fn step(w: *Worker, q: *TaskQueue, t: StyleTask) !?StyleTask {
        // (The siblings have the same ancestors.)
        w.filter.ancestors(t.node, true);
        defer w.filter.ancestors(t.node, false);
        w.children.clearRetainingCapacity();
        var left = t.count;
        var it: ?*Node = t.node;
        while (it) |x| : (it = x.next_sibling) {
            if (left == 0) break;
            if (!x.isElement()) continue;
            left -= 1;
            const s_ = try w.c.computeElement(x, t.parent);
            if (countElements(x, q.grain) > q.grain) {
                // Large: its children become tasks.
                try sibling_runs.split(&w.children, q.gpa, x, s_);
                continue;
            }
            try w.c.computeChildren(x, s_);
        }
        const keep = w.children.pop();
        q.finish(w.children.items, keep != null);
        return keep;
    }
};

/// Styles the document below the root in parallel: runs of sibling
/// subtrees are tasks of a shared queue; a worker styling a large
/// subtree styles its root, queues runs of its children and carries on
/// with the first. Workers set themselves up on their own threads and
/// have their own caches and arenas; the results are merged. False if
/// the document is too small to bother.
pub fn computeParallel(c: *Cascader, io: std.Io, root: *Node, root_style: *const ComputedStyle) !bool {
    const threads = std.Thread.getCpuCount() catch 1;
    if (threads < 2) return false;
    const total = countElements(root, std.math.maxInt(usize));
    if (total < 300) return false;
    var queue: TaskQueue = .{ .grain = @max(16, total / (threads * 8)), .gpa = c.gpa };
    defer queue.tasks.deinit(c.gpa);
    try sibling_runs.split(&queue.tasks, c.gpa, root, root_style);
    queue.queued.raw = queue.tasks.items.len;
    queue.pending.raw = queue.tasks.items.len;
    var locked: ?LockedText = null;
    const text: ?text_mod.TextBackend = if (c.ctx.text) |tb| blk: {
        locked = .{ .inner = tb };
        break :blk locked.?.backend();
    } else null;
    const n_workers = @min(threads, 32);
    const workers = try c.gpa.alloc(Worker, n_workers);
    defer c.gpa.free(workers);
    for (workers) |*w| w.ready = false;
    var merged = false;
    defer for (workers) |*w| if (w.ready) {
        w.c.deinit();
        w.children.deinit(c.gpa);
        if (!merged) w.arena.deinit();
    };
    const base_len = c.styles.map.len;
    const base_pseudo_len = c.styles.pseudo.len;
    const setup: Worker.Setup = .{ .main = c, .text = text, .state = selector.state, .q = &queue };
    var g: std.Io.Group = .init;
    for (workers[1..]) |*w| g.async(io, Worker.run, .{ w, &setup });
    Worker.run(&workers[0], &setup);
    // (Every worker has finished even then: keep the results, and
    // leave the cancelation to the caller's next cancelation point.)
    g.await(io) catch |err| switch (err) {
        error.Canceled => io.recancel(),
    };
    for (workers) |*w| if (w.err) |e| return e;
    if (queue.failed.raw) return error.OutOfMemory;
    // Merge: the styles and their arenas move to the main result.
    for (workers) |*w| try c.dependent.appendSlice(c.gpa, w.c.dependent.items);
    {
        var sc: ShareCache = .{ .heads = c.share_heads, .entries = c.share_entries, .inputs = c.shareInputs() };
        defer {
            c.share_heads = sc.heads;
            c.share_entries = sc.entries;
        }
        for (workers) |*w| for (w.c.share_entries.items) |e| try sc.add(c.gpa, e);
    }
    for (workers) |*w| {
        c.styles.map.len += w.styles.map.len - base_len;
        c.styles.pseudo.len += w.styles.pseudo.len - base_pseudo_len;
    }
    try c.styles.worker_arenas.ensureUnusedCapacity(c.styles.arena.child, workers.len);
    for (workers) |*w| c.styles.worker_arenas.appendAssumeCapacity(w.arena);
    merged = true;
    return true;
}

pub fn computeChildren(c: *Cascader, parent: *Node, parent_style: *const ComputedStyle) Allocator.Error!void {
    if (c.filter) |f| f.element(parent, true);
    defer if (c.filter) |f| f.element(parent, false);
    var child = parent.first_child;
    while (child) |n| : (child = n.next_sibling) {
        if (!n.isElement()) continue;
        const s = try c.computeElement(n, parent_style);
        try c.computeChildren(n, s);
    }
}
