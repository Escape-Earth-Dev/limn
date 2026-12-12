//! Image backend for the harness: resolves URLs relative to the document and
//! decodes images with stb_image. Layout only needs natural sizes (read from
//! the file header); pixels are decoded when first drawn, or for many images
//! at once in parallel (prefetch).

const std = @import("std");
const c = @import("stb");
const lib = @import("limn");

pub const Image = struct {
    width: u32,
    height: u32,
    /// RGBA8 pixels (null if only the size is known).
    pixels: ?[]u8 = null,
};

/// A file read for an image URL, with the size from its header.
const File = struct {
    data: []u8,
    width: u32,
    height: u32,
};

pub const Images = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    base_dir: []const u8,
    /// Decoded images (null: missing or undecodable).
    cache: std.StringHashMapUnmanaged(?Image) = .empty,
    /// Image files read so far (null: missing or not an image).
    files: std.StringHashMapUnmanaged(?File) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, base_dir: []const u8) Images {
        return .{ .gpa = gpa, .io = io, .base_dir = base_dir };
    }

    pub fn deinit(im: *Images) void {
        var it = im.cache.iterator();
        while (it.next()) |e| {
            im.gpa.free(e.key_ptr.*);
            if (e.value_ptr.*) |img| if (img.pixels) |p| c.stbi_image_free(p.ptr);
        }
        im.cache.deinit(im.gpa);
        var fit = im.files.iterator();
        while (fit.next()) |e| {
            im.gpa.free(e.key_ptr.*);
            if (e.value_ptr.*) |f| im.gpa.free(f.data);
        }
        im.files.deinit(im.gpa);
    }

    /// Loads (and caches) the decoded image for `url`.
    pub fn get(im: *Images, url: []const u8) ?Image {
        if (im.cache.get(url)) |v| return v;
        const img = if (im.file(url)) |f| decode(f) else null;
        im.remember(url, img);
        return img;
    }

    /// Decodes the images of `urls` not decoded yet, in parallel.
    pub fn prefetch(im: *Images, urls: []const []const u8, io: ?std.Io) void {
        var todo: std.ArrayList(struct { url: []const u8, file: File, img: ?Image = null }) = .empty;
        defer todo.deinit(im.gpa);
        for (urls) |u| {
            if (im.cache.contains(u)) continue;
            const f = im.file(u) orelse continue;
            var dup = false;
            for (todo.items) |t| if (std.mem.eql(u8, t.url, u)) {
                dup = true;
            };
            if (!dup) todo.append(im.gpa, .{ .url = u, .file = f }) catch return;
        }
        if (todo.items.len == 0) return;
        const Item = @TypeOf(todo.items[0]);
        const Shared = struct {
            items: []Item,
            next: std.atomic.Value(usize) = .init(0),
            fn work(s: *@This()) void {
                while (true) {
                    const i = s.next.fetchAdd(1, .monotonic);
                    if (i >= s.items.len) return;
                    s.items[i].img = decode(s.items[i].file);
                }
            }
        };
        var sh: Shared = .{ .items = todo.items };
        if (io) |io_| {
            const threads = @min(std.Thread.getCpuCount() catch 1, todo.items.len);
            var g: std.Io.Group = .init;
            var k: usize = 1;
            while (k < threads) : (k += 1) g.async(io_, Shared.work, .{&sh});
            sh.work();
            g.await(io_) catch g.cancel(io_);
        } else sh.work();
        for (todo.items) |t| im.remember(t.url, t.img);
    }

    /// Reads the files of the document's images (<img src>) in parallel,
    /// as a browser's preload scanner starts fetching them while parsing:
    /// layout then finds their natural sizes. (Run alongside styling.)
    pub fn preload(im: *Images, doc: *lib.Document, io: ?std.Io) void {
        const Item = struct { url: []const u8, file: ?File = null };
        var todo: std.ArrayList(Item) = .empty;
        defer todo.deinit(im.gpa);
        const root = doc.root();
        var n: ?*lib.dom.Node = root;
        while (n) |x| : (n = x.nextInTree(root)) {
            if (!x.isHtml(.img)) continue;
            const src = x.asElement().?.getAttribute("src") orelse continue;
            if (im.files.contains(src)) continue;
            const dup = for (todo.items) |t| {
                if (std.mem.eql(u8, t.url, src)) break true;
            } else false;
            if (!dup) todo.append(im.gpa, .{ .url = src }) catch return;
        }
        if (todo.items.len == 0) return;
        const Shared = struct {
            im: *Images,
            items: []Item,
            next: std.atomic.Value(usize) = .init(0),
            fn work(s: *@This()) void {
                while (true) {
                    const i = s.next.fetchAdd(1, .monotonic);
                    if (i >= s.items.len) return;
                    s.items[i].file = s.im.readFile(s.items[i].url);
                }
            }
        };
        var sh: Shared = .{ .im = im, .items = todo.items };
        if (io) |io_| {
            const threads = @min(std.Thread.getCpuCount() catch 1, todo.items.len, 8);
            var g: std.Io.Group = .init;
            var k: usize = 1;
            while (k < threads) : (k += 1) g.async(io_, Shared.work, .{&sh});
            sh.work();
            g.await(io_) catch g.cancel(io_);
        } else sh.work();
        for (todo.items) |t| {
            const key = im.gpa.dupe(u8, t.url) catch continue;
            im.files.put(im.gpa, key, t.file) catch im.gpa.free(key);
        }
    }

    fn remember(im: *Images, url: []const u8, img: ?Image) void {
        const key = im.gpa.dupe(u8, url) catch return;
        im.cache.put(im.gpa, key, img) catch im.gpa.free(key);
    }

    /// The file of `url` with its header size (cached).
    fn file(im: *Images, url: []const u8) ?File {
        if (im.files.get(url)) |f| return f;
        const f = im.readFile(url);
        const key = im.gpa.dupe(u8, url) catch return f;
        im.files.put(im.gpa, key, f) catch im.gpa.free(key);
        return f;
    }

    fn readFile(im: *Images, url: []const u8) ?File {
        if (std.mem.find(u8, url, "://") != null or std.mem.startsWith(u8, url, "data:")) return null;
        const path = std.Io.Dir.path.join(im.gpa, &.{ im.base_dir, url }) catch return null;
        defer im.gpa.free(path);
        const data = std.Io.Dir.cwd().readFileAlloc(im.io, path, im.gpa, .limited(64 << 20)) catch return null;
        var w: c_int = 0;
        var h: c_int = 0;
        var n: c_int = 0;
        if (c.stbi_info_from_memory(data.ptr, @intCast(data.len), &w, &h, &n) == 0) {
            im.gpa.free(data);
            return null;
        }
        return .{ .data = data, .width = @intCast(w), .height = @intCast(h) };
    }

    fn decode(f: File) ?Image {
        var w: c_int = 0;
        var h: c_int = 0;
        var n: c_int = 0;
        const pixels = c.stbi_load_from_memory(f.data.ptr, @intCast(f.data.len), &w, &h, &n, 4) orelse return null;
        const len: usize = @intCast(w * h * 4);
        return .{ .width = @intCast(w), .height = @intCast(h), .pixels = pixels[0..len] };
    }

    pub fn backend(im: *Images) lib.text.ImageBackend {
        return .{ .ptr = im, .naturalSize = naturalSize };
    }

    fn naturalSize(ptr: *anyopaque, url: []const u8) ?lib.text.ImageSize {
        const im: *Images = @ptrCast(@alignCast(ptr));
        if (im.cache.get(url)) |img| {
            const i = img orelse return null;
            return .{ .width = @floatFromInt(i.width), .height = @floatFromInt(i.height) };
        }
        const f = im.file(url) orelse return null;
        return .{ .width = @floatFromInt(f.width), .height = @floatFromInt(f.height) };
    }
};
