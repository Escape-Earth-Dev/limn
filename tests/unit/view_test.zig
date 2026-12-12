//! Tests of the View (src/view.zig, src/view/): frames, updates, input,
//! bindings and the top layer, through its public API.

const std = @import("std");
const limn = @import("limn");
const testing = std.testing;
const View = limn.View;
const Node = limn.Node;
const Hit = limn.view.Hit;
const State = limn.view.State;
const ReplaceText = limn.view.ReplaceText;
const input = limn.view.input;
const bind = limn.bind;
const paint = limn.paint;
const text_mod = limn.text;
const support = @import("view/support.zig");
const testView = support.testView;
const expectFresh = support.expectFresh;

test "a view's frames follow DOM changes" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>p{margin:4px} .big{font-size:30px} .red{color:red}</style><p id=a>Hello</p><p id=b>World</p>");
    defer v.deinit();
    const f0 = try v.frame();
    try testing.expect(f0.full);
    const body = v.doc.body().?;
    const pa = body.first_child.?;
    // Nothing changed: an empty frame.
    const f1 = try v.frame();
    try testing.expect(!f1.full and f1.damage.len == 0);
    // Text.
    try v.setText(pa.first_child.?, "Hello there, a longer text");
    _ = try v.frame();
    try expectFresh(v);
    // A class that only recolors: painted in place.
    try v.setAttribute(pa, "class", "red");
    const f2 = try v.frame();
    try testing.expect(!f2.full);
    try testing.expect(f2.damage.len > 0);
    try expectFresh(v);
    // A class that changes layout.
    try v.setAttribute(pa, "class", "big");
    _ = try v.frame();
    try expectFresh(v);
    // Insert and remove.
    const p = try v.createElement("p");
    try v.appendChild(p, try v.createText("New"));
    try v.appendChild(body, p);
    _ = try v.frame();
    try expectFresh(v);
    try v.remove(pa);
    _ = try v.frame();
    try expectFresh(v);
    // A new style sheet text.
    const style = v.doc.documentElement().?.first_child.?.first_child.?;
    try testing.expect(style.isHtml(.style));
    try v.setText(style.first_child.?, "p{margin:10px;color:blue}");
    _ = try v.frame();
    try expectFresh(v);
}

test "a view's hover state recolors in place" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>a:hover{color:red} div{padding:2px}</style><div><a id=x>link</a></div><div>other</div>");
    defer v.deinit();
    _ = try v.frame();
    const a = v.doc.body().?.first_child.?.first_child.?;
    v.setState(.{ .hover = a });
    const f = try v.frame();
    try testing.expect(!f.full);
    try testing.expect(f.damage.len > 0);
    try testing.expect(v.stats.paint_only == 1);
    try expectFresh(v);
    v.setState(.{});
    _ = try v.frame();
    try expectFresh(v);
}

test "hit testing finds the topmost element" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>body{margin:0} #a{width:100px;height:50px;background:red} #b{position:absolute;left:20px;top:10px;width:30px;height:20px;background:blue} #c{pointer-events:none;position:absolute;left:60px;top:0;width:40px;height:40px} #d{width:100px;height:40px;border-radius:20px;background:green}</style><div id=a></div><div id=b></div><div id=c></div><div id=d></div>");
    defer v.deinit();
    _ = try v.frame();
    const id = struct {
        fn of(h: ?Hit) []const u8 {
            const x = h orelse return "none";
            return x.element.asElement().?.getAttribute("id") orelse x.element.asElement().?.local_name;
        }
    }.of;
    try testing.expectEqualStrings("a", id(v.hitTest(5, 5)));
    try testing.expectEqualStrings("b", id(v.hitTest(25, 15)));
    // pointer-events: none lets the point through.
    try testing.expectEqualStrings("a", id(v.hitTest(70, 5)));
    // Rounded corners.
    try testing.expectEqualStrings("d", id(v.hitTest(50, 70)));
    try testing.expectEqualStrings("body", id(v.hitTest(2, 52)));
}

test "long chains of changes start over" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<p>x</p>");
    defer v.deinit();
    _ = try v.frame();
    const t = v.doc.body().?.first_child.?.first_child.?;
    var buf: [32]u8 = undefined;
    for (0..200) |i| {
        try v.setText(t, try std.fmt.bufPrint(&buf, "text {d}", .{i}));
        _ = try v.frame();
    }
    try testing.expect(v.kept_chain.items.len < limn.view.max_chain + 1);
    try expectFresh(v);
}

