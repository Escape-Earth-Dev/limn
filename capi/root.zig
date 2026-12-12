//! The C interface (include/limn.h): Limn as a shared library for
//! applications in any language. Built by `zig build lib`.

// zlinter-disable function_naming max_positional_args - the exported functions and their parameters mirror the C names and signatures of include/limn.h

const std = @import("std");
const lib = @import("limn");
const tx = @import("limn_text");

const View = lib.View;
const Node = lib.dom.Node;
const In = lib.interact.input;
const EventType = lib.interact.event.EventType;
const InputType = lib.interact.event.InputType;

const gpa = std.heap.smp_allocator;

const e_failed: c_int = -1;
const e_no_node: c_int = -2;
const e_wrong_kind: c_int = -3;

const LimnStr = extern struct {
    ptr: ?[*]const u8 = null,
    len: usize = 0,

    fn of(s: []const u8) LimnStr {
        return .{ .ptr = s.ptr, .len = s.len };
    }
};

fn str(p: ?[*]const u8, len: usize) []const u8 {
    const ptr = p orelse return "";
    return ptr[0..len];
}

// ----------------------------------------------------------------------
// Fonts

const LoadFn = *const fn (user: ?*anyopaque, name: [*]const u8, len: usize, size: *usize) callconv(.c) ?[*]const u8;
const FreeFn = *const fn (user: ?*anyopaque, data: [*]const u8, size: usize) callconv(.c) void;

const Fonts = struct {
    engine: tx.FontEngine,
    load: ?LoadFn,
    free: ?FreeFn,
    user: ?*anyopaque,
    /// Font data added by the application (owned copies).
    owned: std.ArrayList([]u8) = .empty,
    names: u32 = 0,

    fn loadCb(ptr: ?*anyopaque, name: []const u8) ?[]const u8 {
        const f: *Fonts = @ptrCast(@alignCast(ptr.?));
        const l = f.load orelse return null;
        var size: usize = 0;
        const d = l(f.user, name.ptr, name.len, &size) orelse return null;
        return d[0..size];
    }

    fn freeCb(ptr: ?*anyopaque, data: []const u8) void {
        const f: *Fonts = @ptrCast(@alignCast(ptr.?));
        if (f.free) |fr| fr(f.user, data.ptr, data.len);
    }
};

const no_profile: tx.Profile = .{};

export fn limn_fonts_create(profile: c_int, load: ?LoadFn, free_fn: ?FreeFn, user: ?*anyopaque) ?*Fonts {
    const f = gpa.create(Fonts) catch return null;
    const p: *const tx.Profile = if (profile == 1) &tx.windows.profile else &no_profile;
    const engine = tx.FontEngine.init(gpa, p, .{ .ptr = f, .load = Fonts.loadCb, .free = Fonts.freeCb });
    f.* = .{ .engine = engine, .load = load, .free = free_fn, .user = user };
    return f;
}

export fn limn_fonts_destroy(f: ?*Fonts) void {
    const fonts = f orelse return;
    fonts.engine.deinit();
    for (fonts.owned.items) |d| gpa.free(d);
    fonts.owned.deinit(gpa);
    gpa.destroy(fonts);
}

export fn limn_fonts_add(f: *Fonts, family: ?[*]const u8, family_len: usize, data: ?[*]const u8, size: usize, weight: u16, italic: c_int) c_int {
    const copy = gpa.dupe(u8, str(data, size)) catch return e_failed;
    f.owned.append(gpa, copy) catch {
        gpa.free(copy);
        return e_failed;
    };
    var name_buf: [32]u8 = undefined;
    f.names += 1;
    const name = std.fmt.bufPrint(&name_buf, "\x00added:{d}", .{f.names}) catch return e_failed;
    f.engine.addFontData(name, copy) catch return e_failed;
    const fam = str(family, family_len);
    f.engine.addFamily(&.{fam}, &.{.{ .file = name, .weight = if (weight == 0) 400 else weight, .italic = italic != 0 }}) catch return e_failed;
    return 0;
}

const FontMetrics = extern struct { ascent: f32, descent: f32, line_gap: f32, x_height: f32, cap_height: f32, underline_position: f32, underline_thickness: f32 };

