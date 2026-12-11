//! The interaction engine: turns input (input.zig) into what a browser does
//! with it: hit testing, :hover and :active, the DOM events in the order
//! Chromium dispatches them (event.zig), focus changes, and the default
//! actions of HTML elements (checkboxes, radio buttons, labels, <details>,
//! buttons and forms, links, keyboard activation, Tab navigation). Events go
//! to the view's queue; a listener can cancel default actions as they are
//! dispatched.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const input = @import("input.zig");
const ev = @import("event.zig");
const Event = ev.Event;
const EventType = ev.EventType;
const focus_mod = @import("focus.zig");
const editing = @import("editing.zig");
const scroll = @import("scroll.zig");
const Box = @import("../layout/box.zig").Box;

/// A scroll animation (keyboard scrolling eases; a fling decays).
pub const ScrollAnim = struct {
    node: *Node,
    from: [2]f32,
    to: [2]f32,
    start: f64,
    dur: f64,
    /// A fling: `to` is its velocity (px/s); it slows down.
    fling: bool = false,
};

/// A touch point being tracked.
const Touch = struct {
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
    samples: [8][3]f64 = undefined,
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

/// A fling as Android's OverScroller moves it: how far and how long
/// depend on the release speed (faster flings go disproportionately
/// further), and the position follows its spline, which keeps most of the
/// speed early and eases out.
const fling = struct {
    const inflexion = 0.35;
    const deceleration = @log(0.78) / @log(0.9);
    /// ViewConfiguration's scroll friction.
    const friction = 0.015;
    /// Gravity (m/s²) * inches per meter * px per inch (160 for dp) * 0.84.
    const physical = 9.80665 * 39.37 * 160.0 * 0.84;

    fn splineDeceleration(speed: f64) f64 {
        return @log(inflexion * speed / (friction * physical));
    }

    /// How long a fling at `speed` (px/s) lasts (s).
    fn duration(speed: f64) f64 {
        return @exp(splineDeceleration(speed) / (deceleration - 1));
    }

    /// How far it goes (px).
    fn distance(speed: f64) f64 {
        return friction * physical * @exp(deceleration / (deceleration - 1) * splineDeceleration(speed));
    }

    const samples = 100;
    /// The spline: the fraction of the distance covered at each fraction
    /// of the duration (Scroller's SPLINE_POSITION).
    const spline: [samples + 1]f64 = blk: {
        @setEvalBranchQuota(1_000_000);
        const start_tension = 0.5;
        const p1 = start_tension * inflexion;
        const p2 = 1.0 - 1.0 * (1.0 - inflexion);
        var table: [samples + 1]f64 = undefined;
        var x_min: f64 = 0;
        for (0..samples) |i| {
            const alpha = @as(f64, @floatFromInt(i)) / samples;
            var x_max: f64 = 1;
            var x: f64 = 0;
            var coef: f64 = 0;
            while (true) {
                x = x_min + (x_max - x_min) / 2;
                coef = 3 * x * (1 - x);
                const tx = coef * ((1 - x) * p1 + x * p2) + x * x * x;
                if (@abs(tx - alpha) < 1e-5) break;
                if (tx > alpha) x_max = x else x_min = x;
            }
            table[i] = coef * ((1 - x) * start_tension + x) + x * x * x;
        }
        table[samples] = 1;
        break :blk table;
    };

    /// The fraction of its distance a fling has gone at fraction `p` of
    /// its duration.
    fn progress(p: f64) f64 {
        if (p >= 1) return 1;
        const f = p * samples;
        const i: usize = @intFromFloat(@floor(f));
        return spline[i] + (spline[i + 1] - spline[i]) * (f - @floor(f));
    }
};

test "flings go further the harder they are" {
    // Android's numbers: a 2000 dp/s fling lasts about 0.9 s and goes about
    // 650 dp; an 8000 dp/s one about 2.6 s and 7000 dp.
    try std.testing.expectApproxEqAbs(@as(f64, 0.93), fling.duration(2000), 0.05);
    try std.testing.expectApproxEqAbs(@as(f64, 650), fling.distance(2000), 30);
    try std.testing.expect(fling.distance(8000) > 6500);
    try std.testing.expectApproxEqAbs(@as(f64, 0), fling.progress(0), 1e-3);
    try std.testing.expectEqual(@as(f64, 1), fling.progress(1));
    // Most of the way in the first half.
    try std.testing.expect(fling.progress(0.5) > 0.7);
}
const selector = @import("../css/selector.zig");
const control_layout = @import("../layout/control.zig");
const View = @import("../view.zig").View;

/// (Errors of the click/activation recursion.)
const Error = anyerror;

/// How the focus moved (for :focus-visible).
pub const FocusCause = enum { mouse, keyboard, script };

pub const Interaction = struct {
    /// Events since the host last cleared them.
    events: std.ArrayListUnmanaged(Event) = .empty,
    /// Their strings (keys, codes, text, values).
    strings: std.ArrayListUnmanaged([]u8) = .empty,
    /// Events queued as tasks (e.g. toggle), dispatched at the next
    /// frame, and ones dispatched before the next input (select).
    tasks: std.ArrayListUnmanaged(Event) = .empty,
    soon: std.ArrayListUnmanaged(Event) = .empty,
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
    typeahead: [32]u8 = undefined,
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
    scoped: std.ArrayListUnmanaged(Event) = .empty,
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
    scroll_anims: std.ArrayListUnmanaged(ScrollAnim) = .empty,
    scrolled: std.ArrayListUnmanaged(*Node) = .empty,
    /// Scroll containers whose scrolling stopped (scrollend at the frame).
    scroll_ended: std.ArrayListUnmanaged(*Node) = .empty,
    touches: std.ArrayListUnmanaged(Touch) = .empty,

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

fn dupe(v: *View, s: []const u8) ![]const u8 {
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
    try setFocus(v, first orelse dialog, .script);
}

/// Dispatches an event: the listener sees it, then it is queued. Returns
/// whether its default action was prevented.
fn emit(v: *View, e_in: Event) !bool {
    var e = e_in;
    if (v.ix.listener) |l| {
        const r = l.handle(l.ptr, &e);
        if (r.prevent_default and e.type.cancelable()) e.prevented = true;
    }
    try v.ix.events.append(v.gpa, e);
    // A control bound with data-model: the model's new value.
    if (e.type == .input) if (e.target.asElement()) |te| if (te.getAttribute("data-model")) |raw| {
        const key = std.mem.trim(u8, raw, " \t\n\r!");
        const checkable = e.target.isHtml(.input) and (typeIs(te, "checkbox") or typeIs(te, "radio"));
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
        .pointer_move => |p| try pointerMove(v, p),
        .pointer_down => |p| try pointerDown(v, p),
        .pointer_up => |p| try pointerUp(v, p),
        .pointer_leave => try pointerLeave(v),
        .pointer_cancel => |id| try pointerCancel(v, id),
        .key_down => |k| try keyDown(v, k),
        .key_up => |k| try keyUp(v, k),
        .text => |t| try textInput(v, t),
        .wheel => |w| try wheel(v, w),
        .window_focus => |f| try windowFocus(v, f),
        .composition, .composition_end => {},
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
        const target = try elementAt(v, ix.x, ix.y);
        try updateHover(v, target, .{ .x = ix.x, .y = ix.y }, null);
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
        var pos: [2]f32 = undefined;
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
fn smoothScroll(v: *View, n: *Node, x: f32, y: f32) !void {
    const from = v.scrollOffset(n);
    const max = v.maxScroll(n);
    const to: [2]f32 = .{ std.math.clamp(x, 0, max[0]), std.math.clamp(y, 0, max[1]) };
    stopAnim(v, n);
    if (to[0] == from[0] and to[1] == from[1]) return;
    try v.ix.scroll_anims.append(v.gpa, .{ .node = n, .from = from, .to = to, .start = v.time, .dur = 0.15 });
}

/// Where a running animation of `n` is going (else where it is).
fn scrollDestination(v: *View, n: *Node) [2]f32 {
    for (v.ix.scroll_anims.items) |a| if (a.node == n and !a.fling) return a.to;
    return v.scrollOffset(n);
}

fn boxOf(v: *View, n: ?*Node) ?*const Box {
    const res = v.layoutResult() orelse return null;
    var x = n;
    while (x) |e| : (x = e.parent) if (res.boxes.get(e)) |b| return b;
    return null;
}

// ----------------------------------------------------------------------
// Pointers

/// The element under a viewport point (the layout brought up to date).
fn elementAt(v: *View, x: f32, y: f32) !?*Node {
    try v.flush();
    const h = v.hitTest(x, y) orelse {
        v.ix.over_backdrop = false;
        return null;
    };
    v.ix.over_backdrop = h.backdrop;
    return h.element;
}

fn pointerBase(v: *View, t: EventType, target: *Node, p: input.Pointer) Event {
    return .{ .type = t, .target = target, .pointer_id = p.id, .pointer_type = p.kind, .x = p.x, .y = p.y, .buttons = v.ix.buttons, .mods = p.mods };
}

/// Boundary events and :hover for a new element under the pointer.
/// `button`: the button pressed or released when the pointer got there
/// with a press or release (null: it moved).
fn updateHover(v: *View, target: ?*Node, p: input.Pointer, button: ?i8) !void {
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
    try boundary(v, old, target, p, true, button orelse -1, gone);
    try boundary(v, old, target, p, false, 0, gone);
    var st = v.state;
    st.hover = if (ix.over_backdrop) null else target;
    // (The control of a hovered label is hovered too.)
    st.hover_control = if (target) |t| labelControlOf(v, t) else null;
    v.setState(st);
}

/// The control labelled by the nearest label around `n` (inclusive).
fn labelControlOf(v: *View, n: *Node) ?*Node {
    var x: ?*Node = n;
    while (x) |p| : (x = p.parent) {
        if (!p.isElement()) return null;
        if (p.isHtml(.label)) return labeledControl(v, p);
    }
    return null;
}

/// out, leave, over and enter events (pointer or mouse ones) for the
/// pointer moving from `old` to `new`.
fn boundary(v: *View, old: ?*Node, new: ?*Node, p: input.Pointer, pointer: bool, button: i8, no_out: bool) !void {
    const out: EventType = if (pointer) .pointerout else .mouseout;
    const leave: EventType = if (pointer) .pointerleave else .mouseleave;
    const over: EventType = if (pointer) .pointerover else .mouseover;
    const enter: EventType = if (pointer) .pointerenter else .mouseenter;
    if (old) |a| {
        if (!no_out) {
            var e = pointerBase(v, out, a, p);
            e.related = new;
            e.button = button;
            _ = try emit(v, e);
        }
        var x: ?*Node = a;
        while (x) |n| : (x = n.parent) {
            if (!n.isElement()) break;
            if (new) |b| if (n.isInclusiveAncestorOf(b)) break;
            var le = pointerBase(v, leave, n, p);
            le.related = new;
            le.button = button;
            _ = try emit(v, le);
        }
    }
    if (new) |b| {
        var e = pointerBase(v, over, b, p);
        e.related = old;
        e.button = button;
        _ = try emit(v, e);
        // Entered elements, outermost first.
        var chain: [256]*Node = undefined;
        var n_chain: usize = 0;
        var x: ?*Node = b;
        while (x) |n| : (x = n.parent) {
            if (!n.isElement()) break;
            if (old) |a| if (n.isInclusiveAncestorOf(a)) break;
            if (n_chain < chain.len) {
                chain[n_chain] = n;
                n_chain += 1;
            }
        }
        var i = n_chain;
        while (i > 0) {
            i -= 1;
            var ee = pointerBase(v, enter, chain[i], p);
            ee.related = old;
            ee.button = button;
            _ = try emit(v, ee);
        }
    }
}

/// Mouse events don't go to disabled form controls (pointer events do).
fn disabledControl(n: *Node) bool {
    var x: ?*Node = n;
    while (x) |e| : (x = e.parent) {
        if (!e.isElement()) break;
        if (e.isHtml(.button) or e.isHtml(.input) or e.isHtml(.select) or e.isHtml(.textarea) or e.isHtml(.optgroup) or e.isHtml(.option) or e.isHtml(.fieldset)) {
            if (selector.isDisabledFormControl(e)) return true;
        }
    }
    return false;
}

fn pointerMove(v: *View, p: input.Pointer) !void {
    const ix = &v.ix;
    ix.mouse_last = p.kind != .touch;
    if (p.kind == .touch) return touchMove(v, p);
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
    _ = try emit(v, e);
    var m = pointerBase(v, .mousemove, t, p);
    m.button = 0;
    _ = try emit(v, m);
}

fn pointerLeave(v: *View) !void {
    const p: input.Pointer = .{ .x = v.ix.x, .y = v.ix.y };
    try updateHover(v, null, p, null);
}

/// The platform took a pointer (a touch became a system gesture): a touch
/// ends without a tap, and what it scrolled settles where it is.
fn pointerCancel(v: *View, id: u32) !void {
    const ix = &v.ix;
    for (ix.touches.items, 0..) |t, k| if (t.id == id) {
        _ = ix.touches.orderedRemove(k);
        if (t.panning) {
            if (t.scroller) |n| try ix.scroll_ended.append(v.gpa, n);
        } else if (t.handle == null) {
            const p: input.Pointer = .{ .id = id, .kind = .touch, .x = t.last[0], .y = t.last[1], .time = v.time };
            _ = try emit(v, touchEvent(.pointercancel, t.target, p, 0, 0));
            _ = try emit(v, touchEvent(.lostpointercapture, t.target, p, 0, 0));
            try touchBoundary(v, t.target, p, false, 0);
        }
        return;
    };
    try pointerLeave(v);
}

/// The click count of a press: the host's, else consecutive presses of the
/// same button close in time and place.
fn clickCount(v: *View, p: input.Pointer) u8 {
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

fn pointerDown(v: *View, p: input.Pointer) !void {
    const ix = &v.ix;
    ix.mouse_last = p.kind != .touch;
    if (p.kind == .touch) return touchDown(v, p);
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
    const pd_prevented = try emit(v, pd);
    var md_prevented = false;
    if (!disabledControl(t) and !pd_prevented) {
        var md = pointerBase(v, .mousedown, t, p);
        md.button = @intCast(bi);
        md.detail = count;
        md_prevented = try emit(v, md);
    }
    ix.had_keyboard = false;
    ix.dismiss_pressed = v.doc.top_layer.items.len > 0;
    ix.dismiss_down = if (ix.dismiss_pressed) clickedPopover(v, t) else null;
    if (p.button == .left) {
        if (!md_prevented) {
            // The focus moves to what was clicked (or the document).
            const r = v.rendering() orelse return;
            const ft = focus_mod.clickFocusTarget(t, r);
            if (ft != ix.focus) try setFocus(v, ft, .mouse);
            if (ft) |fe| if (editing.isField(fe) and ix.focus == fe) try editing.mouseDown(v, fe, p, count);
            // A drop-down <select> opens its list (the host shows it).
            if (selectOf(t)) |sel| {
                _ = try emit(v, .{ .type = .picker, .target = sel });
            }
        }
        ix.nav_start = t;
        var st = v.state;
        st.active = t;
        st.active_control = labelControlOf(v, t);
        v.setState(st);
    }
}

fn pointerUp(v: *View, p: input.Pointer) !void {
    const ix = &v.ix;
    ix.mouse_last = p.kind != .touch;
    if (p.kind == .touch) return touchUp(v, p);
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
    _ = try emit(v, pu);
    if (!disabledControl(t)) {
        var mu = pointerBase(v, .mouseup, t, p);
        mu.button = @intCast(bi);
        mu.detail = count;
        _ = try emit(v, mu);
    }
    if (ix.dismiss_pressed) {
        ix.dismiss_pressed = false;
        const up = clickedPopover(v, t);
        if (up == ix.dismiss_down) try hidePopoversAbove(v, up);
    }
    // (The select event of a text selection comes after the click.)
    defer if (p.button == .left) if (ix.press_field) |pf| editing.mouseUp(v, pf) catch {};
    const pn = pressed orelse return;
    // Pressed on one element and released on another: their common
    // ancestor is clicked.
    const ct = commonAncestor(pn, t) orelse return;
    if (disabledControl(ct)) return;
    if (p.button == .left) {
        var c = pointerBase(v, .click, ct, p);
        c.detail = count;
        try click(v, c);
        if (count == 2) {
            var dc = pointerBase(v, .dblclick, ct, p);
            dc.detail = count;
            _ = try emit(v, dc);
        }
    } else {
        var ac = pointerBase(v, .auxclick, ct, p);
        ac.button = @intCast(bi);
        ac.detail = count;
        _ = try emit(v, ac);
        if (p.button == .right) {
            var cm = pointerBase(v, .contextmenu, t, p);
            cm.button = @intCast(bi);
            _ = try emit(v, cm);
        }
    }
}

// ----------------------------------------------------------------------
// Touch: a touch point is a pointer of its own (pointer events with
// pointerType touch, captured by what it touched); a tap then produces the
// mouse events and click a mouse press would; a touch that moves past the
// slop pans what it is in instead (pointercancel), and flings when
// released moving fast.

fn touchEvent(t: EventType, target: *Node, p: input.Pointer, button: i8, buttons: u8) Event {
    return .{ .type = t, .target = target, .pointer_id = p.id, .pointer_type = .touch, .x = p.x, .y = p.y, .button = button, .buttons = buttons, .mods = p.mods };
}

/// The touch pointer arriving at `n` (over and enter events) or leaving it
/// (out and leave events).
fn touchBoundary(v: *View, n: *Node, p: input.Pointer, arrive: bool, buttons: u8) !void {
    if (arrive) {
        _ = try emit(v, touchEvent(.pointerover, n, p, 0, buttons));
        var chain: [256]*Node = undefined;
        var k: usize = 0;
        var x: ?*Node = n;
        while (x) |e| : (x = e.parent) if (e.isElement() and k < chain.len) {
            chain[k] = e;
            k += 1;
        };
        while (k > 0) {
            k -= 1;
            _ = try emit(v, touchEvent(.pointerenter, chain[k], p, 0, buttons));
        }
    } else {
        _ = try emit(v, touchEvent(.pointerout, n, p, 0, buttons));
        var x: ?*Node = n;
        while (x) |e| : (x = e.parent) if (e.isElement()) {
            _ = try emit(v, touchEvent(.pointerleave, e, p, 0, buttons));
        };
    }
}

fn findTouch(v: *View, id: u32) ?*Touch {
    for (v.ix.touches.items) |*t| if (t.id == id) return t;
    return null;
}

fn touchDown(v: *View, p: input.Pointer) !void {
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
    const target = try elementAt(v, p.x, p.y) orelse return;
    try touchBoundary(v, target, p, true, 1);
    _ = try emit(v, touchEvent(.pointerdown, target, p, 0, 1));
    var t: Touch = .{ .id = p.id, .start = .{ p.x, p.y }, .last = .{ p.x, p.y }, .target = target, .down_at = p.time orelse v.time };
    t.sample(p.x, p.y, p.time orelse v.time);
    try v.ix.touches.append(v.gpa, t);
}

fn touchMove(v: *View, p: input.Pointer) !void {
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
        _ = try emit(v, touchEvent(.gotpointercapture, t.target, p, -1, 1));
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
    _ = try emit(v, touchEvent(.pointermove, t.target, p, -1, 1));
    if (t.caret_field) |fe| return editing.caretTo(v, fe, p.x, p.y);
    if (dist <= touch_slop) return;
    // Held on a text field, then moved: the caret follows it from now on.
    if (now - t.down_at >= caret_hold) if (try caretDrag(v, t, p)) return;
    // It pans: the pointer is cancelled; what scrolls follows the finger
    // from where it left the slop.
    const res = v.layoutResult() orelse return;
    const sb = scroll.target(res, boxOf(v, t.target), -dx, -dy);
    t.panning = true;
    _ = try emit(v, touchEvent(.pointercancel, t.target, p, 0, 0));
    _ = try emit(v, touchEvent(.lostpointercapture, t.target, p, 0, 0));
    try touchBoundary(v, t.target, p, false, 0);
    const b = sb orelse return;
    const n = scroll.scrollElement(b) orelse return;
    t.scroller = n;
    stopAnim(v, n);
    const k = (dist - touch_slop) / dist;
    _ = try v.scrollBy(n, -dx * k, -dy * k);
}

/// A touch held on a text field starts moving its caret (the field is
/// focused). False: it isn't on one.
fn caretDrag(v: *View, t: *Touch, p: input.Pointer) !bool {
    const r = v.rendering() orelse return false;
    const fe = focus_mod.clickFocusTarget(t.target, r) orelse return false;
    if (!editing.isField(fe) or disabledControl(fe)) return false;
    if (v.ix.focus != fe) try setFocus(v, fe, .mouse);
    v.ix.press_field = null;
    v.ix.selecting = null;
    t.caret_field = fe;
    try editing.caretTo(v, fe, p.x, p.y);
    try editing.showHandle(v, fe, null);
    return true;
}

fn touchUp(v: *View, p: input.Pointer) !void {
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
        if (t.capture_pending) _ = try emit(v, touchEvent(.gotpointercapture, t.target, p, 0, 0));
        _ = try emit(v, touchEvent(.pointerup, t.target, p, 0, 0));
        _ = try emit(v, touchEvent(.lostpointercapture, t.target, p, 0, 0));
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
    if (t.capture_pending) _ = try emit(v, touchEvent(.gotpointercapture, target, p, 0, 0));
    _ = try emit(v, touchEvent(.pointerup, target, p, 0, 0));
    _ = try emit(v, touchEvent(.lostpointercapture, target, p, 0, 0));
    try touchBoundary(v, target, p, false, 0);
    if (now - t.down_at >= caret_hold) return longPress(v, target, p);
    // The mouse events of the tap (the mouse is where the finger was).
    const mp: input.Pointer = .{ .id = 1, .kind = .mouse, .x = p.x, .y = p.y, .button = .left, .mods = p.mods, .click_count = p.click_count, .time = p.time };
    ix.x = p.x;
    ix.y = p.y;
    if (ix.hover != target) {
        const old = ix.hover;
        ix.hover = target;
        try boundary(v, old, target, mp, false, 0, false);
        var st = v.state;
        st.hover = target;
        st.hover_control = labelControlOf(v, target);
        v.setState(st);
    }
    _ = try emit(v, pointerBase(v, .mousemove, target, mp));
    const count = clickCount(v, mp);
    ix.buttons |= 1;
    var md = pointerBase(v, .mousedown, target, mp);
    md.detail = count;
    const md_prevented = if (disabledControl(target)) false else try emit(v, md);
    if (!md_prevented) if (v.rendering()) |r| {
        const ft = focus_mod.clickFocusTarget(target, r);
        if (ft != ix.focus) try setFocus(v, ft, .mouse);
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
    if (disabledControl(target)) return;
    var mu = pointerBase(v, .mouseup, target, mp);
    mu.detail = count;
    _ = try emit(v, mu);
    var c = pointerBase(v, .click, target, mp);
    c.detail = count;
    c.pointer_type = .touch;
    try click(v, c);
    if (count == 2) {
        var dc = pointerBase(v, .dblclick, target, mp);
        dc.detail = count;
        _ = try emit(v, dc);
    }
}

/// A finger held on something, then lifted: on a text field, the word
/// there selected with its handles, and the text menu (contextmenu, which
/// the host shows); elsewhere, contextmenu (as browsers on phones).
fn longPress(v: *View, target: *Node, p: input.Pointer) !void {
    const mp: input.Pointer = .{ .id = 1, .kind = .mouse, .x = p.x, .y = p.y, .button = .left, .mods = p.mods, .time = p.time };
    if (v.rendering()) |r| if (focus_mod.clickFocusTarget(target, r)) |fe| if (editing.isField(fe) and !disabledControl(fe)) {
        if (v.ix.focus != fe) try setFocus(v, fe, .mouse);
        v.ix.press_field = null;
        v.ix.selecting = null;
        try editing.longPress(v, fe, p.x, p.y);
        try editing.showHandle(v, fe, null);
        return textMenu(v, fe, p);
    };
    var cm = pointerBase(v, .contextmenu, target, mp);
    cm.pointer_type = .touch;
    _ = try emit(v, cm);
}

/// The text menu for a field (contextmenu at it, from a touch: the host
/// shows its menu by View.selectionRect and runs View.editCommand).
fn textMenu(v: *View, field: *Node, p: input.Pointer) !void {
    const mp: input.Pointer = .{ .id = 1, .kind = .mouse, .x = p.x, .y = p.y, .button = .left, .mods = p.mods, .time = p.time };
    var cm = pointerBase(v, .contextmenu, field, mp);
    cm.pointer_type = .touch;
    _ = try emit(v, cm);
}

fn commonAncestor(a: *Node, b: *Node) ?*Node {
    var x: ?*Node = a;
    while (x) |n| : (x = n.parent) {
        if (n.isInclusiveAncestorOf(b)) return if (n.isElement()) n else null;
    }
    return null;
}

// ----------------------------------------------------------------------
// Focus

/// Moves the focus (blur/focusout, then focus/focusin events).
pub fn setFocus(v: *View, new: ?*Node, cause: FocusCause) !void {
    // (Not something the application took out meanwhile.)
    if (new) |n| if (!v.contains(n)) return;
    const ix = &v.ix;
    const old = ix.focus;
    // (Moved by the application: shows when the focus showed or keys were
    // used since the last press.)
    const visible = cause == .keyboard or (cause == .script and (ix.focus_visible or ix.had_keyboard));
    if (old == new) {
        if (visible and !ix.focus_visible) setFocusState(v, new, true);
        return;
    }
    // A text field edited since it was focused: change, before blur.
    if (old) |o| try changeOnBlur(v, o);
    ix.focus = new;
    setFocusState(v, new, visible);
    if (old) |o| if (editing.isField(o)) try editing.blurred(v, o);
    if (new) |n| if (editing.isField(n)) try editing.focused(v, n, cause == .keyboard);
    if (old) |o| {
        _ = try emit(v, .{ .type = .blur, .target = o, .related = new });
        try emitScoped(v, .{ .type = .focusout, .target = o, .related = new });
    }
    if (new) |n| {
        _ = try emit(v, .{ .type = .focus, .target = n, .related = old });
        try emitScoped(v, .{ .type = .focusin, .target = n, .related = old });
        try noteFocused(v, n);
        if (cause == .keyboard) try scrollIntoView(v, n);
    }
}

fn setFocusState(v: *View, n: ?*Node, visible: bool) void {
    v.ix.focus_visible = visible and n != null;
    var st = v.state;
    st.focus = n;
    st.focus_visible = v.ix.focus_visible;
    v.setState(st);
}

/// The value a text field has as it is focused (for change at blur).
fn noteFocused(v: *View, n: *Node) !void {
    if (!focus_mod.isTextEntry(n)) return;
    const f = try v.doc.formState(n);
    if (f.value_at_focus) |old| v.doc.heap().free(old);
    f.value_at_focus = try v.doc.heap().dupe(u8, v.controlValue(n));
}

fn changeOnBlur(v: *View, n: *Node) !void {
    const e = n.asElement() orelse return;
    const f = e.form orelse return;
    const before = f.value_at_focus orelse return;
    defer {
        v.doc.heap().free(before);
        f.value_at_focus = null;
    }
    if (!std.mem.eql(u8, before, v.controlValue(n))) _ = try emit(v, .{ .type = .change, .target = n });
}

// ----------------------------------------------------------------------
// Activation (what a click does)

const Pre = struct {
    /// The element whose activation behavior runs.
    el: ?*Node = null,
    /// Checkbox/radio state before the click (restored when cancelled).
    was_checked: bool = false,
    /// Radio: the button of the group that was checked.
    group_checked: ?*Node = null,
    changed: bool = false,
};

/// The nearest inclusive ancestor of `t` with an activation behavior.
fn activationTarget(t: *Node) ?*Node {
    var x: ?*Node = t;
    while (x) |n| : (x = n.parent) {
        if (!n.isElement()) return null;
        if (hasActivation(n)) return n;
    }
    return null;
}

fn typeIs(e: *const dom.Element, t: []const u8) bool {
    const val = e.getAttribute("type") orelse return false;
    return std.ascii.eqlIgnoreCase(val, t);
}

fn hasActivation(n: *Node) bool {
    const e = n.asElement() orelse return false;
    if (e.namespace != .html) return false;
    return switch (e.tag) {
        .a, .area => e.hasAttribute("href"),
        .button, .label => true,
        .input => typeIs(e, "checkbox") or typeIs(e, "radio") or typeIs(e, "submit") or typeIs(e, "reset") or typeIs(e, "button") or typeIs(e, "image"),
        .summary => focus_mod.isDetailsSummary(n),
        else => false,
    };
}

/// A click event and the activation behavior around it (checkboxes change
/// before the event, and back if it is cancelled).
fn click(v: *View, c: Event) Error!void {
    const act = activationTarget(c.target);
    var pre: Pre = .{ .el = act };
    if (act) |a| try preActivate(v, a, &pre);
    const prevented = try emit(v, c);
    if (prevented) {
        if (act) |a| cancelActivation(v, a, pre);
        return;
    }
    if (act) |a| try activate(v, a, c, pre);
    try dataAction(v, c.target);
}

fn preActivate(v: *View, a: *Node, pre: *Pre) !void {
    if (!a.isHtml(.input)) return;
    const e = a.asElement().?;
    if (typeIs(e, "checkbox")) {
        pre.was_checked = e.isChecked();
        try v.setChecked(a, !pre.was_checked);
        pre.changed = true;
    } else if (typeIs(e, "radio")) {
        pre.was_checked = e.isChecked();
        if (!pre.was_checked) {
            pre.group_checked = radioGroupChecked(v, a);
            try v.setChecked(a, true);
            pre.changed = true;
        }
    }
}

fn cancelActivation(v: *View, a: *Node, pre: Pre) void {
    if (!pre.changed) return;
    v.setChecked(a, pre.was_checked) catch {};
    if (pre.group_checked) |g| v.setChecked(g, true) catch {};
}

/// What Escape closes: the topmost modal dialog or auto popover.
fn closeWatcher(v: *View) ?dom.TopLayerEntry {
    var i = v.doc.top_layer.items.len;
    while (i > 0) {
        i -= 1;
        const entry = v.doc.top_layer.items[i];
        if (entry.kind == .modal) return entry;
        const pv = entry.node.asElement().?.getAttribute("popover") orelse continue;
        if (pv.len == 0 or std.ascii.eqlIgnoreCase(pv, "auto")) return entry;
    }
    return null;
}

/// The focus a popover takes when it shows: an autofocus element in it.
pub fn popoverFocus(v: *View, popover: *Node) !void {
    const r = v.rendering() orelse return;
    var it: ?*Node = popover;
    while (it) |n| : (it = n.nextInTree(popover)) {
        const e = n.asElement() orelse continue;
        if (e.hasAttribute("autofocus") and focus_mod.isFocusable(n, r)) return setFocus(v, n, .script);
    }
}

/// The topmost open popover a press on `t` is in, or whose invoking
/// button it is on (null: none).
fn clickedPopover(v: *View, t: *Node) ?*Node {
    var best: ?*Node = null;
    var best_i: usize = 0;
    const consider = struct {
        fn f(vv: *View, n: ?*Node, b: *?*Node, bi: *usize) void {
            const p = n orelse return;
            for (vv.doc.top_layer.items, 0..) |entry, i| if (entry.node == p and entry.kind == .popover) {
                if (b.* == null or i > bi.*) {
                    b.* = p;
                    bi.* = i;
                }
            };
        }
    }.f;
    var x: ?*Node = t;
    while (x) |n| : (x = n.parent) {
        const e = n.asElement() orelse break;
        consider(v, n, &best, &best_i);
        if (e.getAttribute("popovertarget")) |id| consider(v, v.elementById(id), &best, &best_i);
        if (e.getAttribute("commandfor")) |id| consider(v, v.elementById(id), &best, &best_i);
    }
    return best;
}

/// Hides the auto popovers above `p` in the top layer (all of them: null).
fn hidePopoversAbove(v: *View, p: ?*Node) !void {
    while (v.doc.top_layer.items.len > 0) {
        var i = v.doc.top_layer.items.len;
        var victim: ?*Node = null;
        while (i > 0) {
            i -= 1;
            const entry = v.doc.top_layer.items[i];
            if (p != null and entry.node == p.?) break;
            if (entry.kind != .popover) continue;
            const pv = entry.node.asElement().?.getAttribute("popover") orelse continue;
            if (pv.len != 0 and !std.ascii.eqlIgnoreCase(pv, "auto")) continue;
            victim = entry.node;
            break;
        }
        try v.hidePopoverFocus(victim orelse return, false);
    }
}

/// The form owner of a button that submits or resets it (a commandfor or
/// popovertarget on it does nothing then).
fn submitsForm(a: *Node) bool {
    const e = a.asElement().?;
    if (formOwner(a) == null) return false;
    if (a.isHtml(.button)) {
        const t = e.getAttribute("type") orelse return true;
        return std.ascii.eqlIgnoreCase(t, "submit") or std.ascii.eqlIgnoreCase(t, "reset") or !(std.ascii.eqlIgnoreCase(t, "button"));
    }
    return typeIs(e, "submit") or typeIs(e, "image") or typeIs(e, "reset");
}

/// A button's commandfor: the command event at the element it controls,
/// then the built-in command's action (dialogs, popovers).
fn invokeCommand(v: *View, button: *Node, target: *Node, command: []const u8) !void {
    const custom = command.len > 2 and command[0] == '-' and command[1] == '-';
    const te = target.asElement().?;
    const is_popover = te.hasAttribute("popover");
    const Cmd = enum { toggle_popover, show_popover, hide_popover, show_modal, close, request_close };
    const map = [_]struct { []const u8, Cmd }{
        .{ "toggle-popover", .toggle_popover }, .{ "show-popover", .show_popover }, .{ "hide-popover", .hide_popover },
        .{ "show-modal", .show_modal },         .{ "close", .close },               .{ "request-close", .request_close },
    };
    var cmd: ?Cmd = null;
    for (map) |m| if (std.ascii.eqlIgnoreCase(command, m[0])) {
        cmd = m[1];
    };
    if (!custom) {
        const c = cmd orelse return;
        const valid = switch (c) {
            .toggle_popover, .show_popover, .hide_popover => is_popover,
            .show_modal, .close, .request_close => target.isHtml(.dialog),
        };
        if (!valid) return;
    }
    if (try emit(v, .{ .type = .command, .target = target, .related = button, .value = try dupe(v, command) })) return;
    if (custom) return;
    const open = te.hasAttribute("open");
    switch (cmd.?) {
        .toggle_popover => try v.togglePopover(target),
        .show_popover => try v.showPopover(target),
        .hide_popover => try v.hidePopoverFocus(target, true),
        .show_modal => if (!open) try v.showModal(target),
        .close => if (open) try v.closeDialog(target, if (button.asElement().?.getAttribute("value")) |bv| bv else null),
        .request_close => if (open) try v.requestClose(target),
    }
}

fn activate(v: *View, a: *Node, c: Event, pre: Pre) Error!void {
    const e = a.asElement().?;
    // A button with commandfor runs its command on the element; one with
    // popovertarget toggles (shows, hides) its popover.
    if ((a.isHtml(.button) or a.isHtml(.input)) and !submitsForm(a)) {
        if (a.isHtml(.button)) if (e.getAttribute("commandfor")) |id| {
            if (v.elementById(id)) |target| try invokeCommand(v, a, target, e.getAttribute("command") orelse "");
            return;
        };
        if (e.getAttribute("popovertarget")) |id| {
            if (v.elementById(id)) |target| if (target.asElement().?.hasAttribute("popover")) {
                const action = e.getAttribute("popovertargetaction") orelse "toggle";
                if (std.ascii.eqlIgnoreCase(action, "show")) try v.showPopover(target) else if (std.ascii.eqlIgnoreCase(action, "hide")) try v.hidePopover(target) else try v.togglePopover(target);
            };
            return;
        }
    }
    switch (e.tag) {
        .input => {
            if (typeIs(e, "checkbox") or typeIs(e, "radio")) {
                if (pre.changed) {
                    _ = try emit(v, .{ .type = .input, .target = a });
                    _ = try emit(v, .{ .type = .change, .target = a });
                }
            } else if (typeIs(e, "submit") or typeIs(e, "image")) {
                if (formOwner(a)) |f| try submitFrom(v, f, a);
            } else if (typeIs(e, "reset")) {
                if (formOwner(a)) |f| try reset(v, f);
            }
        },
        .button => {
            const t = e.getAttribute("type") orelse "submit";
            if (std.ascii.eqlIgnoreCase(t, "reset")) {
                if (formOwner(a)) |f| try reset(v, f);
            } else if (!std.ascii.eqlIgnoreCase(t, "button")) {
                if (formOwner(a)) |f| try submitFrom(v, f, a);
            }
        },
        .label => {
            // Clicking the control itself (or something interactive inside
            // the label) does nothing more.
            const control = labeledControl(v, a) orelse return;
            if (control.isInclusiveAncestorOf(c.target)) return;
            if (interactiveBetween(c.target, a)) return;
            if (disabledControl(control)) return;
            const r = v.rendering();
            if (r) |rr| if (focus_mod.isFocusable(control, rr)) try setFocus(v, control, .mouse);
            var cc = c;
            cc.target = control;
            try click(v, cc);
        },
        .summary => {
            const details = a.parent.?;
            const was_open = details.asElement().?.hasAttribute("open");
            if (was_open) try v.removeAttribute(details, "open") else try v.setAttribute(details, "open", "");
            try v.ix.tasks.append(v.gpa, .{ .type = .toggle, .target = details, .value = if (was_open) "closed" else "open" });
        },
        .a, .area => {
            const href = e.getAttribute("href") orelse return;
            if (href.len > 0 and href[0] == '#') {
                var st = v.state;
                st.target = v.elementById(href[1..]);
                v.setState(st);
            }
            _ = try emit(v, .{ .type = .navigate, .target = a, .value = try dupe(v, href) });
        },
        else => {},
    }
}

/// An element with data-action on the click's path: Limn's action event.
fn dataAction(v: *View, t: *Node) !void {
    var x: ?*Node = t;
    while (x) |n| : (x = n.parent) {
        const e = n.asElement() orelse return;
        if (e.getAttribute("data-action")) |act| {
            if (disabledControl(n)) return;
            _ = try emit(v, .{ .type = .action, .target = n, .value = try dupe(v, act) });
            return;
        }
    }
}

/// Interactive content (other than the label's control) between the
/// click's target and the label.
fn interactiveBetween(t: *Node, label: *Node) bool {
    var x: ?*Node = t;
    while (x) |n| : (x = n.parent) {
        if (n == label) return false;
        if (n.isHtml(.a) or n.isHtml(.button) or n.isHtml(.input) or n.isHtml(.select) or n.isHtml(.textarea) or n.isHtml(.details)) return true;
    }
    return false;
}

fn labelable(n: *Node) bool {
    const e = n.asElement() orelse return false;
    if (e.namespace != .html) return false;
    return switch (e.tag) {
        .button, .meter, .output, .progress, .select, .textarea => true,
        .input => !typeIs(e, "hidden"),
        else => false,
    };
}

/// The control a label labels: its `for` element, else its first labelable
/// descendant.
pub fn labeledControl(v: *View, label: *Node) ?*Node {
    const e = label.asElement() orelse return null;
    if (e.getAttribute("for")) |id| {
        const t = v.elementById(id) orelse return null;
        return if (labelable(t)) t else null;
    }
    var it: ?*Node = label.first_child;
    while (it) |n| : (it = n.nextInTree(label)) if (labelable(n)) return n;
    return null;
}

/// The form an element belongs to: its `form` attribute's, else its
/// nearest ancestor form.
pub fn formOwner(n: *Node) ?*Node {
    var x = n.parent;
    while (x) |p| : (x = p.parent) if (p.isHtml(.form)) return p;
    return null;
}

/// The checked radio button of `r`'s group (other than `r`).
fn radioGroupChecked(v: *View, r: *Node) ?*Node {
    const name = r.asElement().?.getAttribute("name") orelse return null;
    const owner = formOwner(r);
    const root = owner orelse v.doc.root();
    var it: ?*Node = root.first_child;
    while (it) |n| : (it = n.nextInTree(root)) {
        if (n == r or !n.isHtml(.input)) continue;
        const e = n.asElement().?;
        if (!typeIs(e, "radio")) continue;
        const nn = e.getAttribute("name") orelse continue;
        if (!std.mem.eql(u8, nn, name) or formOwner(n) != owner) continue;
        if (e.isChecked()) return n;
    }
    return null;
}

fn submit(v: *View, form: *Node) !void {
    return submitFrom(v, form, null);
}

fn emitScoped(v: *View, e: Event) !void {
    if (v.ix.scoped_depth > 0) return v.ix.scoped.append(v.gpa, e);
    _ = try emit(v, e);
}

fn endScope(v: *View) !void {
    v.ix.scoped_depth -= 1;
    if (v.ix.scoped_depth > 0) return;
    var i: usize = 0;
    while (i < v.ix.scoped.items.len) : (i += 1) _ = try emit(v, v.ix.scoped.items[i]);
    v.ix.scoped.clearRetainingCapacity();
}

/// Submits a form (from a submit button): the submit event; a form with
/// method=dialog closes its dialog with the button's value.
fn submitFrom(v: *View, form: *Node, submitter: ?*Node) !void {
    if (try emit(v, .{ .type = .submit, .target = form })) return;
    const fe = form.asElement().?;
    var method = fe.getAttribute("method") orelse "get";
    if (submitter) |s| if (s.asElement().?.getAttribute("formmethod")) |m| {
        method = m;
    };
    if (!std.ascii.eqlIgnoreCase(method, "dialog")) return;
    var x = form.parent;
    while (x) |d| : (x = d.parent) if (d.isHtml(.dialog)) {
        const rv = if (submitter) |s| s.asElement().?.getAttribute("value") else null;
        v.ix.scoped_depth += 1;
        defer endScope(v) catch {};
        try v.closeDialog(d, rv);
        return;
    };
}

fn reset(v: *View, form: *Node) !void {
    if (try emit(v, .{ .type = .reset, .target = form })) return;
    var it: ?*Node = form.first_child;
    while (it) |n| : (it = n.nextInTree(form)) {
        if (n.isHtml(.input) or n.isHtml(.textarea) or n.isHtml(.select)) try v.resetControl(n);
    }
}

// ----------------------------------------------------------------------
// Keyboard

fn keyTarget(v: *View) *Node {
    if (v.ix.focus) |f| return f;
    return v.doc.body() orelse v.doc.documentElement() orelse v.doc.root();
}

fn isModifierKey(key: []const u8) bool {
    const mods = [_][]const u8{ "Shift", "Control", "Alt", "Meta", "CapsLock", "NumLock", "AltGraph" };
    for (mods) |m| if (std.mem.eql(u8, key, m)) return true;
    return false;
}

fn isLink(n: *Node) bool {
    return (n.isHtml(.a) or n.isHtml(.area)) and n.asElement().?.hasAttribute("href");
}

/// Elements Enter activates (at keypress).
fn enterActivates(n: *Node) bool {
    const e = n.asElement() orelse return false;
    if (n.isHtml(.button)) return true;
    if (n.isHtml(.input)) return typeIs(e, "submit") or typeIs(e, "reset") or typeIs(e, "button") or typeIs(e, "image");
    return focus_mod.isDetailsSummary(n);
}

/// Elements Space activates (when it is released).
fn spaceActivates(n: *Node) bool {
    const e = n.asElement() orelse return false;
    if (n.isHtml(.button)) return true;
    if (n.isHtml(.input)) {
        if (typeIs(e, "radio")) return !e.isChecked();
        return typeIs(e, "checkbox") or typeIs(e, "submit") or typeIs(e, "reset") or typeIs(e, "button") or typeIs(e, "image");
    }
    return focus_mod.isDetailsSummary(n);
}

/// A click from the keyboard (or from an application) on `t`.
pub fn syntheticClick(v: *View, t: *Node) !void {
    if (disabledControl(t)) return;
    try click(v, .{ .type = .click, .target = t, .x = 0, .y = 0 });
}

fn keyDown(v: *View, k: input.Key) !void {
    const ix = &v.ix;
    ix.mods = k.mods;
    ix.had_keyboard = true;
    const target = keyTarget(v);
    const kd: Event = .{ .type = .keydown, .target = target, .key = try dupe(v, k.key), .code = try dupe(v, k.code), .mods = k.mods, .repeat = k.repeat };
    const prevented = try emit(v, kd);
    // Keyboard use shows the focus.
    if (ix.focus != null and !ix.focus_visible) setFocusState(v, ix.focus, true);
    if (prevented) return;
    const enter = std.mem.eql(u8, k.key, "Enter");
    const space = std.mem.eql(u8, k.key, " ");
    // Links take Enter at keydown (no keypress).
    if (enter and isLink(target)) return syntheticClick(v, target);
    if ((input.isPrintable(k.key) or enter) and !k.mods.ctrl and !k.mods.meta and !(k.mods.alt and !input.isPrintable(k.key))) {
        var kp = kd;
        kp.type = .keypress;
        if (try emit(v, kp)) return;
    }
    if (target.isHtml(.select) and !k.mods.ctrl and !k.mods.meta) {
        if (try selectKey(v, target, k)) return;
    }
    if (std.mem.eql(u8, k.key, "Escape")) if (closeWatcher(v)) |top| {
        switch (top.kind) {
            .modal => try v.requestClose(top.node),
            .popover => try v.hidePopoverFocus(top.node, true),
        }
        return;
    };
    if (std.mem.eql(u8, k.key, "Tab") and !k.mods.ctrl and !k.mods.alt and !k.mods.meta) {
        // (What's focusable, from the layout as it is now.)
        try v.flushLayout();
        const r = v.rendering() orelse return;
        const from = ix.focus orelse ix.nav_start;
        const next = focus_mod.next(v.doc, r, from, !k.mods.shift);
        if (next) |n| try setFocus(v, n, .keyboard);
        ix.nav_start = null;
        return;
    }
    if (enter) {
        if (enterActivates(target)) return syntheticClick(v, target);
        if (target.isHtml(.textarea) and editing.isField(target)) return editing.insertLineBreak(v, target);
        if (target.isHtml(.input) and focus_mod.isTextEntry(target)) {
            if (try emit(v, .{ .type = .beforeinput, .target = target, .input_type = .insertLineBreak })) return;
            return implicitSubmission(v, target);
        }
        return;
    }
    if (editing.isField(target)) {
        if (try editing.keyDown(v, target, k)) return;
    }
    if (space and spaceActivates(target)) {
        ix.space_target = target;
        return;
    }
    if (editing.isField(target)) return;
    if (scrollKey(v, k)) |ks| try keyScroll(v, ks);
}

/// The drop-down <select> a press on `t` opens (not on a disabled one).
fn selectOf(t: *Node) ?*Node {
    var x: ?*Node = t;
    while (x) |n| : (x = n.parent) if (n.isHtml(.select)) {
        if (!isMenuList(n) or disabledControl(n)) return null;
        return n;
    };
    return null;
}

/// Whether a <select> is a drop-down (not a list box).
fn isMenuList(select: *Node) bool {
    const e = select.asElement().?;
    if (e.hasAttribute("multiple")) return false;
    if (e.getAttribute("size")) |s| {
        const n = std.fmt.parseInt(u32, std.mem.trim(u8, s, " \t\n\r"), 10) catch 0;
        if (n > 1) return false;
    }
    return true;
}

fn optionDisabled(o: *Node) bool {
    if (o.asElement().?.hasAttribute("disabled")) return true;
    if (o.parent) |p| if (p.isHtml(.optgroup) and p.asElement().?.hasAttribute("disabled")) return true;
    return false;
}

/// Keys on a focused drop-down <select> (as Chromium on Windows: arrows,
/// Home and End change the selection, typing selects by the options'
/// first letters; Alt+Down and F4 open its list). True when handled.
fn selectKey(v: *View, select: *Node, k: input.Key) !bool {
    if (!isMenuList(select) or disabledControl(select)) return false;
    if ((k.mods.alt and (std.mem.eql(u8, k.key, "ArrowDown") or std.mem.eql(u8, k.key, "ArrowUp"))) or std.mem.eql(u8, k.key, "F4")) {
        _ = try emit(v, .{ .type = .picker, .target = select });
        return true;
    }
    if (k.mods.alt) return false;
    var opts: std.ArrayList(*Node) = .empty;
    defer opts.deinit(v.gpa);
    try v.selectOptions(select, &opts);
    if (opts.items.len == 0) return false;
    const cur_node = control_layout.selectedOption(select);
    var cur: ?usize = null;
    for (opts.items, 0..) |o, i| if (o == cur_node) {
        cur = i;
    };
    const items = opts.items;
    var pick: ?usize = null;
    const key = k.key;
    if (std.mem.eql(u8, key, "ArrowDown") or std.mem.eql(u8, key, "ArrowRight")) {
        var i = if (cur) |c| c + 1 else 0;
        while (i < items.len) : (i += 1) if (!optionDisabled(items[i])) {
            pick = i;
            break;
        };
    } else if (std.mem.eql(u8, key, "ArrowUp") or std.mem.eql(u8, key, "ArrowLeft")) {
        var i = cur orelse items.len;
        while (i > 0) {
            i -= 1;
            if (!optionDisabled(items[i])) {
                pick = i;
                break;
            }
        }
    } else if (std.mem.eql(u8, key, "Home")) {
        for (items, 0..) |o, i| if (!optionDisabled(o)) {
            pick = i;
            break;
        };
    } else if (std.mem.eql(u8, key, "End")) {
        var i = items.len;
        while (i > 0) {
            i -= 1;
            if (!optionDisabled(items[i])) {
                pick = i;
                break;
            }
        }
    } else if (input.isPrintable(key) and !std.mem.eql(u8, key, " ")) {
        if (v.ix.typeahead_select != select) v.ix.typeahead_len = 0;
        v.ix.typeahead_select = select;
        pick = try typeAhead(v, items, cur, key);
        if (pick == null) return true;
    } else return false;
    const p = pick orelse return true;
    if (cur != null and p == cur.?) return true;
    try v.selectOption(select, items[p]);
    _ = try emit(v, .{ .type = .input, .target = select });
    _ = try emit(v, .{ .type = .change, .target = select });
    return true;
}

/// Type-to-select: the next option whose label starts with what was typed
/// in the last second (a key typed again cycles through the options
/// starting with it).
fn typeAhead(v: *View, items: []const *Node, cur: ?usize, key: []const u8) !?usize {
    const ix = &v.ix;
    if (v.time - ix.typeahead_time > 1.0) ix.typeahead_len = 0;
    ix.typeahead_time = v.time;
    var lower: [8]u8 = undefined;
    const kl = std.ascii.lowerString(lower[0..@min(key.len, lower.len)], key[0..@min(key.len, lower.len)]);
    if (ix.typeahead_len + kl.len <= ix.typeahead.len) {
        @memcpy(ix.typeahead[ix.typeahead_len..][0..kl.len], kl);
        ix.typeahead_len += kl.len;
    }
    const buf = ix.typeahead[0..ix.typeahead_len];
    // One key repeated: cycle through the options starting with it.
    var repeated = buf.len > 0;
    for (buf) |c| if (c != buf[0]) {
        repeated = false;
    };
    const prefix = if (repeated) buf[0..kl.len] else buf;
    const start = if (cur) |c| (if (repeated) c + 1 else c) else 0;
    var tmp = std.heap.ArenaAllocator.init(v.gpa);
    defer tmp.deinit();
    for (0..items.len) |off| {
        const i = (start + off) % items.len;
        const o = items[i];
        if (optionDisabled(o)) continue;
        const label = control_layout.optionLabel(tmp.allocator(), o) catch continue;
        if (label.len >= prefix.len and std.ascii.eqlIgnoreCase(label[0..prefix.len], prefix)) return i;
    }
    return null;
}

fn keyUp(v: *View, k: input.Key) !void {
    const ix = &v.ix;
    ix.mods = k.mods;
    const target = keyTarget(v);
    _ = try emit(v, .{ .type = .keyup, .target = target, .key = try dupe(v, k.key), .code = try dupe(v, k.code), .mods = k.mods });
    if (std.mem.eql(u8, k.key, " ")) {
        if (ix.space_target) |st| {
            ix.space_target = null;
            if (st == target) try syntheticClick(v, st);
        }
    }
}

/// Enter in a text field: the form's default button is clicked, or a form
/// with only that field is submitted.
fn implicitSubmission(v: *View, field: *Node) !void {
    const form = formOwner(field) orelse return;
    var fields: usize = 0;
    var it: ?*Node = form.first_child;
    var default_button: ?*Node = null;
    while (it) |n| : (it = n.nextInTree(form)) {
        const e = n.asElement() orelse continue;
        if (default_button == null and isSubmitButton(n)) default_button = n;
        if (n.isHtml(.input) and focus_mod.isTextEntry(n) and !typeIs(e, "hidden")) fields += 1;
    }
    if (default_button) |b| {
        if (!disabledControl(b)) try syntheticClick(v, b);
        return;
    }
    if (fields == 1) try submit(v, form);
}

fn isSubmitButton(n: *Node) bool {
    const e = n.asElement() orelse return false;
    if (n.isHtml(.button)) {
        const t = e.getAttribute("type") orelse return true;
        return std.ascii.eqlIgnoreCase(t, "submit") or !(std.ascii.eqlIgnoreCase(t, "reset") or std.ascii.eqlIgnoreCase(t, "button"));
    }
    if (n.isHtml(.input)) return typeIs(e, "submit") or typeIs(e, "image");
    return false;
}

fn textInput(v: *View, t: []const u8) !void {
    const f = v.ix.focus orelse return;
    if (editing.isField(f)) try editing.insertText(v, f, t);
}

fn wheel(v: *View, w: input.Wheel) !void {
    const target = try elementAt(v, w.x, w.y) orelse return;
    if (try emit(v, .{ .type = .wheel, .target = target, .x = w.x, .y = w.y, .delta_x = w.dx, .delta_y = w.dy, .mods = w.mods, .buttons = v.ix.buttons })) return;
    const res = v.layoutResult() orelse return;
    var dx = w.dx;
    var dy = w.dy;
    switch (w.mode) {
        .pixel => {},
        .line => {
            dx *= 40;
            dy *= 40;
        },
        .page => {
            dx *= v.width * 0.875;
            dy *= v.height * 0.875;
        },
    }
    // (Shift turns a vertical wheel horizontal.)
    if (w.mods.shift and dx == 0) {
        dx = dy;
        dy = 0;
    }
    const sb = scroll.target(res, boxOf(v, target), dx, dy) orelse return;
    const n = scroll.scrollElement(sb) orelse return;
    stopAnim(v, n);
    _ = try v.scrollBy(n, dx, dy);
}

/// Scrolling keys (when nothing else uses them): the amount, or a jump to
/// an end.
const KeyScroll = struct { dx: f32 = 0, dy: f32 = 0, to_start: bool = false, to_end: bool = false };

fn scrollKey(v: *View, k: input.Key) ?KeyScroll {
    const eq = std.mem.eql;
    const page = v.height * 0.875;
    if (k.mods.ctrl or k.mods.alt or k.mods.meta) return null;
    if (eq(u8, k.key, "PageDown")) return .{ .dy = page };
    if (eq(u8, k.key, "PageUp")) return .{ .dy = -page };
    if (eq(u8, k.key, " ")) return .{ .dy = if (k.mods.shift) -page else page };
    if (eq(u8, k.key, "ArrowDown")) return .{ .dy = 40 };
    if (eq(u8, k.key, "ArrowUp")) return .{ .dy = -40 };
    if (eq(u8, k.key, "ArrowRight")) return .{ .dx = 40 };
    if (eq(u8, k.key, "ArrowLeft")) return .{ .dx = -40 };
    if (eq(u8, k.key, "Home")) return .{ .dy = -1, .to_start = true };
    if (eq(u8, k.key, "End")) return .{ .dy = 1, .to_end = true };
    return null;
}

/// Scrolls with the keyboard: the scroll container of the focused element
/// (or of where the user last clicked), else the viewport, smoothly.
fn keyScroll(v: *View, ks: KeyScroll) !void {
    const res = v.layoutResult() orelse return;
    const from = v.ix.focus orelse v.ix.nav_start;
    const sb = scroll.target(res, boxOf(v, from), ks.dx, ks.dy) orelse return;
    const n = scroll.scrollElement(sb) orelse return;
    const dest = scrollDestination(v, n);
    const max = v.maxScroll(n);
    var to = [2]f32{ dest[0] + ks.dx, dest[1] + ks.dy };
    if (ks.to_start) to[1] = 0;
    if (ks.to_end) to[1] = max[1];
    try smoothScroll(v, n, to[0], to[1]);
}

/// Scrolls the scroll containers around an element so that it is in view.
fn scrollIntoView(v: *View, el: *Node) !void {
    // (Moves from the current layout; each scrollTo may lay out again,
    // freeing the boxes: the elements are taken first.)
    try v.flushLayout();
    const res = v.layoutResult() orelse return;
    const b = res.boxes.get(el) orelse return;
    var moves: std.ArrayList(scroll.Move) = .empty;
    defer moves.deinit(v.gpa);
    try scroll.intoView(res, b, &moves, v.gpa);
    const Target = struct { n: *Node, x: f32, y: f32 };
    var targets: std.ArrayList(Target) = .empty;
    defer targets.deinit(v.gpa);
    for (moves.items) |m| if (scroll.scrollElement(m.box)) |n| try targets.append(v.gpa, .{ .n = n, .x = m.x, .y = m.y });
    for (targets.items) |t| {
        stopAnim(v, t.n);
        try v.scrollTo(t.n, t.x, t.y);
    }
}

fn windowFocus(v: *View, focused: bool) !void {
    _ = v;
    _ = focused;
}
