//! Runs the html5lib-tests tree-construction suite against our parser.
//!
//! Usage: html5lib-runner [-v] [file-filter]

const std = @import("std");
const lib = @import("limn");

const tests_dir = "tests/html5lib-tests/tree-construction";

const Test = struct {
    data: []const u8,
    fragment_context: ?[]const u8 = null,
    script_on: bool = false,
    expected: []const u8,
    line: usize,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var verbose = false;
    var filter: ?[]const u8 = null;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "-v")) verbose = true else filter = a;
    }

    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_writer.interface;

    var dir = try std.Io.Dir.cwd().openDir(io, tests_dir, .{ .iterate = true });
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(arena);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".dat")) continue;
        if (filter) |f| if (std.mem.find(u8, entry.name, f) == null) continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);

    var total_pass: usize = 0;
    var total_fail: usize = 0;
    for (names.items) |name| {
        const content = try dir.readFileAlloc(io, name, arena, .unlimited);
        const tests = try parseDat(arena, content);
        var pass: usize = 0;
        var fail: usize = 0;
        for (tests) |t| {
            const actual = try runTest(gpa, t);
            defer gpa.free(actual);
            if (std.mem.eql(u8, actual, t.expected)) {
                pass += 1;
            } else {
                fail += 1;
                if (verbose) {
                    try out.print("FAIL {s}:{d}\n#data\n{s}\n", .{ name, t.line, t.data });
                    if (t.fragment_context) |ctx| try out.print("#context {s}\n", .{ctx});
                    try out.print("#expected\n{s}#actual\n{s}\n", .{ t.expected, actual });
                }
            }
        }
        try out.print("{s:<45} {d:>4} passed {d:>4} failed\n", .{ name, pass, fail });
        total_pass += pass;
        total_fail += fail;
    }
    try out.print("\nTOTAL: {d} passed, {d} failed\n", .{ total_pass, total_fail });
    try out.flush();
    if (total_fail > 0) std.process.exit(1);
}

fn runTest(gpa: std.mem.Allocator, t: Test) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(gpa);
    errdefer w.deinit();
    // These tests predate processing instructions in HTML.
    const opts: lib.html.parser.Options = .{ .processing_instructions = false, .scripting = t.script_on };
    if (t.fragment_context) |ctx| {
        var ns: lib.dom.Namespace = .html;
        var name = ctx;
        if (std.mem.startsWith(u8, ctx, "svg ")) {
            ns = .svg;
            name = ctx[4..];
        } else if (std.mem.startsWith(u8, ctx, "math ")) {
            ns = .mathml;
            name = ctx[5..];
        }
        const r = try lib.html.parseFragment(gpa, t.data, .{ .tag_name = name, .namespace = ns }, opts);
        defer r.document.destroy();
        try lib.html.serialize.dumpTree(&w.writer, r.fragment);
    } else {
        const doc = try lib.html.parse(gpa, t.data, opts);
        defer doc.destroy();
        try lib.html.serialize.dumpTree(&w.writer, doc.root());
    }
    return w.toOwnedSlice();
}

fn parseDat(arena: std.mem.Allocator, content: []const u8) ![]Test {
    var tests: std.ArrayList(Test) = .empty;
    errdefer tests.deinit(arena);
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(arena);
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |l| try lines.append(arena, l);

    var i: usize = 0;
    while (i < lines.items.len) {
        if (!std.mem.eql(u8, lines.items[i], "#data")) {
            i += 1;
            continue;
        }
        const start_line = i + 1;
        i += 1;
        var data: std.ArrayList(u8) = .empty;
        var first = true;
        while (i < lines.items.len and !isSection(lines.items[i])) : (i += 1) {
            if (!first) try data.append(arena, '\n');
            try data.appendSlice(arena, lines.items[i]);
            first = false;
        }
        var t: Test = .{ .data = data.items, .expected = "", .line = start_line };
        while (i < lines.items.len) {
            const l = lines.items[i];
            if (std.mem.eql(u8, l, "#document-fragment")) {
                t.fragment_context = std.mem.trim(u8, lines.items[i + 1], " ");
                i += 2;
            } else if (std.mem.eql(u8, l, "#script-on")) {
                t.script_on = true;
                i += 1;
            } else if (std.mem.eql(u8, l, "#document")) {
                i += 1;
                var exp: std.ArrayList(u8) = .empty;
                while (i < lines.items.len) : (i += 1) {
                    const dl = lines.items[i];
                    if (std.mem.eql(u8, dl, "#data")) break;
                    try exp.appendSlice(arena, dl);
                    try exp.append(arena, '\n');
                }
                // Trailing blank line(s) separate tests.
                var e = exp.items;
                while (std.mem.endsWith(u8, e, "\n\n")) e = e[0 .. e.len - 1];
                t.expected = e;
                break;
            } else {
                i += 1;
            }
        }
        try tests.append(arena, t);
    }
    return tests.items;
}

fn isSection(l: []const u8) bool {
    return std.mem.eql(u8, l, "#errors") or std.mem.eql(u8, l, "#new-errors") or
        std.mem.eql(u8, l, "#document-fragment") or std.mem.eql(u8, l, "#script-on") or
        std.mem.eql(u8, l, "#script-off") or std.mem.eql(u8, l, "#document");
}
