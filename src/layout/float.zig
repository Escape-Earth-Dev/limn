//! Floats: the exclusion space of a block formatting context.
//!
//! Float margin boxes are recorded in the coordinates of the BFC root's border
//! box. Line boxes and BFC roots (tables, overflow != visible, ...) query the
//! space for the room left between floats; `clear` queries float bottoms.

const std = @import("std");
const Allocator = std.mem.Allocator;
const unit = @import("unit.zig");
const LU = unit.LU;
const v = @import("../css/values.zig");

pub const Exclusion = struct {
    /// The float box (identity only).
    box: ?*const anyopaque = null,
    side: v.Float,
    left: LU,
    right: LU,
    top: LU,
    bottom: LU,
};

/// Free inline range [left, right) at some block offset.
pub const Opportunity = struct {
    left: LU,
    right: LU,

    pub fn width(o: Opportunity) LU {
        return o.right - o.left;
    }
};

pub const Space = struct {
    floats: std.ArrayList(Exclusion) = .empty,
    /// Floats may not be placed above an earlier float's top.
    last_top: LU = std.math.minInt(LU),
    /// The lowest float bottom (minInt when empty).
    max_bottom: LU = std.math.minInt(LU),

    /// Whether `box` has been placed in this space.
    pub fn contains(s: *const Space, box: *const anyopaque) bool {
        for (s.floats.items) |f| {
            if (f.box == box) return true;
        }
        return false;
    }

    pub fn isEmpty(s: *const Space) bool {
        return s.floats.items.len == 0;
    }

    /// The room between floats overlapping the band [top, bottom) within
    /// [cb_left, cb_right). A zero-height band tests the line at `top`.
    pub fn opportunity(s: *const Space, top: LU, bottom_in: LU, cb_left: LU, cb_right: LU) Opportunity {
        const bottom = @max(bottom_in, top + 1);
        var o: Opportunity = .{ .left = cb_left, .right = cb_right };
        for (s.floats.items) |f| {
            if (f.bottom <= top or f.top >= bottom) continue;
            if (f.bottom == f.top) continue;
            switch (f.side) {
                .left => o.left = @max(o.left, f.right),
                .right => o.right = @min(o.right, f.left),
                else => {},
            }
        }
        return o;
    }

    /// Whether any float overlaps the band [top, bottom) inside [cb_left, cb_right).
    pub fn hasFloatsIn(s: *const Space, top: LU, bottom: LU, cb_left: LU, cb_right: LU) bool {
        const o = s.opportunity(top, bottom, cb_left, cb_right);
        return o.left != cb_left or o.right != cb_right;
    }

    /// The smallest float bottom below `y` (where the free space changes).
    pub fn nextBottom(s: *const Space, y: LU) ?LU {
        var best: ?LU = null;
        for (s.floats.items) |f| {
            if (f.bottom > y and (best == null or f.bottom < best.?)) best = f.bottom;
        }
        return best;
    }

    /// The offset below all floats on the cleared side(s).
    pub fn clearance(s: *const Space, clear: v.Clear) ?LU {
        var y: ?LU = null;
        for (s.floats.items) |f| {
            const hit = switch (clear.physical()) {
                .left => f.side == .left,
                .right => f.side == .right,
                .both => true,
                else => false,
            };
            if (hit) y = @max(y orelse f.bottom, f.bottom);
        }
        return y;
    }

    pub fn maxBottom(s: *const Space) ?LU {
        return if (s.floats.items.len == 0) null else s.max_bottom;
    }

    /// Adds a float placed earlier (a kept layout's).
    pub fn push(s: *Space, a: Allocator, e: Exclusion) !void {
        try s.floats.append(a, e);
        s.max_bottom = @max(s.max_bottom, e.bottom);
    }

    /// Where `place` would put a float (without placing it).
    pub fn findTop(s: *const Space, w: LU, h: LU, y_min: LU, cb_left: LU, cb_right: LU) LU {
        var y = @max(y_min, s.last_top);
        var guard: usize = 0;
        while (guard < 1000) : (guard += 1) {
            const o = s.opportunity(y, y + h, cb_left, cb_right);
            if (o.width() >= w or !s.hasFloatsIn(y, y + h, cb_left, cb_right)) break;
            y = s.nextBottom(y) orelse break;
        }
        return y;
    }

    /// Places a float margin box of `w` x `h` at or below `y_min`, within
    /// [cb_left, cb_right). Returns its margin-box top-left corner.
    pub fn place(s: *Space, a: Allocator, box: ?*const anyopaque, side: v.Float, w: LU, h: LU, y_min: LU, cb_left: LU, cb_right: LU) !struct { x: LU, y: LU } {
        var y = @max(y_min, s.last_top);
        var guard: usize = 0;
        while (guard < 1000) : (guard += 1) {
            const o = s.opportunity(y, y + h, cb_left, cb_right);
            if (o.width() >= w or !s.hasFloatsIn(y, y + h, cb_left, cb_right)) break;
            y = s.nextBottom(y) orelse break;
        }
        const o = s.opportunity(y, y + h, cb_left, cb_right);
        const phys = side.physical();
        const x = if (phys == .right) o.right - w else o.left;
        try s.floats.append(a, .{ .box = box, .side = phys, .left = x, .right = x + w, .top = y, .bottom = y + h });
        s.max_bottom = @max(s.max_bottom, y + h);
        s.last_top = y;
        return .{ .x = x, .y = y };
    }
};
