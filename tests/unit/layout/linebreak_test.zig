const std = @import("std");
const limn = @import("limn");
const linebreak = limn.layout.linebreak;

/// A break opportunity before `cur` with word-break: normal.
fn canBreakBefore(last_last: u21, last: u21, cur: u21) bool {
    return linebreak.canBreakBeforeMode(last_last, last, cur, .normal);
}

test "ascii pairs" {
    try std.testing.expect(canBreakBefore('d', '-', 'w'));
    try std.testing.expect(!canBreakBefore('a', '/', 'p'));
    try std.testing.expect(!canBreakBefore('h', 'a', '/'));
    try std.testing.expect(!canBreakBefore('x', 'a', 'b'));
    try std.testing.expect(!canBreakBefore(' ', '-', '1'));
    try std.testing.expect(canBreakBefore('a', '-', '1'));
}
