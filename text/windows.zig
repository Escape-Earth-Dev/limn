//! The fonts of Edge on Windows: the system font families as DirectWrite
//! groups them, Chromium's generic families and the system fallback fonts
//! per script. Font files are named as in C:\Windows\Fonts; reading them is
//! up to the engine's loader.

const std = @import("std");
const engine = @import("engine.zig");
const Profile = engine.Profile;
const Family = engine.Family;
const FallbackFile = engine.FallbackFile;

pub const profile: Profile = .{
    .families = &families,
    .generic = genericFamily,
    .fallback_chain = &fallback_chain,
    .scriptFallback = scriptFallback,
};

/// Font families as DirectWrite groups them (weight/style/stretch family
/// model), plus the legacy GDI family names of single faces.
const families = [_]Family{
    .{ .names = &.{ "times new roman", "times" }, .faces = &.{ .{ .file = "times.ttf" }, .{ .file = "timesbd.ttf", .weight = 700 }, .{ .file = "timesi.ttf", .italic = true }, .{ .file = "timesbi.ttf", .weight = 700, .italic = true } } },
    .{ .names = &.{ "arial", "helvetica" }, .faces = &.{ .{ .file = "arial.ttf" }, .{ .file = "arialbd.ttf", .weight = 700 }, .{ .file = "ariali.ttf", .italic = true }, .{ .file = "arialbi.ttf", .weight = 700, .italic = true }, .{ .file = "ariblk.ttf", .weight = 900 } } },
    .{ .names = &.{"arial black"}, .faces = &.{.{ .file = "ariblk.ttf", .weight = 900 }} },
    .{ .names = &.{"consolas"}, .faces = &.{ .{ .file = "consola.ttf" }, .{ .file = "consolab.ttf", .weight = 700 }, .{ .file = "consolai.ttf", .italic = true }, .{ .file = "consolaz.ttf", .weight = 700, .italic = true } } },
    .{ .names = &.{ "courier new", "courier" }, .faces = &.{ .{ .file = "cour.ttf" }, .{ .file = "courbd.ttf", .weight = 700 }, .{ .file = "couri.ttf", .italic = true }, .{ .file = "courbi.ttf", .weight = 700, .italic = true } } },
    .{ .names = &.{"segoe ui"}, .faces = &.{
        .{ .file = "segoeuil.ttf", .weight = 300 },                 .{ .file = "segoeuisl.ttf", .weight = 350 },                .{ .file = "segoeui.ttf" },
        .{ .file = "seguisb.ttf", .weight = 600 },                  .{ .file = "segoeuib.ttf", .weight = 700 },                 .{ .file = "seguibl.ttf", .weight = 900 },
        .{ .file = "seguili.ttf", .weight = 300, .italic = true },  .{ .file = "seguisli.ttf", .weight = 350, .italic = true }, .{ .file = "segoeuii.ttf", .italic = true },
        .{ .file = "seguisbi.ttf", .weight = 600, .italic = true }, .{ .file = "segoeuiz.ttf", .weight = 700, .italic = true }, .{ .file = "seguibli.ttf", .weight = 900, .italic = true },
    } },
    .{ .names = &.{"segoe ui light"}, .faces = &.{ .{ .file = "segoeuil.ttf", .weight = 300 }, .{ .file = "seguili.ttf", .weight = 300, .italic = true } } },
    .{ .names = &.{"segoe ui semilight"}, .faces = &.{ .{ .file = "segoeuisl.ttf", .weight = 350 }, .{ .file = "seguisli.ttf", .weight = 350, .italic = true } } },
    .{ .names = &.{"segoe ui semibold"}, .faces = &.{ .{ .file = "seguisb.ttf", .weight = 600 }, .{ .file = "seguisbi.ttf", .weight = 600, .italic = true } } },
    .{ .names = &.{"segoe ui black"}, .faces = &.{ .{ .file = "seguibl.ttf", .weight = 900 }, .{ .file = "seguibli.ttf", .weight = 900, .italic = true } } },
    .{ .names = &.{"segoe ui symbol"}, .faces = &.{.{ .file = "seguisym.ttf" }} },
    .{ .names = &.{"segoe print"}, .faces = &.{ .{ .file = "segoepr.ttf" }, .{ .file = "segoeprb.ttf", .weight = 700 } } },
    .{ .names = &.{"segoe script"}, .faces = &.{ .{ .file = "segoesc.ttf" }, .{ .file = "segoescb.ttf", .weight = 700 } } },
    .{ .names = &.{"georgia"}, .faces = &.{ .{ .file = "georgia.ttf" }, .{ .file = "georgiab.ttf", .weight = 700 }, .{ .file = "georgiai.ttf", .italic = true }, .{ .file = "georgiaz.ttf", .weight = 700, .italic = true } } },
    .{ .names = &.{"verdana"}, .faces = &.{ .{ .file = "verdana.ttf" }, .{ .file = "verdanab.ttf", .weight = 700 }, .{ .file = "verdanai.ttf", .italic = true }, .{ .file = "verdanaz.ttf", .weight = 700, .italic = true } } },
    .{ .names = &.{"tahoma"}, .faces = &.{ .{ .file = "tahoma.ttf" }, .{ .file = "tahomabd.ttf", .weight = 700 } } },
    .{ .names = &.{"trebuchet ms"}, .faces = &.{ .{ .file = "trebuc.ttf" }, .{ .file = "trebucbd.ttf", .weight = 700 }, .{ .file = "trebucit.ttf", .italic = true }, .{ .file = "trebucbi.ttf", .weight = 700, .italic = true } } },
    .{ .names = &.{"comic sans ms"}, .faces = &.{ .{ .file = "comic.ttf" }, .{ .file = "comicbd.ttf", .weight = 700 }, .{ .file = "comici.ttf", .italic = true }, .{ .file = "comicz.ttf", .weight = 700, .italic = true } } },
    .{ .names = &.{"impact"}, .faces = &.{.{ .file = "impact.ttf" }} },
    .{ .names = &.{"calibri"}, .faces = &.{ .{ .file = "calibril.ttf", .weight = 300 }, .{ .file = "calibri.ttf" }, .{ .file = "calibrib.ttf", .weight = 700 }, .{ .file = "calibrili.ttf", .weight = 300, .italic = true }, .{ .file = "calibrii.ttf", .italic = true }, .{ .file = "calibriz.ttf", .weight = 700, .italic = true } } },
    .{ .names = &.{"cambria"}, .faces = &.{ .{ .file = "cambria.ttc" }, .{ .file = "cambriab.ttf", .weight = 700 }, .{ .file = "cambriai.ttf", .italic = true }, .{ .file = "cambriaz.ttf", .weight = 700, .italic = true } } },
    .{ .names = &.{"candara"}, .faces = &.{ .{ .file = "Candaral.ttf", .weight = 300 }, .{ .file = "Candara.ttf" }, .{ .file = "Candarab.ttf", .weight = 700 }, .{ .file = "Candarali.ttf", .weight = 300, .italic = true }, .{ .file = "Candarai.ttf", .italic = true }, .{ .file = "Candaraz.ttf", .weight = 700, .italic = true } } },
    .{ .names = &.{"constantia"}, .faces = &.{ .{ .file = "constan.ttf" }, .{ .file = "constanb.ttf", .weight = 700 }, .{ .file = "constani.ttf", .italic = true }, .{ .file = "constanz.ttf", .weight = 700, .italic = true } } },
    .{ .names = &.{"corbel"}, .faces = &.{ .{ .file = "corbell.ttf", .weight = 300 }, .{ .file = "corbel.ttf" }, .{ .file = "corbelb.ttf", .weight = 700 }, .{ .file = "corbelli.ttf", .weight = 300, .italic = true }, .{ .file = "corbeli.ttf", .italic = true }, .{ .file = "corbelz.ttf", .weight = 700, .italic = true } } },
    .{ .names = &.{"palatino linotype"}, .faces = &.{ .{ .file = "pala.ttf" }, .{ .file = "palab.ttf", .weight = 700 }, .{ .file = "palai.ttf", .italic = true }, .{ .file = "palabi.ttf", .weight = 700, .italic = true } } },
    .{ .names = &.{"lucida console"}, .faces = &.{.{ .file = "lucon.ttf" }} },
    .{ .names = &.{"franklin gothic medium"}, .faces = &.{ .{ .file = "framd.ttf" }, .{ .file = "framdit.ttf", .italic = true } } },
    .{ .names = &.{"sylfaen"}, .faces = &.{.{ .file = "sylfaen.ttf" }} },
    .{ .names = &.{"gabriola"}, .faces = &.{.{ .file = "Gabriola.ttf" }} },
    .{ .names = &.{"microsoft sans serif"}, .faces = &.{.{ .file = "micross.ttf" }} },
    .{ .names = &.{"ebrima"}, .faces = &.{ .{ .file = "ebrima.ttf" }, .{ .file = "ebrimabd.ttf", .weight = 700 } } },
    .{ .names = &.{"gadugi"}, .faces = &.{ .{ .file = "gadugi.ttf" }, .{ .file = "gadugib.ttf", .weight = 700 } } },
    .{ .names = &.{"ink free"}, .faces = &.{.{ .file = "Inkfree.ttf" }} },
    .{ .names = &.{"mv boli"}, .faces = &.{.{ .file = "mvboli.ttf" }} },
    .{ .names = &.{"javanese text"}, .faces = &.{.{ .file = "javatext.ttf" }} },
    .{ .names = &.{"symbol"}, .faces = &.{.{ .file = "symbol.ttf" }} },
    .{ .names = &.{"webdings"}, .faces = &.{.{ .file = "webdings.ttf" }} },
    .{ .names = &.{"wingdings"}, .faces = &.{.{ .file = "wingding.ttf" }} },
};

