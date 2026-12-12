//! `limn interact <page.html> [--bench N]`: replays the page's input script
//! (the <script type="application/json" id="limn-input"> list of steps, see
//! tools/capture-events.mjs) through a lib.View and prints, as JSON, the DOM
//! events of each step and the state after it, in the format Edge's
//! recording (tests/reference/interact/<name>.json) has, for
//! tools/compare-events.mjs. --bench N: replays the script N times and
//! prints the time per step instead.

const std = @import("std");
const lib = @import("limn");
const fonts_mod = @import("fonts.zig");
const Images = @import("images.zig").Images;
const Page = @import("page.zig").Page;
const raster = @import("raster.zig");

const Node = lib.dom.Node;
const In = lib.interact.input;

pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    var bench: usize = 0;
    var check = false;
    var png: ?[:0]const u8 = null;
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--check")) check = true;
        if (i + 1 >= args.len) continue;
        if (std.mem.eql(u8, args[i], "--bench")) bench = try std.fmt.parseInt(usize, args[i + 1], 10);
        if (std.mem.eql(u8, args[i], "--png")) png = args[i + 1];
    }
    var mismatches: usize = 0;
    const html = try std.Io.Dir.cwd().readFileAlloc(io, args[2], gpa, .limited(64 << 20));
    defer gpa.free(html);
    var fonts = try fonts_mod.init(gpa, io);
    defer fonts_mod.deinit(&fonts);
    var ua = try lib.style.Stylesheet.userAgent(gpa);
    defer ua.deinit();
    const page = try Page.init(gpa, io, &ua, args[2], html);
    defer page.deinit();
    var images = Images.init(gpa, io, page.base_dir);
    defer images.deinit();
    images.preload(page.doc, io);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const script = findScript(page.doc) orelse return error.NoInputScript;
    const steps = try std.json.parseFromSliceLeaky(std.json.Value, a, script, .{});

    var out_buf: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    const w = &stdout.interface;

    const reps = @max(bench, 1);
    var step_ns: std.ArrayList(u64) = .empty;
    defer step_ns.deinit(gpa);
    for (0..reps) |rep| {
        const view = try lib.View.initHtml(gpa, html, .{ .width = 800, .height = 600, .text = fonts.backend(), .images = images.backend(), .loader = page.loader(), .io = io, .ua = &ua });
        defer view.deinit();
        _ = try view.frame();
        var r: Replay = .{ .view = view, .a = a };
        if (bench == 0) try w.writeAll("{\"steps\": [\n");
        each_step: for (steps.array.items, 0..) |step, si| {
            const t0 = std.Io.Clock.Timestamp.now(io, .awake);
            try r.step(step);
            // (The next frame, 16 ms later.)
            r.time += 0.016;
            view.setTime(r.time);
            const fr = try view.frame();
            const t1 = std.Io.Clock.Timestamp.now(io, .awake);
            if (check and !try sameAsFresh(gpa, io, view, &fonts, &images, fr.list)) {
                mismatches += 1;
                std.debug.print("LIST MISMATCH after step {d}\n", .{si});
            }
            if (bench > 0) {
                if (rep == 0) try step_ns.append(gpa, 0);
                step_ns.items[si] += @intCast(t0.durationTo(t1).raw.nanoseconds);
                view.clearEvents();
                continue :each_step;
            }
            if (si > 0) try w.writeAll(",\n");
            try w.writeAll("{\"events\": [");
            for (view.events(), 0..) |e, ei| {
                if (ei > 0) try w.writeAll(", ");
                try writeEvent(w, e);
            }
            try w.writeAll("], \"state\": ");
            try writeState(w, view);
            try w.writeAll("}");
            view.clearEvents();
        }
        if (bench == 0) try w.writeAll("\n]}\n");
        if (png) |path| if (rep == 0) {
            const list = (try view.frame()).list.*;
            const cw: u32 = @intFromFloat(@ceil(list.width));
            const ch: u32 = @intFromFloat(@ceil(list.height));
            var canvas = try raster.Canvas.initIo(gpa, cw, ch, lib.css.values.Color.white, io);
            defer canvas.deinit();
            var rr: raster.Renderer = .{ .gpa = gpa, .fonts = &fonts, .images = &images, .io = io };
            defer rr.deinit();
            try rr.render(&canvas, list);
            try raster.writePngIo(&canvas, path, io);
        };
    }
    if (check) std.debug.print("check: {d} steps, {d} list mismatches\n", .{ steps.array.items.len, mismatches });
    if (bench > 0) {
        for (steps.array.items, step_ns.items) |step, ns| {
            var sw: std.Io.Writer.Allocating = .init(gpa);
            defer sw.deinit();
            try std.json.Stringify.value(step, .{}, &sw.writer);
            // The step's JSON, cut to 128 bytes to keep the table readable.
            const label = sw.written()[0..@min(sw.written().len, 128)];
            try w.print("{d:>8.4} ms  {s}\n", .{ @as(f64, @floatFromInt(ns)) / 1e6 / @as(f64, @floatFromInt(reps)), label });
        }
    }
    try w.flush();
}

