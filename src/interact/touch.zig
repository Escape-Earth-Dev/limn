//! The interaction engine: touch input (panning, flings, taps, long
//! presses, the caret and its handles).

const std = @import("std");
const dom = @import("../dom.zig");
const Node = dom.Node;
const input = @import("input.zig");
const ev = @import("event.zig");
const Event = ev.Event;
const EventType = ev.EventType;
const focus_mod = @import("focus.zig");
const editing = @import("editing.zig");
const scroll = @import("scroll.zig");
const View = @import("../view.zig").View;
const engine = @import("engine.zig");
const pointer = @import("pointer.zig");
const activation = @import("activation.zig");

/// A touch point being tracked.
pub const Touch = struct {
    id: u32,
    start: [2]f32,
    last: [2]f32,
    target: *Node,
    /// The touch captures its pointer implicitly (gotpointercapture before
    /// its next event).
    capture_pending: bool = true,
    panning: bool = false,
    scroller: ?*Node = null,
    /// When it went down (seconds).
    down_at: f64 = 0,
    /// Held on a text field before moving, or on its caret handle: the
    /// field whose caret follows it (it doesn't pan, nor tap), and the
    /// caret's offset from the finger.
    caret_field: ?*Node = null,
    caret_offset: [2]f32 = .{ 0, 0 },
    /// On one of the field's handles (no pointer events: they aren't the
    /// page's), and whether it has moved past the slop yet.
    handle: ?editing.HandleKind = null,
    moved: bool = false,
    /// Recent positions and times (for the fling's velocity).
    samples: [8][3]f64 = @splat(@splat(0)),
    n_samples: usize = 0,

    fn sample(t: *Touch, x: f32, y: f32, time: f64) void {
        if (t.n_samples == t.samples.len) {
            std.mem.copyForwards([3]f64, t.samples[0 .. t.samples.len - 1], t.samples[1..]);
            t.n_samples -= 1;
        }
        t.samples[t.n_samples] = .{ x, y, time };
        t.n_samples += 1;
    }

    /// The velocity (px/s) over the last 100 ms.
    fn velocity(t: *const Touch) [2]f32 {
        if (t.n_samples < 2) return .{ 0, 0 };
        const last = t.samples[t.n_samples - 1];
        var k = t.n_samples - 1;
        while (k > 0 and last[2] - t.samples[k - 1][2] <= 0.1) k -= 1;
        const first = t.samples[k];
        const dt = last[2] - first[2];
        if (dt <= 0.001) return .{ 0, 0 };
        return .{ @floatCast((last[0] - first[0]) / dt), @floatCast((last[1] - first[1]) / dt) };
    }
};

/// How far a touch moves before it pans (px; Android's is 8 dp).
const touch_slop = 8;
/// How long a touch is held on a text field before moving it moves the
/// caret instead of panning (seconds; about Android's long press).
const caret_hold = 0.4;
/// How long the touch caret handle stays after the touch that showed it
/// (seconds; Android's is 4).
const handle_time = 4;
/// The slowest release that flings, and the fastest fling (px/s; Android's
/// are 50 and 8000 dp/s, CSS px being dp).
const min_fling = 50;
const max_fling = 8000;

// ----------------------------------------------------------------------
// Touch: a touch point is a pointer of its own (pointer events with
// pointerType touch, captured by what it touched); a tap then produces the
// mouse events and click a mouse press would; a touch that moves past the
// slop pans what it is in instead (pointercancel), and flings when
// released moving fast.

pub fn touchEvent(t: EventType, target: *Node, p: input.Pointer, button: i8, buttons: u8) Event {
    return .{ .type = t, .target = target, .pointer_id = p.id, .pointer_type = .touch, .x = p.x, .y = p.y, .button = button, .buttons = buttons, .mods = p.mods };
}

