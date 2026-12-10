//! Text editing in text fields (<input> text types and <textarea>): the
//! caret and selection (placed by the mouse, moved by the keyboard), typing,
//! deleting, line breaks, selecting words and everything, with the
//! beforeinput / input / select events browsers dispatch, maxlength and
//! readonly, and the text scrolled to keep the caret in view.
//!
//! Selections are byte offsets into the field's value (FormState); the
//! geometry comes from paint/fieldtext.zig, which painting uses too.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const View = @import("../view.zig").View;
const input = @import("input.zig");
const ev = @import("event.zig");
const Event = ev.Event;
const fieldtext = @import("../paint/fieldtext.zig");
const FieldText = fieldtext.FieldText;
const focus_mod = @import("focus.zig");
const utf8 = @import("../utf8.zig");

/// A field Limn edits: an <input> of a text type or a <textarea>.
pub fn isField(n: *Node) bool {
    return (n.isHtml(.input) or n.isHtml(.textarea)) and focus_mod.isTextEntry(n);
}

fn readOnly(n: *Node) bool {
    const e = n.asElement().?;
    return e.hasAttribute("readonly") or e.hasAttribute("disabled");
}

fn isPassword(n: *Node) bool {
    const t = n.asElement().?.getAttribute("type") orelse return false;
    return std.ascii.eqlIgnoreCase(t, "password");
}

/// The field's text geometry in the current layout (null: not laid out).
fn geometry(v: *View, n: *Node, arena: Allocator) !?FieldText {
    const res = v.layoutResult() orelse return null;
    const b = res.boxes.get(n) orelse return null;
    return try fieldtext.compute(arena, b, v.text, v.controlValue(n), isPassword(n));
}

const Sel = struct {
    anchor: u32,
    focus: u32,

    fn start(s: Sel) u32 {
        return @min(s.anchor, s.focus);
    }
    fn end(s: Sel) u32 {
        return @max(s.anchor, s.focus);
    }
    fn collapsed(s: Sel) bool {
        return s.anchor == s.focus;
    }
};

fn selOf(f: *const dom.FormState) Sel {
    return if (f.selection_backward) .{ .anchor = f.selection_end, .focus = f.selection_start } else .{ .anchor = f.selection_start, .focus = f.selection_end };
}

/// The field's state, its selection within its value (which the value
/// attribute or a textarea's text can change under it) at characters'
/// starts.
fn state(v: *View, n: *Node) !*dom.FormState {
    const f = try v.doc.formState(n);
    const value = v.controlValue(n);
    f.selection_start = @intCast(utf8.charStart(value, f.selection_start));
    f.selection_end = @intCast(utf8.charStart(value, f.selection_end));
    return f;
}

/// Sets the selection (byte offsets, kept to characters' starts), repaints
/// the field and scrolls the caret (the selection's focus) into view.
fn setSel(v: *View, n: *Node, s: Sel) !void {
    const f = try state(v, n);
    const value = v.controlValue(n);
    const a: u32 = @intCast(utf8.charStart(value, s.anchor));
    const z: u32 = @intCast(utf8.charStart(value, s.focus));
    f.selection_start = @min(a, z);
    f.selection_end = @max(a, z);
    f.selection_backward = z < a;
    try scrollIntoView(v, n);
    try v.repaint(n);
}

fn scrollIntoView(v: *View, n: *Node) !void {
    var arena = std.heap.ArenaAllocator.init(v.gpa);
    defer arena.deinit();
    const ft = (try geometry(v, n, arena.allocator())) orelse return;
    const f = try state(v, n);
    const focus_b = if (f.selection_backward) f.selection_start else f.selection_end;
    const cp = ft.cpOfByte(focus_b);
    const x = ft.xOf(cp);
    const cw = ft.contentWidth();
    // (Room for the caret at the end.)
    const max_x = @max(0, cw + 1 - ft.width);
    if (x - f.scroll_x < 0) f.scroll_x = x;
    if (x + 1 - f.scroll_x > ft.width) f.scroll_x = x + 1 - ft.width;
    f.scroll_x = std.math.clamp(f.scroll_x, 0, if (ft.multiline) 0 else max_x);
    if (ft.multiline) {
        const li = ft.lineOf(cp);
        const top = @as(f32, @floatFromInt(li)) * ft.line_h;
        if (top - f.scroll_y < 0) f.scroll_y = top;
        if (top + ft.line_h - f.scroll_y > ft.height) f.scroll_y = top + ft.line_h - ft.height;
        const total = @as(f32, @floatFromInt(ft.lines.len)) * ft.line_h;
        f.scroll_y = std.math.clamp(f.scroll_y, 0, @max(0, total - ft.height));
    }
}

