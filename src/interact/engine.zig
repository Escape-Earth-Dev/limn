//! The interaction engine: turns input (input.zig) into what a browser does
//! with it: hit testing, :hover and :active, the DOM events in the order
//! Chromium dispatches them (event.zig), focus changes, and the default
//! actions of HTML elements (checkboxes, radio buttons, labels, <details>,
//! buttons and forms, links, keyboard activation, Tab navigation). Events go
//! to the view's queue; a listener can cancel default actions as they are
//! dispatched.
//!
//! This file holds the event queue and scroll animations; the rest is in
//! pointer.zig (the mouse), touch.zig, keyboard.zig and activation.zig
//! (focus and default actions).

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const input = @import("input.zig");
const ev = @import("event.zig");
const Event = ev.Event;
const focus_mod = @import("focus.zig");
const editing = @import("editing.zig");
const Box = @import("../layout/box.zig").Box;
const View = @import("../view.zig").View;
const fling = @import("fling.zig");
const touch = @import("touch.zig");
const pointer = @import("pointer.zig");
const activation = @import("activation.zig");
const keyboard = @import("keyboard.zig");

/// A scroll animation (keyboard scrolling eases; a fling decays).
const ScrollAnim = struct {
    node: *Node,
    from: [2]f32,
    to: [2]f32,
    start: f64,
    dur: f64,
    /// A fling: `to` is its velocity (px/s); it slows down.
    fling: bool = false,
};

/// (Errors of the click/activation recursion.)
pub const Error = anyerror;

/// How the focus moved (for :focus-visible).
pub const FocusCause = enum { mouse, keyboard, script };

