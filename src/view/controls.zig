//! View: input, focus and events, form controls, and data binding.

const std = @import("std");
const dom = @import("../dom.zig");
const utf8 = @import("../utf8.zig");
const Node = dom.Node;
const bind = @import("../bind.zig");
const control_mod = @import("../layout/control.zig");
const layout = @import("../layout/layout.zig");
const hit = @import("../interact/hit.zig");
const engine = @import("../interact/engine.zig");
const activation = @import("../interact/activation.zig");
const keyboard = @import("../interact/keyboard.zig");
const focus_mod = @import("../interact/focus.zig");
const editing = @import("../interact/editing.zig");
const event = @import("../interact/event.zig");
const Input = @import("../interact/input.zig").Input;
const TextInputState = @import("../interact/input.zig").TextInputState;
const Event = event.Event;
const view_mod = @import("../view.zig");
const View = view_mod.View;

/// Handles input from the host (pointer, keyboard, text...): hover and
/// focus change, events are queued (events()), default actions run.
/// The layout is brought up to date first (flush()) so hit testing sees
/// what the last changes did.
pub fn input(v: *View, in: Input) !void {
    try engine.handle(v, in);
}

/// The events since clearEvents(), in dispatch order.
pub fn events(v: *const View) []const Event {
    return v.ix.events.items;
}

/// Forgets the queued events (their strings are freed).
pub fn clearEvents(v: *View) void {
    v.ix.clear(v.gpa);
}

/// A listener called as each event is dispatched (it can cancel default
/// actions); null: none.
pub fn setListener(v: *View, l: ?event.Listener) void {
    v.ix.listener = l;
}

/// The focused element (null: the document).
pub fn focused(v: *const View) ?*Node {
    return v.ix.focus;
}

/// The focused text field as the platform's input method should have
/// it (null: no text field has the focus). It changes with Limn's own
/// edits, keys, clicks, setControlValue and focus moves: hosts compare
/// it with what they last told the input method after each frame, and
/// tell it again when it differs (see "Text input" in
/// docs/interaction.md).
pub fn textInputState(v: *View) ?TextInputState {
    const n = v.ix.focus orelse return null;
    if (!editing.isField(n)) return null;
    const f = n.asElement().?.form orelse return .{ .field = n, .value = v.controlValue(n), .selection_start = 0, .selection_end = 0 };
    const value = v.controlValue(n);
    // (The value attribute or a textarea's text can change under a
    // selection the user never made.)
    return .{ .field = n, .value = value, .selection_start = @intCast(utf8.charStart(value, f.selection_start)), .selection_end = @intCast(utf8.charStart(value, f.selection_end)) };
}

/// Focuses an element (like element.focus(); null blurs), with focus
/// events. False when it can't be focused.
pub fn focusElement(v: *View, el: ?*Node) !bool {
    try v.flushLayout();
    if (el) |e| {
        if (!v.contains(e)) return false;
        const r = v.rendering() orelse return false;
        if (!focus_mod.isFocusable(e, r)) return false;
    }
    try activation.setFocus(v, el, .script);
    return true;
}

/// Clicks an element as an application would (element.click()):
/// the click event and the element's activation behavior.
pub fn click(v: *View, el: *Node) !void {
    try v.flushLayout();
    try keyboard.syntheticClick(v, el);
}

/// The cursor to show for the element under the mouse.
pub fn cursor(v: *View) @import("../css/values.zig").CursorKeyword {
    const h = v.hitTest(v.ix.x, v.ix.y) orelse return .default;
    return h.cursor;
}

/// What focusability depends on (null before the first frame).
pub fn rendering(v: *View) ?focus_mod.Rendering {
    const k = v.kept orelse return null;
    const l = if (v.layout) |*x| x else return null;
    return .{ .styles = &k.styles, .layout = l };
}

/// The element with id `id` (document order), or null.
pub fn elementById(v: *View, id: []const u8) ?*Node {
    // (Asked many times a frame by apps, of the same few elements: the
    // last found is looked at first. Nodes live as long as the document,
    // so what's kept here can always be looked at.)
    const slot = &v.id_cache[std.hash.Wyhash.hash(0, id) % v.id_cache.len];
    if (slot.*) |n| if (n.asElement().?.getAttribute("id")) |x| {
        if (std.mem.eql(u8, x, id) and v.contains(n)) return n;
    };
    const root = v.doc.root();
    var it: ?*Node = root.first_child;
    while (it) |n| : (it = n.nextInTree(root)) {
        const e = n.asElement() orelse continue;
        if (e.getAttribute("id")) |x| if (std.mem.eql(u8, x, id)) {
            slot.* = n;
            return n;
        };
    }
    return null;
}

