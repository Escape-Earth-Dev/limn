//! Computing an element's style from its cascaded declarations and its
//! parent's style.

const std = @import("std");
const dom = @import("../dom.zig");
const Node = dom.Node;
const v = @import("../css/values.zig");
const props = @import("../css/properties.zig");
const Id = props.Id;
const color = @import("../css/color.zig");
const computed = @import("computed.zig");
const compute = @import("compute.zig");
const ComputedStyle = computed.ComputedStyle;
const diff_mod = @import("diff.zig");
const initial_style = @import("cascade.zig").initial_style;
const Winner = @import("cascade.zig").Winner;
const Cascader = @import("cascader.zig").Cascader;

pub fn resolve(c: *Cascader, s: *ComputedStyle, node: ?*Node, parent_opt: ?*const ComputedStyle) !void {
    // zlinter-disable-next-line no_undefined - winners() fills it first (zeroing it here would write it twice per element)
    var win: [props.count]?Winner = undefined;
    c.winners(&win);
    const parent = parent_opt orelse &initial_style;
    const is_root = parent_opt == null;
    s.* = .{};
    c.rare_buf = .{};
    s.rare = &c.rare_buf;
    try c.computeCustoms(s, parent);

    var cx: compute.Cx = .{
        .arena = c.arena,
        .style = s,
        .parent = parent,
        .is_root = is_root,
        .root_font_size = if (is_root) c.ctx.settings.default_size else c.styles.root_font_size,
        .root_style = if (is_root) null else c.root_style,
        .root_line_height = c.root_line_height,
        .viewport_w = c.ctx.viewport_width,
        .viewport_h = c.ctx.viewport_height,
        .text = c.ctx.text,
        .settings = c.ctx.settings,
        .cq_used = &c.cq_hit,
    };
    // cq* units: the nearest ancestor size container per axis (a
    // pseudo-element's originating element counts).
    const csz = c.containerSize(if (node) |n| n.parent else c.pseudo_origin);
    if (csz[0]) |cw| cx.container_w = cw;
    if (csz[1]) |ch| cx.container_h = ch;

    // Color scheme first (light-dark() and system colors depend on it).
    try c.computeOne(.color_scheme, &cx, &win, parent);
    s.dark = if (s.color_scheme.isNormal()) c.ctx.prefers_dark else (s.color_scheme.dark and (!s.color_scheme.light or c.ctx.prefers_dark));
    // zoom: font-size is computed with the parent's zoom and then scaled
    // by this element's own zoom; other lengths use the effective zoom.
    try c.computeOne(.zoom, &cx, &win, parent);
    s.effective_zoom = parent.effective_zoom * s.zoom;
    cx.zoom = parent.effective_zoom;
    // Fonts: other lengths depend on font-size.
    inline for (.{ .font_family, .font_style, .font_weight, .font_stretch }) |id| try c.computeOne(id, &cx, &win, parent);
    {
        const fdecl: compute.FontSizeDecl = switch (try c.cascaded(.font_size, win[@intFromEnum(Id.font_size)], s)) {
            .none => .none,
            .wide => |w| switch (w) {
                .initial => .initial,
                .inherit, .unset, .revert, .revert_layer => .inherit,
            },
            .specified => |sp| .{ .value = sp.font_size },
        };
        compute.computeFontSize(&cx, fdecl);
        s.font_size *= s.zoom;
        cx.zoom = s.effective_zoom;
    }
    inline for (.{ .font_size_adjust, .line_height }) |id| try c.computeOne(id, &cx, &win, parent);
    // Color (currentColor for everything else).
    switch (try c.cascaded(.color, win[@intFromEnum(Id.color)], s)) {
        .none => s.color = if (is_root) color.System.canvastext.color(s.dark) else parent.color,
        .wide => |w| s.color = if (w == .initial or (is_root and w != .inherit)) color.System.canvastext.color(s.dark) else parent.color,
        .specified => |sp| {
            const spec = sp.color;
            s.color = switch (spec) {
                .current => parent.color,
                .system => |sys| if (sys == ._internal_quirk_inherit) parent.color else spec.resolve(parent.color, s.dark),
                else => spec.resolve(parent.color, s.dark),
            };
        },
    }
    // Everything else.
    inline for (@typeInfo(Id).@"enum".fields) |f| {
        const id: Id = @enumFromInt(f.value);
        // zlinter-disable-next-line require_exhaustive_enum_switch - every property but the ones computed above, by computeOne()
        switch (id) {
            .color_scheme, .zoom, .font_family, .font_style, .font_weight, .font_stretch, .font_size, .font_size_adjust, .line_height, .color => {},
            else => try c.computeOne(id, &cx, &win, parent),
        }
    }

    try c.fixUps(s, node, parent_opt, &win);
    // (The style so far doesn't change with time: kept for the next
    // animation frames, with the keyframes' values.)
    if (node) |n| if (c.cache_node == n) try c.cacheAnimated(n, s, &cx, &win, parent);
    // CSS animations at the context's time.
    var has_anim = false;
    for (s.rare.animation_name) |n| {
        if (n != null) has_anim = true;
    }
    if (has_anim) try c.applyAnimations(node, s, &cx, &win, parent);
    if (c.ctx.effects) |ef| if (node orelse c.pseudo_origin) |n| try ef.applyTransitions(ef.ptr, n, if (node != null) 0 else c.pseudo_kind, s, c.arena);
}

