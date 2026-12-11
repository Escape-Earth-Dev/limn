//! Stylesheets: CSS text compiled into rules the cascade can match
//! (selectors + declaration blocks + conditions), plus the at-rule data the
//! rest of the engine needs (@font-face, @keyframes, @property, layers).

const std = @import("std");
const Allocator = std.mem.Allocator;
const parser = @import("../css/parser.zig");
const CV = parser.ComponentValue;
const selector = @import("../css/selector.zig");
const props = @import("../css/properties.zig");
const parse_props = @import("../css/parse_props.zig");
const media = @import("../css/media.zig");
const numeric = @import("../css/numeric.zig");
const url_mod = @import("../css/url.zig");
const v = @import("../css/values.zig");
const ChunkArena = @import("../chunk_arena.zig").ChunkArena;

pub const Origin = enum(u2) { user_agent, author };

/// Memory profiling (limn memstat --alloc-sheets): wraps the allocator
/// author sheets are parsed with.
pub var debug_wrap: ?*const fn (Allocator) Allocator = null;

pub const Rule = struct {
    selectors: []const selector.Complex,
    block: *const props.Block,
    origin: Origin,
    /// Index into the sheet's `layers` (null = unlayered).
    layer: ?u32 = null,
    order: u32,
    /// Media conditions that must all match.
    media: []const *const media.MediaList = &.{},
    /// Container conditions that must all match.
    containers: []const *const media.ContainerQuery = &.{},
    /// Only applies to documents in quirks mode (UA quirks sheet).
    quirks_only: bool = false,
    /// Inside @starting-style.
    starting_style: bool = false,
    /// The rule has a ::before/::after/... pseudo-element in some selector.
    has_pseudo: bool = false,
    /// Inside @scope.
    scope: ?*const Scope = null,
};

/// An @scope rule: the scoping roots and the optional scoping limit.
pub const Scope = struct {
    /// Empty: the root element (the owner node of the sheet isn't known).
    root: []const selector.Complex,
    limit: []const selector.Complex = &.{},
};

pub const Keyframe = struct {
    /// Offsets in 0..1.
    offsets: []const f32,
    block: *const props.Block,
};

pub const Keyframes = struct {
    name: []const u8,
    frames: []const Keyframe,
    layer: ?u32 = null,
};

pub const FontSource = struct {
    /// url() (resolved) or local() name.
    url: ?[]const u8 = null,
    local: ?[]const u8 = null,
    format: ?[]const u8 = null,
};

pub const FontFace = struct {
    family: []const u8,
    sources: []const FontSource,
    weight: [2]f32 = .{ 400, 400 },
    style: v.FontStyleKind = .normal,
    stretch: [2]f32 = .{ 100, 100 },
    unicode_range: []const [2]u21 = &.{},
    size_adjust: f32 = 1,
    ascent_override: ?f32 = null,
    descent_override: ?f32 = null,
    line_gap_override: ?f32 = null,
};

pub const RegisteredProperty = struct {
    name: []const u8,
    syntax: []const u8,
    inherits: bool,
    initial: ?[]const CV,
};

pub const CounterStyle = struct {
    name: []const u8,
    system: []const u8 = "symbolic",
    symbols: []const []const u8 = &.{},
    suffix: ?[]const u8 = null,
    prefix: ?[]const u8 = null,
    extends: ?[]const u8 = null,
};

/// Fetches resources (stylesheets for @import and <link>).
pub const Loader = struct {
    ptr: *anyopaque,
    /// Returns the contents of the resource at `url` (resolved), or null.
    load: *const fn (ptr: *anyopaque, url: []const u8) ?[]const u8,
};

pub const ParseOptions = struct {
    origin: Origin = .author,
    /// URL of the stylesheet (for relative url()s and @import).
    base_url: []const u8 = "",
    loader: ?Loader = null,
    /// Allows UA-only syntax.
    ua: bool = false,
    quirks_only: bool = false,
    /// Media query list the whole sheet is conditional on (<style media>).
    media_text: ?[]const u8 = null,
};

