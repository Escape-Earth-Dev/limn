//! Unit tests of src/view.zig, src/interact, src/bind.zig, src/wire.zig.

test {
    _ = @import("view_test.zig");
    _ = @import("view/updates_test.zig");
    _ = @import("wire_test.zig");
    _ = @import("interact/editing_test.zig");
    _ = @import("interact/engine_test.zig");
    _ = @import("interact/hit_test.zig");
    _ = @import("interact/input_test.zig");
}
