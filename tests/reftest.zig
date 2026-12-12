//! Reference tests: checks our DOM, computed styles and layout against data
//! recorded from a real browser (headless Edge/Chrome, see tools/capture.mjs).
//!
//! For every test page tests/<group>/<name>.html with references in
//! tests/reference/<group>/<name>/:
//!   dom.txt      must equal our DOM tree dump exactly;
//!   styles.json  must match our computed styles (as getComputedStyle prints them);
//!   w<W>.json    must match our element and text geometry at viewport width W.
//!
//! Pages listed in tests/reference/known-failures.txt are reported but do not
//! fail the run.
//!
//! Usage: reftest [-v] [filter ...]   (filters match "group/name" substrings)

const std = @import("std");
const lib = @import("limn");
const harness = @import("harness");

const groups = [_][]const u8{ "pages", "css", "css-features", "elements" };
const viewport_height: f32 = 900;
/// Tolerances (px) for element rects and text fragment rects.
const tol_rect = 0.02;
const tol_text = 0.05;
/// Pixel comparison: per-channel tolerance, and the number of differing
/// pixels allowed (at least this many, or 0.05% of the page).
const pixel_tolerance = 40;
const pixel_min_bad = 24;

const Page = struct { group: []const u8, name: []const u8 };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var verbose = false;
    var filters: std.ArrayList([]const u8) = .empty;
    errdefer filters.deinit(arena);
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "-v")) verbose = true else try filters.append(arena, a);
    }

    var stdout_buf: [16 * 1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_writer.interface;

    const known = std.Io.Dir.cwd().readFileAlloc(io, "tests/reference/known-failures.txt", arena, .limited(1 << 20)) catch "";
    const pages = try findPages(arena, io, filters.items);

    // Each page is checked at each of its widths as a separate job, in
    // parallel (each worker has its own fonts and UA sheet); results are
    // merged and reported in page order.
    const jobs = try pageJobs(arena, io, pages);
    const results = try arena.alloc(Result, jobs.len);
    for (results) |*r| r.* = .{ .issues = .{ .gpa = gpa } };
    defer for (results) |*r| r.issues.deinit();
    var pool: Pool = .{ .gpa = gpa, .io = io, .pages = pages, .jobs = jobs, .results = results };
    const n_workers = @max(1, @min(jobs.len, std.Thread.getCpuCount() catch 1));
    const threads = try arena.alloc(std.Thread, n_workers - 1);
    for (threads) |*t| t.* = try std.Thread.spawn(.{}, Pool.work, .{&pool});
    pool.work();
    for (threads) |t| t.join();

    const rp: Reporter = .{ .gpa = gpa, .arena = arena, .out = out, .verbose = verbose, .known = known };
    const totals = try reportPages(rp, pages, jobs, results);
    const failed = totals.failed.items;
    try out.print("\n{d} page(s), {d} check(s): {d} passed, {d} failed, {d} known failure(s)\n", .{ pages.len, totals.checks, totals.passed, failed.len, totals.xfailed });
    if (failed.len > 0) {
        try out.writeAll("failed:");
        for (failed) |f| try out.print(" {s}", .{f});
        try out.writeByte('\n');
    }
    if (pages.len == 0) try out.writeAll("no reference pages found (run from the repository root)\n");
    try out.flush();
    if (pages.len == 0 or failed.len > 0) std.process.exit(1);
}

