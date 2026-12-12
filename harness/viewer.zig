//! Interactive viewer: lays the page out at the window width, rasterizes the
//! visible part with the harness renderer and shows it with OpenGL (1.1).
//! Mouse wheel scrolls; resizing re-lays out; Escape closes.

// zlinter-disable field_naming - Gl's fields are OpenGL entry point names (without "gl"), looked up by name

const std = @import("std");
const c = @import("glfw");
const lib = @import("limn");
const Fonts = @import("fonts.zig").Fonts;
const Images = @import("images.zig").Images;
const raster = @import("raster.zig");
const Page = @import("page.zig").Page;

/// OpenGL 1.1 entry points, loaded at run time through GLFW: the executable
/// doesn't import opengl32.dll, whose loading costs every (headless)
/// command ~60 ms at startup.
const Gl = struct {
    GenTextures: *const @TypeOf(c.glGenTextures),
    DeleteTextures: *const @TypeOf(c.glDeleteTextures),
    BindTexture: *const @TypeOf(c.glBindTexture),
    TexParameteri: *const @TypeOf(c.glTexParameteri),
    PixelStorei: *const @TypeOf(c.glPixelStorei),
    TexImage2D: *const @TypeOf(c.glTexImage2D),
    Viewport: *const @TypeOf(c.glViewport),
    ClearColor: *const @TypeOf(c.glClearColor),
    Clear: *const @TypeOf(c.glClear),
    Enable: *const @TypeOf(c.glEnable),
    Begin: *const @TypeOf(c.glBegin),
    TexCoord2f: *const @TypeOf(c.glTexCoord2f),
    Vertex2f: *const @TypeOf(c.glVertex2f),
    End: *const @TypeOf(c.glEnd),
    Finish: *const @TypeOf(c.glFinish),
    ReadBuffer: *const @TypeOf(c.glReadBuffer),
    ReadPixels: *const @TypeOf(c.glReadPixels),

    fn load() !Gl {
        // zlinter-disable-next-line no_undefined - the loop below assigns every field before it is returned
        var gl: Gl = undefined;
        inline for (std.meta.fields(Gl)) |f| {
            const p = c.glfwGetProcAddress("gl" ++ f.name) orelse return error.MissingGlFunction;
            @field(gl, f.name) = @ptrCast(p);
        }
        return gl;
    }
};

/// Adds wheel movement to the window's scroll delta (its user pointer).
fn onScroll(window: ?*c.GLFWwindow, _: f64, dy: f64) callconv(.c) void {
    const delta: *f64 = @ptrCast(@alignCast(c.glfwGetWindowUserPointer(window) orelse return));
    delta.* += dy;
}

pub const Options = struct {
    width: c_int = 1024,
    height: c_int = 768,
    /// Render one frame into an invisible window and save it (smoke test).
    hidden_output: ?[:0]const u8 = null,
};

