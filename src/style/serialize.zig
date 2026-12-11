//! Serialization of computed values the way Blink's getComputedStyle prints
//! them (resolved values). Values that depend on layout (used margins,
//! transform matrices, origins) take the box geometry from `Resolved`.

const std = @import("std");
const v = @import("../css/values.zig");
const numeric = @import("../css/numeric.zig");
const color = @import("../css/color.zig");
const props = @import("../css/properties.zig");
const Id = props.Id;
const tokenizer = @import("../css/tokenizer.zig");
const ComputedStyle = @import("computed.zig").ComputedStyle;

const W = *std.Io.Writer;
const E = std.Io.Writer.Error;
const C = v.computed;

/// Layout information for resolved values.
pub const Resolved = struct {
    /// The element has a layout box (not display: none / contents, not a
    /// non-atomic inline): margins and paddings are reported as used px.
    has_box: bool = false,
    /// Border-box size (for transforms and origins).
    width: f32 = 0,
    height: f32 = 0,
    /// Used margins and paddings (top, right, bottom, left).
    margin: [4]f32 = .{ 0, 0, 0, 0 },
    padding: [4]f32 = .{ 0, 0, 0, 0 },
    /// The element is a flex or grid item (min-width/height: auto stays auto).
    flex_or_grid_item: bool = false,
    /// The element is rendered at all (for origins without a box).
    rendered: bool = false,
    /// Base URL that relative url()s are written relative to (unused: urls
    /// are printed as resolved).
    grid_columns: ?[]const f32 = null,
    grid_rows: ?[]const f32 = null,
    /// Explicit grid line names (one list per line), for the resolved value.
    grid_column_names: []const []const []const u8 = &.{},
    grid_row_names: []const []const []const u8 = &.{},
};

// ----------------------------------------------------------------------
// Numbers

/// Formats like C's "%g" with 6 significant digits (Blink's number
/// serialization).
pub fn writeNumber(w: W, x_in: f64) E!void {
    var x = x_in;
    if (std.math.isNan(x)) return w.writeAll("NaN");
    if (std.math.isInf(x)) return w.writeAll(if (x > 0) "infinity" else "-infinity");
    if (x == 0) return w.writeAll("0");
    // Round to 6 significant digits.
    const exp = @floor(std.math.log10(@abs(x)));
    const scale = std.math.pow(f64, 10, 5 - exp);
    // (Below about 1e-303 the scale is infinite: as good as 0.)
    if (!std.math.isFinite(scale)) return w.writeAll("0");
    x = @round(x * scale) / scale;
    const exp2 = @floor(std.math.log10(@abs(x)));
    if (exp2 >= 6 or exp2 < -4) {
        // Exponent form: d.ddddde+XX
        const mant = x / std.math.pow(f64, 10, exp2);
        var buf: [32]u8 = undefined;
        var s = std.fmt.bufPrint(&buf, "{d:.5}", .{mant}) catch "0";
        if (std.mem.indexOfScalar(u8, s, '.') != null) {
            while (s[s.len - 1] == '0') s = s[0 .. s.len - 1];
            if (s[s.len - 1] == '.') s = s[0 .. s.len - 1];
        }
        const e: i32 = @intFromFloat(exp2);
        try w.writeAll(s);
        try w.print("e{s}{d:0>2}", .{ if (e < 0) "-" else "+", @abs(e) });
        return;
    }
    var buf: [64]u8 = undefined;
    const decimals: usize = @intCast(@max(0, @as(i64, 5) - @as(i64, @intFromFloat(exp2))));
    var s = switch (@min(decimals, 12)) {
        inline 0...12 => |d| std.fmt.bufPrint(&buf, "{d:." ++ std.fmt.comptimePrint("{d}", .{d}) ++ "}", .{x}) catch "0",
        else => unreachable,
    };
    if (std.mem.indexOfScalar(u8, s, '.') != null) {
        while (s[s.len - 1] == '0') s = s[0 .. s.len - 1];
        if (s[s.len - 1] == '.') s = s[0 .. s.len - 1];
    }
    if (std.mem.eql(u8, s, "-0")) s = "0";
    try w.writeAll(s);
}

/// The effective zoom of the element being serialized: computed lengths
/// are reported unzoomed.
threadlocal var ser_zoom: f32 = 1;

fn px(w: W, x: f32) E!void {
    try writeNumber(w, if (ser_zoom != 1 and ser_zoom > 0) x / ser_zoom else x);
    try w.writeAll("px");
}

fn pct(w: W, x: f32) E!void {
    try writeNumber(w, x);
    try w.writeByte('%');
}

fn lp(w: W, l: v.LP) E!void {
    switch (l) {
        .px => |p| try px(w, p),
        .percent => |p| try pct(w, p),
        .calc => |n| try numeric.writeComputed(w, n.*),
    }
}