/// The pages that have references and whose "group/name" contains one of
/// `filters` (every page without filters), in report order.
fn findPages(arena: std.mem.Allocator, io: std.Io, filters: []const []const u8) ![]Page {
    var pages: std.ArrayList(Page) = .empty;
    errdefer pages.deinit(arena);
    for (groups) |group| {
        const ref_path = try std.fmt.allocPrint(arena, "tests/reference/{s}", .{group});
        var dir = std.Io.Dir.cwd().openDir(io, ref_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        entries: while (try it.next(io)) |entry| {
            if (entry.kind != .directory) continue :entries;
            const id = try std.fmt.allocPrint(arena, "{s}/{s}", .{ group, entry.name });
            if (filters.len > 0 and !containsAny(id, filters)) continue :entries;
            try pages.append(arena, .{ .group = group, .name = try arena.dupe(u8, entry.name) });
        }
    }
    std.mem.sort(Page, pages.items, {}, struct {
        fn lt(_: void, a: Page, b: Page) bool {
            const g = std.mem.order(u8, a.group, b.group);
            if (g != .eq) return g == .gt; // "pages" before "elements"
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);
    return pages.items;
}

fn containsAny(id: []const u8, filters: []const []const u8) bool {
    for (filters) |f| {
        if (std.mem.find(u8, id, f) != null) return true;
    }
    return false;
}

/// A job per width a page has references for (one without widths).
fn pageJobs(arena: std.mem.Allocator, io: std.Io, pages: []const Page) ![]Job {
    var jobs: std.ArrayList(Job) = .empty;
    errdefer jobs.deinit(arena);
    for (pages, 0..) |page, pi| {
        const widths = try referenceWidths(arena, io, page);
        if (widths.len == 0) {
            try jobs.append(arena, .{ .page = pi, .width = null, .first = true });
            continue;
        }
        for (widths, 0..) |w, k| try jobs.append(arena, .{ .page = pi, .width = w, .first = k == 0 });
    }
    return jobs.items;
}

/// Where and how results are reported.
const Reporter = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    out: *std.Io.Writer,
    verbose: bool,
    /// The contents of known-failures.txt.
    known: []const u8,
};

const Totals = struct {
    checks: usize = 0,
    passed: usize = 0,
    xfailed: usize = 0,
    failed: std.ArrayList([]const u8) = .empty,
};

/// Merges each page's jobs (in width order) and reports the page.
fn reportPages(rp: Reporter, pages: []const Page, jobs: []const Job, results: []const Result) !Totals {
    var totals: Totals = .{};
    var next_job: usize = 0;
    for (pages, 0..) |page, pi| {
        const id = try std.fmt.allocPrint(rp.arena, "{s}/{s}", .{ page.group, page.name });
        var merged: Issues = .{ .gpa = rp.gpa };
        defer merged.deinit();
        while (next_job < jobs.len and jobs[next_job].page == pi) : (next_job += 1) {
            const res = &results[next_job];
            if (res.err) |e| return e;
            totals.checks += res.checks;
            merged.count += res.issues.count;
            merged.pixel_count += res.issues.pixel_count;
            for (res.issues.lines.items) |l| try merged.lines.append(rp.gpa, try rp.gpa.dupe(u8, l));
        }
        try reportPage(rp, id, &merged, &totals);
        try rp.out.flush();
    }
    return totals;
}

fn reportPage(rp: Reporter, id: []const u8, issues: *const Issues, totals: *Totals) !void {
    const out = rp.out;
    const known_kind = isKnownFailure(rp.known, id);
    // "pixels" entries only excuse painting differences.
    if (known_kind == .pixels and issues.count == issues.pixel_count and issues.count > 0) {
        totals.xfailed += 1;
        if (rp.verbose) try out.print("xfail {s} ({d} pixel issue(s))\n", .{ id, issues.count });
        return;
    }
    const is_known = known_kind == .all;
    if (issues.count == 0) {
        totals.passed += 1;
        if (is_known) {
            try out.print("XPASS {s} (remove it from known-failures.txt)\n", .{id});
        } else if (rp.verbose) try out.print("ok    {s}\n", .{id});
    } else if (is_known) {
        totals.xfailed += 1;
        if (rp.verbose) try out.print("xfail {s} ({d} issue(s))\n", .{ id, issues.count });
    } else {
        try totals.failed.append(rp.arena, id);
        try out.print("FAIL  {s}: {d} issue(s)\n", .{ id, issues.count });
        const shown = if (rp.verbose) issues.lines.items.len else @min(issues.lines.items.len, 8);
        for (issues.lines.items[0..shown]) |l| try out.print("        {s}\n", .{l});
        if (shown < issues.lines.items.len) try out.print("        ... ({d} more, use -v)\n", .{issues.lines.items.len - shown});
    }
}

const Result = struct {
    issues: Issues,
    checks: usize = 0,
    err: ?anyerror = null,
};

/// Checks of one page at one width (the first also checks the DOM and
/// the computed styles).
const Job = struct { page: usize, width: ?u32, first: bool };

/// The widths a page has layout references for (w<W>.json files).
fn referenceWidths(arena: std.mem.Allocator, io: std.Io, page: Page) ![]u32 {
    const ref_dir = try std.fmt.allocPrint(arena, "tests/reference/{s}/{s}", .{ page.group, page.name });
    var widths: std.ArrayList(u32) = .empty;
    errdefer widths.deinit(arena);
    var dir = std.Io.Dir.cwd().openDir(io, ref_dir, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const n = entry.name;
        if (n.len < 7 or n[0] != 'w' or !std.mem.endsWith(u8, n, ".json")) continue;
        const w = std.fmt.parseInt(u32, n[1 .. n.len - 5], 10) catch continue;
        try widths.append(arena, w);
    }
    std.mem.sort(u32, widths.items, {}, std.sort.asc(u32));
    return widths.items;
}

/// Workers taking pages in order until none are left.
const Pool = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    pages: []const Page,
    jobs: []const Job,
    results: []Result,
    next: std.atomic.Value(usize) = .init(0),

    fn work(p: *Pool) void {
        var ua = lib.style.Stylesheet.userAgent(p.gpa) catch |e| return p.fail(e);
        defer ua.deinit();
        var fonts = harness.fonts.init(p.gpa, p.io) catch |e| return p.fail(e);
        defer harness.fonts.deinit(&fonts);
        while (true) {
            const i = p.next.fetchAdd(1, .monotonic);
            if (i >= p.jobs.len) return;
            const r = &p.results[i];
            const job = p.jobs[i];
            const wk: Worker = .{ .gpa = p.gpa, .io = p.io, .ua = &ua, .fonts = &fonts };
            r.checks = checkPage(wk, p.pages[job.page], job, &r.issues) catch |e| blk: {
                r.err = e;
                break :blk 0;
            };
        }
    }

    fn fail(p: *Pool, e: anyerror) void {
        // Mark the remaining pages as failed to run.
        while (true) {
            const i = p.next.fetchAdd(1, .monotonic);
            if (i >= p.jobs.len) return;
            p.results[i].err = e;
        }
    }
};

const Known = enum { none, all, pixels };

/// Lines are "<group>/<page>" (all issues tolerated) or
/// "<group>/<page> pixels" (only painting differences tolerated).
fn isKnownFailure(list: []const u8, id: []const u8) Known {
    var it = std.mem.tokenizeAny(u8, list, "\r\n");
    while (it.next()) |line| {
        const l = std.mem.trim(u8, line, " \t");
        if (l.len == 0 or l[0] == '#') continue;
        const end = std.mem.findAny(u8, l, " \t#") orelse l.len;
        if (!std.mem.eql(u8, l[0..end], id)) continue;
        const rest = std.mem.trim(u8, l[end..], " \t");
        return if (std.mem.startsWith(u8, rest, "pixels")) .pixels else .all;
    }
    return .none;
}

const Issues = struct {
    gpa: std.mem.Allocator,
    lines: std.ArrayList([]u8) = .empty,
    count: usize = 0,
    /// Issues from the pixel comparison.
    pixel_count: usize = 0,

    fn add(is: *Issues, comptime fmt: []const u8, args: anytype) !void {
        is.count += 1;
        if (is.lines.items.len >= 200) return;
        try is.lines.append(is.gpa, try std.fmt.allocPrint(is.gpa, fmt, args));
    }
    fn deinit(is: *Issues) void {
        for (is.lines.items) |l| is.gpa.free(l);
        is.lines.deinit(is.gpa);
    }
};

/// What a worker checks pages with.
const Worker = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    ua: *lib.style.Stylesheet,
    fonts: *harness.Fonts,
};

