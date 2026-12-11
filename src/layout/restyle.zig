//! Restyling a laid-out document without a new layout: when every style
//! change is paint-only (colors, backgrounds, shadows, opacity...), the
//! boxes are pointed at the new styles and the layout stays as it is,
//! which is exactly what a new layout would produce. Used for interactive
//! state changes (:hover, :focus, ...) that only recolor things.

const std = @import("std");
const dom = @import("../dom.zig");
const Node = dom.Node;
const box_mod = @import("box.zig");
const Box = box_mod.Box;
const layout = @import("layout.zig");
const cascade = @import("../style/cascade.zig");
const diff = @import("../style/diff.zig");
const ComputedStyle = @import("../style/computed.zig").ComputedStyle;

/// Debugging: print why an update isn't paint-only.
pub var debug_why = false;

const pseudo_fields = .{ "before", "after", "marker", "placeholder", "first_line", "first_letter", "selection", "file_selector_button", "details_content", "backdrop" };

/// The element whose style a box's style comes from.
fn sourceOf(b: *const Box) ?*Node {
    var x: ?*const Box = b;
    while (x) |bx| : (x = bx.parent) {
        if (bx.node) |n| {
            if (n.isElement()) return n;
            if (n.parent) |p| if (p.isElement()) return p;
        }
    }
    return null;
}

fn isControl(n: *Node) bool {
    return n.isHtml(.input) or n.isHtml(.button) or n.isHtml(.select) or n.isHtml(.textarea) or n.isHtml(.meter) or n.isHtml(.progress) or n.isHtml(.option) or n.isHtml(.optgroup);
}

const Checker = struct {
    gpa: std.mem.Allocator,
    /// For styles derived anew (anonymous boxes, markers).
    arena: ?std.mem.Allocator = null,
    old: *const cascade.Styles,
    new: *const cascade.Styles,
    changes: std.AutoHashMapUnmanaged(*Node, diff.Change) = .empty,

    /// The change of an element's style and pseudo-element styles.
    fn changeOf(c: *Checker, n: *Node) !diff.Change {
        if (c.changes.get(n)) |ch| return ch;
        const ch = c.compute(n);
        try c.changes.put(c.gpa, n, ch);
        return ch;
    }

    fn compute(c: *Checker, n: *Node) diff.Change {
        const os = c.old.get(n) orelse return if (c.new.get(n) == null) .none else .layout;
        const ns = c.new.get(n) orelse return .layout;
        const control = isControl(n);
        // (A control's backgrounds decide whether its native look is drawn
        // (control.isStyledControl), which only painting reads: a button,
        // field or select draws its look, native or not, with its own
        // decorations, which repaint. Options and the like are drawn by
        // their control: theirs need the list built anew.)
        const own_look = n.isHtml(.button) or n.isHtml(.input) or n.isHtml(.textarea) or n.isHtml(.select);
        var change = diff.classify(os, ns, control and !own_look);
        if (change == .layout) return .layout;
        const op = c.old.pseudoOf(n);
        const np = c.new.pseudoOf(n);
        inline for (pseudo_fields) |name| {
            const a = @field(op, name);
            const b = @field(np, name);
            if ((a == null) != (b == null)) return .layout;
            if (a) |pa| {
                switch (diff.classify(pa, b.?, control)) {
                    .layout => return .layout,
                    .paint => change = .paint,
                    .none => {},
                }
            }
        }
        return change;
    }

    /// The new style for a box whose (paint-only changed) source is `n`,
    /// or null if the box's style is a derived copy (which a new layout
    /// would derive again).
    fn replacement(c: *Checker, b: *const Box, n: *Node) ?*const ComputedStyle {
        if (b.style == @as(*const ComputedStyle, c.old.get(n).?)) return c.new.get(n).?;
        const op = c.old.pseudoOf(n);
        const np = c.new.pseudoOf(n);
        inline for (pseudo_fields) |name| {
            if (@field(op, name)) |pa| if (b.style == @as(*const ComputedStyle, pa)) return @field(np, name).?;
        }
        // Anonymous boxes and markers: their styles derived from the new
        // one, when theirs is the one derived from the old.
        if (!b.anonymous) return null;
        const a = c.arena orelse return null;
        const os = c.old.get(n) orelse return null;
        const ns = c.new.get(n) orelse return null;
        @setEvalBranchQuota(100000);
        var tmp: ComputedStyle = undefined;
        if (b.kind == .marker) {
            box_mod.Builder.fillMarkerStyle(a, &tmp, os, op.marker) catch return null;
            if (!diff.deepEql(ComputedStyle, tmp, b.style.*)) return null;
            const st = a.create(ComputedStyle) catch return null;
            box_mod.Builder.fillMarkerStyle(a, st, ns, np.marker) catch return null;
            return st;
        }
        if (b.node != null) return null;
        box_mod.Builder.fillAnonymousStyle(a, &tmp, os, b.style.display) catch return null;
        if (!diff.deepEql(ComputedStyle, tmp, b.style.*)) return null;
        const st = a.create(ComputedStyle) catch return null;
        box_mod.Builder.fillAnonymousStyle(a, st, ns, b.style.display) catch return null;
        return st;
    }
};