/// Chromium's default generic families on Windows.
fn genericFamily(name: []const u8) []const u8 {
    const map = [_][2][]const u8{
        .{ "serif", "times new roman" },
        .{ "sans-serif", "arial" },
        .{ "monospace", "consolas" },
        .{ "cursive", "comic sans ms" },
        .{ "fantasy", "impact" },
        .{ "system-ui", "segoe ui" },
        .{ "ui-sans-serif", "segoe ui" },
        .{ "ui-serif", "times new roman" },
        .{ "ui-monospace", "consolas" },
        .{ "-webkit-standard", "times new roman" },
        .{ "-webkit-body", "times new roman" },
        .{ "math", "cambria" },
    };
    for (map) |m| if (std.mem.eql(u8, m[0], name)) return m[1];
    return name;
}

/// Fonts tried, in order, for characters missing from the primary font and
/// not covered by a script-specific fallback below.
const fallback_chain = [_]FallbackFile{
    .{ .file = "segoeui.ttf", .bold = "segoeuib.ttf" },
    .{ .file = "seguisym.ttf" },
    .{ .file = "arial.ttf", .bold = "arialbd.ttf" },
    .{ .file = "msyh.ttc", .bold = "msyhbd.ttc" },
};

/// The font Chromium (via DirectWrite's system fallback, en-US) picks for
/// characters the primary font lacks, in order of preference.
fn scriptFallback(cp: u21) []const FallbackFile {
    const tahoma = FallbackFile{ .file = "tahoma.ttf", .bold = "tahomabd.ttf" };
    const cambria_math = FallbackFile{ .file = "cambria.ttc", .index = 1, .dwrite_bold = true };
    const symbol = FallbackFile{ .file = "seguisym.ttf" };
    const emoji = FallbackFile{ .file = "seguiemj.ttf" };
    const malgun = FallbackFile{ .file = "malgun.ttf", .bold = "malgunbd.ttf" };
    const yahei = FallbackFile{ .file = "msyh.ttc", .bold = "msyhbd.ttc" };
    const yugothic = FallbackFile{ .file = "YuGothR.ttc", .bold = "YuGothB.ttc" };
    const pgothic = FallbackFile{ .file = "msgothic.ttc", .index = 2 };
    if (engine.isEmojiPresentation(cp)) return &.{ emoji, symbol };
    if (engine.isTextEmoji(cp)) return &.{ symbol, emoji };
    return switch (cp) {
        0xFFFD => &.{tahoma},
        0x2190...0x21FF, 0x2200...0x23FF, 0x25A0...0x25FF, 0x27C0...0x27EF, 0x2900...0x2AFF, 0x1D400...0x1D7FF => &.{ cambria_math, symbol },
        0x2460...0x24FF => &.{ pgothic, symbol },
        0x2600...0x27BF, 0x2B00...0x2BFF => &.{symbol},
        0x1F000...0x1FAFF => &.{ emoji, symbol },
        0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF => &.{malgun},
        0x3040...0x30FF, 0x31F0...0x31FF => &.{ yugothic, yahei },
        0x2E80...0x2FDF, 0x3000...0x303F, 0x3190...0x31EF, 0x3200...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x2FFFF => &.{yahei},
        else => &.{},
    };
}