/// Runs one job's checks of a page; returns the number of checks performed.
fn checkPage(wk: Worker, page: Page, job: Job, issues: *Issues) !usize {
    const gpa = wk.gpa;
    const io = wk.io;
    const fonts = wk.fonts;
    const first = job.first;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();
    const html_path = try std.fmt.allocPrint(arena, "tests/{s}/{s}.html", .{ page.group, page.name });
    const ref_dir = try std.fmt.allocPrint(arena, "tests/reference/{s}/{s}", .{ page.group, page.name });

    const html = cwd.readFileAlloc(io, html_path, arena, .limited(64 << 20)) catch |e| {
        try issues.add("cannot read {s}: {s}", .{ html_path, @errorName(e) });
        return 0;
    };
    const pg = try harness.Page.init(gpa, io, wk.ua, html_path, html);
    defer pg.deinit();
    const doc = pg.doc;
    var checks: usize = 0;

    // --- DOM
    if (first) {
        checks += 1;
        const ref = try readRef(arena, io, ref_dir, "dom.txt");
        var aw: std.Io.Writer.Allocating = .init(arena);
        try lib.html.serialize.dumpTree(&aw.writer, doc.root());
        const ours = aw.written();
        var ref_lines = std.mem.splitScalar(u8, ref, '\n');
        var our_lines = std.mem.splitScalar(u8, ours, '\n');
        var line: usize = 1;
        while (true) : (line += 1) {
            const a = ref_lines.next();
            const b = our_lines.next();
            if (a == null and b == null) break;
            const as = std.mem.trimEnd(u8, a orelse "", "\r");
            if (a == null or b == null or !std.mem.eql(u8, as, b.?)) {
                try issues.add("dom differs at line {d}: ref \"{s}\" ours \"{s}\"", .{ line, as, b orelse "" });
                break;
            }
        }
    }

    // The width this job checks.
    const w_only = job.width orelse {
        try issues.add("no layout references in {s}", .{ref_dir});
        return checks;
    };
    const widths = [1]u32{w_only};

    // --- Layout at each width (computed styles are checked at the first).
    var images = harness.Images.init(gpa, io, pg.base_dir);
    defer images.deinit();
    for (&widths) |w| {
        checks += 1;
        const width: f32 = @floatFromInt(w);
        var styles = try pg.computeStyles(width, viewport_height, fonts.backend());
        defer styles.deinit();
        var layout_arena = std.heap.ArenaAllocator.init(gpa);
        defer layout_arena.deinit();
        const result = try lib.layout.layoutDocument(layout_arena.allocator(), doc, &styles, .{ .width = width, .height = viewport_height, .io = io }, fonts.backend(), images.backend());
        if (first) {
            checks += 1;
            var saw: std.Io.Writer.Allocating = .init(arena);
            try harness.dump.styles(&saw.writer, gpa, doc, &styles, &result);
            const sref = try parseJson(arena, try readRef(arena, io, ref_dir, "styles.json"));
            const sours = try parseJson(arena, saw.written());
            try compareStyles(arena, sref, sours, issues);
        }
        var aw: std.Io.Writer.Allocating = .init(arena);
        try harness.dump.geometry(&aw.writer, gpa, doc, &result, width, viewport_height);
        const name = try std.fmt.allocPrint(arena, "w{d}.json", .{w});
        const ref = try parseJson(arena, try readRef(arena, io, ref_dir, name));
        const ours = try parseJson(arena, aw.written());
        try compareLayout(w, ref, ours, issues);

        // --- Painting: our rendering with text hidden against the browser's.
        var ref_images = harness.Images.init(gpa, io, ref_dir);
        defer ref_images.deinit();
        if (loadPng(&ref_images, try std.fmt.allocPrint(arena, "w{d}-notext.png", .{w}))) |ref_png| {
            checks += 1;
            const list = try lib.paint.build(layout_arena.allocator(), &result, fonts.backend());
            var canvas = try harness.raster.Canvas.init(gpa, @intCast(w), ref_png.height, lib.css.values.Color.white);
            defer canvas.deinit();
            var renderer: harness.raster.Renderer = .{ .gpa = gpa, .fonts = fonts, .images = &images, .hide_text = true, .io = io };
            defer renderer.deinit();
            try renderer.render(&canvas, list);
            var mask = try harness.raster.Canvas.init(gpa, @intCast(w), @max(canvas.height, ref_png.height), lib.css.values.Color.white);
            defer mask.deinit();
            const d = comparePixels(&canvas, ref_png, pixel_tolerance, &mask);
            const limit = @max(pixel_min_bad, d.total / 2000);
            if (canvas.height != ref_png.height) {
                try issues.add("w{d}: painted height: ref {d} ours {d}", .{ w, ref_png.height, canvas.height });
            }
            const out_path = try std.fmt.allocPrintSentinel(arena, "tests/out/{s}-{s}-w{d}.png", .{ page.group, page.name, w }, 0);
            if (d.bad <= limit) {
                // Drop the comparison left by an earlier failing run.
                std.Io.Dir.cwd().deleteFile(io, out_path) catch |e| if (e != error.FileNotFound) return e;
            } else {
                issues.pixel_count += 1;
                try issues.add("w{d}: {d} pixels differ ({d:.2}%) in [{d},{d})-[{d},{d}); see {s}", .{ w, d.bad, @as(f64, @floatFromInt(d.bad)) * 100 / @as(f64, @floatFromInt(d.total)), d.x0, d.y0, d.x1, d.y1, out_path });
                saveComparison(gpa, io, &canvas, ref_png, &mask, out_path) catch |e| {
                    issues.pixel_count += 1;
                    try issues.add("w{d}: cannot write {s}: {s}", .{ w, out_path, @errorName(e) });
                };
            }
        }
    }
    return checks;
}

