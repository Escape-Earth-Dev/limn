//! `limn bindings <page.html>`: the page's data bindings (src/bind.zig) as
//! JSON, for checking an application's model against a document:
//! {"bindings": [{"kind", "key", "negate", "class", "element"}...],
//!  "keys": [distinct keys...], "problems": [{"kind", "element", "message"}...]}.
//! Exits with status 1 when there are problems.

const std = @import("std");
const lib = @import("limn");
const Node = lib.dom.Node;

pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    if (args.len < 3) return error.Usage;
    const html = try std.Io.Dir.cwd().readFileAlloc(io, args[2], gpa, .limited(64 << 20));
    defer gpa.free(html);
    const doc = try lib.html.parse(gpa, html, .{});
    defer doc.destroy();
    var list = try lib.bind.scan(gpa, doc);
    defer list.deinit(gpa);
    var problems = try lib.bind.validate(gpa, list.items);
    defer problems.deinit(gpa);

    var out_buf: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    const w = &stdout.interface;
    try w.writeAll("{\"bindings\": [");
    for (list.items, 0..) |b, i| {
        if (i > 0) try w.writeAll(",");
        try w.print("\n {{\"kind\": \"{s}\", \"key\": ", .{@tagName(b.kind)});
        try std.json.Stringify.value(b.key, .{}, w);
        if (b.negate) try w.writeAll(", \"negate\": true");
        if (b.class.len > 0) {
            try w.writeAll(", \"class\": ");
            try std.json.Stringify.value(b.class, .{}, w);
        }
        try w.writeAll(", \"element\": ");
        try describe(w, b.element);
        try w.writeAll("}");
    }
    try w.writeAll("\n], \"keys\": [");
    var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    for (list.items) |b| if (b.key.len > 0) try seen.put(gpa, b.key, {});
    for (seen.keys(), 0..) |k, i| {
        if (i > 0) try w.writeAll(", ");
        try std.json.Stringify.value(k, .{}, w);
    }
    try w.writeAll("], \"problems\": [");
    for (problems.items, 0..) |p, i| {
        if (i > 0) try w.writeAll(",");
        try w.print("\n {{\"kind\": \"{s}\", \"element\": ", .{@tagName(p.kind)});
        try describe(w, p.element);
        try w.writeAll(", \"message\": ");
        try std.json.Stringify.value(p.message, .{}, w);
        try w.writeAll("}");
    }
    try w.writeAll("\n]}\n");
    try w.flush();
    if (problems.items.len > 0) std.process.exit(1);
}

/// "tag#id" (or the tag and its position among its siblings).
fn describe(w: *std.Io.Writer, n: *Node) !void {
    const e = n.asElement().?;
    var buf: [256]u8 = undefined;
    var fw: std.Io.Writer = .fixed(&buf);
    fw.print("{s}", .{e.local_name}) catch {};
    if (e.getAttribute("id")) |id| {
        fw.print("#{s}", .{id}) catch {};
    } else {
        var i: usize = 1;
        var s = n.prev_sibling;
        while (s) |x| : (s = x.prev_sibling) if (x.isElement()) {
            i += 1;
        };
        fw.print(":nth-child({d})", .{i}) catch {};
    }
    try std.json.Stringify.value(fw.buffered(), .{}, w);
}
