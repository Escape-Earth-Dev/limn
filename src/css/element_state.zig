//! The element states pseudo-classes test: form controls and constraint
//! validation, directionality, language, editing and default buttons.

const std = @import("std");
const selector = @import("selector.zig");
const dom = @import("../dom.zig");
const Node = dom.Node;
const eq = selector.eq;
const regex = @import("regex.zig");

pub fn isDisabledFormControl(node: *Node) bool {
    const e = &node.data.element;
    if (e.namespace != .html) return false;
    // zlinter-disable-next-line require_exhaustive_enum_switch - over the ~150 HTML tags; the else arm is every tag not listed
    switch (e.tag) {
        .button, .input, .select, .textarea, .fieldset, .optgroup => {},
        .option => {
            if (e.hasAttribute("disabled")) return true;
            if (node.parent) |p| if (p.isHtml(.optgroup) and p.data.element.hasAttribute("disabled")) return true;
            // An option of a disabled select is disabled too.
            var anc = node.parent;
            while (anc) |x| : (anc = x.parent) if (x.isHtml(.select)) return isDisabledFormControl(x);
            return false;
        },
        else => return false,
    }
    if (e.hasAttribute("disabled")) return true;
    if (e.tag == .optgroup) return false;
    // Inside a disabled fieldset, but not inside its first legend.
    var child = node;
    var p = node.parent;
    while (p) |anc| : ({
        child = anc;
        p = anc.parent;
    }) {
        if (anc.isHtml(.fieldset) and anc.data.element.hasAttribute("disabled")) {
            var first_legend: ?*Node = null;
            var c = anc.first_child;
            while (c) |x| : (c = x.next_sibling) if (x.isHtml(.legend)) {
                first_legend = x;
                break;
            };
            if (first_legend == null or first_legend.? != child) return true;
        }
    }
    return false;
}

pub fn isFormControl(node: *Node) bool {
    // zlinter-disable-next-line require_exhaustive_enum_switch - over the ~150 HTML tags; the else arm is every tag not listed
    return switch (node.data.element.tag) {
        .button, .input, .select, .textarea, .fieldset, .optgroup, .option => node.data.element.namespace == .html,
        else => false,
    };
}

pub fn isListBox(node: *Node) bool {
    const e = &node.data.element;
    if (!node.isHtml(.select)) return false;
    if (e.hasAttribute("multiple")) return true;
    if (e.getAttribute("size")) |s| {
        const v = std.fmt.parseInt(u32, std.mem.trim(u8, s, " \t\n"), 10) catch return false;
        return v > 1;
    }
    return false;
}

fn inputType(e: *const dom.Element) []const u8 {
    return e.getAttribute("type") orelse "text";
}

pub fn isTextField(e: *const dom.Element) bool {
    if (e.tag == .textarea) return true;
    if (e.tag != .input) return false;
    const t = e.getAttribute("type") orelse return true;
    const text_types = [_][]const u8{ "text", "search", "url", "tel", "email", "password", "number", "date", "month", "week", "time", "datetime-local" };
    for (text_types) |tt| if (std.ascii.eqlIgnoreCase(t, tt)) return true;
    // Unknown types behave as text.
    const known = [_][]const u8{ "hidden", "checkbox", "radio", "file", "submit", "image", "reset", "button", "range", "color" };
    for (known) |k| if (std.ascii.eqlIgnoreCase(t, k)) return false;
    return true;
}

pub fn typeIs(e: *const dom.Element, t: []const u8) bool {
    return std.ascii.eqlIgnoreCase(inputType(e), t);
}

/// Elements that :required / :optional apply to.
pub fn supportsRequired(e: *const dom.Element) bool {
    if (e.namespace != .html) return false;
    // zlinter-disable-next-line require_exhaustive_enum_switch - over the ~150 HTML tags; the else arm is every tag not listed
    return switch (e.tag) {
        .select, .textarea => true,
        .input => !(typeIs(e, "hidden") or typeIs(e, "range") or typeIs(e, "color") or typeIs(e, "submit") or typeIs(e, "reset") or typeIs(e, "button") or typeIs(e, "image")),
        else => false,
    };
}