/// resolve()'s adjustments after every property is computed (inline:
/// resolve() runs for every element).
pub inline fn fixUps(c: *Cascader, s: *ComputedStyle, node: ?*Node, parent_opt: ?*const ComputedStyle, win: *const [props.count]?Winner) !void {
    const parent = parent_opt orelse &initial_style;
    const is_root = parent_opt == null;
    inline for (.{ "top", "right", "bottom", "left" }) |side| {
        if (!@field(s, "border_" ++ side ++ "_style").isVisible()) @field(s, "border_" ++ side ++ "_width") = 0;
    }
    s.margin_top_quirk = isQuirkyMargin(win[@intFromEnum(Id.margin_top)]);
    s.margin_bottom_quirk = isQuirkyMargin(win[@intFromEnum(Id.margin_bottom)]);
    s.white_space = ComputedStyle.derivedWhiteSpace(s.white_space_collapse, s.text_wrap_mode);
    // content-visibility: auto implies `auto` remembered intrinsic sizes.
    if (s.content_visibility == .auto) {
        inline for (.{ "contain_intrinsic_width", "contain_intrinsic_height" }) |f| {
            switch (s.get(f)) {
                .length => |l| s.ptr(f).* = .{ .auto_length = l },
                .none => s.ptr(f).* = .auto_none,
                else => {},
            }
        }
    }
    // justify-items: the initial `legacy` takes a parent's legacy value.
    if (win[@intFromEnum(Id.justify_items)] == null and parent.justify_items.kw == .legacy and parent.justify_items.legacy != null) s.justify_items = parent.justify_items;
    // overflow: if one axis scrolls, visible becomes auto and clip hidden.
    {
        const scrolls = struct {
            fn f(o: v.Overflow) bool {
                return o == .hidden or o == .scroll or o == .auto;
            }
        }.f;
        if (scrolls(s.overflow_x) or scrolls(s.overflow_y)) {
            inline for (.{ "overflow_x", "overflow_y" }) |f| {
                if (@field(s, f) == .visible) @field(s, f) = .auto;
                if (@field(s, f) == .clip) @field(s, f) = .hidden;
            }
        }
    }
    // text-align with match-parent / -internal-center handling.
    {
        const ta: ?v.TextAlign = switch (try c.cascaded(.text_align, win[@intFromEnum(Id.text_align)], s)) {
            .specified => |sp| sp.text_align,
            .wide => |w| if (w == .initial) .start else null,
            .none => null,
        };
        const is_cell = if (node) |n| n.isHtml(.th) or n.isHtml(.td) else false;
        s.text_align = compute.computeTextAlign(ta, parent, is_cell);
    }
    // Display adjustments (CSS 2.1 9.7 / blockification).
    s.original_display = s.display;
    if (is_root or s.isOutOfFlowPositioned() or s.float != .none) s.display = s.display.blockify();
    if (s.isOutOfFlowPositioned()) s.float = .none;
    // Flex and grid items (including ::before/::after of a flex or grid
    // container) are blockified.
    if (!is_root and parent_opt != null and (parent.display.isFlex() or parent.display.isGrid()) and parent.display != .contents) {
        const in_element = if (node) |n| n.parent != null and n.parent.?.isElement() else true;
        if (in_element) s.display = s.display.blockify();
    }
    // Blink's LayoutTheme::AdjustStyle: native checkboxes and radios
    // have no border.
    if (node) |n| if (s.appearance != .none and n.isHtml(.input)) {
        const t = n.data.element.getAttribute("type") orelse "";
        if (std.ascii.eqlIgnoreCase(t, "checkbox") or std.ascii.eqlIgnoreCase(t, "radio")) {
            s.border_top_width = 0;
            s.border_right_width = 0;
            s.border_bottom_width = 0;
            s.border_left_width = 0;
            s.border_top_style = .none;
            s.border_right_style = .none;
            s.border_bottom_style = .none;
            s.border_left_style = .none;
            s.border_top_color = s.color;
            s.border_right_color = s.color;
            s.border_bottom_color = s.color;
            s.border_left_color = s.color;
        }
    };
    if (is_root) {
        c.root_line_height = switch (s.line_height) {
            .normal => s.font_size * 1.15,
            .number => |x| x * s.font_size,
            .px => |p| p,
        };
    }
}