/// The frame's display list equals one built from scratch.
fn sameAsFresh(gpa: std.mem.Allocator, io: std.Io, v: *lib.View, fonts: *fonts_mod.Fonts, images: *Images, cur: *const lib.paint.DisplayList) !bool {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    // (The view's context: its state, time and timeline.)
    const ctx = v.ctx();
    var k = try lib.style.containers.computeKept(.{ .gpa = gpa, .scratch = scratch.allocator(), .doc = v.doc, .sheets = v.sheets, .text = fonts.backend(), .images = images.backend() }, ctx);
    defer k.deinit();
    const res = try lib.layout.layoutDocument(a, v.doc, &k.styles, .{ .width = v.width, .height = v.height, .io = io }, fonts.backend(), images.backend());
    const fresh = try lib.paint.build(a, &res, fonts.backend());
    for (fresh.commands, 0..) |x, ci| {
        if (ci >= cur.commands.len or !lib.paint.sameCommand(x, cur.commands[ci])) {
            std.debug.print("  first difference at command {d} of {d} (now {d}): fresh {s}", .{ ci, fresh.commands.len, cur.commands.len, @tagName(x) });
            if (ci < cur.commands.len) std.debug.print(", frame {s}", .{@tagName(cur.commands[ci])});
            std.debug.print("\n", .{});
            return false;
        }
    }
    return fresh.commands.len == cur.commands.len;
}

fn findScript(doc: *lib.dom.Document) ?[]const u8 {
    const root = doc.root();
    var it: ?*Node = root.first_child;
    while (it) |n| : (it = n.nextInTree(root)) {
        const e = n.asElement() orelse continue;
        if (!n.isHtml(.script)) continue;
        const id = e.getAttribute("id") orelse continue;
        if (!std.mem.eql(u8, id, "limn-input")) continue;
        const t = n.first_child orelse return null;
        return t.textData();
    }
    return null;
}

