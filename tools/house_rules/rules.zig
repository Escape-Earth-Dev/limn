//! Limn's own lint rules, for what the compiler and zlinter do not catch (the same
//! rules as Bionic's tools/house_rules/).
//!   HR003  `_ = name;` discards that fake a use of a parameter or variable
//!   HR004  std.debug.print in library code (use std.log)
//!   HR005  `else => unreachable` (hides cases instead of handling them)
//!   HR006  tests that assert nothing
//!   HR007  functions longer than 120 lines, files longer than 900 lines
//!   HR008  suppressions without a reason
//!   HR009  hard-coded user-profile paths
//!   HR010  `test` blocks outside tests/
//!   HR011  `pub` declarations no other file names (checks every file at once)
//!   HR012  `pub` declarations in app or tool code that only tests name
//!   HR013  an OS's own code (src/platform/<os>/) reached from outside src/platform/
//! Suppress with `// house-rules: allow HRnnn <reason>` on the line or the line above.

const std = @import("std");

const max_fn_lines = 120;
const max_file_lines = 900;

/// Names std reads from a root source file: nothing else in the project names them.
const root_names = [_][]const u8{ "main", "panic", "std_options" };

/// Modules tests import the code through whose `pub` namespaces exist only for them:
/// HR011 and HR012 count them as test files. Limn has none: src/root.zig (`limn`) and
/// text/root.zig (`limn_text`) are the public API that the harness, the C interface and
/// applications use, so their `pub` declarations are not there for tests alone.
const test_roots = [_][]const u8{};

/// The file that lists every test file, an OS's tests included.
const test_list = "tests/root.zig";

/// The folders under src/platform/ that hold one OS's code; add each OS's folder as it is written.
const os_folders = [_][]const u8{"windows"};

pub const Area = enum {
    app,
    tool,
    tests,

    /// harness/ and tools/ are console programs; src/, text/ and capi/ are the library.
    pub fn of(root: []const u8) Area {
        if (std.mem.eql(u8, root, "tools") or std.mem.eql(u8, root, "harness")) return .tool;
        if (std.mem.eql(u8, root, "tests")) return .tests;
        return .app;
    }
};

pub const Finding = struct {
    line: usize,
    rule: []const u8,
    message: []const u8,
};

pub const Source = struct {
    path: []const u8,
    text: []const u8,
    area: Area,

    fn isTest(s: Source) bool {
        if (s.area == .tests) return true;
        for (test_roots) |root| if (std.mem.eql(u8, s.path, root)) return true;
        return false;
    }
};

/// A finding from a rule that reads every file at once.
pub const Located = struct {
    path: []const u8,
    finding: Finding,
};

/// The text after `//` outside string and char literals, or null.
fn commentOf(line: []const u8) ?[]const u8 {
    var in_str = false;
    var in_char = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const ch = line[i];
        if (in_str or in_char) {
            if (ch == '\\') {
                i += 1;
            } else if (in_str and ch == '"') {
                in_str = false;
            } else if (in_char and ch == '\'') {
                in_char = false;
            }
            continue;
        }
        switch (ch) {
            '"' => in_str = true,
            '\'' => in_char = true,
            '/' => if (i + 1 < line.len and line[i + 1] == '/') return line[i + 2 ..],
            else => {},
        }
    }
    return null;
}

fn codeOf(line: []const u8) []const u8 {
    const c = commentOf(line) orelse return line;
    return line[0 .. line.len - c.len - 2];
}

fn isMultilineString(line: []const u8) bool {
    return std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "\\\\");
}

fn allowed(lines: []const []const u8, idx: usize, rule: []const u8) bool {
    const here = lines[idx];
    const above = if (idx > 0) lines[idx - 1] else "";
    for ([_][]const u8{ here, above }) |l| {
        const c = commentOf(l) orelse continue;
        const marker = std.mem.find(u8, c, "house-rules: allow ") orelse continue;
        if (std.mem.startsWith(u8, c[marker + "house-rules: allow ".len ..], rule)) return true;
    }
    return false;
}