pub const Interaction = struct {
    /// Events since the host last cleared them.
    events: std.ArrayList(Event) = .empty,
    /// Their strings (keys, codes, text, values).
    strings: std.ArrayList([]u8) = .empty,
    /// Events queued as tasks (e.g. toggle), dispatched at the next
    /// frame, and ones dispatched before the next input (select).
    tasks: std.ArrayList(Event) = .empty,
    soon: std.ArrayList(Event) = .empty,
    listener: ?ev.Listener = null,

    /// The element under the mouse (or pen), and where it is.
    hover: ?*Node = null,
    x: f32 = -1,
    y: f32 = -1,
    /// MouseEvent.buttons: the buttons held down.
    buttons: u8 = 0,
    /// The target of the press of each button (for click and auxclick).
    pressed: [5]?*Node = @splat(null),
    /// The click count of the press of each button.
    press_count: [5]u8 = @splat(0),
    last_down: struct { time: f64 = -1e9, x: f32 = 0, y: f32 = 0, button: input.Button = .left, count: u8 = 0 } = .{},
    /// The focused element (null: the document), and whether keyboard use
    /// shows it (:focus-visible).
    focus: ?*Node = null,
    focus_visible: bool = false,
    /// Where sequential navigation starts when nothing is focused: where
    /// the user last clicked.
    nav_start: ?*Node = null,
    /// The element Space was pressed on (activated when it is released).
    space_target: ?*Node = null,
    mods: input.Modifiers = .{},
    /// The last pointer input was a mouse (or pen): what scrolls under it
    /// changes the hover (not after touch input).
    mouse_last: bool = true,
    /// Type-to-select in a <select>: what was typed and when.
    typeahead: [32]u8 = @splat(0),
    typeahead_len: usize = 0,
    typeahead_time: f64 = -10,
    typeahead_select: ?*Node = null,
    /// Light dismiss: the popover the press was in (or invoked; null: none,
    /// the document), and whether there was a press.
    dismiss_down: ?*Node = null,
    dismiss_pressed: bool = false,
    /// The last hit test was over a ::backdrop (nothing is :hover); the
    /// hovered element is hovered through its ::backdrop.
    over_backdrop: bool = false,
    hover_backdrop: bool = false,
    /// A key was pressed since the last pointer press (focus moved by the
    /// application then shows: :focus-visible).
    had_keyboard: bool = false,
    /// The top layer changed: what is under the mouse changes at the frame.
    rehover: bool = false,
    /// Inside a form submission: focusout and focusin wait until it ends
    /// (as in Chromium, where they are scoped events).
    scoped_depth: u8 = 0,
    scoped: std.ArrayList(Event) = .empty,
    /// Text selection with the mouse: the field pressed, the one being
    /// selected in (while the button is down), where the press was, and a
    /// press inside the selection (collapsed there at release unless the
    /// pointer moves).
    press_field: ?*Node = null,
    selecting: ?*Node = null,
    /// The field showing the touch caret handle, and when it goes by itself
    /// (editing.showHandle).
    handle_field: ?*Node = null,
    handle_hide_at: ?f64 = null,
    select_from: [2]f32 = .{ 0, 0 },
    pending_collapse: ?u32 = null,
    /// Scroll animations running, and the scroll containers that scrolled
    /// since the last frame (scroll events go to them at the frame).
    scroll_anims: std.ArrayList(ScrollAnim) = .empty,
    scrolled: std.ArrayList(*Node) = .empty,
    /// Scroll containers whose scrolling stopped (scrollend at the frame).
    scroll_ended: std.ArrayList(*Node) = .empty,
    touches: std.ArrayList(touch.Touch) = .empty,

    pub fn deinit(ix: *Interaction, gpa: Allocator) void {
        ix.scroll_anims.deinit(gpa);
        ix.scrolled.deinit(gpa);
        ix.scroll_ended.deinit(gpa);
        ix.touches.deinit(gpa);
        ix.clear(gpa);
        ix.events.deinit(gpa);
        ix.strings.deinit(gpa);
        ix.tasks.deinit(gpa);
        ix.soon.deinit(gpa);
        ix.scoped.deinit(gpa);
    }

    /// Forgets the queued events (and their strings).
    pub fn clear(ix: *Interaction, gpa: Allocator) void {
        for (ix.strings.items) |s| gpa.free(s);
        ix.strings.clearRetainingCapacity();
        ix.events.clearRetainingCapacity();
    }

    /// A node is leaving the document: nothing may point into it.
    pub fn nodeRemoved(ix: *Interaction, n: *Node) void {
        const inside = struct {
            fn f(root: *Node, x: ?*Node) bool {
                return if (x) |y| root.isInclusiveAncestorOf(y) else false;
            }
        }.f;
        if (inside(n, ix.hover)) ix.hover = n.parent;
        if (inside(n, ix.typeahead_select)) ix.typeahead_select = null;
        for (&ix.pressed) |*p| if (inside(n, p.*)) {
            p.* = null;
        };
        if (inside(n, ix.focus)) {
            // (Its caret isn't drawn should it come back.)
            if (ix.focus.?.asElement().?.form) |f| f.focused = false;
            ix.focus = null;
            ix.focus_visible = false;
        }
        if (inside(n, ix.handle_field)) ix.handle_field = null;
        if (inside(n, ix.nav_start)) ix.nav_start = n.parent;
        if (inside(n, ix.space_target)) ix.space_target = null;
        if (inside(n, ix.press_field)) {
            ix.press_field = null;
            ix.pending_collapse = null;
        }
        // A touch on what went is no tap (nor a caret's drag); one panning
        // goes on (as the chat's pages go under a finger) unless what it
        // scrolls went.
        var k: usize = 0;
        while (k < ix.touches.items.len) {
            const t = &ix.touches.items[k];
            if (inside(n, t.scroller)) t.scroller = null;
            if (inside(n, t.target) or inside(n, t.caret_field)) {
                if (!t.panning or t.caret_field != null) {
                    _ = ix.touches.orderedRemove(k);
                    continue;
                }
                t.target = n.parent.?;
            }
            k += 1;
        }
        k = 0;
        while (k < ix.scroll_anims.items.len) {
            if (inside(n, ix.scroll_anims.items[k].node)) {
                _ = ix.scroll_anims.orderedRemove(k);
            } else k += 1;
        }
        k = 0;
        while (k < ix.scroll_ended.items.len) {
            if (inside(n, ix.scroll_ended.items[k])) {
                _ = ix.scroll_ended.orderedRemove(k);
            } else k += 1;
        }
        if (inside(n, ix.selecting)) ix.selecting = null;
    }
};

pub fn dupe(v: *View, s: []const u8) ![]const u8 {
    if (s.len == 0) return "";
    const c = try v.gpa.dupe(u8, s);
    errdefer v.gpa.free(c);
    try v.ix.strings.append(v.gpa, c);
    return c;
}

/// Dispatches an event (for the editing module).
pub fn dispatch(v: *View, e: Event) !bool {
    return emit(v, e);
}

/// A copy of a string owned with the queued events.
pub fn dupeString(v: *View, s: []const u8) ![]const u8 {
    return dupe(v, s);
}

/// An event dispatched before the next input (after the current one's).
pub fn queueSoon(v: *View, e: Event) !void {
    try v.ix.soon.append(v.gpa, e);
}

/// An event dispatched at the next frame (a task).
pub fn queueTask(v: *View, e: Event) !void {
    try v.ix.tasks.append(v.gpa, e);
}