export fn limn_font_metrics(f: *Fonts, font: u32, size: f32, out: *FontMetrics) c_int {
    if (font >= f.engine.faces.items.len) return e_failed;
    const m = f.engine.metrics(font, size);
    out.* = .{ .ascent = m.ascent, .descent = m.descent, .line_gap = m.line_gap, .x_height = m.x_height, .cap_height = m.cap_height, .underline_position = m.underline_position, .underline_thickness = m.underline_thickness };
    return 0;
}

const Glyph = extern struct { width: i32, height: i32, x: i32, y: i32, glyph: u32, face: u32, flags: u32 };

export fn limn_glyph(f: *Fonts, font: u32, codepoint: u32, features: ?[*]const u32, feature_count: usize, size: f32, subpixel_x: f32, out: *Glyph, bitmap: ?[*]u8, bitmap_size: usize) i64 {
    if (font >= f.engine.faces.items.len or codepoint > 0x10FFFF) return e_failed;
    var feats_buf: [16]lib.text.Feature = undefined;
    const nf = @min(feature_count, feats_buf.len);
    if (features) |fp| for (0..nf) |i| {
        const tag = fp[i * 2];
        feats_buf[i] = .{ .tag = .{ @truncate(tag), @truncate(tag >> 8), @truncate(tag >> 16), @truncate(tag >> 24) }, .value = fp[i * 2 + 1] };
    };
    const g = f.engine.glyph(font, @intCast(codepoint), feats_buf[0..nf]);
    const face = g.face;
    const scale = size / face.upem;
    var x0: c_int = 0;
    var y0: c_int = 0;
    var x1: c_int = 0;
    var y1: c_int = 0;
    tx.stbtt.stbtt_GetGlyphBitmapBoxSubpixel(&face.info, g.glyph, scale, scale, subpixel_x, 0, &x0, &y0, &x1, &y1);
    const w = @max(0, x1 - x0);
    const h = @max(0, y1 - y0);
    out.* = .{ .width = w, .height = h, .x = x0, .y = y0, .glyph = @intCast(@max(0, g.glyph)), .face = face.id, .flags = if (face.synthetic_bold) 1 else 0 };
    const need: usize = @intCast(w * h);
    if (bitmap) |bm| if (bitmap_size >= need and need > 0) {
        tx.stbtt.stbtt_MakeGlyphBitmapSubpixel(&face.info, bm, w, h, w, scale, scale, subpixel_x, 0, g.glyph);
    };
    return @intCast(need);
}

// ----------------------------------------------------------------------
// Views

const ResourceFn = *const fn (user: ?*anyopaque, url: [*]const u8, len: usize, size: *usize) callconv(.c) ?[*]const u8;
const ImageSizeFn = *const fn (user: ?*anyopaque, url: [*]const u8, len: usize, w: *f32, h: *f32) callconv(.c) c_int;

const ViewOptions = extern struct {
    width: f32,
    height: f32,
    device_pixel_ratio: f32,
    base_url: ?[*]const u8,
    base_url_len: usize,
    load: ?ResourceFn,
    // zlinter-disable-next-line field_naming - mirrors LimnViewOptions.image_size in include/limn.h
    image_size: ?ImageSizeFn,
    user: ?*anyopaque,
    prefers_dark: c_int,
};