/// A checkbox's or radio button's checkedness (unchecking the other
/// buttons of a radio group when checked).
pub fn setChecked(v: *View, el: *Node, checked: bool) !void {
    const e = el.asElement() orelse return error.NotAnElement;
    if (e.isChecked() == checked and e.form != null and e.form.?.checked != null) return;
    const f = try v.doc.formState(el);
    f.checked = checked;
    try noteFormChange(v, el);
    if (!checked) return;
    const t = e.getAttribute("type") orelse return;
    if (!std.ascii.eqlIgnoreCase(t, "radio")) return;
    const name = e.getAttribute("name") orelse return;
    const owner = activation.formOwner(el);
    const root = owner orelse v.doc.root();
    var it: ?*Node = root.first_child;
    while (it) |n| : (it = n.nextInTree(root)) {
        if (n == el or !n.isHtml(.input)) continue;
        const ne = n.asElement().?;
        const nt = ne.getAttribute("type") orelse continue;
        if (!std.ascii.eqlIgnoreCase(nt, "radio")) continue;
        const nn = ne.getAttribute("name") orelse continue;
        if (!std.mem.eql(u8, nn, name) or activation.formOwner(n) != owner) continue;
        if (ne.isChecked()) {
            const nf = try v.doc.formState(n);
            nf.checked = false;
            try noteFormChange(v, n);
        }
    }
}

/// A text menu's command (cut, copy, paste, select all) on the focused
/// text field; the host runs it for its menu (shown at contextmenu
/// from a touch on a field, by selectionRect).
pub fn editCommand(v: *View, cmd: editing.Command) !void {
    const n = v.ix.focus orelse return;
    if (!editing.isField(n)) return;
    try editing.command(v, n, cmd);
}

/// The focused text field's selection (or caret) in the viewport: x,
/// y, width, height (null: no text field has the focus).
pub fn selectionRect(v: *View) !?[4]f32 {
    const n = v.ix.focus orelse return null;
    if (!editing.isField(n)) return null;
    var r = try editing.selectionRect(v, n) orelse return null;
    // (In the document: less the viewport's scroll.)
    const s = v.scrollOffset(null);
    r[0] -= s[0];
    r[1] -= s[1];
    return r;
}

/// An element's (first) box in the viewport, scrolled and transformed
/// as it's painted: x, y, width, height (to put a menu by); null when
/// it isn't laid out.
pub fn clientRect(v: *View, el: *Node) ?[4]f32 {
    if (!v.contains(el)) return null;
    const res = v.layoutResult() orelse return null;
    layout.resolvePositions(res);
    const b = res.boxes.get(el) orelse return null;
    const px = @import("../layout/unit.zig").toPx;
    const p0 = hit.toViewport(b, px(b.abs_x), px(b.abs_y), v.height);
    const p1 = hit.toViewport(b, px(b.abs_x + b.width), px(b.abs_y + b.height), v.height);
    // (In the document: less the viewport's scroll, as selectionRect.)
    const s = v.scrollOffset(null);
    return .{ @min(p0[0], p1[0]) - s[0], @min(p0[1], p1[1]) - s[1], @abs(p1[0] - p0[0]), @abs(p1[1] - p0[1]) };
}

/// How many lines a <textarea>'s text takes, wrapped at its width in
/// the last layout (null: not laid out): for sizing one to its text.
pub fn fieldLines(v: *View, el: *Node) !?usize {
    return editing.lineCount(v, el);
}

/// The value of an <input> or <textarea> (what is shown and submitted).
pub fn controlValue(v: *View, el: *Node) []const u8 {
    const e = el.asElement() orelse return "";
    if (el.isHtml(.select)) {
        const o = control_mod.selectedOption(el) orelse return "";
        return v.optionValue(o);
    }
    if (e.form) |f| if (f.value) |val| return val.items;
    if (el.isHtml(.textarea)) {
        if (el.first_child) |c| if (c.data == .text and c.next_sibling == null) return c.data.text.items;
        return "";
    }
    return e.getAttribute("value") orelse "";
}

