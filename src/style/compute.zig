//! Computing values: specified values (as parsed) to computed values, for
//! every property. Most properties are converted generically by type
//! (lengths resolved to px, colors resolved, lists mapped); the rest have
//! property-specific rules below.

const std = @import("std");
const Allocator = std.mem.Allocator;
const v = @import("../css/values.zig");
const numeric = @import("../css/numeric.zig");
const Numeric = numeric.Numeric;
const color = @import("../css/color.zig");
const props = @import("../css/properties.zig");
const Id = props.Id;
const computed_mod = @import("computed.zig");
const ComputedStyle = computed_mod.ComputedStyle;
const text_mod = @import("../text.zig");

pub const Cx = struct {
    arena: Allocator,
    /// The style being computed (font-size and color are computed first).
    style: *ComputedStyle,
    parent: *const ComputedStyle,
    is_root: bool,
    root_font_size: f32,
    root_line_height: f32,
    /// The root element's style (root-relative font units); null while
    /// computing the root itself (they then use the initial font).
    root_style: ?*const ComputedStyle = null,
    viewport_w: f32,
    viewport_h: f32,
    text: ?text_mod.TextBackend = null,
    settings: computed_mod.FontSettings = .{},
    /// Container query size for cq* units (falls back to the small viewport).
    container_w: ?f32 = null,
    container_h: ?f32 = null,
    /// True while computing font-size: em/ex/ch refer to the parent's font.
    for_font_size: bool = false,
    /// Effective zoom applied to absolute lengths.
    zoom: f32 = 1,
    /// Set when a cq* unit was resolved (the style depends on container
    /// sizes).
    cq_used: ?*bool = null,

    fn fontSize(cx: *const Cx) f32 {
        return if (cx.for_font_size) cx.parent.font_size else cx.style.font_size;
    }

    fn fontStyle(cx: *const Cx) *const ComputedStyle {
        return if (cx.for_font_size) cx.parent else cx.style;
    }

    pub fn resolver(cx: *const Cx) numeric.Resolver {
        return .{ .ctx = cx, .lengthUnit = lengthUnitCb, .zoom = cx.zoom };
    }

    fn lengthUnitCb(ptr: *const anyopaque, unit: numeric.Unit) f64 {
        const cx: *const Cx = @ptrCast(@alignCast(ptr));
        return cx.unitPx(unit);
    }

    /// Size of one unit in px.
    fn unitPx(cx: *const Cx, unit: numeric.Unit) f64 {
        const fs = cx.fontSize();
        // zlinter-disable-next-line require_exhaustive_enum_switch - the remaining units (absolute lengths, angles, times, ...) all scale by their canonical factor
        return switch (unit) {
            .em, .qem => fs,
            .rem => cx.root_font_size,
            .ex => cx.fontMetric(.x_height, false),
            .rex => cx.fontMetric(.x_height, true),
            .ch => cx.fontMetric(.zero, false),
            .rch => cx.fontMetric(.zero, true),
            .cap => cx.fontMetric(.cap, false),
            .rcap => cx.fontMetric(.cap, true),
            .ic => cx.fontMetric(.ic, false),
            .ric => cx.fontMetric(.ic, true),
            .lh => cx.lineHeightPx(),
            .rlh => cx.root_line_height,
            .vw, .vi => cx.viewport_w / 100,
            .vh, .vb => cx.viewport_h / 100,
            .vmin => @min(cx.viewport_w, cx.viewport_h) / 100,
            .vmax => @max(cx.viewport_w, cx.viewport_h) / 100,
            .cqw, .cqi => cx.cqUnitPx(.size_w),
            .cqh, .cqb => cx.cqUnitPx(.size_h),
            .cqmin => cx.cqUnitPx(.min),
            .cqmax => cx.cqUnitPx(.max),
            else => (unit.canonicalFactor() orelse 1) * (if (unit.category() == .length) cx.zoom else 1),
        };
    }

    const CqSize = enum { size_w, size_h, min, max };

    fn cqUnitPx(cx: *const Cx, which: CqSize) f64 {
        if (cx.cq_used) |p| p.* = true;
        const w = cx.container_w orelse cx.viewport_w;
        const h = cx.container_h orelse cx.viewport_h;
        return switch (which) {
            .size_w => w / 100,
            .size_h => h / 100,
            .min => @min(w, h) / 100,
            .max => @max(w, h) / 100,
        };
    }

    const Metric = enum { x_height, zero, cap, ic };

    fn fontMetric(cx: *const Cx, which: Metric, root: bool) f64 {
        const st = if (root) (cx.root_style orelse cx.parent) else cx.fontStyle();
        const size: f64 = if (root) cx.root_font_size else cx.fontSize();
        const tb = cx.text orelse return switch (which) {
            .x_height, .zero => size / 2,
            .cap => size * 0.7,
            .ic => size,
        };
        const id = tb.resolveFont(.{ .families = st.font_family, .weight = st.fontWeight(), .italic = st.isItalic() });
        const m = tb.metrics(id, @floatCast(size));
        return switch (which) {
            .x_height => m.x_height,
            .zero => m.zero_width,
            .cap => if (m.cap_height > 0) m.cap_height else m.ascent * 0.7,
            .ic => icAdvance(tb, st, @floatCast(size)),
        };
    }

    /// The advance of U+6C34 (水) in the font or its fallback (1em if none).
    fn icAdvance(tb: text_mod.TextBackend, st: *const ComputedStyle, size: f32) f64 {
        const id = tb.resolveFont(.{ .families = st.font_family, .weight = st.fontWeight(), .italic = st.isItalic() });
        var adv: [1]f32 = .{0};
        tb.shape(id, size, &.{0x6C34}, &adv, null);
        return if (adv[0] > 0) adv[0] else size;
    }

    fn lineHeightPx(cx: *const Cx) f64 {
        const st = cx.fontStyle();
        return switch (st.line_height) {
            .normal => blk: {
                const tb = cx.text orelse break :blk cx.fontSize() * 1.15;
                const id = tb.resolveFont(.{ .families = st.font_family, .weight = st.fontWeight(), .italic = st.isItalic() });
                const m = tb.metrics(id, cx.fontSize());
                break :blk @round(m.ascent) + @round(m.descent) + @round(m.line_gap);
            },
            .number => |n| n * cx.fontSize(),
            .px => |p| p,
        };
    }

    fn evalLength(cx: *const Cx, n: Numeric) f32 {
        const r = numeric.evalNumber(n, cx.resolver()) orelse return 0;
        return @floatCast(r);
    }

    fn toLP(cx: *const Cx, n: Numeric) Allocator.Error!v.LP {
        switch (n) {
            .dim => |d| {
                if (d.unit == .percent) return .{ .percent = @floatCast(d.value) };
                if (d.unit == .number) return .{ .px = @floatCast(d.value) };
                return .{ .px = @floatCast(d.value * cx.unitPx(d.unit)) };
            },
            .calc => |c| {
                const node = try numeric.computeNode(cx.arena, c.*, cx.resolver());
                switch (node) {
                    .leaf => |d| return if (d.unit == .percent) .{ .percent = @floatCast(d.value) } else .{ .px = @floatCast(d.value) },
                    .op => {
                        // A linear sum without percentages (or only percentages) simplifies.
                        if (numeric.evalNode(node, null, null)) |l| {
                            if (!l.has_pct) return .{ .px = @floatCast(l.value) };
                            if (!l.has_value) return .{ .percent = @floatCast(l.pct) };
                        }
                        const p = try cx.arena.create(numeric.Node);
                        p.* = node;
                        return .{ .calc = p };
                    },
                }
            },
        }
    }

    pub fn currentColor(cx: *const Cx) v.CssColor {
        return cx.style.color;
    }
};