const CView = struct {
    view: *View,
    fonts: *Fonts,
    load: ?ResourceFn,
    imageSize: ?ImageSizeFn,
    user: ?*anyopaque,
    base_url: []u8,
    /// Resources read (owned copies, the style sheets refer to them).
    resources: std.ArrayList([]u8) = .empty,
    /// Node ids to nodes.
    nodes: std.AutoHashMapUnmanaged(u32, *Node) = .empty,
    /// The last frame's data and damage.
    out: std.ArrayList(u8) = .empty,
    damage: std.ArrayList(f32) = .empty,
    list_bytes: std.ArrayList(u8) = .empty,
    scratch: std.ArrayList(u8) = .empty,

    fn loadCb(ptr: *anyopaque, url: []const u8) ?[]const u8 {
        const c: *CView = @ptrCast(@alignCast(ptr));
        const l = c.load orelse return null;
        var size: usize = 0;
        const d = l(c.user, url.ptr, url.len, &size) orelse return null;
        const copy = gpa.dupe(u8, d[0..size]) catch return null;
        c.resources.append(gpa, copy) catch {
            gpa.free(copy);
            return null;
        };
        return copy;
    }

    fn sizeCb(ptr: *anyopaque, url: []const u8) ?lib.text.ImageSize {
        const c: *CView = @ptrCast(@alignCast(ptr));
        const s = c.imageSize orelse return null;
        var w: f32 = 0;
        var h: f32 = 0;
        if (s(c.user, url.ptr, url.len, &w, &h) != 0) return null;
        return .{ .width = w, .height = h };
    }

    fn node(c: *CView, id: u32) ?*Node {
        if (id == 0) return null;
        if (c.nodes.get(id)) |n| return n;
        // (Not seen yet: the document's nodes are indexed.)
        const root = c.view.doc.root();
        var it: ?*Node = root;
        while (it) |n| : (it = n.nextInTree(root)) c.nodes.put(gpa, n.id, n) catch return findInTree(root, id);
        return c.nodes.get(id);
    }

    /// node() without the index (for when the index can't grow).
    fn findInTree(root: *Node, id: u32) ?*Node {
        var it: ?*Node = root;
        while (it) |n| : (it = n.nextInTree(root)) if (n.id == id) return n;
        return null;
    }

    fn element(c: *CView, id: u32) ?*Node {
        const n = c.node(id) orelse return null;
        return if (n.isElement()) n else null;
    }

    fn idOf(c: *CView, n: ?*Node) u32 {
        const x = n orelse return 0;
        // Left out of the index when it can't grow: node() walks the tree.
        c.nodes.put(gpa, x.id, x) catch return x.id;
        return x.id;
    }
};

export fn limn_view_create(fonts: *Fonts, html: ?[*]const u8, html_len: usize, options: *const ViewOptions) ?*CView {
    const c = gpa.create(CView) catch return null;
    // zlinter-disable-next-line no_undefined - assigned by View.initHtml below; the callbacks it makes into `c` read every field but `view`
    c.* = .{ .view = undefined, .fonts = fonts, .load = options.load, .imageSize = options.image_size, .user = options.user, .base_url = gpa.dupe(u8, str(options.base_url, options.base_url_len)) catch {
        gpa.destroy(c);
        return null;
    } };
    c.view = View.initHtml(gpa, str(html, html_len), .{
        .width = options.width,
        .height = options.height,
        .device_pixel_ratio = if (options.device_pixel_ratio > 0) options.device_pixel_ratio else 1,
        .text = fonts.engine.backend(),
        .images = .{ .ptr = c, .naturalSize = CView.sizeCb },
        .loader = .{ .ptr = c, .load = CView.loadCb },
        .base_url = c.base_url,
        .prefers_dark = options.prefers_dark != 0,
    }) catch {
        gpa.free(c.base_url);
        gpa.destroy(c);
        return null;
    };
    return c;
}

export fn limn_view_destroy(cv: ?*CView) void {
    const c = cv orelse return;
    c.view.deinit();
    for (c.resources.items) |r| gpa.free(r);
    c.resources.deinit(gpa);
    c.nodes.deinit(gpa);
    c.out.deinit(gpa);
    c.damage.deinit(gpa);
    c.list_bytes.deinit(gpa);
    c.scratch.deinit(gpa);
    gpa.free(c.base_url);
    gpa.destroy(c);
}

export fn limn_view_resize(c: *CView, width: f32, height: f32) c_int {
    c.view.resize(width, height, c.view.device_pixel_ratio);
    return 0;
}

export fn limn_view_set_time(c: *CView, seconds: f64) void {
    c.view.setTime(seconds);
}

export fn limn_view_animating(c: *CView) c_int {
    return @intFromBool(c.view.animating());
}

// ----------------------------------------------------------------------
// Input

pub const Pointer = extern struct { id: u32, pointer_type: u8, button: u8, mods: u8, click_count: u8, x: f32, y: f32, time: f64 };