/// The focus a modal dialog takes when it opens: its autofocus element,
/// else its first focusable element, else the dialog itself.
pub fn dialogFocus(v: *View, dialog: *Node) !void {
    const r = v.rendering() orelse return;
    var first: ?*Node = null;
    var it: ?*Node = dialog.first_child;
    while (it) |n| : (it = n.nextInTree(dialog)) {
        const e = n.asElement() orelse continue;
        if (!focus_mod.isFocusable(n, r)) continue;
        if (e.hasAttribute("autofocus")) {
            first = n;
            break;
        }
        if (first == null) first = n;
    }
    try activation.setFocus(v, first orelse dialog, .script);
}

/// Dispatches an event: the listener sees it, then it is queued. Returns
/// whether its default action was prevented.
pub fn emit(v: *View, e_in: Event) !bool {
    var e = e_in;
    if (v.ix.listener) |l| {
        const r = l.handle(l.ptr, &e);
        if (r.prevent_default and e.type.cancelable()) e.prevented = true;
    }
    try v.ix.events.append(v.gpa, e);
    // A control bound with data-model: the model's new value.
    if (e.type == .input) if (e.target.asElement()) |te| if (te.getAttribute("data-model")) |raw| {
        const key = std.mem.trim(u8, raw, " \t\n\r!");
        const checkable = e.target.isHtml(.input) and (activation.typeIs(te, "checkbox") or activation.typeIs(te, "radio"));
        const val = if (checkable) (if (te.isChecked()) "true" else "false") else try dupe(v, v.controlValue(e.target));
        var me: Event = .{ .type = .model, .target = e.target, .value = try dupe(v, key), .data = val };
        if (v.ix.listener) |l| _ = l.handle(l.ptr, &me);
        try v.ix.events.append(v.gpa, me);
    };
    return e.prevented;
}

/// Handles one input.
pub fn handle(v: *View, in: input.Input) !void {
    switch (in) {
        .pointer_move => |p| try pointer.pointerMove(v, p),
        .pointer_down => |p| try pointer.pointerDown(v, p),
        .pointer_up => |p| try pointer.pointerUp(v, p),
        .pointer_leave => try pointer.pointerLeave(v),
        .pointer_cancel => |id| try pointer.pointerCancel(v, id),
        .key_down => |k| try keyboard.keyDown(v, k),
        .key_up => |k| try keyboard.keyUp(v, k),
        .text => |t| try keyboard.textInput(v, t),
        .wheel => |w| try keyboard.wheel(v, w),
        .window_focus, .composition, .composition_end => {},
        .paste => |t| if (v.ix.focus) |f| if (editing.isField(f)) try editing.paste(v, f, t),
        .replace_text => |r| if (v.ix.focus) |f| if (editing.isField(f)) try editing.replaceText(v, f, r),
    }
    while (v.ix.soon.items.len > 0) {
        const e = v.ix.soon.orderedRemove(0);
        _ = try emit(v, e);
    }
}

/// What happens at a rendering opportunity (View.frame()), as browsers do
/// it: scroll animations advance, scroll events go to what scrolled (with
/// scrollend when it stopped), and the events queued as tasks by default
/// actions (toggle) are dispatched.
pub fn runTasks(v: *View) !void {
    try advanceScrolls(v);
    const ix = &v.ix;
    // Content moved under the mouse: what it is over changes (boundary
    // events, as for a move, without move events).
    if ((ix.scrolled.items.len > 0 or ix.rehover) and ix.hover != null and ix.x >= 0 and ix.mouse_last) {
        const target = try pointer.elementAt(v, ix.x, ix.y);
        try pointer.updateHover(v, target, .{ .x = ix.x, .y = ix.y }, null);
    }
    var i: usize = 0;
    while (i < ix.scrolled.items.len) : (i += 1) {
        const n = ix.scrolled.items[i];
        const target: *Node = if (n == v.doc.documentElement()) v.doc.root() else n;
        _ = try emit(v, .{ .type = .scroll, .target = target });
        const moving = for (ix.scroll_anims.items) |a| {
            if (a.node == n) break true;
        } else false;
        const panning = for (ix.touches.items) |t| {
            if (t.scroller == n) break true;
        } else false;
        if (!moving and !panning) _ = try emit(v, .{ .type = .scrollend, .target = target });
    }
    for (ix.scroll_ended.items) |n| {
        const scrolled_now = for (ix.scrolled.items) |x| {
            if (x == n) break true;
        } else false;
        const moving = for (ix.scroll_anims.items) |a| {
            if (a.node == n) break true;
        } else false;
        if (scrolled_now or moving) continue;
        const target: *Node = if (n == v.doc.documentElement()) v.doc.root() else n;
        _ = try emit(v, .{ .type = .scrollend, .target = target });
    }
    ix.scroll_ended.clearRetainingCapacity();
    ix.scrolled.clearRetainingCapacity();
    ix.rehover = false;
    while (ix.tasks.items.len > 0) {
        const e = ix.tasks.orderedRemove(0);
        _ = try emit(v, e);
    }
}