fn size(w: W, s: v.ComputedSize) E!void {
    switch (s) {
        .auto => try w.writeAll("auto"),
        .none => try w.writeAll("none"),
        .px => |p| try px(w, p),
        .percent => |p| try pct(w, p),
        .calc => |n| try numeric.writeComputed(w, n.*),
        .min_content => try w.writeAll("min-content"),
        .max_content => try w.writeAll("max-content"),
        .fit_content => try w.writeAll("fit-content"),
        .stretch => try w.writeAll("-webkit-fill-available"),
        .content => try w.writeAll("content"),
        .calc_size_fit_content => try w.writeAll("calc-size(fit-content, 1 * size)"),
    }
}

fn kw(w: W, e: anytype) E!void {
    const name = @tagName(e);
    var start: usize = 0;
    if (name.len > 0 and name[0] == '_') {
        try w.writeByte('-');
        start = 1;
    }
    for (name[start..]) |ch| try w.writeByte(if (ch == '_') '-' else ch);
}

fn col(w: W, c: v.CssColor) E!void {
    try color.write(w, c);
}

fn str(w: W, s: []const u8) E!void {
    try tokenizer.writeString(w, s);
}

fn url(w: W, u: []const u8) E!void {
    try w.writeAll("url(");
    try str(w, u);
    try w.writeByte(')');
}

fn list(w: W, items: anytype, comptime f: anytype) E!void {
    for (items, 0..) |x, i| {
        if (i > 0) try w.writeAll(", ");
        try f(w, x);
    }
}

/// A layer list repeated to `n` layers (background-* longhands are
/// reported per background-image layer).
fn layers(w: W, items: anytype, n: usize, comptime f: anytype) E!void {
    if (items.len == 0) return;
    const count = if (n > 0) n else items.len;
    for (0..count) |i| {
        if (i > 0) try w.writeAll(", ");
        try f(w, items[i % items.len]);
    }
}

/// background-position-x/y: offsets from the right/bottom edge become
/// calc(100% - offset).
fn posCompBg(w: W, p: v.PosComponentT(C)) E!void {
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
        else => try lp(w, p.offset),
    }
}

// ----------------------------------------------------------------------
// Complex values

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

fn boxShadow(w: W, s: v.Shadow) E!void {
    try shadow(w, s, true);
}

fn textShadow(w: W, s: v.Shadow) E!void {
    try shadow(w, s, false);
}

fn posComp(w: W, p: v.PosComponentT(C)) E!void {
    if (p.explicit_edge) {
        try kw(w, p.edge);
        try w.writeByte(' ');
    }
    try lp(w, p.offset);
}

fn isCenter(p: v.PositionT(C)) bool {
    const half = struct {
        fn f(c: v.PosComponentT(C)) bool {
            return (c.edge == .left or c.edge == .top) and c.offset == .percent and c.offset.percent == 50;
        }
    }.f;
    return half(p.x) and half(p.y);
}

fn position(w: W, p: v.PositionT(C)) E!void {
    try posComp(w, p.x);
    try w.writeByte(' ');
    try posComp(w, p.y);
}

