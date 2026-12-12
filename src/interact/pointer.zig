//! The interaction engine: the mouse (and pen): hover, presses, clicks.

const dom = @import("../dom.zig");
const Node = dom.Node;
const input = @import("input.zig");
const ev = @import("event.zig");
const Event = ev.Event;
const EventType = ev.EventType;
const focus_mod = @import("focus.zig");
const editing = @import("editing.zig");
const selector = @import("../css/selector.zig");
const View = @import("../view.zig").View;
const engine = @import("engine.zig");
const touch = @import("touch.zig");
const activation = @import("activation.zig");
const keyboard = @import("keyboard.zig");

/// The element under a viewport point (the layout brought up to date).
pub fn elementAt(v: *View, x: f32, y: f32) !?*Node {
    try v.flush();
    const h = v.hitTest(x, y) orelse {
        v.ix.over_backdrop = false;
        return null;
    };
    v.ix.over_backdrop = h.backdrop;
    return h.element;
}

pub fn pointerBase(v: *View, t: EventType, target: *Node, p: input.Pointer) Event {
    return .{ .type = t, .target = target, .pointer_id = p.id, .pointer_type = p.kind, .x = p.x, .y = p.y, .buttons = v.ix.buttons, .mods = p.mods };
}

/// Boundary events and :hover for a new element under the pointer.
/// `button`: the button pressed or released when the pointer got there
/// with a press or release (null: it moved).
pub fn updateHover(v: *View, target: ?*Node, p: input.Pointer, button: ?i8) !void {
    const ix = &v.ix;
    if (target == ix.hover) {
        if (ix.over_backdrop != (v.state.hover == null and target != null)) {
            var st = v.state;
            st.hover = if (ix.over_backdrop) null else target;
            v.setState(st);
        }
        return;
    }
    const old = ix.hover;
    ix.hover = target;
    // (A ::backdrop that is gone gets no out events: leave events only.)
    const gone = ix.hover_backdrop and if (old) |o| v.doc.topLayerKind(o) == null else false;
    ix.hover_backdrop = ix.over_backdrop;
    try boundary(v, old, target, p, .{ .pointer = true, .button = button orelse -1, .no_out = gone });
    try boundary(v, old, target, p, .{ .pointer = false, .button = 0, .no_out = gone });
    var st = v.state;
    st.hover = if (ix.over_backdrop) null else target;
    // (The control of a hovered label is hovered too.)
    st.hover_control = if (target) |t| labelControlOf(v, t) else null;
    v.setState(st);
}

/// The control labelled by the nearest label around `n` (inclusive).
pub fn labelControlOf(v: *View, n: *Node) ?*Node {
    var x: ?*Node = n;
    while (x) |p| : (x = p.parent) {
        if (!p.isElement()) return null;
        if (p.isHtml(.label)) return activation.labeledControl(v, p);
    }
    return null;
}

/// Which boundary events: pointer or mouse ones, with which button, and
/// whether the out event is left out.
const BoundaryKind = struct { pointer: bool, button: i8, no_out: bool };

/// out, leave, over and enter events (pointer or mouse ones) for the
/// pointer moving from `old` to `new`.
pub fn boundary(v: *View, old: ?*Node, new: ?*Node, p: input.Pointer, kind: BoundaryKind) !void {
    const button = kind.button;
    const out: EventType = if (kind.pointer) .pointerout else .mouseout;
    const leave: EventType = if (kind.pointer) .pointerleave else .mouseleave;
    const over: EventType = if (kind.pointer) .pointerover else .mouseover;
    const enter: EventType = if (kind.pointer) .pointerenter else .mouseenter;
    if (old) |a| {
        if (!kind.no_out) {
            var e = pointerBase(v, out, a, p);
            e.related = new;
            e.button = button;
            _ = try engine.emit(v, e);
        }
        var x: ?*Node = a;
        while (x) |n| : (x = n.parent) {
            if (!n.isElement()) break;
            if (new) |b| if (n.isInclusiveAncestorOf(b)) break;
            var le = pointerBase(v, leave, n, p);
            le.related = new;
            le.button = button;
            _ = try engine.emit(v, le);
        }
    }
    if (new) |b| {
        var e = pointerBase(v, over, b, p);
        e.related = old;
        e.button = button;
        _ = try engine.emit(v, e);
        // Entered elements, outermost first.
        var chain_buf: [256]*Node = undefined;
        var n_chain: usize = 0;
        var x: ?*Node = b;
        while (x) |n| : (x = n.parent) {
            if (!n.isElement()) break;
            if (old) |a| if (n.isInclusiveAncestorOf(a)) break;
            if (n_chain < chain_buf.len) {
                chain_buf[n_chain] = n;
                n_chain += 1;
            }
        }
        var i = n_chain;
        while (i > 0) {
            i -= 1;
            var ee = pointerBase(v, enter, chain_buf[i], p);
            ee.related = old;
            ee.button = button;
            _ = try engine.emit(v, ee);
        }
    }
}

