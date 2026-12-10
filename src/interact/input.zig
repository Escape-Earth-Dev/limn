//! Input the host feeds to a View (View.input()): pointer (mouse, pen,
//! touch), wheel, keyboard and text input, in viewport coordinates (CSS px).
//! Hosts translate their platform's events into these; the names follow the
//! web platform (KeyboardEvent.key / .code, PointerEvent.pointerType).

const std = @import("std");

pub const PointerType = enum {
    mouse,
    pen,
    touch,

    pub fn name(t: PointerType) []const u8 {
        return @tagName(t);
    }
};

/// A mouse button, numbered as MouseEvent.button.
pub const Button = enum(u8) {
    left = 0,
    middle = 1,
    right = 2,
    back = 3,
    forward = 4,

    /// The bit of the button in MouseEvent.buttons.
    pub fn bit(b: Button) u8 {
        return switch (b) {
            .left => 1,
            .right => 2,
            .middle => 4,
            .back => 8,
            .forward => 16,
        };
    }
};

pub const Modifiers = packed struct(u8) {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    meta: bool = false,
    _pad: u4 = 0,

    pub fn none(m: Modifiers) bool {
        return !m.shift and !m.ctrl and !m.alt and !m.meta;
    }
};

pub const Pointer = struct {
    /// Identifies a pointer (each touch point its own; the mouse 1).
    id: u32 = 1,
    kind: PointerType = .mouse,
    /// Viewport coordinates (CSS px).
    x: f32,
    y: f32,
    /// The button pressed or released (pointer_down / pointer_up).
    button: Button = .left,
    mods: Modifiers = .{},
    /// The click count, when the host knows it (its platform's double-click
    /// time and distance); null: counted by the view.
    click_count: ?u8 = null,
    /// When it happened (seconds, the host's clock); null: the view's time.
    time: ?f64 = null,
};

pub const Key = struct {
    /// KeyboardEvent.key: the character ("a", "A", " ") or the key's name
    /// ("Enter", "Tab", "ArrowLeft", "Shift"...).
    key: []const u8,
    /// KeyboardEvent.code: the physical key ("KeyA", "Space", "Enter"...).
    code: []const u8 = "",
    mods: Modifiers = .{},
    repeat: bool = false,
};

pub const WheelMode = enum { pixel, line, page };

pub const Wheel = struct {
    x: f32,
    y: f32,
    dx: f32 = 0,
    dy: f32 = 0,
    mode: WheelMode = .pixel,
    mods: Modifiers = .{},
};

/// Text being composed by an input method (IME preedit).
pub const Composition = struct {
    text: []const u8,
    /// The caret within `text` (byte offset).
    cursor: u32 = 0,
};

/// An input method's edit of the focused field (autocorrect, a suggestion,
/// swipe or voice typing, deleting a word): bytes [start, end) of its value
/// become `text`, then the selection is [selection_start, selection_end)
/// of the result. All byte offsets. Input methods edit text the field
/// already has, so send their edits as these, never as Backspace keys and
/// text worked out from a copy of the text kept elsewhere (that copy goes
/// stale: see "Text input" in docs/interaction.md).
pub const ReplaceText = struct {
    start: u32,
    end: u32,
    text: []const u8,
    selection_start: u32,
    selection_end: u32,

    /// The replacement that turns `old` into `new`, for platforms that
    /// report the whole text after an edit (Android's InputConnection)
    /// rather than what changed. `caret`: the caret in `old` (an edit
    /// starts at or before it, which settles which change it was when
    /// several would do, as typing "a" into "aa"). The selection is `new`'s.
    pub fn between(old: []const u8, caret: u32, new: []const u8, selection_start: u32, selection_end: u32) ReplaceText {
        // What the two have in common at the start (up to the caret) and at
        // the end, on code point boundaries.
        var a: usize = 0;
        const most = @min(@min(old.len, new.len), caret);
        while (a < most and old[a] == new[a]) a += 1;
        while (a > 0 and a < old.len and (old[a] & 0xC0) == 0x80) a -= 1;
        var z: usize = 0;
        while (z < old.len - a and z < new.len - a and old[old.len - 1 - z] == new[new.len - 1 - z]) z += 1;
        while (z > 0 and (old[old.len - z] & 0xC0) == 0x80) z -= 1;
        return .{
            .start = @intCast(a),
            .end = @intCast(old.len - z),
            .text = new[a .. new.len - z],
            .selection_start = selection_start,
            .selection_end = selection_end,
        };
    }
};

/// The focused text field as an input method should have it
/// (View.textInputState): hosts tell the platform's input method whenever
/// this differs from what it last had.
pub const TextInputState = struct {
    field: *@import("../dom.zig").Node,
    value: []const u8,
    /// The selection (byte offsets into `value`).
    selection_start: u32,
    selection_end: u32,
};

pub const Input = union(enum) {
    pointer_move: Pointer,
    pointer_down: Pointer,
    pointer_up: Pointer,
    /// The platform cancelled a pointer (e.g. a touch became a gesture).
    pointer_cancel: u32,
    /// The pointer left the window (no element is under it any more).
    pointer_leave: u32,
    wheel: Wheel,
    key_down: Key,
    key_up: Key,
    /// Text entered (committed by the keyboard or an input method).
    text: []const u8,
    composition: Composition,
    composition_end,
    replace_text: ReplaceText,
    /// Text pasted from the clipboard (the answer to a clipboard_read
    /// event, or the host's own paste command).
    paste: []const u8,
    /// The window gained or lost the focus.
    window_focus: bool,
};

test "replacements between texts" {
    const t = std.testing;
    // Autocorrect: "teh" becomes "the".
    var r = ReplaceText.between("teh cat", 3, "the cat", 3, 3);
    try t.expectEqual(@as(u32, 1), r.start);
    try t.expectEqual(@as(u32, 3), r.end);
    try t.expectEqualStrings("he", r.text);
    // Typing "a" into "aa" at the caret, not at the end.
    r = ReplaceText.between("aa", 1, "aaa", 2, 2);
    try t.expectEqual(@as(u32, 1), r.start);
    try t.expectEqual(@as(u32, 1), r.end);
    try t.expectEqualStrings("a", r.text);
    // A deleted multi-byte character goes whole.
    r = ReplaceText.between("caf\u{e9}\u{e9}", 7, "caf\u{e9}", 5, 5);
    try t.expectEqual(@as(u32, 5), r.start);
    try t.expectEqual(@as(u32, 7), r.end);
    try t.expectEqualStrings("", r.text);
    // Code points sharing a lead byte: the change takes the whole one.
    r = ReplaceText.between("x\u{e9}", 3, "x\u{e8}", 3, 3);
    try t.expectEqual(@as(u32, 1), r.start);
    try t.expectEqualStrings("\u{e8}", r.text);
    // Nothing changed.
    r = ReplaceText.between("same", 2, "same", 0, 4);
    try t.expectEqual(r.start, r.end);
    try t.expectEqualStrings("", r.text);
}

/// Whether a key produces a character (KeyboardEvent.key of one code point).
pub fn isPrintable(key: []const u8) bool {
    if (key.len == 0) return false;
    const n = std.unicode.utf8CountCodepoints(key) catch return false;
    return n == 1 and key[0] >= 0x20 and key[0] != 0x7F;
}