/// Sets a form control's value (as the value property does: the caret
/// goes to the end when it changes; a <select> selects its first option
/// with that value, and is left as it is when none has it). No events.
pub fn setControlValue(v: *View, el: *Node, value: []const u8) !void {
    if (el.isHtml(.select)) return selectValue(v, el, value);
    const changed = !std.mem.eql(u8, v.controlValue(el), value);
    try v.setValueKeepSelection(el, value);
    if (changed) {
        const f = el.asElement().?.form.?;
        const len: u32 = @intCast(f.value.?.items.len);
        f.selection_start = len;
        f.selection_end = len;
        f.selection_backward = false;
        // (Not scrolled to where the old text was: a cleared field
        // shows its start.)
        f.scroll_x = 0;
        f.scroll_y = 0;
    }
}

/// Sets a form control's value (made valid UTF-8), keeping the
/// selection where it can be (editing sets it after).
pub fn setValueKeepSelection(v: *View, el: *Node, value: []const u8) !void {
    const f = try v.doc.formState(el);
    if (f.value == null) f.value = .empty;
    f.value.?.clearRetainingCapacity();
    try utf8.appendValid(&f.value.?, v.doc.heap(), value);
    const stored = f.value.?.items;
    f.selection_start = @intCast(utf8.charStart(stored, f.selection_start));
    f.selection_end = @intCast(utf8.charStart(stored, f.selection_end));
    try v.noteValueChange(el);
}

/// An option's value: its value attribute, else its text (whitespace
/// stripped and collapsed).
pub fn optionValue(v: *View, o: *Node) []const u8 {
    const e = o.asElement() orelse return "";
    if (e.getAttribute("value")) |val| return val;
    // (One text node without runs of spaces: a slice of it.)
    if (o.first_child) |t| if (t.next_sibling == null and t.data == .text) {
        const trimmed = std.mem.trim(u8, t.data.text.items, " \t\n\r\x0C");
        if (std.mem.findAny(u8, trimmed, "\t\n\r\x0C") == null and std.mem.find(u8, trimmed, "  ") == null) return trimmed;
    };
    return control_mod.optionLabel(v.doc.allocator(), o) catch "";
}

/// The options of a <select>, in order (optgroups' included).
pub fn selectOptions(v: *View, select: *Node, out: *std.ArrayList(*Node)) !void {
    var it: ?*Node = select.first_child;
    while (it) |n| : (it = n.nextInTree(select)) if (n.isHtml(.option)) try out.append(v.gpa, n);
}

/// Selects an option of a <select> as the user would through its list
/// (no events; see the picker event).
pub fn selectOption(v: *View, select: *Node, option: *Node) !void {
    if (!select.isHtml(.select) or !option.isHtml(.option) or !select.isInclusiveAncestorOf(option)) return error.WrongKind;
    const multiple = select.asElement().?.hasAttribute("multiple");
    var opts: std.ArrayList(*Node) = .empty;
    defer opts.deinit(v.gpa);
    try v.selectOptions(select, &opts);
    for (opts.items) |o| {
        const e = o.asElement().?;
        const want = o == option or (multiple and e.selected);
        if (e.selected == want) continue;
        e.selected = want;
        try v.noteValueChange(o);
    }
    try v.noteValueChange(select);
    // (The displayed text is laid out.)
    try v.noteAttr(select, "\x00selected");
}

fn selectValue(v: *View, select: *Node, value: []const u8) !void {
    var opts: std.ArrayList(*Node) = .empty;
    defer opts.deinit(v.gpa);
    try v.selectOptions(select, &opts);
    for (opts.items) |o| if (std.mem.eql(u8, v.optionValue(o), value)) return v.selectOption(select, o);
}

/// Puts a form control back to its default state (form reset).
pub fn resetControl(v: *View, el: *Node) !void {
    const e = el.asElement() orelse return;
    const f = e.form orelse return;
    if (f.checked == null and f.value == null) return;
    f.checked = null;
    if (f.value) |*val| val.deinit(v.doc.heap());
    f.value = null;
    f.selection_start = 0;
    f.selection_end = 0;
    try noteFormChange(v, el);
}

// ------------------------------------------------------------------
// Data binding (see bind.zig)

/// The document's bindings, in document order.
pub fn bindings(v: *View) ![]const bind.Binding {
    if (v.binds_stale) {
        v.binds.deinit(v.gpa);
        v.binds = .empty;
        v.bind_groups.clearRetainingCapacity();
        v.bind_order.clearRetainingCapacity();
        v.binds = try bind.scan(v.gpa, v.doc);
        try indexBindings(v);
        v.binds_stale = false;
    }
    return v.binds.items;
}