/// Mouse events don't go to disabled form controls (pointer events do).
pub fn disabledControl(n: *Node) bool {
    var x: ?*Node = n;
    while (x) |e| : (x = e.parent) {
        if (!e.isElement()) break;
        if (e.isHtml(.button) or e.isHtml(.input) or e.isHtml(.select) or e.isHtml(.textarea) or e.isHtml(.optgroup) or e.isHtml(.option) or e.isHtml(.fieldset)) {
            if (selector.isDisabledFormControl(e)) return true;
        }
    }
    return false;
}

pub fn pointerMove(v: *View, p: input.Pointer) !void {
    const ix = &v.ix;
    ix.mouse_last = p.kind != .touch;
    if (p.kind == .touch) return touch.touchMove(v, p);
    // (A touch moves nothing until it is down.)
    if (p.kind == .touch and ix.buttons == 0) return;
    ix.x = p.x;
    ix.y = p.y;
    const target = try elementAt(v, p.x, p.y);
    try updateHover(v, target, p, null);
    if (ix.buttons & input.Button.left.bit() != 0) if (ix.press_field) |pf| try editing.mouseDrag(v, pf, p);
    const t = target orelse return;
    var e = pointerBase(v, .pointermove, t, p);
    e.button = -1;
    _ = try engine.emit(v, e);
    var m = pointerBase(v, .mousemove, t, p);
    m.button = 0;
    _ = try engine.emit(v, m);
}

pub fn pointerLeave(v: *View) !void {
    const p: input.Pointer = .{ .x = v.ix.x, .y = v.ix.y };
    try updateHover(v, null, p, null);
}

/// The platform took a pointer (a touch became a system gesture): a touch
/// ends without a tap, and what it scrolled settles where it is.
pub fn pointerCancel(v: *View, id: u32) !void {
    const ix = &v.ix;
    for (ix.touches.items, 0..) |t, k| if (t.id == id) {
        _ = ix.touches.orderedRemove(k);
        if (t.panning) {
            if (t.scroller) |n| try ix.scroll_ended.append(v.gpa, n);
        } else if (t.handle == null) {
            const p: input.Pointer = .{ .id = id, .kind = .touch, .x = t.last[0], .y = t.last[1], .time = v.time };
            _ = try engine.emit(v, touch.touchEvent(.pointercancel, t.target, p, 0, 0));
            _ = try engine.emit(v, touch.touchEvent(.lostpointercapture, t.target, p, 0, 0));
            try touch.touchBoundary(v, t.target, p, false, 0);
        }
        return;
    };
    try pointerLeave(v);
}

/// The click count of a press: the host's, else consecutive presses of the
/// same button close in time and place.
pub fn clickCount(v: *View, p: input.Pointer) u8 {
    const ix = &v.ix;
    const now = p.time orelse v.time;
    const count: u8 = if (p.click_count) |c| c else blk: {
        const d = ix.last_down;
        const close = d.button == p.button and now - d.time <= 0.5 and @abs(p.x - d.x) <= 4 and @abs(p.y - d.y) <= 4;
        break :blk if (close) d.count +| 1 else 1;
    };
    ix.last_down = .{ .time = now, .x = p.x, .y = p.y, .button = p.button, .count = count };
    return count;
}