test "modal dialogs and popovers enter the top layer" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>body{margin:0} #b{width:100px;height:30px}</style><button id=b>open</button><dialog id=d><button id=x>x</button></dialog><div id=p popover>pop</div>");
    defer v.deinit();
    _ = try v.frame();
    const b = v.elementById("b").?;
    const d = v.elementById("d").?;
    _ = try v.focusElement(b);
    try v.showModal(d);
    _ = try v.frame();
    try expectFresh(v);
    // The focus moved in; the rest is inert; the backdrop covers the page.
    try testing.expectEqual(v.elementById("x").?, v.focused().?);
    try testing.expectEqual(d, v.hitTest(5, 5).?.element);
    try testing.expect(v.hitTest(5, 5).?.backdrop);
    try testing.expect(!try v.focusElement(b));
    try v.closeDialog(d, "done");
    _ = try v.frame();
    try expectFresh(v);
    try testing.expectEqual(b, v.focused().?);
    try testing.expectEqual(b, v.hitTest(5, 5).?.element);
    var saw_close = false;
    for (v.events()) |e| if (e.type == .close and e.target == d) {
        saw_close = true;
    };
    try testing.expect(saw_close);
    const p = v.elementById("p").?;
    try v.showPopover(p);
    _ = try v.frame();
    try expectFresh(v);
    try testing.expect(v.doc.topLayerKind(p) == .popover);
    try v.togglePopover(p);
    _ = try v.frame();
    try testing.expect(v.doc.topLayerKind(p) == null);
    try expectFresh(v);
}

test "bindings follow the model and report edits" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>body{margin:0} .on{color:red}</style><p id=t data-text=user.name>x</p><input id=i data-model=user.email><input id=c type=checkbox data-model=prefs.news><div id=d data-visible=cart.open data-class=\"on:cart.open, off:!cart.open\">cart</div><button id=b data-enabled=form.valid data-action=save>Save</button>");
    defer v.deinit();
    _ = try v.frame();
    const list = try v.bindings();
    try testing.expectEqual(@as(usize, 8), list.len);
    try testing.expectEqual(@as(usize, 1), try v.setBinding("user.name", .{ .text = "Ann" }));
    try testing.expectEqual(@as(usize, 1), try v.setBinding("user.email", .{ .text = "ann@example.com" }));
    try testing.expectEqual(@as(usize, 1), try v.setBinding("prefs.news", .{ .boolean = true }));
    try testing.expectEqual(@as(usize, 3), try v.setBinding("cart.open", .{ .boolean = false }));
    try testing.expectEqual(@as(usize, 1), try v.setBinding("form.valid", .{ .number = 0 }));
    _ = try v.frame();
    try expectFresh(v);
    const t = v.elementById("t").?;
    try testing.expectEqualStrings("Ann", t.first_child.?.textData());
    try testing.expectEqualStrings("ann@example.com", v.controlValue(v.elementById("i").?));
    try testing.expect(v.elementById("c").?.asElement().?.isChecked());
    const d = v.elementById("d").?.asElement().?;
    try testing.expect(d.hasAttribute("hidden"));
    try testing.expectEqualStrings("off", d.getAttribute("class").?);
    try testing.expect(v.elementById("b").?.asElement().?.hasAttribute("disabled"));
    // The user types: a model event with the key and the value.
    _ = try v.focusElement(v.elementById("i").?);
    try v.input(.{ .text = "!" });
    _ = try v.frame();
    var saw = false;
    for (v.events()) |e| if (e.type == .model) {
        try testing.expectEqualStrings("user.email", e.value);
        try testing.expectEqualStrings("ann@example.com!", e.data.?);
        saw = true;
    };
    try testing.expect(saw);
    // Mistakes are reported.
    var problems = try bind.validate(testing.allocator, try v.bindings());
    defer problems.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), problems.items.len);
}

test "a button the author gave a background or border is drawn as its CSS box" {
    // Untouched buttons, input buttons and disabled buttons keep the native look.
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<button>native</button><input type=button value=native><button disabled>native</button><button style=\"background:#123456\">filled</button><button style=\"border:1px solid #654321\">bordered</button>");
    defer v.deinit();
    const f = try v.frame();
    var native: usize = 0;
    var filled = false;
    var bordered = false;
    for (f.list.commands) |c| switch (c) {
        .control => |ctl| if (ctl.kind == .button) {
            native += 1;
        },
        .rect => |r| if (r.color.r == 0x12 and r.color.g == 0x34 and r.color.b == 0x56) {
            filled = true;
        },
        .border => |b| if (b.sides[0].color.r == 0x65 and b.sides[0].color.g == 0x43 and b.sides[0].color.b == 0x21) {
            bordered = true;
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 3), native);
    try testing.expect(filled);
    try testing.expect(bordered);
}

test "a bound select shows the option with the model's value" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<select id=s data-model=prefs.size><option value=s>Small</option><option value=m>Medium</option><option>Large</option></select>");
    defer v.deinit();
    _ = try v.frame();
    const s = v.elementById("s").?;
    try testing.expectEqualStrings("s", v.controlValue(s));
    _ = try v.setBinding("prefs.size", .{ .text = "m" });
    _ = try v.frame();
    try expectFresh(v);
    try testing.expectEqualStrings("m", v.controlValue(s));
    // An option without a value attribute is matched by its text.
    _ = try v.setBinding("prefs.size", .{ .text = "Large" });
    try testing.expectEqualStrings("Large", v.controlValue(s));
}

