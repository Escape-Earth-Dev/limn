//! HTML tree construction: foreign content (13.2.6.5), and the SVG and MathML
//! names it adjusts.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const parser = @import("parser.zig");
const Parser = parser.Parser;
const Token = parser.Token;
const isHtmlIntegrationPoint = Parser.isHtmlIntegrationPoint;

pub fn processForeign(p: *Parser, t: Token) Allocator.Error!void {
    switch (t) {
        .char => |c| {
            if (c == 0) return p.insertCharacter(0xFFFD);
            try p.insertCharacter(c);
            if (!t.isWhitespaceChar()) p.frameset_ok = false;
        },
        .comment => |c| try p.insertComment(c, null),
        .pi => |pi| try p.insertProcessingInstruction(pi.target, pi.data, null),
        .doctype => {},
        .start => |s| {
            // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
            const breakout = switch (s.tag) {
                .b, .big, .blockquote, .body, .br, .center, .code, .dd, .div, .dl, .dt, .em, .embed, .h1, .h2, .h3, .h4, .h5, .h6, .head, .hr, .i, .img, .li, .listing, .menu, .meta, .nobr, .ol, .p, .pre, .ruby, .s, .small, .span, .strong, .strike, .sub, .sup, .table, .tt, .u, .ul, .@"var" => true,
                .font => s.getAttribute("color") != null or s.getAttribute("face") != null or s.getAttribute("size") != null,
                else => false,
            };
            if (breakout) {
                try p.popForeignUntilHtmlOrIntegration();
                return p.processInMode(p.mode, t);
            }
            const acn = p.adjustedCurrentNode().?;
            const ns = acn.data.element.namespace;
            _ = try p.insertForeignElement(s, ns);
            if (s.self_closing) try p.popNode();
        },
        .end => |e| {
            if ((e.tag == .br or e.tag == .p)) {
                try p.popForeignUntilHtmlOrIntegration();
                return p.processInMode(p.mode, t);
            }
            const cur = p.currentNode();
            if (cur.data.element.namespace == .svg and std.mem.eql(u8, e.name, "script") and std.mem.eql(u8, cur.data.element.local_name, "script")) {
                try p.popNode();
                return;
            }
            var i = p.open.items.len - 1;
            while (true) {
                const node = p.open.items[i];
                if (i == 0) return;
                if (std.ascii.eqlIgnoreCase(node.data.element.local_name, e.name)) {
                    try p.popUntilNode(node);
                    return;
                }
                i -= 1;
                if (p.open.items[i].data.element.namespace == .html) break;
            }
            try p.processInMode(p.mode, t);
        },
        .eof => {},
    }
}

pub fn popForeignUntilHtmlOrIntegration(p: *Parser) Allocator.Error!void {
    while (p.open.items.len > 0) {
        const n = p.currentNode();
        const e = &n.data.element;
        if (e.namespace == .html) return;
        if (isHtmlIntegrationPoint(n)) return;
        // zlinter-disable-next-line require_exhaustive_enum_switch - over the whole tag vocabulary: the tags the spec names have their own rules, all others share one
        if (e.namespace == .mathml and switch (e.tag) {
            .mi, .mo, .mn, .ms, .mtext => true,
            else => false,
        }) return;
        try p.popNode();
    }
}

const svg_tag_names = std.StaticStringMap([]const u8).initComptime(.{
    .{ "altglyph", "altGlyph" },
    .{ "altglyphdef", "altGlyphDef" },
    .{ "altglyphitem", "altGlyphItem" },
    .{ "animatecolor", "animateColor" },
    .{ "animatemotion", "animateMotion" },
    .{ "animatetransform", "animateTransform" },
    .{ "clippath", "clipPath" },
    .{ "feblend", "feBlend" },
    .{ "fecolormatrix", "feColorMatrix" },
    .{ "fecomponenttransfer", "feComponentTransfer" },
    .{ "fecomposite", "feComposite" },
    .{ "feconvolvematrix", "feConvolveMatrix" },
    .{ "fediffuselighting", "feDiffuseLighting" },
    .{ "fedisplacementmap", "feDisplacementMap" },
    .{ "fedistantlight", "feDistantLight" },
    .{ "fedropshadow", "feDropShadow" },
    .{ "feflood", "feFlood" },
    .{ "fefunca", "feFuncA" },
    .{ "fefuncb", "feFuncB" },
    .{ "fefuncg", "feFuncG" },
    .{ "fefuncr", "feFuncR" },
    .{ "fegaussianblur", "feGaussianBlur" },
    .{ "feimage", "feImage" },
    .{ "femerge", "feMerge" },
    .{ "femergenode", "feMergeNode" },
    .{ "femorphology", "feMorphology" },
    .{ "feoffset", "feOffset" },
    .{ "fepointlight", "fePointLight" },
    .{ "fespecularlighting", "feSpecularLighting" },
    .{ "fespotlight", "feSpotLight" },
    .{ "fetile", "feTile" },
    .{ "feturbulence", "feTurbulence" },
    .{ "foreignobject", "foreignObject" },
    .{ "glyphref", "glyphRef" },
    .{ "lineargradient", "linearGradient" },
    .{ "radialgradient", "radialGradient" },
    .{ "textpath", "textPath" },
});

