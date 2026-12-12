//! JSON dumps of computed styles and geometry, in the same shape as
//! tools/capture.mjs records from the browser.

const std = @import("std");
const lib = @import("limn");
const Node = lib.dom.Node;

const W = *std.Io.Writer;

/// The properties compared by the reference tests (getComputedStyle names);
/// tools/capture.mjs reads the same list.
const style_props_text = @embedFile("style-props.txt");

fn styleProps(a: std.mem.Allocator) ![]const lib.css.properties.Id {
    var list: std.ArrayList(lib.css.properties.Id) = .empty;
    errdefer list.deinit(a);
    var it = std.mem.tokenizeAny(u8, style_props_text, "\r\n");
    while (it.next()) |name| {
        const id = lib.css.properties.fromName(name) orelse return error.UnknownProperty;
        try list.append(a, id);
    }
    return list.items;
}

/// Resolved-value information for an element from its layout box.
fn resolvedFor(n: *Node, res: ?*const lib.layout.LayoutResult, st: *const lib.style.Styles) lib.style.serialize.Resolved {
    var r: lib.style.serialize.Resolved = .{};
    if (n.parent) |p| if (st.get(p)) |ps| {
        // Only in-flow children with a box are flex/grid items.
        const own = st.get(n);
        const out_of_flow = if (own) |os| os.display == .none or os.position == .absolute or os.position == .fixed else false;
        r.flex_or_grid_item = (ps.display.isFlex() or ps.display.isGrid()) and !out_of_flow;
    };
    const result = res orelse return r;
    const b = result.boxes.get(n) orelse return r;
    r.rendered = true;
    const toPx = lib.layout.unit.toPx;
    r.width = toPx(b.width);
    r.height = toPx(b.height);
    switch (b.kind) {
        .inline_box, .text, .line_break, .word_break, .marker => {},
        else => {
            r.has_box = true;
            r.grid_columns = b.ext().grid_cols;
            r.grid_rows = b.ext().grid_rows;
            r.grid_column_names = b.ext().grid_col_names;
            r.grid_row_names = b.ext().grid_row_names;
            r.margin = .{ toPx(b.margin.top), toPx(b.margin.right), toPx(b.margin.bottom), toPx(b.margin.left) };
            r.padding = .{ toPx(b.padding.top), toPx(b.padding.right), toPx(b.padding.bottom), toPx(b.padding.left) };
        },
    }
    // Inside a vertical writing mode root the box is laid out in the
    // rotated space: report physical sizes and sides.
    var anc = b.parent;
    while (anc) |x| : (anc = x.parent) {
        if (x.wm_root == .horizontal_tb) continue;
        const map: [4]usize = switch (x.wm_root) {
            .vertical_rl, .sideways_rl => .{ 1, 2, 3, 0 },
            .vertical_lr => .{ 3, 2, 1, 0 },
            else => .{ 3, 0, 1, 2 },
        };
        std.mem.swap(f32, &r.width, &r.height);
        var m: [4]f32 = @splat(0);
        var p: [4]f32 = @splat(0);
        for (0..4) |k| {
            m[map[k]] = r.margin[k];
            p[map[k]] = r.padding[k];
        }
        r.margin = m;
        r.padding = p;
        break;
    }
    return r;
}

/// Computed styles of every element, deduplicated:
///   {"props":[...], "styles":[[values...], ...], "elements":[[tag, style index], ...]}
pub fn styles(w: W, gpa: std.mem.Allocator, doc: *lib.Document, st: *const lib.style.Styles, res: ?*const lib.layout.LayoutResult) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ids = try styleProps(a);
    var rows: std.ArrayList([]const u8) = .empty;
    errdefer rows.deinit(a);
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    errdefer index.deinit(a);
    const Elem = struct { tag: []const u8, style: usize };
    var elements: std.ArrayList(Elem) = .empty;
    errdefer elements.deinit(a);
    if (doc.documentElement()) |root| {
        var it: ?*Node = root;
        while (it) |n| : (it = n.nextInTree(root)) {
            const e = n.asElement() orelse continue;
            var aw: std.Io.Writer.Allocating = .init(a);
            const rw = &aw.writer;
            try rw.writeByte('[');
            const s_opt = if (inFlatTree(n)) st.get(n) else null;
            const r = resolvedFor(n, res, st);
            for (ids, 0..) |id, i| {
                if (i > 0) try rw.writeByte(',');
                if (s_opt) |s| {
                    var vw: std.Io.Writer.Allocating = .init(a);
                    try lib.style.serialize.write(&vw.writer, s, id, r);
                    try jsonString(rw, vw.written());
                } else try rw.writeAll("\"\"");
            }
            try rw.writeByte(']');
            const row = aw.written();
            const gop = try index.getOrPut(a, row);
            if (!gop.found_existing) {
                gop.value_ptr.* = rows.items.len;
                try rows.append(a, row);
            }
            try elements.append(a, .{ .tag = e.local_name, .style = gop.value_ptr.* });
        }
    }
    try w.writeAll("{\"props\":[");
    for (ids, 0..) |id, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("\"{s}\"", .{lib.css.properties.name(id)});
    }
    try w.writeAll("],\"styles\":[");
    for (rows.items, 0..) |row, i| {
        if (i > 0) try w.writeAll(",\n");
        try w.writeAll(row);
    }
    try w.writeAll("],\"elements\":[");
    for (elements.items, 0..) |el, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("[\"{s}\",{d}]", .{ el.tag, el.style });
    }
    try w.writeAll("]}\n");
}

