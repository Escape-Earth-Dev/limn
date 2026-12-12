//! Box tree construction: fixing up the children of a finished box
//! (anonymous block, flex item and table wrappers, collapsible white
//! space).

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const v = @import("../css/values.zig");
const Box = @import("box.zig").Box;
const Builder = @import("box_builder.zig").Builder;
const isVertical = @import("box_builder.zig").Builder.isVertical;

// ------------------------------------------------------------------
// Fix-ups: anonymous block wrapping and table structure.

/// The flags of a box about its subtree (its children's done, and those
/// of anonymous boxes the fix-ups wrapped them in).
pub fn boxFlags(bld: *Builder, box: *Box) void {
    const s = box.style;
    // (A sticky box itself is placed by its parent's layout; inside
    // a kept subtree its offset would not be reset.)
    var unc = isVertical(s.writing_mode) or box.wm_root != .horizontal_tb;
    var reads = box.reads_counters;
    var floats = s.float != .none;
    var neg = negativeMargin(s.margin_top) or negativeMargin(s.margin_bottom);
    var sticky = false;
    var cc = box.first_child;
    while (cc) |ch| : (cc = ch.next_sibling) {
        if (ch.anonymous and ch.gen == bld.gen) bld.boxFlags(ch);
        sticky = sticky or ch.sticky_below or ch.style.position == .sticky;
        unc = unc or ch.has_uncontained or ch.style.position == .sticky;
        reads = reads or ch.reads_counters;
        floats = floats or ch.has_floats;
        neg = neg or ch.has_neg_margin;
    }
    box.has_floats = floats;
    box.has_neg_margin = neg;
    box.sticky_below = sticky;
    if (box.marker) |m| reads = reads or m.reads_counters;
    box.has_uncontained = unc;
    box.reads_counters = reads;
}

fn negativeMargin(m: v.ComputedSize) bool {
    return switch (m) {
        .px, .percent => |x| x < 0,
        .calc => true,
        else => false,
    };
}

pub fn finish(bld: *Builder, box: *Box) Allocator.Error!void {
    // A reused box was finished when it was built.
    if (box.gen != bld.gen) return;
    var c = box.first_child;
    while (c) |ch| : (c = ch.next_sibling) try bld.finish(ch);
    defer bld.boxFlags(box);
    switch (box.kind) {
        .block_flow => if (box.isFlexOrGridContainer()) try bld.fixFlexContainer(box) else try bld.fixBlockContainer(box),
        .table_cell, .table_caption => try bld.fixBlockContainer(box),
        .inline_box => {
            var cc = box.first_child;
            while (cc) |ch| : (cc = ch.next_sibling) {
                if (ch.isBlockLevel() or (ch.kind == .inline_box and ch.has_block_children)) box.has_block_children = true;
            }
            if (box.has_block_children) try bld.wrapBlocksInInline(box);
        },
        .table => try bld.fixTable(box),
        .table_section => try bld.fixSection(box),
        .table_row => try bld.fixRow(box),
        .table_column_group => {
            // Only columns are allowed inside column groups.
            var cc = box.first_child;
            while (cc) |ch| {
                const next = ch.next_sibling;
                if (ch.kind != .table_column) ch.remove();
                cc = next;
            }
        },
        .text, .replaced, .control, .line_break, .word_break, .marker, .table_column => {},
    }
}

pub fn fixBlockContainer(bld: *Builder, box: *Box) !void {
    var has_block = false;
    var has_inline = false;
    var c = box.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.isOutOfFlow() or ch.isFloat()) continue;
        if (isBlockLevelChild(ch)) has_block = true else has_inline = true;
    }
    if (!has_block) {
        box.children_inline = true;
        return;
    }
    if (!has_inline) return;
    // Wrap runs of inline-level children in anonymous block boxes.
    var cur = box.first_child;
    while (cur) |ch| {
        if (isBlockLevelChild(ch)) {
            cur = ch.next_sibling;
            continue;
        }
        // Start of an inline run (out-of-flow boxes join the run). A
        // run of collapsible white space only would make an empty block
        // that margins collapse through: left out.
        {
            var all_space = true;
            var r: ?*Box = ch;
            while (r) |x| : (r = x.next_sibling) {
                if (isBlockLevelChild(x)) break;
                if (x.kind != .text or !isCollapsibleSpace(x)) {
                    all_space = false;
                    break;
                }
            }
            if (all_space) {
                var d: ?*Box = ch;
                while (d) |x| {
                    if (isBlockLevelChild(x)) break;
                    const next = x.next_sibling;
                    x.remove();
                    bld.discardSpace(x);
                    d = next;
                }
                cur = d;
                continue;
            }
        }
        const anon_style = try bld.sharedAnonymousStyle(box.style, .block);
        const anon = try bld.newBox(.block_flow, null, anon_style);
        anon.anonymous = true;
        anon.children_inline = true;
        box.insertBefore(anon, ch);
        var run: ?*Box = ch;
        while (run) |r| {
            if (isBlockLevelChild(r)) break;
            const next = r.next_sibling;
            r.remove();
            anon.append(r);
            run = next;
        }
        try bld.adoptWrapper(box, anon);
        cur = run;
    }
}