fn blankLiterals(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), code: []const u8) error{OutOfMemory}![]const u8 {
    buf.clearRetainingCapacity();
    try buf.appendSlice(gpa, code);
    var in_str = false;
    var in_char = false;
    var i: usize = 0;
    while (i < buf.items.len) : (i += 1) {
        const ch = buf.items[i];
        if (in_str or in_char) {
            const closes = (in_str and ch == '"') or (in_char and ch == '\'');
            if (closes) {
                in_str = false;
                in_char = false;
                continue;
            }
            buf.items[i] = ' ';
            if (ch == '\\' and i + 1 < buf.items.len) {
                i += 1;
                buf.items[i] = ' ';
            }
            continue;
        }
        if (ch == '"') in_str = true;
        if (ch == '\'') in_char = true;
    }
    return buf.items;
}

/// `_ = identifier;`, not a discarded call result.
fn isNameDiscard(code: []const u8) bool {
    const t = std.mem.trim(u8, code, " \t\r");
    if (!std.mem.startsWith(u8, t, "_ = ") or !std.mem.endsWith(u8, t, ";")) return false;
    const name = t[4 .. t.len - 1];
    if (name.len == 0) return false;
    for (name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
    return true;
}

pub fn check(gpa: std.mem.Allocator, source: []const u8, area: Area, out: *std.ArrayList(Finding)) !void {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |l| try lines.append(gpa, std.mem.trimEnd(u8, l, "\r"));

    if (lines.items.len > max_file_lines) {
        try out.append(gpa, .{ .line = 1, .rule = "HR007", .message = "file is longer than 900 lines; split it by responsibility" });
    }

    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(gpa);
    for (lines.items, 0..) |line, idx| {
        const n = idx + 1;
        if (isMultilineString(line)) continue;
        const code = codeOf(line);

        // Literal contents blanked, so patterns quoted in strings are not taken for code.
        const bare = try blankLiterals(gpa, &scratch, code);
        if (commentOf(line)) |comment| {
            if (std.mem.find(u8, comment, "zlinter-disable")) |pos| {
                if (std.mem.find(u8, comment[pos..], " - ") == null) {
                    try out.append(gpa, .{ .line = n, .rule = "HR008", .message = "zlinter suppression without a reason (append \" - why\")" });
                }
            }
            if (std.mem.find(u8, comment, "house-rules: allow ")) |pos| {
                const rest = std.mem.trim(u8, comment[pos + "house-rules: allow ".len ..], " ");
                if (rest.len < "HR000 x".len or std.mem.findScalar(u8, rest, ' ') == null) {
                    try out.append(gpa, .{ .line = n, .rule = "HR008", .message = "house-rules suppression without a reason" });
                }
            }
        }
        if (isNameDiscard(bare) and !allowed(lines.items, idx, "HR003")) {
            try out.append(gpa, .{ .line = n, .rule = "HR003", .message = "`_ = name;` fakes a use: remove the parameter, name it `_`, or use it" });
        }
        if (area != .tool and std.mem.find(u8, bare, "std.debug.print") != null and !allowed(lines.items, idx, "HR004")) {
            try out.append(gpa, .{ .line = n, .rule = "HR004", .message = "std.debug.print in library code: use std.log (the library has no console)" });
        }
        if (std.mem.find(u8, bare, "else => unreachable") != null and !allowed(lines.items, idx, "HR005")) {
            try out.append(gpa, .{ .line = n, .rule = "HR005", .message = "`else => unreachable` hides cases: list them or handle the rest" });
        }
        // house-rules: allow HR009 this line defines the rule's patterns
        if ((std.mem.find(u8, code, "C:\\\\Users\\\\") != null or std.mem.find(u8, code, "C:/Users/") != null) and !allowed(lines.items, idx, "HR009")) {
            try out.append(gpa, .{ .line = n, .rule = "HR009", .message = "hard-coded user path: take the path as input or use known folders" });
        }
    }
    try checkBlocks(gpa, lines.items, area, out);
}

/// HR013: the library reaches an OS only through the OS-neutral files in src/platform/. Only
/// src/platform/ itself (those files pick an OS folder by OS), an OS folder's own tests, the
/// test roots and the test list may import an OS folder or name it through a test root.
/// Limn has no src/platform/ yet, so any import of an OS folder is flagged.
pub fn checkPlatformImports(gpa: std.mem.Allocator, path: []const u8, source: []const u8, out: *std.ArrayList(Finding)) !void {
    const slashed = try gpa.dupe(u8, path);
    defer gpa.free(slashed);
    std.mem.replaceScalar(u8, slashed, '\\', '/');
    if (std.mem.startsWith(u8, slashed, "src/platform/") or std.mem.eql(u8, slashed, test_list)) return;
    for (test_roots) |root| if (std.mem.eql(u8, slashed, root)) return;
    inline for (os_folders) |os| {
        if (std.mem.startsWith(u8, slashed, "tests/platform/" ++ os ++ "/")) return;
    }

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |l| try lines.append(gpa, std.mem.trimEnd(u8, l, "\r"));
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(gpa);
    for (lines.items, 0..) |line, idx| {
        if (isMultilineString(line)) continue;
        const code = codeOf(line);
        if (reachesOs(code, try blankLiterals(gpa, &scratch, code)) and !allowed(lines.items, idx, "HR013")) {
            try out.append(gpa, .{ .line = idx + 1, .rule = "HR013", .message = "OS-specific code outside src/platform/: use the OS-neutral module in src/platform/" });
        }
    }
}

/// An `@import` of a path through an OS folder, or `platform.<os>.` (the test root's name for
/// one) in `bare`, the code with its literals blanked.
fn reachesOs(code: []const u8, bare: []const u8) bool {
    inline for (os_folders) |os| {
        if (std.mem.find(u8, bare, "platform." ++ os ++ ".") != null) return true;
    }
    var rest = code;
    while (std.mem.find(u8, rest, "@import(\"")) |at| {
        const target_start = at + "@import(\"".len;
        const target_end = std.mem.findScalarPos(u8, rest, target_start, '"') orelse return false;
        var segments = std.mem.splitScalar(u8, rest[target_start..target_end], '/');
        while (segments.next()) |segment| {
            for (os_folders) |os| if (std.mem.eql(u8, segment, os)) return true;
        }
        rest = rest[target_end..];
    }
    return false;
}

/// HR006, HR007 and HR010: the block-level rules.
fn checkBlocks(gpa: std.mem.Allocator, lines: []const []const u8, area: Area, out: *std.ArrayList(Finding)) !void {
    var idx: usize = 0;
    while (idx < lines.len) : (idx += 1) {
        const code = std.mem.trimStart(u8, codeOf(lines[idx]), " \t");
        const is_test = std.mem.startsWith(u8, code, "test ") or std.mem.eql(u8, code, "test {");
        const is_fn = std.mem.find(u8, code, "fn ") != null and std.mem.endsWith(u8, std.mem.trimEnd(u8, code, " "), "{");
        if (!is_test and !is_fn) continue;
        if (is_test and area != .tests and !allowed(lines, idx, "HR010")) {
            try out.append(gpa, .{ .line = idx + 1, .rule = "HR010", .message = "test outside tests/: move it to the matching file under tests/" });
        }
        const end = blockEnd(lines, idx) orelse continue;
        if (is_test and !std.mem.eql(u8, code, "test {")) {
            var asserts = false;
            for (lines[idx..end]) |l| {
                const c = codeOf(l);
                if (std.mem.find(u8, c, "expect") != null or std.mem.find(u8, c, "testing.") != null) asserts = true;
            }
            if (!asserts and !allowed(lines, idx, "HR006")) {
                try out.append(gpa, .{ .line = idx + 1, .rule = "HR006", .message = "test asserts nothing: add expectations or delete it" });
            }
        }
        if (is_fn and end - idx > max_fn_lines and !allowed(lines, idx, "HR007")) {
            try out.append(gpa, .{ .line = idx + 1, .rule = "HR007", .message = "function longer than 120 lines: split it" });
        }
    }
}

/// The files of one kind (code, or tests) a name appears in.
const Users = struct {
    first: ?usize = null,
    many: bool = false,

    fn add(u: *Users, file: usize) void {
        if (u.first == null) {
            u.first = file;
        } else if (u.first != file) u.many = true;
    }

    /// Whether a file other than `file` has the name.
    fn besides(u: Users, file: usize) bool {
        return u.many or (u.first != null and u.first != file);
    }
};

/// HR011: a `pub` declaration whose name appears in no other file (comments and strings aside).
/// HR012: one in app or tool code that only tests name, so a test reaches past the public API.
/// Any use of the name elsewhere counts, so a `pub` with a common name (`init`) can slip by.
pub fn checkUnusedPub(gpa: std.mem.Allocator, files: []const Source, out: *std.ArrayList(Located)) !void {
    const Seen = struct { code: Users = .{}, tests: Users = .{} };
    var seen: std.StringHashMapUnmanaged(Seen) = .empty;
    defer seen.deinit(gpa);
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(gpa);
    for (files, 0..) |f, fi| {
        var it = std.mem.splitScalar(u8, f.text, '\n');
        lines: while (it.next()) |line| {
            if (isMultilineString(line)) continue :lines;
            // Blanking keeps every offset, so a name found in `bare` is the same slice of `line`.
            var names: Identifiers = .{ .text = try blankLiterals(gpa, &scratch, codeOf(line)) };
            while (names.next()) |at| {
                const entry = try seen.getOrPut(gpa, line[at[0]..at[1]]);
                if (!entry.found_existing) entry.value_ptr.* = .{};
                if (f.isTest()) entry.value_ptr.tests.add(fi) else entry.value_ptr.code.add(fi);
            }
        }
    }

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);
    for (files, 0..) |f, fi| {
        lines.clearRetainingCapacity();
        var it = std.mem.splitScalar(u8, f.text, '\n');
        while (it.next()) |l| try lines.append(gpa, std.mem.trimEnd(u8, l, "\r"));
        decls: for (lines.items, 0..) |line, idx| {
            if (isMultilineString(line)) continue :decls;
            const name = pubName(try blankLiterals(gpa, &scratch, codeOf(line))) orelse continue :decls;
            const use = seen.get(name) orelse continue :decls;
            if (use.code.besides(fi) or isRootName(name)) continue :decls;
            const in_tests = use.tests.besides(fi);
            if (in_tests and f.isTest()) continue :decls;
            const finding: Finding = if (in_tests)
                .{ .line = idx + 1, .rule = "HR012", .message = "pub, but only tests use it: make it private and test the pub code that calls it" }
            else
                .{ .line = idx + 1, .rule = "HR011", .message = "pub, but no other file uses it: drop the `pub` (or the declaration)" };
            if (allowed(lines.items, idx, finding.rule)) continue :decls;
            try out.append(gpa, .{ .path = f.path, .finding = finding });
        }
    }
}

