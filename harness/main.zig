//! Test harness for Limn.
//!
//!   limn dom <file.html>                    DOM tree (html5lib format)
//!   limn styles <file.html>                 computed styles (JSON)
//!   limn layout <file.html> [--width W]     geometry (JSON)
//!   limn render <file.html> --width W -o out.png
//!   limn view <file.html>                   interactive GLFW window
//!   limn bindings <file.html>               data bindings and their problems (JSON)
//!   limn schema                             the display list encoding's schema (JSON)
//!   limn bench <file.html> [--width W] [--iters N] [--profile] [--serial] [--sample STAGE]
//!                                           per-stage timings (best of N); --profile: raster time
//!                                           per command kind; --sample: sampling profile of a stage

const std = @import("std");
const lib = @import("limn");
const fonts_mod = @import("fonts.zig");
const Images = @import("images.zig").Images;
const dump = @import("dump.zig");
const raster = @import("raster.zig");
const viewer = @import("viewer.zig");
const Page = @import("page.zig").Page;
const viewcheck = @import("viewcheck.zig");
const proc_memory = @import("proc_memory.zig");
const privateWorkingSetMb = proc_memory.privateWorkingSetMb;
const printPeakMemory = proc_memory.printPeakMemory;
const bench = @import("bench.zig");

pub const Options = struct {
    command: []const u8,
    file: []const u8,
    width: f32 = 1024,
    height: f32 = 768,
    output: ?[]const u8 = null,
    /// Print the time of each stage to stderr.
    timings: bool = false,
    /// render: only the first viewport (--height tall), as a browser shows.
    viewport_only: bool = false,
    /// render: rasterize on one thread (the per-command path).
    serial: bool = false,
    /// render: print the canvas size and a hash of its pixels instead of
    /// writing a PNG (comparing renders before and after a change).
    hash: bool = false,
};

/// Stage timer for --timings.
const Timer = struct {
    io: std.Io,
    on: bool,
    mark: std.Io.Clock.Timestamp,

    fn init(io: std.Io, on: bool) Timer {
        return .{ .io = io, .on = on, .mark = std.Io.Clock.Timestamp.now(io, .awake) };
    }

    fn lap(t: *Timer, name: []const u8) void {
        if (!t.on) return;
        const now = std.Io.Clock.Timestamp.now(t.io, .awake);
        std.debug.print("{s:<10} {d:>8.2} ms   private working set {d:.1} MB\n", .{ name, @as(f64, @floatFromInt(t.mark.durationTo(now).raw.nanoseconds)) / 1e6, privateWorkingSetMb() });
        t.mark = now;
    }
};

fn usage() noreturn {
    std.debug.print(
        \\usage: limn <dom|styles|layout|render|view> <file.html> [--width W] [--height H] [-o out.png] [--timings] [--viewport] [--serial] [--hash]
        \\
    , .{});
    std.process.exit(2);
}

/// The commands that read their own arguments; false for the others.
fn runTool(init: std.process.Init, args: []const [:0]const u8) !bool {
    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "measure")) {
        try measure(init, args);
    } else if (std.mem.eql(u8, cmd, "bench")) {
        try bench.bench(init, args);
    } else if (std.mem.eql(u8, cmd, "memstat")) {
        try @import("memstat.zig").memStat(init, args);
    } else if (std.mem.eql(u8, cmd, "stylebench")) {
        try bench.styleBench(init, args);
    } else if (std.mem.eql(u8, cmd, "cqcheck")) {
        try bench.cqCheck(init, args);
    } else if (std.mem.eql(u8, cmd, "mutate")) {
        try @import("mutate.zig").mutateTest(init, args);
    } else if (std.mem.eql(u8, cmd, "mutbench")) {
        try @import("mutbench.zig").mutBench(init, args);
    } else if (std.mem.eql(u8, cmd, "hover")) {
        try @import("hover.zig").hoverTest(init, args);
    } else if (std.mem.eql(u8, cmd, "attrs")) {
        try @import("attrs.zig").attrsTest(init, args);
    } else if (std.mem.eql(u8, cmd, "viewcheck")) {
        try viewcheck.run(init, args);
    } else if (std.mem.eql(u8, cmd, "bindings")) {
        try @import("bindings.zig").run(init, args);
    } else if (std.mem.eql(u8, cmd, "interact")) {
        try @import("interact.zig").run(init, args);
    } else if (std.mem.eql(u8, cmd, "interbench")) {
        try @import("interbench.zig").run(init, args);
    } else if (std.mem.eql(u8, cmd, "animbench")) {
        try @import("animbench.zig").run(init, args);
    } else return false;
    return true;
}

fn parseOptions(args: []const [:0]const u8) !Options {
    var opts: Options = .{ .command = args[1], .file = args[2] };
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--width") and i + 1 < args.len) {
            i += 1;
            opts.width = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, a, "--height") and i + 1 < args.len) {
            i += 1;
            opts.height = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, a, "-o") and i + 1 < args.len) {
            i += 1;
            opts.output = args[i];
        } else if (std.mem.eql(u8, a, "--timings")) {
            opts.timings = true;
        } else if (std.mem.eql(u8, a, "--viewport")) {
            opts.viewport_only = true;
        } else if (std.mem.eql(u8, a, "--serial")) {
            opts.serial = true;
        } else if (std.mem.eql(u8, a, "--hash")) {
            opts.hash = true;
        } else usage();
    }
    return opts;
}

