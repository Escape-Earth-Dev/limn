//! The unit tests: each area's tests, which reach the code through the `limn`,
//! `limn_text` and `harness` modules only (their public API).

test {
    // (limn_text exports the allocator its stb_truetype C code calls.)
    _ = @import("limn_text");
    _ = @import("unit/style.zig");
    _ = @import("unit/css_props.zig");
    _ = @import("unit/css_core.zig");
    _ = @import("unit/layout.zig");
    _ = @import("unit/view.zig");
    _ = @import("unit/paint.zig");
    _ = @import("unit/text.zig");
    _ = @import("unit/html.zig");
    _ = @import("unit/harness.zig");
}