/// Converts a specified value to the computed type generically.
pub fn convert(comptime To: type, cx: *Cx, from: anytype) Allocator.Error!To {
    const From = @TypeOf(from);
    if (From == To) return from;
    if (From == Numeric) {
        if (To == f32) return cx.evalLength(from);
        if (To == v.LP) return cx.toLP(from);
        if (To == v.ComputedSize) return v.ComputedSize.fromLP(try cx.toLP(from));
        @compileError("convert Numeric to " ++ @typeName(To));
    }
    if (From == color.Spec) {
        if (To == v.CssColor) return from.resolve(cx.currentColor(), cx.style.dark);
        @compileError("convert color to " ++ @typeName(To));
    }
    switch (@typeInfo(To)) {
        .optional => |o| {
            if (@typeInfo(From) != .optional) return try convert(o.child, cx, from);
            if (from) |x| return try convert(o.child, cx, x);
            return null;
        },
        .pointer => |p| {
            if (p.size == .slice) {
                const out = try cx.arena.alloc(p.child, from.len);
                for (from, 0..) |x, i| out[i] = try convert(p.child, cx, x);
                return out;
            }
            const out = try cx.arena.create(p.child);
            out.* = try convert(p.child, cx, from.*);
            return out;
        },
        .array => |arr| {
            // zlinter-disable-next-line no_undefined - every element is assigned by the loop below
            var out: To = undefined;
            for (0..arr.len) |i| out[i] = try convert(arr.child, cx, from[i]);
            return out;
        },
        .@"struct" => |st| {
            // zlinter-disable-next-line no_undefined - every field is assigned by the inline loop below
            var out: To = undefined;
            inline for (st.fields) |f| {
                @field(out, f.name) = try convert(f.type, cx, @field(from, f.name));
            }
            return out;
        },
        .@"union" => |u| {
            const tag = std.meta.activeTag(from);
            inline for (u.fields) |f| {
                if (std.mem.eql(u8, f.name, @tagName(tag))) {
                    if (f.type == void) return @unionInit(To, f.name, {});
                    return @unionInit(To, f.name, try convert(f.type, cx, @field(from, f.name)));
                }
            }
            unreachable;
        },
        else => @compileError("convert " ++ @typeName(From) ++ " to " ++ @typeName(To)),
    }
}

