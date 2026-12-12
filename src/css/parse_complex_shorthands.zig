//! Shorthands whose parts come in any order or in comma-separated layers:
//! background and mask, font, grid-template and grid, transition, animation.

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("values.zig");
const numeric = @import("numeric.zig");
const Numeric = numeric.Numeric;
const Stream = numeric.Stream;
const parser = @import("parser.zig");
const CV = parser.ComponentValue;
const color = @import("color.zig");
const props = @import("properties.zig");
const Declaration = props.Declaration;
const PE = Allocator.Error;
const pp = @import("parse_props.zig");
const pp_img = @import("parse_images.zig");
const pp_text = @import("parse_text.zig");
const pp_grid = @import("parse_grid.zig");
const pp_fx = @import("parse_effects.zig");
const pp_sh = @import("parse_shorthands.zig");
const Ctx = pp.Ctx;
const keyword = pp.keyword;
const numberNonNeg = pp.numberNonNeg;
const parseColor = pp.parseColor;
const lower = pp.lower;
const isReservedIdent = pp.isReservedIdent;
const parseImage = pp_img.parseImage;
const parsePosition = pp_img.parsePosition;
const pctNum = pp_img.pctNum;
const parseBgSize = pp_img.parseBgSize;
const parseRepeat = pp_img.parseRepeat;
const parseFontFamily = pp_text.parseFontFamily;
const parseFontSize = pp_text.parseFontSize;
const parseFontWeight = pp_text.parseFontWeight;
const parseFontStyle = pp_text.parseFontStyle;
const parseFontStretch = pp_text.parseFontStretch;
const parseLineHeight = pp_text.parseLineHeight;
const parseTrackSize = pp_grid.parseTrackSize;
const parseLineNames = pp_grid.parseLineNames;
const parseTrackList = pp_grid.parseTrackList;
const parseAreas = pp_grid.parseAreas;
const parseEasing = pp_fx.parseEasing;
const put = pp_sh.put;
const putInitial = pp_sh.putInitial;

/// One comma-separated layer of background / mask; null if invalid.
fn parseBgLayer(ctx: Ctx, s: *Stream, mask: bool) PE!?BgLayer {
    var img: ?v.SpecImage = null;
    var pos: ?v.PositionT(v.specified) = null;
    var size: ?v.BgSizeT(v.specified) = null;
    var rep: ?[2]v.RepeatStyle = null;
    var att: ?v.Attachment = null;
    var box1: ?v.BoxEdge = null;
    var box2: ?v.BoxEdge = null;
    var mode: ?v.MaskMode = null;
    var comp: ?v.CompositeOp = null;
    var col: ?color.Spec = null;
    while (true) {
        const p = s.peek() orelse break;
        if (p == .token and p.token == .comma) break;
        if (img == null) {
            if (s.eatIdent("none")) {
                img = .none;
                continue;
            }
            if (try parseImage(ctx, s)) |x| {
                img = x;
                continue;
            }
        }
        if (pos == null) if (parsePosition(ctx, s)) |x| {
            pos = x;
            if (s.eatDelim('/')) size = parseBgSize(ctx, s) orelse return null;
            continue;
        };
        if (rep == null) if (parseRepeat(s)) |x| {
            rep = x;
            continue;
        };
        if (!mask and att == null) if (keyword(v.Attachment, s)) |x| {
            att = x;
            continue;
        };
        if (box1 == null or box2 == null) if (keyword(v.BoxEdge, s)) |x| {
            if (x == .margin_box or (!mask and (x == .fill_box or x == .stroke_box or x == .view_box or x == .no_clip))) return null;
            if (box1 == null) box1 = x else box2 = x;
            continue;
        };
        if (mask) {
            if (mode == null) if (keyword(v.MaskMode, s)) |x| {
                mode = x;
                continue;
            };
            if (comp == null) if (keyword(v.CompositeOp, s)) |x| {
                comp = x;
                continue;
            };
        } else if (col == null) if (parseColor(ctx, s)) |x| {
            col = x;
            continue;
        };
        return null;
    }
    return .{ .img = img, .pos = pos, .size = size, .rep = rep, .att = att, .box1 = box1, .box2 = box2, .mode = mode, .comp = comp, .col = col };
}

