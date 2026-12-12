//! Tree dumps in the html5lib-tests format, used to compare our DOM with
//! reference parsers (html5lib tests and the browser).

const std = @import("std");
const dom = @import("../dom.zig");
const Node = dom.Node;

/// Writes the children of `root` (a document or fragment node) in the
/// html5lib "#document" format.
pub fn dumpTree(w: *std.Io.Writer, root: *Node) !void {
    var c = root.first_child;
    while (c) |n| : (c = n.next_sibling) try dumpNode(w, n, 0);
}

fn indent(w: *std.Io.Writer, depth: usize) !void {
    try w.writeAll("| ");
    for (0..depth) |_| try w.writeAll("  ");
}

fn dumpNode(w: *std.Io.Writer, n: *Node, depth: usize) !void {
    switch (n.data) {
        .doctype => |d| {
            try indent(w, depth);
            if (d.public_id.len > 0 or d.system_id.len > 0) {
                try w.print("<!DOCTYPE {s} \"{s}\" \"{s}\">\n", .{ d.name, d.public_id, d.system_id });
            } else {
                try w.print("<!DOCTYPE {s}>\n", .{d.name});
            }
        },
        .text => |t| {
            try indent(w, depth);
            try w.print("\"{s}\"\n", .{t.items});
        },
        .comment => |c| {
            try indent(w, depth);
            try w.print("<!-- {s} -->\n", .{c});
        },
        .processing_instruction => |pi| {
            try indent(w, depth);
            try w.print("<?{s} {s}>\n", .{ pi.target, pi.data });
        },
        .element => |*e| {
            try indent(w, depth);
            switch (e.namespace) {
                .html => try w.print("<{s}>\n", .{e.local_name}),
                .svg => try w.print("<svg {s}>\n", .{e.local_name}),
                .mathml => try w.print("<math {s}>\n", .{e.local_name}),
            }
            // Attributes sorted by their displayed name.
            var buf: [64]usize = undefined;
            const count = @min(e.attributes.items.len, buf.len);
            for (0..count) |i| buf[i] = i;
            const Ctx = struct {
                attrs: []const dom.Attribute,
                fn displayName(a: dom.Attribute, out: *[128]u8) []const u8 {
                    const prefix: []const u8 = switch (a.namespace) {
                        .none => "",
                        .xlink => "xlink ",
                        .xml => "xml ",
                        .xmlns => "xmlns ",
                    };
                    return std.fmt.bufPrint(out, "{s}{s}", .{ prefix, a.name }) catch a.name;
                }
                fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                    var a_buf: [128]u8 = undefined;
                    var b_buf: [128]u8 = undefined;
                    return std.mem.lessThan(u8, displayName(ctx.attrs[a], &a_buf), displayName(ctx.attrs[b], &b_buf));
                }
            };
            std.mem.sort(usize, buf[0..count], Ctx{ .attrs = e.attributes.items }, Ctx.lessThan);
            for (buf[0..count]) |i| {
                const a = e.attributes.items[i];
                var name_buf: [128]u8 = undefined;
                try indent(w, depth + 1);
                try w.print("{s}=\"{s}\"\n", .{ Ctx.displayName(a, &name_buf), a.value });
            }
            if (e.template_contents) |tc| {
                try indent(w, depth + 1);
                try w.writeAll("content\n");
                var c = tc.first_child;
                while (c) |ch| : (c = ch.next_sibling) try dumpNode(w, ch, depth + 2);
            }
            var c = n.first_child;
            while (c) |ch| : (c = ch.next_sibling) try dumpNode(w, ch, depth + 1);
        },
        .document, .document_fragment => {},
    }
}