fn computeSize(cx: *Cx, s: v.Size) Allocator.Error!v.ComputedSize {
    return switch (s) {
        .auto => .auto,
        .none => .none,
        .lp => |n| v.ComputedSize.fromLP(try cx.toLP(n)),
        .min_content => .min_content,
        .max_content => .max_content,
        .fit_content => .fit_content,
        .stretch => .stretch,
        .content => .content,
        .calc_size_fit_content => .calc_size_fit_content,
    };
}

/// Blink snaps border, outline and column-rule widths to whole device
/// pixels (minimum 1px for non-zero widths).
pub fn snapWidth(w: f32) f32 {
    if (w <= 0) return 0;
    if (w < 1) return 1;
    return @floor(w);
}

/// Computes one property from its specified value.
pub fn computeValue(comptime id: Id, cx: *Cx, spec: props.Spec(id)) Allocator.Error!computed_mod.Computed(id) {
    const s = cx.style;
    // zlinter-disable-next-line require_exhaustive_enum_switch - most properties compute by the generic convert in the else prong
    switch (id) {
        .top, .right, .bottom, .left, .width, .height, .min_width, .min_height, .max_width, .max_height, .margin_top, .margin_right, .margin_bottom, .margin_left, .padding_top, .padding_right, .padding_bottom, .padding_left, .flex_basis => return computeSize(cx, spec),
        .border_top_width, .border_right_width, .border_bottom_width, .border_left_width, .outline_width, .column_rule_width => return snapWidth(cx.evalLength(spec)),
        .outline_offset => return @trunc(cx.evalLength(spec)),
        .opacity => return std.math.clamp(cx.evalLength(spec), 0, 1),
        .flex_grow, .flex_shrink => return @max(0, cx.evalLength(spec)),
        .font_weight => return switch (spec) {
            .absolute => |w| w,
            .bolder => if (cx.parent.font_weight < 350) 400 else if (cx.parent.font_weight < 550) 700 else 900,
            .lighter => if (cx.parent.font_weight < 100) cx.parent.font_weight else if (cx.parent.font_weight < 550) 100 else if (cx.parent.font_weight < 750) 400 else 700,
        },
        .line_height => return switch (spec) {
            .normal => .normal,
            .number => |n| .{ .number = cx.evalLength(n) },
            .length => |l| .{ .px = (try cx.toLP(l)).resolve(s.font_size) },
        },
        .letter_spacing, .word_spacing => {
            const n = spec orelse return v.LP.zero;
            // Percentages stay percentages (of 1em for letter-spacing, of the
            // space's advance for word-spacing).
            return try cx.toLP(n);
        },
        .text_indent => return .{ .len = v.ComputedSize.fromLP(try cx.toLP(spec.len)), .hanging = spec.hanging, .each_line = spec.each_line },
        .tab_size => {
            if (spec.category() == .number) return .{ .number = cx.evalLength(spec) };
            return .{ .length = cx.evalLength(spec) };
        },
        .vertical_align => return switch (spec) {
            .baseline => .baseline,
            .sub => .sub,
            .super => .super,
            .top => .top,
            .text_top => .text_top,
            .middle => .middle,
            .baseline_middle => .baseline_middle,
            .bottom => .bottom,
            .text_bottom => .text_bottom,
            .length => |l| switch (try cx.toLP(l)) {
                .px => |p| .{ .px = p },
                .percent => |p| .{ .percent = p },
                .calc => |c| .{ .calc = c },
            },
        },
        .border_spacing => return .{ cx.evalLength(spec[0]), cx.evalLength(spec[1]) },
        .overflow_clip_margin => return .{ .box = spec.box, .len = cx.evalLength(spec.len) },
        .column_width => return if (spec) |n| cx.evalLength(n) else null,
        .perspective => return if (spec) |n| cx.evalLength(n) else null,
        .zoom => return spec,
        .z_index, .column_count => return spec,
        .font_size_adjust => {
            var fa = spec orelse return null;
            // from-font: the primary font's metric ratio.
            if (fa.from_font) if (cx.text) |tb| {
                const st = cx.style;
                const fid = tb.resolveFont(.{ .families = st.font_family, .weight = st.fontWeight(), .italic = st.isItalic() });
                const m = tb.metrics(fid, 100);
                fa.value = switch (fa.metric) {
                    .ex_height => m.x_height,
                    .cap_height => m.cap_height,
                    .ch_width => m.zero_width,
                    .ic_width, .ic_height => 100,
                } / 100;
                fa.from_font = false;
            };
            return fa;
        },
        else => return convert(computed_mod.Computed(id), cx, spec),
    }
}

