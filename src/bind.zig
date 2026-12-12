//! Data binding: what an application's model drives in a document,
//! declared with data-* attributes (no JavaScript):
//!
//!   data-text="user.name"          the element's text is the value
//!   data-model="user.email"        a form control's value (or checkedness)
//!                                  is the value, and the user's edits are
//!                                  reported (`model` events)
//!   data-visible="cart.open"       shown when the value is true (else the
//!                                  hidden attribute is set)
//!   data-enabled="form.valid"      enabled when the value is true (else the
//!                                  disabled attribute is set)
//!   data-class="active:tab.home, error:!form.valid"
//!                                  each class is on when its value is true
//!   data-action="save"             activating the element reports `action`
//!
//! A key may start with "!" (the opposite of the value, for booleans).
//! Values are text, booleans or numbers; as booleans, text is true unless
//! empty, "false" or "0", numbers unless 0.
//!
//! `scan()` lists a document's bindings (View.bindings() keeps them, for
//! View.setBinding()); `validate()` reports mistakes (for a host checking
//! its model against a document, or a build step).

const std = @import("std");
const dom = @import("dom.zig");
const Node = dom.Node;

pub const Kind = enum {
    text,
    model,
    visible,
    enabled,
    class,
    action,

    pub fn attribute(k: Kind) []const u8 {
        return switch (k) {
            .text => "data-text",
            .model => "data-model",
            .visible => "data-visible",
            .enabled => "data-enabled",
            .class => "data-class",
            .action => "data-action",
        };
    }
};

pub const Binding = struct {
    element: *Node,
    kind: Kind,
    /// The model key (without "!").
    key: []const u8,
    /// The value is negated ("!key").
    negate: bool = false,
    /// data-class: the class name.
    class: []const u8 = "",
};

pub const Value = union(enum) {
    text: []const u8,
    boolean: bool,
    number: f64,

    pub fn truthy(v: Value) bool {
        return switch (v) {
            .boolean => |b| b,
            .number => |n| n != 0,
            .text => |t| t.len > 0 and !std.mem.eql(u8, t, "false") and !std.mem.eql(u8, t, "0"),
        };
    }

    /// As text (numbers: shortest form, integers without a fraction).
    pub fn format(v: Value, buf: []u8) []const u8 {
        return switch (v) {
            .text => |t| t,
            .boolean => |b| if (b) "true" else "false",
            .number => |n| blk: {
                if (n == @trunc(n) and @abs(n) < 1e15) break :blk std.fmt.bufPrint(buf, "{d}", .{@as(i64, @intFromFloat(n))}) catch "";
                break :blk std.fmt.bufPrint(buf, "{d}", .{n}) catch "";
            },
        };
    }
};

fn parseKey(raw: []const u8) struct { key: []const u8, negate: bool } {
    const t = std.mem.trim(u8, raw, " \t\n\r");
    if (t.len > 0 and t[0] == '!') return .{ .key = std.mem.trim(u8, t[1..], " \t"), .negate = true };
    return .{ .key = t, .negate = false };
}

/// The bindings of the document's elements, in document order. Keys and
/// class names point into the attributes' values (valid until they
/// change).
pub fn scan(gpa: std.mem.Allocator, doc: *dom.Document) !std.ArrayList(Binding) {
    var out: std.ArrayList(Binding) = .empty;
    errdefer out.deinit(gpa);
    const root = doc.root();
    var it: ?*Node = root.first_child;
    while (it) |n| : (it = n.nextInTree(root)) {
        const e = n.asElement() orelse continue;
        attrs: for (e.attributes.items) |a| {
            if (!std.mem.startsWith(u8, a.name, "data-")) continue :attrs;
            inline for (.{ Kind.text, Kind.model, Kind.visible, Kind.enabled, Kind.action }) |k| {
                if (std.mem.eql(u8, a.name, comptime k.attribute())) {
                    const pk = parseKey(a.value);
                    try out.append(gpa, .{ .element = n, .kind = k, .key = pk.key, .negate = pk.negate });
                }
            }
            if (std.mem.eql(u8, a.name, "data-class")) {
                var parts = std.mem.splitScalar(u8, a.value, ',');
                parts: while (parts.next()) |part| {
                    const colon = std.mem.findScalar(u8, part, ':') orelse {
                        try out.append(gpa, .{ .element = n, .kind = .class, .key = "", .class = std.mem.trim(u8, part, " \t\n\r") });
                        continue :parts;
                    };
                    const pk = parseKey(part[colon + 1 ..]);
                    try out.append(gpa, .{ .element = n, .kind = .class, .key = pk.key, .negate = pk.negate, .class = std.mem.trim(u8, part[0..colon], " \t\n\r") });
                }
            }
        }
    }
    return out;
}

const Problem = struct {
    element: *Node,
    kind: Kind,
    message: []const u8,
};

fn isKey(k: []const u8) bool {
    if (k.len == 0) return false;
    for (k) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-' or c == '[' or c == ']')) return false;
    return true;
}

fn isModelControl(n: *Node) bool {
    if (n.isHtml(.textarea) or n.isHtml(.select)) return true;
    if (!n.isHtml(.input)) return false;
    const t = n.asElement().?.getAttribute("type") orelse return true;
    for ([_][]const u8{ "submit", "reset", "button", "image", "file", "hidden" }) |x| if (std.ascii.eqlIgnoreCase(t, x)) return false;
    return true;
}

/// Mistakes in the bindings: empty or malformed keys, data-model on
/// something that isn't a form control, data-class entries without a class
/// or key, data-text on elements whose content is replaced by it while it
/// has elements inside.
pub fn validate(gpa: std.mem.Allocator, list: []const Binding) !std.ArrayList(Problem) {
    var out: std.ArrayList(Problem) = .empty;
    errdefer out.deinit(gpa);
    for (list) |b| {
        if (b.kind == .class and b.class.len == 0) {
            try out.append(gpa, .{ .element = b.element, .kind = b.kind, .message = "a data-class entry without a class name (expected \"class:key\")" });
            continue;
        }
        if (!isKey(b.key)) {
            try out.append(gpa, .{ .element = b.element, .kind = b.kind, .message = if (b.key.len == 0) "an empty key" else "a key with characters other than letters, digits, '_', '-', '.', '[' and ']'" });
            continue;
        }
        if (b.kind == .model and !isModelControl(b.element)) try out.append(gpa, .{ .element = b.element, .kind = b.kind, .message = "data-model on an element that isn't a form control with a value" });
        if (b.kind == .text) {
            var c = b.element.first_child;
            while (c) |x| : (c = x.next_sibling) if (x.isElement()) {
                try out.append(gpa, .{ .element = b.element, .kind = b.kind, .message = "data-text replaces the element's content, which has elements" });
                break;
            };
        }
    }
    return out;
}

/// The class attribute with `class` added or removed (null: unchanged).
pub fn toggledClass(a: std.mem.Allocator, current: []const u8, class: []const u8, on: bool) !?[]const u8 {
    var has = false;
    var it = std.mem.tokenizeAny(u8, current, " \t\n\r\x0C");
    while (it.next()) |t| if (std.mem.eql(u8, t, class)) {
        has = true;
    };
    if (has == on) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    it = std.mem.tokenizeAny(u8, current, " \t\n\r\x0C");
    while (it.next()) |t| {
        if (!on and std.mem.eql(u8, t, class)) continue;
        if (out.items.len > 0) try out.append(a, ' ');
        try out.appendSlice(a, t);
    }
    if (on) {
        if (out.items.len > 0) try out.append(a, ' ');
        try out.appendSlice(a, class);
    }
    return out.items;
}
