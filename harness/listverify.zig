//! `interbench ... --verify`: a live document's display list against one
//! built from scratch, records included (the commands, the runs with their
//! boxes, stacking contexts, clips and sequence, the units with their
//! ranges): what updates in place and lists built by copying from the one
//! before must keep exactly.

const std = @import("std");
const lib = @import("limn");
const fonts_mod = @import("fonts.zig");
const Images = @import("images.zig").Images;
const Box = lib.layout.Box;

fn sameBox(a: ?*const Box, b: ?*const Box) bool {
    if (a == null or b == null) return a == null and b == null;
    const x = a.?;
    const y = b.?;
    return x.node == y.node and x.kind == y.kind and x.anonymous == y.anonymous;
}

/// Prints the first differences; returns how many kinds of records differ.
pub fn check(gpa: std.mem.Allocator, io: std.Io, v: *lib.View, fonts: *fonts_mod.Fonts, images: *Images, what: usize) !usize {
    const cur = v.displayList() orelse return 0;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const ctx = v.ctx();
    var k = try lib.style.containers.computeKept(.{ .gpa = gpa, .scratch = scratch.allocator(), .doc = v.doc, .sheets = v.sheets, .text = fonts.backend(), .images = images.backend() }, ctx);
    defer k.deinit();
    const res = try lib.layout.layoutDocument(a, v.doc, &k.styles, .{ .width = v.width, .height = v.height, .io = io }, fonts.backend(), images.backend());
    const fresh = try lib.paint.build(a, &res, fonts.backend());
    var bad: usize = 0;
    // Commands.
    if (fresh.commands.len != cur.commands.len) {
        std.debug.print("verify {d}: {d} commands, fresh {d}\n", .{ what, cur.commands.len, fresh.commands.len });
        bad += 1;
    }
    for (fresh.commands, 0..) |x, ci| {
        if (ci >= cur.commands.len) break;
        if (!lib.paint.sameCommand(x, cur.commands[ci])) {
            std.debug.print("verify {d}: command {d}: {any}\n   fresh {any}\n", .{ what, ci, cur.commands[ci], x });
            if (x == .push_clip and cur.commands[ci] == .push_clip and x.push_clip == .rrect and cur.commands[ci].push_clip == .rrect) std.debug.print("   rect {any} vs fresh {any}\n", .{ cur.commands[ci].push_clip.rrect.rect, x.push_clip.rrect.rect });
            // (Where: the runs around it.)
            for (cur.runs.items) |r| if (!r.dead and r.start <= ci and ci < r.end) {
                const n = r.box.node;
                std.debug.print("   in run {s} of <{s}>\n", .{ @tagName(r.kind), if (n) |nn| (if (nn.asElement()) |e| e.local_name else "#") else "anon" });
            };
            bad += 1;
            break;
        }
    }
    // Runs (live ones, in order).
    var live: std.ArrayList(lib.paint.Run) = .empty;
    defer live.deinit(gpa);
    for (cur.runs.items) |r| if (!r.dead) try live.append(gpa, r);
    if (cur.runs.items.len == live.items.len) {
        if (live.items.len != fresh.runs.items.len) {
            std.debug.print("verify {d}: {d} runs, fresh {d}\n", .{ what, live.items.len, fresh.runs.items.len });
            bad += 1;
        } else for (live.items, fresh.runs.items, 0..) |r, f, ri| {
            var ok = r.kind == f.kind and r.start == f.start and r.end == f.end and r.seq[0] == f.seq[0] and r.seq[1] == f.seq[1] and sameBox(r.box, f.box) and sameBox(r.sc, f.sc) and sameBox(r.aux, f.aux) and r.clips.len == f.clips.len;
            if (ok) for (r.clips, f.clips) |x, y| {
                if (!sameBox(x, y)) ok = false;
            };
            // (The runs' boxes are the layout's: the run is found from them.)
            if (ok) {
                const head = r.box.run_head;
                var found = false;
                var link = head;
                var guard: usize = 0;
                if (r.box.run_list == cur.id) while (link != 0 and guard < 1000) : (guard += 1) {
                    if (link - 1 == ri) {
                        found = true;
                        break;
                    }
                    link = cur.runs.items[link - 1].next;
                };
                if (!found) {
                    std.debug.print("verify {d}: run {d} ({s}) not linked from its box\n", .{ what, ri, @tagName(r.kind) });
                    bad += 1;
                    break;
                }
            }
            if (!ok) {
                std.debug.print("verify {d}: run {d}: {s} {d}..{d} seq {d}..{d} clips {d}; fresh {s} {d}..{d} seq {d}..{d} clips {d}\n", .{ what, ri, @tagName(r.kind), r.start, r.end, r.seq[0], r.seq[1], r.clips.len, @tagName(f.kind), f.start, f.end, f.seq[0], f.seq[1], f.clips.len });
                bad += 1;
                break;
            }
        }
        if (cur.fieldset_runs.items.len != fresh.fieldset_runs.items.len or !std.mem.eql(u32, cur.fieldset_runs.items, fresh.fieldset_runs.items)) {
            std.debug.print("verify {d}: fieldset runs differ\n", .{what});
            bad += 1;
        }
    }
    // Units.
    if (cur.units.len != fresh.units.len) {
        std.debug.print("verify {d}: {d} units, fresh {d}\n", .{ what, cur.units.len, fresh.units.len });
        bad += 1;
    } else for (cur.units, fresh.units, 0..) |u, f, ui| {
        if (!sameBox(u, f) or u.paint_list != cur.id or u.paint_start != f.paint_start or u.paint_end != f.paint_end or u.paint_real != f.paint_real or (cur.runs.items.len == live.items.len and (u.paint_seq[0] != f.paint_seq[0] or u.paint_seq[1] != f.paint_seq[1]))) {
            std.debug.print("verify {d}: unit {d}: {d}..{d} seq {d}..{d} list ok {}; fresh {d}..{d} seq {d}..{d}\n", .{ what, ui, u.paint_start, u.paint_end, u.paint_seq[0], u.paint_seq[1], u.paint_list == cur.id, f.paint_start, f.paint_end, f.paint_seq[0], f.paint_seq[1] });
            bad += 1;
            break;
        }
    }
    return bad;
}
