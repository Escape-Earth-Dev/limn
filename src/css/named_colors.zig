//! CSS named colors (CSS Color 4 <named-color>), as 0xRRGGBB.

const std = @import("std");
const Color = @import("values.zig").Color;

const table = [_]struct { []const u8, u24 }{
    .{ "aliceblue", 0xf0f8ff },            .{ "antiquewhite", 0xfaebd7 },      .{ "aqua", 0x00ffff },
    .{ "aquamarine", 0x7fffd4 },           .{ "azure", 0xf0ffff },             .{ "beige", 0xf5f5dc },
    .{ "bisque", 0xffe4c4 },               .{ "black", 0x000000 },             .{ "blanchedalmond", 0xffebcd },
    .{ "blue", 0x0000ff },                 .{ "blueviolet", 0x8a2be2 },        .{ "brown", 0xa52a2a },
    .{ "burlywood", 0xdeb887 },            .{ "cadetblue", 0x5f9ea0 },         .{ "chartreuse", 0x7fff00 },
    .{ "chocolate", 0xd2691e },            .{ "coral", 0xff7f50 },             .{ "cornflowerblue", 0x6495ed },
    .{ "cornsilk", 0xfff8dc },             .{ "crimson", 0xdc143c },           .{ "cyan", 0x00ffff },
    .{ "darkblue", 0x00008b },             .{ "darkcyan", 0x008b8b },          .{ "darkgoldenrod", 0xb8860b },
    .{ "darkgray", 0xa9a9a9 },             .{ "darkgreen", 0x006400 },         .{ "darkgrey", 0xa9a9a9 },
    .{ "darkkhaki", 0xbdb76b },            .{ "darkmagenta", 0x8b008b },       .{ "darkolivegreen", 0x556b2f },
    .{ "darkorange", 0xff8c00 },           .{ "darkorchid", 0x9932cc },        .{ "darkred", 0x8b0000 },
    .{ "darksalmon", 0xe9967a },           .{ "darkseagreen", 0x8fbc8f },      .{ "darkslateblue", 0x483d8b },
    .{ "darkslategray", 0x2f4f4f },        .{ "darkslategrey", 0x2f4f4f },     .{ "darkturquoise", 0x00ced1 },
    .{ "darkviolet", 0x9400d3 },           .{ "deeppink", 0xff1493 },          .{ "deepskyblue", 0x00bfff },
    .{ "dimgray", 0x696969 },              .{ "dimgrey", 0x696969 },           .{ "dodgerblue", 0x1e90ff },
    .{ "firebrick", 0xb22222 },            .{ "floralwhite", 0xfffaf0 },       .{ "forestgreen", 0x228b22 },
    .{ "fuchsia", 0xff00ff },              .{ "gainsboro", 0xdcdcdc },         .{ "ghostwhite", 0xf8f8ff },
    .{ "gold", 0xffd700 },                 .{ "goldenrod", 0xdaa520 },         .{ "gray", 0x808080 },
    .{ "green", 0x008000 },                .{ "greenyellow", 0xadff2f },       .{ "grey", 0x808080 },
    .{ "honeydew", 0xf0fff0 },             .{ "hotpink", 0xff69b4 },           .{ "indianred", 0xcd5c5c },
    .{ "indigo", 0x4b0082 },               .{ "ivory", 0xfffff0 },             .{ "khaki", 0xf0e68c },
    .{ "lavender", 0xe6e6fa },             .{ "lavenderblush", 0xfff0f5 },     .{ "lawngreen", 0x7cfc00 },
    .{ "lemonchiffon", 0xfffacd },         .{ "lightblue", 0xadd8e6 },         .{ "lightcoral", 0xf08080 },
    .{ "lightcyan", 0xe0ffff },            .{ "lightgoldenrodyellow", 0xfafad2 }, .{ "lightgray", 0xd3d3d3 },
    .{ "lightgreen", 0x90ee90 },           .{ "lightgrey", 0xd3d3d3 },         .{ "lightpink", 0xffb6c1 },
    .{ "lightsalmon", 0xffa07a },          .{ "lightseagreen", 0x20b2aa },     .{ "lightskyblue", 0x87cefa },
    .{ "lightslategray", 0x778899 },       .{ "lightslategrey", 0x778899 },    .{ "lightsteelblue", 0xb0c4de },
    .{ "lightyellow", 0xffffe0 },          .{ "lime", 0x00ff00 },              .{ "limegreen", 0x32cd32 },
    .{ "linen", 0xfaf0e6 },                .{ "magenta", 0xff00ff },           .{ "maroon", 0x800000 },
    .{ "mediumaquamarine", 0x66cdaa },     .{ "mediumblue", 0x0000cd },        .{ "mediumorchid", 0xba55d3 },
    .{ "mediumpurple", 0x9370db },         .{ "mediumseagreen", 0x3cb371 },    .{ "mediumslateblue", 0x7b68ee },
    .{ "mediumspringgreen", 0x00fa9a },    .{ "mediumturquoise", 0x48d1cc },   .{ "mediumvioletred", 0xc71585 },
    .{ "midnightblue", 0x191970 },         .{ "mintcream", 0xf5fffa },         .{ "mistyrose", 0xffe4e1 },
    .{ "moccasin", 0xffe4b5 },             .{ "navajowhite", 0xffdead },       .{ "navy", 0x000080 },
    .{ "oldlace", 0xfdf5e6 },              .{ "olive", 0x808000 },             .{ "olivedrab", 0x6b8e23 },
    .{ "orange", 0xffa500 },               .{ "orangered", 0xff4500 },         .{ "orchid", 0xda70d6 },
    .{ "palegoldenrod", 0xeee8aa },        .{ "palegreen", 0x98fb98 },         .{ "paleturquoise", 0xafeeee },
    .{ "palevioletred", 0xdb7093 },        .{ "papayawhip", 0xffefd5 },        .{ "peachpuff", 0xffdab9 },
    .{ "peru", 0xcd853f },                 .{ "pink", 0xffc0cb },              .{ "plum", 0xdda0dd },
    .{ "powderblue", 0xb0e0e6 },           .{ "purple", 0x800080 },            .{ "rebeccapurple", 0x663399 },
    .{ "red", 0xff0000 },                  .{ "rosybrown", 0xbc8f8f },         .{ "royalblue", 0x4169e1 },
    .{ "saddlebrown", 0x8b4513 },          .{ "salmon", 0xfa8072 },            .{ "sandybrown", 0xf4a460 },
    .{ "seagreen", 0x2e8b57 },             .{ "seashell", 0xfff5ee },          .{ "sienna", 0xa0522d },
    .{ "silver", 0xc0c0c0 },               .{ "skyblue", 0x87ceeb },           .{ "slateblue", 0x6a5acd },
    .{ "slategray", 0x708090 },            .{ "slategrey", 0x708090 },         .{ "snow", 0xfffafa },
    .{ "springgreen", 0x00ff7f },          .{ "steelblue", 0x4682b4 },         .{ "tan", 0xd2b48c },
    .{ "teal", 0x008080 },                 .{ "thistle", 0xd8bfd8 },           .{ "tomato", 0xff6347 },
    .{ "turquoise", 0x40e0d0 },            .{ "violet", 0xee82ee },            .{ "wheat", 0xf5deb3 },
    .{ "white", 0xffffff },                .{ "whitesmoke", 0xf5f5f5 },        .{ "yellow", 0xffff00 },
    .{ "yellowgreen", 0x9acd32 },
};

