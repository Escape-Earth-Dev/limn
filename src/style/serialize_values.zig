//! Serialization of computed values made of several parts: positions,
//! images and gradients, shadows, easing, counters and content, grid
//! tracks, filters and shapes (see serialize.zig).

const std = @import("std");
const v = @import("../css/values.zig");
const numeric = @import("../css/numeric.zig");
const tokenizer = @import("../css/tokenizer.zig");

const W = *std.Io.Writer;
const E = std.Io.Writer.Error;
const phase = v.computed;
const writeNumber = @import("serialize.zig").writeNumber;
const px = @import("serialize.zig").px;
const pct = @import("serialize.zig").pct;
const lp = @import("serialize.zig").lp;
const kw = @import("serialize.zig").kw;
const col = @import("serialize.zig").col;
const str = @import("serialize.zig").str;
const url = @import("serialize.zig").url;

/// background-position-x/y: offsets from the right/bottom edge become
/// calc(100% - offset).
pub fn posCompBg(w: W, p: v.PosComponentT(phase)) E!void {
    switch (p.edge) {
        .right, .bottom => switch (p.offset) {
            .px => |x| {
                if (x == 0) return w.writeAll("100%");
                try w.writeAll(if (x > 0) "calc(100% - " else "calc(100% + ");
                try px(w, @abs(x));
                try w.writeByte(')');
            },
            .percent => |x| try pct(w, 100 - x),
            .calc => |n| {
                try w.writeAll("calc(100% - ");
                try numeric.writeComputed(w, n.*);
                try w.writeByte(')');
            },
        },
        .center => try pct(w, 50),
        .left, .top => try lp(w, p.offset),
    }
}

fn shadow(w: W, s: v.Shadow, box: bool) E!void {
    try col(w, s.color);
    try w.writeByte(' ');
    try px(w, s.x);
    try w.writeByte(' ');
    try px(w, s.y);
    try w.writeByte(' ');
    try px(w, s.blur);
    if (box) {
        try w.writeByte(' ');
        try px(w, s.spread);
        if (s.inset) try w.writeAll(" inset");
    }
}

pub fn boxShadow(w: W, s: v.Shadow) E!void {
    try shadow(w, s, true);
}

pub fn textShadow(w: W, s: v.Shadow) E!void {
    try shadow(w, s, false);
}

pub fn posComp(w: W, p: v.PosComponentT(phase)) E!void {
    if (p.explicit_edge) {
        try kw(w, p.edge);
        try w.writeByte(' ');
    }
    try lp(w, p.offset);
}

fn isCenter(p: v.PositionT(phase)) bool {
    const half = struct {
        fn f(c: v.PosComponentT(phase)) bool {
            return (c.edge == .left or c.edge == .top) and c.offset == .percent and c.offset.percent == 50;
        }
    }.f;
    return half(p.x) and half(p.y);
}

pub fn position(w: W, p: v.PositionT(phase)) E!void {
    try posComp(w, p.x);
    try w.writeByte(' ');
    try posComp(w, p.y);
}

