//! limn_text: a portable font engine for Limn (fonts from bytes, no
//! operating system calls). Layout measures text through
//! `FontEngine.backend()`; renderers draw the glyphs of the same faces.

pub const engine = @import("engine.zig");
pub const FontEngine = engine.FontEngine;
pub const Face = engine.Face;
pub const FaceFile = engine.FaceFile;
pub const Family = engine.Family;
pub const FallbackFile = engine.FallbackFile;
pub const Profile = engine.Profile;
pub const Loader = engine.Loader;
pub const url_prefix = engine.url_prefix;
/// The fonts of Edge on Windows (what the reference tests compare with).
pub const windows = @import("windows.zig");
pub const Kern = @import("kern.zig").Kern;
pub const Gsub = @import("gsub.zig").Gsub;
/// stb_truetype, for renderers that rasterize glyphs with it.
pub const stbtt = @import("stbtt");

/// Where stb_truetype's working memory comes from on this thread: this
/// allocator while it is set, else malloc. A renderer rasterizing glyphs on
/// several threads sets a per-thread allocator around its calls, so the
/// threads don't queue for the heap (a glyph takes several allocations, up
/// to tens of kilobytes each). Every stb_truetype call that returns no
/// memory frees what it allocated before it returns; keep the allocator set
/// until then.
// zlinter-disable-next-line no_global_vars - stb_truetype's malloc hook (stbttMalloc) gets no context pointer, so the allocator is per-thread state
pub threadlocal var glyph_scratch: ?std.mem.Allocator = null;

const std = @import("std");
/// Bytes before each block: its size from `glyph_scratch` (0: from malloc).
const scratch_header = 16;

// (For text/stbtt_impl.c in this binary; not part of a library's interface.)
comptime {
    @export(&stbttMalloc, .{ .name = "limn_stbtt_malloc", .visibility = .hidden });
}

fn stbttMalloc(size: usize) callconv(.c) ?*anyopaque {
    if (glyph_scratch) |a| {
        const m = a.alignedAlloc(u8, .@"16", size + scratch_header) catch return null;
        @as(*usize, @ptrCast(m.ptr)).* = m.len;
        return m.ptr + scratch_header;
    }
    const p: [*]align(16) u8 = @ptrCast(@alignCast(std.c.malloc(size + scratch_header) orelse return null));
    @as(*usize, @ptrCast(p)).* = 0;
    return p + scratch_header;
}

comptime {
    @export(&stbttFree, .{ .name = "limn_stbtt_free", .visibility = .hidden });
}

fn stbttFree(ptr: ?*anyopaque) callconv(.c) void {
    const p: [*]align(16) u8 = @alignCast(@as([*]u8, @ptrCast(ptr orelse return)) - scratch_header);
    const len = @as(*usize, @ptrCast(p)).*;
    if (len == 0) return std.c.free(p);
    if (glyph_scratch) |a| a.free(p[0..len]);
}
