//! PNG output for the rasterizer.

const std = @import("std");
const Canvas = @import("../raster.zig").Canvas;

/// Writes the canvas as an RGBA PNG. Each row gets the cheapest of the
/// None, Sub and Up filters and the image data is deflated at the fastest
/// level (stb_image_write tries five filters per row and compresses
/// slowly, which took longer than rendering).
pub fn writePng(cv: *const Canvas, path: [:0]const u8) !void {
    return writePngIo(cv, path, null);
}

/// writePng() with the filtering and compression spread over `io`'s
/// thread pool: rows are deflated in independent chunks (each ending
/// byte-aligned, only the last final) that form one zlib stream.
pub fn writePngIo(cv: *const Canvas, path: [:0]const u8, io: ?std.Io) !void {
    const gpa = cv.gpa;
    const stride = @as(usize, cv.width) * 4;
    const raw = try gpa.alloc(u8, (stride + 1) * cv.height);
    defer gpa.free(raw);
    const threads = if (io != null) std.Thread.getCpuCount() catch 1 else 1;
    // Chunks of at least 1 MiB of image data.
    const n_chunks = @max(1, @min(threads, raw.len >> 20));
    const chunks = try gpa.alloc(PngChunk, n_chunks);
    defer gpa.free(chunks);
    for (chunks, 0..) |*ch, k| ch.* = .{
        .cv = cv,
        .raw = raw,
        .y0 = cv.height * k / n_chunks,
        .y1 = cv.height * (k + 1) / n_chunks,
        .last = k + 1 == n_chunks,
        .out = .init(gpa),
    };
    defer for (chunks) |*ch| ch.out.deinit();
    if (io) |io_| {
        var g: std.Io.Group = .init;
        for (chunks[1..]) |*ch| g.async(io_, PngChunk.run, .{ch});
        chunks[0].run();
        g.await(io_) catch g.cancel(io_);
    } else for (chunks) |*ch| ch.run();
    var adler: u32 = 1;
    for (chunks) |*ch| {
        if (ch.err) |e| return e;
        adler = adler32Combine(adler, ch.adler, (ch.y1 - ch.y0) * (stride + 1));
    }
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try out.writer.writeAll(&.{ 0x78, 0x01 }); // zlib header (fastest)
    for (chunks) |*ch| try out.writer.writeAll(ch.out.written());
    var tail: [4]u8 = @splat(0);
    std.mem.writeInt(u32, &tail, adler, .big);
    try out.writer.writeAll(&tail);

    const file = std.c.fopen(path.ptr, "wb") orelse return error.WriteFailed;
    defer _ = std.c.fclose(file);
    if (std.c.fwrite("\x89PNG\r\n\x1a\n", 1, 8, file) != 8) return error.WriteFailed;
    var ihdr: [13]u8 = @splat(0);
    std.mem.writeInt(u32, ihdr[0..4], cv.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], cv.height, .big);
    ihdr[8..13].* = .{ 8, 6, 0, 0, 0 }; // 8-bit RGBA
    try pngChunk(file, "IHDR", &ihdr);
    try pngChunk(file, "IDAT", out.written());
    try pngChunk(file, "IEND", "");
}

/// One band of rows of a PNG: filtered and raw-deflated on its own.
const PngChunk = struct {
    cv: *const Canvas,
    raw: []u8,
    y0: usize,
    y1: usize,
    last: bool,
    out: std.Io.Writer.Allocating,
    adler: u32 = 1,
    err: ?anyerror = null,

    fn run(ch: *PngChunk) void {
        ch.compress() catch |e| {
            ch.err = e;
        };
    }

    fn compress(ch: *PngChunk) !void {
        const cv = ch.cv;
        const stride = @as(usize, cv.width) * 4;
        for (ch.y0..ch.y1) |y| {
            const row = cv.pixels[y * stride ..][0..stride];
            const prev: ?[]const u8 = if (y > 0) cv.pixels[(y - 1) * stride ..][0..stride] else null;
            filterRow(row, prev, ch.raw[y * (stride + 1) ..][0 .. stride + 1]);
        }
        const data = ch.raw[ch.y0 * (stride + 1) .. ch.y1 * (stride + 1)];
        ch.adler = std.hash.Adler32.hash(data);
        try ch.out.ensureTotalCapacity(data.len / 8 + 4096);
        const window = try ch.out.allocator.alloc(u8, std.compress.flate.max_window_len);
        defer ch.out.allocator.free(window);
        var z = try std.compress.flate.Compress.init(&ch.out.writer, window, .raw, .level_1);
        try z.writer.writeAll(data);
        if (ch.last) try z.finish() else try z.writer.flush();
    }
};

/// zlib's adler32_combine: the checksum of A ++ B from those of A and B.
fn adler32Combine(a1: u32, a2: u32, len2: usize) u32 {
    const base: u32 = 65521;
    const rem: u32 = @intCast(len2 % base);
    var sum1: u32 = a1 & 0xffff;
    var sum2: u32 = @intCast((@as(u64, rem) * sum1) % base);
    sum1 += (a2 & 0xffff) + base - 1;
    sum2 += (a1 >> 16) + (a2 >> 16) + base - rem;
    if (sum1 >= base) sum1 -= base;
    if (sum1 >= base) sum1 -= base;
    if (sum2 >= base << 1) sum2 -= base << 1;
    if (sum2 >= base) sum2 -= base;
    return sum1 | (sum2 << 16);
}

fn pngChunk(file: *std.c.FILE, kind: *const [4]u8, data: []const u8) !void {
    var head: [8]u8 = @splat(0);
    std.mem.writeInt(u32, head[0..4], @intCast(data.len), .big);
    head[4..8].* = kind.*;
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    var tail: [4]u8 = @splat(0);
    std.mem.writeInt(u32, &tail, crc.final(), .big);
    if (std.c.fwrite(&head, 1, 8, file) != 8) return error.WriteFailed;
    if (data.len > 0 and std.c.fwrite(data.ptr, 1, data.len, file) != data.len) return error.WriteFailed;
    if (std.c.fwrite(&tail, 1, 4, file) != 4) return error.WriteFailed;
}

/// Filters one RGBA row into `dst` (filter type byte + data), picking the
/// filter with the smallest sum of absolute values.
fn filterRow(row: []const u8, prev: ?[]const u8, dst: []u8) void {
    var cost = [3]u64{ 0, 0, 0 };
    for (row, 0..) |b, i| {
        const left: u8 = if (i >= 4) row[i - 4] else 0;
        const up: u8 = if (prev) |p| p[i] else 0;
        const vals = [3]u8{ b, b -% left, b -% up };
        for (vals, &cost) |val, *k| k.* += @abs(@as(i8, @bitCast(val)));
    }
    var best: u8 = 0;
    if (cost[1] < cost[best]) best = 1;
    if (cost[2] < cost[best]) best = 2;
    const filter_type = [3]u8{ 0, 1, 2 };
    dst[0] = filter_type[best];
    const out = dst[1..];
    switch (best) {
        0 => @memcpy(out, row),
        1 => for (row, out, 0..) |b, *o, i| {
            o.* = b -% (if (i >= 4) row[i - 4] else 0);
        },
        else => for (row, out, 0..) |b, *o, i| {
            o.* = b -% (if (prev) |p| p[i] else 0);
        },
    }
}