test "input method edits replace what changed" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<input id=i value=\"teh cat\"><input id=m maxlength=4><button id=b>b</button>");
    defer v.deinit();
    _ = try v.frame();
    try testing.expect(v.textInputState() == null);
    const i = v.elementById("i").?;
    _ = try v.focusElement(i);
    var st = v.textInputState().?;
    try testing.expectEqual(i, st.field);
    try testing.expectEqualStrings("teh cat", st.value);
    // A click puts the caret after "teh"; the state follows.
    const f = try v.doc.formState(i);
    f.selection_start = 3;
    f.selection_end = 3;
    st = v.textInputState().?;
    try testing.expectEqual(@as(u32, 3), st.selection_start);
    // Autocorrect: "teh" becomes "the", the caret after it.
    try v.input(.{ .replace_text = .{ .start = 0, .end = 3, .text = "the", .selection_start = 3, .selection_end = 3 } });
    _ = try v.frame();
    try testing.expectEqualStrings("the cat", v.controlValue(i));
    try testing.expectEqual(@as(u32, 3), f.selection_start);
    var saw = false;
    for (v.events()) |e| if (e.type == .input) {
        try testing.expectEqual(.insertReplacementText, e.input_type);
        try testing.expectEqualStrings("the", e.data.?);
        saw = true;
    };
    try testing.expect(saw);
    // Deleting; a selection alone; multi-byte text (offsets inside a code
    // point go back to its start).
    try v.input(.{ .replace_text = .{ .start = 1, .end = 2, .text = "", .selection_start = 1, .selection_end = 1 } });
    try testing.expectEqualStrings("te cat", v.controlValue(i));
    try v.input(.{ .replace_text = .{ .start = 0, .end = 0, .text = "", .selection_start = 0, .selection_end = 6 } });
    try testing.expectEqual(@as(u32, 0), f.selection_start);
    try testing.expectEqual(@as(u32, 6), f.selection_end);
    try v.input(.{ .replace_text = .{ .start = 5, .end = 6, .text = "f\u{e9}", .selection_start = 7, .selection_end = 7 } });
    try testing.expectEqualStrings("te caf\u{e9}", v.controlValue(i));
    try testing.expectEqual(@as(u32, 6), f.selection_start);
    // A whole-text report, as Android's keyboards make.
    st = v.textInputState().?;
    const r = ReplaceText.between(st.value, st.selection_start, "te caf\u{e9}s", 9, 9);
    try v.input(.{ .replace_text = r });
    try testing.expectEqualStrings("te caf\u{e9}s", v.controlValue(i));
    try testing.expectEqual(@as(u32, 9), f.selection_start);
    // What the field refuses (maxlength) leaves the caret after what went
    // in, for the host to read back.
    const m = v.elementById("m").?;
    _ = try v.focusElement(m);
    try v.input(.{ .replace_text = .{ .start = 0, .end = 0, .text = "abcdef", .selection_start = 6, .selection_end = 6 } });
    st = v.textInputState().?;
    try testing.expectEqualStrings("abcd", st.value);
    try testing.expectEqual(@as(u32, 4), st.selection_start);
    // Not a text field.
    _ = try v.focusElement(v.elementById("b").?);
    try testing.expect(v.textInputState() == null);
}

test "hover and press under :has() restyle what they change, paint-only" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>.card{border:1px solid #ccc;padding:2px} .card:hover{border-color:blue} .card:has(.star:hover){background:#ffe}" ++
        " .cards:has(.card:hover) .card:not(:hover) .meta{color:gray} .cards:not(:has(.card:hover)) h3{color:green} .cards:has(> .card:hover) p{color:red}" ++
        " .star{border:0;background:#eee} .star:hover{background:#fd8} .star:active{background:#fa0} button:active{color:red}</style>" ++
        "<div class=cards><div class=card id=a><div class=meta>m <button class=star id=sa>s</button></div><h3>A</h3><p>p</p></div>" ++
        "<div class=card id=b><div class=meta>m <button class=star id=sb>s</button></div><h3>B</h3></div><div class=card id=c><button id=n>n</button></div></div><p id=out>x</p>");
    defer v.deinit();
    _ = try v.frame();
    const relayouts = v.stats.relayouts;
    for ([_]?[]const u8{ "sa", "sb", "b", "c", "sa", null, "sb", "out", "a" }) |id| {
        v.setState(.{ .hover = if (id) |i| v.elementById(i) else null });
        _ = try v.frame();
        try expectFresh(v);
    }
    // Pressed and released: the buttons' backgrounds (styled, native) change
    // without a layout.
    for ([_][]const u8{ "sb", "n" }) |id| {
        const el = v.elementById(id).?;
        v.setState(.{ .hover = el, .active = el });
        _ = try v.frame();
        try expectFresh(v);
        v.setState(.{ .hover = el });
        _ = try v.frame();
        try expectFresh(v);
    }
    try testing.expectEqual(relayouts, v.stats.relayouts);
}

test "replaced ranges turn the previous list into the new one" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>a:hover{color:red} b:hover{color:blue} div{padding:2px} div:hover{background:#eee}</style><div><a id=x>link</a> <b id=y>bold</b></div><div>other</div>");
    defer v.deinit();
    _ = try v.frame();
    var copy: std.ArrayList(paint.Command) = .empty;
    defer copy.deinit(testing.allocator);
    try copy.appendSlice(testing.allocator, v.displayList().?.commands);
    for ([_]?[]const u8{ "x", "y", null, "x" }) |id| {
        v.setState(.{ .hover = if (id) |i| v.elementById(i) else null });
        const f = try v.frame();
        try testing.expect(!f.full and !f.rewritten);
        try testing.expect(f.replaced.len > 0);
        // (Applied from the last part, so earlier indices stay valid.)
        var k = f.replaced.len;
        while (k > 0) {
            k -= 1;
            const r = f.replaced[k];
            try copy.replaceRange(testing.allocator, r.old_start, r.old_end - r.old_start, f.list.commands[r.new_start..r.new_end]);
        }
        try testing.expectEqual(f.list.commands.len, copy.items.len);
        for (copy.items, f.list.commands) |a, b| try testing.expect(paint.sameCommand(a, b));
    }
}