pub const Stylesheet = struct {
    arena: ChunkArena,
    rules: []Rule = &.{},
    /// Cascade layer names (dotted), in order of first appearance.
    layers: [][]const u8 = &.{},
    keyframes: []Keyframes = &.{},
    font_faces: []FontFace = &.{},
    properties: []RegisteredProperty = &.{},
    counter_styles: []CounterStyle = &.{},
    /// The cascade's selector index of the sheet when built with it (the
    /// user-agent sheet, shared by every document).
    index: ?*const anyopaque = null,
    /// Where the blocks of rules parsed when they first match go (see
    /// LazyBlock; null when there are none).
    lazy: ?*LazyArena = null,

    pub fn parse(gpa: Allocator, text: []const u8, opts: ParseOptions) !Stylesheet {
        var sheet: Stylesheet = .{ .arena = .init(gpa) };
        errdefer sheet.arena.deinit();
        const a = if (debug_wrap) |w| w(sheet.arena.allocator()) else sheet.arena.allocator();
        // (Not in the sheet's arena: the sheet is moved when returned.)
        const lz = try gpa.create(LazyArena);
        lz.* = .{ .arena = .init(gpa) };
        sheet.lazy = lz;
        errdefer {
            lz.arena.deinit();
            gpa.destroy(lz);
        }
        var o = opts;
        o.base_url = try a.dupe(u8, opts.base_url);
        var c: Compiler = .{ .a = a, .opts = o, .lazy = lz };
        var ctx: Context = .{};
        if (opts.media_text) |mt| {
            const m = try a.create(media.MediaList);
            m.* = try media.parseMediaList(a, try parser.parseComponentValues(a, mt));
            ctx = try c.withMedia(ctx, m);
        }
        try c.addSheet(text, o.base_url, ctx, 0);
        sheet.rules = c.rules.items;
        sheet.layers = c.layers.items;
        sheet.keyframes = c.keyframes.items;
        sheet.font_faces = c.font_faces.items;
        sheet.properties = c.properties.items;
        sheet.counter_styles = c.counter_styles.items;
        return sheet;
    }

    /// Builds the user-agent stylesheet (Chromium's html.css and quirks.css).
    pub fn userAgent(gpa: Allocator) !Stylesheet {
        var sheet: Stylesheet = .{ .arena = .init(gpa) };
        errdefer sheet.arena.deinit();
        var c: Compiler = .{ .a = sheet.arena.allocator(), .opts = .{ .origin = .user_agent, .ua = true } };
        try c.addSheet(@embedFile("ua.css"), "", .{}, 0);
        c.opts.quirks_only = true;
        try c.addSheet(@embedFile("quirks.css"), "", .{}, 0);
        sheet.rules = c.rules.items;
        sheet.layers = c.layers.items;
        sheet.keyframes = c.keyframes.items;
        try @import("cascade.zig").indexSheet(&sheet);
        return sheet;
    }

    pub fn deinit(s: *Stylesheet) void {
        if (s.lazy) |lz| {
            const gpa = lz.arena.child;
            lz.arena.deinit();
            gpa.destroy(lz);
        }
        s.arena.deinit();
    }

    /// Parses a style attribute's declarations.
    pub fn parseStyleAttribute(arena: Allocator, text: []const u8, base_url: []const u8) !*const props.Block {
        // The tokens and the parsed declarations are scratch: only the
        // compiled block is kept (an attribute's tokens and component
        // values took more room than its block). Declarations that keep
        // their tokens (custom properties, var()) are parsed into the
        // arena instead.
        {
            var sfa = std.heap.stackFallback(8 * 1024, std.heap.smp_allocator);
            var tmp = std.heap.ArenaAllocator.init(sfa.get());
            defer tmp.deinit();
            const decls = try parser.parseDeclarationListTmp(arena, tmp.allocator(), text);
            const keeps_tokens = for (decls) |d| {
                if (std.mem.startsWith(u8, d.name, "--") or parse_props.containsSubstitution(d.value)) break true;
            } else false;
            if (!keeps_tokens) {
                const blk = try arena.create(props.Block);
                blk.* = try compileBlock(arena, decls, .{ .base_url = base_url });
                return blk;
            }
        }
        const r = try parser.parseDeclarationList(arena, text);
        const blk = try arena.create(props.Block);
        blk.* = try compileBlock(arena, r.decls, .{ .base_url = base_url });
        return blk;
    }
};

/// Where the lazily parsed blocks of a sheet go (thread-safe: the
/// parallel cascade parses blocks as they match).
pub const LazyArena = struct {
    arena: ChunkArena,
};

/// A style rule's declarations, parsed when the rule first matches an
/// element: most rules of a large sheet match nothing. Blink does the same
/// (CSSLazyParsingState: a style rule without nested rules keeps the
/// offset of its block in the sheet's text, CSSLazyPropertyParserImpl
/// parses it when the rule's properties are first asked for).
const LazyBlock = struct {
    lazy: props.Block.Lazy = .{ .parse = parseLazy },
    sheet: *LazyArena,
    /// The block's contents in the sheet's (preprocessed) text.
    body: []const u8,
    opts: *const ParseOptions,

    fn parseLazy(l: *props.Block.Lazy, out: *props.Block) void {
        const lb: *LazyBlock = @fieldParentPtr("lazy", l);
        const a = lb.sheet.arena.allocator();
        var sfa = std.heap.stackFallback(16 * 1024, lb.sheet.arena.child);
        const tmp = sfa.get();
        // (On failure the block is left empty.)
        const decls = parser.parseLazyDeclarations(a, tmp, lb.body) catch return;
        const b = compileBlock(a, decls, lb.opts.*) catch return;
        out.decls = b.decls;
        out.customs = b.customs;
        out.any_important = b.any_important;
    }
};

fn compileBlock(a: Allocator, decls: []const parser.Declaration, opts: ParseOptions) !props.Block {
    var out: std.ArrayList(props.Declaration) = .empty;
    var customs: std.ArrayList(props.CustomDeclaration) = .empty;
    const ctx: parse_props.Ctx = .{ .arena = a, .ua = opts.ua, .base_url = opts.base_url };
    // Room for what the declarations become, at once (a list grown one by
    // one leaves each smaller copy of itself in the arena).
    {
        var n_decls: usize = 0;
        var n_customs: usize = 0;
        for (decls) |d| {
            if (std.mem.startsWith(u8, d.name, "--")) {
                n_customs += 1;
                continue;
            }
            var buf: [64]u8 = undefined;
            if (d.name.len > buf.len) continue;
            const name = std.ascii.lowerString(&buf, d.name);
            if (props.fromName(name) orelse props.logicalAlias(name)) |_| {
                n_decls += 1;
            } else if (props.shorthandFromName(name)) |sh| n_decls += props.longhands(sh).len;
        }
        try out.ensureTotalCapacityPrecise(a, n_decls);
        try customs.ensureTotalCapacityPrecise(a, n_customs);
    }
    for (decls) |d| try parse_props.parseDeclaration(ctx, d, .{ .decls = &out, .customs = &customs });
    var important = false;
    for (out.items) |d| important = important or d.important;
    for (customs.items) |d| important = important or d.important;
    return .{ .decls = out.items, .customs = customs.items, .any_important = important };
}