fn mods(m: u8) In.Modifiers {
    return .{ .shift = m & 1 != 0, .ctrl = m & 2 != 0, .alt = m & 4 != 0, .meta = m & 8 != 0 };
}

fn pointer(p: *const Pointer) In.Pointer {
    return .{
        .id = if (p.id == 0) 1 else p.id,
        .kind = switch (p.pointer_type) {
            1 => .pen,
            2 => .touch,
            else => .mouse,
        },
        .x = p.x,
        .y = p.y,
        .button = std.enums.fromInt(In.Button, p.button) orelse .left,
        .mods = mods(p.mods),
        .click_count = if (p.click_count == 0) null else p.click_count,
        .time = p.time,
    };
}

fn run(c: *CView, in: In.Input) c_int {
    c.view.input(in) catch return e_failed;
    return 0;
}

export fn limn_pointer_down(c: *CView, p: *const Pointer) c_int {
    return run(c, .{ .pointer_down = pointer(p) });
}
export fn limn_pointer_move(c: *CView, p: *const Pointer) c_int {
    return run(c, .{ .pointer_move = pointer(p) });
}
export fn limn_pointer_up(c: *CView, p: *const Pointer) c_int {
    return run(c, .{ .pointer_up = pointer(p) });
}
export fn limn_pointer_leave(c: *CView) c_int {
    return run(c, .{ .pointer_leave = 1 });
}
export fn limn_key_down(c: *CView, key: ?[*]const u8, key_len: usize, code: ?[*]const u8, code_len: usize, m: u8, repeat: c_int) c_int {
    return run(c, .{ .key_down = .{ .key = str(key, key_len), .code = str(code, code_len), .mods = mods(m), .repeat = repeat != 0 } });
}
export fn limn_key_up(c: *CView, key: ?[*]const u8, key_len: usize, code: ?[*]const u8, code_len: usize, m: u8) c_int {
    return run(c, .{ .key_up = .{ .key = str(key, key_len), .code = str(code, code_len), .mods = mods(m) } });
}
export fn limn_text_input(c: *CView, text: ?[*]const u8, len: usize) c_int {
    return run(c, .{ .text = str(text, len) });
}
export fn limn_paste(c: *CView, text: ?[*]const u8, len: usize) c_int {
    return run(c, .{ .paste = str(text, len) });
}
export fn limn_replace_text(c: *CView, start: u32, end: u32, text: ?[*]const u8, len: usize, selection_start: u32, selection_end: u32) c_int {
    return run(c, .{ .replace_text = .{ .start = start, .end = end, .text = str(text, len), .selection_start = selection_start, .selection_end = selection_end } });
}

pub const TextInputState = extern struct {
    field: u32,
    value: LimnStr,
    selection_start: u32,
    selection_end: u32,
};

export fn limn_text_input_state(c: *CView, out: *TextInputState) c_int {
    const st = c.view.textInputState() orelse return 0;
    out.* = .{ .field = c.idOf(st.field), .value = LimnStr.of(st.value), .selection_start = st.selection_start, .selection_end = st.selection_end };
    return 1;
}

const TextReplacement = extern struct {
    start: u32,
    end: u32,
    text: LimnStr,
};

export fn limn_text_replacement(old: ?[*]const u8, old_len: usize, caret: u32, new: ?[*]const u8, new_len: usize) TextReplacement {
    const r = In.ReplaceText.between(str(old, old_len), caret, str(new, new_len), 0, 0);
    return .{ .start = r.start, .end = r.end, .text = LimnStr.of(r.text) };
}
export fn limn_wheel(c: *CView, x: f32, y: f32, dx: f32, dy: f32, mode: u8, m: u8) c_int {
    return run(c, .{ .wheel = .{ .x = x, .y = y, .dx = dx, .dy = dy, .mode = switch (mode) {
        1 => .line,
        2 => .page,
        else => .pixel,
    }, .mods = mods(m) } });
}

// ----------------------------------------------------------------------
// Frames

pub const Frame = extern struct {
    kind: c_int,
    full: c_int,
    damage_count: u32,
    damage: ?[*]const f32,
    data: ?[*]const u8,
    size: usize,
};