/// The field gained the focus (`select_all`: from the keyboard).
pub fn focused(v: *View, n: *Node, select_all: bool) !void {
    const f = try state(v, n);
    f.focused = true;
    f.caret_on = true;
    if (select_all) {
        const len: u32 = @intCast(v.controlValue(n).len);
        try setSel(v, n, .{ .anchor = 0, .focus = len });
    } else try v.repaint(n);
}

/// The field lost the focus.
pub fn blurred(v: *View, n: *Node) !void {
    if (v.ix.handle_field == n) try hideHandle(v);
    const f = try state(v, n);
    f.focused = false;
    f.scroll_x = 0;
    try v.repaint(n);
}

// ----------------------------------------------------------------------
// Characters and words

fn cpCount(s: []const u8) u32 {
    return @intCast(std.unicode.utf8CountCodepoints(s) catch s.len);
}

/// The byte offset of the code point before `i`.
/// Whether a code point only joins to or changes the one before it, so that
/// the caret doesn't stop before it: a variation selector, a combining mark,
/// an emoji's skin tone or tag, or a joiner.
fn extendsPrevious(cp: u21) bool {
    return switch (cp) {
        0x0300...0x036F, 0x1AB0...0x1AFF, 0x1DC0...0x1DFF, 0x20D0...0x20FF, 0xFE00...0xFE0F, 0xFE20...0xFE2F, 0x200D, 0x1F3FB...0x1F3FF, 0xE0020...0xE007F => true,
        else => false,
    };
}

fn isRegional(cp: u21) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

/// The start of the character before `i`: what the caret passes and Backspace
/// takes whole (an emoji's sequence, a flag).
fn prevCluster(s: []const u8, from: u32) u32 {
    var i = prevCp(s, from);
    while (i > 0) {
        const cp = cpAt(s, i);
        const before = prevCp(s, i);
        if (extendsPrevious(cp) or cpAt(s, before) == 0x200D) {
            i = before;
        } else break;
    }
    // A flag is a pair of letters: which pair goes by how many come before.
    if (isRegional(cpAt(s, i))) {
        var letters: u32 = 0;
        var k = i;
        while (k > 0) {
            const before = prevCp(s, k);
            if (!isRegional(cpAt(s, before))) break;
            letters += 1;
            k = before;
        }
        if (letters % 2 == 1) i = prevCp(s, i);
    }
    return i;
}

/// The end of the character at `i` (see prevCluster).
fn nextCluster(s: []const u8, from: u32) u32 {
    if (from >= s.len) return @intCast(s.len);
    var i = nextCp(s, from);
    // A flag: the next letter if this one's the first of its pair.
    if (isRegional(cpAt(s, from)) and i < s.len and isRegional(cpAt(s, i))) {
        var letters: u32 = 0;
        var k = from;
        while (k > 0) {
            const before = prevCp(s, k);
            if (!isRegional(cpAt(s, before))) break;
            letters += 1;
            k = before;
        }
        if (letters % 2 == 0) i = nextCp(s, i);
    }
    while (i < s.len) {
        const cp = cpAt(s, i);
        if (extendsPrevious(cp)) {
            i = nextCp(s, i);
            // (What a joiner joins goes with it.)
            if (cp == 0x200D and i < s.len) i = nextCp(s, i);
        } else break;
    }
    return i;
}

fn prevCp(s: []const u8, i: u32) u32 {
    if (i == 0) return 0;
    var k = i - 1;
    while (k > 0 and (s[k] & 0xC0) == 0x80) k -= 1;
    return k;
}

fn nextCp(s: []const u8, i: u32) u32 {
    if (i >= s.len) return @intCast(s.len);
    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    return @intCast(@min(s.len, i + n));
}

fn cpAt(s: []const u8, i: u32) u21 {
    if (i >= s.len) return 0;
    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return s[i];
    if (i + n > s.len) return s[i];
    return std.unicode.utf8Decode(s[i .. i + n]) catch s[i];
}

const Class = enum { word, space, punct, newline };

fn classOf(cp: u21) Class {
    if (cp == '\n') return .newline;
    if (cp == ' ' or cp == '\t' or cp == 0xA0) return .space;
    if (cp < 0x80) return if (std.ascii.isAlphanumeric(@intCast(cp)) or cp == '_') .word else .punct;
    return .word;
}

