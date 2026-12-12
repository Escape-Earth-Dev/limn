//! Loading a test page: the parsed document, the user-agent sheet and the
//! author stylesheets (<style>, <link rel=stylesheet>, @import), with
//! resources read from files relative to the HTML file.

const std = @import("std");
const lib = @import("limn");

pub const Page = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    doc: *lib.Document,
    ua: *lib.style.Stylesheet,
    author: []lib.style.Stylesheet,
    sheets: []*const lib.style.Stylesheet,
    base_dir: []const u8,
    /// Loaded resource texts (owned).
    resources: std.ArrayList([]u8) = .empty,
    /// Container sizes measured for container queries.
    scratch: std.heap.ArenaAllocator,

    /// Parses `html` (the contents of the file at `path`).
    pub fn init(gpa: std.mem.Allocator, io: std.Io, ua: *lib.style.Stylesheet, path: []const u8, html: []const u8) !*Page {
        const p = try gpa.create(Page);
        errdefer gpa.destroy(p);
        p.* = .{
            .gpa = gpa,
            .io = io,
            .doc = try lib.html.parse(gpa, html, .{}),
            .ua = ua,
            .author = &.{},
            .sheets = &.{},
            .base_dir = try gpa.dupe(u8, std.Io.Dir.path.dirname(path) orelse "."),
            .scratch = std.heap.ArenaAllocator.init(gpa),
        };
        p.author = try lib.style.documentStylesheets(gpa, p.doc, p.loader(), "");
        p.sheets = try gpa.alloc(*const lib.style.Stylesheet, p.author.len + 1);
        p.sheets[0] = ua;
        for (p.author, 0..) |*s, i| p.sheets[i + 1] = s;
        return p;
    }

    pub fn deinit(p: *Page) void {
        for (p.author) |*s| s.deinit();
        p.gpa.free(p.author);
        p.gpa.free(p.sheets);
        for (p.resources.items) |r| p.gpa.free(r);
        p.resources.deinit(p.gpa);
        p.gpa.free(p.base_dir);
        p.doc.destroy();
        p.scratch.deinit();
        p.gpa.destroy(p);
    }

    pub fn loader(p: *Page) lib.style.Loader {
        return .{ .ptr = p, .load = load };
    }

    fn load(ptr: *anyopaque, url: []const u8) ?[]const u8 {
        const p: *Page = @ptrCast(@alignCast(ptr));
        if (lib.css.url.hasScheme(url)) return null;
        const path = std.Io.Dir.path.join(p.gpa, &.{ p.base_dir, url }) catch return null;
        defer p.gpa.free(path);
        const data = std.Io.Dir.cwd().readFileAlloc(p.io, path, p.gpa, .limited(16 << 20)) catch return null;
        p.resources.append(p.gpa, data) catch {
            p.gpa.free(data);
            return null;
        };
        return data;
    }

    pub fn computeStyles(p: *Page, width: f32, height: f32, text: ?lib.text.TextBackend) !lib.style.Styles {
        return lib.style.computeDocumentWithContainers(.{ .gpa = p.gpa, .scratch = p.scratch.allocator(), .doc = p.doc, .sheets = p.sheets, .text = text, .images = null }, .{ .viewport_width = width, .viewport_height = height, .text = text, .state = p.state(), .io = p.io });
    }

    /// Dynamic state requested by the page: elements with data-hover,
    /// data-active or data-focus attributes (tools/capture.mjs applies the
    /// same states in the browser).
    pub fn state(p: *Page) lib.css.selector.State {
        var st: lib.css.selector.State = .{};
        const root = p.doc.root();
        var it: ?*lib.dom.Node = root.first_child;
        while (it) |n| : (it = n.nextInTree(root)) {
            const e = n.asElement() orelse continue;
            if (st.hover == null and e.hasAttribute("data-hover")) st.hover = n;
            if (st.active == null and e.hasAttribute("data-active")) {
                st.active = n;
                // Pressing the mouse on an element also hovers it.
                if (st.hover == null) st.hover = n;
            }
            if (st.focus == null and e.hasAttribute("data-focus")) st.focus = n;
        }
        return st;
    }
};
