//! The interaction engine: keys (activation, <select> keys and
//! type-ahead, implicit submission), text and wheel input, scrolling.

const std = @import("std");
const dom = @import("../dom.zig");
const Node = dom.Node;
const input = @import("input.zig");
const ev = @import("event.zig");
const Event = ev.Event;
const focus_mod = @import("focus.zig");
const editing = @import("editing.zig");
const scroll = @import("scroll.zig");
const control_layout = @import("../layout/control.zig");
const View = @import("../view.zig").View;
const engine = @import("engine.zig");
const pointer = @import("pointer.zig");
const activation = @import("activation.zig");

fn keyTarget(v: *View) *Node {
    if (v.ix.focus) |f| return f;
    return v.doc.body() orelse v.doc.documentElement() orelse v.doc.root();
}

fn isLink(n: *Node) bool {
    return (n.isHtml(.a) or n.isHtml(.area)) and n.asElement().?.hasAttribute("href");
}

/// Elements Enter activates (at keypress).
fn enterActivates(n: *Node) bool {
    const e = n.asElement() orelse return false;
    if (n.isHtml(.button)) return true;
    if (n.isHtml(.input)) return activation.typeIs(e, "submit") or activation.typeIs(e, "reset") or activation.typeIs(e, "button") or activation.typeIs(e, "image");
    return focus_mod.isDetailsSummary(n);
}

/// Elements Space activates (when it is released).
fn spaceActivates(n: *Node) bool {
    const e = n.asElement() orelse return false;
    if (n.isHtml(.button)) return true;
    if (n.isHtml(.input)) {
        if (activation.typeIs(e, "radio")) return !e.isChecked();
        return activation.typeIs(e, "checkbox") or activation.typeIs(e, "submit") or activation.typeIs(e, "reset") or activation.typeIs(e, "button") or activation.typeIs(e, "image");
    }
    return focus_mod.isDetailsSummary(n);
}

/// A click from the keyboard (or from an application) on `t`.
pub fn syntheticClick(v: *View, t: *Node) !void {
    if (pointer.disabledControl(t)) return;
    try activation.click(v, .{ .type = .click, .target = t, .x = 0, .y = 0 });
}