export fn limn_frame(c: *CView, out: *Frame) c_int {
    const f = c.view.frame() catch return e_failed;
    c.out.clearRetainingCapacity();
    c.damage.clearRetainingCapacity();
    var kind: c_int = 0;
    if (f.full or f.rewritten or (f.damage.len > 0 and f.replaced.len == 0)) {
        kind = 1;
        lib.wire.encodeList(&c.out, gpa, f.list) catch return e_failed;
    } else if (f.replaced.len > 0) {
        kind = 2;
        var parts = gpa.alloc(lib.wire.Part, f.replaced.len) catch return e_failed;
        defer gpa.free(parts);
        for (f.replaced, 0..) |r, i| parts[i] = .{ .old_start = r.old_start, .old_end = r.old_end, .commands = f.list.commands[r.new_start..r.new_end] };
        lib.wire.encodePatch(&c.out, gpa, parts) catch return e_failed;
    }
    if (!f.full) for (f.damage) |d| c.damage.appendSlice(gpa, &.{ d.x, d.y, d.w, d.h }) catch return e_failed;
    out.* = .{ .kind = kind, .full = @intFromBool(f.full), .damage_count = @intCast(c.damage.items.len / 4), .damage = c.damage.items.ptr, .data = c.out.items.ptr, .size = c.out.items.len };
    return 0;
}

export fn limn_display_list(c: *CView, data: *?[*]const u8, size: *usize) c_int {
    c.view.flush() catch return e_failed;
    const l = c.view.displayList() orelse return e_failed;
    c.list_bytes.clearRetainingCapacity();
    lib.wire.encodeList(&c.list_bytes, gpa, l) catch return e_failed;
    data.* = c.list_bytes.items.ptr;
    size.* = c.list_bytes.items.len;
    return 0;
}

const schema_text = blk: {
    @setEvalBranchQuota(10_000_000);
    break :blk std.fmt.comptimePrint("{{\"version\": {d}, \"hash\": {d}, \"root\": \"Command\", \"types\": {{\n  {s}\n}}}}\n", .{ lib.wire.version, lib.wire.schema_hash, lib.wire.schema_types });
};

export fn limn_display_list_schema() LimnStr {
    return LimnStr.of(schema_text);
}

// ----------------------------------------------------------------------
// Events

const CEvent = extern struct {
    type: u32,
    target: u32,
    related: u32,
    pointer_id: u32,
    pointer_type: u8,
    button: i8,
    buttons: u8,
    mods: u8,
    x: f32,
    y: f32,
    detail: u32,
    delta_x: f32,
    delta_y: f32,
    input_type: u32,
    repeat: u8,
    prevented: u8,
    has_data: u8,
    reserved: u8,
    key: LimnStr,
    code: LimnStr,
    data: LimnStr,
    value: LimnStr,
};

export fn limn_event_count(c: *CView) u32 {
    return @intCast(c.view.events().len);
}

export fn limn_event(c: *CView, index: u32, out: *CEvent) c_int {
    const evs = c.view.events();
    if (index >= evs.len) return e_failed;
    const e = evs[index];
    const m: u8 = @bitCast(e.mods);
    out.* = .{
        .type = @intFromEnum(e.type),
        .target = c.idOf(e.target),
        .related = c.idOf(e.related),
        .pointer_id = e.pointer_id,
        .pointer_type = @intFromEnum(e.pointer_type),
        .button = e.button,
        .buttons = e.buttons,
        .mods = m & 0x0F,
        .x = e.x,
        .y = e.y,
        .detail = e.detail,
        .delta_x = e.delta_x,
        .delta_y = e.delta_y,
        .input_type = @intFromEnum(e.input_type),
        .repeat = @intFromBool(e.repeat),
        .prevented = @intFromBool(e.prevented),
        .has_data = @intFromBool(e.data != null),
        .reserved = 0,
        .key = LimnStr.of(e.key),
        .code = LimnStr.of(e.code),
        .data = LimnStr.of(e.data orelse ""),
        .value = LimnStr.of(e.value),
    };
    return 0;
}

export fn limn_events_clear(c: *CView) void {
    c.view.clearEvents();
}