/// Groups the bindings by key (bind_order, bind_groups). (The keys
/// point into the attributes, as the bindings' do.)
fn indexBindings(v: *View) !void {
    const list = v.binds.items;
    errdefer {
        v.bind_groups.clearRetainingCapacity();
        v.bind_order.clearRetainingCapacity();
        v.binds_stale = true;
    }
    // Counts, then each key's start (keys in the order they first
    // appear), then the indices in document order.
    const unset = std.math.maxInt(u32);
    for (list) |b| {
        const g = try v.bind_groups.getOrPut(v.gpa, b.key);
        if (!g.found_existing) g.value_ptr.* = .{ .start = unset, .count = 0 };
        g.value_ptr.count += 1;
    }
    try v.bind_order.resize(v.gpa, list.len);
    var next: u32 = 0;
    for (list) |b| {
        const g = v.bind_groups.getPtr(b.key).?;
        if (g.start != unset) continue;
        g.start = next;
        next += g.count;
        g.count = 0;
    }
    // (The counts, zeroed above, count the ones filled in.)
    for (list, 0..) |b, i| {
        const g = v.bind_groups.getPtr(b.key).?;
        v.bind_order.items[g.start + g.count] = @intCast(i);
        g.count += 1;
    }
}

/// Sets a model value: every element bound to `key` follows (text,
/// control values, visibility, enabled state, classes). Returns how
/// many bindings use the key.
pub fn setBinding(v: *View, key: []const u8, value: bind.Value) !usize {
    _ = try v.bindings();
    const group = v.bind_groups.get(key) orelse return 0;
    // (Applying bindings changes attributes, which marks the table
    // stale: the key's bindings are walked from a copy.)
    var few_buf: [16]bind.Binding = undefined;
    const list = if (group.count <= few_buf.len) few_buf[0..group.count] else try v.gpa.alloc(bind.Binding, group.count);
    defer if (group.count > few_buf.len) v.gpa.free(list);
    for (list, v.bind_order.items[group.start..][0..group.count]) |*b, i| b.* = v.binds.items[i];
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    for (list) |b| {
        n += 1;
        const on = value.truthy() != b.negate;
        switch (b.kind) {
            .text => {
                const s = value.format(&buf);
                const cur = b.element.first_child;
                const same = cur != null and cur.?.next_sibling == null and cur.?.data == .text and std.mem.eql(u8, cur.?.textData(), s);
                if (!same) try v.setTextContent(b.element, s);
            },
            .model => {
                const e = b.element.asElement().?;
                const t = e.getAttribute("type") orelse "";
                if (b.element.isHtml(.input) and (std.ascii.eqlIgnoreCase(t, "checkbox") or std.ascii.eqlIgnoreCase(t, "radio"))) {
                    if (e.isChecked() != on) try v.setChecked(b.element, on);
                } else {
                    const s = value.format(&buf);
                    if (!std.mem.eql(u8, v.controlValue(b.element), s)) try v.setControlValue(b.element, s);
                }
            },
            .visible => {
                const hidden = b.element.asElement().?.hasAttribute("hidden");
                if (on and hidden) try v.removeAttribute(b.element, "hidden");
                if (!on and !hidden) try v.setAttribute(b.element, "hidden", "");
            },
            .enabled => {
                const disabled = b.element.asElement().?.hasAttribute("disabled");
                if (on and disabled) try v.removeAttribute(b.element, "disabled");
                if (!on and !disabled) try v.setAttribute(b.element, "disabled", "");
            },
            .class => {
                const cur = b.element.asElement().?.getAttribute("class") orelse "";
                var tmp = std.heap.ArenaAllocator.init(v.gpa);
                defer tmp.deinit();
                if (try bind.toggledClass(tmp.allocator(), cur, b.class, on)) |nc| try v.setAttribute(b.element, "class", nc);
            },
            .action => {},
        }
    }
    return n;
}

/// A form control's state changed: :checked and the like elsewhere may
/// match differently, and its rendering changes (not its size).
fn noteFormChange(v: *View, el: *Node) !void {
    try v.noteValueChange(el);
}

/// A text field's value changed (no layout change: restyled for
/// :placeholder-shown and validity, repainted).
pub fn noteValueChange(v: *View, el: *Node) !void {
    for (v.value_changes.items) |x| if (x == el) return;
    try v.value_changes.append(v.gpa, el);
}

/// An element's rendering changed without its style changing (a text
/// field's caret or selection): painted again at the next frame.
pub fn repaint(v: *View, el: *Node) !void {
    for (v.repaints.items) |x| if (x == el) return;
    try v.repaints.append(v.gpa, el);
}