test "text that fits where the text was is painted again in place" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>body{margin:0} .row{display:flex;height:20px} .c{width:100px;height:20px} .pill{color:green} .late{color:red} .k{width:120px} .k small{display:block}</style>" ++
        "<div class=row><div class=c id=a>12.50</div><div class=c><span id=p class=pill>ok</span></div><div class=c>kept</div></div>" ++
        "<div class=row><div class=c>other</div></div><div class=k><small>label</small><b id=n>100</b> <i>up</i></div><p id=w>wraps</p>");
    defer v.deinit();
    _ = try v.frame();
    var copy: std.ArrayList(paint.Command) = .empty;
    defer copy.deinit(testing.allocator);
    try copy.appendSlice(testing.allocator, v.displayList().?.commands);
    const a = v.elementById("a").?;
    const p = v.elementById("p").?;
    const n = v.elementById("n").?;
    // A cell's text, a pill's text with its class (paint-only), and text
    // in an anonymous block beside a block: the layout comes out with
    // every box where it was.
    const Step = struct { el: *Node, text: []const u8, class: ?[]const u8 = null };
    for ([_]Step{ .{ .el = a, .text = "99.75" }, .{ .el = p, .text = "late", .class = "pill late" }, .{ .el = n, .text = "250" }, .{ .el = a, .text = "1.00" } }) |s| {
        const builds = v.stats.list_builds;
        try v.setTextContent(s.el, s.text);
        if (s.class) |c| try v.setAttribute(s.el, "class", c);
        const f = try v.frame();
        try testing.expect(!f.full and !f.rewritten);
        try testing.expect(f.damage.len > 0 and f.replaced.len > 0);
        try testing.expectEqual(builds, v.stats.list_builds);
        try expectFresh(v);
        // (The replaced ranges turn the list before into this one.)
        var k = f.replaced.len;
        while (k > 0) {
            k -= 1;
            const r = f.replaced[k];
            try copy.replaceRange(testing.allocator, r.old_start, r.old_end - r.old_start, f.list.commands[r.new_start..r.new_end]);
        }
        try testing.expectEqual(f.list.commands.len, copy.items.len);
        for (copy.items, f.list.commands) |x, y| try testing.expect(paint.sameCommand(x, y));
    }
    // Hover still finds the boxes built since (their runs follow them).
    v.setState(.{ .hover = p });
    _ = try v.frame();
    try expectFresh(v);
    v.setState(.{});
    // Text that changes the height of its block moves what follows: the
    // list is built again.
    const builds = v.stats.list_builds;
    try v.setTextContent(v.elementById("w").?, "a much longer text that wraps onto several lines in a viewport this narrow, and so makes the paragraph taller than it was");
    const f = try v.frame();
    try testing.expect(f.full);
    try testing.expectEqual(builds + 1, v.stats.list_builds);
    try expectFresh(v);
}

test "class changes restyle what their selectors reach" {
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(testing.allocator);
    try html.appendSlice(testing.allocator, "<style>.box:has(.x){color:red} .box:has(.x) .t{background:blue} .box:not(:has(.y)) .u{color:green} " ++
        ".on + .row{border-top:2px solid red} .on .d{color:red} .sel ~ .row .d{font-weight:bold} .panel{display:none} .panel.show{display:block} .a .b{color:#333} [class~=tok]{outline:1px solid red}</style>" ++
        "<div class=box id=b1><span id=s1>one</span><span class=t>t</span><span class=u>u</span></div><div class=box><span class=x>x</span><span class=t>t</span></div>" ++
        "<div class='panel a' id=pn>");
    for (0..200) |_| try html.appendSlice(testing.allocator, "<div class=row><span class='d b'>cell</span></div>");
    try html.appendSlice(testing.allocator, "</div><div id=rows>");
    for (0..50) |i| {
        var buf: [64]u8 = undefined;
        try html.appendSlice(testing.allocator, try std.fmt.bufPrint(&buf, "<div class=row id=r{d}><span class=d>cell</span></div>", .{i}));
    }
    try html.appendSlice(testing.allocator, "</div>");
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, html.items);
    defer v.deinit();
    _ = try v.frame();
    const Step = struct { id: []const u8, class: []const u8 };
    for ([_]Step{
        // Inside :has() (and :not(:has())): the anchors above.
        .{ .id = "s1", .class = "x" },                    .{ .id = "s1", .class = "y" },            .{ .id = "s1", .class = "" },
        // The next sibling; descendants; every later sibling.
        .{ .id = "r3", .class = "row on" },               .{ .id = "r3", .class = "row" },          .{ .id = "r7", .class = "row sel" },
        .{ .id = "r7", .class = "row" },
        // A class only in subject compounds on an element with much below
        // it; an attribute selector on class; a class no selector names.
                         .{ .id = "pn", .class = "panel a show" }, .{ .id = "pn", .class = "panel a show tok" },
        .{ .id = "pn", .class = "panel a show nothing" }, .{ .id = "pn", .class = "panel show" },   .{ .id = "pn", .class = "panel a" },
    }) |s| {
        try v.setAttribute(v.elementById(s.id).?, "class", s.class);
        _ = try v.frame();
        try expectFresh(v);
    }
    // Never by computing everything again.
    try testing.expectEqual(@as(u32, 1), v.stats.full_styles);
}