/// Whether the styles (and pseudo-element styles) of the elements `changed`
/// differ from `old` to `new` in paint-only ways at most: none decides
/// layout, or which boxes there are.
pub fn paintOnlyChanges(old: *const cascade.Styles, new: *const cascade.Styles, changed: []const *Node) bool {
    var c: Checker = .{ .gpa = undefined, .old = old, .new = new };
    for (changed) |n| if (c.compute(n) == .layout) {
        if (debug_why) std.debug.print("  list update: layout change at <{s}>\n", .{if (n.asElement()) |e| e.local_name else "#"});
        return false;
    };
    return true;
}

/// Points the boxes of `result` (laid out with `old`) at `new` if all
/// differences are paint-only and no box uses a derived copy of a changed
/// style. `changed`: the elements whose styles differ, when known (only
/// their boxes are visited). Returns the number of boxes updated, or null
/// (and changes nothing) when a new layout is needed.
pub fn applyPaintOnly(gpa: std.mem.Allocator, result: *layout.LayoutResult, old: *const cascade.Styles, new: *const cascade.Styles, changed: ?[]const *Node) !?usize {
    return applyPaintOnlyBoxes(gpa, result, old, new, changed, null);
}

/// applyPaintOnly(), appending the updated boxes to `boxes_out` (for
/// paint.update()).
pub fn applyPaintOnlyBoxes(gpa: std.mem.Allocator, result: *layout.LayoutResult, old: *const cascade.Styles, new: *const cascade.Styles, changed: ?[]const *Node, boxes_out: ?*std.ArrayList(*Box)) !?usize {
    var c: Checker = .{ .gpa = gpa, .old = old, .new = new, .arena = result.arena };
    defer c.changes.deinit(gpa);
    if (new.map.count() != old.map.count()) return null;
    const root = result.root orelse return 0;
    var updates: std.ArrayList(struct { b: *Box, s: *const ComputedStyle }) = .empty;
    defer updates.deinit(gpa);
    var quiet: std.ArrayList(struct { b: *Box, s: *const ComputedStyle }) = .empty;
    defer quiet.deinit(gpa);
    if (changed) |list| {
        for (list) |n| if (try c.changeOf(n) == .layout) {
            if (debug_why) std.debug.print("  paint-only: layout change at <{s}>\n", .{n.asElement().?.local_name});
            return null;
        };
        for (list) |n| {
            const ch = try c.changeOf(n);
            if (ch == .none) {
                // An equal style in a new object (changed and changed back
                // within one update): the boxes take it, nothing repaints.
                var nx = result.source_heads.get(n);
                while (nx) |b| : (nx = b.next_same_source) if (c.replacement(b, n)) |rs| try quiet.append(gpa, .{ .b = b, .s = rs });
                continue;
            }
            if (ch != .paint) continue;
            // ::first-line styles are derived during layout.
            if (n.id < result.first_line_sources.len and result.first_line_sources[n.id]) {
                if (debug_why) std.debug.print("  paint-only: first-line at <{s}>\n", .{n.asElement().?.local_name});
                return null;
            }
            var next = result.source_heads.get(n);
            while (next) |b| : (next = b.next_same_source) {
                const rs = c.replacement(b, n) orelse {
                    if (debug_why) {
                        std.debug.print("  paint-only: no replacement for a {s} box (anonymous {}) of <{s}>: box style is old {}, new {}; box {*} old {*} new {*}\n", .{ @tagName(b.kind), b.anonymous, n.asElement().?.local_name, b.style == @as(*const ComputedStyle, c.old.get(n).?), b.style == @as(*const ComputedStyle, c.new.get(n).?), b.style, c.old.get(n).?, c.new.get(n).? });
                        const os = c.old.get(n).?;
                        @setEvalBranchQuota(1000000);
                        inline for (std.meta.fields(ComputedStyle)) |fld| {
                            if (!diff.deepEql(fld.type, @field(b.style.*, fld.name), @field(os.*, fld.name))) std.debug.print("    box vs old differ: {s}\n", .{fld.name});
                        }
                    }
                    return null;
                };
                if (b.first_line_style != null or b.ext().label_style != null or b.ext().button_style != null) {
                    if (debug_why) std.debug.print("  paint-only: derived style in a box of <{s}>\n", .{n.asElement().?.local_name});
                    return null;
                }
                try updates.append(gpa, .{ .b = b, .s = rs });
            }
        }
    } else {
        // Every element: no layout-affecting change anywhere.
        var it = old.map.iterator();
        while (it.next()) |e| if (try c.changeOf(e.key_ptr.*) == .layout) return null;
        // Every box: its style can be replaced.
        if (!try collect(&c, root, &updates, gpa)) return null;
    }
    // Outlines, visibility and text decoration lines repaint in place where
    // drawing the damaged area again gives what drawing everything does:
    // not under a transform (see repaintsExactly()), where the layout is
    // made anew and with it everything drawn, as before.
    for (updates.items) |u| {
        if (linesOrVisibilityDiffer(u.b.style, u.s) and !repaintsExactly(u.b)) return null;
    }
    // Text decoration lines that came or went: drawn with the text of every
    // inline formatting context below the box (whose styles don't change:
    // the lines aren't inherited, they propagate), which repaint too.
    var decorated: std.ArrayList(*Box) = .empty;
    defer decorated.deinit(gpa);
    if (boxes_out != null) for (updates.items) |u| {
        if (@as(u8, @bitCast(u.b.style.text_decoration_line)) != @as(u8, @bitCast(u.s.text_decoration_line))) try decorated.append(gpa, u.b);
    };
    for (updates.items) |u| u.b.style = u.s;
    for (quiet.items) |u| u.b.style = u.s;
    if (boxes_out) |out| {
        for (updates.items) |u| try out.append(gpa, u.b);
        for (decorated.items) |b| try appendInlineContexts(gpa, out, b);
    }
    return updates.items.len;
}