const BgLayer = struct {
    img: ?v.SpecImage,
    pos: ?v.PositionT(v.specified),
    size: ?v.BgSizeT(v.specified),
    rep: ?[2]v.RepeatStyle,
    att: ?v.Attachment,
    box1: ?v.BoxEdge,
    box2: ?v.BoxEdge,
    mode: ?v.MaskMode,
    comp: ?v.CompositeOp,
    col: ?color.Spec,
};

pub fn parseBackground(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration), mask: bool) PE!bool {
    const a = ctx.arena;
    var images: std.ArrayList(v.SpecImage) = .empty;
    var pos_x: std.ArrayList(v.PosComponentT(v.specified)) = .empty;
    var pos_y: std.ArrayList(v.PosComponentT(v.specified)) = .empty;
    var positions: std.ArrayList(v.PositionT(v.specified)) = .empty;
    var sizes: std.ArrayList(v.BgSizeT(v.specified)) = .empty;
    var repeats: std.ArrayList([2]v.RepeatStyle) = .empty;
    var origins: std.ArrayList(v.BoxEdge) = .empty;
    var clips: std.ArrayList(v.BoxEdge) = .empty;
    var attachments: std.ArrayList(v.Attachment) = .empty;
    var modes: std.ArrayList(v.MaskMode) = .empty;
    var composites: std.ArrayList(v.CompositeOp) = .empty;
    errdefer images.deinit(a);
    errdefer pos_x.deinit(a);
    errdefer pos_y.deinit(a);
    errdefer positions.deinit(a);
    errdefer sizes.deinit(a);
    errdefer repeats.deinit(a);
    errdefer origins.deinit(a);
    errdefer clips.deinit(a);
    errdefer attachments.deinit(a);
    errdefer modes.deinit(a);
    errdefer composites.deinit(a);
    var bg_color: ?color.Spec = null;
    while (true) {
        const layer = try parseBgLayer(ctx, s, mask) orelse return false;
        const last = !s.eatComma();
        if (layer.col != null and !last) return false;
        if (layer.col) |c| bg_color = c;
        try images.append(a, layer.img orelse .none);
        const ps = layer.pos orelse v.PositionT(v.specified){ .x = .{ .edge = .left, .offset = pctNum(0) }, .y = .{ .edge = .top, .offset = pctNum(0) } };
        try pos_x.append(a, ps.x);
        try pos_y.append(a, ps.y);
        try positions.append(a, ps);
        try sizes.append(a, layer.size orelse .{ .explicit = .{ .auto, .auto } });
        try repeats.append(a, layer.rep orelse .{ .repeat, .repeat });
        try attachments.append(a, layer.att orelse .scroll);
        const default_box: v.BoxEdge = if (mask) .border_box else .padding_box;
        try origins.append(a, layer.box1 orelse default_box);
        try clips.append(a, layer.box2 orelse (layer.box1 orelse .border_box));
        try modes.append(a, layer.mode orelse .match_source);
        try composites.append(a, layer.comp orelse .add);
        if (last) break;
    }
    if (!s.atEnd()) return false;
    if (mask) {
        try put(out, a, .mask_image, images.items);
        try put(out, a, .mask_mode, modes.items);
        try put(out, a, .mask_repeat, repeats.items);
        try put(out, a, .mask_position, positions.items);
        try put(out, a, .mask_clip, clips.items);
        try put(out, a, .mask_origin, origins.items);
        try put(out, a, .mask_size, sizes.items);
        try put(out, a, .mask_composite, composites.items);
    } else {
        try put(out, a, .background_color, bg_color orelse .{ .color = color.CssColor.transparent });
        try put(out, a, .background_image, images.items);
        try put(out, a, .background_position_x, pos_x.items);
        try put(out, a, .background_position_y, pos_y.items);
        try put(out, a, .background_size, sizes.items);
        try put(out, a, .background_repeat, repeats.items);
        try put(out, a, .background_origin, origins.items);
        try put(out, a, .background_clip, clips.items);
        try put(out, a, .background_attachment, attachments.items);
    }
    return true;
}