/// Constraint validation (subset): required, pattern-free type checks, ranges and lengths.
pub fn isInvalid(node: *Node) bool {
    const e = &node.data.element;
    if (e.namespace != .html or isDisabledFormControl(node)) return false;
    // zlinter-disable-next-line require_exhaustive_enum_switch - over the ~150 HTML tags; the else arm is every tag not listed
    switch (e.tag) {
        .input => {
            if (e.hasAttribute("readonly")) return false;
            if (typeIs(e, "hidden") or typeIs(e, "submit") or typeIs(e, "reset") or typeIs(e, "button") or typeIs(e, "image")) return false;
            const val = e.currentValue() orelse "";
            if (typeIs(e, "checkbox") or typeIs(e, "radio")) {
                if (!e.hasAttribute("required")) return false;
                if (typeIs(e, "checkbox")) return !e.isChecked();
                // A radio group is valid if any member is checked.
                return !radioGroupChecked(node);
            }
            if (e.hasAttribute("required") and val.len == 0) return true;
            if (val.len == 0) return false;
            if (typeIs(e, "email")) {
                const at = std.mem.findScalar(u8, val, '@') orelse return true;
                if (at == 0 or at == val.len - 1) return true;
            }
            if (typeIs(e, "url")) {
                if (std.mem.find(u8, val, ":") == null) return true;
            }
            // pattern: the whole value must match (text-like types).
            if (e.getAttribute("pattern")) |pat| {
                const t = e.getAttribute("type") orelse "text";
                const text_like = [_][]const u8{ "text", "search", "url", "tel", "email", "password" };
                for (text_like) |tl| if (std.ascii.eqlIgnoreCase(t, tl)) {
                    if (regex.fullMatch(std.heap.page_allocator, pat, val)) |ok| if (!ok) return true;
                };
            }
            if (typeIs(e, "number") or typeIs(e, "range")) {
                const x = std.fmt.parseFloat(f64, std.mem.trim(u8, val, " ")) catch return typeIs(e, "number");
                if (e.getAttribute("min")) |m| if (std.fmt.parseFloat(f64, m) catch null) |mn| if (x < mn) return true;
                if (e.getAttribute("max")) |m| if (std.fmt.parseFloat(f64, m) catch null) |mx| if (x > mx) return true;
            }
            if (e.getAttribute("minlength")) |ml| if (std.fmt.parseInt(usize, ml, 10) catch null) |n| {
                if (val.len > 0 and val.len < n and e.hasAttribute("value")) {
                    // minlength only applies to user edits.
                }
            };
            return false;
        },
        .textarea => {
            if (e.hasAttribute("readonly")) return false;
            return e.hasAttribute("required") and node.first_child == null;
        },
        .select => {
            if (!e.hasAttribute("required")) return false;
            // Invalid when the selected option is a placeholder (empty value).
            var it: ?*Node = node.first_child;
            var selected: ?*Node = null;
            var first: ?*Node = null;
            while (it) |n| : (it = n.nextInTree(node)) {
                if (!n.isHtml(.option)) continue;
                if (first == null) first = n;
                if (n.data.element.selected) selected = n;
            }
            const opt = selected orelse first orelse return true;
            if (opt.data.element.getAttribute("value")) |v| return v.len == 0;
            // (Its text all whitespace: the placeholder label option.)
            var cur: ?*Node = opt.first_child;
            while (cur) |c| : (cur = c.nextInTree(opt)) {
                if (c.data == .text and std.mem.trim(u8, c.data.text.items, " \t\n\r").len != 0) return false;
            }
            return opt == first and !isListBox(node);
        },
        .form, .fieldset => {
            var it: ?*Node = node.first_child;
            while (it) |n| : (it = n.nextInTree(node)) {
                if (n.isElement() and (n.isHtml(.input) or n.isHtml(.select) or n.isHtml(.textarea)) and isInvalid(n)) return true;
            }
            return false;
        },
        else => return false,
    }
}

/// A <textarea>'s value is empty (its edited value, else its text).
pub fn textareaEmpty(node: *Node) bool {
    const e = &node.data.element;
    if (e.form) |f| if (f.value) |val| return val.items.len == 0;
    return node.first_child == null;
}

pub fn radioGroupChecked(node: *Node) bool {
    const e = &node.data.element;
    const name = e.getAttribute("name") orelse return e.isChecked();
    // Search the form owner (or document) for checked radios with the same name.
    var root = node;
    while (root.parent) |p| : (root = p) {
        if (p.isHtml(.form)) {
            root = p;
            break;
        }
    }
    var it: ?*Node = root;
    while (it) |n| : (it = n.nextInTree(root)) {
        if (!n.isHtml(.input)) continue;
        const ne = &n.data.element;
        if (!typeIs(ne, "radio")) continue;
        if (ne.getAttribute("name")) |nn| if (eq(nn, name) and ne.isChecked()) return true;
    }
    return false;
}

pub fn validatable(node: *Node) bool {
    const e = &node.data.element;
    if (e.namespace != .html) return false;
    // zlinter-disable-next-line require_exhaustive_enum_switch - over the ~150 HTML tags; the else arm is every tag not listed
    return switch (e.tag) {
        .input => !(typeIs(e, "hidden") or typeIs(e, "reset") or typeIs(e, "button") or e.hasAttribute("readonly")) and !isDisabledFormControl(node),
        .select, .textarea, .button => !isDisabledFormControl(node),
        .form, .fieldset => true,
        else => false,
    };
}

