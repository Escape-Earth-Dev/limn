//! Fonts for the test harness: limn_text's engine with the fonts of Edge on
//! Windows, read from C:\Windows\Fonts (memory-mapped, like browsers do),
//! so layout can be compared against Edge/Chrome.

const std = @import("std");
const tx = @import("limn_text");

pub const Fonts = tx.FontEngine;
pub const Face = tx.Face;

/// The engine with the Windows system fonts (`io` reads files that can't
/// be mapped).
pub fn init(gpa: std.mem.Allocator, io: std.Io) std.mem.Allocator.Error!Fonts {
    const l = try gpa.create(WinLoader);
    l.* = .{ .gpa = gpa, .io = io };
    return Fonts.init(gpa, &tx.windows.profile, .{ .ptr = l, .load = WinLoader.load, .free = WinLoader.free });
}

/// Ends an engine made by init() (and its loader).
pub fn deinit(f: *Fonts) void {
    const l: *WinLoader = @ptrCast(@alignCast(f.loader.?.ptr.?));
    f.deinit();
    l.files.deinit(l.gpa);
    l.gpa.destroy(l);
}

const WinLoader = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: []const u8 = "C:\\Windows\\Fonts",
    /// Data read into memory (not mapped), to free.
    files: std.AutoHashMapUnmanaged(usize, void) = .empty,

    fn load(ptr: ?*anyopaque, name: []const u8) ?[]const u8 {
        const l: *WinLoader = @ptrCast(@alignCast(ptr.?));
        const path = std.Io.Dir.path.join(l.gpa, &.{ l.dir, name }) catch return null;
        defer l.gpa.free(path);
        if (mapFile(l.gpa, path)) |d| return d;
        const d = std.Io.Dir.cwd().readFileAlloc(l.io, path, l.gpa, .limited(64 << 20)) catch return null;
        l.files.put(l.gpa, @intFromPtr(d.ptr), {}) catch {
            l.gpa.free(d);
            return null;
        };
        return d;
    }

    fn free(ptr: ?*anyopaque, data: []const u8) void {
        const l: *WinLoader = @ptrCast(@alignCast(ptr.?));
        if (l.files.remove(@intFromPtr(data.ptr))) l.gpa.free(data) else unmapFile(data);
    }
};

const win = std.os.windows;
extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disposition: u32, flags: u32, template: ?win.HANDLE) callconv(.winapi) win.HANDLE;
extern "kernel32" fn CreateFileMappingW(file: win.HANDLE, sa: ?*anyopaque, protect: u32, size_high: u32, size_low: u32, name: ?[*:0]const u16) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn MapViewOfFile(mapping: win.HANDLE, access: u32, offset_high: u32, offset_low: u32, bytes: usize) callconv(.winapi) ?[*]u8;
extern "kernel32" fn UnmapViewOfFile(base: *const anyopaque) callconv(.winapi) win.BOOL;
extern "kernel32" fn GetFileSizeEx(file: win.HANDLE, size: *i64) callconv(.winapi) win.BOOL;
extern "kernel32" fn CloseHandle(h: win.HANDLE) callconv(.winapi) win.BOOL;

/// Maps a file read-only (Windows; null elsewhere or on failure).
fn mapFile(gpa: std.mem.Allocator, path: []const u8) ?[]u8 {
    if (@import("builtin").os.tag != .windows) return null;
    const wpath = std.unicode.utf8ToUtf16LeAllocZ(gpa, path) catch return null;
    defer gpa.free(wpath);
    // GENERIC_READ, FILE_SHARE_READ, OPEN_EXISTING
    const generic_read = 0x80000000;
    const file_share_read = 0x1;
    const open_existing = 3;
    // PAGE_READONLY, FILE_MAP_READ. (Read-only: a copy-on-write view is
    // charged to the commit limit in full; the font data is never written.)
    const page_readonly = 0x02;
    const file_map_read = 0x4;
    const file = CreateFileW(wpath.ptr, generic_read, file_share_read, null, open_existing, 0, null);
    if (file == win.INVALID_HANDLE_VALUE) return null;
    defer _ = CloseHandle(file);
    var size: i64 = 0;
    if (GetFileSizeEx(file, &size) == .FALSE or size <= 0) return null;
    const mapping = CreateFileMappingW(file, null, page_readonly, 0, 0, null) orelse return null;
    defer _ = CloseHandle(mapping);
    const p = MapViewOfFile(mapping, file_map_read, 0, 0, 0) orelse return null;
    return p[0..@intCast(size)];
}

fn unmapFile(data: []const u8) void {
    if (@import("builtin").os.tag != .windows) return;
    _ = UnmapViewOfFile(data.ptr);
}