/// The touch pointer arriving at `n` (over and enter events) or leaving it
/// (out and leave events).
pub fn touchBoundary(v: *View, n: *Node, p: input.Pointer, arrive: bool, buttons: u8) !void {
    if (arrive) {
        _ = try engine.emit(v, touchEvent(.pointerover, n, p, 0, buttons));
        var chain_buf: [256]*Node = undefined;
        var k: usize = 0;
        var x: ?*Node = n;
        while (x) |e| : (x = e.parent) if (e.isElement() and k < chain_buf.len) {
            chain_buf[k] = e;
            k += 1;
        };
        while (k > 0) {
            k -= 1;
            _ = try engine.emit(v, touchEvent(.pointerenter, chain_buf[k], p, 0, buttons));
        }
    } else {
        _ = try engine.emit(v, touchEvent(.pointerout, n, p, 0, buttons));
        var x: ?*Node = n;
        while (x) |e| : (x = e.parent) if (e.isElement()) {
            _ = try engine.emit(v, touchEvent(.pointerleave, e, p, 0, buttons));
        };
    }
}

fn findTouch(v: *View, id: u32) ?*Touch {
    for (v.ix.touches.items) |*t| if (t.id == id) return t;
    return null;
}

pub fn touchDown(v: *View, p: input.Pointer) !void {
    // (A touch whose end never came: this one replaces it.)
    for (v.ix.touches.items, 0..) |x, k| if (x.id == p.id) {
        _ = v.ix.touches.orderedRemove(k);
        break;
    };
    // A touch catches what is flinging (it stops where it is).
    var i: usize = 0;
    while (i < v.ix.scroll_anims.items.len) {
        if (v.ix.scroll_anims.items[i].fling) {
            const n = v.ix.scroll_anims.orderedRemove(i).node;
            try v.ix.scroll_ended.append(v.gpa, n);
        } else i += 1;
    }
    // On a handle: it drags the caret, or that end of the selection.
    if (v.ix.handle_field) |hf| if (try editing.handleHit(v, hf, p.x, p.y)) |hh| {
        var ht: Touch = .{ .id = p.id, .start = .{ p.x, p.y }, .last = .{ p.x, p.y }, .target = hf, .down_at = p.time orelse v.time, .caret_field = hf, .caret_offset = hh.offset, .handle = hh.kind, .capture_pending = false };
        ht.sample(p.x, p.y, p.time orelse v.time);
        try editing.showHandle(v, hf, null);
        try v.ix.touches.append(v.gpa, ht);
        return;
    };
    const target = try pointer.elementAt(v, p.x, p.y) orelse return;
    try touchBoundary(v, target, p, true, 1);
    _ = try engine.emit(v, touchEvent(.pointerdown, target, p, 0, 1));
    var t: Touch = .{ .id = p.id, .start = .{ p.x, p.y }, .last = .{ p.x, p.y }, .target = target, .down_at = p.time orelse v.time };
    t.sample(p.x, p.y, p.time orelse v.time);
    try v.ix.touches.append(v.gpa, t);
}

pub fn touchMove(v: *View, p: input.Pointer) !void {
    const t = findTouch(v, p.id) orelse return;
    const now = p.time orelse v.time;
    defer {
        t.last = .{ p.x, p.y };
        t.sample(p.x, p.y, now);
    }
    if (t.panning) {
        const n = t.scroller orelse return;
        _ = try v.scrollBy(n, t.last[0] - p.x, t.last[1] - p.y);
        return;
    }
    if (t.capture_pending) {
        _ = try engine.emit(v, touchEvent(.gotpointercapture, t.target, p, -1, 1));
        t.capture_pending = false;
    }
    const dx = p.x - t.start[0];
    const dy = p.y - t.start[1];
    const dist = @sqrt(dx * dx + dy * dy);
    if (t.handle) |k| {
        // (A tap on it doesn't move it.)
        if (!t.moved and dist <= touch_slop) return;
        t.moved = true;
        return editing.handleTo(v, t.caret_field.?, k, p.x + t.caret_offset[0], p.y + t.caret_offset[1]);
    }
    _ = try engine.emit(v, touchEvent(.pointermove, t.target, p, -1, 1));
    if (t.caret_field) |fe| return editing.caretTo(v, fe, p.x, p.y);
    if (dist <= touch_slop) return;
    // Held on a text field, then moved: the caret follows it from now on.
    if (now - t.down_at >= caret_hold) if (try caretDrag(v, t, p)) return;
    // It pans: the pointer is cancelled; what scrolls follows the finger
    // from where it left the slop.
    const res = v.layoutResult() orelse return;
    const sb = scroll.target(res, engine.boxOf(v, t.target), -dx, -dy);
    t.panning = true;
    _ = try engine.emit(v, touchEvent(.pointercancel, t.target, p, 0, 0));
    _ = try engine.emit(v, touchEvent(.lostpointercapture, t.target, p, 0, 0));
    try touchBoundary(v, t.target, p, false, 0);
    const b = sb orelse return;
    const n = scroll.scrollElement(b) orelse return;
    t.scroller = n;
    engine.stopAnim(v, n);
    const k = (dist - touch_slop) / dist;
    _ = try v.scrollBy(n, -dx * k, -dy * k);
}

