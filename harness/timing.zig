//! Timing helpers shared by the benchmarks and checks: lap times, and the
//! sampler's per-phase hook for layouts.

const std = @import("std");
const Sampler = @import("sampler.zig").Sampler;

pub fn msSince(io: std.Io, mark: *std.Io.Clock.Timestamp) f64 {
    const now = std.Io.Clock.Timestamp.now(io, .awake);
    const d = mark.durationTo(now);
    mark.* = now;
    return @as(f64, @floatFromInt(d.raw.nanoseconds)) / 1e6;
}

/// --sample-phase K (mutbench, stylebench): the sampler runs only in phase
/// K of the layouts (layout.zig dbgPhase: 0 path, 1 build, 2 ctx, 3 layout,
/// 4 positions, 5 index).
const PhaseSampling = struct {
    sampler: ?*Sampler = null,
    phase: ?usize = null,
    /// In a relayout (mutbench) or a measuring layout (stylebench).
    in_relayout: bool = false,
};

// zlinter-disable-next-line no_global_vars - read by phaseHook, which lib.layout.engine.dbgPhaseHook calls without a context
pub var phase_sampling: PhaseSampling = .{};

pub fn phaseHook(k: usize) void {
    const sp = phase_sampling.sampler orelse return;
    const want = phase_sampling.phase orelse return;
    if (phase_sampling.in_relayout and k == want) sp.unpause() else sp.pause();
}