/// A scroll container scrolled (its scroll event comes at the frame).
pub fn noteScrolled(v: *View, n: *Node) !void {
    for (v.ix.scrolled.items) |x| if (x == n) return;
    try v.ix.scrolled.append(v.gpa, n);
}

fn easeInOut(t: f64) f64 {
    // cubic-bezier(0.42, 0, 0.58, 1), close enough: smoothstep.
    return t * t * (3 - 2 * t);
}

/// Moves the scroll animations to the view's time.
fn advanceScrolls(v: *View) !void {
    const ix = &v.ix;
    var i: usize = 0;
    while (i < ix.scroll_anims.items.len) {
        const a = ix.scroll_anims.items[i];
        const t = v.time - a.start;
        var done = false;
        var pos: [2]f32 = .{ 0, 0 };
        if (a.fling) {
            const speed: f64 = @sqrt(a.to[0] * a.to[0] + a.to[1] * a.to[1]);
            const dur = fling.duration(speed);
            const p = if (dur <= 0) 1 else std.math.clamp(t / dur, 0, 1);
            const d = fling.distance(speed) * fling.progress(p) / @max(speed, 1e-6);
            pos = .{ a.from[0] + @as(f32, @floatCast(a.to[0] * d)), a.from[1] + @as(f32, @floatCast(a.to[1] * d)) };
            done = p >= 1;
        } else {
            const p: f64 = if (a.dur <= 0) 1 else std.math.clamp(t / a.dur, 0, 1);
            const e = easeInOut(p);
            pos = .{ a.from[0] + @as(f32, @floatCast((a.to[0] - a.from[0]) * e)), a.from[1] + @as(f32, @floatCast((a.to[1] - a.from[1]) * e)) };
            done = p >= 1;
        }
        if (done) _ = ix.scroll_anims.orderedRemove(i) else i += 1;
        try v.setScroll(a.node, pos[0], pos[1]);
        // Stuck at an end, in every direction it moves in (where it would
        // go is beyond where it can): the animation is over. (Not merely
        // unmoved: several frames can come at one time.)
        const after = v.scrollOffset(a.node);
        const moves_x = if (a.fling) a.to[0] != 0 else a.to[0] != a.from[0];
        const moves_y = if (a.fling) a.to[1] != 0 else a.to[1] != a.from[1];
        const stuck_x = @abs(after[0] - pos[0]) > 0.5;
        const stuck_y = @abs(after[1] - pos[1]) > 0.5;
        if (!done and (moves_x or moves_y) and (!moves_x or stuck_x) and (!moves_y or stuck_y)) {
            for (ix.scroll_anims.items, 0..) |x, k| if (x.node == a.node) {
                _ = ix.scroll_anims.orderedRemove(k);
                break;
            };
            try noteScrolled(v, a.node);
        }
        if (done) try noteScrolled(v, a.node);
    }
}

pub fn stopAnim(v: *View, n: *Node) void {
    for (v.ix.scroll_anims.items, 0..) |a, k| if (a.node == n) {
        _ = v.ix.scroll_anims.orderedRemove(k);
        return;
    };
}

/// Starts a smooth scroll of `n` to (x, y) (clamped).
pub fn smoothScroll(v: *View, n: *Node, x: f32, y: f32) !void {
    const from = v.scrollOffset(n);
    const max = v.maxScroll(n);
    const to: [2]f32 = .{ std.math.clamp(x, 0, max[0]), std.math.clamp(y, 0, max[1]) };
    stopAnim(v, n);
    if (to[0] == from[0] and to[1] == from[1]) return;
    try v.ix.scroll_anims.append(v.gpa, .{ .node = n, .from = from, .to = to, .start = v.time, .dur = 0.15 });
}

/// Where a running animation of `n` is going (else where it is).
pub fn scrollDestination(v: *View, n: *Node) [2]f32 {
    for (v.ix.scroll_anims.items) |a| if (a.node == n and !a.fling) return a.to;
    return v.scrollOffset(n);
}

pub fn boxOf(v: *View, n: ?*Node) ?*const Box {
    const res = v.layoutResult() orelse return null;
    var x = n;
    while (x) |e| : (x = e.parent) if (res.boxes.get(e)) |b| return b;
    return null;
}