/// A touch held on a text field starts moving its caret (the field is
/// focused). False: it isn't on one.
fn caretDrag(v: *View, t: *Touch, p: input.Pointer) !bool {
    const r = v.rendering() orelse return false;
    const fe = focus_mod.clickFocusTarget(t.target, r) orelse return false;
    if (!editing.isField(fe) or pointer.disabledControl(fe)) return false;
    if (v.ix.focus != fe) try activation.setFocus(v, fe, .mouse);
    v.ix.press_field = null;
    v.ix.selecting = null;
    t.caret_field = fe;
    try editing.caretTo(v, fe, p.x, p.y);
    try editing.showHandle(v, fe, null);
    return true;
}

pub fn touchUp(v: *View, p: input.Pointer) !void {
    const ix = &v.ix;
    const t_ptr = findTouch(v, p.id) orelse return;
    t_ptr.sample(p.x, p.y, p.time orelse v.time);
    const t = t_ptr.*;
    for (ix.touches.items, 0..) |x, k| if (x.id == p.id) {
        _ = ix.touches.orderedRemove(k);
        break;
    };
    const now = p.time orelse v.time;
    if (t.handle) |k| {
        const fe = t.caret_field.?;
        const fs = try v.doc.formState(fe);
        if (k == .caret and t.moved) {
            try editing.showHandle(v, fe, now + handle_time);
        } else {
            // Tapped (or a selection's end let go): the text menu.
            try editing.showHandle(v, fe, null);
            if (!t.moved or fs.selection_start != fs.selection_end) try textMenu(v, fe, p);
        }
        return;
    }
    if (t.caret_field) |fe| {
        if (t.capture_pending) _ = try engine.emit(v, touchEvent(.gotpointercapture, t.target, p, 0, 0));
        _ = try engine.emit(v, touchEvent(.pointerup, t.target, p, 0, 0));
        _ = try engine.emit(v, touchEvent(.lostpointercapture, t.target, p, 0, 0));
        try touchBoundary(v, t.target, p, false, 0);
        try editing.showHandle(v, fe, now + handle_time);
        return;
    }
    if (t.panning) {
        const n = t.scroller orelse return;
        var vel = t.velocity();
        // Only in the directions it scrolls in (a finger's flick is never
        // straight).
        const room = v.maxScroll(n);
        if (room[0] <= 0) vel[0] = 0;
        if (room[1] <= 0) vel[1] = 0;
        const speed = @sqrt(vel[0] * vel[0] + vel[1] * vel[1]);
        if (speed > max_fling) vel = .{ vel[0] * max_fling / speed, vel[1] * max_fling / speed };
        if (speed >= min_fling) {
            // It goes on from the offset last shown, as of that frame: a
            // host's frames can be timed ahead of its input (when they'll be
            // on screen), and the first step is then a frame's like the
            // others, not a jump. (A long-past frame: from about now.)
            const start = if (p.time) |pt| @max(v.time, pt - 0.02) else v.time;
            try ix.scroll_anims.append(v.gpa, .{ .node = n, .from = v.scrollOffset(n), .to = .{ -vel[0], -vel[1] }, .start = start, .dur = 0, .fling = true });
        } else try ix.scroll_ended.append(v.gpa, n);
        return;
    }
    // A tap, or a long press.
    const target = t.target;
    if (t.capture_pending) _ = try engine.emit(v, touchEvent(.gotpointercapture, target, p, 0, 0));
    _ = try engine.emit(v, touchEvent(.pointerup, target, p, 0, 0));
    _ = try engine.emit(v, touchEvent(.lostpointercapture, target, p, 0, 0));
    try touchBoundary(v, target, p, false, 0);
    if (now - t.down_at >= caret_hold) return longPress(v, target, p);
    // The mouse events of the tap (the mouse is where the finger was).
    const mp: input.Pointer = .{ .id = 1, .kind = .mouse, .x = p.x, .y = p.y, .button = .left, .mods = p.mods, .click_count = p.click_count, .time = p.time };
    ix.x = p.x;
    ix.y = p.y;
    if (ix.hover != target) {
        const old = ix.hover;
        ix.hover = target;
        try pointer.boundary(v, old, target, mp, .{ .pointer = false, .button = 0, .no_out = false });
        var st = v.state;
        st.hover = target;
        st.hover_control = pointer.labelControlOf(v, target);
        v.setState(st);
    }
    _ = try engine.emit(v, pointer.pointerBase(v, .mousemove, target, mp));
    const count = pointer.clickCount(v, mp);
    ix.buttons |= 1;
    var md = pointer.pointerBase(v, .mousedown, target, mp);
    md.detail = count;
    const md_prevented = if (pointer.disabledControl(target)) false else try engine.emit(v, md);
    if (!md_prevented) if (v.rendering()) |r| {
        const ft = focus_mod.clickFocusTarget(target, r);
        if (ft != ix.focus) try activation.setFocus(v, ft, .mouse);
        if (ft) |fe| if (editing.isField(fe) and ix.focus == fe) {
            try editing.mouseDown(v, fe, mp, count);
            ix.press_field = null;
            ix.selecting = null;
            // A caret placed by a finger: its handle, for a while. A word
            // selected (a double tap): its handles, and the text menu.
            const fs = try v.doc.formState(fe);
            if (fs.selection_start == fs.selection_end) {
                try editing.showHandle(v, fe, now + handle_time);
            } else {
                try editing.showHandle(v, fe, null);
                try textMenu(v, fe, p);
            }
        };
    };
    ix.nav_start = target;
    ix.buttons &= ~@as(u8, 1);
    if (pointer.disabledControl(target)) return;
    var mu = pointer.pointerBase(v, .mouseup, target, mp);
    mu.detail = count;
    _ = try engine.emit(v, mu);
    var c = pointer.pointerBase(v, .click, target, mp);
    c.detail = count;
    c.pointer_type = .touch;
    try activation.click(v, c);
    if (count == 2) {
        var dc = pointer.pointerBase(v, .dblclick, target, mp);
        dc.detail = count;
        _ = try engine.emit(v, dc);
    }
}