/// Flex and grid containers: each in-flow child is an item; runs of
/// inline content become anonymous block items (whitespace-only runs are
/// dropped). Items are sorted by `order`.
pub fn fixFlexContainer(bld: *Builder, box: *Box) !void {
    box.children_inline = false;
    var cur = box.first_child;
    while (cur) |ch| {
        if (!isInlineContent(ch)) {
            cur = ch.next_sibling;
            continue;
        }
        // A run of inline content.
        var run_end: ?*Box = ch;
        var all_space = true;
        while (run_end) |r| {
            if (!isInlineContent(r)) break;
            if (r.kind != .text or !isCollapsibleSpace(r)) all_space = false;
            run_end = r.next_sibling;
        }
        if (all_space) {
            var r: ?*Box = ch;
            while (r != run_end) {
                const next = r.?.next_sibling;
                r.?.remove();
                bld.discardSpace(r.?);
                r = next;
            }
            cur = run_end;
            continue;
        }
        const anon_style = try bld.sharedAnonymousStyle(box.style, .block);
        const anon = try bld.newBox(.block_flow, null, anon_style);
        anon.anonymous = true;
        anon.children_inline = true;
        box.insertBefore(anon, ch);
        var r: ?*Box = ch;
        while (r != run_end) {
            const next = r.?.next_sibling;
            r.?.remove();
            anon.append(r.?);
            r = next;
        }
        try bld.adoptWrapper(box, anon);
        cur = run_end;
    }
    // Items become block-level.
    var c = box.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (!ch.isOutOfFlow()) ch.inline_level = false;
    }
    // Stable sort by `order`.
    var any_order = false;
    c = box.first_child;
    while (c) |ch| : (c = ch.next_sibling) {
        if (ch.style.order != 0) any_order = true;
    }
    if (any_order) {
        var list: std.ArrayList(*Box) = .empty;
        c = box.first_child;
        while (c) |ch| : (c = ch.next_sibling) try list.append(bld.arena, ch);
        std.mem.sort(*Box, list.items, {}, struct {
            fn lt(_: void, a: *Box, b: *Box) bool {
                return a.style.order < b.style.order;
            }
        }.lt);
        for (list.items) |ch| ch.remove();
        for (list.items) |ch| box.append(ch);
    }
}

/// Text and non-atomic inline content (wrapped into anonymous flex items).
fn isInlineContent(b: *Box) bool {
    if (b.isOutOfFlow()) return false;
    return b.kind == .text or b.kind == .inline_box or b.kind == .line_break or b.kind == .word_break;
}

/// Whether text node `n` (of `box`'s element) is collapsible white
/// space that fixBlockContainer would leave out: its run of
/// inline-level boxes starts at the start or after a block-level box
/// and only white space follows before the next block-level box. (Flex
/// and grid containers, fixFlexContainer: its run of inline content
/// starts at the start or after an item and only white space follows
/// before the next item. Tables, row groups and rows: white space
/// text, which fixTable() and the like remove.)
pub fn droppedSpace(bld: *const Builder, box: *Box, n: *Node) bool {
    switch (box.kind) {
        .block_flow, .table_cell, .table_caption => {},
        .table, .table_section, .table_row => return allSpace(n.textData()),
        .inline_box, .text, .replaced, .control, .line_break, .word_break, .marker, .table_column_group, .table_column => return false,
    }
    const items = box.kind == .block_flow and box.isFlexOrGridContainer();
    if (!box.style.white_space.collapsesSpaces() or !allSpace(n.textData())) return false;
    if (box.last_child) |l| if (if (items) isInlineContent(l) else !isBlockLevelChild(l)) return false;
    var x = n.next_sibling;
    while (x) |sib| : (x = sib.next_sibling) switch (sib.data) {
        .text => if (!allSpace(sib.textData())) return false,
        .element => |*e| {
            const cs = bld.styles.get(sib) orelse continue;
            if (cs.display == .none) continue;
            if (cs.display == .contents or e.namespace != .html or e.tag == .embed or e.tag == .object) return false;
            if (items) {
                // (Children are blockified: an item, unless a line
                // break or laid out in the top layer.)
                if (e.tag == .br or e.tag == .wbr or sib.document.topLayerKind(sib) != null) return false;
                return !cs.display.isInlineLevel() or cs.isOutOfFlowPositioned();
            }
            return !cs.display.isInlineLevel() and cs.float == .none and !cs.isOutOfFlowPositioned();
        },
        else => {},
    };
    return false;
}

fn allSpace(t: []const u8) bool {
    return std.mem.findNone(u8, t, " \t\n\r\x0C") == null;
}

/// A collapsible white space text box taken out of the tree (see
/// fixBlockContainer): one made by this build is nowhere else (the
/// box index is made from the tree after layout), and its memory goes
/// to the next box made. (White space between blocks or items would
/// otherwise take as much memory as the blocks.)
pub fn discardSpace(bld: *Builder, t: *Box) void {
    if (t.gen != bld.gen or t.kind != .text or t.first_child != null or t.extra != null) return;
    t.next_sibling = bld.spare;
    bld.spare = t;
}