/// The qualified rules of a rule list and of the group rules in it.
fn countStyleRules(rules: []const parser.Rule) usize {
    var n: usize = 0;
    for (rules) |r| switch (r) {
        .qualified => n += 1,
        .at => |at| if (at.rules) |inner| {
            n += countStyleRules(inner);
        },
    };
    return n;
}

const Context = struct {
    media: []const *const media.MediaList = &.{},
    containers: []const *const media.ContainerQuery = &.{},
    layer: ?u32 = null,
    /// Dotted name prefix for nested layers.
    layer_prefix: []const u8 = "",
    nest_parent: ?[]const selector.Complex = null,
    starting_style: bool = false,
    scope: ?*const Scope = null,
    /// Style rules directly inside @scope (see selector.Options.scope_mode).
    scope_mode: bool = false,
};

const Compiler = struct {
    a: Allocator,
    opts: ParseOptions,
    rules: std.ArrayList(Rule) = .empty,
    layers: std.ArrayList([]const u8) = .empty,
    keyframes: std.ArrayList(Keyframes) = .empty,
    font_faces: std.ArrayList(FontFace) = .empty,
    properties: std.ArrayList(RegisteredProperty) = .empty,
    counter_styles: std.ArrayList(CounterStyle) = .empty,
    /// Style rule blocks are parsed when they first match (null: now).
    lazy: ?*LazyArena = null,
    /// The options lazy blocks are parsed with (for the current base URL).
    lazy_opts: ?*const ParseOptions = null,
    anon_layers: u32 = 0,
    order: u32 = 0,
    /// @namespace declarations of the sheet being compiled.
    namespaces: std.ArrayList(selector.NsDecl) = .empty,
    /// A rule other than @charset/@import/@namespace/@layer statements was
    /// seen in the current sheet (later @import/@namespace are ignored).
    prelude_done: bool = false,

    fn addSheet(c: *Compiler, text_in: []const u8, base_url: []const u8, ctx: Context, depth: u32) anyerror!void {
        // Tokens reference the source text: keep a copy alive with the sheet.
        const text = try c.a.dupe(u8, text_in);
        const rules = try parser.parseStylesheet(c.a, text);
        // (Room for the style rules at once: a list grown one by one leaves
        // each smaller copy of itself in the arena.)
        try c.rules.ensureUnusedCapacity(c.a, countStyleRules(rules));
        const saved = c.opts.base_url;
        c.opts.base_url = base_url;
        // @namespace applies to the declaring sheet only.
        const saved_ns = c.namespaces;
        c.namespaces = .empty;
        defer c.namespaces = saved_ns;
        const saved_prelude = c.prelude_done;
        c.prelude_done = false;
        defer c.prelude_done = saved_prelude;
        defer c.opts.base_url = saved;
        try c.addRules(rules, ctx, depth, true);
    }

    fn layerIndex(c: *Compiler, full: []const u8) !u32 {
        for (c.layers.items, 0..) |l, i| if (std.mem.eql(u8, l, full)) return @intCast(i);
        // Declaring "a.b" implicitly declares "a" first.
        if (std.mem.lastIndexOfScalar(u8, full, '.')) |dot| _ = try c.layerIndex(full[0..dot]);
        try c.layers.append(c.a, full);
        return @intCast(c.layers.items.len - 1);
    }

    fn layerName(c: *Compiler, ctx: Context, items: []const CV) !?[]const u8 {
        var parts: std.ArrayList(u8) = .empty;
        for (items) |cv| {
            if (cv.isWs()) continue;
            if (cv == .token and cv.token == .ident) {
                if (parts.items.len > 0 and parts.items[parts.items.len - 1] != '.') return null;
                try parts.appendSlice(c.a, cv.token.ident);
            } else if (cv.isDelim('.')) {
                try parts.append(c.a, '.');
            } else return null;
        }
        if (parts.items.len == 0) return null;
        if (ctx.layer_prefix.len == 0) return parts.items;
        return try std.mem.concat(c.a, u8, &.{ ctx.layer_prefix, ".", parts.items });
    }

    fn withMedia(c: *Compiler, ctx: Context, m: *const media.MediaList) !Context {
        var n = ctx;
        const list = try c.a.alloc(*const media.MediaList, ctx.media.len + 1);
        @memcpy(list[0..ctx.media.len], ctx.media);
        list[ctx.media.len] = m;
        n.media = list;
        return n;
    }

    fn addRules(c: *Compiler, rules: []const parser.Rule, ctx: Context, depth: u32, top: bool) anyerror!void {
        for (rules) |r| switch (r) {
            .qualified => |q| {
                if (top) c.prelude_done = true;
                try c.addStyleRule(q, ctx);
            },
            .at => |at| {
                try c.addAtRule(at, ctx, depth, top);
                // @import and @namespace must precede other rules.
                const eq = std.ascii.eqlIgnoreCase;
                const prelude_rule = eq(at.name, "charset") or eq(at.name, "import") or eq(at.name, "namespace") or (eq(at.name, "layer") and at.block == null);
                if (top and !prelude_rule) c.prelude_done = true;
            },
        };
    }

    fn addStyleRule(c: *Compiler, q: parser.QualifiedRule, ctx: Context) anyerror!void {
        // (The selector's source text when it is what the tokens would
        // serialize to.)
        const text = q.prelude_text orelse blk: {
            var aw: std.Io.Writer.Allocating = .init(c.a);
            try parser.serialize(&aw.writer, q.prelude);
            break :blk aw.written();
        };
        const sel = selector.parseListOpts(c.a, text, .{ .nest_parent = ctx.nest_parent, .ua = c.opts.ua, .namespaces = c.namespaces.items, .scope_mode = ctx.scope_mode }) catch return;
        if (sel.len == 0) return;
        const blk = try c.a.create(props.Block);
        if (q.lazy) |body| {
            if (c.lazy) |lz| {
                // Parsed when it first matches.
                if (c.lazy_opts == null or c.lazy_opts.?.base_url.ptr != c.opts.base_url.ptr or c.lazy_opts.?.base_url.len != c.opts.base_url.len) {
                    const o = try c.a.create(ParseOptions);
                    o.* = c.opts;
                    c.lazy_opts = o;
                }
                const lb = try c.a.create(LazyBlock);
                lb.* = .{ .sheet = lz, .body = body, .opts = c.lazy_opts.? };
                blk.* = .{ .lazy = &lb.lazy };
            } else blk.* = try compileBlock(c.a, try parser.parseLazyDeclarations(c.a, c.a, body), c.opts);
        } else blk.* = try compileBlock(c.a, q.decls, c.opts);
        try c.pushRule(sel, blk, ctx);
        if (q.rules.len > 0) {
            var nctx = ctx;
            nctx.nest_parent = sel;
            nctx.scope_mode = false;
            try c.addNested(q.rules, nctx);
        }
    }

    fn pushRule(c: *Compiler, sel: []const selector.Complex, blk: *const props.Block, ctx: Context) !void {
        // (A lazy block is kept: one whose declarations turn out to be
        // invalid matches and adds nothing, see Cascader.matchRules.)
        if (blk.lazy == null and blk.isEmpty()) return;
        var has_pseudo = false;
        for (sel) |s| if (s.pseudoElement() != .none) {
            has_pseudo = true;
        };
        try c.rules.append(c.a, .{
            .selectors = sel,
            .block = blk,
            .origin = c.opts.origin,
            .layer = ctx.layer,
            .order = c.order,
            .media = ctx.media,
            .containers = ctx.containers,
            .quirks_only = c.opts.quirks_only,
            .starting_style = ctx.starting_style,
            .has_pseudo = has_pseudo,
            .scope = ctx.scope,
        });
        c.order += 1;
    }

    /// Rules nested inside a style rule (CSS nesting): style rules relative
    /// to the parent, and conditional at-rules whose declarations apply to
    /// the parent selector.
    fn addNested(c: *Compiler, rules: []const parser.Rule, ctx: Context) anyerror!void {
        for (rules) |r| switch (r) {
            .qualified => |q| try c.addStyleRule(q, ctx),
            .at => |at| {
                const block = at.block orelse continue;
                var nctx = ctx;
                const name = at.name;
                if (std.ascii.eqlIgnoreCase(name, "media")) {
                    const m = try c.a.create(media.MediaList);
                    m.* = try media.parseMediaList(c.a, at.prelude);
                    nctx = try c.withMedia(ctx, m);
                } else if (std.ascii.eqlIgnoreCase(name, "supports")) {
                    if (!c.supports(at.prelude)) continue;
                } else if (std.ascii.eqlIgnoreCase(name, "container")) {
                    const cq = try media.parseContainerQuery(c.a, at.prelude) orelse continue;
                    const cp = try c.a.create(media.ContainerQuery);
                    cp.* = cq;
                    const list = try c.a.alloc(*const media.ContainerQuery, ctx.containers.len + 1);
                    @memcpy(list[0..ctx.containers.len], ctx.containers);
                    list[ctx.containers.len] = cp;
                    nctx.containers = list;
                } else if (std.ascii.eqlIgnoreCase(name, "layer")) {
                    const ln = try c.layerName(ctx, at.prelude) orelse blk: {
                        c.anon_layers += 1;
                        break :blk try std.fmt.allocPrint(c.a, "{s}<anon{d}>", .{ ctx.layer_prefix, c.anon_layers });
                    };
                    nctx.layer = try c.layerIndex(ln);
                    nctx.layer_prefix = ln;
                } else if (std.ascii.eqlIgnoreCase(name, "starting-style")) {
                    nctx.starting_style = true;
                } else if (std.ascii.eqlIgnoreCase(name, "scope")) {
                    // Approximate: treated as nesting.
                } else continue;
                const inner = try parser.parseBlockItems(c.a, block);
                if (inner.decls.len > 0) {
                    const blk = try c.a.create(props.Block);
                    blk.* = try compileBlock(c.a, inner.decls, c.opts);
                    try c.pushRule(ctx.nest_parent.?, blk, nctx);
                }
                try c.addNested(inner.rules, nctx);
            },
        };
    }

    fn supports(c: *Compiler, prelude: []const CV) bool {
        const Checker = struct {
            fn decl(ptr: *const anyopaque, name: []const u8, value: []const CV) bool {
                const comp: *const Compiler = @ptrCast(@alignCast(ptr));
                var out: std.ArrayList(props.Declaration) = .empty;
                var customs: std.ArrayList(props.CustomDeclaration) = .empty;
                parse_props.parseDeclaration(.{ .arena = comp.a, .ua = comp.opts.ua }, .{ .name = name, .value = value, .important = false }, .{ .decls = &out, .customs = &customs }) catch return false;
                return out.items.len > 0 or customs.items.len > 0;
            }
            fn sel(ptr: *const anyopaque, items: []const CV) bool {
                const comp: *const Compiler = @ptrCast(@alignCast(ptr));
                var aw: std.Io.Writer.Allocating = .init(comp.a);
                parser.serialize(&aw.writer, items) catch return false;
                const list = selector.parseListOpts(comp.a, aw.written(), .{}) catch return false;
                for (list) |cx| if (cx.pseudoElement() == .other) return false;
                return true;
            }
        };
        return media.evalSupports(prelude, .{ .ctx = c, .decl = Checker.decl, .selector = Checker.sel });
    }

    fn addAtRule(c: *Compiler, at: parser.AtRule, ctx: Context, depth: u32, top: bool) anyerror!void {
        const eq = std.ascii.eqlIgnoreCase;
        const name = at.name;
        if (eq(name, "media")) {
            const block = at.block orelse return;
            const m = try c.a.create(media.MediaList);
            m.* = try media.parseMediaList(c.a, at.prelude);
            try c.addRules(at.rules orelse try parser.parseRuleListItems(c.a, block), try c.withMedia(ctx, m), depth, false);
        } else if (eq(name, "supports")) {
            const block = at.block orelse return;
            if (!c.supports(at.prelude)) return;
            try c.addRules(at.rules orelse try parser.parseRuleListItems(c.a, block), ctx, depth, false);
        } else if (eq(name, "layer")) {
            if (at.block) |block| {
                const ln = try c.layerName(ctx, at.prelude) orelse blk: {
                    c.anon_layers += 1;
                    break :blk try std.fmt.allocPrint(c.a, "{s}<anon{d}>", .{ if (ctx.layer_prefix.len > 0) ctx.layer_prefix else "", c.anon_layers });
                };
                var nctx = ctx;
                nctx.layer = try c.layerIndex(ln);
                nctx.layer_prefix = ln;
                try c.addRules(at.rules orelse try parser.parseRuleListItems(c.a, block), nctx, depth, false);
            } else {
                // @layer a, b.c;
                for (try parser.splitCommas(c.a, at.prelude)) |part| {
                    if (try c.layerName(ctx, part)) |ln| _ = try c.layerIndex(ln);
                }
            }
        } else if (eq(name, "import")) {
            if (c.prelude_done or !top) return;
            try c.addImport(at, ctx, depth);
        } else if (eq(name, "container")) {
            const block = at.block orelse return;
            const cq = try media.parseContainerQuery(c.a, at.prelude) orelse return;
            const cp = try c.a.create(media.ContainerQuery);
            cp.* = cq;
            var nctx = ctx;
            const list = try c.a.alloc(*const media.ContainerQuery, ctx.containers.len + 1);
            @memcpy(list[0..ctx.containers.len], ctx.containers);
            list[ctx.containers.len] = cp;
            nctx.containers = list;
            try c.addRules(at.rules orelse try parser.parseRuleListItems(c.a, block), nctx, depth, false);
        } else if (eq(name, "starting-style")) {
            const block = at.block orelse return;
            var nctx = ctx;
            nctx.starting_style = true;
            try c.addRules(at.rules orelse try parser.parseRuleListItems(c.a, block), nctx, depth, false);
        } else if (eq(name, "scope")) {
            const block = at.block orelse return;
            // `@scope [(<root>)]? [to (<limit>)]?`
            const sc = try c.a.create(Scope);
            sc.* = .{ .root = &.{} };
            var s = numeric.Stream.init(at.prelude);
            s.skipWs();
            const parseSel = struct {
                fn f(comp: *Compiler, items: []const CV) ?[]const selector.Complex {
                    var aw: std.Io.Writer.Allocating = .init(comp.a);
                    parser.serialize(&aw.writer, items) catch return null;
                    return selector.parseListOpts(comp.a, aw.written(), .{ .namespaces = comp.namespaces.items }) catch null;
                }
            }.f;
            if (s.peek()) |p| if (p == .block and p.block.kind == .paren) {
                sc.root = parseSel(c, p.block.items) orelse return;
                s.i += 1;
                s.skipWs();
            };
            if (s.eatIdent("to")) {
                s.skipWs();
                const p = s.peek() orelse return;
                if (!(p == .block and p.block.kind == .paren)) return;
                sc.limit = parseSel(c, p.block.items) orelse return;
                s.i += 1;
            }
            s.skipWs();
            if (!s.atEnd()) return;
            // `&` and the implicit prefix stand for `:where(:scope)`.
            const scope_sel = try c.a.alloc(selector.Complex, 1);
            const pcs = try c.a.alloc(selector.PseudoClass, 1);
            pcs[0] = .scope;
            const cmps = try c.a.alloc(selector.Compound, 1);
            cmps[0] = .{ .pseudos = pcs };
            scope_sel[0] = .{ .compounds = cmps, .combinators = &.{}, .specificity = .{} };
            var nctx = ctx;
            nctx.nest_parent = scope_sel;
            nctx.scope = sc;
            nctx.scope_mode = true;
            const inner = try parser.parseBlockItems(c.a, block);
            if (inner.decls.len > 0) {
                const where = try c.a.alloc(selector.Complex, 1);
                const wp = try c.a.alloc(selector.PseudoClass, 1);
                wp[0] = .{ .where = scope_sel };
                const wc = try c.a.alloc(selector.Compound, 1);
                wc[0] = .{ .pseudos = wp };
                where[0] = .{ .compounds = wc, .combinators = &.{}, .specificity = .{} };
                const blk = try c.a.create(props.Block);
                blk.* = try compileBlock(c.a, inner.decls, c.opts);
                try c.pushRule(where, blk, nctx);
            }
            for (inner.rules) |r| switch (r) {
                .qualified => |q| try c.addStyleRule(q, nctx),
                .at => |a2| {
                    try c.addNested(&.{.{ .at = a2 }}, nctx);
                },
            };
        } else if (eq(name, "font-face")) {
            const block = at.block orelse return;
            if (try c.fontFace(block)) |ff| try c.font_faces.append(c.a, ff);
        } else if (eq(name, "keyframes") or eq(name, "-webkit-keyframes")) {
            const block = at.block orelse return;
            try c.addKeyframes(at.prelude, block, ctx);
        } else if (eq(name, "property")) {
            const block = at.block orelse return;
            try c.addProperty(at.prelude, block);
        } else if (eq(name, "namespace")) {
            if (c.prelude_done or !top) return;
            // @namespace [prefix]? <url | string>
            var s = numeric.Stream.init(at.prelude);
            s.skipWs();
            var prefix: ?[]const u8 = null;
            if (s.ident()) |p| prefix = p;
            s.skipWs();
            const url = s.url() orelse s.string() orelse return;
            try c.namespaces.append(c.a, .{ .prefix = prefix, .url = url });
        } else if (eq(name, "counter-style")) {
            const block = at.block orelse return;
            try c.addCounterStyle(at.prelude, block);
        }
        // @charset, @namespace, @page, @font-feature-values ... are ignored.
    }

    fn addImport(c: *Compiler, at: parser.AtRule, ctx: Context, depth: u32) !void {
        if (depth > 16) return;
        var s = numeric.Stream.init(at.prelude);
        const href = s.url() orelse s.string() orelse return;
        var nctx = ctx;
        if (s.function("layer")) |fs| {
            const f = fs;
            const ln = try c.layerName(ctx, f.items) orelse return;
            nctx.layer = try c.layerIndex(ln);
            nctx.layer_prefix = ln;
        } else if (s.eatIdent("layer")) {
            c.anon_layers += 1;
            const ln = try std.fmt.allocPrint(c.a, "<anon{d}>", .{c.anon_layers});
            nctx.layer = try c.layerIndex(ln);
            nctx.layer_prefix = ln;
        }
        if (s.function("supports")) |fs| {
            if (!c.supports(fs.items)) return;
        }
        const rest = s.items[s.i..];
        if (parser.trimWs(rest).len > 0) {
            const m = try c.a.create(media.MediaList);
            m.* = try media.parseMediaList(c.a, parser.trimWs(rest));
            nctx = try c.withMedia(nctx, m);
        }
        const loader = c.opts.loader orelse return;
        const resolved = try url_mod.resolve(c.a, c.opts.base_url, href);
        const text = loader.load(loader.ptr, resolved) orelse return;
        try c.addSheet(text, resolved, nctx, depth + 1);
    }

    fn fontFace(c: *Compiler, block: []const CV) !?FontFace {
        const inner = try parser.parseBlockItems(c.a, block);
        var ff: FontFace = .{ .family = "", .sources = &.{} };
        for (inner.decls) |d| {
            var s = numeric.Stream.init(d.value);
            const eq = std.ascii.eqlIgnoreCase;
            if (eq(d.name, "font-family")) {
                if (s.string()) |str| ff.family = str else {
                    var parts: std.ArrayList(u8) = .empty;
                    while (s.ident()) |id| {
                        if (parts.items.len > 0) try parts.append(c.a, ' ');
                        try parts.appendSlice(c.a, id);
                    }
                    ff.family = parts.items;
                }
            } else if (eq(d.name, "src")) {
                var list: std.ArrayList(FontSource) = .empty;
                for (try parser.splitCommas(c.a, d.value)) |part| {
                    var ps = numeric.Stream.init(part);
                    var src: FontSource = .{};
                    if (ps.url()) |u| {
                        src.url = try url_mod.resolve(c.a, c.opts.base_url, u);
                    } else if (ps.function("local")) |fs| {
                        var f = fs;
                        if (f.string()) |str| src.local = str else {
                            var parts: std.ArrayList(u8) = .empty;
                            while (f.ident()) |id| {
                                if (parts.items.len > 0) try parts.append(c.a, ' ');
                                try parts.appendSlice(c.a, id);
                            }
                            src.local = parts.items;
                        }
                    } else continue;
                    if (ps.function("format")) |fs| {
                        var f = fs;
                        src.format = f.string() orelse f.ident();
                    }
                    try list.append(c.a, src);
                }
                ff.sources = list.items;
            } else if (eq(d.name, "font-weight")) {
                var k: usize = 0;
                while (k < 2) : (k += 1) {
                    if (s.eatIdent("normal")) ff.weight[k] = 400 else if (s.eatIdent("bold")) ff.weight[k] = 700 else if (s.number(c.a)) |n| ff.weight[k] = @floatCast(n) else break;
                }
                if (k == 1) ff.weight[1] = ff.weight[0];
            } else if (eq(d.name, "font-style")) {
                if (s.eatIdent("italic")) ff.style = .italic else if (s.eatIdent("oblique")) ff.style = .oblique else ff.style = .normal;
            } else if (eq(d.name, "unicode-range")) {
                var list: std.ArrayList([2]u21) = .empty;
                var aw: std.Io.Writer.Allocating = .init(c.a);
                try parser.serialize(&aw.writer, d.value);
                var it = std.mem.tokenizeAny(u8, aw.written(), ", ");
                while (it.next()) |tok| {
                    if (tok.len < 3 or !(tok[0] == 'U' or tok[0] == 'u') or tok[1] != '+') continue;
                    const r = tok[2..];
                    if (std.mem.indexOfScalar(u8, r, '-')) |dash| {
                        const lo = std.fmt.parseInt(u21, r[0..dash], 16) catch continue;
                        const hi = std.fmt.parseInt(u21, r[dash + 1 ..], 16) catch continue;
                        try list.append(c.a, .{ lo, hi });
                    } else if (std.mem.indexOfScalar(u8, r, '?') != null) {
                        var lo_buf: [8]u8 = undefined;
                        var hi_buf: [8]u8 = undefined;
                        if (r.len > 8) continue;
                        for (r, 0..) |ch, k| {
                            lo_buf[k] = if (ch == '?') '0' else ch;
                            hi_buf[k] = if (ch == '?') 'F' else ch;
                        }
                        const lo = std.fmt.parseInt(u21, lo_buf[0..r.len], 16) catch continue;
                        const hi = std.fmt.parseInt(u21, hi_buf[0..r.len], 16) catch continue;
                        try list.append(c.a, .{ lo, hi });
                    } else {
                        const x = std.fmt.parseInt(u21, r, 16) catch continue;
                        try list.append(c.a, .{ x, x });
                    }
                }
                ff.unicode_range = list.items;
            } else if (eq(d.name, "size-adjust")) {
                if (s.numericOf(c.a, &.{.percent}, false)) |n| if (n.fixed()) |x| {
                    ff.size_adjust = @floatCast(x / 100);
                };
            } else if (eq(d.name, "ascent-override") or eq(d.name, "descent-override") or eq(d.name, "line-gap-override")) {
                var val: ?f32 = null;
                if (s.numericOf(c.a, &.{.percent}, false)) |n| if (n.fixed()) |x| {
                    val = @floatCast(x / 100);
                };
                if (eq(d.name, "ascent-override")) ff.ascent_override = val else if (eq(d.name, "descent-override")) ff.descent_override = val else ff.line_gap_override = val;
            }
        }
        if (ff.family.len == 0 or ff.sources.len == 0) return null;
        return ff;
    }

    fn addKeyframes(c: *Compiler, prelude: []const CV, block: []const CV, ctx: Context) !void {
        var s = numeric.Stream.init(prelude);
        const name = s.ident() orelse s.string() orelse return;
        // Keyframe rules: <selector-list> { declarations }.
        const rules = try parser.parseRuleListItems(c.a, block);
        var frames: std.ArrayList(Keyframe) = .empty;
        for (rules) |r| {
            if (r != .qualified) continue;
            const q = r.qualified;
            var offsets: std.ArrayList(f32) = .empty;
            var ok = true;
            for (try parser.splitCommas(c.a, q.prelude)) |part| {
                var ps = numeric.Stream.init(part);
                if (ps.eatIdent("from")) {
                    try offsets.append(c.a, 0);
                } else if (ps.eatIdent("to")) {
                    try offsets.append(c.a, 1);
                } else if (ps.numericOf(c.a, &.{.percent}, false)) |n| {
                    if (n != .dim or n.dim.value < 0 or n.dim.value > 100) ok = false else try offsets.append(c.a, @floatCast(n.dim.value / 100));
                } else ok = false;
                if (!ps.atEnd()) ok = false;
            }
            if (!ok) continue;
            const blk = try c.a.create(props.Block);
            // !important declarations are ignored in keyframes.
            var decls: std.ArrayList(parser.Declaration) = .empty;
            for (q.decls) |d| if (!d.important) try decls.append(c.a, d);
            blk.* = try compileBlock(c.a, decls.items, c.opts);
            try frames.append(c.a, .{ .offsets = offsets.items, .block = blk });
        }
        // Later @keyframes with the same name replace earlier ones.
        for (c.keyframes.items) |*k| if (std.mem.eql(u8, k.name, name)) {
            k.* = .{ .name = name, .frames = frames.items, .layer = ctx.layer };
            return;
        };
        try c.keyframes.append(c.a, .{ .name = name, .frames = frames.items, .layer = ctx.layer });
    }

    fn addProperty(c: *Compiler, prelude: []const CV, block: []const CV) !void {
        var s = numeric.Stream.init(prelude);
        const name = s.ident() orelse return;
        if (!std.mem.startsWith(u8, name, "--")) return;
        const inner = try parser.parseBlockItems(c.a, block);
        var reg: RegisteredProperty = .{ .name = name, .syntax = "*", .inherits = true, .initial = null };
        var have_inherits = false;
        var have_syntax = false;
        for (inner.decls) |d| {
            var ds = numeric.Stream.init(d.value);
            if (std.ascii.eqlIgnoreCase(d.name, "syntax")) {
                reg.syntax = ds.string() orelse return;
                have_syntax = true;
            } else if (std.ascii.eqlIgnoreCase(d.name, "inherits")) {
                if (ds.eatIdent("true")) reg.inherits = true else if (ds.eatIdent("false")) reg.inherits = false else return;
                have_inherits = true;
            } else if (std.ascii.eqlIgnoreCase(d.name, "initial-value")) {
                reg.initial = d.value;
            }
        }
        if (!have_syntax or !have_inherits) return;
        if (!std.mem.eql(u8, reg.syntax, "*") and reg.initial == null) return;
        try c.properties.append(c.a, reg);
    }

    fn addCounterStyle(c: *Compiler, prelude: []const CV, block: []const CV) !void {
        var s = numeric.Stream.init(prelude);
        const name = s.ident() orelse return;
        const inner = try parser.parseBlockItems(c.a, block);
        var cs: CounterStyle = .{ .name = name };
        for (inner.decls) |d| {
            var ds = numeric.Stream.init(d.value);
            if (std.ascii.eqlIgnoreCase(d.name, "system")) {
                if (ds.ident()) |sys| {
                    cs.system = sys;
                    if (std.ascii.eqlIgnoreCase(sys, "extends")) cs.extends = ds.ident();
                }
            } else if (std.ascii.eqlIgnoreCase(d.name, "symbols")) {
                var list: std.ArrayList([]const u8) = .empty;
                while (!ds.atEnd()) {
                    if (ds.string()) |str| try list.append(c.a, str) else if (ds.ident()) |id| try list.append(c.a, id) else break;
                }
                cs.symbols = list.items;
            } else if (std.ascii.eqlIgnoreCase(d.name, "suffix")) {
                cs.suffix = ds.string() orelse ds.ident();
            } else if (std.ascii.eqlIgnoreCase(d.name, "prefix")) {
                cs.prefix = ds.string() orelse ds.ident();
            }
        }
        try c.counter_styles.append(c.a, cs);
    }
};