export fn limn_event_type_name(t: u32) LimnStr {
    const info = @typeInfo(EventType).@"enum";
    inline for (info.fields) |f| if (f.value == t) return LimnStr.of(f.name);
    return .{};
}

export fn limn_input_type_name(t: u32) LimnStr {
    const info = @typeInfo(InputType).@"enum";
    inline for (info.fields) |f| if (f.value == t) return LimnStr.of(f.name);
    return .{};
}

// ----------------------------------------------------------------------
// The document

fn status(r: anyerror!void) c_int {
    r catch |err| return switch (err) {
        error.NotADialog, error.NotAPopover => e_wrong_kind,
        else => e_failed,
    };
    return 0;
}

export fn limn_document_element(c: *CView) u32 {
    return c.idOf(c.view.doc.documentElement());
}
export fn limn_element_by_id(c: *CView, id: ?[*]const u8, len: usize) u32 {
    return c.idOf(c.view.elementById(str(id, len)));
}
export fn limn_parent(c: *CView, n: u32) u32 {
    const x = c.node(n) orelse return 0;
    return c.idOf(x.parent);
}
export fn limn_first_child(c: *CView, n: u32) u32 {
    const x = c.node(n) orelse return 0;
    return c.idOf(x.first_child);
}
export fn limn_next_sibling(c: *CView, n: u32) u32 {
    const x = c.node(n) orelse return 0;
    return c.idOf(x.next_sibling);
}
export fn limn_tag_name(c: *CView, n: u32) LimnStr {
    const x = c.element(n) orelse return .{};
    return LimnStr.of(x.asElement().?.local_name);
}
export fn limn_get_attribute(c: *CView, n: u32, name: ?[*]const u8, name_len: usize, out: *LimnStr) c_int {
    const x = c.element(n) orelse return e_no_node;
    const v = x.asElement().?.getAttribute(str(name, name_len)) orelse {
        out.* = .{};
        return 1;
    };
    out.* = LimnStr.of(v);
    return 0;
}
export fn limn_set_attribute(c: *CView, n: u32, name: ?[*]const u8, name_len: usize, value: ?[*]const u8, value_len: usize) c_int {
    const x = c.element(n) orelse return e_no_node;
    return status(c.view.setAttribute(x, str(name, name_len), str(value, value_len)));
}
export fn limn_remove_attribute(c: *CView, n: u32, name: ?[*]const u8, name_len: usize) c_int {
    const x = c.element(n) orelse return e_no_node;
    return status(c.view.removeAttribute(x, str(name, name_len)));
}
export fn limn_set_text_content(c: *CView, n: u32, text: ?[*]const u8, len: usize) c_int {
    const x = c.element(n) orelse return e_no_node;
    return status(c.view.setTextContent(x, str(text, len)));
}
export fn limn_create_element(c: *CView, tag: ?[*]const u8, len: usize) u32 {
    const x = c.view.createElement(str(tag, len)) catch return 0;
    return c.idOf(x);
}
export fn limn_create_text(c: *CView, text: ?[*]const u8, len: usize) u32 {
    const x = c.view.createText(str(text, len)) catch return 0;
    return c.idOf(x);
}
export fn limn_insert_before(c: *CView, parent: u32, child: u32, ref: u32) c_int {
    const p = c.node(parent) orelse return e_no_node;
    const ch = c.node(child) orelse return e_no_node;
    const r = if (ref == 0) null else (c.node(ref) orelse return e_no_node);
    return status(c.view.insertBefore(p, ch, r));
}
export fn limn_remove(c: *CView, n: u32) c_int {
    const x = c.node(n) orelse return e_no_node;
    return status(c.view.remove(x));
}

export fn limn_get_value(c: *CView, n: u32, out: *LimnStr) c_int {
    const x = c.element(n) orelse return e_no_node;
    out.* = LimnStr.of(c.view.controlValue(x));
    return 0;
}
export fn limn_set_value(c: *CView, n: u32, value: ?[*]const u8, len: usize) c_int {
    const x = c.element(n) orelse return e_no_node;
    return status(c.view.setControlValue(x, str(value, len)));
}
export fn limn_set_checked(c: *CView, n: u32, checked: c_int) c_int {
    const x = c.element(n) orelse return e_no_node;
    return status(c.view.setChecked(x, checked != 0));
}
export fn limn_is_checked(c: *CView, n: u32) c_int {
    const x = c.element(n) orelse return e_no_node;
    return @intFromBool(x.asElement().?.isChecked());
}