test "a state inside :not() or :is() restyles what it reaches" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>.card:not(:hover) .meta{color:gray} .card:not(:focus-within) .hint{color:blue} " ++
        ".wrap:is(.x, :hover) .m{font-weight:bold} :is(:hover > *) > .deep{color:red} .card:not(:hover) + .card .meta{background:#eee}</style>" ++
        "<div id=top><div class=card id=c1><span class=meta id=m1>m</span><input id=i1><span class=hint>h</span></div>" ++
        "<div class=card id=c2><span class=meta>m</span><span class=hint>h</span></div></div>" ++
        "<div class=wrap id=w><p id=p><span class=deep>d</span><span class=m>m</span></p></div>");
    defer v.deinit();
    _ = try v.frame();
    const id = struct {
        fn of(view: *View, s: []const u8) *Node {
            return view.elementById(s).?;
        }
    }.of;
    const states = [_]State{
        .{ .hover = id(v, "m1") },
        .{ .hover = id(v, "c2") },
        .{ .hover = id(v, "top") },
        .{ .hover = id(v, "p") },
        .{ .hover = id(v, "w") },
        .{ .hover = id(v, "i1"), .focus = id(v, "i1") },
        .{ .focus = id(v, "i1") },
        .{},
    };
    for (states) |s| {
        v.setState(s);
        _ = try v.frame();
        try expectFresh(v);
    }
    try testing.expectEqual(@as(u32, 1), v.stats.full_styles);
}

test "hidden and disabled restyle what depends on them" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>[hidden] + p{color:red} form:has(:disabled) .any{color:blue} input:disabled + span{color:gray} fieldset:disabled .q{color:red} form:invalid .sub{color:red} :enabled + .en{color:green}</style>" ++
        "<p id=h>hidden</p><p>next</p><form><fieldset id=fs><input id=i required value=''><span class=q>q</span><span class=en>en</span></fieldset><button id=b type=button>b</button><span class=en>en</span><span class=sub>sub</span><span class=any>any</span></form>");
    defer v.deinit();
    _ = try v.frame();
    const Step = struct { id: []const u8, name: []const u8, on: bool };
    for ([_]Step{
        .{ .id = "h", .name = "hidden", .on = true },     .{ .id = "h", .name = "hidden", .on = false },
        .{ .id = "i", .name = "disabled", .on = true },   .{ .id = "i", .name = "disabled", .on = false },
        .{ .id = "fs", .name = "disabled", .on = true },  .{ .id = "b", .name = "disabled", .on = true },
        .{ .id = "fs", .name = "disabled", .on = false }, .{ .id = "b", .name = "disabled", .on = false },
    }) |s| {
        const el = v.elementById(s.id).?;
        if (s.on) try v.setAttribute(el, s.name, "") else try v.removeAttribute(el, s.name);
        _ = try v.frame();
        try expectFresh(v);
    }
    try testing.expectEqual(@as(u32, 1), v.stats.full_styles);
}

test "a model with many keys sets one without the others" {
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(testing.allocator);
    for (0..300) |i| {
        var buf: [128]u8 = undefined;
        try html.appendSlice(testing.allocator, try std.fmt.bufPrint(&buf, "<p><b data-text='row{d}.name'>n</b> <i data-text='row{d}.qty' data-class='low:row{d}.low, high:!row{d}.low'>0</i></p>", .{ i, i, i, i }));
    }
    try html.appendSlice(testing.allocator, "<p data-text='row7.name' id=again>n</p>");
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, html.items);
    defer v.deinit();
    _ = try v.frame();
    try testing.expectEqual(@as(usize, 2), try v.setBinding("row7.name", .{ .text = "Seven" }));
    try testing.expectEqual(@as(usize, 1), try v.setBinding("row299.qty", .{ .number = 12 }));
    try testing.expectEqual(@as(usize, 2), try v.setBinding("row299.low", .{ .boolean = true }));
    try testing.expectEqual(@as(usize, 0), try v.setBinding("row300.name", .{ .text = "none" }));
    _ = try v.frame();
    try expectFresh(v);
    try testing.expectEqualStrings("Seven", v.elementById("again").?.first_child.?.textData());
    // A binding attribute that changes: the keys follow.
    try v.setAttribute(v.elementById("again").?, "data-text", "other.key");
    try testing.expectEqual(@as(usize, 1), try v.setBinding("row7.name", .{ .text = "7" }));
    try testing.expectEqual(@as(usize, 1), try v.setBinding("other.key", .{ .text = "moved" }));
    try testing.expectEqualStrings("moved", v.elementById("again").?.first_child.?.textData());
}