const Replay = struct {
    view: *lib.View,
    a: std.mem.Allocator,
    time: f64 = 1,
    x: f32 = -1,
    y: f32 = -1,

    fn num(v: std.json.Value) f32 {
        return switch (v) {
            .integer => |x| @floatFromInt(x),
            .float => |x| @floatCast(x),
            else => 0,
        };
    }

    fn button(s: std.json.Value) In.Button {
        const b = s.object.get("button") orelse return .left;
        if (std.mem.eql(u8, b.string, "right")) return .right;
        if (std.mem.eql(u8, b.string, "middle")) return .middle;
        return .left;
    }

    fn step(r: *Replay, s: std.json.Value) !void {
        const o = s.object;
        const v = r.view;
        r.time += 0.05;
        if (o.get("move")) |m| {
            r.x = num(m.array.items[0]);
            r.y = num(m.array.items[1]);
            try v.input(.{ .pointer_move = .{ .x = r.x, .y = r.y, .time = r.time } });
        } else if (o.get("down") orelse o.get("up") orelse o.get("click")) |at| {
            r.x = num(at.array.items[0]);
            r.y = num(at.array.items[1]);
            const count: u8 = if (o.get("count")) |c| @intCast(c.integer) else 1;
            const p: In.Pointer = .{ .x = r.x, .y = r.y, .button = button(s), .click_count = count, .time = r.time };
            if (o.get("down") != null or o.get("click") != null) try v.input(.{ .pointer_down = p });
            if (o.get("up") != null or o.get("click") != null) try v.input(.{ .pointer_up = p });
        } else if (o.get("key")) |k| {
            const shift = if (o.get("shift")) |x| x.bool else false;
            const ctrl = if (o.get("ctrl")) |x| x.bool else false;
            try r.press(k.string, .{ .shift = shift, .ctrl = ctrl });
        } else if (o.get("type")) |t| {
            var it = std.unicode.Utf8View.initUnchecked(t.string).iterator();
            while (it.nextCodepointSlice()) |ch| try r.press(ch, .{});
        } else if (o.get("wheel")) |wv| {
            const it = wv.array.items;
            try v.input(.{ .wheel = .{ .x = num(it[0]), .y = num(it[1]), .dx = num(it[2]), .dy = num(it[3]) } });
        } else if (o.get("tap") orelse o.get("touchdown") orelse o.get("touchmove") orelse o.get("touchup")) |at| {
            const p: In.Pointer = .{ .id = 2, .kind = .touch, .x = num(at.array.items[0]), .y = num(at.array.items[1]), .click_count = 1, .time = r.time };
            if (o.get("tap") != null or o.get("touchdown") != null) try v.input(.{ .pointer_down = p });
            if (o.get("touchmove") != null) try v.input(.{ .pointer_move = p });
            if (o.get("tap") != null or o.get("touchup") != null) try v.input(.{ .pointer_up = p });
        } else if (o.get("wait")) |wt| {
            // Frames every 16 ms meanwhile (animations run).
            const end = r.time + num(wt) / 1000;
            while (r.time + 0.016 <= end) {
                r.time += 0.016;
                v.setTime(r.time);
                _ = try v.frame();
            }
            r.time = end;
        }
    }

    /// A key pressed and released (with Shift around it), the text it
    /// types in between, as a host's keyboard events.
    fn press(r: *Replay, key: []const u8, mods: In.Modifiers) !void {
        const v = r.view;
        if (mods.shift) try v.input(.{ .key_down = .{ .key = "Shift", .code = "ShiftLeft", .mods = mods } });
        const code = codeOf(key);
        try v.input(.{ .key_down = .{ .key = key, .code = code, .mods = mods } });
        if (In.isPrintable(key) and !mods.ctrl) try v.input(.{ .text = key });
        try v.input(.{ .key_up = .{ .key = key, .code = code, .mods = mods } });
        if (mods.shift) try v.input(.{ .key_up = .{ .key = "Shift", .code = "ShiftLeft" } });
    }
};

/// KeyboardEvent.code for a key (US layout).
fn codeOf(key: []const u8) []const u8 {
    if (key.len == 1) {
        const c = key[0];
        if (c == ' ') return "Space";
        const letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
        if (std.ascii.isAlphabetic(c)) {
            const up = std.ascii.toUpper(c);
            const k = up - 'A';
            return switch (k) {
                inline 0...25 => |kk| "Key" ++ letters[kk .. kk + 1],
                else => "",
            };
        }
        if (std.ascii.isDigit(c)) return switch (c - '0') {
            inline 0...9 => |d| "Digit" ++ std.fmt.comptimePrint("{d}", .{d}),
            else => "",
        };
        return switch (c) {
            '.' => "Period",
            ',' => "Comma",
            '-' => "Minus",
            '/' => "Slash",
            else => "",
        };
    }
    return key;
}

