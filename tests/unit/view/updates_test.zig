//! Tests of the View's updates over time (src/view/updates.zig): CSS
//! animations and transitions, and the styles their frames keep.

const std = @import("std");
const limn = @import("limn");
const testing = std.testing;
const text_mod = limn.text;
const support = @import("support.zig");
const testView = support.testView;
const expectFresh = support.expectFresh;
const expectFreshStyles = support.expectFreshStyles;
const groupOpacity = support.groupOpacity;

test "finished animations stop the clock" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>@keyframes a{from{opacity:0}} div{height:10px;background:red;animation:a 0.3s linear}</style><div></div>");
    defer v.deinit();
    v.setTime(1);
    _ = try v.frame();
    try testing.expect(v.animating());
    v.setTime(1.15);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.5), groupOpacity(v).?, 0.01);
    // Past its end: one more frame shows the element as it is, then
    // nothing changes with time.
    v.setTime(1.5);
    _ = try v.frame();
    try testing.expect(groupOpacity(v) == null);
    try testing.expect(!v.animating());
    v.setTime(2);
    const f = try v.frame();
    try testing.expect(!f.full and f.damage.len == 0);
    try testing.expect(v.nextWake() == null);
}

test "fading an element in doesn't style what's below it again each frame" {
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(testing.allocator);
    try html.appendSlice(testing.allocator, "<style>@keyframes a{from{opacity:0;transform:translateY(16px)}} #p{animation:a 1s linear} span{color:red}</style><div id=p>");
    for (0..500) |_| try html.appendSlice(testing.allocator, "<div><span>text</span></div>");
    try html.appendSlice(testing.allocator, "</div>");
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, html.items);
    defer v.deinit();
    v.setTime(1);
    _ = try v.frame();
    const before = v.chainBytes().chain;
    for (0..20) |i| {
        v.setTime(1.1 + @as(f64, @floatFromInt(i)) * 0.01);
        _ = try v.frame();
    }
    try testing.expectApproxEqAbs(@as(f32, 0.29), groupOpacity(v).?, 0.01);
    // (Each frame's own table of styles, and little more: a style for each
    // of the 1000 elements would be about a megabyte a frame.)
    try testing.expect(v.chainBytes().chain - before < 4 << 20);
}

test "what says opacity: inherit follows an animation above it" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>@keyframes a{from{opacity:0}} #p{animation:a 1s linear} #c{opacity:inherit}</style><div id=p><div id=c>x</div></div>");
    defer v.deinit();
    v.setTime(1);
    _ = try v.frame();
    v.setTime(1.5);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.5), v.styles().?.get(v.elementById("c").?).?.opacity, 0.01);
}

test "what's inherited from an animated element still follows it" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>@keyframes a{from{color:rgb(0,0,0)}to{color:rgb(200,0,0)}} #p{animation:a 1s linear}</style><div id=p><div id=c>x</div></div>");
    defer v.deinit();
    v.setTime(1);
    _ = try v.frame();
    v.setTime(1.5);
    _ = try v.frame();
    try testing.expect(v.styles().?.get(v.elementById("c").?).?.color.c[0] > 50);
}

test "a delayed animation wakes the host when it starts" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>@keyframes a{from{opacity:0}} div{height:10px;background:red;animation:a 1s linear 2s}</style><div></div>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try testing.expect(!v.animating());
    try testing.expectApproxEqAbs(@as(f64, 2), v.nextWake().?, 1e-9);
    v.setTime(2.5);
    _ = try v.frame();
    try testing.expect(v.animating());
    try testing.expectApproxEqAbs(@as(f32, 0.5), groupOpacity(v).?, 0.01);
}

test "animations in display:none subtrees don't run, and restart when shown" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>@keyframes a{from{opacity:0}} .hide{display:none} p{height:10px;background:red;animation:a 1s linear}</style><div id=d class=hide><p></p></div>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try testing.expect(!v.animating());
    v.setTime(5);
    _ = try v.frame();
    try testing.expect(!v.animating());
    // Shown: the animation starts now.
    try v.setAttribute(v.elementById("d").?, "class", "");
    _ = try v.frame();
    try testing.expect(v.animating());
    v.setTime(5.5);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.5), groupOpacity(v).?, 0.01);
    // Hidden again: it stops.
    try v.setAttribute(v.elementById("d").?, "class", "hide");
    _ = try v.frame();
    try testing.expect(!v.animating());
}