const map = std.StaticStringMap(u24).initComptime(table);

/// Looks up a named color (ASCII case-insensitive).
pub fn get(name: []const u8) ?Color {
    var buf: [32]u8 = undefined;
    if (name.len > buf.len) return null;
    const v = map.get(std.ascii.lowerString(&buf, name)) orelse return null;
    return Color.rgb(@truncate(v >> 16), @truncate(v >> 8), @truncate(v));
}

/// HTML's "rules for parsing a legacy colour value" (used by bgcolor, text,
/// color, link, ... attributes).
pub fn parseLegacy(input: []const u8) ?Color {
    var s = std.mem.trim(u8, input, " \t\n\x0C\r");
    if (s.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(s, "transparent")) return null;
    if (get(s)) |c| return c;
    if (s.len == 4 and s[0] == '#' and isHex(s[1]) and isHex(s[2]) and isHex(s[3])) {
        return Color.rgb(hexVal(s[1]) * 17, hexVal(s[2]) * 17, hexVal(s[3]) * 17);
    }
    // Replace code points > U+FFFF with "00" (we work on UTF-8 bytes: any
    // non-ASCII byte becomes "0", 4-byte sequences contribute "00").
    var buf: [128]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < buf.len) {
        const ch = s[i];
        if (ch < 0x80) {
            buf[n] = ch;
            n += 1;
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(ch) catch 1;
        const zeros: usize = if (len == 4) 2 else 1;
        for (0..zeros) |_| if (n < buf.len) {
            buf[n] = '0';
            n += 1;
        };
        i += len;
    }
    s = buf[0..n];
    if (s.len > 0 and s[0] == '#') s = s[1..];
    var digits: [131]u8 = undefined;
    for (s, 0..) |ch, k| digits[k] = if (isHex(ch)) ch else '0';
    var len = s.len;
    while (len == 0 or len % 3 != 0) {
        digits[len] = '0';
        len += 1;
    }
    var comp = len / 3;
    var off: usize = 0;
    if (comp > 8) {
        off = comp - 8;
        comp = 8;
    }
    var r = digits[off .. off + comp];
    var g = digits[len / 3 + off .. len / 3 + off + comp];
    var b = digits[2 * (len / 3) + off .. 2 * (len / 3) + off + comp];
    while (comp > 2 and r[0] == '0' and g[0] == '0' and b[0] == '0') {
        r = r[1..];
        g = g[1..];
        b = b[1..];
        comp -= 1;
    }
    if (comp > 2) {
        r = r[0..2];
        g = g[0..2];
        b = b[0..2];
    }
    return Color.rgb(hexPair(r), hexPair(g), hexPair(b));
}

fn isHex(c: u8) bool {
    return std.ascii.isHex(c);
}

fn hexVal(c: u8) u8 {
    return std.fmt.charToDigit(c, 16) catch 0;
}

fn hexPair(d: []const u8) u8 {
    if (d.len == 1) return hexVal(d[0]);
    return hexVal(d[0]) * 16 + hexVal(d[1]);
}

test "legacy colors" {
    try std.testing.expectEqual(Color.rgb(0xee, 0xee, 0xee), parseLegacy("#eeeeee").?);
    try std.testing.expectEqual(Color.rgb(0xff, 0, 0), parseLegacy("#f00").?);
    try std.testing.expectEqual(Color.rgb(0, 0x80, 0), parseLegacy("Green").?);
    try std.testing.expect(parseLegacy("chucknorris").?.eql(Color.rgb(0xc0, 0, 0)));
    try std.testing.expect(parseLegacy("transparent") == null);
}
