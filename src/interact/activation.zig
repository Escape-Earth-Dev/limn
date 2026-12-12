//! The interaction engine: focus, and the activation behavior of
//! elements (labels, checkboxes, buttons and forms, popovers, commands).

const std = @import("std");
const dom = @import("../dom.zig");
const Node = dom.Node;
const ev = @import("event.zig");
const Event = ev.Event;
const focus_mod = @import("focus.zig");
const editing = @import("editing.zig");
const View = @import("../view.zig").View;
const engine = @import("engine.zig");
const pointer = @import("pointer.zig");
const keyboard = @import("keyboard.zig");

/// Moves the focus (blur/focusout, then focus/focusin events).
pub fn setFocus(v: *View, new: ?*Node, cause: engine.FocusCause) !void {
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
        _ = try engine.emit(v, .{ .type = .blur, .target = o, .related = new });
        try emitScoped(v, .{ .type = .focusout, .target = o, .related = new });
    }
    if (new) |n| {
        _ = try engine.emit(v, .{ .type = .focus, .target = n, .related = old });
        try emitScoped(v, .{ .type = .focusin, .target = n, .related = old });
        try noteFocused(v, n);
        if (cause == .keyboard) try keyboard.scrollIntoView(v, n);
    }
}

pub fn setFocusState(v: *View, n: ?*Node, visible: bool) void {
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
    if (!std.mem.eql(u8, before, v.controlValue(n))) _ = try engine.emit(v, .{ .type = .change, .target = n });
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

pub fn typeIs(e: *const dom.Element, t: []const u8) bool {
    const val = e.getAttribute("type") orelse return false;
    return std.ascii.eqlIgnoreCase(val, t);
}

fn hasActivation(n: *Node) bool {
    const e = n.asElement() orelse return false;
    if (e.namespace != .html) return false;
    // zlinter-disable-next-line require_exhaustive_enum_switch - no other HTML tag has activation behavior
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
pub fn click(v: *View, c: Event) engine.Error!void {
    const act = activationTarget(c.target);
    var pre: Pre = .{ .el = act };
    if (act) |a| try preActivate(v, a, &pre);
    const prevented = try engine.emit(v, c);
    if (prevented) {
        if (act) |a| try cancelActivation(v, a, pre);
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

fn cancelActivation(v: *View, a: *Node, pre: Pre) !void {
    if (!pre.changed) return;
    try v.setChecked(a, pre.was_checked);
    if (pre.group_checked) |g| try v.setChecked(g, true);
}

/// What Escape closes: the topmost modal dialog or auto popover.
pub fn closeWatcher(v: *View) ?dom.TopLayerEntry {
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
pub fn clickedPopover(v: *View, t: *Node) ?*Node {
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
pub fn hidePopoversAbove(v: *View, p: ?*Node) !void {
    while (v.doc.top_layer.items.len > 0) {
        var i = v.doc.top_layer.items.len;
        var victim: ?*Node = null;
        entries: while (i > 0) {
            i -= 1;
            const entry = v.doc.top_layer.items[i];
            if (p != null and entry.node == p.?) break;
            if (entry.kind != .popover) continue :entries;
            const pv = entry.node.asElement().?.getAttribute("popover") orelse continue :entries;
            if (pv.len != 0 and !std.ascii.eqlIgnoreCase(pv, "auto")) continue :entries;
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
    if (try engine.emit(v, .{ .type = .command, .target = target, .related = button, .value = try engine.dupe(v, command) })) return;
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

fn activate(v: *View, a: *Node, c: Event, pre: Pre) engine.Error!void {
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
    // zlinter-disable-next-line require_exhaustive_enum_switch - only these tags have activation behavior; the rest have none
    switch (e.tag) {
        .input => {
            if (typeIs(e, "checkbox") or typeIs(e, "radio")) {
                if (pre.changed) {
                    _ = try engine.emit(v, .{ .type = .input, .target = a });
                    _ = try engine.emit(v, .{ .type = .change, .target = a });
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
            if (pointer.disabledControl(control)) return;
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
            _ = try engine.emit(v, .{ .type = .navigate, .target = a, .value = try engine.dupe(v, href) });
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
            if (pointer.disabledControl(n)) return;
            _ = try engine.emit(v, .{ .type = .action, .target = n, .value = try engine.dupe(v, act) });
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
    // zlinter-disable-next-line require_exhaustive_enum_switch - the labelable elements are these; every other tag is not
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

pub fn submit(v: *View, form: *Node) !void {
    return submitFrom(v, form, null);
}

fn emitScoped(v: *View, e: Event) !void {
    if (v.ix.scoped_depth > 0) return v.ix.scoped.append(v.gpa, e);
    _ = try engine.emit(v, e);
}

fn endScope(v: *View) !void {
    v.ix.scoped_depth -= 1;
    if (v.ix.scoped_depth > 0) return;
    var i: usize = 0;
    while (i < v.ix.scoped.items.len) : (i += 1) _ = try engine.emit(v, v.ix.scoped.items[i]);
    v.ix.scoped.clearRetainingCapacity();
}

/// Submits a form (from a submit button): the submit event; a form with
/// method=dialog closes its dialog with the button's value.
fn submitFrom(v: *View, form: *Node, submitter: ?*Node) !void {
    if (try engine.emit(v, .{ .type = .submit, .target = form })) return;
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
        const closed = v.closeDialog(d, rv);
        try endScope(v);
        return closed;
    };
}

fn reset(v: *View, form: *Node) !void {
    if (try engine.emit(v, .{ .type = .reset, .target = form })) return;
    var it: ?*Node = form.first_child;
    while (it) |n| : (it = n.nextInTree(form)) {
        if (n.isHtml(.input) or n.isHtml(.textarea) or n.isHtml(.select)) try v.resetControl(n);
    }
}