test "an element's own animation restarts each time it's shown again" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>@keyframes a{from{opacity:0}} p{display:none;height:10px;background:red;animation:a 1s linear} p.on{display:block}</style><p id=p></p>");
    defer v.deinit();
    const p = v.elementById("p").?;
    v.setTime(0);
    _ = try v.frame();
    try testing.expect(!v.animating());
    try v.setAttribute(p, "class", "on");
    _ = try v.frame();
    try testing.expect(v.animating());
    v.setTime(2);
    _ = try v.frame();
    try testing.expect(!v.animating());
    try v.setAttribute(p, "class", "");
    _ = try v.frame();
    v.setTime(5);
    _ = try v.frame();
    // Shown again: it starts again, from the start.
    try v.setAttribute(p, "class", "on");
    _ = try v.frame();
    try testing.expect(v.animating());
    v.setTime(5.5);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.5), groupOpacity(v).?, 0.01);
}

test "an element shown in a frame that also inserts beside it: the animations below it start" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>@keyframes pulse{50%{opacity:.5}} .bar{display:none} .bar.on{display:flex} .bar.on .mic{animation:pulse 1s infinite}</style><div id=w><div class=bar id=b><span class=mic>m</span></div></div>");
    defer v.deinit();
    const b = v.elementById("b").?;
    v.setTime(0);
    _ = try v.frame();
    try testing.expect(!v.animating());
    // (Inserting restyles the parent's children with the new class
    // already: the change must still be seen.)
    try v.setAttribute(b, "class", "bar on");
    try v.appendChild(v.elementById("w").?, try v.createElement("i"));
    _ = try v.frame();
    try testing.expect(v.animating());
    try v.setAttribute(b, "class", "bar");
    _ = try v.frame();
    try testing.expect(!v.animating());
    v.setTime(3);
    try v.setAttribute(b, "class", "bar on");
    try v.appendChild(v.elementById("w").?, try v.createElement("i"));
    _ = try v.frame();
    try testing.expect(v.animating());
}

test "inserted elements' animations run, and removed ones' stop" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>@keyframes a{from{opacity:0}} @keyframes spin{to{opacity:0.5}} p{height:10px;background:red;animation:a 1s linear} i{display:block;height:10px;animation:spin 1s infinite}</style><div id=d></div>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try testing.expect(!v.animating());
    // (Inserted while nothing else changes.)
    const p = try v.createElement("p");
    try v.appendChild(v.elementById("d").?, p);
    const i = try v.createElement("i");
    try v.appendChild(p, i);
    v.setTime(1);
    _ = try v.frame();
    try testing.expect(v.animating());
    v.setTime(1.5);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.5), groupOpacity(v).?, 0.01);
    // Removed: nothing moves (the inner one would forever).
    try v.remove(p);
    v.setTime(1.6);
    _ = try v.frame();
    try testing.expect(!v.animating());
    try testing.expect(v.nextWake() == null);
}

test "preferences change what media queries match" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>@keyframes a{from{opacity:0}} p{height:10px;background:red;animation:a 1s linear} @media (prefers-reduced-motion: reduce){p{animation:none}} @media (prefers-color-scheme: dark){p{background:blue}}</style><p id=p></p>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try testing.expect(v.animating());
    v.setPreferences(true, true);
    v.setTime(0.1);
    _ = try v.frame();
    try testing.expect(!v.animating());
    const s = v.kept.?.styles.get(v.elementById("p").?).?;
    try testing.expectEqual(@as(f32, 255), s.background_color.c[2]);
}

test "pseudo-element animations run" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>@keyframes a{from{opacity:0}} div::before{content:'';display:block;height:10px;background:red;animation:a 1s linear}</style><div></div>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try testing.expect(v.animating());
    v.setTime(0.5);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.5), groupOpacity(v).?, 0.01);
    v.setTime(0.75);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.75), groupOpacity(v).?, 0.01);
    try expectFresh(v);
    v.setTime(2);
    _ = try v.frame();
    try testing.expect(groupOpacity(v) == null);
    try testing.expect(!v.animating());
}

test "a modal dialog's backdrop animates" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>@keyframes fade{from{opacity:0}} dialog::backdrop{background:rgba(0,0,0,.5);animation:fade 1s linear}</style><dialog id=d>hi</dialog>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try v.showModal(v.elementById("d").?);
    _ = try v.frame();
    try testing.expect(v.animating());
    v.setTime(0.5);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.5), groupOpacity(v).?, 0.01);
    v.setTime(1.5);
    _ = try v.frame();
    try testing.expect(groupOpacity(v) == null);
    try testing.expect(!v.animating());
}