pub fn parseFont(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    const sys = [_][]const u8{ "caption", "icon", "menu", "message-box", "small-caption", "status-bar" };
    for (sys) |k| if (s.eatIdent(k)) {
        if (!s.atEnd()) return false;
        // System fonts as Edge on Windows reports them: menu, status-bar and
        // small-caption are Segoe UI 12px; caption, icon and message-box
        // fall back to Arial 16px.
        const segoe = std.mem.eql(u8, k, "menu") or std.mem.eql(u8, k, "status-bar") or std.mem.eql(u8, k, "small-caption");
        try put(out, a, .font_family, try a.dupe([]const u8, &.{if (segoe) "Segoe UI" else "Arial"}));
        try put(out, a, .font_size, .{ .length = Numeric.px(if (segoe) 12 else 16) });
        try putInitial(out, a, &.{ .font_weight, .font_style, .font_stretch, .line_height, .font_variant_caps, .font_variant_numeric, .font_variant_ligatures, .font_feature_settings, .font_variation_settings, .font_kerning, .font_optical_sizing, .font_size_adjust });
        return true;
    };
    if (s.ua and s.eatIdent("-webkit-small-control")) {
        if (!s.atEnd()) return false;
        try put(out, a, .font_family, try a.dupe([]const u8, &.{"Arial"}));
        try put(out, a, .font_size, .small_control);
        try putInitial(out, a, &.{ .font_weight, .font_style, .font_stretch, .line_height, .font_variant_caps, .font_variant_numeric, .font_variant_ligatures, .font_feature_settings, .font_variation_settings, .font_kerning, .font_optical_sizing, .font_size_adjust });
        return true;
    }
    var style_: ?v.FontStyle = null;
    var weight: ?v.FontWeight = null;
    var caps: ?v.FontVariantCaps = null;
    var stretch: ?f32 = null;
    var normals: usize = 0;
    var size: ?v.FontSize = null;
    var k: usize = 0;
    while (k < 5) : (k += 1) {
        if (s.eatIdent("normal")) {
            normals += 1;
            continue;
        }
        if (style_ == null) if (parseFontStyle(ctx, s)) |x| {
            style_ = x;
            continue;
        };
        if (weight == null) {
            const m = s.mark();
            if (parseFontWeight(ctx, s)) |x| {
                // A bare number might be a weight; sizes need units.
                weight = x;
                continue;
            }
            s.reset(m);
        }
        if (caps == null) {
            if (s.eatIdent("small-caps")) {
                caps = .small_caps;
                continue;
            }
        }
        if (stretch == null) {
            const m = s.mark();
            if (s.peek()) |p| if (p == .token and p.token == .ident) if (parseFontStretch(ctx, s)) |x| {
                stretch = x;
                continue;
            };
            s.reset(m);
        }
        break;
    }
    size = parseFontSize(ctx, s) orelse return false;
    var lh: ?v.LineHeight = null;
    if (s.eatDelim('/')) lh = parseLineHeight(ctx, s) orelse return false;
    const fam = try parseFontFamily(ctx, s) orelse return false;
    if (!s.atEnd()) return false;
    try put(out, a, .font_style, style_ orelse .{});
    try put(out, a, .font_weight, weight orelse .{ .absolute = 400 });
    try put(out, a, .font_variant_caps, caps orelse .normal);
    try put(out, a, .font_stretch, stretch orelse 100);
    try put(out, a, .font_size, size.?);
    try put(out, a, .line_height, lh orelse .normal);
    try put(out, a, .font_family, fam);
    try putInitial(out, a, &.{ .font_variant_numeric, .font_variant_ligatures, .font_feature_settings, .font_variation_settings, .font_kerning, .font_optical_sizing, .font_size_adjust });
    return true;
}

