//! SVG path data (`path()` in clip-path and shapes) flattened to polygons.
//! Subpaths are separated by a NaN point; curves and arcs become line
//! segments.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Point = [2]f32;

/// A point that separates subpaths in the flattened list.
pub const separator: Point = .{ std.math.nan(f32), std.math.nan(f32) };

pub fn isSeparator(p: Point) bool {
    return std.math.isNan(p[0]);
}

const Parser = struct {
    s: []const u8,
    i: usize = 0,

    fn skipWsComma(p: *Parser) void {
        while (p.i < p.s.len and (std.ascii.isWhitespace(p.s[p.i]) or p.s[p.i] == ',')) p.i += 1;
    }

    fn command(p: *Parser) ?u8 {
        p.skipWsComma();
        if (p.i >= p.s.len) return null;
        const c = p.s[p.i];
        if (std.ascii.isAlphabetic(c)) {
            p.i += 1;
            return c;
        }
        return null;
    }

    fn hasNumber(p: *Parser) bool {
        p.skipWsComma();
        if (p.i >= p.s.len) return false;
        const c = p.s[p.i];
        return std.ascii.isDigit(c) or c == '-' or c == '+' or c == '.';
    }

    fn number(p: *Parser) ?f32 {
        p.skipWsComma();
        const start = p.i;
        if (p.i < p.s.len and (p.s[p.i] == '-' or p.s[p.i] == '+')) p.i += 1;
        var seen_dot = false;
        var digits = false;
        while (p.i < p.s.len) : (p.i += 1) {
            const c = p.s[p.i];
            if (std.ascii.isDigit(c)) {
                digits = true;
            } else if (c == '.' and !seen_dot) {
                seen_dot = true;
            } else break;
        }
        if (digits and p.i < p.s.len and (p.s[p.i] == 'e' or p.s[p.i] == 'E')) {
            var j = p.i + 1;
            if (j < p.s.len and (p.s[j] == '-' or p.s[j] == '+')) j += 1;
            if (j < p.s.len and std.ascii.isDigit(p.s[j])) {
                p.i = j;
                while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
            }
        }
        if (!digits) {
            p.i = start;
            return null;
        }
        // (Too big for an f32: not a number a path can use.)
        const x = std.fmt.parseFloat(f32, p.s[start..p.i]) catch return null;
        return if (std.math.isFinite(x)) x else null;
    }

    /// Arc flags are single digits that may be written without separators.
    fn flag(p: *Parser) ?bool {
        p.skipWsComma();
        if (p.i >= p.s.len) return null;
        const c = p.s[p.i];
        if (c != '0' and c != '1') return null;
        p.i += 1;
        return c == '1';
    }
};