pub fn svgTagName(name: []const u8) []const u8 {
    return svg_tag_names.get(name) orelse name;
}

const svg_attribute_names = std.StaticStringMap([]const u8).initComptime(.{
    .{ "attributename", "attributeName" },
    .{ "attributetype", "attributeType" },
    .{ "basefrequency", "baseFrequency" },
    .{ "baseprofile", "baseProfile" },
    .{ "calcmode", "calcMode" },
    .{ "clippathunits", "clipPathUnits" },
    .{ "diffuseconstant", "diffuseConstant" },
    .{ "edgemode", "edgeMode" },
    .{ "filterunits", "filterUnits" },
    .{ "glyphref", "glyphRef" },
    .{ "gradienttransform", "gradientTransform" },
    .{ "gradientunits", "gradientUnits" },
    .{ "kernelmatrix", "kernelMatrix" },
    .{ "kernelunitlength", "kernelUnitLength" },
    .{ "keypoints", "keyPoints" },
    .{ "keysplines", "keySplines" },
    .{ "keytimes", "keyTimes" },
    .{ "lengthadjust", "lengthAdjust" },
    .{ "limitingconeangle", "limitingConeAngle" },
    .{ "markerheight", "markerHeight" },
    .{ "markerunits", "markerUnits" },
    .{ "markerwidth", "markerWidth" },
    .{ "maskcontentunits", "maskContentUnits" },
    .{ "maskunits", "maskUnits" },
    .{ "numoctaves", "numOctaves" },
    .{ "pathlength", "pathLength" },
    .{ "patterncontentunits", "patternContentUnits" },
    .{ "patterntransform", "patternTransform" },
    .{ "patternunits", "patternUnits" },
    .{ "pointsatx", "pointsAtX" },
    .{ "pointsaty", "pointsAtY" },
    .{ "pointsatz", "pointsAtZ" },
    .{ "preservealpha", "preserveAlpha" },
    .{ "preserveaspectratio", "preserveAspectRatio" },
    .{ "primitiveunits", "primitiveUnits" },
    .{ "refx", "refX" },
    .{ "refy", "refY" },
    .{ "repeatcount", "repeatCount" },
    .{ "repeatdur", "repeatDur" },
    .{ "requiredextensions", "requiredExtensions" },
    .{ "requiredfeatures", "requiredFeatures" },
    .{ "specularconstant", "specularConstant" },
    .{ "specularexponent", "specularExponent" },
    .{ "spreadmethod", "spreadMethod" },
    .{ "startoffset", "startOffset" },
    .{ "stddeviation", "stdDeviation" },
    .{ "stitchtiles", "stitchTiles" },
    .{ "surfacescale", "surfaceScale" },
    .{ "systemlanguage", "systemLanguage" },
    .{ "tablevalues", "tableValues" },
    .{ "targetx", "targetX" },
    .{ "targety", "targetY" },
    .{ "textlength", "textLength" },
    .{ "viewbox", "viewBox" },
    .{ "viewtarget", "viewTarget" },
    .{ "xchannelselector", "xChannelSelector" },
    .{ "ychannelselector", "yChannelSelector" },
    .{ "zoomandpan", "zoomAndPan" },
});

pub fn svgAttributeName(name: []const u8) []const u8 {
    return svg_attribute_names.get(name) orelse name;
}

const ForeignAttribute = struct { local: []const u8, ns: dom.AttributeNamespace };

pub fn foreignAttribute(name: []const u8) ?ForeignAttribute {
    const table = [_]struct { []const u8, ForeignAttribute }{
        .{ "xlink:actuate", .{ .local = "actuate", .ns = .xlink } },
        .{ "xlink:arcrole", .{ .local = "arcrole", .ns = .xlink } },
        .{ "xlink:href", .{ .local = "href", .ns = .xlink } },
        .{ "xlink:role", .{ .local = "role", .ns = .xlink } },
        .{ "xlink:show", .{ .local = "show", .ns = .xlink } },
        .{ "xlink:title", .{ .local = "title", .ns = .xlink } },
        .{ "xlink:type", .{ .local = "type", .ns = .xlink } },
        .{ "xml:lang", .{ .local = "lang", .ns = .xml } },
        .{ "xml:space", .{ .local = "space", .ns = .xml } },
        .{ "xmlns", .{ .local = "xmlns", .ns = .xmlns } },
        .{ "xmlns:xlink", .{ .local = "xlink", .ns = .xmlns } },
    };
    for (table) |entry| if (std.mem.eql(u8, entry[0], name)) return entry[1];
    return null;
}