/// Ctrl+Right (Windows): past the word (or punctuation) and the spaces
/// after it.
fn wordRight(s: []const u8, from: u32) u32 {
    var i = from;
    if (i >= s.len) return @intCast(s.len);
    const c0 = classOf(cpAt(s, i));
    if (c0 == .newline) return nextCp(s, i);
    if (c0 != .space) {
        while (i < s.len and classOf(cpAt(s, i)) == c0) i = nextCp(s, i);
    }
    while (i < s.len and classOf(cpAt(s, i)) == .space) i = nextCp(s, i);
    return i;
}

/// Ctrl+Left: back over spaces, then over the word (or punctuation).
fn wordLeft(s: []const u8, from: u32) u32 {
    var i = from;
    if (i == 0) return 0;
    while (i > 0 and classOf(cpAt(s, prevCp(s, i))) == .space) i = prevCp(s, i);
    if (i == 0) return 0;
    const c = classOf(cpAt(s, prevCp(s, i)));
    if (c == .newline) return prevCp(s, i);
    while (i > 0 and classOf(cpAt(s, prevCp(s, i))) == c) i = prevCp(s, i);
    return i;
}

/// The word at `at` for a double click: the word (or the run of spaces or
/// punctuation) there, with the spaces after a word (Windows).
fn wordAt(s: []const u8, at: u32) Sel {
    if (s.len == 0) return .{ .anchor = 0, .focus = 0 };
    var i = @min(at, @as(u32, @intCast(s.len)));
    // (At the end of a word: that word.)
    if (i == s.len or (i > 0 and classOf(cpAt(s, i)) != .word and classOf(cpAt(s, prevCp(s, i))) == .word)) i = prevCp(s, i);
    const c = classOf(cpAt(s, i));
    var a = i;
    while (a > 0 and classOf(cpAt(s, prevCp(s, a))) == c) a = prevCp(s, a);
    var z = nextCp(s, i);
    while (z < s.len and classOf(cpAt(s, z)) == c) z = nextCp(s, z);
    if (c == .word) while (z < s.len and classOf(cpAt(s, z)) == .space) {
        z = nextCp(s, z);
    };
    return .{ .anchor = a, .focus = z };
}

/// UTF-16 code units of a string (what maxlength counts).
fn utf16Len(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) n += if (utf8.decode(s, &i) >= 0x10000) 2 else 1;
    return n;
}

// ----------------------------------------------------------------------
// Editing

fn emit(v: *View, e: Event) !bool {
    return @import("engine.zig").dispatch(v, e);
}

/// Replaces the selection with `text` (an edit of `kind`), with its
/// beforeinput and input events. `data`: InputEvent.data.
fn replace(v: *View, n: *Node, sel: Sel, text: []const u8, kind: ev.InputType, data: ?[]const u8) !void {
    // (Typing: the touch caret handle goes, as on phones.)
    if (v.ix.handle_field == n) try hideHandle(v);
    // (A press's caret was placed in the text before this.)
    v.ix.pending_collapse = null;
    const value = v.controlValue(n);
    if (readOnly(n)) {
        // (Insertions still announce themselves.)
        if (kind == .insertText or kind == .insertLineBreak or kind == .insertFromPaste) _ = try emit(v, .{ .type = .beforeinput, .target = n, .input_type = kind, .data = data });
        return;
    }
    if (try emit(v, .{ .type = .beforeinput, .target = n, .input_type = kind, .data = data })) return;
    // (Clipboards and input methods can give invalid UTF-8.)
    const checked = try utf8.valid(v.gpa, text);
    defer if (checked.ptr != text.ptr) v.gpa.free(checked);
    var ins = checked;
    // maxlength (in UTF-16 code units) limits what is inserted.
    if (n.asElement().?.getAttribute("maxlength")) |ml| if (std.fmt.parseInt(usize, std.mem.trim(u8, ml, " "), 10) catch null) |max| {
        const kept = utf16Len(value) - utf16Len(value[sel.start()..sel.end()]);
        const room = if (max > kept) max - kept else 0;
        if (utf16Len(ins) > room) {
            var cut: usize = 0;
            var units: usize = 0;
            var it = std.unicode.Utf8View.initUnchecked(ins).iterator();
            while (it.nextCodepointSlice()) |cs| {
                const u: usize = if (cs.len == 4) 2 else 1;
                if (units + u > room) break;
                units += u;
                cut += cs.len;
            }
            ins = ins[0..cut];
        }
        if (ins.len == 0 and sel.collapsed()) return;
    };
    // (Single-line fields have no line breaks.)
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(v.gpa);
    try buf.appendSlice(v.gpa, value[0..sel.start()]);
    if (n.isHtml(.input)) {
        for (ins) |ch| if (ch != '\n' and ch != '\r') try buf.append(v.gpa, ch);
    } else try buf.appendSlice(v.gpa, ins);
    const caret: u32 = @intCast(buf.items.len);
    try buf.appendSlice(v.gpa, value[sel.end()..]);
    try v.setValueKeepSelection(n, buf.items);
    const f = try state(v, n);
    f.goal_x = null;
    try setSel(v, n, .{ .anchor = caret, .focus = caret });
    _ = try emit(v, .{ .type = .input, .target = n, .input_type = kind, .data = data });
}