test "compile stylesheet" {
    var sheet = try Stylesheet.parse(std.testing.allocator,
        \\@layer base, theme;
        \\@media (min-width: 100px) { a { color: red } }
        \\@supports (display: grid) { b { display: grid } }
        \\@supports (display: bogus) { c { display: none } }
        \\.x { color: blue; &:hover { color: green } .y & { margin: 0 } @media print { color: black } }
        \\@layer theme { p { margin: 1px } }
        \\@keyframes spin { from { opacity: 0 } 50%, to { opacity: 1 } }
        \\@font-face { font-family: "Foo Bar"; src: url(foo.woff2) format("woff2"), local(Arial); font-weight: 100 900 }
    , .{ .base_url = "css/main.css" });
    defer sheet.deinit();
    try std.testing.expectEqual(@as(usize, 7), sheet.rules.len);
    try std.testing.expectEqual(@as(usize, 2), sheet.layers.len);
    try std.testing.expectEqual(@as(?u32, 1), sheet.rules[6].layer);
    try std.testing.expectEqual(@as(usize, 1), sheet.keyframes.len);
    try std.testing.expectEqual(@as(usize, 2), sheet.keyframes[0].frames.len);
    try std.testing.expectEqualStrings("css/foo.woff2", sheet.font_faces[0].sources[0].url.?);
}

test "lazy blocks" {
    var sheet = try Stylesheet.parse(std.testing.allocator,
        \\a { color: red; margin: 1px 2px }
        \\@media (min-width: 1px) { b { color: var(--x) } c { bogus: 1 } }
        \\d { color: blue; &:hover { color: green } }
    , .{});
    defer sheet.deinit();
    // (The block of c is kept until it is parsed: it matches and adds
    // nothing.)
    try std.testing.expectEqual(@as(usize, 5), sheet.rules.len);
    const a = sheet.rules[0].block;
    try std.testing.expect(a.lazy != null);
    a.ensure();
    try std.testing.expectEqual(@as(usize, 5), a.decls.len);
    sheet.rules[1].block.ensure();
    try std.testing.expectEqual(@as(usize, 1), sheet.rules[1].block.decls.len);
    try std.testing.expect(sheet.rules[1].block.decls[0].value == .unparsed);
    sheet.rules[2].block.ensure();
    try std.testing.expect(sheet.rules[2].block.isEmpty());
    // A block with nested rules is parsed at once.
    try std.testing.expect(sheet.rules[3].block.lazy == null);
    try std.testing.expectEqual(@as(usize, 1), sheet.rules[3].block.decls.len);
}