/// grid-template: none | <rows> / <columns> | [<line-names>? <string> <track-size>? <line-names>?]+ [/ <explicit-track-list>]?
pub fn parseGridTemplate(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    if (s.eatIdent("none")) {
        if (!s.atEnd()) return false;
        try put(out, a, .grid_template_rows, .none);
        try put(out, a, .grid_template_columns, .none);
        try put(out, a, .grid_template_areas, null);
        return true;
    }
    // Find a top-level '/'.
    var slash: ?usize = null;
    for (s.items[s.i..], s.i..) |cv, idx| if (cv.isDelim('/')) {
        slash = idx;
        break;
    };
    const rows_items = s.items[s.i .. slash orelse s.items.len];
    // Areas form: contains strings.
    var has_string = false;
    for (rows_items) |cv| if (cv == .token and cv.token == .string) {
        has_string = true;
    };
    if (has_string) {
        var rs = Stream{ .items = rows_items, .ua = s.ua };
        var strings: std.ArrayList(CV) = .empty;
        var entries: std.ArrayList(v.TrackEntryT(v.specified)) = .empty;
        var pending_names: ?[]const []const u8 = null;
        while (!rs.atEnd()) {
            if (try parseLineNames(ctx, &rs)) |n| {
                if (pending_names) |pn| {
                    // Adjacent name lists merge.
                    pending_names = try std.mem.concat(a, []const u8, &.{ pn, n });
                } else pending_names = n;
                continue;
            }
            const p = rs.peek().?;
            if (!(p == .token and p.token == .string)) return false;
            rs.i += 1;
            try strings.append(a, p);
            if (pending_names) |pn| try entries.append(a, .{ .names = pn });
            pending_names = null;
            const ts = parseTrackSize(ctx, &rs) orelse v.TrackSizeT(v.specified){ .breadth = .auto };
            try entries.append(a, .{ .size = ts });
        }
        if (pending_names) |pn| try entries.append(a, .{ .names = pn });
        var as = Stream{ .items = strings.items };
        const areas = try parseAreas(ctx, &as) orelse return false;
        var cols: v.TrackListT(v.specified) = .none;
        if (slash) |sl| {
            var cs = Stream{ .items = s.items[sl + 1 ..], .ua = s.ua };
            cols = try parseTrackList(ctx, &cs) orelse return false;
            if (cols != .list) return false;
            // No auto-repeat allowed here.
            for (cols.list) |e| if (e == .repeat and e.repeat.count <= 0) return false;
        }
        s.i = s.items.len;
        try put(out, a, .grid_template_rows, .{ .list = entries.items });
        try put(out, a, .grid_template_columns, cols);
        try put(out, a, .grid_template_areas, areas);
        return true;
    }
    const sl = slash orelse return false;
    var rs = Stream{ .items = rows_items, .ua = s.ua };
    const rows = try parseTrackList(ctx, &rs) orelse return false;
    if (!rs.atEnd()) return false;
    var cs = Stream{ .items = s.items[sl + 1 ..], .ua = s.ua };
    const cols = try parseTrackList(ctx, &cs) orelse return false;
    if (!cs.atEnd()) return false;
    s.i = s.items.len;
    try put(out, a, .grid_template_rows, rows);
    try put(out, a, .grid_template_columns, cols);
    try put(out, a, .grid_template_areas, null);
    return true;
}