/// Writes the pixel comparison image (ours, the reference, the differences).
fn saveComparison(gpa: std.mem.Allocator, io: std.Io, ours: *const Canvas, ref: Png, mask: *const Canvas, path: [:0]const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, "tests/out");
    try writeComparison(gpa, ours, ref, mask, path, io);
}

// ----------------------------------------------------------------------
// Pixel comparison

const Canvas = harness.raster.Canvas;

/// An RGBA image loaded from a PNG file.
const Png = struct {
    width: u32,
    height: u32,
    pixels: []u8,
};

/// The PNG file `name` (in the folder of `images`), decoded to RGBA. Its
/// pixels belong to `images`.
fn loadPng(images: *harness.Images, name: []const u8) ?Png {
    const img = images.get(name) orelse return null;
    return .{ .width = img.width, .height = img.height, .pixels = img.pixels orelse return null };
}

const PixelDiff = struct {
    bad: usize,
    total: usize,
    /// Bounding box of the differing pixels.
    x0: u32 = 0,
    y0: u32 = 0,
    x1: u32 = 0,
    y1: u32 = 0,
};

fn pixelAt(pixels: []const u8, width: u32, x: u32, y: u32) [3]i32 {
    const i = (@as(usize, y) * width + x) * 4;
    return .{ pixels[i], pixels[i + 1], pixels[i + 2] };
}