/// A finger held on something, then lifted: on a text field, the word
/// there selected with its handles, and the text menu (contextmenu, which
/// the host shows); elsewhere, contextmenu (as browsers on phones).
fn longPress(v: *View, target: *Node, p: input.Pointer) !void {
    const mp: input.Pointer = .{ .id = 1, .kind = .mouse, .x = p.x, .y = p.y, .button = .left, .mods = p.mods, .time = p.time };
    if (v.rendering()) |r| if (focus_mod.clickFocusTarget(target, r)) |fe| if (editing.isField(fe) and !pointer.disabledControl(fe)) {
        if (v.ix.focus != fe) try activation.setFocus(v, fe, .mouse);
        v.ix.press_field = null;
        v.ix.selecting = null;
        try editing.longPress(v, fe, p.x, p.y);
        try editing.showHandle(v, fe, null);
        return textMenu(v, fe, p);
    };
    var cm = pointer.pointerBase(v, .contextmenu, target, mp);
    cm.pointer_type = .touch;
    _ = try engine.emit(v, cm);
}

/// The text menu for a field (contextmenu at it, from a touch: the host
/// shows its menu by View.selectionRect and runs View.editCommand).
fn textMenu(v: *View, field: *Node, p: input.Pointer) !void {
    const mp: input.Pointer = .{ .id = 1, .kind = .mouse, .x = p.x, .y = p.y, .button = .left, .mods = p.mods, .time = p.time };
    var cm = pointer.pointerBase(v, .contextmenu, field, mp);
    cm.pointer_type = .touch;
    _ = try engine.emit(v, cm);
}

pub fn commonAncestor(a: *Node, b: *Node) ?*Node {
    var x: ?*Node = a;
    while (x) |n| : (x = n.parent) {
        if (n.isInclusiveAncestorOf(b)) return if (n.isElement()) n else null;
    }
    return null;
}
