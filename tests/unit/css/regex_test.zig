const std = @import("std");
const limn = @import("limn");
const fullMatch = limn.css.regex.fullMatch;

test "pattern" {
    const t = std.testing;
    const g = t.allocator;
    try t.expect(fullMatch(g, "[0-9]+", "123").?);
    try t.expect(!fullMatch(g, "[0-9]+", "12a").?);
    try t.expect(fullMatch(g, "a|bc", "bc").?);
    try t.expect(!fullMatch(g, "a|bc", "abc").?);
    try t.expect(fullMatch(g, "\\d{3}-\\d{4}", "555-1234").?);
    try t.expect(fullMatch(g, "(?:ab)*c", "ababc").?);
    try t.expect(fullMatch(g, "[A-Za-z]{2,}", "Hello").?);
    try t.expect(!fullMatch(g, "[A-Za-z]{2,}", "H").?);
    try t.expect(fullMatch(g, ".*@.*", "a@b").?);
    try t.expect(fullMatch(g, "a.*?b", "axxb").?);
    try t.expect(fullMatch(g, "[^x]+", "abc").?);
    try t.expect(fullMatch(g, "(", "x") == null);
}