/// Text typed (or committed by an input method) into the focused field.
pub fn insertText(v: *View, n: *Node, text: []const u8) !void {
    // (Control characters aren't text.)
    if (text.len == 0) return;
    for (text) |ch| if (ch < 0x20 and ch != '\t') return;
    const f = try state(v, n);
    try replace(v, n, selOf(f), text, .insertText, try dupe(v, text));
}

/// An input method's edit: bytes [start, end) of the value become the
/// text (one edit, with its beforeinput and input events), then the
/// selection goes where it says.
pub fn replaceText(v: *View, n: *Node, r: input.ReplaceText) !void {
    const value = v.controlValue(n);
    const len: u32 = @intCast(value.len);
    var a = cpFloor(value, r.start);
    var z = cpFloor(value, r.end);
    if (a > z) std.mem.swap(u32, &a, &z);
    if (a != z or r.text.len > 0) {
        const kind: ev.InputType = if (a == z) .insertText else if (r.text.len == 0) .deleteContentBackward else .insertReplacementText;
        try replace(v, n, .{ .anchor = a, .focus = z }, r.text, kind, if (r.text.len == 0) null else try dupe(v, r.text));
        // Refused or changed (readonly, maxlength, a line break in an
        // <input>, a listener): the caret stays after what went in, and the
        // host learns the field from textInputState.
        const after = v.controlValue(n);
        if (after.len != len - (z - a) + r.text.len or !std.mem.eql(u8, after[a..][0..r.text.len], r.text)) return;
    }
    const now = v.controlValue(n);
    try userSelect(v, n, .{ .anchor = cpFloor(now, r.selection_start), .focus = cpFloor(now, r.selection_end) }, false);
}

/// `i` in `s`, back to the start of its code point.
fn cpFloor(s: []const u8, i: u32) u32 {
    var k = @min(i, @as(u32, @intCast(s.len)));
    while (k > 0 and k < s.len and (s[k] & 0xC0) == 0x80) k -= 1;
    return k;
}

/// Enter in a <textarea>.
pub fn insertLineBreak(v: *View, n: *Node) !void {
    const f = try state(v, n);
    try replace(v, n, selOf(f), "\n", .insertLineBreak, null);
}

/// Text pasted by the host (after a clipboard_read request).
pub fn paste(v: *View, n: *Node, text: []const u8) !void {
    const f = try state(v, n);
    try replace(v, n, selOf(f), text, .insertFromPaste, try dupe(v, text));
}

fn dupe(v: *View, s: []const u8) ![]const u8 {
    return @import("engine.zig").dupeString(v, s);
}

/// A selection change by the user: the select event when it selects
/// something (dispatched before the next input).
fn userSelect(v: *View, n: *Node, s: Sel, quiet: bool) !void {
    const f = try state(v, n);
    const before = selOf(f);
    try setSel(v, n, s);
    if (quiet) return;
    const after = selOf(f);
    if (!after.collapsed() and (after.anchor != before.anchor or after.focus != before.focus or before.collapsed())) {
        try @import("engine.zig").queueSoon(v, .{ .type = .select, .target = n });
    }
}