fn close(a: [3]i32, b: [3]i32, tol: i32) bool {
    return @abs(a[0] - b[0]) <= tol and @abs(a[1] - b[1]) <= tol and @abs(a[2] - b[2]) <= tol;
}

/// Counts pixels that differ by more than `tol` per channel from every
/// pixel in the 3x3 neighbourhood of the other image (both directions), so
/// one-pixel anti-aliasing shifts don't count.
fn comparePixels(ours: *const Canvas, ref: Png, tol: i32, mask: ?*Canvas) PixelDiff {
    const w = @min(ours.width, ref.width);
    const h = @min(ours.height, ref.height);
    var d: PixelDiff = .{ .bad = 0, .total = @as(usize, w) * h, .x0 = w, .y0 = h };
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        x_loop: while (x < w) : (x += 1) {
            const o = pixelAt(ours.pixels, ours.width, x, y);
            const r = pixelAt(ref.pixels, ref.width, x, y);
            if (close(o, r, tol)) continue :x_loop;
            var ok_o = false;
            var ok_r = false;
            var dy: i32 = -1;
            while (dy <= 1) : (dy += 1) {
                var dx: i32 = -1;
                dx_loop: while (dx <= 1) : (dx += 1) {
                    const nx = @as(i32, @intCast(x)) + dx;
                    const ny = @as(i32, @intCast(y)) + dy;
                    if (nx < 0 or ny < 0 or nx >= w or ny >= h) continue :dx_loop;
                    if (close(o, pixelAt(ref.pixels, ref.width, @intCast(nx), @intCast(ny)), tol)) ok_o = true;
                    if (close(r, pixelAt(ours.pixels, ours.width, @intCast(nx), @intCast(ny)), tol)) ok_r = true;
                }
            }
            if (ok_o and ok_r) continue :x_loop;
            d.bad += 1;
            d.x0 = @min(d.x0, x);
            d.y0 = @min(d.y0, y);
            d.x1 = @max(d.x1, x + 1);
            d.y1 = @max(d.y1, y + 1);
            if (mask) |m| {
                const i = (@as(usize, y) * m.width + x) * 4;
                m.pixels[i] = 255;
                m.pixels[i + 1] = 0;
                m.pixels[i + 2] = 0;
            }
        }
    }
    if (ours.height != ref.height) {
        // A height difference counts as differing rows.
        const extra = @as(usize, w) * (@max(ours.height, ref.height) - h);
        d.bad += extra;
        d.total += extra;
    }
    return d;
}

