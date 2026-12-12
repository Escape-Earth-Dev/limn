//! View: the top layer (dialogs and popovers).

const std = @import("std");
const dom = @import("../dom.zig");
const Node = dom.Node;
const cascade = @import("../style/cascade.zig");
const engine = @import("../interact/engine.zig");
const activation = @import("../interact/activation.zig");
const view_mod = @import("../view.zig");
const View = view_mod.View;

fn enterTopLayer(v: *View, el: *Node, kind: dom.TopLayerKind) !void {
    if (v.doc.topLayerKind(el) != null) leaveTopLayerQuiet(v, el);
    try v.doc.top_layer.append(v.doc.heap(), .{ .node = el, .kind = kind, .return_focus = v.ix.focus });
    try v.noteAttr(el, cascade.top_layer_attr);
    v.ix.rehover = true;
}

fn leaveTopLayerQuiet(v: *View, el: *Node) void {
    for (v.doc.top_layer.items, 0..) |e, k| if (e.node == el) {
        _ = v.doc.top_layer.orderedRemove(k);
        return;
    };
}

fn leaveTopLayer(v: *View, el: *Node) !void {
    if (v.doc.topLayerKind(el) == null) return;
    leaveTopLayerQuiet(v, el);
    try v.noteAttr(el, cascade.top_layer_attr);
    v.ix.rehover = true;
}

/// Opens a dialog as modal (dialog.showModal()): in the top layer with
/// its ::backdrop, the rest of the document inert, the focus inside.
pub fn showModal(v: *View, dialog: *Node) !void {
    if (!dialog.isHtml(.dialog)) return error.NotADialog;
    if (v.doc.topLayerKind(dialog) == .modal) return;
    if (try engine.dispatch(v, .{ .type = .beforetoggle, .target = dialog, .value = "open" })) return;
    try engine.queueTask(v, .{ .type = .toggle, .target = dialog, .value = "open" });
    v.dialog_return_focus = v.ix.focus;
    try v.setAttribute(dialog, "open", "");
    try enterTopLayer(v, dialog, .modal);
    try v.flushLayout();
    try engine.dialogFocus(v, dialog);
}

/// Opens a dialog, not modal (dialog.show()).
pub fn showDialog(v: *View, dialog: *Node) !void {
    if (!dialog.isHtml(.dialog)) return error.NotADialog;
    if (dialog.asElement().?.hasAttribute("open")) return;
    if (try engine.dispatch(v, .{ .type = .beforetoggle, .target = dialog, .value = "open" })) return;
    try engine.queueTask(v, .{ .type = .toggle, .target = dialog, .value = "open" });
    v.dialog_return_focus = v.ix.focus;
    try v.setAttribute(dialog, "open", "");
}

/// Closes a dialog (dialog.close(value)): the close event follows at
/// the next frame; a modal one gives the focus back.
pub fn closeDialog(v: *View, dialog: *Node, return_value: ?[]const u8) !void {
    const e = dialog.asElement() orelse return;
    if (!e.hasAttribute("open")) return;
    const was_modal = v.doc.topLayerKind(dialog) == .modal or (if (v.ix.focus) |f| dialog.isInclusiveAncestorOf(f) else false);
    _ = try engine.dispatch(v, .{ .type = .beforetoggle, .target = dialog, .value = "closed" });
    try v.removeAttribute(dialog, "open");
    try leaveTopLayer(v, dialog);
    if (return_value) |rv| try v.setAttribute(dialog, "data-return-value", rv);
    try engine.queueTask(v, .{ .type = .close, .target = dialog });
    try engine.queueTask(v, .{ .type = .toggle, .target = dialog, .value = "closed" });
    if (was_modal) {
        try v.flushLayout();
        const back = v.dialog_return_focus;
        v.dialog_return_focus = null;
        const live = if (back) |b| v.doc.root().isInclusiveAncestorOf(b) else false;
        _ = try v.focusElement(if (live) back else null);
    }
}

/// A close request (Escape, dialog.requestClose()): the cancel event,
/// then (unless prevented) the dialog closes.
pub fn requestClose(v: *View, dialog: *Node) !void {
    if (try engine.dispatch(v, .{ .type = .cancel, .target = dialog })) return;
    try v.closeDialog(dialog, null);
}

/// Shows a popover (element.showPopover()), with beforetoggle (it can
/// be cancelled) and toggle events.
pub fn showPopover(v: *View, el: *Node) !void {
    const e = el.asElement() orelse return;
    if (!e.hasAttribute("popover")) return error.NotAPopover;
    if (v.doc.topLayerKind(el) != null) return;
    if (try engine.dispatch(v, .{ .type = .beforetoggle, .target = el, .value = "open" })) return;
    // (An auto popover hides the other auto popovers outside it.)
    if (isAutoPopover(e)) try v.hideAutoPopoversOutside(el);
    try enterTopLayer(v, el, .popover);
    try engine.queueTask(v, .{ .type = .toggle, .target = el, .value = "open" });
    try v.flushLayout();
    try activation.popoverFocus(v, el);
}

/// Hides a popover (element.hidePopover()); the focus, if in it, goes
/// back to where it was when it showed.
pub fn hidePopover(v: *View, el: *Node) !void {
    return v.hidePopoverFocus(el, true);
}

/// hidePopover(), giving the focus back or not (light dismiss doesn't).
pub fn hidePopoverFocus(v: *View, el: *Node, focus_back: bool) !void {
    if (v.doc.topLayerKind(el) != .popover) return;
    var back: ?*Node = null;
    for (v.doc.top_layer.items) |entry| if (entry.node == el) {
        back = entry.return_focus;
    };
    _ = try engine.dispatch(v, .{ .type = .beforetoggle, .target = el, .value = "closed" });
    const had_focus = if (v.ix.focus) |f| el.isInclusiveAncestorOf(f) else false;
    try leaveTopLayer(v, el);
    if (focus_back and had_focus) if (back) |b| if (v.doc.root().isInclusiveAncestorOf(b)) {
        try v.flushLayout();
        _ = try v.focusElement(b);
    };
    try engine.queueTask(v, .{ .type = .toggle, .target = el, .value = "closed" });
}

pub fn togglePopover(v: *View, el: *Node) !void {
    if (v.doc.topLayerKind(el) == .popover) try v.hidePopover(el) else try v.showPopover(el);
}

fn isAutoPopover(e: *const dom.Element) bool {
    const p = e.getAttribute("popover") orelse return false;
    return p.len == 0 or std.ascii.eqlIgnoreCase(p, "auto");
}

/// Hides the auto popovers that don't contain `n` (light dismiss, or
/// another auto popover showing).
pub fn hideAutoPopoversOutside(v: *View, n: ?*Node) !void {
    var i = v.doc.top_layer.items.len;
    while (i > 0) {
        i -= 1;
        if (i >= v.doc.top_layer.items.len) continue;
        const entry = v.doc.top_layer.items[i];
        if (entry.kind != .popover) continue;
        const e = entry.node.asElement().?;
        if (!isAutoPopover(e)) continue;
        if (n) |x| if (entry.node.isInclusiveAncestorOf(x)) continue;
        try v.hidePopoverFocus(entry.node, false);
    }
}