/// A key pressed in the focused field (after keydown and keypress, when
/// not prevented): moves the caret, selects, deletes. Returns whether it
/// was an editing key.
pub fn keyDown(v: *View, n: *Node, k: input.Key) !bool {
    const f = try state(v, n);
    const value = v.controlValue(n);
    const len: u32 = @intCast(value.len);
    const sel = selOf(f);
    const shift = k.mods.shift;
    const word = k.mods.ctrl or k.mods.alt;
    const key = k.key;
    const eq = std.mem.eql;
    // (A read-only field has no caret to move.)
    if (readOnly(n) and (eq(u8, key, "ArrowLeft") or eq(u8, key, "ArrowRight") or eq(u8, key, "ArrowUp") or eq(u8, key, "ArrowDown") or eq(u8, key, "Home") or eq(u8, key, "End"))) return true;
    // Moving: with Shift the selection's focus moves, else the caret
    // (a selection collapses to its side first).
    if (eq(u8, key, "ArrowLeft") or eq(u8, key, "ArrowRight")) {
        const right = eq(u8, key, "ArrowRight");
        f.goal_x = null;
        if (!shift and !sel.collapsed() and !word) {
            const at = if (right) sel.end() else sel.start();
            try userSelect(v, n, .{ .anchor = at, .focus = at }, true);
            return true;
        }
        const from = sel.focus;
        const to = if (right) (if (word) wordRight(value, from) else nextCluster(value, from)) else (if (word) wordLeft(value, from) else prevCluster(value, from));
        try userSelect(v, n, if (shift) .{ .anchor = sel.anchor, .focus = to } else .{ .anchor = to, .focus = to }, !shift);
        return true;
    }
    if (eq(u8, key, "Home") or eq(u8, key, "End") or eq(u8, key, "ArrowUp") or eq(u8, key, "ArrowDown")) {
        var arena = std.heap.ArenaAllocator.init(v.gpa);
        defer arena.deinit();
        const ft = (try geometry(v, n, arena.allocator())) orelse return true;
        const cp = ft.cpOfByte(sel.focus);
        const li = ft.lineOf(cp);
        var to_cp: u32 = cp;
        if (eq(u8, key, "Home")) {
            to_cp = if (k.mods.ctrl) 0 else ft.lines[li].start;
            f.goal_x = null;
        } else if (eq(u8, key, "End")) {
            to_cp = if (k.mods.ctrl) @intCast(ft.cps.len) else ft.lines[li].end;
            f.goal_x = null;
        } else {
            if (!ft.multiline) return false;
            const up = eq(u8, key, "ArrowUp");
            const gx = f.goal_x orelse ft.xOf(cp);
            if (up) {
                to_cp = if (li == 0) 0 else ft.cpAt(gx, li - 1);
            } else {
                to_cp = if (li + 1 >= ft.lines.len) @intCast(ft.cps.len) else ft.cpAt(gx, li + 1);
            }
            f.goal_x = gx;
        }
        const to = ft.bytes[to_cp];
        try userSelect(v, n, if (shift) .{ .anchor = sel.anchor, .focus = to } else .{ .anchor = to, .focus = to }, !shift);
        return true;
    }
    if (eq(u8, key, "Backspace") or eq(u8, key, "Delete")) {
        if (readOnly(n)) return true;
        const back = eq(u8, key, "Backspace");
        if (!sel.collapsed()) {
            try replace(v, n, sel, "", if (back) .deleteContentBackward else .deleteContentForward, null);
            return true;
        }
        const at = sel.focus;
        const other = if (back) (if (word) wordLeft(value, at) else prevCluster(value, at)) else (if (word) wordRight(value, at) else nextCluster(value, at));
        if (other == at) return true;
        const kind: ev.InputType = if (back) (if (word) .deleteWordBackward else .deleteContentBackward) else (if (word) .deleteWordForward else .deleteContentForward);
        try replace(v, n, .{ .anchor = @min(at, other), .focus = @max(at, other) }, "", kind, null);
        return true;
    }
    if (k.mods.ctrl and !k.mods.alt) {
        const lower = if (key.len == 1) std.ascii.toLower(key[0]) else 0;
        switch (lower) {
            'a' => {
                f.goal_x = null;
                try userSelect(v, n, .{ .anchor = 0, .focus = len }, false);
                return true;
            },
            'c', 'x' => {
                if (sel.collapsed() or isPassword(n)) return true;
                _ = try emit(v, .{ .type = .clipboard_write, .target = n, .value = try dupe(v, value[sel.start()..sel.end()]) });
                if (lower == 'x' and !readOnly(n)) try replace(v, n, sel, "", .deleteByCut, null);
                return true;
            },
            'v' => {
                if (!readOnly(n)) _ = try emit(v, .{ .type = .clipboard_read, .target = n });
                return true;
            },
            else => {},
        }
    }
    return false;
}