/// The descriptor of a node in the recordings: #id, or the path of
/// tag:nth-child(i) from the nearest ancestor with an id (or html).
fn desc(w: *std.Io.Writer, n: ?*Node) !void {
    const node = n orelse return w.writeAll("null");
    if (node.data == .document) return w.writeAll("\"document\"");
    const e = node.asElement() orelse return w.writeAll("\"#node\"");
    try w.writeByte('"');
    if (e.getAttribute("id")) |id| if (id.len > 0) {
        try w.print("#{s}\"", .{id});
        return;
    };
    var parts_buf: [64]*Node = undefined;
    var np: usize = 0;
    var x: ?*Node = node;
    var anchor: ?*Node = null;
    while (x) |cur| : (x = cur.parent) {
        const ce = cur.asElement() orelse break;
        if (ce.getAttribute("id")) |id| if (id.len > 0) {
            anchor = cur;
            break;
        };
        if (np < parts_buf.len) {
            parts_buf[np] = cur;
            np += 1;
        }
    }
    if (anchor) |an| try w.print("#{s}", .{an.asElement().?.getAttribute("id").?});
    var k = np;
    var first = anchor == null;
    while (k > 0) {
        k -= 1;
        const cur = parts_buf[k];
        if (!first) try w.writeByte('>');
        first = false;
        const parent_is_element = if (cur.parent) |p| p.isElement() else false;
        if (!parent_is_element) {
            try w.writeAll(cur.asElement().?.local_name);
            continue;
        }
        var idx: usize = 1;
        var s = cur.prev_sibling;
        while (s) |sib| : (s = sib.prev_sibling) if (sib.isElement()) {
            idx += 1;
        };
        try w.print("{s}:nth-child({d})", .{ cur.asElement().?.local_name, idx });
    }
    try w.writeByte('"');
}

fn writeEvent(w: *std.Io.Writer, e: lib.interact.event.Event) !void {
    try w.print("{{\"type\": \"{s}\", \"target\": ", .{e.type.name()});
    try desc(w, e.target);
    if (e.related) |r| {
        try w.writeAll(", \"related\": ");
        try desc(w, r);
    }
    const t = e.type.name();
    const mouse = std.mem.startsWith(u8, t, "pointer") or std.mem.startsWith(u8, t, "mouse") or std.mem.find(u8, t, "click") != null or e.type == .contextmenu or e.type == .wheel;
    if (mouse) try w.print(", \"button\": {d}, \"buttons\": {d}, \"detail\": {d}", .{ e.button, e.buttons, e.detail });
    if (std.mem.startsWith(u8, t, "pointer")) try w.print(", \"pointerType\": \"{s}\"", .{e.pointer_type.name()});
    if (e.key.len > 0) {
        try w.writeAll(", \"key\": ");
        try std.json.Stringify.value(e.key, .{}, w);
        try w.writeAll(", \"code\": ");
        try std.json.Stringify.value(e.code, .{}, w);
    }
    if (e.input_type != .none) try w.print(", \"inputType\": \"{s}\"", .{@tagName(e.input_type)});
    if (e.data) |d| {
        try w.writeAll(", \"data\": ");
        try std.json.Stringify.value(d, .{}, w);
    }
    if (e.type == .wheel) try w.print(", \"deltaX\": {d}, \"deltaY\": {d}", .{ e.delta_x, e.delta_y });
    if (e.value.len > 0) {
        try w.writeAll(", \"value\": ");
        try std.json.Stringify.value(e.value, .{}, w);
    }
    try w.writeAll("}");
}

