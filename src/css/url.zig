//! Minimal URL resolution for stylesheet and resource references: relative
//! references are resolved against a base path/URL (no percent-decoding or
//! scheme-specific normalization beyond what loading local files needs).

const std = @import("std");
const Allocator = std.mem.Allocator;

/// True if `u` has a scheme (`http:`, `file:`, `data:` ...).
pub fn hasScheme(u: []const u8) bool {
    for (u, 0..) |c, i| {
        if (c == ':') return i > 1; // a single letter is a Windows drive
        if (!(std.ascii.isAlphanumeric(c) or c == '+' or c == '-' or c == '.')) return false;
    }
    return false;
}

/// Resolves `rel` against `base` (a URL or path to a document/stylesheet).
pub fn resolve(a: Allocator, base: []const u8, rel: []const u8) ![]const u8 {
    if (rel.len == 0) return base;
    if (hasScheme(rel) or base.len == 0) return rel;
    if (rel[0] == '#') return rel;
    // Split the base into "prefix" (scheme://authority) and path.
    var prefix: []const u8 = "";
    var path = base;
    if (std.mem.indexOf(u8, base, "://")) |i| {
        const rest = base[i + 3 ..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        prefix = base[0 .. i + 3 + slash];
        path = rest[slash..];
    }
    // Drop query/fragment from the base path.
    if (std.mem.indexOfAny(u8, path, "?#")) |q| path = path[0..q];
    var joined: []const u8 = undefined;
    if (rel[0] == '/') {
        if (rel.len > 1 and rel[1] == '/') return rel; // scheme-relative
        joined = rel;
    } else {
        const dir_end = if (std.mem.lastIndexOfAny(u8, path, "/\\")) |k| k + 1 else 0;
        joined = try std.mem.concat(a, u8, &.{ path[0..dir_end], rel });
    }
    // Normalize "." and ".." segments (keep the query/fragment of rel).
    var tail_start = joined.len;
    if (std.mem.indexOfAny(u8, joined, "?#")) |q| tail_start = q;
    var segs: std.ArrayList([]const u8) = .empty;
    const abs = joined.len > 0 and (joined[0] == '/' or joined[0] == '\\');
    var it = std.mem.splitAny(u8, joined[0..tail_start], "/\\");
    var trailing_dir = false;
    while (it.next()) |seg| {
        trailing_dir = false;
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) {
            trailing_dir = true;
            continue;
        }
        if (std.mem.eql(u8, seg, "..")) {
            if (segs.items.len > 0 and !std.mem.eql(u8, segs.items[segs.items.len - 1], "..")) {
                _ = segs.pop();
            } else if (!abs) try segs.append(a, "..");
            trailing_dir = true;
            continue;
        }
        try segs.append(a, seg);
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, prefix);
    if (abs) try out.append(a, '/');
    for (segs.items, 0..) |seg, k| {
        if (k > 0) try out.append(a, '/');
        try out.appendSlice(a, seg);
    }
    if (trailing_dir and segs.items.len > 0) try out.append(a, '/');
    try out.appendSlice(a, joined[tail_start..]);
    return out.items;
}

test "resolve" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("assets/img/x.png", try resolve(a, "assets/style.css", "img/x.png"));
    try std.testing.expectEqualStrings("img/x.png", try resolve(a, "assets/style.css", "../img/x.png"));
    try std.testing.expectEqualStrings("file:///E:/a/b.png", try resolve(a, "file:///E:/a/c/d.html", "../b.png"));
    try std.testing.expectEqualStrings("http://x.org/y.png", try resolve(a, "a.css", "http://x.org/y.png"));
    try std.testing.expectEqualStrings("x.png", try resolve(a, "page.html", "x.png"));
}