/// Writes [reference | ours | differences] side by side.
fn writeComparison(gpa: std.mem.Allocator, ours: *const Canvas, ref: Png, mask: *const Canvas, path: [:0]const u8, io: ?std.Io) !void {
    const w = @max(ours.width, ref.width);
    const h = @max(ours.height, ref.height);
    const gap = 4;
    var out = try Canvas.init(gpa, w * 3 + gap * 2, h, lib.css.values.Color.rgb(200, 200, 200));
    defer out.deinit();
    const copy = struct {
        fn f(dst: *Canvas, src: []const u8, sw: u32, sh: u32, ox: u32) void {
            var y: u32 = 0;
            while (y < sh) : (y += 1) {
                const si = @as(usize, y) * sw * 4;
                const di = (@as(usize, y) * dst.width + ox) * 4;
                @memcpy(dst.pixels[di .. di + sw * 4], src[si .. si + sw * 4]);
            }
        }
    }.f;
    copy(&out, ref.pixels, ref.width, ref.height, 0);
    copy(&out, ours.pixels, ours.width, ours.height, w + gap);
    copy(&out, mask.pixels, mask.width, mask.height, 2 * (w + gap));
    try harness.raster.writePngIo(&out, path, io);
}

fn readRef(arena: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) ![]const u8 {
    const path = try std.Io.Dir.path.join(arena, &.{ dir, name });
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256 << 20));
}

fn parseJson(arena: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
}

fn num(v: std.json.Value) f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch std.math.nan(f64),
        else => std.math.nan(f64),
    };
}