pub fn isCollapsibleSpace(t: *Box) bool {
    if (!t.style.white_space.collapsesSpaces()) return false;
    if (t.generated_text == null and t.node == null) return false;
    for (t.textContent()) |ch| if (ch != ' ' and ch != '\t' and ch != '\n' and ch != '\r' and ch != 0x0c) return false;
    return true;
}

fn isBlockLevelChild(b: *Box) bool {
    if (b.isOutOfFlow()) return false;
    return b.isBlockLevel() or b.kind == .table_caption or
        (b.kind == .table_section or b.kind == .table_row or b.kind == .table_cell) or
        (b.kind == .inline_box and b.has_block_children and false);
}

/// Block-in-inline: consecutive block-level children of an inline box
/// (with the whitespace between them) are wrapped in one anonymous block.
pub fn wrapBlocksInInline(bld: *Builder, box: *Box) !void {
    var cur = box.first_child;
    while (cur) |ch| {
        if (!ch.isBlockLevel()) {
            cur = ch.next_sibling;
            continue;
        }
        const ws = try bld.sharedAnonymousStyle(box.style, .block);
        const wrap = try bld.newBox(.block_flow, null, ws);
        wrap.anonymous = true;
        box.insertBefore(wrap, ch);
        var run: ?*Box = ch;
        var last_block: ?*Box = null;
        while (run) |r| {
            if (r.isBlockLevel()) {
                last_block = r;
            } else if (!(isWhitespaceText(r) or r.isOutOfFlow())) break;
            run = r.next_sibling;
        }
        // Move children up to and including the last block of the run.
        var m: ?*Box = ch;
        while (m) |r| {
            const next = r.next_sibling;
            r.remove();
            wrap.append(r);
            if (r == last_block) break;
            m = next;
        }
        try bld.fixBlockContainer(wrap);
        cur = wrap.next_sibling;
    }
}

fn isWhitespaceText(b: *Box) bool {
    if (b.kind != .text) return false;
    if (b.node == null) return false;
    for (b.textContent()) |ch| {
        if (!(ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == 0x0C)) return false;
    }
    return true;
}

fn removeWhitespaceText(box: *Box) void {
    var c = box.first_child;
    while (c) |ch| {
        const next = ch.next_sibling;
        if (isWhitespaceText(ch)) ch.remove();
        c = next;
    }
}

pub fn fixTable(bld: *Builder, table: *Box) !void {
    removeWhitespaceText(table);
    // Wrap misparented children: rows into anonymous sections, cells and
    // other content into anonymous rows + sections.
    var c = table.first_child;
    while (c) |ch| {
        switch (ch.kind) {
            .table_section, .table_caption, .table_column_group, .table_column => {
                c = ch.next_sibling;
            },
            .block_flow, .inline_box, .text, .replaced, .control, .line_break, .word_break, .marker, .table, .table_row, .table_cell => {
                const sstyle = try bld.sharedAnonymousStyle(table.style, .table_row_group);
                const sec = try bld.newBox(.table_section, null, sstyle);
                sec.anonymous = true;
                table.insertBefore(sec, ch);
                var run: ?*Box = ch;
                while (run) |r| {
                    switch (r.kind) {
                        .table_section, .table_caption, .table_column_group, .table_column => break,
                        .block_flow, .inline_box, .text, .replaced, .control, .line_break, .word_break, .marker, .table, .table_row, .table_cell => {},
                    }
                    const next = r.next_sibling;
                    r.remove();
                    sec.append(r);
                    run = next;
                }
                try bld.fixSection(sec);
                c = run;
            },
        }
    }
}

pub fn fixSection(bld: *Builder, sec: *Box) !void {
    removeWhitespaceText(sec);
    var c = sec.first_child;
    while (c) |ch| {
        if (ch.kind == .table_row) {
            c = ch.next_sibling;
            continue;
        }
        const rstyle = try bld.sharedAnonymousStyle(sec.style, .table_row);
        const row = try bld.newBox(.table_row, null, rstyle);
        row.anonymous = true;
        sec.insertBefore(row, ch);
        var run: ?*Box = ch;
        while (run) |r| {
            if (r.kind == .table_row) break;
            const next = r.next_sibling;
            r.remove();
            row.append(r);
            run = next;
        }
        try bld.fixRow(row);
        c = run;
    }
}

pub fn fixRow(bld: *Builder, row: *Box) !void {
    removeWhitespaceText(row);
    var c = row.first_child;
    while (c) |ch| {
        if (ch.kind == .table_cell) {
            c = ch.next_sibling;
            continue;
        }
        const cstyle = try bld.sharedAnonymousStyle(row.style, .table_cell);
        const cell = try bld.newBox(.table_cell, null, cstyle);
        cell.anonymous = true;
        row.insertBefore(cell, ch);
        var run: ?*Box = ch;
        while (run) |r| {
            if (r.kind == .table_cell) break;
            const next = r.next_sibling;
            r.remove();
            cell.append(r);
            run = next;
        }
        try bld.fixBlockContainer(cell);
        c = run;
    }
}