pub fn computeOne(c: *Cascader, comptime id: Id, cx: *compute.Cx, win: *const [props.count]?Winner, parent: *const ComputedStyle) !void {
    const name = @tagName(id);
    const s = cx.style;
    const inherited = props.isInherited(id);
    // Fast paths: not declared, or declared with a specified value (what
    // cascaded() returns for them).
    const wd = win[@intFromEnum(id)] orelse {
        s.ptr(name).* = if (inherited) parent.get(name) else initialOf(id, s);
        return;
    };
    switch (wd.decl.value) {
        .specified => |*sp| {
            s.ptr(name).* = try compute.computeValue(id, cx, props.specValue(id, sp));
            return;
        },
        else => {},
    }
    const val = try c.cascaded(id, wd, s);
    switch (val) {
        .specified => |*sp| s.ptr(name).* = try compute.computeValue(id, cx, props.specValue(id, sp)),
        .none => s.ptr(name).* = if (inherited) parent.get(name) else initialOf(id, s),
        .wide => |w| switch (w) {
            .inherit => {
                s.ptr(name).* = parent.get(name);
                if (comptime diff_mod.affectsOnlyOwn(name)) @atomicStore(bool, &c.styles.inherits_own, true, .monotonic);
            },
            .initial => s.ptr(name).* = initialOf(id, s),
            .unset, .revert, .revert_layer => s.ptr(name).* = if (inherited) parent.get(name) else initialOf(id, s),
        },
    }
}

fn initialOf(comptime id: Id, s: *const ComputedStyle) computed.Computed(id) {
    // zlinter-disable-next-line require_exhaustive_enum_switch - every other property's initial value is initial_style's
    return switch (id) {
        // medium (zeroed later when the style is none).
        .border_top_width, .border_right_width, .border_bottom_width, .border_left_width, .outline_width, .column_rule_width => compute.snapWidth(3 * s.effective_zoom),
        // currentcolor
        .border_top_color, .border_right_color, .border_bottom_color, .border_left_color, .outline_color, .text_decoration_color, .column_rule_color => s.color,
        else => initial_style.get(@tagName(id)),
    };
}

fn isQuirkyMargin(w: ?Winner) bool {
    const win = w orelse return false;
    return switch (win.decl.value) {
        .specified => |sp| switch (sp) {
            inline .margin_top, .margin_bottom => |size| size == .lp and size.lp == .dim and size.lp.dim.unit == .qem,
            else => false,
        },
        else => false,
    };
}