fn gradient(w: W, g: *const v.GradientT(phase)) E!void {
    if (g.repeating) try w.writeAll("repeating-");
    try w.writeAll(switch (g.kind) {
        .linear => "linear-gradient(",
        .radial => "radial-gradient(",
        .conic => "conic-gradient(",
    });
    var need_comma = false;
    switch (g.kind) {
        .linear => {
            if (g.to_corner) |cn| {
                try w.writeAll("to ");
                try kw(w, cn[0]);
                try w.writeByte(' ');
                try kw(w, cn[1]);
                need_comma = true;
            } else if (g.has_direction) {
                if (g.to_side) {
                    if (g.angle != 180) {
                        try w.writeAll("to ");
                        try w.writeAll(if (g.angle == 0) "top" else if (g.angle == 90) "right" else "left");
                        need_comma = true;
                    }
                } else if (g.angle != 180) {
                    try writeNumber(w, g.angle);
                    try w.writeAll("deg");
                    need_comma = true;
                }
            }
        },
        .radial => {
            var wrote = false;
            if (g.radial_size) |rs| {
                try lp(w, rs[0]);
                if (g.radial_shape == .ellipse) {
                    try w.writeByte(' ');
                    try lp(w, rs[1]);
                }
                wrote = true;
            } else {
                if (g.radial_shape == .circle) {
                    try kw(w, g.radial_shape);
                    wrote = true;
                }
                if (g.radial_extent != .farthest_corner) {
                    if (wrote) try w.writeByte(' ');
                    try kw(w, g.radial_extent);
                    wrote = true;
                }
            }
            // The default (center) position is omitted.
            if (g.position) |p| if (!isCenter(p)) {
                if (wrote) try w.writeByte(' ');
                try w.writeAll("at ");
                try position(w, p);
                wrote = true;
            };
            need_comma = wrote;
        },
        .conic => {
            var wrote = false;
            if (g.conic_from != 0) {
                try w.writeAll("from ");
                try writeNumber(w, g.conic_from);
                try w.writeAll("deg");
                wrote = true;
            }
            if (g.position) |p| {
                if (wrote) try w.writeByte(' ');
                try w.writeAll("at ");
                try position(w, p);
                wrote = true;
            }
            need_comma = wrote;
        },
    }
    if (g.has_interpolation) {
        if (need_comma) try w.writeByte(' ');
        try w.writeAll("in ");
        try w.writeAll(switch (g.interpolation) {
            .legacy, .srgb => "srgb",
            .srgb_linear => "srgb-linear",
            .display_p3 => "display-p3",
            .a98_rgb => "a98-rgb",
            .prophoto_rgb => "prophoto-rgb",
            .rec2020 => "rec2020",
            .xyz_d50 => "xyz-d50",
            .xyz_d65 => "xyz-d65",
            .lab => "lab",
            .lch => "lch",
            .oklab => "oklab",
            .oklch => "oklch",
            .hsl => "hsl",
            .hwb => "hwb",
        });
        if (g.hue != .shorter) {
            try w.writeByte(' ');
            try kw(w, g.hue);
            try w.writeAll(" hue");
        }
        need_comma = true;
    }
    for (g.stops, 0..) |st, i| {
        if (i > 0 or need_comma) try w.writeAll(", ");
        if (st.color) |c| {
            try col(w, c);
            if (st.pos) |p| {
                try w.writeByte(' ');
                try stopPos(w, p, g.kind);
            }
            // A two-position stop is two stops.
            if (st.pos2) |p| {
                try w.writeAll(", ");
                try col(w, c);
                try w.writeByte(' ');
                try stopPos(w, p, g.kind);
            }
        } else if (st.pos) |p| try stopPos(w, p, g.kind);
    }
    try w.writeByte(')');
}

fn stopPos(w: W, p: v.LP, kind: v.GradientKind) E!void {
    if (kind == .conic and p == .px) {
        try writeNumber(w, p.px);
        try w.writeAll("deg");
        return;
    }
    try lp(w, p);
}

pub fn image(w: W, img: v.Image) E!void {
    switch (img) {
        .none => try w.writeAll("none"),
        .url => |u| try url(w, u),
        .gradient => |g| try gradient(w, g),
        .image_set => |set| {
            try w.writeAll("image-set(");
            for (set.options, 0..) |o, k| {
                if (k > 0) try w.writeAll(", ");
                switch (o.image) {
                    .url => |u| try url(w, u),
                    .gradient => |g| try gradient(w, g),
                    else => {},
                }
                try w.writeByte(' ');
                try writeNumber(w, o.res);
                try w.writeAll("dppx");
            }
            try w.writeByte(')');
        },
    }
}

pub fn bgSize(w: W, s: v.BgSizeT(phase)) E!void {
    switch (s) {
        .cover => try w.writeAll("cover"),
        .contain => try w.writeAll("contain"),
        .explicit => |e| {
            try autoOrLP(w, e[0]);
            if (e[0] != .auto or e[1] != .auto) {
                try w.writeByte(' ');
                try autoOrLP(w, e[1]);
            }
        },
    }
}

pub fn autoOrLP(w: W, a: v.AutoOrLP(phase)) E!void {
    switch (a) {
        .auto => try w.writeAll("auto"),
        .lp => |l| try lp(w, l),
    }
}

pub fn repeat(w: W, r: [2]v.RepeatStyle) E!void {
    if (r[0] == .repeat and r[1] == .no_repeat) return w.writeAll("repeat-x");
    if (r[0] == .no_repeat and r[1] == .repeat) return w.writeAll("repeat-y");
    try kw(w, r[0]);
    if (r[1] != r[0]) {
        try w.writeByte(' ');
        try kw(w, r[1]);
    }
}

pub fn kwItem(w: W, e: anytype) E!void {
    try kw(w, e);
}

