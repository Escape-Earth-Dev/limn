const std = @import("std");
const rules = @import("house_rules");

fn expectRules(area: rules.Area, source: []const u8, expected: []const []const u8) !void {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(rules.Finding) = .empty;
    defer out.deinit(gpa);
    try rules.check(gpa, source, area, &out);
    try std.testing.expectEqual(expected.len, out.items.len);
    for (expected, out.items) |r, f| try std.testing.expectEqualStrings(r, f.rule);
}

test "name discards need a reason" {
    try expectRules(.app, "fn f(x: u8) void {\n    _ = x;\n}\n", &.{"HR003"});
    try expectRules(.app, "fn f(x: u8) void {\n    _ = x; // house-rules: allow HR003 callback signature\n}\n", &.{});
    try expectRules(.app, "fn f() void {\n    _ = g();\n}\n", &.{});
}

test "suppressions must give a reason" {
    try expectRules(.app, "// zlinter-disable-next-line no_undefined\nvar x = 1;\n", &.{"HR008"});
    try expectRules(.app, "// zlinter-disable-next-line no_undefined - filled below\nvar x = 1;\n", &.{});
}

test "tests without assertions" {
    try expectRules(.tests, "test \"x\" {\n    const a = 1 + 1;\n}\n", &.{"HR006"});
    try expectRules(.tests, "test \"x\" {\n    try std.testing.expect(true);\n}\n", &.{});
    try expectRules(.tests, "test {\n    _ = @import(\"a.zig\");\n}\n", &.{});
}

test "tests belong in tests/" {
    try expectRules(.app, "test \"x\" {\n    try std.testing.expect(true);\n}\n", &.{"HR010"});
    try expectRules(.tool, "test {\n    _ = @import(\"a.zig\");\n}\n", &.{"HR010"});
}

fn expectUnusedPub(files: []const rules.Source, expected: []const struct { []const u8, usize, []const u8 }) !void {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(rules.Located) = .empty;
    defer out.deinit(gpa);
    try rules.checkUnusedPub(gpa, files, &out);
    try std.testing.expectEqual(expected.len, out.items.len);
    for (expected, out.items) |e, l| {
        try std.testing.expectEqualStrings(e[0], l.path);
        try std.testing.expectEqual(e[1], l.finding.line);
        try std.testing.expectEqualStrings(e[2], l.finding.rule);
    }
}

test "a pub declaration no other file names is flagged" {
    const lib: rules.Source = .{ .path = "lib.zig", .area = .app, .text =
        \\pub fn used() void {}
        \\pub fn unused() void {}
        \\pub const Shape = struct {
        \\    pub fn area(s: Shape) f32 { return s.w; }
        \\};
        \\pub extern "user32" fn MessageBeep(kind: u32) i32;
        \\fn private() void { unused(); }
    };
    const app: rules.Source = .{ .path = "app.zig", .area = .app, .text =
        \\const lib = @import("lib.zig");
        \\const s: lib.Shape = .{};
        \\// unused() and area() in a comment don't count
        \\const label = "MessageBeep in a string doesn't count";
        \\pub fn main() void { lib.used(); }
    };
    try expectUnusedPub(&.{ lib, app }, &.{ .{ "lib.zig", 2, "HR011" }, .{ "lib.zig", 4, "HR011" }, .{ "lib.zig", 6, "HR011" } });
}

test "an unused pub can be allowed with a reason" {
    const lib: rules.Source = .{ .path = "lib.zig", .area = .app, .text =
        \\// house-rules: allow HR011 called by Windows through a function pointer
        \\pub fn callback() void {}
    };
    try expectUnusedPub(&.{lib}, &.{});
}

test "a pub declaration only tests name is flagged" {
    const lib: rules.Source = .{ .path = "src/lib.zig", .area = .app, .text =
        \\pub fn run() void { step(); }
        \\pub fn step() void {}
        \\pub fn helper() void {}
    };
    const app: rules.Source = .{ .path = "src/main.zig", .area = .app, .text =
        \\pub fn main() void { lib.run(); }
    };
    const tests: rules.Source = .{ .path = "tests/lib_test.zig", .area = .tests, .text =
        \\test "x" { lib.run(); lib.step(); lib.helper(); }
    };
    try expectUnusedPub(&.{ lib, app, tests }, &.{ .{ "src/lib.zig", 2, "HR012" }, .{ "src/lib.zig", 3, "HR012" } });
}

test "a pub only tests use can be allowed with a reason" {
    const lib: rules.Source = .{ .path = "src/lib.zig", .area = .app, .text =
        \\// house-rules: allow HR012 the test hub's entry point
        \\pub fn step() void {}
    };
    const tests: rules.Source = .{ .path = "tests/lib_test.zig", .area = .tests, .text =
        \\test "x" { lib.step(); }
    };
    try expectUnusedPub(&.{ lib, tests }, &.{});
}

fn expectPlatformRule(path: []const u8, source: []const u8, flagged: bool) !void {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(rules.Finding) = .empty;
    defer out.deinit(gpa);
    try rules.checkPlatformImports(gpa, path, source, &out);
    try std.testing.expectEqual(@as(usize, if (flagged) 1 else 0), out.items.len);
}

test "an OS's own code is reached only through src/platform/" {
    try expectPlatformRule("src/ui/tray.zig", "const w = @import(\"../platform/windows/win32.zig\");\n", true);
    try expectPlatformRule("tests/ui/tray_test.zig", "const w = limn.platform.windows.win32;\n", true);
    try expectPlatformRule("src/ui/tray.zig", "const window = @import(\"../platform/window.zig\");\n", false);

    // The OS-neutral files pick their OS folder, which uses its own bindings; its tests may too.
    try expectPlatformRule("src/platform/clipboard.zig", "    .windows => @import(\"windows/clipboard.zig\"),\n", false);
    try expectPlatformRule("src/platform\\windows\\clipboard.zig", "const w = @import(\"win32.zig\");\n", false);
    try expectPlatformRule("tests/platform/windows/win32_test.zig", "const w = limn.platform.windows.win32;\n", false);
}

test "debug print is for tools only; unreachable else and user paths are flagged" {
    try expectRules(rules.Area.of("harness"), "fn f() void {\n    std.debug.print(\"x\", .{});\n}\n", &.{});
    try expectRules(.app, "fn f() void {\n    std.debug.print(\"x\", .{});\n}\n", &.{"HR004"});
    try expectRules(.tests, "fn f() void {\n    std.debug.print(\"x\", .{});\n}\n", &.{"HR004"});
    try expectRules(.tool, "fn f() void {\n    std.debug.print(\"x\", .{});\n}\n", &.{});
    try expectRules(.app, "const v = switch (x) {\n    else => unreachable,\n};\n", &.{"HR005"});
    // house-rules: allow HR009 test input for the rule
    try expectRules(.app, "const p = \"C:\\\\Users\\\\bob\";\n", &.{"HR009"});
}