// ----------------------------------------------------------------------
// Font size

/// Chrome's font size table for keyword sizes (strict mode), indexed by the
/// default size in px (9..16) and keyword (xx-small .. xxx-large).
const font_size_table = [8][8]u8{
    .{ 9, 9, 9, 9, 11, 14, 18, 27 },
    .{ 9, 9, 9, 10, 12, 15, 20, 30 },
    .{ 9, 9, 10, 11, 13, 17, 22, 33 },
    .{ 9, 9, 10, 12, 14, 18, 24, 36 },
    .{ 9, 10, 12, 13, 14, 19, 26, 39 },
    .{ 9, 10, 12, 14, 15, 20, 28, 42 },
    .{ 9, 10, 13, 15, 16, 22, 30, 45 },
    .{ 9, 10, 13, 16, 18, 24, 32, 48 },
};

fn keywordFontSize(keyword: u8, monospace: bool, settings: computed_mod.FontSettings) f32 {
    const base = if (monospace) settings.default_fixed_size else settings.default_size;
    const row = @as(usize, @intFromFloat(base));
    if (row >= 9 and row <= 16 and keyword >= 1 and keyword <= 8) {
        return @floatFromInt(font_size_table[row - 9][keyword - 1]);
    }
    const factors = [_]f32{ 0.6, 0.75, 0.889, 1.0, 1.2, 1.5, 2.0, 3.0 };
    return base * factors[keyword - 1];
}

pub const FontSizeDecl = union(enum) { none, inherit, initial, value: v.FontSize };