pub fn pointerDown(v: *View, p: input.Pointer) !void {
    const ix = &v.ix;
    ix.mouse_last = p.kind != .touch;
    if (p.kind == .touch) return touch.touchDown(v, p);
    // (The touch handles are for fingers.)
    try editing.hideHandle(v);
    ix.x = p.x;
    ix.y = p.y;
    const target = try elementAt(v, p.x, p.y);
    const bi = @intFromEnum(p.button);
    ix.buttons |= p.button.bit();
    // (Over/out for where the press is, without move events.)
    try updateHover(v, target, p, @intCast(bi));
    const count = clickCount(v, p);
    const t = target orelse return;
    ix.pressed[bi] = t;
    ix.press_count[bi] = count;
    var pd = pointerBase(v, .pointerdown, t, p);
    pd.button = @intCast(bi);
    const pd_prevented = try engine.emit(v, pd);
    var md_prevented = false;
    if (!disabledControl(t) and !pd_prevented) {
        var md = pointerBase(v, .mousedown, t, p);
        md.button = @intCast(bi);
        md.detail = count;
        md_prevented = try engine.emit(v, md);
    }
    ix.had_keyboard = false;
    ix.dismiss_pressed = v.doc.top_layer.items.len > 0;
    ix.dismiss_down = if (ix.dismiss_pressed) activation.clickedPopover(v, t) else null;
    if (p.button == .left) {
        if (!md_prevented) {
            // The focus moves to what was clicked (or the document).
            const r = v.rendering() orelse return;
            const ft = focus_mod.clickFocusTarget(t, r);
            if (ft != ix.focus) try activation.setFocus(v, ft, .mouse);
            if (ft) |fe| if (editing.isField(fe) and ix.focus == fe) try editing.mouseDown(v, fe, p, count);
            // A drop-down <select> opens its list (the host shows it).
            if (keyboard.selectOf(t)) |sel| {
                _ = try engine.emit(v, .{ .type = .picker, .target = sel });
            }
        }
        ix.nav_start = t;
        var st = v.state;
        st.active = t;
        st.active_control = labelControlOf(v, t);
        v.setState(st);
    }
}

pub fn pointerUp(v: *View, p: input.Pointer) !void {
    const ix = &v.ix;
    ix.mouse_last = p.kind != .touch;
    if (p.kind == .touch) return touch.touchUp(v, p);
    ix.x = p.x;
    ix.y = p.y;
    const target = try elementAt(v, p.x, p.y);
    const bi = @intFromEnum(p.button);
    ix.buttons &= ~p.button.bit();
    try updateHover(v, target, p, @intCast(bi));
    const pressed = ix.pressed[bi];
    const count = ix.press_count[bi];
    ix.pressed[bi] = null;
    defer if (p.button == .left) {
        var st = v.state;
        st.active = null;
        st.active_control = null;
        v.setState(st);
    };
    const t = target orelse return;
    var pu = pointerBase(v, .pointerup, t, p);
    pu.button = @intCast(bi);
    _ = try engine.emit(v, pu);
    if (!disabledControl(t)) {
        var mu = pointerBase(v, .mouseup, t, p);
        mu.button = @intCast(bi);
        mu.detail = count;
        _ = try engine.emit(v, mu);
    }
    if (ix.dismiss_pressed) {
        ix.dismiss_pressed = false;
        const up = activation.clickedPopover(v, t);
        if (up == ix.dismiss_down) try activation.hidePopoversAbove(v, up);
    }
    // (The select event of a text selection comes after the click.)
    const clicked = releaseClick(v, p, t, pressed, count);
    if (p.button == .left) if (ix.press_field) |pf| try editing.mouseUp(v, pf);
    return clicked;
}

/// The click (or auxclick and contextmenu) of a button released over `t`,
/// pressed on `pressed`.
fn releaseClick(v: *View, p: input.Pointer, t: *Node, pressed: ?*Node, count: u8) !void {
    const bi = @intFromEnum(p.button);
    const pn = pressed orelse return;
    // Pressed on one element and released on another: their common
    // ancestor is clicked.
    const ct = touch.commonAncestor(pn, t) orelse return;
    if (disabledControl(ct)) return;
    if (p.button == .left) {
        var c = pointerBase(v, .click, ct, p);
        c.detail = count;
        try activation.click(v, c);
        if (count == 2) {
            var dc = pointerBase(v, .dblclick, ct, p);
            dc.detail = count;
            _ = try engine.emit(v, dc);
        }
    } else {
        var ac = pointerBase(v, .auxclick, ct, p);
        ac.button = @intCast(bi);
        ac.detail = count;
        _ = try engine.emit(v, ac);
        if (p.button == .right) {
            var cm = pointerBase(v, .contextmenu, t, p);
            cm.button = @intCast(bi);
            _ = try engine.emit(v, cm);
        }
    }
}