pub fn run(gpa: std.mem.Allocator, page: *Page, fonts: *Fonts, images: *Images, title: []const u8, opts: Options) !void {
    const doc = page.doc;
    if (c.glfwInit() == c.GLFW_FALSE) return error.GlfwInitFailed;
    if (opts.hidden_output != null) c.glfwWindowHint(c.GLFW_VISIBLE, c.GLFW_FALSE);
    defer c.glfwTerminate();

    var title_buf: [256]u8 = undefined;
    const title_z = std.fmt.bufPrintSentinel(&title_buf, "limn - {s}", .{title}, 0) catch "limn";
    const window = c.glfwCreateWindow(opts.width, opts.height, title_z.ptr, null, null) orelse return error.WindowCreationFailed;
    defer c.glfwDestroyWindow(window);
    c.glfwMakeContextCurrent(window);
    c.glfwSwapInterval(1);
    var scroll_delta: f64 = 0;
    c.glfwSetWindowUserPointer(window, &scroll_delta);
    _ = c.glfwSetScrollCallback(window, onScroll);
    const gl = try Gl.load();

    var tex: c.GLuint = 0;
    gl.GenTextures(1, &tex);
    defer gl.DeleteTextures(1, &tex);

    var layout_arena = lib.ChunkArena.init(gpa);
    defer layout_arena.deinit();
    var styles: ?lib.style.Styles = null;
    defer if (styles) |*s| s.deinit();
    var list: ?lib.paint.DisplayList = null;
    var laid_out_width: i32 = -1;
    var laid_out_height: i32 = -1;
    var scroll: f32 = 0;
    var rendered_scroll: f32 = -1;
    var renderer: raster.Renderer = .{ .gpa = gpa, .fonts = fonts, .images = images, .io = page.io };
    defer renderer.deinit();
    var canvas: ?raster.Canvas = null;
    defer if (canvas) |*cv| cv.deinit();

    while (c.glfwWindowShouldClose(window) == c.GLFW_FALSE) {
        if (c.glfwGetKey(window, c.GLFW_KEY_ESCAPE) == c.GLFW_PRESS) c.glfwSetWindowShouldClose(window, c.GLFW_TRUE);

        var fb_w: c_int = 0;
        var fb_h: c_int = 0;
        c.glfwGetFramebufferSize(window, &fb_w, &fb_h);
        if (fb_w <= 0 or fb_h <= 0) {
            c.glfwWaitEvents();
            continue;
        }

        if (fb_w != laid_out_width or fb_h != laid_out_height) {
            // Re-style (viewport units) and re-layout at the new size.
            layout_arena.reset();
            if (styles) |*s| s.deinit();
            styles = try page.computeStyles(@floatFromInt(fb_w), @floatFromInt(fb_h), fonts.backend());
            const result = try lib.layout.layoutDocument(layout_arena.allocator(), doc, &styles.?, .{ .width = @floatFromInt(fb_w), .height = @floatFromInt(fb_h), .io = page.io }, fonts.backend(), images.backend());
            list = try lib.paint.build(layout_arena.allocator(), &result, fonts.backend());
            laid_out_width = fb_w;
            laid_out_height = fb_h;
            if (canvas) |*cv| cv.deinit();
            canvas = try raster.Canvas.init(gpa, @intCast(fb_w), @intCast(fb_h), lib.css.values.Color.white);
            rendered_scroll = -1;
        }

        const max_scroll = @max(0, list.?.height - @as(f32, @floatFromInt(fb_h)));
        scroll = std.math.clamp(scroll - @as(f32, @floatCast(scroll_delta)) * 48, 0, max_scroll);
        scroll_delta = 0;

        if (scroll != rendered_scroll) {
            const cv = &canvas.?;
            cv.clear(lib.css.values.Color.white);
            cv.origin_y = @intFromFloat(@round(scroll));
            try renderer.render(cv, list.?);
            rendered_scroll = scroll;

            gl.BindTexture(c.GL_TEXTURE_2D, tex);
            gl.TexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_NEAREST);
            gl.TexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_NEAREST);
            gl.PixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
            gl.TexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, fb_w, fb_h, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, cv.pixels.ptr);
        }

        gl.Viewport(0, 0, fb_w, fb_h);
        gl.ClearColor(1, 1, 1, 1);
        gl.Clear(c.GL_COLOR_BUFFER_BIT);
        gl.Enable(c.GL_TEXTURE_2D);
        gl.BindTexture(c.GL_TEXTURE_2D, tex);
        gl.Begin(c.GL_QUADS);
        gl.TexCoord2f(0, 1);
        gl.Vertex2f(-1, -1);
        gl.TexCoord2f(1, 1);
        gl.Vertex2f(1, -1);
        gl.TexCoord2f(1, 0);
        gl.Vertex2f(1, 1);
        gl.TexCoord2f(0, 0);
        gl.Vertex2f(-1, 1);
        gl.End();

        if (opts.hidden_output) |path| {
            // Read back the frame we just drew (before swapping) and exit.
            gl.Finish();
            const pixels = try gpa.alloc(u8, @as(usize, @intCast(fb_w * fb_h * 4)));
            defer gpa.free(pixels);
            gl.ReadBuffer(c.GL_BACK);
            gl.ReadPixels(0, 0, fb_w, fb_h, c.GL_RGBA, c.GL_UNSIGNED_BYTE, pixels.ptr);
            // OpenGL rows are bottom-up.
            var flipped = try raster.Canvas.init(gpa, @intCast(fb_w), @intCast(fb_h), lib.css.values.Color.white);
            defer flipped.deinit();
            const row: usize = @intCast(fb_w * 4);
            for (0..@intCast(fb_h)) |y| {
                const src = (@as(usize, @intCast(fb_h)) - 1 - y) * row;
                @memcpy(flipped.pixels[y * row .. (y + 1) * row], pixels[src .. src + row]);
            }
            try raster.writePng(&flipped, path);
            return;
        }
        c.glfwSwapBuffers(window);
        c.glfwWaitEventsTimeout(0.05);
    }
}
