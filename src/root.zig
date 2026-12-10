//! Limn: HTML parsing, styling and layout.
//!
//! The library produces laid-out geometry and a display list; measuring
//! text (fonts) and drawing are left to the consuming project, which plugs in
//! through `text.TextBackend` / `text.ImageBackend`.

const std = @import("std");

pub const dom = @import("dom.zig");
pub const utf8 = @import("utf8.zig");
/// An arena for layouts and display lists that grows by fixed-size chunks.
pub const ChunkArena = @import("chunk_arena.zig").ChunkArena;
pub const Document = dom.Document;
pub const Node = dom.Node;
pub const Tag = dom.Tag;

pub const html = struct {
    pub const tokenizer = @import("html/tokenizer.zig");
    pub const parser = @import("html/parser.zig");
    pub const serialize = @import("html/serialize.zig");
    pub const parse = parser.parse;
    pub const parseFragment = parser.parseFragment;
};

pub const css = struct {
    pub const values = @import("css/values.zig");
    pub const named_colors = @import("css/named_colors.zig");
    pub const selector = @import("css/selector.zig");
    pub const tokenizer = @import("css/tokenizer.zig");
    pub const parser = @import("css/parser.zig");
    pub const numeric = @import("css/numeric.zig");
    pub const color = @import("css/color.zig");
    pub const properties = @import("css/properties.zig");
    pub const parse_props = @import("css/parse_props.zig");
    pub const media = @import("css/media.zig");
    pub const url = @import("css/url.zig");
};

pub const style = struct {
    pub const computed = @import("style/computed.zig");
    pub const compute = @import("style/compute.zig");
    pub const cascade = @import("style/cascade.zig");
    pub const stylesheet = @import("style/stylesheet.zig");
    pub const serialize = @import("style/serialize.zig");
    pub const ComputedStyle = computed.ComputedStyle;
    pub const Stylesheet = stylesheet.Stylesheet;
    pub const Loader = stylesheet.Loader;
    pub const Styles = cascade.Styles;
    pub const Context = cascade.Context;
    pub const RuleIndex = cascade.RuleIndex;
    pub const computeDocument = cascade.computeDocument;
    /// computeDocument with container queries (a layout pass measures the
    /// query containers first).
    pub const computeDocumentWithContainers = @import("style/containers.zig").computeDocument;
    pub const containers = @import("style/containers.zig");
    pub const diff = @import("style/diff.zig");
    pub const timeline = @import("style/timeline.zig");
    pub const documentStylesheets = cascade.documentStylesheets;
};

pub const text = @import("text.zig");

/// Display list generation (what the consuming project draws).
pub const paint = @import("paint/display_list.zig");
/// Conservative bounds of display list commands (damage rectangles).
pub const paint_bounds = @import("paint/bounds.zig");

/// Interaction: hit testing (and, with the View, input and events).
pub const interact = struct {
    pub const hit = @import("interact/hit.zig");
    pub const input = @import("interact/input.zig");
    pub const event = @import("interact/event.zig");
    pub const focus = @import("interact/focus.zig");
    pub const engine = @import("interact/engine.zig");
    pub const editing = @import("interact/editing.zig");
};

/// A live document kept up to date as it changes (see view.zig).
pub const view = @import("view.zig");
pub const bind = @import("bind.zig");
pub const wire = @import("wire.zig");
pub const View = view.View;

pub const layout = struct {
    pub const unit = @import("layout/unit.zig");
    pub const box = @import("layout/box.zig");
    pub const engine = @import("layout/layout.zig");
    pub const geometry = @import("layout/geometry.zig");
    pub const Rect = unit.Rect;
    pub const LayoutResult = engine.LayoutResult;
    pub const layoutDocument = engine.layoutDocument;
    pub const restyle = @import("layout/restyle.zig");
    pub const inline_layout = @import("layout/inline.zig");
    pub const Box = box.Box;
};

test {
    _ = @import("view.zig");
    _ = @import("wire.zig");
    _ = @import("interact/hit.zig");
    _ = @import("interact/editing.zig");
    _ = @import("paint/bounds.zig");
    _ = @import("paint/fieldtext.zig");
    _ = @import("chunk_arena.zig");
    _ = @import("dom.zig");
    _ = @import("utf8.zig");
    _ = @import("html/tag.zig");
    _ = @import("html/tokenizer.zig");
    _ = @import("html/parser.zig");
    _ = @import("css/selector.zig");
    _ = @import("css/named_colors.zig");
    _ = @import("css/tokenizer.zig");
    _ = @import("css/parser.zig");
    _ = @import("css/numeric.zig");
    _ = @import("css/color.zig");
    _ = @import("css/parse_props.zig");
    _ = @import("css/media.zig");
    _ = @import("css/url.zig");
    _ = @import("css/regex.zig");
    _ = @import("style/stylesheet.zig");
    _ = @import("style/serialize.zig");
    _ = @import("layout/unit.zig");
    _ = @import("layout/linebreak.zig");
    _ = @import("layout/bidi.zig");
    _ = @import("paint/svgpath.zig");
}
