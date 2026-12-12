//! The resolved value of each property, written with the value writers of
//! serialize.zig and serialize_values.zig.

const std = @import("std");
const v = @import("../css/values.zig");
const numeric = @import("../css/numeric.zig");
const props = @import("../css/properties.zig");
const Id = props.Id;
const tokenizer = @import("../css/tokenizer.zig");
const ComputedStyle = @import("computed.zig").ComputedStyle;

const W = *std.Io.Writer;
const E = std.Io.Writer.Error;
const Resolved = @import("serialize.zig").Resolved;
const writeNumber = @import("serialize.zig").writeNumber;
const px = @import("serialize.zig").px;
const pct = @import("serialize.zig").pct;
const lp = @import("serialize.zig").lp;
const size = @import("serialize.zig").size;
const kw = @import("serialize.zig").kw;
const col = @import("serialize.zig").col;
const str = @import("serialize.zig").str;
const url = @import("serialize.zig").url;
const list = @import("serialize.zig").list;
const layers = @import("serialize.zig").layers;
const posCompBg = @import("serialize_values.zig").posCompBg;
const boxShadow = @import("serialize_values.zig").boxShadow;
const textShadow = @import("serialize_values.zig").textShadow;
const posComp = @import("serialize_values.zig").posComp;
const position = @import("serialize_values.zig").position;
const image = @import("serialize_values.zig").image;
const bgSize = @import("serialize_values.zig").bgSize;
const autoOrLP = @import("serialize_values.zig").autoOrLP;
const repeat = @import("serialize_values.zig").repeat;
const kwItem = @import("serialize_values.zig").kwItem;
const easing = @import("serialize_values.zig").easing;
const seconds = @import("serialize_values.zig").seconds;
const counters = @import("serialize_values.zig").counters;
const listStyleType = @import("serialize_values.zig").listStyleType;
const contentItems = @import("serialize_values.zig").contentItems;
const alignValue = @import("serialize_values.zig").alignValue;
const trackSize = @import("serialize_values.zig").trackSize;
const trackList = @import("serialize_values.zig").trackList;
const gridLine = @import("serialize_values.zig").gridLine;
const filterFn = @import("serialize_values.zig").filterFn;
const clipPath = @import("serialize_values.zig").clipPath;
const ident = @import("serialize_transform.zig").ident;
const mul = @import("serialize_transform.zig").mul;
const transformFnMatrix = @import("serialize_transform.zig").transformFnMatrix;
const writeMatrix = @import("serialize_transform.zig").writeMatrix;
const transformFnSpecified = @import("serialize_transform.zig").transformFnSpecified;

pub fn writeProp(comptime id: Id, w: W, s: *const ComputedStyle, r: Resolved) E!void {
    const val = s.get(@tagName(id));
    // zlinter-disable-next-line require_exhaustive_enum_switch - the other properties are written by writeBackgroundFontProp()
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
                const idx: usize = if (id == .margin_top or id == .padding_top) 0 else if (id == .margin_right or id == .padding_right) 1 else if (id == .margin_bottom or id == .padding_bottom) 2 else 3;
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
        else => try writeBackgroundFontProp(id, w, s, r),
    }
}

/// writeProp() for shadows, backgrounds, masks and fonts.
fn writeBackgroundFontProp(comptime id: Id, w: W, s: *const ComputedStyle, r: Resolved) E!void {
    const val = s.get(@tagName(id));
    // zlinter-disable-next-line require_exhaustive_enum_switch - the other properties are written by writeTextProp()
    switch (id) {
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
                if (std.mem.findScalar(u8, f, ' ') != null or (f.len > 0 and std.ascii.isDigit(f[0]))) try str(w, f) else try w.writeAll(f);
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
        else => try writeTextProp(id, w, s, r),
    }
}

/// writeProp() for text, lists, counters and alignment.
fn writeTextProp(comptime id: Id, w: W, s: *const ComputedStyle, r: Resolved) E!void {
    const val = s.get(@tagName(id));
    // zlinter-disable-next-line require_exhaustive_enum_switch - the other properties are written by writeGridTransformProp()
    switch (id) {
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
        else => try writeGridTransformProp(id, w, s, r),
    }
}

/// writeProp() for grids, columns and transforms.
fn writeGridTransformProp(comptime id: Id, w: W, s: *const ComputedStyle, r: Resolved) E!void {
    const val = s.get(@tagName(id));
    // zlinter-disable-next-line require_exhaustive_enum_switch - the other properties are written by writeAnimationProp()
    switch (id) {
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
        else => try writeAnimationProp(id, w, s),
    }
}

/// writeProp() for individual transforms, filters, transitions and animations.
fn writeAnimationProp(comptime id: Id, w: W, s: *const ComputedStyle) E!void {
    const val = s.get(@tagName(id));
    // zlinter-disable-next-line require_exhaustive_enum_switch - the other properties are written by writeMiscProp()
    switch (id) {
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
        else => try writeMiscProp(id, w, s),
    }
}

/// writeProp() for the remaining properties.
fn writeMiscProp(comptime id: Id, w: W, s: *const ComputedStyle) E!void {
    const val = s.get(@tagName(id));
    // zlinter-disable-next-line require_exhaustive_enum_switch - properties without a special form are written as keywords
    switch (id) {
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