// ----------------------------------------------------------------------
// The mouse

/// The caret position (byte offset) at a viewport point.
fn offsetAt(v: *View, n: *Node, x: f32, y: f32) !u32 {
    var arena = std.heap.ArenaAllocator.init(v.gpa);
    defer arena.deinit();
    const ft = (try geometry(v, n, arena.allocator())) orelse return 0;
    const f = try state(v, n);
    const res = v.layoutResult() orelse return 0;
    const b = res.boxes.get(n) orelse return 0;
    // (The point in the field's painting coordinates: scrolled, transformed.)
    const p = @import("hit.zig").toLocal(b, false, x, y) orelse return 0;
    const dx = p[0] - ft.left + f.scroll_x;
    const li = ft.lineAt(p[1] + f.scroll_y);
    return ft.bytes[ft.cpAt(dx, li)];
}

/// A press in the field: places the caret (count 1), selects a word (2) or
/// everything (3); with Shift, extends the selection.
pub fn mouseDown(v: *View, n: *Node, p: input.Pointer, count: u8) !void {
    const ix = &v.ix;
    const f = try state(v, n);
    const at = try offsetAt(v, n, p.x, p.y);
    const value = v.controlValue(n);
    const sel = selOf(f);
    f.goal_x = null;
    ix.selecting = n;
    ix.press_field = n;
    ix.select_from = .{ p.x, p.y };
    ix.pending_collapse = null;
    if (count >= 3) {
        try setSel(v, n, .{ .anchor = 0, .focus = @intCast(value.len) });
        return;
    }
    if (count == 2) {
        try setSel(v, n, wordAt(value, at));
        return;
    }
    if (p.mods.shift) {
        try setSel(v, n, .{ .anchor = sel.anchor, .focus = at });
        return;
    }
    // In the selection: kept (it could be dragged); collapsed at release
    // unless the pointer moves.
    if (!sel.collapsed() and at >= sel.start() and at <= sel.end() and f.focused) {
        ix.pending_collapse = at;
        ix.selecting = null;
        return;
    }
    try setSel(v, n, .{ .anchor = at, .focus = at });
}

/// The touch caret handle shows on the field (`hide_at`: until then, the
/// host's clock; null: until it's hidden).
pub fn showHandle(v: *View, n: *Node, hide_at: ?f64) !void {
    if (v.ix.handle_field) |old| if (old != n) try hideHandle(v);
    const f = try state(v, n);
    if (!f.handle) try v.repaint(n);
    f.handle = true;
    v.ix.handle_field = n;
    v.ix.handle_hide_at = hide_at;
}

/// The touch caret handle goes (typing, the focus or a mouse elsewhere, or
/// its time is up).
pub fn hideHandle(v: *View) !void {
    const n = v.ix.handle_field orelse return;
    v.ix.handle_field = null;
    v.ix.handle_hide_at = null;
    const f = try state(v, n);
    if (f.handle) try v.repaint(n);
    f.handle = false;
}

pub const HandleKind = fieldtext.HandleKind;

/// A finger on one of the field's handles: which, and where its caret goes
/// for the finger at (x, y): (x, y) plus `offset`.
pub const HandleHit = struct { kind: HandleKind, offset: [2]f32 };

/// The handle of the field (if they show) under the finger at (x, y), the
/// nearest.
pub fn handleHit(v: *View, n: *Node, x: f32, y: f32) !?HandleHit {
    const f = try state(v, n);
    if (!f.handle or !f.focused) return null;
    var arena = std.heap.ArenaAllocator.init(v.gpa);
    defer arena.deinit();
    const ft = (try geometry(v, n, arena.allocator())) orelse return null;
    const res = v.layoutResult() orelse return null;
    const b = res.boxes.get(n) orelse return null;
    const p = @import("hit.zig").toLocal(b, false, x, y) orelse return null;
    var hs: [2]?fieldtext.Handle = .{ null, null };
    if (f.selection_start == f.selection_end) {
        hs[0] = ft.handleAt(f.selection_end, f.scroll_x, f.scroll_y, .caret);
    } else {
        hs[0] = ft.handleAt(@min(f.selection_start, f.selection_end), f.scroll_x, f.scroll_y, .start);
        hs[1] = ft.handleAt(@max(f.selection_start, f.selection_end), f.scroll_x, f.scroll_y, .end);
    }
    var best: ?HandleHit = null;
    var best_d: f32 = fieldtext.handle_reach * fieldtext.handle_reach;
    for (hs) |oh| if (oh) |h| {
        const dx = p[0] - h.middle[0];
        const dy = p[1] - h.middle[1];
        const d = dx * dx + dy * dy;
        if (d > best_d) continue;
        best_d = d;
        best = .{ .kind = h.kind, .offset = .{ h.caret_middle[0] - p[0], h.caret_middle[1] - p[1] } };
    };
    return best;
}

