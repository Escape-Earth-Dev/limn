//! Known element tag names.
//!
//! Every tag name the HTML parser or the renderer cares about gets an enum
//! value; anything else maps to `.unknown` and keeps its name as a string on the
//! element. Foreign (SVG/MathML) elements use the same enum, keyed by their
//! lowercase token name, and are told apart from HTML elements by namespace.

const std = @import("std");

pub const Tag = enum(u8) {
    unknown,

    a,
    abbr,
    address,
    applet,
    area,
    article,
    aside,
    audio,
    b,
    base,
    basefont,
    bdi,
    bdo,
    bgsound,
    big,
    blink,
    blockquote,
    body,
    br,
    button,
    canvas,
    caption,
    center,
    cite,
    code,
    col,
    colgroup,
    data,
    datalist,
    dd,
    del,
    details,
    dfn,
    dialog,
    dir,
    div,
    dl,
    dt,
    em,
    embed,
    fieldset,
    figcaption,
    figure,
    font,
    footer,
    form,
    frame,
    frameset,
    geolocation,
    h1,
    h2,
    h3,
    h4,
    h5,
    h6,
    head,
    header,
    hgroup,
    hr,
    html,
    i,
    iframe,
    image,
    img,
    input,
    ins,
    kbd,
    keygen,
    label,
    legend,
    li,
    link,
    listing,
    main,
    map,
    mark,
    marquee,
    menu,
    menuitem,
    meta,
    meter,
    nav,
    nobr,
    noembed,
    noframes,
    noscript,
    object,
    ol,
    optgroup,
    option,
    output,
    p,
    param,
    picture,
    plaintext,
    pre,
    progress,
    q,
    rb,
    rp,
    rt,
    rtc,
    ruby,
    s,
    samp,
    script,
    search,
    section,
    select,
    selectedcontent,
    slot,
    small,
    source,
    span,
    strike,
    strong,
    style,
    sub,
    summary,
    sup,
    table,
    tbody,
    td,
    template,
    textarea,
    tfoot,
    th,
    thead,
    time,
    title,
    tr,
    track,
    tt,
    u,
    ul,
    @"var",
    video,
    wbr,
    xmp,

    // Foreign content (matched together with the element's namespace).
    svg,
    math,
    mi,
    mo,
    mn,
    ms,
    mtext,
    mglyph,
    malignmark,
    annotation_xml,
    foreignobject,
    desc,

    const names = blk: {
        const fields = @typeInfo(Tag).@"enum".fields;
        var kvs: [fields.len - 1]struct { []const u8, Tag } = undefined;
        for (fields[1..], 0..) |f, i| {
            const name = if (std.mem.eql(u8, f.name, "annotation_xml")) "annotation-xml" else f.name;
            kvs[i] = .{ name, @enumFromInt(f.value) };
        }
        break :blk std.StaticStringMap(Tag).initComptime(kvs);
    };

    /// Looks up a lowercase tag name.
    pub fn fromName(name: []const u8) Tag {
        return names.get(name) orelse .unknown;
    }

    pub fn isHeading(tag: Tag) bool {
        return switch (tag) {
            .h1, .h2, .h3, .h4, .h5, .h6 => true,
            else => false,
        };
    }
};

test "tag lookup" {
    try std.testing.expectEqual(Tag.div, Tag.fromName("div"));
    try std.testing.expectEqual(Tag.@"var", Tag.fromName("var"));
    try std.testing.expectEqual(Tag.annotation_xml, Tag.fromName("annotation-xml"));
    try std.testing.expectEqual(Tag.unknown, Tag.fromName("custom-thing"));
}