pub fn easing(w: W, e: v.Easing) E!void {
    switch (e) {
        .cubic_bezier => |c| {
            try w.writeAll("cubic-bezier(");
            for (c, 0..) |x, i| {
                if (i > 0) try w.writeAll(", ");
                try writeNumber(w, x);
            }
            try w.writeByte(')');
        },
        .steps => |s| {
            try w.print("steps({d}", .{s.n});
            if (s.pos != .end and s.pos != .jump_end) {
                try w.writeAll(", ");
                try kw(w, s.pos);
            }
            try w.writeByte(')');
        },
        .step_start => try w.writeAll("steps(1, start)"),
        .step_end => try w.writeAll("steps(1)"),
        .linear_fn => |pts| {
            try w.writeAll("linear(");
            for (pts, 0..) |p, i| {
                if (i > 0) try w.writeAll(", ");
                try writeNumber(w, p[0]);
                try w.writeByte(' ');
                try writeNumber(w, p[1] * 100);
                try w.writeByte('%');
            }
            try w.writeByte(')');
        },
        else => try kw(w, e),
    }
}

pub fn seconds(w: W, s: f32) E!void {
    try writeNumber(w, s);
    try w.writeByte('s');
}

pub fn counters(w: W, l: []const v.CounterEntry, reset: bool) E!void {
    if (l.len == 0) return w.writeAll("none");
    for (l, 0..) |c, i| {
        if (i > 0) try w.writeByte(' ');
        if (c.reversed) {
            try w.writeAll("reversed(");
            try tokenizer.writeIdent(w, c.name);
            try w.writeByte(')');
        } else try tokenizer.writeIdent(w, c.name);
        if (!(reset and c.reversed and c.implicit)) try w.print(" {d}", .{c.value});
    }
}

pub fn listStyleType(w: W, t: v.ListStyleType) E!void {
    switch (t) {
        .keyword => |k| try kw(w, k),
        .string => |s| try str(w, s),
        .custom => |s| try tokenizer.writeIdent(w, s),
    }
}

pub fn contentItems(w: W, items: []const v.ContentItem) E!void {
    for (items, 0..) |it, i| {
        if (i > 0) try w.writeByte(' ');
        switch (it) {
            .string => |s| try str(w, s),
            .url => |u| try url(w, u),
            .counter => |c| {
                try w.writeAll("counter(");
                try tokenizer.writeIdent(w, c.name);
                if (!(c.style == .keyword and c.style.keyword == .decimal)) {
                    try w.writeAll(", ");
                    try listStyleType(w, c.style);
                }
                try w.writeByte(')');
            },
            .counters => |c| {
                try w.writeAll("counters(");
                try tokenizer.writeIdent(w, c.name);
                try w.writeAll(", ");
                try str(w, c.sep);
                if (!(c.style == .keyword and c.style.keyword == .decimal)) {
                    try w.writeAll(", ");
                    try listStyleType(w, c.style);
                }
                try w.writeByte(')');
            },
            .attr => |a| {
                try w.writeAll("attr(");
                try tokenizer.writeIdent(w, a);
                try w.writeByte(')');
            },
            .open_quote => try w.writeAll("open-quote"),
            .close_quote => try w.writeAll("close-quote"),
            .no_open_quote => try w.writeAll("no-open-quote"),
            .no_close_quote => try w.writeAll("no-close-quote"),
        }
    }
}

pub fn alignValue(w: W, a: v.Align) E!void {
    if (a.kw == .legacy) {
        try w.writeAll("legacy");
        if (a.legacy) |l| {
            try w.writeByte(' ');
            try kw(w, l);
        }
        return;
    }
    switch (a.overflow) {
        .safe => try w.writeAll("safe "),
        .unsafe => try w.writeAll("unsafe "),
        .default => {},
    }
    if (a.kw == .last_baseline) return w.writeAll("last baseline");
    try kw(w, a.kw);
}

fn breadth(w: W, b: v.BreadthT(phase)) E!void {
    switch (b) {
        .lp => |l| try lp(w, l),
        .fr => |f| {
            try writeNumber(w, f);
            try w.writeAll("fr");
        },
        .auto => try w.writeAll("auto"),
        .min_content => try w.writeAll("min-content"),
        .max_content => try w.writeAll("max-content"),
    }
}

pub fn trackSize(w: W, t: v.TrackSizeT(phase)) E!void {
    switch (t) {
        .breadth => |b| try breadth(w, b),
        .minmax => |m| {
            try w.writeAll("minmax(");
            try breadth(w, m[0]);
            try w.writeAll(", ");
            try breadth(w, m[1]);
            try w.writeByte(')');
        },
        .fit_content => |l| {
            try w.writeAll("fit-content(");
            try lp(w, l);
            try w.writeByte(')');
        },
    }
}

fn lineNames(w: W, names: []const []const u8) E!void {
    try w.writeByte('[');
    for (names, 0..) |n, i| {
        if (i > 0) try w.writeByte(' ');
        try tokenizer.writeIdent(w, n);
    }
    try w.writeByte(']');
}