export fn limn_select_option(c: *CView, sel: u32, opt: u32) c_int {
    const s = c.element(sel) orelse return e_no_node;
    const o = c.element(opt) orelse return e_no_node;
    c.view.selectOption(s, o) catch |err| return if (err == error.WrongKind) e_wrong_kind else e_failed;
    return 0;
}

export fn limn_focused(c: *CView) u32 {
    return c.idOf(c.view.focused());
}
export fn limn_focus(c: *CView, n: u32) c_int {
    const x = if (n == 0) null else (c.element(n) orelse return e_no_node);
    const ok = c.view.focusElement(x) catch return e_failed;
    return if (ok) 0 else e_wrong_kind;
}
export fn limn_click(c: *CView, n: u32) c_int {
    const x = c.element(n) orelse return e_no_node;
    return status(c.view.click(x));
}

fn bind(c: *CView, key: ?[*]const u8, key_len: usize, value: lib.bind.Value) c_int {
    const n = c.view.setBinding(str(key, key_len), value) catch return e_failed;
    return @intCast(n);
}
export fn limn_bind_text(c: *CView, key: ?[*]const u8, key_len: usize, value: ?[*]const u8, len: usize) c_int {
    return bind(c, key, key_len, .{ .text = str(value, len) });
}
export fn limn_bind_bool(c: *CView, key: ?[*]const u8, key_len: usize, value: c_int) c_int {
    return bind(c, key, key_len, .{ .boolean = value != 0 });
}
export fn limn_bind_number(c: *CView, key: ?[*]const u8, key_len: usize, value: f64) c_int {
    return bind(c, key, key_len, .{ .number = value });
}

export fn limn_show_modal(c: *CView, n: u32) c_int {
    const x = c.element(n) orelse return e_no_node;
    return status(c.view.showModal(x));
}
export fn limn_show_dialog(c: *CView, n: u32) c_int {
    const x = c.element(n) orelse return e_no_node;
    return status(c.view.showDialog(x));
}
export fn limn_close_dialog(c: *CView, n: u32, rv: ?[*]const u8, len: usize) c_int {
    const x = c.element(n) orelse return e_no_node;
    return status(c.view.closeDialog(x, if (rv == null) null else str(rv, len)));
}
export fn limn_show_popover(c: *CView, n: u32) c_int {
    const x = c.element(n) orelse return e_no_node;
    return status(c.view.showPopover(x));
}
export fn limn_hide_popover(c: *CView, n: u32) c_int {
    const x = c.element(n) orelse return e_no_node;
    return status(c.view.hidePopover(x));
}
export fn limn_toggle_popover(c: *CView, n: u32) c_int {
    const x = c.element(n) orelse return e_no_node;
    return status(c.view.togglePopover(x));
}

export fn limn_scroll_to(c: *CView, n: u32, x: f32, y: f32) c_int {
    const el = if (n == 0) null else (c.element(n) orelse return e_no_node);
    return status(c.view.scrollTo(el, x, y));
}
export fn limn_scroll_offset(c: *CView, n: u32, x: *f32, y: *f32) c_int {
    const el = if (n == 0) null else (c.element(n) orelse return e_no_node);
    const o = c.view.scrollOffset(el);
    x.* = o[0];
    y.* = o[1];
    return 0;
}

export fn limn_hit_test(c: *CView, x: f32, y: f32, cursor: ?*u32) u32 {
    c.view.flush() catch return 0;
    const h = c.view.hitTest(x, y) orelse return 0;
    if (cursor) |cp| cp.* = @intFromEnum(h.cursor);
    return c.idOf(h.element);
}

export fn limn_cursor_name(cursor: u32) LimnStr {
    const C = lib.css.values.CursorKeyword;
    inline for (@typeInfo(C).@"enum".fields) |f| if (f.value == cursor) return LimnStr.of(f.name);
    return .{};
}