/// A handle dragged to (x, y): the caret, or the selection's end it is
/// (a selection keeps a character at least).
pub fn handleTo(v: *View, n: *Node, kind: HandleKind, x: f32, y: f32) !void {
    if (kind == .caret) return caretTo(v, n, x, y);
    const f = try state(v, n);
    const value = v.controlValue(n);
    const a = @min(f.selection_start, f.selection_end);
    const z = @max(f.selection_start, f.selection_end);
    var at = try offsetAt(v, n, x, y);
    f.goal_x = null;
    if (kind == .start) {
        if (at >= z) at = prevCp(value, z);
        try setSel(v, n, .{ .anchor = z, .focus = at });
    } else {
        if (at <= a) at = nextCp(value, a);
        try setSel(v, n, .{ .anchor = a, .focus = at });
    }
}

/// A long press in the field: the word there is selected (between words,
/// or in an empty field: the caret goes there).
pub fn longPress(v: *View, n: *Node, x: f32, y: f32) !void {
    const f = try state(v, n);
    f.goal_x = null;
    const at = try offsetAt(v, n, x, y);
    const value = v.controlValue(n);
    const w = wordAt(value, at);
    // (The word alone, not the spaces after it.)
    const word = std.mem.trimEnd(u8, value[w.start()..w.end()], " \t\r\n");
    if (std.mem.trim(u8, word, " \t\r\n").len == 0) return setSel(v, n, .{ .anchor = at, .focus = at });
    try setSel(v, n, .{ .anchor = w.start(), .focus = w.start() + @as(u32, @intCast(word.len)) });
}

/// The commands of a touch text menu.
pub const Command = enum { cut, copy, paste, select_all };

/// A text menu's command on the field (cut and copy: the selection to the
/// host's clipboard, clipboard_write; paste: asked of the host,
/// clipboard_read, which then pastes).
pub fn command(v: *View, n: *Node, cmd: Command) !void {
    const f = try state(v, n);
    const value = v.controlValue(n);
    const sel = selOf(f);
    switch (cmd) {
        .cut, .copy => {
            if (sel.collapsed() or isPassword(n)) return;
            _ = try emit(v, .{ .type = .clipboard_write, .target = n, .value = try dupe(v, value[sel.start()..sel.end()]) });
            if (cmd == .cut and !readOnly(n)) {
                try replace(v, n, sel, "", .deleteByCut, null);
            } else {
                // (Copied: the caret after it, as on phones.)
                try hideHandle(v);
                try setSel(v, n, .{ .anchor = sel.end(), .focus = sel.end() });
            }
        },
        .paste => if (!readOnly(n)) {
            _ = try emit(v, .{ .type = .clipboard_read, .target = n });
        },
        .select_all => {
            f.goal_x = null;
            try userSelect(v, n, .{ .anchor = 0, .focus = @intCast(value.len) }, false);
            try showHandle(v, n, null);
        },
    }
}

/// The field's selection (or caret) in the viewport: x, y, width, height
/// (to put a menu by); null when not laid out.
pub fn selectionRect(v: *View, n: *Node) !?[4]f32 {
    const f = try state(v, n);
    var arena = std.heap.ArenaAllocator.init(v.gpa);
    defer arena.deinit();
    const ft = (try geometry(v, n, arena.allocator())) orelse return null;
    const res = v.layoutResult() orelse return null;
    const b = res.boxes.get(n) orelse return null;
    const a = ft.caretAt(@min(f.selection_start, f.selection_end), f.scroll_x, f.scroll_y);
    const z = ft.caretAt(@max(f.selection_start, f.selection_end), f.scroll_x, f.scroll_y);
    // (Over more lines: the field's width.)
    const one_line = a.top == z.top;
    const x0 = if (one_line) @min(a.x, z.x) else ft.left;
    const x1 = if (one_line) @max(a.x, z.x) + 1 else ft.left + ft.width;
    const top = @max(a.top, ft.top);
    const bottom = @min(z.bottom, ft.top + ft.height);
    const hit_mod = @import("hit.zig");
    const p0 = hit_mod.toViewport(b, x0, top);
    const p1 = hit_mod.toViewport(b, x1, @max(top, bottom));
    return .{ @min(p0[0], p1[0]), @min(p0[1], p1[1]), @abs(p1[0] - p0[0]), @abs(p1[1] - p0[1]) };
}