pub fn trackList(w: W, t: v.TrackListT(phase)) E!void {
    switch (t) {
        .none => try w.writeAll("none"),
        .masonry => try w.writeAll("masonry"),
        .subgrid => |names| {
            try w.writeAll("subgrid");
            for (names) |n| {
                try w.writeByte(' ');
                try lineNames(w, n);
            }
        },
        .list => |entries| {
            for (entries, 0..) |e, i| {
                if (i > 0) try w.writeByte(' ');
                switch (e) {
                    .names => |n| try lineNames(w, n),
                    .size => |s| try trackSize(w, s),
                    .repeat => |r| {
                        try w.writeAll("repeat(");
                        if (r.count == 0) try w.writeAll("auto-fill") else if (r.count < 0) try w.writeAll("auto-fit") else try w.print("{d}", .{r.count});
                        try w.writeAll(", ");
                        for (r.entries, 0..) |re, k| {
                            if (k > 0) try w.writeByte(' ');
                            switch (re) {
                                .names => |n| try lineNames(w, n),
                                .size => |s| try trackSize(w, s),
                            }
                        }
                        try w.writeByte(')');
                    },
                }
            }
        },
    }
}

pub fn gridLine(w: W, l: v.GridLine) E!void {
    if (l.auto) return w.writeAll("auto");
    var first = true;
    if (l.span) {
        try w.writeAll("span");
        first = false;
    }
    if (l.int != 0 and !(l.span and l.int == 1 and l.name != null)) {
        if (!first) try w.writeByte(' ');
        try w.print("{d}", .{l.int});
        first = false;
    }
    if (l.name) |n| {
        if (!first) try w.writeByte(' ');
        try tokenizer.writeIdent(w, n);
    }
}

pub fn filterFn(w: W, f: v.FilterFnT(phase)) E!void {
    switch (f.op) {
        .url => try url(w, f.url),
        .drop_shadow => {
            try w.writeAll("drop-shadow(");
            if (f.shadow) |s| try textShadow(w, s);
            try w.writeByte(')');
        },
        .blur, .brightness, .contrast, .grayscale, .hue_rotate, .invert, .opacity, .saturate, .sepia => {
            try kw(w, f.op);
            try w.writeByte('(');
            if (f.op == .blur) {
                try px(w, f.amount);
            } else if (f.op == .hue_rotate) {
                try writeNumber(w, f.amount);
                try w.writeAll("deg");
            } else try writeNumber(w, f.amount);
            try w.writeByte(')');
        },
    }
}

fn shapeRadius(w: W, r: v.ShapeRadiusT(phase)) E!void {
    switch (r) {
        .lp => |l| try lp(w, l),
        .closest_side => try w.writeAll("closest-side"),
        .farthest_side => try w.writeAll("farthest-side"),
    }
}

fn radii(w: W, r: [4][2]v.LP) E!void {
    var all_zero = true;
    for (r) |x| if (!x[0].isZero() or !x[1].isZero()) {
        all_zero = false;
    };
    if (all_zero) return;
    try w.writeAll(" round ");
    try lp(w, r[0][0]);
    // Simplified: print the four horizontal radii when they differ.
    const same = std.meta.eql(r[0], r[1]) and std.meta.eql(r[1], r[2]) and std.meta.eql(r[2], r[3]);
    if (!same) for (1..4) |k| {
        try w.writeByte(' ');
        try lp(w, r[k][0]);
    };
}

/// inset() values where each side is either a length-percentage or
/// 100% minus the sum of some length-percentages (written like Blink:
/// "calc(50% - 10px)"). Uses the shortest box notation.
fn insetStrings(w: W, direct: [4]?v.LP, minus: [4][]const v.LP) E!void {
    var side_buf: [4][64]u8 = undefined;
    var strs: [4][]const u8 = @splat("");
    for (0..4) |k| {
        var fw: std.Io.Writer = .fixed(&side_buf[k]);
        if (direct[k]) |d| {
            try lp(&fw, d);
        } else {
            var pc: f32 = 100;
            var pxv: f32 = 0;
            for (minus[k]) |m| switch (m) {
                .px => |x| pxv -= x,
                .percent => |x| pc -= x,
                .calc => {},
            };
            if (pxv == 0) {
                try writeNumber(&fw, pc);
                try fw.writeAll("%");
            } else if (pc == 0) {
                try writeNumber(&fw, pxv);
                try fw.writeAll("px");
            } else {
                try fw.writeAll("calc(");
                try writeNumber(&fw, pc);
                try fw.writeAll(if (pxv < 0) "% - " else "% + ");
                try writeNumber(&fw, @abs(pxv));
                try fw.writeAll("px)");
            }
        }
        strs[k] = fw.buffered();
    }
    var n: usize = 4;
    if (std.mem.eql(u8, strs[3], strs[1])) {
        n = 3;
        if (std.mem.eql(u8, strs[2], strs[0])) {
            n = 2;
            if (std.mem.eql(u8, strs[1], strs[0])) n = 1;
        }
    }
    for (strs[0..n], 0..) |x, i| {
        if (i > 0) try w.writeByte(' ');
        try w.writeAll(x);
    }
}