test "a select opens its picker and takes the host's choice" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>body{margin:0} select{width:120px;height:24px}</style><select id=s><option>One</option><option value=2>Two</option></select>");
    defer v.deinit();
    _ = try v.frame();
    const s = v.elementById("s").?;
    try v.input(.{ .pointer_down = .{ .x = 20, .y = 10 } });
    try v.input(.{ .pointer_up = .{ .x = 20, .y = 10 } });
    _ = try v.frame();
    var saw = false;
    for (v.events()) |e| if (e.type == .picker and e.target == s) {
        saw = true;
    };
    try testing.expect(saw);
    try testing.expectEqualStrings("One", v.controlValue(s));
    try v.selectOption(s, s.first_child.?.next_sibling.?);
    _ = try v.frame();
    try expectFresh(v);
    try testing.expectEqualStrings("2", v.controlValue(s));
}

test "elementById finds what's there now" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<div id=a></div><div id=b></div>");
    defer v.deinit();
    _ = try v.frame();
    const a = v.elementById("a").?;
    try testing.expectEqual(a, v.elementById("a").?);
    // Taken out: not found.
    try v.remove(a);
    try testing.expect(v.elementById("a") == null);
    // Its id goes to another: that one.
    const b = v.elementById("b").?;
    try v.setAttribute(b, "id", "a");
    try testing.expectEqual(b, v.elementById("a").?);
    try testing.expect(v.elementById("b") == null);
}

test "a fling glides on (diagonal flicks, frames several at a time)" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>body{margin:0} #s{height:200px;overflow:auto} #c{height:5000px}</style><div id=s><div id=c></div></div>");
    defer v.deinit();
    v.setTime(1);
    _ = try v.frame();
    const s = v.elementById("s").?;
    // (Diagonally, as fingers flick: the scroller only scrolls down.)
    var x: f32 = 50;
    var y: f32 = 180;
    var t: f64 = 1;
    try v.input(.{ .pointer_down = .{ .id = 2, .kind = .touch, .x = x, .y = y, .time = t } });
    for (0..6) |_| {
        t += 1.0 / 120.0;
        y -= 20;
        x += 8;
        try v.input(.{ .pointer_move = .{ .id = 2, .kind = .touch, .x = x, .y = y, .time = t } });
    }
    try v.input(.{ .pointer_up = .{ .id = 2, .kind = .touch, .x = x, .y = y, .time = t } });
    const released = v.scrollOffset(s)[1];
    // Frames at the same time (a host making one per round of events),
    // then later ones: it keeps going.
    for (0..10) |k| {
        v.setTime(t + 0.05 * @as(f64, @floatFromInt(k)));
        _ = try v.frame();
        _ = try v.frame();
    }
    try testing.expect(v.animating());
    try testing.expect(v.scrollOffset(s)[1] > released + 200);
}

// ----------------------------------------------------------------------
// Robustness: what once crashed or hung an app

fn touchInput(v: *View, comptime what: enum { down, move, up }, id: u32, x: f32, y: f32, t: f64) !void {
    const p: input.Pointer = .{ .id = id, .kind = .touch, .x = x, .y = y, .time = t };
    try v.input(switch (what) {
        .down => .{ .pointer_down = p },
        .move => .{ .pointer_move = p },
        .up => .{ .pointer_up = p },
    });
}

test "invalid UTF-8 from a clipboard or the app is made valid, not a crash" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<textarea id=t></textarea><p id=p>x</p>");
    defer v.deinit();
    _ = try v.frame();
    const t = v.elementById("t").?;
    _ = try v.focusElement(t);
    // A character cut short; U+1F600 as Android's JNI gives it.
    try v.input(.{ .paste = "price \xE2\x82 \xED\xA0\xBD\xED\xB8\x80" });
    _ = try v.frame();
    try testing.expectEqualStrings("price \u{FFFD} \u{1F600}", v.controlValue(t));
    try v.setControlValue(t, "\xff");
    try v.setTextContent(v.elementById("p").?, "caf\xC3");
    _ = try v.frame();
    try testing.expectEqualStrings("\u{FFFD}", v.controlValue(t));
}

test "a node inserted before itself stays where it is" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<div id=d><p id=a></p><p id=b></p></div>");
    defer v.deinit();
    _ = try v.frame();
    const a = v.elementById("a").?;
    try v.insertBefore(v.elementById("d").?, a, a);
    try testing.expect(a.next_sibling == v.elementById("b").?);
    try testing.expectError(error.NotFound, v.insertBefore(v.elementById("d").?, try v.createElement("p"), v.doc.body().?));
    try testing.expectError(error.HierarchyRequest, v.insertBefore(a, v.elementById("d").?, null));
    _ = try v.frame();
}

