//! The process's memory, as Windows reports it (for --timings and memstat).

const std = @import("std");

const ProcessMemoryCounters = extern struct {
    cb: u32,
    page_fault_count: u32,
    peak_working_set_size: usize,
    working_set_size: usize,
    quota_peak_paged_pool_usage: usize,
    quota_paged_pool_usage: usize,
    quota_peak_nonpaged_pool_usage: usize,
    quota_nonpaged_pool_usage: usize,
    pagefile_usage: usize,
    peak_pagefile_usage: usize,
    private_usage: usize,
    private_working_set_size: usize,
    shared_commit_usage: u64,
};
extern "kernel32" fn K32GetProcessMemoryInfo(process: std.os.windows.HANDLE, counters: *ProcessMemoryCounters, cb: u32) callconv(.winapi) std.os.windows.BOOL;

/// The process's private working set now (MB; 0 if unknown).
pub fn privateWorkingSetMb() f64 {
    if (@import("builtin").os.tag != .windows) return 0;
    var c: ProcessMemoryCounters = std.mem.zeroes(ProcessMemoryCounters);
    c.cb = @sizeOf(ProcessMemoryCounters);
    const self: std.os.windows.HANDLE = @ptrFromInt(std.math.maxInt(usize));
    if (K32GetProcessMemoryInfo(self, &c, c.cb) == .FALSE) return 0;
    return @as(f64, @floatFromInt(c.private_working_set_size)) / 1048576;
}

/// --timings: the process's peak memory (working set, and private bytes),
/// and its current private working set.
pub fn printPeakMemory() void {
    if (@import("builtin").os.tag != .windows) return;
    var c: ProcessMemoryCounters = std.mem.zeroes(ProcessMemoryCounters);
    c.cb = @sizeOf(ProcessMemoryCounters);
    const self: std.os.windows.HANDLE = @ptrFromInt(std.math.maxInt(usize)); // GetCurrentProcess()
    if (K32GetProcessMemoryInfo(self, &c, c.cb) == .FALSE) return;
    std.debug.print("peak memory: working set {d:.1} MB, private {d:.1} MB; private working set now {d:.1} MB, commit now {d:.1} MB\n", .{ @as(f64, @floatFromInt(c.peak_working_set_size)) / 1048576, @as(f64, @floatFromInt(c.peak_pagefile_usage)) / 1048576, @as(f64, @floatFromInt(c.private_working_set_size)) / 1048576, @as(f64, @floatFromInt(c.pagefile_usage)) / 1048576 });
}
