//! Events a View reports (View.events()): the DOM events the input
//! produced, in the order a browser dispatches them, with their targets,
//! plus Limn's own: `action` (an element with data-action was activated)
//! and `navigate` (a link was activated).

const dom = @import("../dom.zig");
const Node = dom.Node;
const input = @import("input.zig");

pub const EventType = enum {
    pointerover,
    pointerenter,
    pointerdown,
    pointermove,
    pointerup,
    pointercancel,
    pointerout,
    pointerleave,
    gotpointercapture,
    lostpointercapture,
    mouseover,
    mouseenter,
    mousedown,
    mousemove,
    mouseup,
    mouseout,
    mouseleave,
    click,
    dblclick,
    auxclick,
    contextmenu,
    focus,
    blur,
    focusin,
    focusout,
    keydown,
    keypress,
    keyup,
    beforeinput,
    input,
    change,
    toggle,
    beforetoggle,
    /// A button with commandfor was activated: `target` the element it
    /// controls, `value` the command (built in, or custom: "--name"),
    /// `related` the button.
    command,
    submit,
    reset,
    invalid,
    select,
    wheel,
    scroll,
    scrollend,
    close,
    cancel,
    compositionstart,
    compositionupdate,
    compositionend,
    // Limn's own (not DOM events).
    /// An element with a data-action attribute was activated (clicked, or
    /// Enter/Space on it): `value` is the attribute, `target` the element.
    action,
    /// A link was activated: `value` is its href.
    navigate,
    /// Text was copied or cut: `value` is the text for the clipboard.
    clipboard_write,
    /// The user asked to paste: the host answers with a `paste` input
    /// holding the clipboard's text.
    clipboard_read,
    /// The user asked to open a <select>'s list (a press on it, Alt+Down
    /// or F4): the host shows the options (View.selectOption() picks one).
    picker,
    /// The user changed a form control with data-model: `value` is the
    /// key, `data` the new value ("true"/"false" for checkboxes and
    /// radios).
    model,

    pub fn name(t: EventType) []const u8 {
        return @tagName(t);
    }

    /// Whether the event bubbles (Event.bubbles in the DOM).
    fn bubbles(t: EventType) bool {
        return switch (t) {
            .pointerenter, .pointerleave, .mouseenter, .mouseleave, .focus, .blur, .toggle, .beforetoggle, .command, .scrollend, .close, .cancel, .invalid, .action, .navigate, .clipboard_write, .clipboard_read, .model, .picker => false,
            // (Scroll events bubble from the document only.)
            .scroll => false,
            .pointerover, .pointerdown, .pointermove, .pointerup, .pointercancel, .pointerout, .gotpointercapture, .lostpointercapture, .mouseover, .mousedown, .mousemove, .mouseup, .mouseout, .click, .dblclick, .auxclick, .contextmenu, .focusin, .focusout, .keydown, .keypress, .keyup, .beforeinput, .input, .change, .submit, .reset, .select, .wheel, .compositionstart, .compositionupdate, .compositionend => true,
        };
    }

    /// Whether preventing it stops a default action.
    pub fn cancelable(t: EventType) bool {
        return switch (t) {
            .pointerdown, .pointermove, .pointerup, .pointerover, .pointerout, .mousedown, .mousemove, .mouseup, .mouseover, .mouseout, .click, .dblclick, .auxclick, .contextmenu, .keydown, .keypress, .keyup, .beforeinput, .submit, .reset, .invalid, .wheel, .cancel, .beforetoggle, .command => true,
            .pointerenter, .pointercancel, .pointerleave, .gotpointercapture, .lostpointercapture, .mouseenter, .mouseleave, .focus, .blur, .focusin, .focusout, .input, .change, .toggle, .select, .scroll, .scrollend, .close, .compositionstart, .compositionupdate, .compositionend, .action, .navigate, .clipboard_write, .clipboard_read, .picker, .model => false,
        };
    }

    fn isLimn(t: EventType) bool {
        return t == .action or t == .navigate or t == .clipboard_write or t == .clipboard_read or t == .model or t == .picker;
    }
};

/// InputEvent.inputType.
// zlinter-disable field_naming - the tags are the DOM's inputType strings (the C interface hands out their names)
pub const InputType = enum {
    none,
    insertText,
    insertLineBreak,
    insertParagraph,
    insertFromPaste,
    insertFromDrop,
    insertCompositionText,
    insertReplacementText,
    deleteContentBackward,
    deleteContentForward,
    deleteWordBackward,
    deleteWordForward,
    deleteByCut,
    historyUndo,
    historyRedo,
};
// zlinter-enable field_naming

pub const Event = struct {
    type: EventType,
    target: *Node,
    /// relatedTarget (the other element of a boundary or focus change).
    related: ?*Node = null,
    // Pointer and mouse events.
    pointer_id: u32 = 0,
    pointer_type: input.PointerType = .mouse,
    x: f32 = 0,
    y: f32 = 0,
    /// MouseEvent.button (-1 for pointer events without a button change).
    button: i8 = 0,
    buttons: u8 = 0,
    /// UIEvent.detail (the click count for mouse button events).
    detail: u32 = 0,
    mods: input.Modifiers = .{},
    // Keyboard events.
    key: []const u8 = "",
    code: []const u8 = "",
    repeat: bool = false,
    // Input events.
    input_type: InputType = .none,
    data: ?[]const u8 = null,
    // Wheel events.
    delta_x: f32 = 0,
    delta_y: f32 = 0,
    /// action: the data-action value; navigate: the href; toggle and
    /// beforetoggle: the new state ("open", "closed"); command: the command.
    value: []const u8 = "",
    /// A listener prevented its default action.
    prevented: bool = false,
};

/// What a listener (View.listener) does with an event as it is dispatched.
const Response = struct {
    prevent_default: bool = false,
};

/// Called synchronously for each event as it is dispatched (before the
/// default action), for hosts that cancel default actions; the events also
/// go to the queue.
pub const Listener = struct {
    ptr: ?*anyopaque = null,
    handle: *const fn (ptr: ?*anyopaque, ev: *const Event) Response,
};