/// Computes font-size (needs font-family already computed).
pub fn computeFontSize(cx: *Cx, decl: FontSizeDecl) void {
    computeFontSizeOf(cx, decl);
    // (Huge ems, or a keyword's factor of 0 times one, make inf and NaN:
    // sizes are kept to what fonts can be.)
    const s = cx.style;
    if (!(s.font_size >= 0)) s.font_size = 0;
    if (s.font_size > 1e6) s.font_size = 1e6;
    if (!std.math.isFinite(s.font_size_factor)) {
        s.font_size_keyword = 0;
        s.font_size_factor = 1;
    }
}

fn computeFontSizeOf(cx: *Cx, decl: FontSizeDecl) void {
    const s = cx.style;
    const parent = cx.parent;
    const mono = s.isMonospace();
    const settings = cx.settings;
    if (cx.is_root and decl == .none) {
        s.font_size_keyword = 4;
        s.font_size = keywordFontSize(4, mono, settings) * cx.zoom;
        return;
    }
    switch (decl) {
        .value => |fs| {
            s.font_size_keyword = 0;
            s.font_size_factor = 1;
            switch (fs) {
                .keyword => |k| {
                    s.font_size_keyword = k;
                    s.font_size = keywordFontSize(k, mono, settings) * cx.zoom;
                },
                .length => |l| {
                    cx.for_font_size = true;
                    defer cx.for_font_size = false;
                    const lp = cx.toLP(l) catch v.LP.zero;
                    s.font_size = @max(0, lp.resolve(parent.font_size));
                    // A size relative (em / %) to a keyword-derived parent size stays
                    // keyword-derived, so it follows the generic family (monospace).
                    if (l == .dim and (l.dim.unit == .em or l.dim.unit == .percent) and parent.font_size_keyword != 0) {
                        const mult: f32 = @floatCast(if (l.dim.unit == .percent) l.dim.value / 100 else l.dim.value);
                        s.font_size_keyword = parent.font_size_keyword;
                        s.font_size_factor = parent.font_size_factor * mult;
                        s.font_size = keywordFontSize(s.font_size_keyword, mono, settings) * s.font_size_factor * cx.zoom;
                    }
                },
                // Blink computes these in double precision.
                .smaller, .larger => {
                    const m: f64 = if (fs == .smaller) 1.0 / 1.2 else 1.2;
                    s.font_size = @floatCast(@as(f64, parent.font_size) * m);
                    // Relative to a keyword-derived size: stays keyword-derived.
                    if (parent.font_size_keyword != 0) {
                        s.font_size_keyword = parent.font_size_keyword;
                        s.font_size_factor = parent.font_size_factor * @as(f32, @floatCast(m));
                    }
                },
                .small_control => s.font_size = 13.333333,
                .math => s.font_size = parent.font_size,
            }
            return;
        },
        .initial => {
            s.font_size_keyword = 4;
            s.font_size_factor = 1;
            s.font_size = keywordFontSize(4, mono, settings) * cx.zoom;
            return;
        },
        .inherit, .none => {},
    }
    // Inherited size. Like Chrome, rescale when the generic family switches
    // between monospace and non-monospace.
    s.font_size = parent.font_size;
    s.font_size_keyword = parent.font_size_keyword;
    s.font_size_factor = parent.font_size_factor;
    const parent_mono = parent.isMonospace();
    _ = &parent_mono;
    if (mono != parent_mono) {
        // Only keyword-derived sizes follow the generic family (an absolute
        // length inherited from an ancestor is kept).
        if (s.font_size_keyword != 0) s.font_size = keywordFontSize(s.font_size_keyword, mono, settings) * s.font_size_factor * cx.zoom;
    }
}

// ----------------------------------------------------------------------
// Text align

pub fn computeTextAlign(ta_in: ?v.TextAlign, parent: *const ComputedStyle, is_cell: bool) v.TextAlign {
    var ta: v.TextAlign = ta_in orelse parent.text_align;
    if (ta == .match_parent) {
        // Chromium keeps start/end as-is (ltr only here).
        ta = switch (parent.text_align) {
            ._internal_center => .center,
            .start, .end, .left, .right, .center, .justify, .match_parent, ._webkit_center, ._webkit_left, ._webkit_right => |p| p,
        };
    }
    // -internal-center only applies to table cells; anything else inheriting it gets start.
    if (ta_in == null and ta == ._internal_center and !is_cell) ta = .start;
    return ta;
}