test "compact lets go of the arenas updates set aside" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>p{margin:2px}</style><p id=a>x</p><p>y</p>");
    defer v.deinit();
    _ = try v.frame();
    const t = v.elementById("a").?.first_child.?;
    var buf: [48]u8 = undefined;
    // (Relayouts, each in an arena of its own; starting over sets them aside.)
    for (0..6) |i| {
        try v.setText(t, try std.fmt.bufPrint(&buf, "a longer text, number {d}", .{i}));
        _ = try v.frame();
    }
    try testing.expect(v.layout_arenas.items.len > 1);
    try v.compact();
    try testing.expectEqual(@as(usize, 1), v.layout_arenas.items.len);
    try testing.expectEqual(@as(usize, 0), v.arena_pool.items.len);
    try testing.expect(v.list_arena.spare == null);
    const f = try v.frame();
    try testing.expect(f.full);
    try expectFresh(v);
    // (And it goes on as before.)
    try v.setText(t, "after");
    _ = try v.frame();
    try expectFresh(v);
}

test "many nodes coming and going in one frame are styled as from scratch" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>li{height:4px;margin:1px;background:silver} li:nth-child(odd){background:red} li:nth-last-child(3){height:9px} li:first-child{margin-top:7px} li:last-child{margin-bottom:5px} li + li{border-top:1px solid blue} li.x ~ li{padding-left:3px} ul:empty{height:20px;background:green} p:empty{height:6px;background:teal} p{margin:2px} .box:has(.x){padding:11px} .box:has(li:nth-child(5)){background:yellow} b:only-child{font-size:30px}</style><div class=box id=one><ul id=u1></ul><p id=p1>text</p></div><div class=box id=two><ul id=u2><li>kept</li></ul><p id=p2><b>b</b></p></div>");
    defer v.deinit();
    _ = try v.frame();
    try expectFresh(v);
    const uls = [_]*Node{ v.elementById("u1").?, v.elementById("u2").? };
    // Lists filled a child at a time, the two in turn, with a text changed
    // and a node gone under other parents in between.
    for (0..40) |k| {
        const li = try v.createElement("li");
        if (k % 7 == 3) try v.setAttribute(li, "class", "x");
        try v.appendChild(li, try v.createText("item"));
        const ul = uls[k % 2];
        try v.insertBefore(ul, li, if (k % 3 == 0) ul.first_child else null);
        if (k == 10) try v.setText(v.elementById("p1").?.first_child.?, "");
        if (k == 20) try v.remove(v.elementById("p2").?.first_child.?);
    }
    _ = try v.frame();
    try expectFresh(v);
    // Emptied a child at a time, and filled again in the same frame.
    for (uls) |ul| while (ul.first_child) |c| try v.remove(c);
    for (0..9) |k| {
        const li = try v.createElement("li");
        if (k == 4) try v.setAttribute(li, "class", "x");
        try v.appendChild(uls[0], li);
    }
    try v.setText(v.elementById("p1").?.first_child.?, "again");
    try v.appendChild(v.elementById("p1").?, try v.createElement("b"));
    _ = try v.frame();
    try expectFresh(v);
    // Text changes and an insertion under one parent, text first.
    const p1 = v.elementById("p1").?;
    try v.setText(p1.first_child.?, "");
    try v.appendChild(p1, try v.createElement("b"));
    try v.setText(p1.first_child.?, "once more");
    while (uls[0].first_child) |c| try v.remove(c);
    _ = try v.frame();
    try expectFresh(v);
}

test "a cancelled touch is forgotten: the next with its id doesn't jump" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>body{margin:0} #s{height:200px;overflow:auto} #c{height:5000px}</style><div id=s><div id=c></div></div>");
    defer v.deinit();
    v.setTime(1);
    _ = try v.frame();
    const s = v.elementById("s").?;
    try touchInput(v, .down, 2, 50, 180, 1.0);
    try touchInput(v, .move, 2, 50, 140, 1.01);
    try touchInput(v, .move, 2, 50, 100, 1.02);
    try v.input(.{ .pointer_cancel = 2 });
    _ = try v.frame();
    const before = v.scrollOffset(s)[1];
    v.setTime(3);
    try touchInput(v, .down, 2, 50, 190, 3.0);
    try touchInput(v, .move, 2, 50, 188, 3.01);
    _ = try v.frame();
    try testing.expectEqual(before, v.scrollOffset(s)[1]);
}

test "a tap on what the app removed under the finger does nothing" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>body{margin:0} input{display:block;width:200px;height:40px}</style><div id=sheet><input id=f></div>");
    defer v.deinit();
    v.setTime(1);
    _ = try v.frame();
    try touchInput(v, .down, 2, 20, 20, 1.0);
    try v.remove(v.elementById("sheet").?);
    try touchInput(v, .up, 2, 20, 20, 1.05);
    _ = try v.frame();
    try testing.expect(v.focused() == null);
    try testing.expect(v.textInputState() == null);
}

test "a scroll offset comes back within its content when the content shrinks" {
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, "<style>body{margin:0} #s{height:200px;overflow:auto} #c{height:5000px}</style><div id=s><div id=c></div></div>");
    defer v.deinit();
    _ = try v.frame();
    const s = v.elementById("s").?;
    try v.scrollTo(s, 0, 4800);
    try v.setAttribute(v.elementById("c").?, "style", "height:300px");
    _ = try v.frame();
    try testing.expectEqual(@as(f32, 100), v.scrollOffset(s)[1]);
}