fn jsonString(w: W, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |ch| switch (ch) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        0...9, 11...31 => try w.print("\\u{x:0>4}", .{ch}),
        else => try w.writeByte(ch),
    };
    try w.writeByte('"');
}

fn num(w: W, lu: i64) !void {
    const val = @as(f64, @floatFromInt(lu)) / 64.0;
    const r = @round(val * 1000) / 1000;
    if (r == @round(r)) return w.print("{d}", .{@as(i64, @intFromFloat(r))});
    try w.print("{d}", .{r});
}

fn rect(w: W, r: lib.layout.Rect) !void {
    try w.writeByte('[');
    try num(w, r.x);
    try w.writeByte(',');
    try num(w, r.y);
    try w.writeByte(',');
    try num(w, r.w);
    try w.writeByte(',');
    try num(w, r.h);
    try w.writeByte(']');
}

pub fn geometry(w: W, gpa: std.mem.Allocator, doc: *lib.Document, res: *const lib.layout.LayoutResult, vw: f32, vh: f32) !void {
    try w.print("{{\"viewport\":[{d},{d}],\"size\":[{d},", .{ vw, vh, vw });
    try num(w, res.document_height);
    try w.writeAll("],\"nodes\":[");
    var first = true;
    if (doc.documentElement()) |root| try geoWalk(w, gpa, root, res, &first, 0);
    try w.writeAll("]}\n");
}

fn geoWalk(w: W, gpa: std.mem.Allocator, n: *Node, res: *const lib.layout.LayoutResult, first: *bool, depth: u32) !void {
    switch (n.data) {
        .element => |*e| {
            if (!first.*) try w.writeByte(',');
            first.* = false;
            var rects: std.ArrayList(lib.layout.Rect) = .empty;
            defer rects.deinit(gpa);
            try lib.layout.geometry.elementRects(res, n, &rects, gpa);
            try w.print("{{\"k\":\"e\",\"tag\":\"{s}\",\"d\":{d},\"r\":[", .{ e.local_name, depth });
            for (rects.items, 0..) |r, i| {
                if (i > 0) try w.writeByte(',');
                try rect(w, r);
            }
            try w.writeAll("]}");
            var c = n.first_child;
            while (c) |ch| : (c = ch.next_sibling) try geoWalk(w, gpa, ch, res, first, depth + 1);
        },
        .text => {
            if (!first.*) try w.writeByte(',');
            first.* = false;
            var frags: std.ArrayList(lib.layout.geometry.TextFragment) = .empty;
            defer frags.deinit(gpa);
            try lib.layout.geometry.textFragments(res, n, &frags, gpa);
            try w.print("{{\"k\":\"t\",\"d\":{d},\"f\":[", .{depth});
            for (frags.items, 0..) |f, i| {
                if (i > 0) try w.writeByte(',');
                try w.print("[{d},{d},", .{ f.start, f.end });
                try num(w, f.rect.x);
                try w.writeByte(',');
                try num(w, f.rect.y);
                try w.writeByte(',');
                try num(w, f.rect.w);
                try w.writeByte(',');
                try num(w, f.rect.h);
                try w.writeByte(']');
            }
            try w.writeAll("]}");
        },
        else => {},
    }
}

fn inFlatTree(n: *Node) bool {
    var p = n.parent;
    while (p) |pn| : (p = pn.parent) {
        const e = pn.asElement() orelse continue;
        if (e.tag == .video or e.tag == .audio or e.tag == .geolocation) return false;
    }
    return true;
}