fn str(v: ?std.json.Value) []const u8 {
    const x = v orelse return "";
    return switch (x) {
        .string => |s| s,
        else => "",
    };
}

fn arr(v: ?std.json.Value) []std.json.Value {
    const x = v orelse return &.{};
    return switch (x) {
        .array => |a| a.items,
        else => &.{},
    };
}

/// Compares two serialized values; numbers inside them match within a
/// small tolerance (getComputedStyle prints 6 significant digits).
fn valuesMatch(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        const na = numberAt(a, i);
        const nb = numberAt(b, j);
        if (na != null and nb != null) {
            const x = na.?;
            const y = nb.?;
            if (!(@abs(x.v - y.v) <= 0.02 or @abs(x.v - y.v) <= 1e-4 * @max(@abs(x.v), @abs(y.v)))) return false;
            i = x.end;
            j = y.end;
            continue;
        }
        if (a[i] != b[j]) return false;
        i += 1;
        j += 1;
    }
    return i == a.len and j == b.len;
}

const NumTok = struct { v: f64, end: usize };

fn numberAt(s: []const u8, start: usize) ?NumTok {
    // A number starts at a digit, or a sign/dot followed by a digit, and is
    // not part of an identifier.
    if (start > 0 and (std.ascii.isAlphabetic(s[start - 1]) or s[start - 1] == '-' and start > 1 and std.ascii.isAlphabetic(s[start - 2]))) return null;
    var k = start;
    if (k < s.len and (s[k] == '-' or s[k] == '+')) k += 1;
    const digits_start = k;
    while (k < s.len and (std.ascii.isDigit(s[k]) or s[k] == '.')) k += 1;
    if (k == digits_start) return null;
    if (k < s.len and (s[k] == 'e' or s[k] == 'E') and k + 1 < s.len and (std.ascii.isDigit(s[k + 1]) or ((s[k + 1] == '+' or s[k + 1] == '-') and k + 2 < s.len and std.ascii.isDigit(s[k + 2])))) {
        k += 2;
        while (k < s.len and std.ascii.isDigit(s[k])) k += 1;
    }
    const v = std.fmt.parseFloat(f64, s[start..k]) catch return null;
    return .{ .v = v, .end = k };
}

fn compareStyles(arena: std.mem.Allocator, ref: std.json.Value, ours: std.json.Value, issues: *Issues) !void {
    const rprops = arr(ref.object.get("props"));
    const oprops = arr(ours.object.get("props"));
    const rstyles = arr(ref.object.get("styles"));
    const ostyles = arr(ours.object.get("styles"));
    const relems = arr(ref.object.get("elements"));
    const oelems = arr(ours.object.get("elements"));
    if (relems.len != oelems.len) try issues.add("styles: element count differs: ref {d} ours {d}", .{ relems.len, oelems.len });
    // Map our property columns by name.
    const omap = try arena.alloc(?usize, rprops.len);
    for (rprops, 0..) |rp, i| {
        omap[i] = null;
        for (oprops, 0..) |op, j| if (std.mem.eql(u8, str(rp), str(op))) {
            omap[i] = j;
        };
    }
    // Group mismatches by property.
    var per_prop = try arena.alloc(usize, rprops.len);
    @memset(per_prop, 0);
    var shown: usize = 0;
    for (relems[0..@min(relems.len, oelems.len)], oelems[0..@min(relems.len, oelems.len)], 0..) |re, oe, i| {
        const rtag = str(arr(re)[0]);
        if (!std.mem.eql(u8, rtag, str(arr(oe)[0]))) {
            try issues.add("styles: #{d} tag mismatch {s} vs {s}", .{ i, rtag, str(arr(oe)[0]) });
            return;
        }
        const rrow = arr(rstyles[@intCast(arr(re)[1].integer)]);
        const orow = arr(ostyles[@intCast(arr(oe)[1].integer)]);
        props: for (rprops, 0..) |rp, k| {
            const rv = str(rrow[k]);
            const ov = if (omap[k]) |j| str(orow[j]) else "<missing>";
            if (valuesMatch(rv, ov)) continue :props;
            per_prop[k] += 1;
            // Show the first few mismatches of each property.
            if (per_prop[k] <= 2 and shown < 150) {
                shown += 1;
                try issues.add("styles: {s}#{d} {s}: ref \"{s}\" ours \"{s}\"", .{ rtag, i, str(rp), rv, ov });
            } else issues.count += 1;
        }
    }
}