test "an endless word is laid out in linear time" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try buf.appendSlice(testing.allocator, "<p style='width:100px;overflow-wrap:anywhere'>");
    for (0..20000) |_| try buf.append(testing.allocator, 'a');
    var fixed: text_mod.FixedText = .{};
    const v = try testView(&fixed, buf.items);
    defer v.deinit();
    // (Cubic before: minutes, here; now a moment.)
    _ = try v.frame();
}

test "images that come or change are laid out again without styling anything" {
    const Imgs = struct {
        sizes: [3]?text_mod.ImageSize = .{ null, null, .{ .width = 8, .height = 8 } },

        fn backend(s: *@This()) text_mod.ImageBackend {
            return .{ .ptr = s, .naturalSize = naturalSize };
        }

        fn naturalSize(ptr: *anyopaque, url: []const u8) ?text_mod.ImageSize {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (url.len != 1 or url[0] < 'a' or url[0] > 'c') return null;
            return s.sizes[url[0] - 'a'];
        }
    };
    var fixed: text_mod.FixedText = .{};
    var imgs: Imgs = .{};
    // Images in a line, in flex items, with a size of their own, as markers,
    // as a background, as generated content, as an object, in a table.
    const v = try View.initHtml(testing.allocator, "<style>.row{display:flex;gap:4px} .row p{flex:1;margin:0} li{list-style-image:url(b)} .bg{height:20px;background:url(a) no-repeat} q::before{content:url(a)} .fixed{width:20px;height:10px} .half{width:50%}</style>" ++
        "<p>Text <img src=a> more</p><div class=row><p><img id=i1 src=a></p><p>Other <img src=c></p></div><img class=fixed src=a><img class=half src=a>" ++
        "<ul><li>One</li><li>Two</li></ul><div class=bg></div><p><q>quoted</q></p><object data=b type=image/png></object><table><tr><td><img src=a></td><td>x</td></tr></table><p id=last>End</p>", .{ .width = 400, .height = 300, .text = fixed.backend(), .images = imgs.backend() });
    defer v.deinit();
    _ = try v.frame();
    try expectFresh(v);
    const steps = [_][3]?text_mod.ImageSize{
        // One comes.
        .{ .{ .width = 40, .height = 30 }, null, .{ .width = 8, .height = 8 } },
        // The markers' and the object's.
        .{ .{ .width = 40, .height = 30 }, .{ .width = 12, .height = 12 }, .{ .width = 8, .height = 8 } },
        // Another size.
        .{ .{ .width = 10, .height = 60 }, .{ .width = 12, .height = 12 }, .{ .width = 8, .height = 8 } },
        // The same sizes (other pixels).
        .{ .{ .width = 10, .height = 60 }, .{ .width = 12, .height = 12 }, .{ .width = 8, .height = 8 } },
        // Gone again.
        .{ null, null, .{ .width = 8, .height = 8 } },
        .{ .{ .width = 25, .height = 25 }, .{ .width = 5, .height = 9 }, .{ .width = 30, .height = 4 } },
    };
    for (steps) |sizes| {
        imgs.sizes = sizes;
        v.imageChanged();
        const f = try v.frame();
        try testing.expect(f.full);
        try expectFresh(v);
    }
    // With other changes in the same frame: a node gone (an image's own),
    // one come, a text, a class.
    imgs.sizes[0] = .{ .width = 64, .height = 16 };
    v.imageChanged();
    try v.remove(v.elementById("i1").?);
    const img = try v.createElement("img");
    try v.setAttribute(img, "src", "a");
    try v.appendChild(v.elementById("last").?, img);
    try v.setText(v.elementById("last").?.first_child.?, "The end, longer");
    _ = try v.frame();
    try expectFresh(v);
    imgs.sizes[0] = .{ .width = 6, .height = 6 };
    v.imageChanged();
    try v.setAttribute(v.elementById("last").?, "class", "half");
    _ = try v.frame();
    try expectFresh(v);
    // (Nothing was computed anew but the first time.)
    try testing.expectEqual(@as(u32, 1), v.stats.full_styles);
    try testing.expectEqual(@as(u32, 1), v.stats.full_layouts);
    // Nothing changed: an empty frame.
    const f = try v.frame();
    try testing.expect(!f.full and f.damage.len == 0);
}

test "images that change where containers are measured start everything over" {
    const Imgs = struct {
        size: ?text_mod.ImageSize = null,

        fn naturalSize(ptr: *anyopaque, _: []const u8) ?text_mod.ImageSize {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            return s.size;
        }
    };
    var fixed: text_mod.FixedText = .{};
    var imgs: Imgs = .{};
    // (The container is as wide as its image: the query follows it.)
    const v = try View.initHtml(testing.allocator, "<style>.c{container-type:inline-size;float:left} @container (min-width: 100px){p{color:red;font-size:30px}}</style><div style='float:left'><img src=a><div class=c style='width:100%'><p>Text</p></div></div>", .{ .width = 400, .height = 300, .text = fixed.backend(), .images = .{ .ptr = &imgs, .naturalSize = Imgs.naturalSize } });
    defer v.deinit();
    _ = try v.frame();
    imgs.size = .{ .width = 150, .height = 20 };
    v.imageChanged();
    _ = try v.frame();
    try expectFresh(v);
    try testing.expectEqual(@as(u32, 2), v.stats.full_styles);
}
