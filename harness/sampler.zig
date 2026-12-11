//! A minimal sampling profiler for `limn bench --sample <stage>`
//! (Windows x86-64 only): a thread suspends the profiled thread about
//! every millisecond and records its instruction pointer. The samples are
//! attributed to functions and source lines through dbghelp.dll (loaded at
//! run time, so normal runs don't pay for it) and the executable's PDB.

const std = @import("std");
const builtin = @import("builtin");
const w = std.os.windows;

pub const supported = builtin.os.tag == .windows and builtin.cpu.arch == .x86_64;

extern "kernel32" fn OpenThread(access: u32, inherit: c_int, id: u32) callconv(.winapi) ?w.HANDLE;
extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
extern "kernel32" fn SuspendThread(h: w.HANDLE) callconv(.winapi) u32;
extern "kernel32" fn ResumeThread(h: w.HANDLE) callconv(.winapi) u32;
extern "kernel32" fn GetThreadContext(h: w.HANDLE, ctx: *w.CONTEXT) callconv(.winapi) c_int;
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
extern "kernel32" fn LoadLibraryA(name: [*:0]const u8) callconv(.winapi) ?w.HMODULE;
extern "kernel32" fn GetProcAddress(m: w.HMODULE, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) w.HANDLE;
extern "kernel32" fn CloseHandle(h: w.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn GetModuleFileNameA(m: ?w.HMODULE, buf: [*]u8, size: u32) callconv(.winapi) u32;

const THREAD_SUSPEND_RESUME = 0x0002;
const THREAD_GET_CONTEXT = 0x0008;
const CONTEXT_CONTROL = 0x00100001;

const SymbolInfo = extern struct {
    SizeOfStruct: u32,
    TypeIndex: u32,
    Reserved: [2]u64,
    Index: u32,
    Size: u32,
    ModBase: u64,
    Flags: u32,
    Value: u64,
    Address: u64,
    Register: u32,
    Scope: u32,
    Tag: u32,
    NameLen: u32,
    MaxNameLen: u32,
    Name: [1]u8,
};

const Line64 = extern struct {
    SizeOfStruct: u32,
    Key: ?*anyopaque,
    LineNumber: u32,
    FileName: ?[*:0]const u8,
    Address: u64,
};

const max_samples = 1 << 20;
/// Call stacks kept for the first samples (inclusive times).
const max_stacks = 1 << 16;
const stack_depth = 32;
const CONTEXT_FULL = 0x0010000B;

pub const Sampler = struct {
    samples: []u64,
    /// The return addresses above each sample's instruction pointer.
    stacks: [][stack_depth]u64,
    count: std.atomic.Value(usize) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    running: std.atomic.Value(bool) = .init(false),
    target: w.HANDLE,
    thread: std.Thread,

    /// Starts sampling the calling thread (paused until resume()).
    pub fn init(gpa: std.mem.Allocator) !*Sampler {
        if (!supported) return error.Unsupported;
        if (LoadLibraryA("winmm.dll")) |mm| if (GetProcAddress(mm, "timeBeginPeriod")) |p| {
            const f: *const fn (u32) callconv(.winapi) u32 = @ptrCast(p);
            _ = f(1);
        };
        const s = try gpa.create(Sampler);
        s.* = .{
            .samples = try gpa.alloc(u64, max_samples),
            .stacks = try gpa.alloc([stack_depth]u64, max_stacks),
            .target = OpenThread(THREAD_SUSPEND_RESUME | THREAD_GET_CONTEXT, 0, GetCurrentThreadId()) orelse return error.OpenThreadFailed,
            .thread = undefined,
        };
        s.thread = try std.Thread.spawn(.{}, loop, .{s});
        return s;
    }

    pub fn resume_(s: *Sampler) void {
        s.running.store(true, .release);
    }

    pub fn pause(s: *Sampler) void {
        s.running.store(false, .release);
    }

    fn loop(s: *Sampler) void {
        var ctx: w.CONTEXT align(16) = undefined;
        while (!s.stop.load(.acquire)) {
            Sleep(1);
            if (!s.running.load(.acquire)) continue;
            if (SuspendThread(s.target) == 0xFFFFFFFF) continue;
            ctx.ContextFlags = CONTEXT_FULL;
            const ok = GetThreadContext(s.target, &ctx) != 0;
            if (!ok) {
                _ = ResumeThread(s.target);
                continue;
            }
            const i = s.count.load(.monotonic);
            if (i < s.samples.len) {
                s.samples[i] = ctx.Rip;
                if (i < s.stacks.len) unwind(&ctx, &s.stacks[i]);
                s.count.store(i + 1, .release);
            }
            _ = ResumeThread(s.target);
        }
    }

    /// Walks the (suspended) thread's stack from `ctx` (x64 unwind data).
    fn unwind(ctx: *w.CONTEXT, out: *[stack_depth]u64) void {
        @memset(out, 0);
        var hist: w.UNWIND_HISTORY_TABLE = std.mem.zeroes(w.UNWIND_HISTORY_TABLE);
        for (out) |*slot| {
            const ip = ctx.Rip;
            const sp = ctx.Rsp;
            if (ip == 0 or sp == 0 or sp % 8 != 0) return;
            var base: usize = 0;
            if (w.ntdll.RtlLookupFunctionEntry(ip, &base, &hist)) |rf| {
                var hd: ?*anyopaque = null;
                var ef: usize = 0;
                _ = w.ntdll.RtlVirtualUnwind(w.UNW_FLAG_NHANDLER, base, ip, rf, ctx, &hd, &ef, null);
            } else {
                ctx.Rip = @as(*const u64, @ptrFromInt(sp)).*;
                ctx.Rsp = sp + 8;
            }
            if (ctx.Rsp <= sp) return;
            slot.* = ctx.Rip;
        }
    }

    /// Stops sampling and prints the functions and lines with the most
    /// samples.
    pub fn report(s: *Sampler, gpa: std.mem.Allocator) void {
        s.stop.store(true, .release);
        s.thread.join();
        _ = CloseHandle(s.target);
        defer {
            gpa.free(s.samples);
            gpa.free(s.stacks);
            gpa.destroy(s);
        }
        const n = s.count.load(.acquire);
        std.debug.print("{d} samples\n", .{n});
        if (n == 0) return;
        const dbghelp = LoadLibraryA("dbghelp.dll") orelse return;
        const SymSetOptions: *const fn (u32) callconv(.winapi) u32 = @ptrCast(GetProcAddress(dbghelp, "SymSetOptions") orelse return);
        const SymInitialize: *const fn (w.HANDLE, ?[*:0]const u8, c_int) callconv(.winapi) c_int = @ptrCast(GetProcAddress(dbghelp, "SymInitialize") orelse return);
        const SymFromAddr: *const fn (w.HANDLE, u64, ?*u64, *SymbolInfo) callconv(.winapi) c_int = @ptrCast(GetProcAddress(dbghelp, "SymFromAddr") orelse return);
        const SymGetLineFromAddr64: *const fn (w.HANDLE, u64, *u32, *Line64) callconv(.winapi) c_int = @ptrCast(GetProcAddress(dbghelp, "SymGetLineFromAddr64") orelse return);
        const proc = GetCurrentProcess();
        _ = SymSetOptions(0x2 | 0x4 | 0x10); // undname, deferred loads, load lines
        // Search the executable's directory for its PDB.
        var exe_buf: [1024]u8 = undefined;
        const exe_len = GetModuleFileNameA(null, &exe_buf, exe_buf.len);
        var dir_buf: [1024:0]u8 = undefined;
        const dir = std.fs.path.dirname(exe_buf[0..exe_len]) orelse ".";
        @memcpy(dir_buf[0..dir.len], dir);
        dir_buf[dir.len] = 0;
        if (SymInitialize(proc, dir_buf[0..dir.len :0], 1) == 0) {
            std.debug.print("SymInitialize failed\n", .{});
            return;
        }

        var funcs: std.StringArrayHashMapUnmanaged(u32) = .empty;
        defer funcs.deinit(gpa);
        var lines: std.StringArrayHashMapUnmanaged(u32) = .empty;
        defer lines.deinit(gpa);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var buf: [@sizeOf(SymbolInfo) + 512]u8 align(8) = undefined;
        for (s.samples[0..n]) |pc| {
            const info: *SymbolInfo = @ptrCast(&buf);
            info.SizeOfStruct = @sizeOf(SymbolInfo);
            info.MaxNameLen = 500;
            const name: []const u8 = if (SymFromAddr(proc, pc, null, info) != 0)
                a.dupe(u8, (@as([*]const u8, @ptrCast(&info.Name)))[0..info.NameLen]) catch continue
            else
                "?";
            const g = funcs.getOrPut(gpa, name) catch continue;
            if (!g.found_existing) g.value_ptr.* = 0;
            g.value_ptr.* += 1;
            var line: Line64 = .{ .SizeOfStruct = @sizeOf(Line64), .Key = null, .LineNumber = 0, .FileName = null, .Address = 0 };
            var disp: u32 = 0;
            if (SymGetLineFromAddr64(proc, pc, &disp, &line) != 0) {
                const file = std.fs.path.basename(std.mem.span(line.FileName.?));
                const key = std.fmt.allocPrint(a, "{s}:{d}", .{ file, line.LineNumber }) catch continue;
                const gl = lines.getOrPut(gpa, key) catch continue;
                if (!gl.found_existing) gl.value_ptr.* = 0;
                gl.value_ptr.* += 1;
            }
        }
        printTop("functions", &funcs, n);
        printTop("lines", &lines, n);
        // Inclusive: each function counted once per sample it is on the
        // stack of.
        var incl: std.StringArrayHashMapUnmanaged(u32) = .empty;
        defer incl.deinit(gpa);
        var names: std.AutoHashMapUnmanaged(u64, []const u8) = .empty;
        defer names.deinit(gpa);
        const ns = @min(n, s.stacks.len);
        var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
        defer seen.deinit(gpa);
        for (0..ns) |k| {
            seen.clearRetainingCapacity();
            var frames: [stack_depth + 1]u64 = undefined;
            frames[0] = s.samples[k];
            @memcpy(frames[1..], &s.stacks[k]);
            for (frames) |pc| {
                if (pc == 0) break;
                const gn = names.getOrPut(gpa, pc) catch continue;
                if (!gn.found_existing) {
                    const info: *SymbolInfo = @ptrCast(&buf);
                    info.SizeOfStruct = @sizeOf(SymbolInfo);
                    info.MaxNameLen = 500;
                    gn.value_ptr.* = if (SymFromAddr(proc, pc -| 1, null, info) != 0)
                        a.dupe(u8, (@as([*]const u8, @ptrCast(&info.Name)))[0..info.NameLen]) catch "?"
                    else
                        "?";
                }
                seen.put(gpa, gn.value_ptr.*, {}) catch continue;
            }
            for (seen.keys()) |name| {
                const g = incl.getOrPut(gpa, name) catch continue;
                if (!g.found_existing) g.value_ptr.* = 0;
                g.value_ptr.* += 1;
            }
        }
        printTopN("inclusive", &incl, ns, 60);

        // LIMN_SAMPLE_CALLERS=name[,name...]: for samples whose leaf is one
        // of those functions, the chains of the callers above it.
        const want = std.mem.span(std.c.getenv("LIMN_SAMPLE_CALLERS") orelse return);
        var it = std.mem.splitScalar(u8, want, ',');
        while (it.next()) |target| {
            var chains: std.StringArrayHashMapUnmanaged(u32) = .empty;
            defer chains.deinit(gpa);
            var hits: usize = 0;
            for (0..ns) |k| {
                var frames: [stack_depth + 1]u64 = undefined;
                frames[0] = s.samples[k];
                @memcpy(frames[1..], &s.stacks[k]);
                // Find the deepest frame named `target`.
                var at: ?usize = null;
                for (frames, 0..) |pc, fi| {
                    if (pc == 0) break;
                    const nm = names.get(pc) orelse continue;
                    if (std.mem.eql(u8, nm, target)) {
                        at = fi;
                        break;
                    }
                }
                const start = at orelse continue;
                hits += 1;
                var key: std.ArrayList(u8) = .empty;
                var depth: usize = 0;
                for (frames[start + 1 ..]) |pc| {
                    if (pc == 0 or depth == 4) break;
                    const nm = names.get(pc) orelse "?";
                    if (depth > 0) key.appendSlice(a, " < ") catch break;
                    key.appendSlice(a, nm) catch break;
                    depth += 1;
                }
                const g = chains.getOrPut(gpa, key.items) catch continue;
                if (!g.found_existing) g.value_ptr.* = 0;
                g.value_ptr.* += 1;
            }
            std.debug.print("-- callers of {s} ({d} samples)\n", .{ target, hits });
            printTopN("chains", &chains, ns, 15);
        }
    }

    fn printTop(title: []const u8, map: *std.StringArrayHashMapUnmanaged(u32), n: usize) void {
        printTopN(title, map, n, 30);
    }

    fn printTopN(title: []const u8, map: *std.StringArrayHashMapUnmanaged(u32), n: usize, top: usize) void {
        const Ctx = struct {
            vals: []const u32,
            pub fn lessThan(c: @This(), x: usize, y: usize) bool {
                return c.vals[x] > c.vals[y];
            }
        };
        map.sort(Ctx{ .vals = map.values() });
        std.debug.print("-- top {s}\n", .{title});
        for (map.keys()[0..@min(top, map.count())], map.values()[0..@min(top, map.count())]) |k, v| {
            std.debug.print("{d:>6.1}%  {s}\n", .{ @as(f64, @floatFromInt(v)) * 100 / @as(f64, @floatFromInt(n)), k });
        }
    }
};

extern "kernel32" fn RtlCaptureStackBackTrace(skip: u32, count: u32, frames: [*]?*anyopaque, hash: ?*u32) callconv(.winapi) u16;

/// Allocation profile (`limn memstat --alloc`): an allocator that
/// attributes the bytes it allocates to the first caller outside the
/// standard library (stack captured per allocation; single-threaded use).
pub const AllocProfile = struct {
    child: std.mem.Allocator,
    gpa: std.mem.Allocator,
    /// Bytes by captured stack (frames 0..depth).
    stacks: std.AutoHashMapUnmanaged([depth]usize, usize) = .empty,
    /// Recording (allocations outside are not counted), and frees seen.
    active: bool = true,
    record_frees: bool = false,
    /// Count calls instead of bytes.
    count_calls: bool = false,
    frees: usize = 0,
    freed_bytes: usize = 0,

    const depth = 10;

    pub fn allocator(p: *AllocProfile) std.mem.Allocator {
        return .{ .ptr = p, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn note(p: *AllocProfile, bytes: usize) void {
        if (!p.active) return;
        var frames: [depth + 2]?*anyopaque = @splat(null);
        _ = RtlCaptureStackBackTrace(2, depth, &frames, null);
        var key: [depth]usize = @splat(0);
        for (0..depth) |i| key[i] = @intFromPtr(frames[i]);
        const g = p.stacks.getOrPut(p.gpa, key) catch return;
        if (!g.found_existing) g.value_ptr.* = 0;
        g.value_ptr.* += if (p.count_calls) 1 else bytes;
    }

    fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const p: *AllocProfile = @ptrCast(@alignCast(ctx));
        p.note(len);
        return p.child.rawAlloc(len, al, ra);
    }
    fn resize(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const p: *AllocProfile = @ptrCast(@alignCast(ctx));
        const ok = p.child.rawResize(mem, al, new_len, ra);
        if (ok and new_len > mem.len) p.note(new_len - mem.len);
        return ok;
    }
    fn remap(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const p: *AllocProfile = @ptrCast(@alignCast(ctx));
        const r = p.child.rawRemap(mem, al, new_len, ra);
        if (r != null and new_len > mem.len) p.note(new_len - mem.len);
        return r;
    }
    fn free(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, ra: usize) void {
        const p: *AllocProfile = @ptrCast(@alignCast(ctx));
        if (p.active) {
            p.frees += 1;
            p.freed_bytes += mem.len;
            // (Frees are recorded as allocations of their size, to find them.)
            if (p.record_frees) p.note(mem.len);
        }
        p.child.rawFree(mem, al, ra);
    }

    /// Prints the callers (outside std) with the most bytes.
    pub fn report(p: *AllocProfile) void {
        const gpa = p.gpa;
        const dbghelp = LoadLibraryA("dbghelp.dll") orelse return;
        const SymSetOptions: *const fn (u32) callconv(.winapi) u32 = @ptrCast(GetProcAddress(dbghelp, "SymSetOptions") orelse return);
        const SymInitialize: *const fn (w.HANDLE, ?[*:0]const u8, c_int) callconv(.winapi) c_int = @ptrCast(GetProcAddress(dbghelp, "SymInitialize") orelse return);
        const SymFromAddr: *const fn (w.HANDLE, u64, ?*u64, *SymbolInfo) callconv(.winapi) c_int = @ptrCast(GetProcAddress(dbghelp, "SymFromAddr") orelse return);
        const SymGetLineFromAddr64: *const fn (w.HANDLE, u64, *u32, *Line64) callconv(.winapi) c_int = @ptrCast(GetProcAddress(dbghelp, "SymGetLineFromAddr64") orelse return);
        const proc = GetCurrentProcess();
        _ = SymSetOptions(0x2 | 0x4 | 0x10);
        var exe_buf: [1024]u8 = undefined;
        const exe_len = GetModuleFileNameA(null, &exe_buf, exe_buf.len);
        var dir_buf: [1024:0]u8 = undefined;
        const dir = std.fs.path.dirname(exe_buf[0..exe_len]) orelse ".";
        @memcpy(dir_buf[0..dir.len], dir);
        dir_buf[dir.len] = 0;
        if (SymInitialize(proc, dir_buf[0..dir.len :0], 1) == 0) return;
        const SymCleanup: *const fn (w.HANDLE) callconv(.winapi) c_int = @ptrCast(GetProcAddress(dbghelp, "SymCleanup") orelse return);
        defer _ = SymCleanup(proc);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var sites: std.StringArrayHashMapUnmanaged(usize) = .empty;
        var total: usize = 0;
        var buf: [@sizeOf(SymbolInfo) + 512]u8 align(8) = undefined;
        var it = p.stacks.iterator();
        while (it.next()) |e| {
            total += e.value_ptr.*;
            var label: []const u8 = "?";
            for (e.key_ptr.*) |pc| {
                if (pc == 0) break;
                var line: Line64 = .{ .SizeOfStruct = @sizeOf(Line64), .Key = null, .LineNumber = 0, .FileName = null, .Address = 0 };
                var disp: u32 = 0;
                if (SymGetLineFromAddr64(proc, pc, &disp, &line) == 0) continue;
                const path = std.mem.span(line.FileName.?);
                if (std.mem.indexOf(u8, path, "lib\\std") != null or std.mem.indexOf(u8, path, "lib/std") != null or std.mem.endsWith(u8, path, "sampler.zig")) continue;
                const info: *SymbolInfo = @ptrCast(&buf);
                info.SizeOfStruct = @sizeOf(SymbolInfo);
                info.MaxNameLen = 500;
                const name: []const u8 = if (SymFromAddr(proc, pc, null, info) != 0) (@as([*]const u8, @ptrCast(&info.Name)))[0..info.NameLen] else "?";
                label = std.fmt.allocPrint(a, "{s} ({s}:{d})", .{ name, std.fs.path.basename(path), line.LineNumber }) catch "?";
                break;
            }
            const g = sites.getOrPut(a, label) catch continue;
            if (!g.found_existing) g.value_ptr.* = 0;
            g.value_ptr.* += e.value_ptr.*;
        }
        const Ctx = struct {
            vals: []const usize,
            pub fn lessThan(c: @This(), x: usize, y: usize) bool {
                return c.vals[x] > c.vals[y];
            }
        };
        sites.sort(Ctx{ .vals = sites.values() });
        std.debug.print("allocated {d:.1} MB ({d} frees, {d:.1} MB); top callers:\n", .{ @as(f64, @floatFromInt(total)) / 1048576, p.frees, @as(f64, @floatFromInt(p.freed_bytes)) / 1048576 });
        for (sites.keys()[0..@min(40, sites.count())], sites.values()[0..@min(40, sites.count())]) |k, v| {
            std.debug.print("{d:>8.2} MB  {s}\n", .{ @as(f64, @floatFromInt(v)) / 1048576, k });
        }
        p.stacks.deinit(gpa);
    }
};