/// grid: <rows> / [auto-flow && dense?] <auto-columns>? | [auto-flow && dense?] <auto-rows>? / <columns>
pub fn parseGridAutoForm(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    var slash: ?usize = null;
    for (s.items[s.i..], s.i..) |cv, idx| if (cv.isDelim('/')) {
        slash = idx;
        break;
    };
    const sl = slash orelse return false;
    const left = s.items[s.i..sl];
    const right = s.items[sl + 1 ..];
    const hasAutoFlow = struct {
        fn f(items: []const CV) bool {
            for (items) |cv| if (cv.isIdent("auto-flow")) return true;
            return false;
        }
    }.f;
    var flow: v.GridAutoFlow = .{};
    var auto_tracks: []const v.TrackSizeT(v.specified) = &.{};
    const auto_side = if (hasAutoFlow(left)) left else if (hasAutoFlow(right)) right else return false;
    var as = Stream{ .items = auto_side, .ua = s.ua };
    var saw_flow = false;
    var list: std.ArrayList(v.TrackSizeT(v.specified)) = .empty;
    errdefer list.deinit(a);
    while (!as.atEnd()) {
        if (!saw_flow and as.eatIdent("auto-flow")) {
            saw_flow = true;
            continue;
        }
        if (!flow.dense and as.eatIdent("dense")) {
            flow.dense = true;
            continue;
        }
        try list.append(a, parseTrackSize(ctx, &as) orelse return false);
    }
    auto_tracks = list.items;
    if (auto_tracks.len == 0) auto_tracks = try a.dupe(v.TrackSizeT(v.specified), &.{.{ .breadth = .auto }});
    var ts = Stream{ .items = if (auto_side.ptr == left.ptr) right else left, .ua = s.ua };
    const tl = try parseTrackList(ctx, &ts) orelse return false;
    if (!ts.atEnd()) return false;
    s.i = s.items.len;
    if (auto_side.ptr == left.ptr) {
        // auto-flow on the rows side: flow is row, template columns given.
        try put(out, a, .grid_template_rows, .none);
        try put(out, a, .grid_template_columns, tl);
        try put(out, a, .grid_auto_rows, auto_tracks);
        try putInitial(out, a, &.{.grid_auto_columns});
        flow.column = false;
    } else {
        try put(out, a, .grid_template_rows, tl);
        try put(out, a, .grid_template_columns, .none);
        try put(out, a, .grid_auto_columns, auto_tracks);
        try putInitial(out, a, &.{.grid_auto_rows});
        flow.column = true;
    }
    try put(out, a, .grid_template_areas, null);
    try put(out, a, .grid_auto_flow, flow);
    return true;
}

pub fn parseTransition(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    var props_l: std.ArrayList(v.TransitionProperty) = .empty;
    var durs: std.ArrayList(f32) = .empty;
    var easings: std.ArrayList(v.Easing) = .empty;
    var delays: std.ArrayList(f32) = .empty;
    var behaviors: std.ArrayList(v.TransitionBehavior) = .empty;
    errdefer props_l.deinit(a);
    errdefer durs.deinit(a);
    errdefer easings.deinit(a);
    errdefer delays.deinit(a);
    errdefer behaviors.deinit(a);
    var n_layers: usize = 0;
    while (true) {
        var prop: ?v.TransitionProperty = null;
        var dur: ?f32 = null;
        var delay: ?f32 = null;
        var easing: ?v.Easing = null;
        var beh: ?v.TransitionBehavior = null;
        parts: while (true) {
            const p = s.peek() orelse break;
            if (p == .token and p.token == .comma) break;
            if (s.time(a)) |t| {
                if (dur == null) {
                    if (t < 0) return false;
                    dur = @floatCast(t);
                } else if (delay == null) delay = @floatCast(t) else return false;
                continue :parts;
            }
            if (easing == null) if (try parseEasing(ctx, s)) |e| {
                easing = e;
                continue :parts;
            };
            if (beh == null) if (keyword(v.TransitionBehavior, s)) |b| {
                beh = b;
                continue :parts;
            };
            if (prop == null) if (s.ident()) |n| {
                if (std.ascii.eqlIgnoreCase(n, "all")) prop = .all else if (std.ascii.eqlIgnoreCase(n, "none")) prop = .none else prop = .{ .name = try lower(a, n) };
                continue :parts;
            };
            return false;
        }
        n_layers += 1;
        const last = !s.eatComma();
        if (prop != null and prop.? == .none and !(last and n_layers == 1)) return false;
        try props_l.append(a, prop orelse .all);
        try durs.append(a, dur orelse 0);
        try easings.append(a, easing orelse .ease);
        try delays.append(a, delay orelse 0);
        try behaviors.append(a, beh orelse .normal);
        if (last) break;
    }
    if (!s.atEnd()) return false;
    try put(out, a, .transition_property, props_l.items);
    try put(out, a, .transition_duration, durs.items);
    try put(out, a, .transition_timing_function, easings.items);
    try put(out, a, .transition_delay, delays.items);
    try put(out, a, .transition_behavior, behaviors.items);
    return true;
}