fn isRootName(name: []const u8) bool {
    for (root_names) |r| if (std.mem.eql(u8, r, name)) return true;
    return false;
}

/// The name a `pub fn` / `pub const` / `pub var` line declares (after modifiers such as
/// `inline` or `extern "lib"`), or null for any other line. Literals must already be blank.
fn pubName(code: []const u8) ?[]const u8 {
    const t = std.mem.trimStart(u8, code, " \t");
    if (!std.mem.startsWith(u8, t, "pub ")) return null;
    var words: Identifiers = .{ .text = t };
    var declares = false;
    while (words.next()) |at| {
        const word = t[at[0]..at[1]];
        if (declares) return word;
        declares = std.mem.eql(u8, word, "fn") or std.mem.eql(u8, word, "const") or std.mem.eql(u8, word, "var");
    }
    return null;
}

/// The identifiers in a line of code, as start and end offsets.
const Identifiers = struct {
    text: []const u8,
    i: usize = 0,

    fn next(it: *Identifiers) ?[2]usize {
        while (it.i < it.text.len and !isNameStart(it.text[it.i])) {
            // A number's digits and letters (0x1F, 1e3) are not a name.
            if (std.ascii.isDigit(it.text[it.i])) {
                while (it.i < it.text.len and isNamePart(it.text[it.i])) it.i += 1;
            } else it.i += 1;
        }
        if (it.i >= it.text.len) return null;
        const start = it.i;
        while (it.i < it.text.len and isNamePart(it.text[it.i])) it.i += 1;
        return .{ start, it.i };
    }
};

fn isNameStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

fn isNamePart(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// Counts braces outside strings and comments.
fn blockEnd(lines: []const []const u8, start: usize) ?usize {
    var depth: i32 = 0;
    for (lines[start..], start..) |line, i| {
        if (isMultilineString(line)) continue;
        var in_str = false;
        var in_char = false;
        const code = codeOf(line);
        var j: usize = 0;
        chars: while (j < code.len) : (j += 1) {
            const ch = code[j];
            if (in_str or in_char) {
                if (ch == '\\') {
                    j += 1;
                } else if (in_str and ch == '"') {
                    in_str = false;
                } else if (in_char and ch == '\'') {
                    in_char = false;
                }
                continue :chars;
            }
            switch (ch) {
                '"' => in_str = true,
                '\'' => in_char = true,
                '{' => depth += 1,
                '}' => {
                    depth -= 1;
                    if (depth == 0) return i;
                },
                else => {},
            }
        }
    }
    return null;
}