pub fn rangeState(node: *Node) ?bool {
    const e = &node.data.element;
    if (!node.isHtml(.input)) return null;
    const ranged = typeIs(e, "number") or typeIs(e, "range") or typeIs(e, "date") or typeIs(e, "month") or typeIs(e, "week") or typeIs(e, "time") or typeIs(e, "datetime-local");
    if (!ranged) return null;
    // Blink treats every number/date/time input as range-limited.
    const val = e.currentValue() orelse return true;
    const x = std.fmt.parseFloat(f64, std.mem.trim(u8, val, " ")) catch return true;
    if (e.getAttribute("min")) |m| if (std.fmt.parseFloat(f64, m) catch null) |mn| if (x < mn) return false;
    if (e.getAttribute("max")) |m| if (std.fmt.parseFloat(f64, m) catch null) |mx| if (x > mx) return false;
    return true;
}

/// The directionality of an element (HTML: the dir attribute, inherited;
/// `auto` and <bdi> take the first strong character of the text).
pub fn isRtl(el: *Node) bool {
    var p: ?*Node = el;
    while (p) |n| : (p = n.parent) {
        const e = n.asElement() orelse continue;
        if (e.getAttribute("dir")) |d| {
            if (std.ascii.eqlIgnoreCase(d, "rtl")) return true;
            if (std.ascii.eqlIgnoreCase(d, "ltr")) return false;
            if (std.ascii.eqlIgnoreCase(d, "auto")) return firstStrongRtl(n) orelse false;
        }
        if (e.tag == .bdi and e.namespace == .html) return firstStrongRtl(n) orelse false;
    }
    return false;
}

/// Whether the first strong character of an element's text is RTL (null
/// when there is none).
fn firstStrongRtl(root: *Node) ?bool {
    var it: ?*Node = root.first_child;
    while (it) |n| : (it = n.nextInTree(root)) {
        if (n.data != .text) continue;
        var u = std.unicode.Utf8View.initUnchecked(n.textData()).iterator();
        while (u.nextCodepoint()) |c| {
            if ((c >= 0x0590 and c <= 0x08FF) or (c >= 0xFB1D and c <= 0xFDFF) or (c >= 0xFE70 and c <= 0xFEFF)) return true;
            if ((c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or (c >= 0xC0 and c <= 0x24F) or (c >= 0x370 and c <= 0x58F) or (c >= 0x3040 and c <= 0x9FFF)) return false;
        }
    }
    return null;
}

/// Inside an editing host (contenteditable="" / true / plaintext-only).
pub fn isEditable(el: *Node) bool {
    var p: ?*Node = el;
    while (p) |n| : (p = n.parent) {
        const e = n.asElement() orelse continue;
        const ce = e.getAttribute("contenteditable") orelse continue;
        if (std.ascii.eqlIgnoreCase(ce, "false")) return false;
        if (ce.len == 0 or std.ascii.eqlIgnoreCase(ce, "true") or std.ascii.eqlIgnoreCase(ce, "plaintext-only")) return true;
    }
    return false;
}

pub fn elementLang(el: *Node) []const u8 {
    var p: ?*Node = el;
    while (p) |n| : (p = n.parent) {
        const e = n.asElement() orelse continue;
        if (e.getAttribute("lang")) |l| return l;
        for (e.attributes.items) |a| if (a.namespace == .xml and eq(a.name, "lang")) return a.value;
    }
    return "";
}

pub fn langMatches(lang: []const u8, range: []const u8) bool {
    if (range.len == 0) return lang.len == 0;
    if (eq(range, "*")) return lang.len > 0;
    if (std.ascii.startsWithIgnoreCase(range, "*-")) {
        return std.ascii.findIgnoreCase(lang, range[1..]) != null;
    }
    if (lang.len < range.len) return false;
    if (!std.ascii.eqlIgnoreCase(lang[0..range.len], range)) return false;
    return lang.len == range.len or lang[range.len] == '-';
}

pub fn isAncestorOrSelf(anc: *Node, n: *Node) bool {
    return anc.isInclusiveAncestorOf(n);
}

pub fn isDefaultButton(node: *Node) bool {
    // The first submit button of its form.
    var form: ?*Node = node.parent;
    while (form) |f| : (form = f.parent) if (f.isHtml(.form)) break;
    const root = form orelse return false;
    var it: ?*Node = root;
    while (it) |n| : (it = n.nextInTree(root)) {
        const e = n.asElement() orelse continue;
        const submit = (e.tag == .button and (e.getAttribute("type") == null or std.ascii.eqlIgnoreCase(e.getAttribute("type").?, "submit"))) or
            (e.tag == .input and (typeIs(e, "submit") or typeIs(e, "image")));
        if (submit and e.namespace == .html) return n == node;
    }
    return false;
}