/// A touch held on the field, then moved: the caret follows the finger.
pub fn caretTo(v: *View, n: *Node, x: f32, y: f32) !void {
    const f = try state(v, n);
    f.goal_x = null;
    const at = try offsetAt(v, n, x, y);
    try setSel(v, n, .{ .anchor = at, .focus = at });
}

/// How many lines the field's text takes at its width in the current
/// layout (null: not laid out).
pub fn lineCount(v: *View, n: *Node) !?usize {
    var arena: std.heap.ArenaAllocator = .init(v.gpa);
    defer arena.deinit();
    const g = try geometry(v, n, arena.allocator()) orelse return null;
    return @max(g.lines.len, 1);
}

/// The pointer moves with the button down after a press in the field.
pub fn mouseDrag(v: *View, n: *Node, p: input.Pointer) !void {
    const ix = &v.ix;
    if (ix.pending_collapse != null) {
        if (@abs(p.x - ix.select_from[0]) > 3 or @abs(p.y - ix.select_from[1]) > 3) ix.pending_collapse = null;
        return;
    }
    if (ix.selecting != n) return;
    const f = try state(v, n);
    const at = try offsetAt(v, n, p.x, p.y);
    try setSel(v, n, .{ .anchor = selOf(f).anchor, .focus = at });
}

/// The button is released after a press in the field.
pub fn mouseUp(v: *View, n: *Node) !void {
    const ix = &v.ix;
    const f = try state(v, n);
    if (ix.pending_collapse) |at| try setSel(v, n, .{ .anchor = at, .focus = at });
    const had_press = ix.press_field == n;
    ix.pending_collapse = null;
    ix.selecting = null;
    ix.press_field = null;
    if (had_press and !selOf(f).collapsed()) _ = try emit(v, .{ .type = .select, .target = n });
}

test "the caret passes an emoji's sequence whole" {
    const family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}";
    const thumb = "\u{1F44D}\u{1F3FD}";
    const heart = "\u{2764}\u{FE0F}";
    const flag = "\u{1F1EC}\u{1F1E7}";
    for ([_][]const u8{ family, thumb, heart, flag, "e\u{0301}", "x" }) |one| {
        var buf: [64]u8 = undefined;
        const s = try std.fmt.bufPrint(&buf, "a{s}b", .{one});
        const end: u32 = @intCast(1 + one.len);
        try std.testing.expectEqual(@as(u32, 1), prevCluster(s, end));
        try std.testing.expectEqual(end, nextCluster(s, 1));
    }
    // Two flags are two pairs.
    const flags = flag ++ flag;
    try std.testing.expectEqual(@as(u32, flag.len), prevCluster(flags, flags.len));
    try std.testing.expectEqual(@as(u32, 0), prevCluster(flags, flag.len));
    try std.testing.expectEqual(@as(u32, flag.len), nextCluster(flags, 0));
    try std.testing.expectEqual(@as(u32, flags.len), nextCluster(flags, flag.len));
    // At the ends.
    try std.testing.expectEqual(@as(u32, 0), prevCluster(thumb, thumb.len));
    try std.testing.expectEqual(@as(u32, thumb.len), nextCluster(thumb, 0));
    // A selector with nothing before it can't run off the start.
    try std.testing.expectEqual(@as(u32, 0), prevCluster("\u{FE0F}", 3));
}

test "word boundaries" {
    const s = "ellzYo worl";
    try std.testing.expectEqual(@as(u32, 7), wordRight(s, 0));
    try std.testing.expectEqual(@as(u32, 0), wordLeft(s, 7));
    try std.testing.expectEqual(@as(u32, 11), wordRight(s, 7));
    const w = wordAt("new", 1);
    try std.testing.expectEqual(@as(u32, 0), w.anchor);
    try std.testing.expectEqual(@as(u32, 3), w.focus);
    const w2 = wordAt("hello world", 2);
    try std.testing.expectEqual(@as(u32, 6), w2.focus);
    try std.testing.expectEqual(@as(u32, 0), wordLeft("line1\nline2", 5));
}