/// Flattens path data, offset by (ox, oy). Invalid data yields the part
/// parsed before the error (like SVG).
pub fn flatten(a: Allocator, d: []const u8, ox: f32, oy: f32) ![]const Point {
    var out: std.ArrayList(Point) = .empty;
    var p: Parser = .{ .s = d };
    var cur: Point = .{ 0, 0 };
    var start: Point = .{ 0, 0 };
    var last_ctrl: ?Point = null;
    var last_cmd: u8 = 0;
    var cmd: u8 = 0;
    const segs = 16;
    while (true) {
        if (p.command()) |c| {
            cmd = c;
        } else if (cmd == 0 or !p.hasNumber()) break;
        const rel = std.ascii.isLower(cmd);
        const base: Point = if (rel) cur else .{ 0, 0 };
        switch (std.ascii.toUpper(cmd)) {
            'M' => {
                const x = p.number() orelse break;
                const y = p.number() orelse break;
                if (out.items.len > 0) try out.append(a, separator);
                cur = .{ base[0] + x, base[1] + y };
                start = cur;
                try out.append(a, .{ ox + cur[0], oy + cur[1] });
                // Further pairs are implicit line-tos.
                cmd = if (rel) 'l' else 'L';
                last_ctrl = null;
            },
            'L' => {
                const x = p.number() orelse break;
                const y = p.number() orelse break;
                cur = .{ base[0] + x, base[1] + y };
                try out.append(a, .{ ox + cur[0], oy + cur[1] });
                last_ctrl = null;
            },
            'H' => {
                const x = p.number() orelse break;
                cur[0] = (if (rel) cur[0] else 0) + x;
                try out.append(a, .{ ox + cur[0], oy + cur[1] });
                last_ctrl = null;
            },
            'V' => {
                const y = p.number() orelse break;
                cur[1] = (if (rel) cur[1] else 0) + y;
                try out.append(a, .{ ox + cur[0], oy + cur[1] });
                last_ctrl = null;
            },
            'C', 'S' => {
                var c1: Point = undefined;
                if (std.ascii.toUpper(cmd) == 'C') {
                    const x1 = p.number() orelse break;
                    const y1 = p.number() orelse break;
                    c1 = .{ base[0] + x1, base[1] + y1 };
                } else {
                    // Reflection of the previous cubic's second control point.
                    const prev_cubic = std.ascii.toUpper(last_cmd) == 'C' or std.ascii.toUpper(last_cmd) == 'S';
                    c1 = if (prev_cubic and last_ctrl != null) .{ 2 * cur[0] - last_ctrl.?[0], 2 * cur[1] - last_ctrl.?[1] } else cur;
                }
                const x2 = p.number() orelse break;
                const y2 = p.number() orelse break;
                const x = p.number() orelse break;
                const y = p.number() orelse break;
                const c2: Point = .{ base[0] + x2, base[1] + y2 };
                const end: Point = .{ base[0] + x, base[1] + y };
                for (1..segs + 1) |k| {
                    const t: f32 = @as(f32, @floatFromInt(k)) / segs;
                    const u = 1 - t;
                    const px = u * u * u * cur[0] + 3 * u * u * t * c1[0] + 3 * u * t * t * c2[0] + t * t * t * end[0];
                    const py = u * u * u * cur[1] + 3 * u * u * t * c1[1] + 3 * u * t * t * c2[1] + t * t * t * end[1];
                    try out.append(a, .{ ox + px, oy + py });
                }
                last_ctrl = c2;
                cur = end;
            },
            'Q', 'T' => {
                var c1: Point = undefined;
                if (std.ascii.toUpper(cmd) == 'Q') {
                    const x1 = p.number() orelse break;
                    const y1 = p.number() orelse break;
                    c1 = .{ base[0] + x1, base[1] + y1 };
                } else {
                    const prev_quad = std.ascii.toUpper(last_cmd) == 'Q' or std.ascii.toUpper(last_cmd) == 'T';
                    c1 = if (prev_quad and last_ctrl != null) .{ 2 * cur[0] - last_ctrl.?[0], 2 * cur[1] - last_ctrl.?[1] } else cur;
                }
                const x = p.number() orelse break;
                const y = p.number() orelse break;
                const end: Point = .{ base[0] + x, base[1] + y };
                for (1..segs + 1) |k| {
                    const t: f32 = @as(f32, @floatFromInt(k)) / segs;
                    const u = 1 - t;
                    const px = u * u * cur[0] + 2 * u * t * c1[0] + t * t * end[0];
                    const py = u * u * cur[1] + 2 * u * t * c1[1] + t * t * end[1];
                    try out.append(a, .{ ox + px, oy + py });
                }
                last_ctrl = c1;
                cur = end;
            },
            'A' => {
                var rx = @abs(p.number() orelse break);
                var ry = @abs(p.number() orelse break);
                const rot = p.number() orelse break;
                const large = p.flag() orelse break;
                const sweep = p.flag() orelse break;
                const x = p.number() orelse break;
                const y = p.number() orelse break;
                const end: Point = .{ base[0] + x, base[1] + y };
                if (rx == 0 or ry == 0) {
                    try out.append(a, .{ ox + end[0], oy + end[1] });
                } else {
                    // Endpoint to center parameterization (SVG 1.1 F.6.5).
                    const phi = rot * std.math.pi / 180;
                    const cp = @cos(phi);
                    const sp = @sin(phi);
                    const dx2 = (cur[0] - end[0]) / 2;
                    const dy2 = (cur[1] - end[1]) / 2;
                    const x1p = cp * dx2 + sp * dy2;
                    const y1p = -sp * dx2 + cp * dy2;
                    const lam = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry);
                    if (lam > 1) {
                        rx *= @sqrt(lam);
                        ry *= @sqrt(lam);
                    }
                    const num = rx * rx * ry * ry - rx * rx * y1p * y1p - ry * ry * x1p * x1p;
                    const den = rx * rx * y1p * y1p + ry * ry * x1p * x1p;
                    var coef = if (den > 0) @sqrt(@max(0, num / den)) else 0;
                    if (large == sweep) coef = -coef;
                    const cxp = coef * rx * y1p / ry;
                    const cyp = -coef * ry * x1p / rx;
                    const ccx = cp * cxp - sp * cyp + (cur[0] + end[0]) / 2;
                    const ccy = sp * cxp + cp * cyp + (cur[1] + end[1]) / 2;
                    const ang = struct {
                        fn f(ux: f32, uy: f32, vx: f32, vy: f32) f32 {
                            return std.math.atan2(ux * vy - uy * vx, ux * vx + uy * vy);
                        }
                    }.f;
                    const t1 = ang(1, 0, (x1p - cxp) / rx, (y1p - cyp) / ry);
                    var dt = ang((x1p - cxp) / rx, (y1p - cyp) / ry, (-x1p - cxp) / rx, (-y1p - cyp) / ry);
                    if (!sweep and dt > 0) dt -= 2 * std.math.pi;
                    if (sweep and dt < 0) dt += 2 * std.math.pi;
                    // (Finite numbers can still overflow to a NaN angle.)
                    const steps = @ceil(@abs(dt) / (std.math.pi / 16.0));
                    const n: usize = if (steps >= 4 and steps <= 64) @intFromFloat(steps) else 4;
                    for (1..n + 1) |k| {
                        const t = t1 + dt * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n));
                        const ex = rx * @cos(t);
                        const ey = ry * @sin(t);
                        try out.append(a, .{ ox + cp * ex - sp * ey + ccx, oy + sp * ex + cp * ey + ccy });
                    }
                }
                cur = end;
                last_ctrl = null;
            },
            'Z' => {
                cur = start;
                last_ctrl = null;
                last_cmd = cmd;
                cmd = 0;
                continue;
            },
            else => break,
        }
        last_cmd = cmd;
    }
    return out.items;
}

test "flatten" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const pts = try flatten(arena.allocator(), "M 0 0 L 120 0 L 60 60 Z", 0, 0);
    try std.testing.expectEqual(@as(usize, 3), pts.len);
    try std.testing.expectEqual(@as(f32, 60), pts[2][0]);
    const two = try flatten(arena.allocator(), "M0,0h10v10zm20,0h10v10z", 0, 0);
    try std.testing.expect(isSeparator(two[3]));
}