test "pseudo-element transitions run" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>div::after{content:'';display:block;height:10px;background:red;transition:opacity 1s linear} .o::after{opacity:0}</style><div id=d></div>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try v.setAttribute(v.elementById("d").?, "class", "o");
    _ = try v.frame();
    try testing.expect(v.animating());
    v.setTime(0.25);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.75), groupOpacity(v).?, 0.01);
    v.setTime(2);
    _ = try v.frame();
    try testing.expect(!v.animating());
}

test "transform and opacity animations repaint without a new list" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>@keyframes a{from{opacity:0;transform:translateY(10px)}} body{margin:0} div{height:10px;background:red;animation:a 1s linear} p{height:10px}</style><div></div><p>text</p>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    for (1..5) |i| {
        v.setTime(@as(f64, @floatFromInt(i)) * 0.1);
        const f = try v.frame();
        try testing.expect(!f.full);
        try testing.expect(f.damage.len > 0);
    }
    try expectFresh(v);
}

test "animations keep their timing when transitions end" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>@keyframes spin{from{opacity:0}} #a{height:10px;background:red;animation:spin 10s linear} #b{height:10px;background:blue;transition:opacity 0.1s linear,transform 0.1s linear} .o{opacity:0.5;transform:translateX(5px)}</style><div id=a></div><div id=b></div>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    // Transitions start and end (their values go), others start after.
    for (0..4) |k| {
        try v.setAttribute(v.elementById("b").?, "class", if (k % 2 == 0) "o" else "");
        v.setTime(@as(f64, @floatFromInt(k)) + 0.05);
        _ = try v.frame();
        v.setTime(@as(f64, @floatFromInt(k)) + 0.5);
        _ = try v.frame();
    }
    try expectFresh(v);
    // The animation is where its own clock says (not started over).
    v.setTime(5);
    _ = try v.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.5), groupOpacity(v).?, 0.01);
}

test "one change starting transitions on many elements" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try buf.appendSlice(testing.allocator, "<style>div{height:2px;opacity:1;transition:opacity 1s linear} .o div{opacity:0}</style><section id=s>");
    for (0..40) |_| try buf.appendSlice(testing.allocator, "<div></div>");
    try buf.appendSlice(testing.allocator, "</section>");
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, buf.items);
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try v.setAttribute(v.elementById("s").?, "class", "o");
    _ = try v.frame();
    v.setTime(0.5);
    _ = try v.frame();
    v.setTime(2);
    _ = try v.frame();
    try testing.expect(!v.animating());
}

const anim_test_page =
    \\<style>
    \\@keyframes a { 0% { opacity: .2; transform: translateX(0) } 30% { opacity: 1; animation-timing-function: steps(3) } 70% { transform: translateX(20px) rotate(10deg) } 100% { opacity: .5 } }
    \\@keyframes b { from { background-color: rgb(0,0,255) } to { background-color: rgb(255,0,0); width: 80px } }
    \\@keyframes c { to { margin-left: 30px } }
    \\@keyframes d { 50% { border-left-width: 1em; color: rgb(0,90,0) } }
    \\body { margin: 0; color: rgb(10,10,10) }
    \\.hot { color: rgb(200,0,0); font-size: 20px }
    \\div { height: 10px; width: 40px }
    \\#x { animation: a 1s ease-in-out infinite alternate, b 0.7s linear -0.2s 3 both }
    \\#y { animation: c 0.5s cubic-bezier(.3,1.5,.6,1) infinite; animation-composition: add; margin-left: 5px; transition: color 0.4s linear }
    \\#z { animation: a 0.8s linear 0.3s 2 forwards, d 0.9s ease infinite; border: 2px solid currentColor }
    \\#z:hover { height: 16px }
    \\#w { transition: width 0.3s ease, opacity 0.3s }
    \\.wide { width: 90px; opacity: .5 }
    \\.alt { background: rgb(0,128,0); height: 14px; animation-duration: 0.6s, 0.9s }
    \\#q { animation: b 1s linear infinite }
    \\#q::before { content: 'q'; animation: a 1s linear infinite }
    \\#i { animation: a 1s linear infinite }
    \\#i span { opacity: inherit; color: inherit }
    \\</style>
    \\<div id=p><div id=x></div><div id=y>t</div><div id=z><div id=zz>u</div></div></div><div id=w></div><div id=q></div><div id=o></div><div id=i><span>s</span></div>