pub fn keyDown(v: *View, k: input.Key) !void {
    const ix = &v.ix;
    ix.mods = k.mods;
    ix.had_keyboard = true;
    const target = keyTarget(v);
    const kd: Event = .{ .type = .keydown, .target = target, .key = try engine.dupe(v, k.key), .code = try engine.dupe(v, k.code), .mods = k.mods, .repeat = k.repeat };
    const prevented = try engine.emit(v, kd);
    // Keyboard use shows the focus.
    if (ix.focus != null and !ix.focus_visible) activation.setFocusState(v, ix.focus, true);
    if (prevented) return;
    const enter = std.mem.eql(u8, k.key, "Enter");
    const space = std.mem.eql(u8, k.key, " ");
    // Links take Enter at keydown (no keypress).
    if (enter and isLink(target)) return syntheticClick(v, target);
    if ((input.isPrintable(k.key) or enter) and !k.mods.ctrl and !k.mods.meta and !(k.mods.alt and !input.isPrintable(k.key))) {
        var kp = kd;
        kp.type = .keypress;
        if (try engine.emit(v, kp)) return;
    }
    if (target.isHtml(.select) and !k.mods.ctrl and !k.mods.meta) {
        if (try selectKey(v, target, k)) return;
    }
    if (std.mem.eql(u8, k.key, "Escape")) if (activation.closeWatcher(v)) |top| {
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
        if (next) |n| try activation.setFocus(v, n, .keyboard);
        ix.nav_start = null;
        return;
    }
    if (enter) {
        if (enterActivates(target)) return syntheticClick(v, target);
        if (target.isHtml(.textarea) and editing.isField(target)) return editing.insertLineBreak(v, target);
        if (target.isHtml(.input) and focus_mod.isTextEntry(target)) {
            if (try engine.emit(v, .{ .type = .beforeinput, .target = target, .input_type = .insertLineBreak })) return;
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
pub fn selectOf(t: *Node) ?*Node {
    var x: ?*Node = t;
    while (x) |n| : (x = n.parent) if (n.isHtml(.select)) {
        if (!isMenuList(n) or pointer.disabledControl(n)) return null;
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
    if (!isMenuList(select) or pointer.disabledControl(select)) return false;
    if ((k.mods.alt and (std.mem.eql(u8, k.key, "ArrowDown") or std.mem.eql(u8, k.key, "ArrowUp"))) or std.mem.eql(u8, k.key, "F4")) {
        _ = try engine.emit(v, .{ .type = .picker, .target = select });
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
    _ = try engine.emit(v, .{ .type = .input, .target = select });
    _ = try engine.emit(v, .{ .type = .change, .target = select });
    return true;
}

/// Type-to-select: the next option whose label starts with what was typed
/// in the last second (a key typed again cycles through the options
/// starting with it).
fn typeAhead(v: *View, items: []const *Node, cur: ?usize, key: []const u8) !?usize {
    const ix = &v.ix;
    if (v.time - ix.typeahead_time > 1.0) ix.typeahead_len = 0;
    ix.typeahead_time = v.time;
    var lower_buf: [8]u8 = undefined;
    const kl = std.ascii.lowerString(lower_buf[0..@min(key.len, lower_buf.len)], key[0..@min(key.len, lower_buf.len)]);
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

pub fn keyUp(v: *View, k: input.Key) !void {
    const ix = &v.ix;
    ix.mods = k.mods;
    const target = keyTarget(v);
    _ = try engine.emit(v, .{ .type = .keyup, .target = target, .key = try engine.dupe(v, k.key), .code = try engine.dupe(v, k.code), .mods = k.mods });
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
    const form = activation.formOwner(field) orelse return;
    var fields: usize = 0;
    var it: ?*Node = form.first_child;
    var default_button: ?*Node = null;
    while (it) |n| : (it = n.nextInTree(form)) {
        const e = n.asElement() orelse continue;
        if (default_button == null and isSubmitButton(n)) default_button = n;
        if (n.isHtml(.input) and focus_mod.isTextEntry(n) and !activation.typeIs(e, "hidden")) fields += 1;
    }
    if (default_button) |b| {
        if (!pointer.disabledControl(b)) try syntheticClick(v, b);
        return;
    }
    if (fields == 1) try activation.submit(v, form);
}

fn isSubmitButton(n: *Node) bool {
    const e = n.asElement() orelse return false;
    if (n.isHtml(.button)) {
        const t = e.getAttribute("type") orelse return true;
        return std.ascii.eqlIgnoreCase(t, "submit") or !(std.ascii.eqlIgnoreCase(t, "reset") or std.ascii.eqlIgnoreCase(t, "button"));
    }
    if (n.isHtml(.input)) return activation.typeIs(e, "submit") or activation.typeIs(e, "image");
    return false;
}

pub fn textInput(v: *View, t: []const u8) !void {
    const f = v.ix.focus orelse return;
    if (editing.isField(f)) try editing.insertText(v, f, t);
}

pub fn wheel(v: *View, w: input.Wheel) !void {
    const target = try pointer.elementAt(v, w.x, w.y) orelse return;
    if (try engine.emit(v, .{ .type = .wheel, .target = target, .x = w.x, .y = w.y, .delta_x = w.dx, .delta_y = w.dy, .mods = w.mods, .buttons = v.ix.buttons })) return;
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
    const sb = scroll.target(res, engine.boxOf(v, target), dx, dy) orelse return;
    const n = scroll.scrollElement(sb) orelse return;
    engine.stopAnim(v, n);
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
    const sb = scroll.target(res, engine.boxOf(v, from), ks.dx, ks.dy) orelse return;
    const n = scroll.scrollElement(sb) orelse return;
    const dest = engine.scrollDestination(v, n);
    const max = v.maxScroll(n);
    var to = [2]f32{ dest[0] + ks.dx, dest[1] + ks.dy };
    if (ks.to_start) to[1] = 0;
    if (ks.to_end) to[1] = max[1];
    try engine.smoothScroll(v, n, to[0], to[1]);
}

/// Scrolls the scroll containers around an element so that it is in view.
pub fn scrollIntoView(v: *View, el: *Node) !void {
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
        engine.stopAnim(v, t.n);
        try v.scrollTo(t.n, t.x, t.y);
    }
}