fn rectEq(a: []std.json.Value, b: []std.json.Value, tol: f64) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!(@abs(num(x) - num(y)) <= tol)) return false;
    }
    return true;
}

fn compareLayout(w: u32, ref: std.json.Value, ours: std.json.Value, issues: *Issues) !void {
    const rn = arr(ref.object.get("nodes"));
    const on = arr(ours.object.get("nodes"));
    if (rn.len != on.len) {
        try issues.add("w{d}: node count differs: ref {d} ours {d}", .{ w, rn.len, on.len });
        return;
    }
    const rh = num(arr(ref.object.get("size"))[1]);
    const oh = num(arr(ours.object.get("size"))[1]);
    if (!(@abs(rh - oh) < 1)) try issues.add("w{d}: document height: ref {d} ours {d}", .{ w, rh, oh });
    // Element path labels for messages.
    var stack: [64][]const u8 = @splat("");
    for (rn, on, 0..) |r, o, i| {
        const depth: usize = @intFromFloat(num(r.object.get("d") orelse .{ .integer = 0 }));
        const is_elem = std.mem.eql(u8, str(r.object.get("k")), "e");
        const tag = if (is_elem) str(r.object.get("tag")) else "#text";
        if (depth < stack.len) stack[depth] = tag;
        const parent = if (depth > 0 and depth - 1 < stack.len) stack[depth - 1] else "";
        if (is_elem) {
            const ra = arr(r.object.get("r"));
            const oa = arr(o.object.get("r"));
            var ok = ra.len == oa.len;
            if (ok) for (ra, oa) |x, y| {
                if (!rectEq(arr(x), arr(y), tol_rect)) ok = false;
            };
            if (!ok) try issues.add("w{d}: #{d} {s}>{s}: ref {f} ours {f}", .{ w, i, parent, tag, Json{ .v = r.object.get("r").? }, Json{ .v = o.object.get("r").? } });
        } else {
            const ra = arr(r.object.get("f"));
            const oa = arr(o.object.get("f"));
            var ok = ra.len == oa.len;
            if (ok) for (ra, oa) |x, y| {
                const xa = arr(x);
                const ya = arr(y);
                if (xa.len != 6 or ya.len != 6 or num(xa[0]) != num(ya[0]) or num(xa[1]) != num(ya[1]) or !rectEq(xa[2..], ya[2..], tol_text)) ok = false;
            };
            if (!ok) try issues.add("w{d}: #{d} {s}>#text: ref {f} ours {f}", .{ w, i, parent, Json{ .v = r.object.get("f").? }, Json{ .v = o.object.get("f").? } });
        }
    }
}

/// Compact JSON formatting of a value for messages.
const Json = struct {
    v: std.json.Value,
    pub fn format(j: Json, wr: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (j.v) {
            .array => |a| {
                try wr.writeByte('[');
                for (a.items, 0..) |x, i| {
                    if (i > 0) try wr.writeByte(',');
                    try (Json{ .v = x }).format(wr);
                }
                try wr.writeByte(']');
            },
            .integer => |i| try wr.print("{d}", .{i}),
            .float => |f| try wr.print("{d}", .{f}),
            .number_string, .string => |s| try wr.writeAll(s),
            else => try wr.writeAll("?"),
        }
    }
};