/// Whether two styles differ in what repaints without a layout only where
/// repaintsExactly(): outlines, visibility, text decoration lines.
pub fn linesOrVisibilityDiffer(a: *const ComputedStyle, b: *const ComputedStyle) bool {
    if (a == b) return false;
    if (a.outline_style != b.outline_style or a.outline_width != b.outline_width or a.outline_offset != b.outline_offset) return true;
    if (a.visibility != b.visibility) return true;
    if (@as(u8, @bitCast(a.text_decoration_line)) != @as(u8, @bitCast(b.text_decoration_line)) or a.text_decoration_style != b.text_decoration_style) return true;
    return !diff.deepEql(@TypeOf(a.rare.text_decoration_thickness), a.rare.text_decoration_thickness, b.rare.text_decoration_thickness) or
        !diff.deepEql(@TypeOf(a.rare.text_underline_offset), a.rare.text_underline_offset, b.rare.text_underline_offset);
}

/// Whether what is drawn for `b` is drawn the same through a damage
/// rectangle as with everything else: no transform on it or around it. (A
/// renderer samples a transformed shape from where it starts drawing; the
/// harness's rounds a scaled outline's corners differently in a part of
/// the canvas than in the whole.)
pub fn repaintsExactly(b: *const Box) bool {
    var x: ?*const Box = b;
    while (x) |a| : (x = a.parent) if (a.style.hasTransform()) return false;
    return true;
}

/// Appends the boxes below `b` that hold inline content.
fn appendInlineContexts(gpa: std.mem.Allocator, out: *std.ArrayList(*Box), b: *Box) std.mem.Allocator.Error!void {
    var c = b.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.ifc != null) try out.append(gpa, ch);
        try appendInlineContexts(gpa, out, ch);
    }
}

fn collect(c: *Checker, b: *Box, updates: anytype, gpa: std.mem.Allocator) !bool {
    if (sourceOf(b)) |n| {
        if (try c.changeOf(n) == .paint) {
            const rs = c.replacement(b, n) orelse return false;
            if (b.first_line_style != null or b.ext().label_style != null or b.ext().button_style != null) return false;
            try updates.append(gpa, .{ .b = b, .s = rs });
        }
    }
    if (b.ifc) |ifc| for (ifc.fragments) |f| {
        // ::first-line styles are derived during layout.
        if (f.style != null) if (sourceOf(f.box)) |n| if (try c.changeOf(n) != .none) return false;
    };
    if (b.marker) |m| if (!try collect(c, m, updates, gpa)) return false;
    var ch = b.first_child;
    while (ch) |x| : (ch = x.next_sibling) if (!try collect(c, x, updates, gpa)) return false;
    return true;
}