fn writeState(w: *std.Io.Writer, v: *lib.View) !void {
    try w.writeAll("{\"active\": ");
    try desc(w, v.focused() orelse v.doc.body());
    try w.writeAll(", \"hover\": ");
    // (The last :hover element in document order: a label's control
    // inside it comes after the label.)
    var hv = v.state.hover;
    if (v.state.hover_control) |hc| if (hv) |hh| if (hh.isInclusiveAncestorOf(hc) or nodeBefore(hh, hc)) {
        hv = hc;
    };
    try desc(w, hv);
    try w.writeAll(", \"focusVisible\": ");
    const fv: ?*Node = if (v.focused()) |f| (if (v.state.focus_visible or lib.interact.focus.isTextEntry(f)) f else null) else null;
    try desc(w, fv);
    const so = v.scrollOffset(null);
    try w.print(", \"scroll\": [{d}, {d}], \"controls\": {{", .{ @round(so[0]), @round(so[1]) });
    const root = v.doc.root();
    var it: ?*Node = root.first_child;
    var first = true;
    while (it) |n| : (it = n.nextInTree(root)) {
        if (!(n.isHtml(.input) or n.isHtml(.textarea) or n.isHtml(.select))) continue;
        const e = n.asElement().?;
        const id = e.getAttribute("id") orelse continue;
        if (!first) try w.writeAll(", ");
        first = false;
        try w.print("\"{s}\": {{", .{id});
        const t = e.getAttribute("type") orelse "";
        if (n.isHtml(.input) and (std.ascii.eqlIgnoreCase(t, "checkbox") or std.ascii.eqlIgnoreCase(t, "radio"))) {
            try w.print("\"checked\": {}", .{e.isChecked()});
        } else if (n.isHtml(.select)) {
            try w.writeAll("\"value\": ");
            try std.json.Stringify.value(selectValue(n), .{}, w);
        } else {
            try w.writeAll("\"value\": ");
            try std.json.Stringify.value(v.controlValue(n), .{}, w);
            if (v.focused() == n and lib.interact.focus.isTextEntry(n)) {
                const f = e.form;
                const s0: u32 = if (f) |ff| ff.selection_start else 0;
                const s1: u32 = if (f) |ff| ff.selection_end else 0;
                const val = v.controlValue(n);
                try w.print(", \"selection\": [{d}, {d}]", .{ utf16(val[0..@min(s0, val.len)]), utf16(val[0..@min(s1, val.len)]) });
            }
        }
        try w.writeAll("}");
    }
    try w.writeAll("}, \"open\": [");
    it = root.first_child;
    first = true;
    while (it) |n| : (it = n.nextInTree(root)) {
        const open = if (n.isHtml(.details) or n.isHtml(.dialog)) n.asElement().?.hasAttribute("open") else n.asElement() != null and n.asElement().?.hasAttribute("popover") and v.doc.topLayerKind(n) != null;
        if (!open) continue;
        if (!first) try w.writeAll(", ");
        first = false;
        try desc(w, n);
    }
    try w.writeAll("], \"scrolled\": {");
    it = root.first_child;
    first = true;
    while (it) |n| : (it = n.nextInTree(root)) {
        const e = n.asElement() orelse continue;
        if (e.scroll_x == 0 and e.scroll_y == 0) continue;
        if (!first) try w.writeAll(", ");
        first = false;
        try desc(w, n);
        try w.print(": [{d}, {d}]", .{ @round(e.scroll_x), @round(e.scroll_y) });
    }
    try w.writeAll("}}");
}

fn utf16(s: []const u8) usize {
    var n: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(s).iterator();
    while (it.nextCodepoint()) |cp| n += if (cp >= 0x10000) 2 else 1;
    return n;
}

/// Whether `a` comes before `b` in document order.
fn nodeBefore(a: *Node, b: *Node) bool {
    var root = a;
    while (root.parent) |p| root = p;
    var it: ?*Node = root;
    while (it) |n| : (it = n.nextInTree(root)) {
        if (n == a) return true;
        if (n == b) return false;
    }
    return false;
}

fn selectValue(sel: *Node) []const u8 {
    var it: ?*Node = sel.first_child;
    var first: ?*Node = null;
    while (it) |n| : (it = n.nextInTree(sel)) {
        if (!n.isHtml(.option)) continue;
        if (first == null) first = n;
        if (n.asElement().?.selected) return optionValue(n);
    }
    return if (first) |f| optionValue(f) else "";
}

fn optionValue(o: *Node) []const u8 {
    if (o.asElement().?.getAttribute("value")) |v| return v;
    if (o.first_child) |c| if (c.data == .text) return std.mem.trim(u8, c.data.text.items, " \t\n\r");
    return "";
}