fn gradient(w: W, g: *const v.GradientT(C)) E!void {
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

fn image(w: W, img: v.Image) E!void {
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

fn bgSize(w: W, s: v.BgSizeT(C)) E!void {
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

fn autoOrLP(w: W, a: v.AutoOrLP(C)) E!void {
    switch (a) {
        .auto => try w.writeAll("auto"),
        .lp => |l| try lp(w, l),
    }
}

fn repeat(w: W, r: [2]v.RepeatStyle) E!void {
    if (r[0] == .repeat and r[1] == .no_repeat) return w.writeAll("repeat-x");
    if (r[0] == .no_repeat and r[1] == .repeat) return w.writeAll("repeat-y");
    try kw(w, r[0]);
    if (r[1] != r[0]) {
        try w.writeByte(' ');
        try kw(w, r[1]);
    }
}

fn kwItem(w: W, e: anytype) E!void {
    try kw(w, e);
}

fn easing(w: W, e: v.Easing) E!void {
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

fn seconds(w: W, s: f32) E!void {
    try writeNumber(w, s);
    try w.writeByte('s');
}

fn counters(w: W, l: []const v.CounterEntry, reset: bool) E!void {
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

fn listStyleType(w: W, t: v.ListStyleType) E!void {
    switch (t) {
        .keyword => |k| try kw(w, k),
        .string => |s| try str(w, s),
        .custom => |s| try tokenizer.writeIdent(w, s),
    }
}

fn contentItems(w: W, items: []const v.ContentItem) E!void {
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

fn alignValue(w: W, a: v.Align) E!void {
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

fn breadth(w: W, b: v.BreadthT(C)) E!void {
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

fn trackSize(w: W, t: v.TrackSizeT(C)) E!void {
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

fn trackList(w: W, t: v.TrackListT(C)) E!void {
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

fn gridLine(w: W, l: v.GridLine) E!void {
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

fn filterFn(w: W, f: v.FilterFnT(C)) E!void {
    switch (f.op) {
        .url => try url(w, f.url),
        .drop_shadow => {
            try w.writeAll("drop-shadow(");
            if (f.shadow) |s| try textShadow(w, s);
            try w.writeByte(')');
        },
        else => {
            try kw(w, f.op);
            try w.writeByte('(');
            switch (f.op) {
                .blur => try px(w, f.amount),
                .hue_rotate => {
                    try writeNumber(w, f.amount);
                    try w.writeAll("deg");
                },
                else => try writeNumber(w, f.amount),
            }
            try w.writeByte(')');
        },
    }
}

fn shapeRadius(w: W, r: v.ShapeRadiusT(C)) E!void {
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
    var bufs: [4][64]u8 = undefined;
    var strs: [4][]const u8 = undefined;
    for (0..4) |k| {
        var fw: std.Io.Writer = .fixed(&bufs[k]);
        if (direct[k]) |d| {
            lp(&fw, d) catch {};
        } else {
            var pc: f32 = 100;
            var pxv: f32 = 0;
            for (minus[k]) |m| switch (m) {
                .px => |x| pxv -= x,
                .percent => |x| pc -= x,
                .calc => {},
            };
            if (pxv == 0) {
                writeNumber(&fw, pc) catch {};
                fw.writeAll("%") catch {};
            } else if (pc == 0) {
                writeNumber(&fw, pxv) catch {};
                fw.writeAll("px") catch {};
            } else {
                fw.writeAll("calc(") catch {};
                writeNumber(&fw, pc) catch {};
                fw.writeAll(if (pxv < 0) "% - " else "% + ") catch {};
                writeNumber(&fw, @abs(pxv)) catch {};
                fw.writeAll("px)") catch {};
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

fn clipPath(w: W, cp: v.ClipPathT(C)) E!void {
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

// --- Transforms

const Mat = [16]f64; // column-major 4x4

fn ident() Mat {
    var m: Mat = @splat(0);
    m[0] = 1;
    m[5] = 1;
    m[10] = 1;
    m[15] = 1;
    return m;
}

fn mul(a: Mat, b: Mat) Mat {
    var r: Mat = undefined;
    for (0..4) |col_i| for (0..4) |row| {
        var s: f64 = 0;
        for (0..4) |k| s += a[k * 4 + row] * b[col_i * 4 + k];
        r[col_i * 4 + row] = s;
    };
    return r;
}

fn deg2rad(d: f64) f64 {
    return d * std.math.pi / 180;
}

fn rotateAxis(x_in: f64, y_in: f64, z_in: f64, ang: f64) Mat {
    var x = x_in;
    var y = y_in;
    var z = z_in;
    const len = @sqrt(x * x + y * y + z * z);
    if (len == 0) return ident();
    x /= len;
    y /= len;
    z /= len;
    const c = @cos(ang);
    const s = @sin(ang);
    const t = 1 - c;
    var m = ident();
    m[0] = t * x * x + c;
    m[1] = t * x * y + s * z;
    m[2] = t * x * z - s * y;
    m[4] = t * x * y - s * z;
    m[5] = t * y * y + c;
    m[6] = t * y * z + s * x;
    m[8] = t * x * z + s * y;
    m[9] = t * y * z - s * x;
    m[10] = t * z * z + c;
    return m;
}

/// The matrix of a transform function with percentages resolved against a
/// reference box of `bw` x `bh`.
pub fn transformFnMatrix(f: v.TransformFnT(C), bw: f32, bh: f32) Mat {
    var m = ident();
    const n = f.nums;
    switch (f.op) {
        .matrix => {
            m[0] = n[0];
            m[1] = n[1];
            m[4] = n[2];
            m[5] = n[3];
            m[12] = n[4];
            m[13] = n[5];
        },
        .matrix3d => for (0..16) |k| {
            m[k] = n[k];
        },
        .translate, .translate_x, .translate_y, .translate3d, .translate_z => {
            m[12] = if (f.op == .translate_y or f.op == .translate_z) 0 else f.lps[0].resolve(bw);
            m[13] = switch (f.op) {
                .translate, .translate3d => f.lps[1].resolve(bh),
                .translate_y => f.lps[0].resolve(bh),
                else => 0,
            };
            m[14] = if (f.op == .translate3d or f.op == .translate_z) f.lps[2].resolve(0) else 0;
        },
        .scale, .scale_x, .scale_y, .scale_z, .scale3d => {
            m[0] = if (f.op == .scale_y or f.op == .scale_z) 1 else n[0];
            m[5] = switch (f.op) {
                .scale => n[1],
                .scale_y => n[0],
                .scale3d => n[1],
                else => 1,
            };
            m[10] = switch (f.op) {
                .scale_z => n[0],
                .scale3d => n[2],
                else => 1,
            };
        },
        .rotate, .rotate_z => m = rotateAxis(0, 0, 1, deg2rad(n[0])),
        .rotate_x => m = rotateAxis(1, 0, 0, deg2rad(n[0])),
        .rotate_y => m = rotateAxis(0, 1, 0, deg2rad(n[0])),
        .rotate3d => m = rotateAxis(n[0], n[1], n[2], deg2rad(n[3])),
        .skew, .skew_x, .skew_y => {
            const ax: f64 = if (f.op == .skew_y) 0 else n[0];
            const ay: f64 = switch (f.op) {
                .skew => if (f.n_nums > 1) n[1] else 0,
                .skew_y => n[0],
                else => 0,
            };
            m[4] = @tan(deg2rad(ax));
            m[1] = @tan(deg2rad(ay));
        },
        .perspective => if (f.persp) |p| {
            if (p > 0) m[11] = -1.0 / @max(p, 1);
        },
    }
    return m;
}

/// The full transform matrix of a style (individual transform properties
/// then `transform`), without the origin translation.
pub fn transformMatrix(s: *const ComputedStyle, bw: f32, bh: f32) Mat {
    var m = ident();
    if (s.rare.translate) |t| {
        var tm = ident();
        tm[12] = t.x.resolve(bw);
        tm[13] = t.y.resolve(bh);
        tm[14] = t.z;
        m = mul(m, tm);
    }
    if (s.rare.rotate) |r| m = mul(m, rotateAxis(r.axis[0], r.axis[1], r.axis[2], deg2rad(r.angle)));
    if (s.rare.scale) |sc| {
        var sm = ident();
        sm[0] = sc.v[0];
        sm[5] = sc.v[1];
        sm[10] = if (sc.n == 3) sc.v[2] else 1;
        m = mul(m, sm);
    }
    for (s.rare.transform) |f| m = mul(m, transformFnMatrix(f, bw, bh));
    return m;
}

fn is2d(m: Mat) bool {
    return m[2] == 0 and m[3] == 0 and m[6] == 0 and m[7] == 0 and m[8] == 0 and m[9] == 0 and m[10] == 1 and m[11] == 0 and m[14] == 0 and m[15] == 1;
}

fn writeMatrix(w: W, m: Mat) E!void {
    if (is2d(m)) {
        try w.writeAll("matrix(");
        const idx = [_]usize{ 0, 1, 4, 5, 12, 13 };
        for (idx, 0..) |k, i| {
            if (i > 0) try w.writeAll(", ");
            try writeNumber(w, m[k]);
        }
        try w.writeByte(')');
        return;
    }
    try w.writeAll("matrix3d(");
    for (0..16) |k| {
        if (k > 0) try w.writeAll(", ");
        try writeNumber(w, m[k]);
    }
    try w.writeByte(')');
}

fn transformFnSpecified(w: W, f: v.TransformFnT(C)) E!void {
    // Used when the element has no box (no matrix can be computed).
    const name = switch (f.op) {
        .translate_x => "translateX",
        .translate_y => "translateY",
        .translate_z => "translateZ",
        .scale_x => "scaleX",
        .scale_y => "scaleY",
        .scale_z => "scaleZ",
        .rotate_x => "rotateX",
        .rotate_y => "rotateY",
        .rotate_z => "rotateZ",
        .skew_x => "skewX",
        .skew_y => "skewY",
        else => @tagName(f.op),
    };
    try w.writeAll(name);
    try w.writeByte('(');
    switch (f.op) {
        .translate, .translate_x, .translate_y => {
            try lp(w, f.lps[0]);
            if (f.op == .translate and f.n_nums > 1) {
                try w.writeAll(", ");
                try lp(w, f.lps[1]);
            }
        },
        .translate_z => try lp(w, f.lps[2]),
        .translate3d => for (0..3) |k| {
            if (k > 0) try w.writeAll(", ");
            try lp(w, f.lps[k]);
        },
        .rotate, .rotate_x, .rotate_y, .rotate_z, .skew_x, .skew_y => {
            try writeNumber(w, f.nums[0]);
            try w.writeAll("deg");
        },
        .skew => for (0..f.n_nums) |k| {
            if (k > 0) try w.writeAll(", ");
            try writeNumber(w, f.nums[k]);
            try w.writeAll("deg");
        },
        .perspective => if (f.persp) |p| try px(w, p) else try w.writeAll("none"),
        else => for (0..@max(f.n_nums, 1)) |k| {
            if (k > 0) try w.writeAll(", ");
            try writeNumber(w, f.nums[k]);
        },
    }
    try w.writeByte(')');
}

// ----------------------------------------------------------------------

/// Writes the resolved value of property `id`.
pub fn write(w: W, s: *const ComputedStyle, id: Id, r: Resolved) E!void {
    const saved = ser_zoom;
    ser_zoom = s.effective_zoom;
    defer ser_zoom = saved;
    switch (id) {
        inline else => |pid| try writeProp(pid, w, s, r),
    }
}

fn writeProp(comptime id: Id, w: W, s: *const ComputedStyle, r: Resolved) E!void {
    const val = s.get(@tagName(id));
    switch (id) {
        .display => switch (val) {
            .inline_list_item => try w.writeAll("inline list-item"),
            else => try kw(w, val),
        },
        .overflow_clip_margin => {
            // padding-box is the default box and is omitted.
            if (val.box) |b| if (b != .padding_box) {
                try kw(w, b);
                if (val.len != 0) {
                    try w.writeByte(' ');
                    try px(w, val.len);
                }
                return;
            };
            try px(w, val.len);
        },
        .z_index, .column_count => if (val) |x| try w.print("{d}", .{x}) else try w.writeAll("auto"),
        .min_width, .min_height => {
            if (val == .auto and !r.flex_or_grid_item) return w.writeAll("0px");
            try size(w, val);
        },
        .top, .right, .bottom, .left, .width, .height, .max_width, .max_height, .flex_basis => try size(w, val),
        .margin_top, .margin_right, .margin_bottom, .margin_left, .padding_top, .padding_right, .padding_bottom, .padding_left => {
            if (r.has_box and !(val == .px)) {
                const idx: usize = switch (id) {
                    .margin_top, .padding_top => 0,
                    .margin_right, .padding_right => 1,
                    .margin_bottom, .padding_bottom => 2,
                    else => 3,
                };
                const is_margin = id == .margin_top or id == .margin_right or id == .margin_bottom or id == .margin_left;
                return px(w, if (is_margin) r.margin[idx] else r.padding[idx]);
            }
            try size(w, val);
        },
        .aspect_ratio => {
            if (val.auto) try w.writeAll("auto");
            if (val.ratio) |q| {
                if (val.auto) try w.writeByte(' ');
                try writeNumber(w, q[0]);
                try w.writeAll(" / ");
                try writeNumber(w, q[1]);
            }
        },
        .border_top_width, .border_right_width, .border_bottom_width, .border_left_width, .outline_width, .outline_offset, .column_rule_width => try px(w, val),
        .word_spacing => try lp(w, val),
        .letter_spacing => if (val == .px and val.px == 0) try w.writeAll("normal") else try lp(w, val),
        .border_top_left_radius, .border_top_right_radius, .border_bottom_right_radius, .border_bottom_left_radius => {
            try lp(w, val[0]);
            if (!std.meta.eql(val[0], val[1])) {
                try w.writeByte(' ');
                try lp(w, val[1]);
            }
        },
        .border_image_source, .list_style_image => try image(w, val),
        .border_image_slice => {
            var n: usize = 4;
            const eqs = struct {
                fn f(a: v.BorderImageSlice, i: usize, j: usize) bool {
                    return a.v[i] == a.v[j] and a.pct[i] == a.pct[j];
                }
            }.f;
            if (eqs(val, 3, 1)) {
                n = 3;
                if (eqs(val, 2, 0)) {
                    n = 2;
                    if (eqs(val, 1, 0)) n = 1;
                }
            }
            for (0..n) |i| {
                if (i > 0) try w.writeByte(' ');
                try writeNumber(w, val.v[i]);
                if (val.pct[i]) try w.writeByte('%');
            }
            if (val.fill) try w.writeAll(" fill");
        },
        .border_image_width, .border_image_outset => {
            var n: usize = 4;
            if (std.meta.eql(val[3], val[1])) {
                n = 3;
                if (std.meta.eql(val[2], val[0])) {
                    n = 2;
                    if (std.meta.eql(val[1], val[0])) n = 1;
                }
            }
            for (val[0..n], 0..) |x, i| {
                if (i > 0) try w.writeByte(' ');
                switch (x) {
                    .number => |num| try writeNumber(w, num),
                    inline else => |payload| if (@TypeOf(payload) == f32) try px(w, payload) else if (@TypeOf(payload) == v.LP) try lp(w, payload) else try w.writeAll("auto"),
                }
            }
        },
        .border_image_repeat => {
            try kw(w, val[0]);
            if (val[1] != val[0]) {
                try w.writeByte(' ');
                try kw(w, val[1]);
            }
        },
        .border_top_color, .border_right_color, .border_bottom_color, .border_left_color, .outline_color, .column_rule_color, .background_color, .color, .text_decoration_color => try col(w, val),
        .accent_color => if (val) |c| try col(w, c) else try w.writeAll("auto"),
        .caret_color => try col(w, val orelse s.color),
        .box_shadow => if (val.len == 0) try w.writeAll("none") else try list(w, val, boxShadow),
        .text_shadow => if (val.len == 0) try w.writeAll("none") else try list(w, val, textShadow),
        .background_image, .mask_image => try list(w, val, image),
        .background_position_x, .background_position_y => try layers(w, val, s.background_image.len, posCompBg),
        .background_size => try layers(w, val, s.background_image.len, bgSize),
        .mask_size => try layers(w, val, s.rare.mask_image.len, bgSize),
        .background_repeat => try layers(w, val, s.background_image.len, repeat),
        .mask_repeat => try layers(w, val, s.rare.mask_image.len, repeat),
        .background_origin, .background_clip, .background_attachment, .background_blend_mode => try layers(w, val, s.background_image.len, kwItem),
        .mask_clip, .mask_origin, .mask_mode, .mask_composite => try layers(w, val, s.rare.mask_image.len, kwItem),
        .transition_behavior, .animation_direction, .animation_fill_mode, .animation_play_state, .animation_composition => try list(w, val, kwItem),
        .mask_position => try layers(w, val, s.rare.mask_image.len, position),
        .opacity, .flex_grow, .flex_shrink, .zoom, .font_weight => try writeNumber(w, val),
        .font_stretch => try pct(w, val),
        .font_size => try px(w, val),
        .color_scheme => {
            if (val.isNormal()) return w.writeAll("normal");
            var first = true;
            if (val.dark and val.dark_first) {
                try w.writeAll("dark");
                first = false;
            }
            if (val.light) {
                if (!first) try w.writeByte(' ');
                try w.writeAll("light");
                first = false;
            }
            if (val.dark and !val.dark_first) {
                if (!first) try w.writeByte(' ');
                try w.writeAll("dark");
                first = false;
            }
            if (val.only) try w.writeAll(if (first) "only" else " only");
        },
        .font_family => {
            for (val, 0..) |f, i| {
                if (i > 0) try w.writeAll(", ");
                if (std.mem.indexOfScalar(u8, f, ' ') != null or (f.len > 0 and std.ascii.isDigit(f[0]))) try str(w, f) else try w.writeAll(f);
            }
        },
        .font_style => switch (val.kind) {
            .oblique => {
                try w.writeAll("oblique");
                if (val.angle != 14) {
                    try w.writeByte(' ');
                    try writeNumber(w, val.angle);
                    try w.writeAll("deg");
                }
            },
            else => try kw(w, val.kind),
        },
        .line_height => switch (val) {
            .normal => try w.writeAll("normal"),
            .number => |n| try px(w, n * s.font_size),
            .px => |p| try px(w, p),
        },
        .font_variant_numeric => {
            const n = val;
            if (@as(u16, @bitCast(n)) == 0) return w.writeAll("normal");
            var first = true;
            inline for (.{ "lining_nums", "oldstyle_nums", "proportional_nums", "tabular_nums", "diagonal_fractions", "stacked_fractions", "ordinal", "slashed_zero" }) |f| {
                if (@field(n, f)) {
                    if (!first) try w.writeByte(' ');
                    try w.writeAll(comptime numeric.kebab(f));
                    first = false;
                }
            }
        },
        .font_variant_ligatures => {
            if (val.none) return w.writeAll("none");
            var first = true;
            inline for (.{ .{ "common", "common-ligatures" }, .{ "discretionary", "discretionary-ligatures" }, .{ "historical", "historical-ligatures" }, .{ "contextual", "contextual" } }) |f| {
                if (@field(val, f[0])) |on| {
                    if (!first) try w.writeByte(' ');
                    if (!on) try w.writeAll("no-");
                    try w.writeAll(f[1]);
                    first = false;
                }
            }
            if (first) try w.writeAll("normal");
        },
        .font_feature_settings, .font_variation_settings => {
            if (val.len == 0) return w.writeAll("normal");
            for (val, 0..) |f, i| {
                if (i > 0) try w.writeAll(", ");
                try str(w, &f.tag);
                if (id == .font_variation_settings or f.value != 1) {
                    try w.writeByte(' ');
                    try writeNumber(w, f.value);
                }
            }
        },
        .font_size_adjust => if (val) |x| {
            if (x.metric != .ex_height) {
                try w.writeAll(switch (x.metric) {
                    .cap_height => "cap-height ",
                    .ch_width => "ch-width ",
                    .ic_width => "ic-width ",
                    .ic_height => "ic-height ",
                    .ex_height => "",
                });
            }
            if (x.from_font) try w.writeAll("from-font") else try writeNumber(w, x.value);
        } else try w.writeAll("none"),
        .text_indent => {
            try size(w, val.len);
            if (val.each_line) try w.writeAll(" each-line");
            if (val.hanging) try w.writeAll(" hanging");
        },
        .tab_size => switch (val) {
            .number => |n| try writeNumber(w, n),
            .length => |l| try px(w, l),
        },
        .hyphenate_character => if (val) |c| try str(w, c) else try w.writeAll("auto"),
        .vertical_align => switch (val) {
            .px => |p| try px(w, p),
            .percent => |p| try pct(w, p),
            .calc => |n| try numeric.writeComputed(w, n.*),
            .baseline_middle => try w.writeAll("-webkit-baseline-middle"),
            else => try kw(w, val),
        },
        .text_decoration_line => {
            if (!val.any() and !val.blink and !val.spelling_error and !val.grammar_error) return w.writeAll("none");
            var first = true;
            inline for (.{ "underline", "overline", "line_through", "blink", "spelling_error", "grammar_error" }) |f| {
                if (@field(val, f)) {
                    if (!first) try w.writeByte(' ');
                    try w.writeAll(comptime numeric.kebab(f));
                    first = false;
                }
            }
        },
        .text_decoration_thickness => switch (val) {
            .auto => try w.writeAll("auto"),
            .from_font => try w.writeAll("from-font"),
            .lp => |l| try lp(w, l),
        },
        .text_underline_offset => try autoOrLP(w, val),
        .text_underline_position => {
            if (!val.from_font and !val.under and !val.left and !val.right) return w.writeAll("auto");
            var first = true;
            inline for (.{ "from_font", "under", "left", "right" }) |f| {
                if (@field(val, f)) {
                    if (!first) try w.writeByte(' ');
                    try w.writeAll(comptime numeric.kebab(f));
                    first = false;
                }
            }
        },
        .text_rendering => try w.writeAll(switch (val) {
            .auto => "auto",
            .optimizespeed => "optimizespeed",
            .optimizelegibility => "optimizelegibility",
            .geometricprecision => "geometricprecision",
        }),
        .text_box_edge => {
            if (val.auto) return w.writeAll("auto");
            try kw(w, val.over);
            if (val.under) |u| {
                try w.writeByte(' ');
                try kw(w, u);
            }
        },
        .quotes => switch (val) {
            .auto => try w.writeAll("auto"),
            .none => try w.writeAll("none"),
            .pairs => |p| for (p, 0..) |pair, i| {
                if (i > 0) try w.writeByte(' ');
                try str(w, pair[0]);
                try w.writeByte(' ');
                try str(w, pair[1]);
            },
        },
        .content => switch (val) {
            .normal => try w.writeAll("normal"),
            .none => try w.writeAll("none"),
            .list => |l| {
                try contentItems(w, l.items);
                if (l.alt.len > 0) {
                    try w.writeAll(" / ");
                    try contentItems(w, l.alt);
                }
            },
        },
        .list_style_type => try listStyleType(w, val),
        .counter_reset => try counters(w, val, true),
        .counter_increment, .counter_set => try counters(w, val, false),
        .order => try w.print("{d}", .{val}),
        .justify_content, .align_content, .align_items, .align_self, .justify_items, .justify_self => try alignValue(w, val),
        .row_gap, .column_gap => if (val) |l| try lp(w, l) else try w.writeAll("normal"),
        .grid_template_columns, .grid_template_rows => {
            const resolved = if (id == .grid_template_columns) r.grid_columns else r.grid_rows;
            const names = if (id == .grid_template_columns) r.grid_column_names else r.grid_row_names;
            if (resolved) |tracks| {
                if (tracks.len == 0) return w.writeAll("none");
                const writeLineNames = struct {
                    fn f(wr: anytype, ns: []const []const []const u8, i: usize, first: bool) !void {
                        if (i >= ns.len or ns[i].len == 0) return;
                        if (!first) try wr.writeByte(' ');
                        try wr.writeByte('[');
                        for (ns[i], 0..) |n, k| {
                            if (k > 0) try wr.writeByte(' ');
                            try wr.writeAll(n);
                        }
                        try wr.writeByte(']');
                    }
                }.f;
                try writeLineNames(w, names, 0, true);
                for (tracks, 0..) |t, i| {
                    if (i > 0 or (names.len > 0 and names[0].len > 0)) try w.writeByte(' ');
                    try px(w, t);
                    try writeLineNames(w, names, i + 1, false);
                }
                return;
            }
            try trackList(w, val);
        },
        .grid_template_areas => if (val) |areas| {
            for (areas.rows, 0..) |row, i| {
                if (i > 0) try w.writeByte(' ');
                try str(w, row);
            }
        } else try w.writeAll("none"),
        .grid_auto_columns, .grid_auto_rows => for (val, 0..) |t, i| {
            if (i > 0) try w.writeByte(' ');
            try trackSize(w, t);
        },
        .grid_auto_flow => {
            if (val.column) {
                try w.writeAll(if (val.dense) "column dense" else "column");
            } else try w.writeAll(if (val.dense) "dense" else "row");
        },
        .grid_row_start, .grid_row_end, .grid_column_start, .grid_column_end => try gridLine(w, val),
        .column_width => if (val) |x| try px(w, x) else try w.writeAll("auto"),
        .border_spacing => {
            try px(w, val[0]);
            if (val[0] != val[1]) {
                try w.writeByte(' ');
                try px(w, val[1]);
            }
        },
        .object_position => try position(w, val),
        .transform => {
            if (val.len == 0) return w.writeAll("none");
            if (!r.rendered) {
                for (val, 0..) |f, i| {
                    if (i > 0) try w.writeByte(' ');
                    try transformFnSpecified(w, f);
                }
                return;
            }
            var m = ident();
            for (val) |f| m = mul(m, transformFnMatrix(f, r.width, r.height));
            try writeMatrix(w, m);
        },
        .transform_origin => {
            if (r.rendered) {
                try px(w, val.x.resolve(r.width));
                try w.writeByte(' ');
                try px(w, val.y.resolve(r.height));
            } else {
                try lp(w, val.x);
                try w.writeByte(' ');
                try lp(w, val.y);
            }
            if (val.z != 0) {
                try w.writeByte(' ');
                try px(w, val.z);
            }
        },
        .perspective_origin => {
            if (r.rendered) {
                try px(w, val[0].offset.resolve(r.width));
                try w.writeByte(' ');
                try px(w, val[1].offset.resolve(r.height));
            } else {
                try posComp(w, val[0]);
                try w.writeByte(' ');
                try posComp(w, val[1]);
            }
        },
        .translate => if (val) |t| {
            try lp(w, t.x);
            if (t.n >= 2 or !t.y.isZero() or t.z != 0) {
                try w.writeByte(' ');
                try lp(w, t.y);
            }
            if (t.z != 0) {
                try w.writeByte(' ');
                try px(w, t.z);
            }
        } else try w.writeAll("none"),
        .rotate => if (val) |rot| {
            switch (rot.axis_kw) {
                .none, .z => {},
                .x => try w.writeAll("x "),
                .y => try w.writeAll("y "),
                .vector => {
                    for (rot.axis) |a| {
                        try writeNumber(w, a);
                        try w.writeByte(' ');
                    }
                },
            }
            if (rot.axis_kw == .z) try w.writeAll("z ");
            try writeNumber(w, rot.angle);
            try w.writeAll("deg");
        } else try w.writeAll("none"),
        .scale => if (val) |sc| {
            try writeNumber(w, sc.v[0]);
            if (sc.n >= 2 and (sc.v[1] != sc.v[0] or sc.n == 3)) {
                try w.writeByte(' ');
                try writeNumber(w, sc.v[1]);
            }
            if (sc.n == 3 and sc.v[2] != 1) {
                try w.writeByte(' ');
                try writeNumber(w, sc.v[2]);
            }
        } else try w.writeAll("none"),
        .perspective => if (val) |p| try px(w, p) else try w.writeAll("none"),
        .filter, .backdrop_filter => {
            if (val.len == 0) return w.writeAll("none");
            for (val, 0..) |f, i| {
                if (i > 0) try w.writeByte(' ');
                try filterFn(w, f);
            }
        },
        .clip_path => try clipPath(w, val),
        .transition_property => for (val, 0..) |p, i| {
            if (i > 0) try w.writeAll(", ");
            switch (p) {
                .all => try w.writeAll("all"),
                .none => try w.writeAll("none"),
                .name => |n| try tokenizer.writeIdent(w, n),
            }
        },
        .transition_duration, .transition_delay, .animation_delay => try list(w, val, seconds),
        .animation_duration => for (val, 0..) |d, i| {
            if (i > 0) try w.writeAll(", ");
            if (d) |x| try seconds(w, x) else try w.writeAll("0s");
        },
        .transition_timing_function, .animation_timing_function => try list(w, val, easing),
        .animation_name => for (val, 0..) |n, i| {
            if (i > 0) try w.writeAll(", ");
            if (n) |x| try tokenizer.writeIdent(w, x) else try w.writeAll("none");
        },
        .animation_iteration_count => for (val, 0..) |c, i| {
            if (i > 0) try w.writeAll(", ");
            switch (c) {
                .infinite => try w.writeAll("infinite"),
                .count => |n| try writeNumber(w, n),
            }
        },
        .cursor => {
            for (val.images) |img| {
                try url(w, img.url);
                if (img.hotspot) |h| {
                    try w.writeByte(' ');
                    try writeNumber(w, h[0]);
                    try w.writeByte(' ');
                    try writeNumber(w, h[1]);
                }
                try w.writeAll(", ");
            }
            try kw(w, val.keyword);
        },
        .scrollbar_color => if (val) |pair| {
            try col(w, pair[0]);
            try w.writeByte(' ');
            try col(w, pair[1]);
        } else try w.writeAll("auto"),
        .scrollbar_gutter => try w.writeAll(switch (val) {
            .auto => "auto",
            .stable => "stable",
            .stable_both_edges => "stable both-edges",
        }),
        .container_name, .will_change => {
            if (val.len == 0) return w.writeAll(if (id == .will_change) "auto" else "none");
            for (val, 0..) |n, i| {
                if (i > 0) try w.writeAll(if (id == .will_change) ", " else " ");
                try tokenizer.writeIdent(w, n);
            }
        },
        .contain => {
            if (val.isNone()) return w.writeAll("none");
            if (val.size and val.layout and val.style and val.paint) return w.writeAll("strict");
            if (!val.size and !val.inline_size and val.layout and val.style and val.paint) return w.writeAll("content");
            var first = true;
            inline for (.{ "size", "inline_size", "layout", "style", "paint" }) |f| {
                if (@field(val, f)) {
                    if (!first) try w.writeByte(' ');
                    try w.writeAll(comptime numeric.kebab(f));
                    first = false;
                }
            }
        },
        .contain_intrinsic_width, .contain_intrinsic_height => switch (val) {
            .none => try w.writeAll("none"),
            .length => |l| try px(w, l),
            .auto_length => |l| {
                try w.writeAll("auto ");
                try px(w, l);
            },
            .auto_none => try w.writeAll("auto none"),
        },
        .appearance => try kw(w, val),
        .text_align => switch (val) {
            ._internal_center => try w.writeAll("center"),
            else => try kw(w, val),
        },
        else => {
            switch (@typeInfo(@TypeOf(val))) {
                .@"enum" => try kw(w, val),
                else => try w.writeAll("?"),
            }
        },
    }
}

test "number format" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeNumber(&w, 13.33333333);
    try w.writeByte(' ');
    try writeNumber(&w, 0.1234567);
    try w.writeByte(' ');
    try writeNumber(&w, 123456.7);
    try w.writeByte(' ');
    try writeNumber(&w, 1e7);
    try w.writeByte(' ');
    try writeNumber(&w, 0.707107);
    try std.testing.expectEqualStrings("13.3333 0.123457 123457 1e+07 0.707107", w.buffered());
}