fn insetValues(w: W, o: [4]v.LP) E!void {
    // Shortest box notation.
    var n: usize = 4;
    if (std.meta.eql(o[3], o[1])) {
        n = 3;
        if (std.meta.eql(o[2], o[0])) {
            n = 2;
            if (std.meta.eql(o[1], o[0])) n = 1;
        }
    }
    for (o[0..n], 0..) |x, i| {
        if (i > 0) try w.writeByte(' ');
        try lp(w, x);
    }
}

pub fn clipPath(w: W, cp: v.ClipPathT(phase)) E!void {
    switch (cp) {
        .none => try w.writeAll("none"),
        .url => |u| try url(w, u),
        .shape => |s| {
            if (s.shape) |sh| {
                switch (sh) {
                    .inset => |i| {
                        try w.writeAll("inset(");
                        try insetValues(w, i.offsets);
                        try radii(w, i.radii);
                        try w.writeByte(')');
                    },
                    .circle => |c| {
                        try w.writeAll("circle(");
                        // closest-side is the default radius.
                        const dflt = c.r == .closest_side;
                        if (!dflt) try shapeRadius(w, c.r);
                        if (c.at) |p| {
                            try w.writeAll(if (dflt) "at " else " at ");
                            try position(w, p);
                        }
                        try w.writeByte(')');
                    },
                    .ellipse => |e| {
                        try w.writeAll("ellipse(");
                        const dflt = e.rx == .closest_side and e.ry == .closest_side;
                        if (!dflt) {
                            try shapeRadius(w, e.rx);
                            try w.writeByte(' ');
                            try shapeRadius(w, e.ry);
                        }
                        if (e.at) |p| {
                            try w.writeAll(if (dflt) "at " else " at ");
                            try position(w, p);
                        }
                        try w.writeByte(')');
                    },
                    .polygon => |p| {
                        try w.writeAll("polygon(");
                        if (p.fill == .evenodd) try w.writeAll("evenodd, ");
                        for (p.points, 0..) |pt, i| {
                            if (i > 0) try w.writeAll(", ");
                            try lp(w, pt[0]);
                            try w.writeByte(' ');
                            try lp(w, pt[1]);
                        }
                        try w.writeByte(')');
                    },
                    .path => |p| {
                        try w.writeAll("path(");
                        if (p.fill == .evenodd) try w.writeAll("evenodd, ");
                        try str(w, p.d);
                        try w.writeByte(')');
                    },
                    .rect => |r| {
                        // rect(t r b l) computes to inset(t, 100% - r, 100% - b, l).
                        try w.writeAll("inset(");
                        const t: v.LP = if (r.edges[0] == .lp) r.edges[0].lp else v.LP.zero;
                        const l: v.LP = if (r.edges[3] == .lp) r.edges[3].lp else v.LP.zero;
                        const rr: []const v.LP = if (r.edges[1] == .lp) &.{r.edges[1].lp} else &.{.{ .percent = 100 }};
                        const bb: []const v.LP = if (r.edges[2] == .lp) &.{r.edges[2].lp} else &.{.{ .percent = 100 }};
                        try insetStrings(w, .{ t, null, null, l }, .{ &.{}, rr, bb, &.{} });
                        try radii(w, r.radii);
                        try w.writeByte(')');
                    },
                    .xywh => |r| {
                        // xywh(x y w h) computes to inset(y, 100% - x - w, 100% - y - h, x).
                        try w.writeAll("inset(");
                        try insetStrings(w, .{ r.v[1], null, null, r.v[0] }, .{ &.{}, &.{ r.v[0], r.v[2] }, &.{ r.v[1], r.v[3] }, &.{} });
                        try radii(w, r.radii);
                        try w.writeByte(')');
                    },
                }
                if (s.box) |b| {
                    try w.writeByte(' ');
                    try kw(w, b);
                }
            } else if (s.box) |b| try kw(w, b);
        },
    }
}
