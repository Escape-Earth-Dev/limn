const std = @import("std");
const rules = @import("house_rules");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    // Every file is read first: HR011 and HR012 need them all at once.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var files: std.ArrayList(rules.Source) = .empty;
    defer files.deinit(gpa);
    for (args[1..]) |root| {
        var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| {
            std.debug.print("house_rules: cannot open {s}: {t}\n", .{ root, err });
            return 2;
        };
        defer dir.close(io);
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        entries: while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue :entries;
            try files.append(gpa, .{
                .path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, entry.path }),
                .text = try dir.readFileAlloc(io, entry.path, arena, .limited(8 << 20)),
                .area = rules.Area.of(root),
            });
        }
    }

    var total: usize = 0;
    var findings: std.ArrayList(rules.Finding) = .empty;
    defer findings.deinit(gpa);
    for (files.items) |f| {
        findings.clearRetainingCapacity();
        try rules.check(gpa, f.text, f.area, &findings);
        try rules.checkPlatformImports(gpa, f.path, f.text, &findings);
        for (findings.items) |finding| report(f.path, finding);
        total += findings.items.len;
    }
    var located: std.ArrayList(rules.Located) = .empty;
    defer located.deinit(gpa);
    try rules.checkUnusedPub(gpa, files.items, &located);
    for (located.items) |l| report(l.path, l.finding);
    total += located.items.len;

    if (total > 0) {
        std.debug.print("house_rules: {d} finding(s). See docs/linting.md.\n", .{total});
        return 1;
    }
    return 0;
}

fn report(path: []const u8, f: rules.Finding) void {
    std.debug.print("{s}:{d}: {s}: {s}\n", .{ path, f.line, f.rule, f.message });
}