;

test "animation frames styled from the animation cache equal a computation from scratch" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, anim_test_page);
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try expectFreshStyles(v);
    const p = v.elementById("p").?;
    const x = v.elementById("x").?;
    const y = v.elementById("y").?;
    const z = v.elementById("z").?;
    const w = v.elementById("w").?;
    const o = v.elementById("o").?;
    var t: f64 = 0;
    var step: usize = 0;
    while (t < 3.2) : (step += 1) {
        t += if (step % 3 == 0) 0.016 else 0.071;
        switch (step) {
            // A parent's inherited values change under the animations.
            5 => try v.setAttribute(p, "class", "hot"),
            // Transitions start and run beside them.
            8 => try v.setAttribute(w, "class", "wide"),
            // An animated element's own cascade changes.
            12 => try v.setAttribute(x, "class", "alt"),
            15 => v.setState(.{ .hover = z }),
            // An animated element moves in the document.
            19 => {
                try v.remove(y);
                try v.appendChild(o, y);
            },
            23 => v.setState(.{}),
            26 => try v.setAttribute(p, "class", ""),
            30 => try v.setAttribute(w, "class", ""),
            33 => try v.removeAttribute(x, "class"),
            37 => {
                try v.remove(y);
                try v.insertBefore(p, y, z);
            },
            else => {},
        }
        v.setTime(t);
        _ = try v.frame();
        try expectFresh(v);
        try expectFreshStyles(v);
    }
    // (The cache was used, and not for everything: #q has a pseudo-element.)
    try testing.expect(v.anim_cache.hits > 50);
    try testing.expect(v.anim_cache.get(v.elementById("q").?) == null);
    try testing.expect(v.anim_cache.get(x) != null);
}

test "the animation cache survives starting over and follows the root" {
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(testing.allocator);
    try html.appendSlice(testing.allocator, "<style>@keyframes a{from{opacity:.1;margin-left:2rem}to{opacity:.9;margin-left:0}} @keyframes r{to{color:rgb(0,0,200)}} html{animation:r 0.3s linear 0.4s 1} .big{font-size:24px} p{margin:0;height:4px;background:currentColor;animation:a 0.5s linear infinite alternate}</style>");
    for (0..40) |_| try html.appendSlice(testing.allocator, "<p></p>");
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, html.items);
    defer v.deinit();
    // (Starts over every few frames.)
    const saved = limn.view.max_chain;
    limn.view.max_chain = 3;
    defer limn.view.max_chain = saved;
    v.setTime(0);
    _ = try v.frame();
    for (1..40) |i| {
        if (i == 13) try v.setAttribute(v.doc.documentElement().?, "class", "big");
        if (i == 27) try v.removeAttribute(v.doc.documentElement().?, "class");
        v.setTime(@as(f64, @floatFromInt(i)) * 0.033);
        _ = try v.frame();
        try expectFresh(v);
        try expectFreshStyles(v);
    }
    try testing.expect(v.stats.full_styles > 3);
    try testing.expect(v.anim_cache.hits > 0);
}

test "animation frames' styles are let go of as later frames replace them" {
    // (Animations that never end, one holding still for half its cycle, and
    // a transition: 10 s of frames.)
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>@keyframes a{from{opacity:.2;transform:translateX(0)}to{opacity:1;transform:translateX(30px)}} @keyframes h{0%,50%{opacity:.3}100%{opacity:1}} p{margin:0;height:6px;background:green;animation:a 0.7s linear infinite alternate} #h{animation:h 0.9s linear infinite} #t{animation:none;transition:translate 2s linear} #t.on{translate:40px 0}</style><p></p><p></p><p id=h></p><p id=t></p>");
    defer v.deinit();
    v.setTime(0);
    _ = try v.frame();
    try v.setAttribute(v.elementById("t").?, "class", "on");
    var longest: usize = 0;
    for (1..600) |i| {
        v.setTime(@as(f64, @floatFromInt(i)) / 60.0);
        _ = try v.frame();
        longest = @max(longest, v.kept_chain.items.len);
        if (i % 7 == 0) {
            try expectFresh(v);
            try expectFreshStyles(v);
        }
    }
    // (Nothing started over, and the chain stayed short.)
    try testing.expectEqual(@as(u32, 1), v.stats.full_styles);
    try testing.expect(v.stats.styles_dropped > 500);
    try testing.expect(longest < 40);
}