pub fn main(init: std.process.Init) !void {
    // std commits a thread's whole stack on Windows (16 MB each for the
    // thread pool by default): commit 256 KiB (the reservation stays the
    // executable's 16 MB, so stacks still grow on demand).
    if (@import("builtin").os.tag == .windows) {
        const threaded: *std.Io.Threaded = @ptrCast(@alignCast(init.io.userdata.?));
        threaded.stack_size = 256 * 1024;
    }
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 2 and std.mem.eql(u8, args[1], "schema")) {
        var buf: [64 * 1024]u8 = undefined;
        var out = std.Io.File.stdout().writer(init.io, &buf);
        try lib.wire.schemaJson(&out.interface);
        try out.interface.flush();
        return;
    }
    if (args.len < 3) usage();
    if (try runTool(init, args)) return;

    const opts = try parseOptions(args);
    var timer: Timer = .init(io, opts.timings);

    const html = try std.Io.Dir.cwd().readFileAlloc(io, opts.file, gpa, .limited(64 << 20));
    defer gpa.free(html);

    var stdout_buf: [64 * 1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_writer.interface;

    var ua = try lib.style.Stylesheet.userAgent(gpa);
    defer ua.deinit();
    const page = try Page.init(gpa, io, &ua, opts.file, html);
    defer page.deinit();
    const doc = page.doc;
    timer.lap("parse");

    if (std.mem.eql(u8, opts.command, "dom")) {
        try lib.html.serialize.dumpTree(out, doc.root());
        try out.flush();
        return;
    }

    var fonts = try fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    var images = Images.init(gpa, io, page.base_dir);
    defer images.deinit();

    if (std.mem.eql(u8, opts.command, "view")) {
        var vopts: viewer.Options = .{ .width = @intFromFloat(opts.width), .height = @intFromFloat(opts.height) };
        if (opts.output) |o| vopts.hidden_output = try arena.dupeSentinel(u8, o, 0);
        try viewer.run(gpa, page, &fonts, &images, std.Io.Dir.path.basename(opts.file), vopts);
        return;
    }

    // (Image files are read alongside styling.)
    var preload: std.Io.Group = .init;
    preload.async(io, Images.preload, .{ &images, doc, io });
    var styles = try page.computeStyles(opts.width, opts.height, fonts.backend());
    defer styles.deinit();
    timer.lap("styles");
    // (Layout waits for the image files still being read.)
    try preload.await(io);

    var layout_arena = lib.ChunkArena.init(gpa);
    defer layout_arena.deinit();
    const result = try lib.layout.layoutDocument(layout_arena.allocator(), doc, &styles, .{ .width = opts.width, .height = opts.height, .io = io }, fonts.backend(), images.backend());
    timer.lap("layout");

    if (std.mem.eql(u8, opts.command, "styles")) {
        try dump.styles(out, gpa, doc, &styles, &result);
        try out.flush();
        return;
    }

    if (std.mem.eql(u8, opts.command, "layout")) {
        try dump.geometry(out, gpa, doc, &result, opts.width, opts.height);
        try out.flush();
        return;
    }

    const list = try lib.paint.build(layout_arena.allocator(), &result, fonts.backend());
    timer.lap("paint");

    if (std.mem.eql(u8, opts.command, "render")) {
        const w: u32 = @intFromFloat(@ceil(list.width));
        const h: u32 = @intFromFloat(@ceil(if (opts.viewport_only) @min(list.height, opts.height) else list.height));
        if (opts.timings) printPeakMemory();
        var canvas = try raster.Canvas.initIo(gpa, w, h, lib.css.values.Color.white, io);
        defer canvas.deinit();
        var renderer: raster.Renderer = .{ .gpa = gpa, .fonts = &fonts, .images = &images, .io = if (opts.serial) null else io };
        defer renderer.deinit();
        try renderer.render(&canvas, list);
        timer.lap("raster");
        if (opts.hash) {
            try out.print("{d}x{d} {x:0>16}\n", .{ w, h, std.hash.XxHash64.hash(0, canvas.pixels) });
            try out.flush();
            return;
        }
        // (The page shown: what a browser holds, before the PNG.)
        if (opts.timings) printPeakMemory();
        const path = try arena.dupeSentinel(u8, opts.output orelse "out.png", 0);
        try raster.writePngIo(&canvas, path, io);
        timer.lap("png");
        if (opts.timings) printPeakMemory();
        return;
    }
    usage();
}

fn measure(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    // measure "<family>" <size> <text...>: per-character advances (debug aid).
    var fonts = try fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    const fam = [_][]const u8{args[2]};
    const id = fonts.resolve(.{ .families = &fam, .weight = 400, .italic = false });
    const size = try std.fmt.parseFloat(f32, args[3]);
    const s = args[4];
    var cps: std.ArrayList(u21) = .empty;
    errdefer cps.deinit(arena);
    var it = std.unicode.Utf8View.initUnchecked(s).iterator();
    while (it.nextCodepoint()) |cp| try cps.append(arena, cp);
    const adv = try arena.alloc(f32, cps.items.len);
    fonts.shape(id, size, cps.items, adv, null);
    var sum: f32 = 0;
    for (cps.items, adv) |cp, a| {
        std.debug.print("{u} {d:.4} (x={d:.4})\n", .{ cp, a, sum });
        sum += a;
    }
    std.debug.print("total {d:.5}\n", .{sum});
}