pub fn parseAnimation(ctx: Ctx, s: *Stream, out: *std.ArrayList(Declaration)) PE!bool {
    const a = ctx.arena;
    var names: std.ArrayList(?[]const u8) = .empty;
    var durs: std.ArrayList(?f32) = .empty;
    var easings: std.ArrayList(v.Easing) = .empty;
    var delays: std.ArrayList(f32) = .empty;
    var counts: std.ArrayList(v.IterationCount) = .empty;
    var dirs: std.ArrayList(v.AnimationDirection) = .empty;
    var fills: std.ArrayList(v.AnimationFillMode) = .empty;
    var states: std.ArrayList(v.AnimationPlayState) = .empty;
    errdefer names.deinit(a);
    errdefer durs.deinit(a);
    errdefer easings.deinit(a);
    errdefer delays.deinit(a);
    errdefer counts.deinit(a);
    errdefer dirs.deinit(a);
    errdefer fills.deinit(a);
    errdefer states.deinit(a);
    while (true) {
        var name_: ?[]const u8 = null;
        var have_name = false;
        var dur: ?f32 = null;
        var have_dur = false;
        var delay: ?f32 = null;
        var easing: ?v.Easing = null;
        var cnt: ?v.IterationCount = null;
        var dir: ?v.AnimationDirection = null;
        var fill: ?v.AnimationFillMode = null;
        var state: ?v.AnimationPlayState = null;
        parts: while (true) {
            const p = s.peek() orelse break;
            if (p == .token and p.token == .comma) break;
            if (s.time(a)) |t| {
                if (!have_dur) {
                    if (t < 0) return false;
                    dur = @floatCast(t);
                    have_dur = true;
                } else if (delay == null) delay = @floatCast(t) else return false;
                continue :parts;
            }
            if (easing == null) if (try parseEasing(ctx, s)) |e| {
                easing = e;
                continue :parts;
            };
            if (cnt == null) {
                if (s.eatIdent("infinite")) {
                    cnt = .infinite;
                    continue :parts;
                }
                if (numberNonNeg(ctx, s)) |n| {
                    cnt = .{ .count = @floatCast(numeric.evalConstant(n) orelse return false) };
                    continue :parts;
                }
            }
            if (dir == null) if (keyword(v.AnimationDirection, s)) |d| {
                dir = d;
                continue :parts;
            };
            if (fill == null) if (keyword(v.AnimationFillMode, s)) |f| {
                fill = f;
                continue :parts;
            };
            if (state == null) if (keyword(v.AnimationPlayState, s)) |st| {
                state = st;
                continue :parts;
            };
            if (!have_name) {
                if (s.eatIdent("none")) {
                    have_name = true;
                    continue :parts;
                }
                if (s.string()) |str| {
                    name_ = str;
                    have_name = true;
                    continue :parts;
                }
                if (s.ident()) |n| {
                    if (isReservedIdent(n)) return false;
                    name_ = n;
                    have_name = true;
                    continue :parts;
                }
            }
            if (!have_dur and s.eatIdent("auto")) {
                have_dur = true;
                continue :parts;
            }
            return false;
        }
        try names.append(a, name_);
        try durs.append(a, if (have_dur) dur else 0);
        try easings.append(a, easing orelse .ease);
        try delays.append(a, delay orelse 0);
        try counts.append(a, cnt orelse .{ .count = 1 });
        try dirs.append(a, dir orelse .normal);
        try fills.append(a, fill orelse .none);
        try states.append(a, state orelse .running);
        if (!s.eatComma()) break;
    }
    if (!s.atEnd()) return false;
    try put(out, a, .animation_name, names.items);
    try put(out, a, .animation_duration, durs.items);
    try put(out, a, .animation_timing_function, easings.items);
    try put(out, a, .animation_delay, delays.items);
    try put(out, a, .animation_iteration_count, counts.items);
    try put(out, a, .animation_direction, dirs.items);
    try put(out, a, .animation_fill_mode, fills.items);
    try put(out, a, .animation_play_state, states.items);
    return true;
}
