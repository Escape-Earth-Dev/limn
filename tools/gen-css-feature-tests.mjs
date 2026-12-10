// Generates one test page per non-property CSS feature in
// tests/css-features/<name>.html (the "css-features" reftest group):
// selectors and combinators, every pseudo-class and pseudo-element, at-rules,
// media features, value types and units, colour syntaxes, images, functions
// and the cascade itself. Like the per-property pages (tools/gen-css-tests.mjs)
// the reftest compares computed styles, layout geometry and pixels (text
// hidden) against headless Edge.
//
// Pages written by hand (without the generator marker) are left alone.
//
// Usage: node tools/gen-css-feature-tests.mjs [--force] [name ...]

import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const outDir = join(root, "tests", "css-features");
const MARKER = '<meta name="generator" content="tools/gen-css-feature-tests.mjs">';
const IMG = "../pages/assets";

const esc = (s) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");

const BASE_CSS = `body { font: 14px/1.25 Arial, sans-serif; margin: 8px; }
.case { margin: 0 0 6px; }
.label { font-size: 11px; color: #555; }
.t { background: #cde; border: 2px solid #357; padding: 4px; }
.box { background: #fd9; border: 1px solid #a60; width: 40px; height: 20px; }
.c { background: #eee; border: 1px dashed #999; }
.hit { background: #9d9 !important; outline: 2px solid #363; }
.row { display: flex; gap: 4px; flex-wrap: wrap; }
.row > * { min-width: 24px; min-height: 18px; padding: 2px 4px; background: #eee; border: 1px solid #999; }`;

const T = {};
/// def(name, { css, cases: [[label, html]], head })
function def(name, entry) {
  if (T[name]) throw new Error("duplicate " + name);
  T[name] = entry;
}
/// A page whose cases are plain HTML snippets.
const cases = (...list) => list.map(([label, html]) => [label, html]);

// ----------------------------------------------------------------------
// Selectors and combinators

const LIST = `<div class="row"><span>a</span><span class="x">b</span><em>c</em><span id="d">d</span><b class="x y">e</b><span>f</span></div>`;

def("selector-type-universal", {
  css: `.s1 span { background: #9d9; } .s2 * { outline: 1px solid #c33; } .s3 *|em { color: #c00; } .s4 SPAN { text-decoration: underline; }`,
  cases: cases(["type: span", `<div class="s1">${LIST}</div>`], ["universal: *", `<div class="s2">${LIST}</div>`], ["namespace wildcard: *|em", `<div class="s3">${LIST}</div>`], ["case-insensitive type: SPAN", `<div class="s4">${LIST}</div>`]),
});
def("selector-class-id", {
  css: `.s1 .x { background: #9d9; } .s2 .x.y { background: #9cf; } .s3 #d { background: #fc9; } .s4 span.x { border-color: #c00; } .s5 .X { background: #f99; }`,
  cases: cases(["class .x", `<div class="s1">${LIST}</div>`], ["compound .x.y", `<div class="s2">${LIST}</div>`], ["id #d", `<div class="s3">${LIST}</div>`], ["type + class span.x", `<div class="s4">${LIST}</div>`], ["class names are case-sensitive: .X", `<div class="s5">${LIST}</div>`]),
});
const ATTRS = `<div class="row"><a>none</a><a title="">empty</a><a title="hello world">hello world</a><a title="en-US">en-US</a><a title="EN">EN</a><a title="prefix-x">prefix-x</a><a title="x-suffix">x-suffix</a><a title="mid-dle">mid-dle</a></div>`;
def("selector-attribute", {
  css: [
    `.a1 [title] { background: #9d9; }`,
    `.a2 [title="EN"] { background: #9d9; }`,
    `.a3 [title~="world"] { background: #9d9; }`,
    `.a4 [title|="en"] { background: #9d9; }`,
    `.a5 [title^="pre"] { background: #9d9; }`,
    `.a6 [title$="fix"] { background: #9d9; }`,
    `.a7 [title*="d-d"] { background: #9d9; }`,
    `.a8 [title="en" i], .a8 [title|="EN" i] { background: #9d9; }`,
    `.a9 [title="EN" s] { background: #9d9; }`,
    `.a10 [title=""] { background: #9d9; }`,
  ].join("\n"),
  cases: [
    ["[title]", `<div class="a1">${ATTRS}</div>`],
    ['[title="EN"]', `<div class="a2">${ATTRS}</div>`],
    ['[title~="world"]', `<div class="a3">${ATTRS}</div>`],
    ['[title|="en"]', `<div class="a4">${ATTRS}</div>`],
    ['[title^="pre"]', `<div class="a5">${ATTRS}</div>`],
    ['[title$="fix"]', `<div class="a6">${ATTRS}</div>`],
    ['[title*="d-d"]', `<div class="a7">${ATTRS}</div>`],
    ["i flag", `<div class="a8">${ATTRS}</div>`],
    ["s flag", `<div class="a9">${ATTRS}</div>`],
    ['[title=""]', `<div class="a10">${ATTRS}</div>`],
  ],
});
def("selector-list", {
  css: `.s1 em, .s1 #d, .s1 b { background: #9d9; } .s2 em, .s2 :bogus(x), .s2 b { background: #f99; } .s3 :is(em, :bogus(x), b) { background: #9cf; }`,
  cases: cases(["em, #d, b", `<div class="s1">${LIST}</div>`], ["an invalid selector drops the whole list", `<div class="s2">${LIST}</div>`], [":is() is forgiving", `<div class="s3">${LIST}</div>`]),
});
const TREE = `<div class="row"><p>p1</p><div><p>nested p</p><span>span</span></div><p>p2</p><span>s</span><p>p3</p></div>`;
def("combinator-descendant", { css: `.s1 div p { background: #9d9; } .s2 .row p { color: #c00; }`, cases: cases(["div p", `<div class="s1">${TREE}</div>`], [".row p", `<div class="s2">${TREE}</div>`]) });
def("combinator-child", { css: `.s1 .row > p { background: #9d9; } .s2 .row > div > p { background: #9cf; }`, cases: cases([".row > p", `<div class="s1">${TREE}</div>`], [".row > div > p", `<div class="s2">${TREE}</div>`]) });
def("combinator-next-sibling", { css: `.s1 p + p { background: #9d9; } .s2 div + p { background: #9cf; } .s3 span + p { background: #fc9; }`, cases: cases(["p + p", `<div class="s1">${TREE}</div>`], ["div + p", `<div class="s2">${TREE}</div>`], ["span + p", `<div class="s3">${TREE}</div>`]) });
def("combinator-subsequent-sibling", { css: `.s1 div ~ p { background: #9d9; } .s2 p ~ span { background: #9cf; }`, cases: cases(["div ~ p", `<div class="s1">${TREE}</div>`], ["p ~ span", `<div class="s2">${TREE}</div>`]) });
def("nesting", {
  css: `.n1 { color: #036; & .x { background: #9d9; } & > .row > em { color: #c00; } }
.n2 { .x { background: #9cf; } span { border-color: #c00; } }
.n3 { b { &.y { background: #fc9; } } }
.n4 { & + .n4b { background: #ddf; } }
.n5 { @media (min-width: 1px) { & .x { outline: 2px solid #c0c; } } }
.n6 { em { .n6 & { text-decoration: underline; } } }
.n7 { &:hover .x { color: red; } &:not(.never) span { font-style: italic; } }`,
  cases: cases(
    ["& descendant and child", `<div class="n1">${LIST}</div>`],
    ["implicit & (relative selectors)", `<div class="n2">${LIST}</div>`],
    ["&.y compound", `<div class="n3">${LIST}</div>`],
    ["& + sibling", `<div class="n4">a</div><div class="n4b">sibling</div>`],
    ["nested @media", `<div class="n5">${LIST}</div>`],
    ["& in a later position", `<div class="n6">${LIST}</div>`],
    ["& with pseudo-classes", `<div class="n7">${LIST}</div>`],
  ),
});

// ----------------------------------------------------------------------
// Pseudo-classes

const KIDS = `<div class="row"><span>1</span><em>2</em><span>3</span><span>4</span><em>5</em><span>6</span><span>7</span></div>`;
function pc(name, css, html, label = name) {
  def(`pseudo-class-${name}`, { css, cases: [[label, html]] });
}
def("pseudo-class-root", { css: `:root { background: #f4f4ff; } :root > body { border-left: 4px solid #99c; } div:root { color: red; }`, cases: [[":root", `<div class="t">The root element is html.</div>`]] });
def("pseudo-class-empty", {
  css: `.row > :empty { background: #9d9; } .row > :not(:empty) { background: #fdd; }`,
  cases: [[":empty", `<div class="row"><span></span><span> </span><span><!-- c --></span><span>x</span><span><b></b></span></div>`]],
});
def("pseudo-class-first-last-only-child", {
  css: `.a :first-child { background: #9d9; } .b :last-child { background: #9cf; } .c :only-child { background: #fc9; }`,
  cases: [[":first-child", `<div class="a">${KIDS}</div>`], [":last-child", `<div class="b">${KIDS}</div>`], [":only-child", `<div class="c"><div class="row"><span>only</span></div><div class="row"><span>a</span><span>b</span></div></div>`]],
});
def("pseudo-class-of-type", {
  css: `.a em:first-of-type, .a span:first-of-type { background: #9d9; } .b :last-of-type { background: #9cf; } .c :only-of-type { background: #fc9; }`,
  cases: [[":first-of-type", `<div class="a">${KIDS}</div>`], [":last-of-type", `<div class="b">${KIDS}</div>`], [":only-of-type", `<div class="c"><div class="row"><span>a</span><em>only em</em><span>b</span></div></div>`]],
});
const NTH = `<div class="row">${Array.from({ length: 10 }, (_, i) => (i % 3 === 1 ? `<em>${i + 1}</em>` : `<span>${i + 1}</span>`)).join("")}</div>`;
def("pseudo-class-nth-child", {
  css: [`.a :nth-child(odd) { background: #9d9; }`, `.b :nth-child(even) { background: #9d9; }`, `.c :nth-child(3n+1) { background: #9d9; }`, `.d :nth-child(-n+3) { background: #9d9; }`, `.e :nth-child(4) { background: #9d9; }`, `.f :nth-child(2n of span) { background: #9cf; }`, `.g :nth-child( 2N + 0 ) { background: #fc9; }`].join("\n"),
  cases: [["odd", `<div class="a">${NTH}</div>`], ["even", `<div class="b">${NTH}</div>`], ["3n+1", `<div class="c">${NTH}</div>`], ["-n+3", `<div class="d">${NTH}</div>`], ["4", `<div class="e">${NTH}</div>`], ["2n of span", `<div class="f">${NTH}</div>`], ["whitespace and case", `<div class="g">${NTH}</div>`]],
});
def("pseudo-class-nth-last-child", { css: `.a :nth-last-child(odd) { background: #9d9; } .b :nth-last-child(-n+2) { background: #9cf; } .c :nth-last-child(2 of em) { background: #fc9; }`, cases: [["odd", `<div class="a">${NTH}</div>`], ["-n+2", `<div class="b">${NTH}</div>`], ["2 of em", `<div class="c">${NTH}</div>`]] });
def("pseudo-class-nth-of-type", { css: `.a span:nth-of-type(2n) { background: #9d9; } .b em:nth-of-type(1) { background: #9cf; }`, cases: [["span:nth-of-type(2n)", `<div class="a">${NTH}</div>`], ["em:nth-of-type(1)", `<div class="b">${NTH}</div>`]] });
def("pseudo-class-nth-last-of-type", { css: `.a span:nth-last-of-type(odd) { background: #9d9; } .b em:nth-last-of-type(1) { background: #9cf; }`, cases: [["span:nth-last-of-type(odd)", `<div class="a">${NTH}</div>`], ["em:nth-last-of-type(1)", `<div class="b">${NTH}</div>`]] });
def("pseudo-class-is-where", {
  css: `.a :is(em, #d) { background: #9d9; } .b :where(em, #d) { background: #9cf; } .b em { background: #fc9; } .c :is(.row > *):is(.x) { outline: 2px solid #c00; } .d :is(.row em, .nope) { color: #c00; }`,
  cases: [[":is()", `<div class="a">${LIST}</div>`], [":where() has zero specificity", `<div class="b">${LIST}</div>`], [":is():is()", `<div class="c">${LIST}</div>`], [":is() with complex selectors", `<div class="d">${LIST}</div>`]],
});
def("pseudo-class-not", {
  css: `.a .row > :not(span) { background: #9d9; } .b .row > :not(.x, em) { background: #9cf; } .c .row > :not(:first-child):not(:last-child) { outline: 2px solid #c00; } .d .row > span:not(.row .x) { background: #fc9; }`,
  cases: [[":not(span)", `<div class="a">${LIST}</div>`], [":not(.x, em)", `<div class="b">${LIST}</div>`], [":not():not()", `<div class="c">${LIST}</div>`], [":not(complex)", `<div class="d">${LIST}</div>`]],
});
def("pseudo-class-has", {
  css: `.card { display: inline-block; width: 90px; margin: 2px; padding: 4px; border: 1px solid #999; }
.card:has(img) { background: #9d9; }
.card:has(> b) { border-color: #c00; border-width: 3px; }
.card:has(+ .card em) { outline: 2px solid #33c; }
h4:has(~ p) { color: #c00; }
.card:not(:has(*)) { background: #fdd; }
.wrap:has(.card:hover) { color: red; }`,
  cases: [["has(img), has(> b), has(+ ...)", `<div class="wrap"><div class="card">text</div><div class="card"><img src="${IMG}/ghost.png" width="16" height="16"></div><div class="card"><b>bold</b></div><div class="card"><em>em</em></div><div class="card"><span><b>deep b</b></span></div></div>`], ["h4:has(~ p)", `<div><h4>heading</h4><p>para</p></div><div><h4>alone</h4></div>`]],
});
def("pseudo-class-link-any-link", {
  css: `a:link { color: #0a0; } a:any-link { text-decoration-style: dotted; background: #eef; } a:not(:any-link) { background: #fdd; } area:any-link { display: inline; }`,
  cases: [[":link / :any-link", `<p><a href="#x">with href</a> <a>no href</a> <a href="">empty href</a> <a href="https://example.com/">absolute</a></p>`]],
});
def("pseudo-class-visited", { css: `a:visited { color: #c00; background: #ffd; } a { color: #00c; }`, cases: [[":visited (nothing visited)", `<p><a href="https://example.com/never-visited">link</a> <a href="#">fragment</a></p>`]] });
def("pseudo-class-hover", {
  css: `.h:hover { background: #9d9; } .p:hover > .k { background: #9cf; } .h2:hover { outline: 2px solid red; }`,
  cases: [[":hover (data-hover)", `<div class="t h" data-hover>hovered</div><div class="t h">not hovered</div>`], [":hover on the parent chain", `<div class="p"><div class="k t">child of hovered</div></div>`]],
});
def("pseudo-class-active", { css: `.a:active { background: #9d9; } .w:active { border-color: #c00; }`, cases: [[":active (data-active)", `<div class="w t"><div class="a t" data-active>pressed</div></div><div class="a t">not pressed</div>`]] });
def("pseudo-class-focus", { css: `input:focus { background: #9d9; outline: 3px solid #36c; } input { width: 120px; }`, cases: [[":focus (data-focus)", `<input data-focus value="focused"> <input value="not focused">`]] });
def("pseudo-class-focus-visible", { css: `input:focus-visible { background: #9cf; } input:focus:not(:focus-visible) { background: #fdd; } input { width: 120px; }`, cases: [[":focus-visible", `<input data-focus value="focused"> <input value="other">`]] });
def("pseudo-class-focus-within", { css: `.f:focus-within { background: #9d9; padding: 6px; } input { width: 120px; }`, cases: [[":focus-within", `<div class="f t"><input data-focus value="focused"></div><div class="f t"><input value="other"></div>`]] });
def("pseudo-class-target", { css: `:target { background: #f99; } .t:not(:target) { background: #ddf; }`, cases: [[":target (no fragment)", `<div class="t" id="x">#x</div><div class="t" id="y">#y</div>`]] });
def("pseudo-class-enabled-disabled", {
  css: `:enabled { outline: 2px solid #3a3; } :disabled { outline: 2px solid #c33; background: #fdd; } input, button, select, textarea { margin: 2px; }`,
  cases: [[":enabled / :disabled", `<input> <input disabled> <button>b</button> <button disabled>b</button> <select><option>o</select> <select disabled><option>o</select> <textarea rows="1"></textarea> <textarea rows="1" disabled></textarea>`], ["fieldset[disabled]", `<fieldset disabled><legend><input value="in legend"></legend><input value="inside"></fieldset>`], ["optgroup/option", `<select size="4"><optgroup label="g" disabled><option>a</optgroup><option disabled>b<option>c</select>`]],
});
def("pseudo-class-checked", {
  css: `:checked { outline: 3px solid #c0c; } :checked + label { background: #9d9; } option:checked { color: #c00; }`,
  cases: [[":checked", `<input type="checkbox" checked id="c1"><label for="c1">on</label> <input type="checkbox" id="c2"><label for="c2">off</label> <input type="radio" name="r" checked><label>radio</label> <select size="3"><option>a<option selected>b<option>c</select>`]],
});
def("pseudo-class-read-only-read-write", {
  css: `:read-only { background: #fdd; } :read-write { background: #dfd; } input, textarea { width: 100px; margin: 2px; }`,
  cases: [[":read-only / :read-write", `<input> <input readonly> <input disabled> <input type="checkbox"> <textarea rows="1"></textarea> <textarea rows="1" readonly></textarea> <div class="t" contenteditable>editable</div> <div class="t">plain</div>`]],
});
def("pseudo-class-placeholder-shown", {
  css: `:placeholder-shown { border: 3px solid #c0c; } input { width: 120px; margin: 2px; }`,
  cases: [[":placeholder-shown", `<input placeholder="ph"> <input placeholder="ph" value="v"> <input> <textarea placeholder="ph" rows="1"></textarea>`]],
});
def("pseudo-class-indeterminate-default", {
  css: `:indeterminate { outline: 3px solid #c90; } :default { outline: 3px solid #36c; } progress { width: 80px; }`,
  cases: [[":indeterminate", `<progress></progress> <progress value="0.5"></progress> <input type="radio" name="none-checked"> <input type="radio" name="none-checked">`], [":default", `<form><button>first submit</button> <button>second</button> <input type="checkbox" checked> <select><option>a<option selected>b</select></form>`]],
});
def("pseudo-class-required-optional", { css: `:required { border: 3px solid #c33; } :optional { border: 3px solid #3a3; } input, select, textarea { margin: 2px; width: 80px; }`, cases: [[":required / :optional", `<input required> <input> <select required><option>a</select> <textarea rows="1" required></textarea> <input type="checkbox" required>`]] });
def("pseudo-class-valid-invalid", {
  css: `:valid { background: #dfd; } :invalid { background: #fdd; } form:invalid { outline: 2px solid #c33; } input { width: 110px; margin: 2px; }`,
  cases: [[":valid / :invalid", `<form><input required> <input required value="x"> <input type="email" value="nope"> <input type="email" value="a@b.c"> <input pattern="[0-9]+" value="12a"> <input type="number" min="5" value="3"> <input maxlength="2" value="abc"></form>`]],
});
def("pseudo-class-user-valid-invalid", { css: `:user-invalid { background: #fdd; } :user-valid { background: #dfd; } input { width: 110px; }`, cases: [[":user-valid / :user-invalid (no interaction)", `<input required> <input type="email" value="nope">`]] });
def("pseudo-class-in-range-out-of-range", { css: `:in-range { background: #dfd; } :out-of-range { background: #fdd; } input { width: 80px; margin: 2px; }`, cases: [[":in-range / :out-of-range", `<input type="number" min="1" max="5" value="3"> <input type="number" min="1" max="5" value="9"> <input type="range" min="0" max="10" value="5"> <input type="number">`]] });
def("pseudo-class-open", { css: `:open { outline: 3px solid #c0c; } details:not(:open) { background: #eee; } select:open { color: red; }`, cases: [[":open", `<details open><summary>open</summary>content</details><details><summary>closed</summary>content</details><dialog open style="position: static">dialog</dialog>`]] });
def("pseudo-class-lang", {
  css: `:lang(fr) { background: #9cf; } :lang(en-GB) { background: #fc9; } :lang("*-CH") { outline: 2px solid #c00; } :lang(de, ja) { color: #c00; }`,
  cases: [[":lang()", `<div class="row" lang="en"><span>en</span><span lang="fr">fr</span><span lang="fr-CA">fr-CA</span><span lang="en-GB">en-GB</span><span lang="de-CH">de-CH</span><span lang="ja">ja</span><span lang="">none</span></div>`]],
});
def("pseudo-class-dir", { css: `:dir(ltr) .k { outline: 1px solid #3a3; } :dir(rtl) { background: #fc9; }`, cases: [[":dir()", `<div class="t"><span class="k">ltr</span> <span dir="rtl">rtl span</span></div><div class="t" dir="rtl"><span class="k">inherits rtl</span></div>`]] });
def("pseudo-class-defined", { css: `:defined { outline: 1px solid #3a3; } my-element:not(:defined) { background: #fdd; display: block; }`, cases: [[":defined", `<my-element>custom (undefined)</my-element><div class="t">div</div>`]] });
def("pseudo-class-scope", { css: `:scope { background: #f0fff0; } :scope > body { border-top: 4px solid #3a3; }`, cases: [[":scope outside @scope = :root", `<div class="t">text</div>`]] });

// ----------------------------------------------------------------------
// Pseudo-elements

def("pseudo-element-before-after", {
  css: `.g::before { content: "[" attr(data-x) "] "; color: #c00; }
.g::after { content: " \\2192  end"; background: #ffd; }
.b::before { content: ""; display: block; height: 6px; background: #36c; }
.i::after { content: url(${IMG}/ghost.png); }
.n::before { content: none; } .n::after { content: normal; }
.q::before { content: open-quote; } .q::after { content: close-quote; }
.f::before { content: "float"; float: right; background: #9cf; }
.p::before { content: "abs"; position: absolute; right: 0; top: 0; background: #fc9; } .p { position: relative; }`,
  cases: [["strings, attr()", `<div class="t g" data-x="42">generated</div>`], ["block ::before", `<div class="t b">block</div>`], ["url() content", `<div class="t i">image after</div>`], ["none / normal", `<div class="t n">none</div>`], ["quotes", `<div class="t q">quoted</div>`], ["floated", `<div class="t f">floated before</div>`], ["positioned", `<div class="t p">positioned before</div>`]],
});
def("pseudo-element-marker", {
  css: `.m li::marker { color: #c00; font-weight: bold; } .m2 li::marker { content: "\\2605  "; } .m3 summary::marker { color: #36c; } .m4 li::marker { font-size: 20px; }`,
  cases: [["::marker color", `<ul class="m"><li>one<li>two</ul><ol class="m"><li>one<li>two</ol>`], ["::marker content", `<ul class="m2"><li>star<li>star</ul>`], ["summary::marker", `<details class="m3"><summary>summary</summary></details>`], ["::marker font-size", `<ol class="m4"><li>big</ol>`]],
});
def("pseudo-element-placeholder", { css: `::placeholder { color: #c00; font-style: italic; } .b::placeholder { color: #36c; opacity: 0.5; } input, textarea { width: 140px; margin: 2px; }`, cases: [["::placeholder", `<input placeholder="placeholder"> <input class="b" placeholder="blue"> <textarea placeholder="area" rows="1"></textarea> <input placeholder="hidden" value="value">`]] });
def("pseudo-element-first-line", {
  css: `.f { width: 220px; } .f::first-line { color: #c00; font-weight: bold; letter-spacing: 1px; }
.g::first-line { font-size: 20px; } .h::first-line { text-transform: uppercase; background: #ffd; } .w::first-line { word-spacing: 6px; color: #36c; }`,
  cases: [["::first-line", `<p class="t f">The first formatted line of this paragraph is red and bold; the rest is normal text.</p>`], ["font-size on the first line", `<p class="t f g">Bigger first line then normal lines after it wrap.</p>`], ["first line of the first child block", `<div class="t f w"><p>Nested paragraph first line inherits the pseudo element styles.</p><p>Second paragraph.</p></div>`]],
});
def("pseudo-element-first-letter", {
  css: `.l::first-letter { color: #c00; font-size: 2em; font-weight: bold; }
.d::first-letter { float: left; font-size: 3em; line-height: 1; margin-right: 4px; color: #36c; }
.p::first-letter { background: #ffd; padding: 0 3px; border: 1px solid #c90; }
.q::first-letter { color: #c0c; font-size: 1.5em; }`,
  cases: [["::first-letter", `<p class="t l">Letter styling.</p>`], ["drop cap (float)", `<p class="t d" style="width: 240px">Drop caps float at the start of the paragraph and lines wrap around them nicely.</p>`], ["box properties", `<p class="t p">Padded letter</p>`], ["leading punctuation", `<p class="t q">"Quoted" text</p>`], ["first child block", `<div class="t l"><p>Nested</p></div>`], ["after ::before", `<p class="t l" style="--x: 1">x</p>`]],
});
def("pseudo-element-selection", { css: `::selection { background: #c00; color: white; } p::selection { background: #36c; }`, cases: [["::selection (nothing selected)", `<p class="t">Selection colors apply only to selected text.</p>`]] });
def("pseudo-element-file-selector-button", { css: `input::file-selector-button { background: #9cf; border: 2px solid #36c; border-radius: 6px; padding: 4px 8px; } .b::file-selector-button { display: none; }`, cases: [["::file-selector-button", `<input type="file"> <input type="file" class="b">`]] });
def("pseudo-element-backdrop", { css: `dialog::backdrop { background: rgb(0 0 0 / 0.5); } dialog { position: static; }`, cases: [["::backdrop (no top layer)", `<dialog open>non-modal dialog</dialog>`]] });
def("pseudo-element-details-content", { css: `details::details-content { background: #ffd; padding: 4px; } details { border: 1px solid #999; margin: 4px 0; }`, cases: [["::details-content", `<details open><summary>open</summary><p>content</p></details><details><summary>closed</summary><p>content</p></details>`]] });

// ----------------------------------------------------------------------
// At-rules

def("at-charset", { css: `@charset "utf-8";\n.c1 { background: #9d9; }`, cases: [["@charset is ignored", `<div class="t c1">styled</div>`]] });
def("at-media", {
  css: `@media screen { .m1 { background: #9d9; } }
@media print { .m2 { background: #f99; } }
@media all and (min-width: 500px) { .m3 { background: #9cf; } }
@media (max-width: 499.98px) { .m3 { background: #fc9; } }
@media not all and (min-width: 500px) { .m4 { outline: 3px solid #c00; } }
@media only screen and (orientation: portrait) { .m5 { color: #c00; } }
@media (400px <= width <= 700px) { .m6 { background: #c9f; } }
@media (width > 900px), (height < 100px) { .m7 { background: #f99; } }
@media screen, print { .m8 { border-color: #c0c; } }
@media (min-width: 30em) { .m9 { font-weight: bold; } }
@media (unknown-feature: 1) { .m10 { background: #f99; } }
@media not (unknown-feature: 1) { .m11 { background: #9d9; } }`,
  cases: ["m1 screen", "m2 print", "m3 width (500px)", "m4 not", "m5 only + orientation", "m6 range syntax", "m7 or-list", "m8 type list", "m9 em units", "m10 unknown feature", "m11 not unknown"].map((l) => [l, `<div class="t ${l.split(" ")[0]}">${l}</div>`]),
});
def("at-import", {
  head: `<style>@import url("assets/import-a.css");
@import "assets/import-b.css" screen;
@import url("assets/import-print.css") print;
@import url("assets/import-layer.css") layer(imported);
@import url("assets/import-supports.css") supports(display: grid);
@import url("assets/import-supports-no.css") supports(display: nonsense);
.i5 { background: #ddd; }</style>`,
  cases: [["@import url()", `<div class="t i1">a</div>`], ["@import string with media", `<div class="t i2">b</div>`], ["@import print (not applied)", `<div class="t i3">print</div>`], ["@import layer() loses to unlayered", `<div class="t i5">layer</div>`], ["@import supports()", `<div class="t i6">supports</div><div class="t i7">unsupported</div>`]],
});
def("at-font-face", {
  css: `@font-face { font-family: "Local Mono"; src: local("Courier New"); }
@font-face { font-family: "Local Bold"; src: local("Arial Bold"), local("Arial-BoldMT"); font-weight: 700; }
@font-face { font-family: "Missing"; src: url(does-not-exist.woff2) format("woff2"); }
@font-face { font-family: "Ranged"; src: local("Georgia"); unicode-range: U+0041-005A; }
@font-face { font-family: "Sized"; src: local("Arial"); size-adjust: 150%; }
.f1 { font-family: "Local Mono", serif; } .f2 { font-family: "Local Bold"; font-weight: 700; } .f3 { font-family: "Missing", monospace; } .f4 { font-family: "Ranged", Arial; } .f5 { font-family: "Sized", Arial; }`,
  cases: [["local() font", `<div class="t f1">Local Mono text</div>`], ["local() with weight", `<div class="t f2">Bold face</div>`], ["missing url() falls back", `<div class="t f3">Fallback monospace</div>`], ["unicode-range", `<div class="t f4">UPPER lower</div>`], ["size-adjust", `<div class="t f5">Size adjusted</div>`]],
});
def("at-supports", {
  css: `@supports (display: grid) { .s1 { background: #9d9; } }
@supports (display: nonsense) { .s2 { background: #f99; } }
@supports not (display: nonsense) { .s3 { background: #9d9; } }
@supports (display: flex) and (gap: 1px) { .s4 { background: #9d9; } }
@supports (display: nonsense) or (color: red) { .s5 { background: #9d9; } }
@supports selector(:has(a)) { .s6 { background: #9d9; } }
@supports selector(:nonsense) { .s7 { background: #f99; } }
@supports (--custom: anything) { .s8 { background: #9d9; } }
@supports font-tech(color-COLRv1) { .s9 { outline: 2px solid #36c; } }
@supports (accent-color: red) { .s10 { background: #9d9; } }`,
  cases: ["s1 grid", "s2 nonsense", "s3 not", "s4 and", "s5 or", "s6 selector(:has)", "s7 selector(:nonsense)", "s8 custom property", "s9 font-tech()", "s10 accent-color"].map((l) => [l, `<div class="t ${l.split(" ")[0]}">${l}</div>`]),
});
def("at-keyframes", {
  css: `@keyframes grow { from { width: 20px; background: #f00; } to { width: 220px; background: #00f; } }
@keyframes multi { 0%, 100% { margin-left: 0; } 25% { margin-left: 40px; } 50% { margin-left: 80px; } }
@-webkit-keyframes legacy { from { opacity: 0.2; } to { opacity: 1; } }
@keyframes "quoted" { to { height: 40px; } }
.k { height: 20px; background: #9cf; animation-play-state: paused; animation-duration: 4s; animation-timing-function: linear; }
.k1 { animation-name: grow; animation-delay: -1s; } .k2 { animation-name: multi; animation-delay: -1.5s; } .k3 { animation-name: legacy; animation-delay: -2s; } .k4 { animation-name: quoted; animation-delay: -2s; }`,
  cases: [["from/to at 25%", `<div class="k k1"></div>`], ["multiple selectors per keyframe", `<div class="k k2"></div>`], ["@-webkit-keyframes", `<div class="k k3"></div>`], ['quoted name', `<div class="k k4"></div>`]],
});
def("at-layer", {
  css: `@layer base, theme;
@layer theme { .l1 { background: #9cf; } }
@layer base { .l1 { background: #f99; } .l2 { background: #9d9 !important; } }
.l2 { background: #f99 !important; }
@layer theme.dark { .l3 { color: #c00; } }
@layer theme { .l3 { color: #36c; } }
@layer { .l4 { background: #fc9; } }
.l5 { background: #9d9; } @layer base { .l5 { background: #f99; } }
@layer base { .l6 { border-color: #c00 !important; } } @layer theme { .l6 { border-color: #36c !important; } }`,
  cases: [["later layer wins", `<div class="t l1">l1</div>`], ["important in earlier layer wins", `<div class="t l2">l2</div>`], ["sub-layer before its parent", `<div class="t l3">l3</div>`], ["anonymous layer", `<div class="t l4">l4</div>`], ["unlayered beats layered", `<div class="t l5">l5</div>`], ["!important reverses layer order", `<div class="t l6">l6</div>`]],
});
def("at-container", {
  css: `.cq { container-type: inline-size; border: 1px solid #999; margin: 4px 0; }
.cq-n { container: card / inline-size; }
.cq-s { container-type: size; height: 60px; }
@container (min-width: 200px) { .in { background: #9d9; } }
@container (width < 200px) { .in { background: #f99; } }
@container card (min-width: 1px) { .named { outline: 2px solid #36c; } }
@container (orientation: landscape) { .sz { color: #c00; } }
@container (aspect-ratio > 2) { .sz { font-weight: bold; } }
@container (min-width: 200px) and (max-width: 400px) { .in { border: 2px solid #c0c; } }
@container not (min-width: 300px) { .in { font-style: italic; } }
.u { width: 50cqw; height: 10px; background: #36c; }`,
  cases: [["wide container", `<div class="cq" style="width: 320px"><div class="in t">in</div></div>`], ["narrow container", `<div class="cq" style="width: 150px"><div class="in t">in</div></div>`], ["named container", `<div class="cq cq-n" style="width: 250px"><div class="named t">named</div></div>`], ["size container", `<div class="cq cq-s" style="width: 300px"><div class="sz t">size</div></div>`], ["cqw unit", `<div class="cq" style="width: 200px"><div class="u"></div></div>`]],
});
def("at-namespace", {
  prelude: `@namespace url(http://www.w3.org/1999/xhtml);
@namespace h url(http://www.w3.org/1999/xhtml);
@namespace svg url(http://www.w3.org/2000/svg);`,
  css: `@namespace late url(http://www.w3.org/1999/xhtml);
late|p { background: #f99; }
h|p.n1 { background: #9d9; } svg|p { background: #f99; } *|p.n2 { background: #9cf; } |p { background: #f99; } p.n3 { outline: 2px solid #36c; } [*|title].n4 { background: #fc9; } [h|title].n4 { color: #c00; }`,
  cases: [["prefix|type", `<p class="t n1">h|p</p>`], ["svg|p does not match html", `<p class="t">svg|p</p>`], ["*|p", `<p class="t n2">*|p</p>`], ["default namespace", `<p class="t n3">p</p>`], ["attribute namespaces", `<p class="t n4" title="x">[*|title]</p>`]],
});
def("at-property", {
  css: `@property --size { syntax: "<length>"; inherits: false; initial-value: 30px; }
@property --tint { syntax: "<color>"; inherits: true; initial-value: #9cf; }
@property --bad { syntax: "<length>"; inherits: false; }
.p1 { width: var(--size); height: 16px; background: var(--tint); }
.outer { --size: 120px; --tint: #fc9; }
.p2 { width: var(--size, 10px); height: 16px; background: #36c; }`,
  cases: [["initial-value", `<div class="p1"></div>`], ["inherits: false vs true", `<div class="outer"><div class="p1"></div></div>`], ["invalid registration is ignored", `<div class="p2" style="--bad: 80px; width: var(--bad, 10px)"></div>`]],
});
def("at-counter-style", {
  css: `@counter-style thumbs { system: cyclic; symbols: "\\1F44D"; suffix: " "; }
@counter-style abc { system: alphabetic; symbols: a b c; suffix: ") "; }
@counter-style roman-paren { system: extends upper-roman; prefix: "("; suffix: ") "; }
@counter-style fixed3 { system: fixed 3; symbols: x y z; }
@counter-style addi { system: additive; additive-symbols: 10 X, 5 V, 1 I; }
.c1 { list-style: thumbs; } .c2 { list-style: abc; } .c3 { list-style: roman-paren; } .c4 { list-style: fixed3; } .c5 { list-style: addi; }`,
  cases: ["c1 cyclic", "c2 alphabetic", "c3 extends", "c4 fixed", "c5 additive"].map((l) => [l, `<ol class="${l.split(" ")[0]}"><li>one<li>two<li>three<li>four<li>five<li>six</ol>`]),
});
def("at-scope", {
  css: `@scope (.card) { :scope { border: 2px solid #36c; } p { background: #9d9; } }
@scope (.card) to (.content) { span { color: #c00; } }
@scope (.a) { .x { background: #fc9; } }
@scope (.b) { .x { background: #9cf; } }
@scope (.r) { .r { color: #c00; } .o .y { background: #f99; } :scope > .y { border-color: #c0c; } & .z { background: #9d9; } }
@scope (.r) to (.l) { .l { background: #f99; } :scope { outline: 2px solid #36c; } }
#sp { background: #ddf; } @scope (.r) { :scope #sp, :scope .w { background: #f99; } }
@scope (.r) { color: #036; }
.card { margin: 4px 0; padding: 4px; }`,
  cases: [
    ["@scope (.card)", `<div class="card"><p>scoped p</p></div><p>outside p</p>`],
    ["@scope with lower bound", `<div class="card"><span>in scope</span><div class="content"><span>below the bound</span></div></div>`],
    ["scoping proximity", `<div class="a"><div class="b"><div class="x t">nearest scope wins</div></div></div>`],
    ["the root only matches :scope / &", `<div class="o"><div class="r t">root<div class="y t">.o .y (ancestor outside the scope)</div><div><div class="y t">:scope > .y (grandchild)</div></div><div class="z t">& .z</div></div></div>`],
    ["the limit element is out of scope", `<div class="r l t">root that matches the limit<div class="l t">limit</div></div>`],
    ["specificity before proximity", `<div class="r"><div class="t w" id="sp">#sp vs :scope #sp</div></div>`],
  ],
});
def("at-starting-style", { css: `@starting-style { .s { background: #f00; opacity: 0; } } .s { background: #9d9; transition: background 1s; }`, cases: [["@starting-style (no transition at first render)", `<div class="t s">final style</div>`]] });
def("at-page", { css: `@page { margin: 2cm; size: A4; } @page :first { margin-top: 4cm; } .p { background: #9d9; }`, cases: [["@page is ignored on screen", `<div class="t p">screen</div>`]] });
def("at-font-feature-values", { css: `@font-feature-values Arial { @styleset { fancy: 1; } } .f { font-variant-alternates: styleset(fancy); }`, cases: [["@font-feature-values", `<div class="t f">Text with alternates</div>`]] });
def("at-unknown", { css: `@unknown-rule foo { .u { background: #f99; } }\n@media screen { @unknown { x: y } .u2 { background: #9d9; } }\n.u { background: #9cf; }`, cases: [["unknown at-rules are skipped", `<div class="t u">u</div><div class="t u2">u2</div>`]] });

// ----------------------------------------------------------------------
// Media features

function mq(name, queries) {
  def(`media-${name}`, {
    css: queries.map((q, i) => `@media ${q} { .q${i} { background: #9d9; } }`).join("\n"),
    cases: queries.map((q, i) => [q, `<div class="t q${i}">${esc(q)}</div>`]),
  });
}
mq("width-height", ["(min-width: 320px)", "(max-width: 600px)", "(width: 800px)", "(width >= 640px)", "(400px < width < 900px)", "(min-height: 100px)", "(height <= 900px)", "(min-width: 20em)", "(max-width: calc(500px + 1px))"]);
mq("aspect-ratio-orientation", ["(orientation: portrait)", "(orientation: landscape)", "(min-aspect-ratio: 1/1)", "(max-aspect-ratio: 1/2)", "(aspect-ratio > 0.5)", "(aspect-ratio: 16/9)"]);
mq("prefers-color-scheme", ["(prefers-color-scheme: light)", "(prefers-color-scheme: dark)", "(prefers-color-scheme)"]);
mq("prefers-reduced-motion", ["(prefers-reduced-motion: no-preference)", "(prefers-reduced-motion: reduce)", "(prefers-reduced-motion)"]);
mq("hover-pointer", ["(hover: hover)", "(hover: none)", "(any-hover: hover)", "(pointer: fine)", "(pointer: coarse)", "(pointer: none)", "(any-pointer: fine)"]);
mq("resolution", ["(resolution: 1dppx)", "(min-resolution: 2dppx)", "(max-resolution: 96dpi)", "(resolution >= 1x)", "(-webkit-min-device-pixel-ratio: 1)"]);
mq("prefers-contrast-forced-colors", ["(prefers-contrast: no-preference)", "(prefers-contrast: more)", "(forced-colors: none)", "(forced-colors: active)", "(prefers-reduced-transparency: no-preference)", "(inverted-colors: none)"]);
mq("color-gamut-dynamic-range", ["(color)", "(min-color: 8)", "(color-index)", "(monochrome)", "(color-gamut: srgb)", "(color-gamut: p3)", "(dynamic-range: standard)", "(dynamic-range: high)"]);
mq("display-mode-scripting", ["(display-mode: browser)", "(display-mode: standalone)", "(scripting: none)", "(scripting: enabled)", "(update: fast)", "(overflow-block: scroll)", "(grid: 0)"]);

// ----------------------------------------------------------------------
// Value types and units

def("value-number-integer-percentage", {
  css: `.n1 { opacity: 0.5; } .n2 { opacity: 50%; } .n3 { line-height: 1.5; } .n4 { z-index: 3; position: relative; } .n5 { width: 50%; } .n6 { opacity: .25e1; } .n7 { flex-grow: +2; } .n8 { width: 12.5%; } .n9 { line-height: 150%; } .n10 { opacity: -1; }`,
  cases: ["n1 0.5", "n2 50%", "n3 1.5", "n4 integer", "n5 50%", "n6 exponent", "n7 sign", "n8 12.5%", "n9 150%", "n10 clamped"].map((l) => [l, `<div class="t ${l.split(" ")[0]}">${l}</div>`]),
});
def("value-string-ident", {
  css: `.s1::before { content: "double \\"quoted\\" "; } .s2::before { content: 'single \\'quoted\\' '; } .s3::before { content: "esc \\41 \\00e9  \\
continued "; } .s4 { counter-reset: my-counter 3; } .s4::after { content: " " counter(my-counter); } .s5 { font-family: Times New Roman; } .s6 { animation-name: \\31 23; }`,
  cases: ["s1 double", "s2 single", "s3 escapes", "s4 custom-ident", "s5 unquoted family", "s6 escaped ident"].map((l) => [l, `<div class="t ${l.split(" ")[0]}">${l}</div>`]),
});
def("value-url", {
  css: `.u { height: 40px; background-repeat: no-repeat; }
.u1 { background-image: url(${IMG}/ghost.png); } .u2 { background-image: url("${IMG}/ghost.png"); } .u3 { background-image: url( '${IMG}/ghost.png' ); } .u4 { background-image: url(missing.png); background-color: #ddd; } .u5 { background-image: url(); background-color: #eee; }`,
  cases: ["u1 unquoted", "u2 double quoted", "u3 single quoted with spaces", "u4 missing", "u5 empty"].map((l) => [l, `<div class="t u ${l.split(" ")[0]}">${l}</div>`]),
});
def("value-ratio", { css: `.r { width: 80px; background: #9cf; margin: 2px; } .r1 { aspect-ratio: 16 / 9; } .r2 { aspect-ratio: 2; } .r3 { aspect-ratio: 1/1; } .r4 { aspect-ratio: 0.5; } .r5 { aspect-ratio: 3 / 0; }`, cases: ["r1 16 / 9", "r2 2", "r3 1/1", "r4 0.5", "r5 degenerate"].map((l) => [l, `<div class="r ${l.split(" ")[0]}"></div>`]) });
def("value-flex-fr", { css: `.g { display: grid; width: 300px; gap: 2px; background: #eee; } .g > div { background: #9cf; height: 16px; }`, cases: ["1fr 1fr", "1fr 2fr", "0.5fr 1fr", "100px 1fr 2fr", "minmax(0, 1fr) 3fr"].map((v) => [v, `<div class="g" style="grid-template-columns: ${v}"><div></div><div></div><div></div></div>`]) });
def("value-angle", { css: `.a { width: 60px; height: 14px; background: #36c; margin: 14px 20px; }`, cases: ["45deg", "0.5rad", "50grad", "0.125turn", "-30deg", "0"].map((v) => [v, `<div class="a" style="transform: rotate(${v})"></div>`]) });
def("value-time", {
  css: `@keyframes w { from { width: 0; } to { width: 200px; } } .tm { height: 12px; background: #36c; animation: w 2s linear paused; }`,
  cases: ["-1s", "-500ms", "-0.25s", "-1500ms", "0s"].map((v) => [`animation-delay: ${v}`, `<div class="tm" style="animation-delay: ${v}"></div>`]),
});
def("value-resolution", {
  css: `@media (resolution: 96dpi) { .r1 { background: #9d9; } } @media (resolution: 1x) { .r2 { background: #9d9; } } @media (min-resolution: 37.8dpcm) { .r3 { background: #9d9; } } .r4 { height: 40px; background: image-set(url(${IMG}/ghost.png) 1x, url(${IMG}/emblem.png) 2x) no-repeat; }`,
  cases: ["r1 dpi", "r2 x", "r3 dpcm", "r4 image-set"].map((l) => [l, `<div class="t ${l.split(" ")[0]}">${l}</div>`]),
});
function lengthsAs(name, values, css = "") {
  def(name, {
    css: `.L { height: 10px; background: #36c; margin: 2px 0; } ${css}`,
    cases: values.map((v) => [`width: ${v}`, `<div class="L" style="width: ${v}"></div>`]),
  });
}
const lengths = (name, values, css) => lengthsAs(`unit-${name}`, values, css);
lengths("px", ["0", "1px", "10.5px", "100px", "250.25px", "-5px"]);
lengths("em-rem", ["1em", "2.5em", "10em", "1rem", "12.5rem", "calc(2em + 1rem)"], `html { font-size: 12px; } body { font-size: 16px; }`);
def("unit-em-rem-nested", {
  css: `html { font-size: 10px; } .e { font-size: 1.5em; border-left: 1em solid #36c; } .r { font-size: 2rem; border-left: 1em solid #c63; }`,
  cases: [["nested em", `<div class="e">a<div class="e">b<div class="e">c</div></div></div>`], ["rem ignores nesting", `<div class="e"><div class="r">rem</div></div>`]],
});
lengths("percent", ["0%", "25%", "50%", "100%", "33.333%", "calc(50% - 20px)"]);
lengths("viewport", ["10vw", "50vw", "10vh", "10vmin", "10vmax", "calc(100vw - 40px)"]);
lengths("viewport-variants", ["10svw", "10lvw", "10dvw", "10svh", "10lvh", "10dvh", "10vi", "10vb", "10svmin", "10dvmax"]);
lengths("ch-ex", ["10ch", "25ch", "10ex", "20ex", "5ic", "5cap"], `.L { font: 16px Arial; }`);
def("unit-ch-ex-fonts", {
  css: `.L { height: 10px; background: #36c; margin: 2px 0; width: 20ch; } .m { font-family: "Courier New"; } .g { font-family: Georgia; } .x { width: 20ex; }`,
  cases: [["20ch Arial", `<div class="L"></div>`], ["20ch Courier New", `<div class="L m"></div>`], ["20ch Georgia", `<div class="L g"></div>`], ["20ex Georgia", `<div class="L g x"></div>`]],
});
lengths("lh-rlh", ["1lh", "3lh", "1rlh", "4rlh", "calc(2lh + 10px)"], `html { line-height: 1.5; } .L { line-height: 30px; font-size: 20px; }`);
lengths("container", ["50cqw", "50cqh", "50cqi", "50cqb", "50cqmin", "50cqmax"]);
def("unit-container-in-container", {
  css: `.C { container-type: size; width: 300px; height: 80px; border: 1px solid #999; } .L { height: 10px; background: #36c; margin: 2px 0; }`,
  cases: ["50cqw", "50cqh", "100cqi", "100cqb", "50cqmin", "50cqmax"].map((v) => [`width: ${v}`, `<div class="C"><div class="L" style="width: ${v}"></div></div>`]),
});
lengths("absolute", ["1in", "2.54cm", "25.4mm", "40Q", "72pt", "6pc", "1cm", "10mm"]);
lengths("font-relative-rare", ["10cap", "10ic", "10rcap", "10rch", "10rex", "10ric"]);

// ----------------------------------------------------------------------
// Colours

function colors(name, values) {
  def(`color-${name}`, {
    css: `.sw { display: inline-block; width: 60px; height: 24px; margin: 2px; border: 1px solid #000; vertical-align: top; }`,
    cases: values.map((v) => [v, `<span class="sw" style="background-color: ${v}"></span><span class="sw" style="color: ${v}; border-color: currentcolor; border-width: 4px"></span>`]),
  });
}
colors("named", ["red", "rebeccapurple", "cornflowerblue", "DarkSlateGray", "transparent", "currentcolor", "lightgoldenrodyellow", "papayawhip"]);
colors("hex", ["#f00", "#0f08", "#3366cc", "#3366cc80", "#ABCDEF", "#abc"]);
colors("rgb-hsl", ["rgb(255, 0, 0)", "rgba(0, 128, 0, 0.5)", "rgb(0 0 255 / 50%)", "rgb(10% 50% 90%)", "rgb(300 -20 128)", "hsl(120, 100%, 25%)", "hsla(240 100% 50% / 0.3)", "hsl(30deg 80% 60%)", "hsl(0.5turn 50% 50%)", "rgb(none 128 255)"]);
colors("hwb", ["hwb(0 0% 0%)", "hwb(120 20% 30%)", "hwb(240 50% 50%)", "hwb(90 10% 10% / 0.5)", "hwb(200deg 60% 60%)"]);
colors("lab-lch", ["lab(50% 40 -20)", "lab(80 -30 60)", "lab(30% 0 0 / 0.5)", "lch(60% 50 120)", "lch(40 80 300)", "lch(70% 30 30deg / 50%)"]);
colors("oklab-oklch", ["oklab(0.6 0.1 -0.1)", "oklab(70% -0.1 0.1)", "oklch(0.7 0.15 30)", "oklch(50% 0.2 250)", "oklch(0.9 0.05 100 / 0.5)", "oklch(0.24 0.02 250)"]);
colors("color-function", ["color(srgb 1 0 0)", "color(srgb-linear 0.2 0.5 0.8)", "color(display-p3 0 1 0)", "color(a98-rgb 0.5 0.2 0.8)", "color(prophoto-rgb 0.4 0.6 0.2)", "color(rec2020 0.3 0.3 0.7)", "color(xyz 0.2 0.3 0.4)", "color(xyz-d50 0.4 0.3 0.2)", "color(srgb 0.5 0.5 0.5 / 0.5)"]);
colors("color-mix", ["color-mix(in srgb, red, blue)", "color-mix(in srgb, red 25%, blue)", "color-mix(in oklab, #36c, white)", "color-mix(in oklch, red, blue)", "color-mix(in hsl shorter hue, red, blue)", "color-mix(in srgb, red 30%, transparent)", "color-mix(in lab, green 20%, yellow 20%)"]);
def("color-light-dark", {
  css: `.sw { display: inline-block; width: 60px; height: 24px; margin: 2px; border: 1px solid #000; } .l { color-scheme: light; } .d { color-scheme: dark; } .ld { color-scheme: light dark; } .sw { background: light-dark(#9d9, #363); }`,
  cases: [["color-scheme: light", `<div class="l"><span class="sw"></span></div>`], ["color-scheme: dark", `<div class="d"><span class="sw"></span></div>`], ["color-scheme: light dark", `<div class="ld"><span class="sw"></span></div>`], ["inherits color-scheme", `<div class="d"><div><span class="sw"></span></div></div>`]],
});
colors("system", ["Canvas", "CanvasText", "LinkText", "VisitedText", "ActiveText", "ButtonFace", "ButtonText", "ButtonBorder", "Field", "FieldText", "Highlight", "HighlightText", "SelectedItem", "SelectedItemText", "GrayText", "Mark", "MarkText", "AccentColor", "AccentColorText"]);
colors("relative", ["rgb(from red r g b / 50%)", "rgb(from #36c calc(r + 50) g b)", "hsl(from red calc(h + 120) s l)", "oklch(from #36c l c calc(h + 180))", "color(from red srgb r g b / 0.3)"]);

// ----------------------------------------------------------------------
// Images

function images(name, values, h = 40) {
  def(`image-${name}`, {
    css: `.im { width: 200px; height: ${h}px; margin: 2px 0; border: 1px solid #000; }`,
    cases: values.map((v) => [v, `<div class="im" style="background-image: ${v}"></div>`]),
  });
}
images("linear-gradient", ["linear-gradient(red, blue)", "linear-gradient(to right, red, yellow, green)", "linear-gradient(45deg, #36c 20%, #fc9 80%)", "linear-gradient(to bottom right, red, blue)", "linear-gradient(red 0 30%, blue 30% 60%, green 60%)", "linear-gradient(90deg, red, 30%, blue)", "linear-gradient(in oklch, red, blue)", "linear-gradient(in hsl longer hue, red, blue)", "linear-gradient(to right, transparent, #000)"]);
images("radial-gradient", ["radial-gradient(red, blue)", "radial-gradient(circle, red, blue)", "radial-gradient(closest-side, red, blue)", "radial-gradient(circle at 20% 30%, #fc9, #36c)", "radial-gradient(ellipse 50px 20px at center, red, transparent)", "radial-gradient(farthest-corner at 0 0, red, blue 50%, green)", "radial-gradient(40px circle at right, red, blue)"], 60);
images("repeating-gradients", ["repeating-linear-gradient(45deg, red 0 10px, white 10px 20px)", "repeating-linear-gradient(to right, #36c, #fc9 25px)", "repeating-radial-gradient(circle, red 0 5px, white 5px 10px)", "repeating-conic-gradient(red 0 10deg, white 10deg 20deg)"], 60);
images("conic-gradient", ["conic-gradient(red, yellow, green, blue, red)", "conic-gradient(from 90deg, red, blue)", "conic-gradient(at 25% 50%, #36c, #fc9)", "conic-gradient(red 0 25%, blue 25% 50%, green 50%)", "conic-gradient(in oklch, red, blue)"], 80);
images("image-set", [`image-set(url(${IMG}/ghost.png) 1x, url(${IMG}/emblem.png) 2x)`, `image-set("${IMG}/ghost.png" 1x)`, `image-set(url(${IMG}/emblem.png) type("image/png") 1x)`, `-webkit-image-set(url(${IMG}/ghost.png) 1x)`], 50);
images("multiple-layers", [`linear-gradient(rgb(255 0 0 / 0.5), transparent), url(${IMG}/ghost.png)`, `radial-gradient(circle, white 20%, transparent 21%), linear-gradient(#36c, #036)`, `none, linear-gradient(red, blue)`], 50);

// ----------------------------------------------------------------------
// Functions

lengthsAs("fn-calc", ["calc(100px + 20px)", "calc(50% - 10px)", "calc(2 * 3em)", "calc(100% / 3)", "calc((10px + 5%) * 2)", "calc(1px * (2 + 3) * 4)", "calc(100px - -20px)", "calc(10vw + 2em - 5%)"]);
lengthsAs("fn-min-max-clamp", ["min(100px, 50%)", "max(100px, 50%)", "clamp(50px, 30%, 150px)", "clamp(200px, 10%, 300px)", "min(10em, 100px, 20vw)", "max(50px, min(30%, 400px))", "calc(min(100px, 20%) + 10px)"]);
lengthsAs("fn-stepped-sign", ["round(123px, 50px)", "round(down, 123px, 50px)", "round(up, 101px, 25px)", "round(to-zero, -73px, 20px)", "mod(250px, 100px)", "rem(250px, 100px)", "abs(-150px)", "calc(100px * sign(-5))", "calc(100px * sign(20px))"]);
lengthsAs("fn-trig-exp", ["calc(100px * sin(30deg))", "calc(100px * cos(60deg))", "calc(100px * tan(45deg))", "calc(100px * asin(0.5) / 1rad)", "calc(1px * atan2(1, 1) / 1deg)", "calc(10px * pow(2, 3))", "calc(10px * sqrt(16))", "hypot(30px, 40px)", "calc(10px * log(100, 10))", "calc(10px * exp(1))", "calc(10px * pi)", "calc(1px * e * 20)"]);
def("fn-var", {
  css: `:root { --w: 120px; --c: #36c; --empty:; --space: ; --ref: var(--w); --cyc1: var(--cyc2); --cyc2: var(--cyc1); --list: 10px 20px; }
.L { height: 12px; margin: 2px 0; background: var(--c); }`,
  cases: [
    ["var(--w)", `<div class="L" style="width: var(--w)"></div>`],
    ["fallback", `<div class="L" style="width: var(--missing, 80px)"></div>`],
    ["nested fallback", `<div class="L" style="width: var(--a, var(--b, 60px))"></div>`],
    ["reference chain", `<div class="L" style="width: var(--ref)"></div>`],
    ["cycle is invalid", `<div class="L" style="width: 200px; width: var(--cyc1)"></div>`],
    ["invalid at computed value time", `<div class="L" style="--bad: red; width: 150px; width: var(--bad)"></div>`],
    ["in a shorthand", `<div class="L" style="width: 100px; margin: var(--list)"></div>`],
    ["empty value", `<div class="L" style="width: calc(50px var(--empty) + 10px)"></div>`],
    ["inherited override", `<div style="--w: 40px"><div class="L" style="width: var(--w)"></div></div>`],
    ["case-sensitive names", `<div class="L" style="--W: 10px; width: var(--W)"></div>`],
  ],
});
def("fn-attr", {
  css: `.a::before { content: attr(data-label); color: #c00; } .b::after { content: " (" attr(title) ")"; } .c::before { content: attr(data-missing) "fallback?"; } .d::before { content: attr(DATA-UP); }`,
  cases: [["attr(data-label)", `<div class="t a" data-label="from attribute: "> text</div>`], ["attr(title)", `<div class="t b" title="the title">text</div>`], ["missing attribute", `<div class="t c">text</div>`], ["attribute name case", `<div class="t d" data-up="lowercased">text</div>`]],
});
lengthsAs("fn-env", ["env(safe-area-inset-left, 50px)", "calc(100px + env(safe-area-inset-top))", "env(unknown-env, 80px)", "env(titlebar-area-width, 120px)"]);
def("fn-counter-counters", {
  css: `.c { counter-reset: sec; } .c > div { counter-increment: sec; } .c > div::before { content: counter(sec) ". "; }
.r > div::before { content: counter(sec, upper-roman) " - "; } .s ol { counter-reset: item; list-style: none; } .s li { counter-increment: item; } .s li::before { content: counters(item, ".") " "; }
.z > div::before { content: counter(sec, decimal-leading-zero) " "; } .g > div::before { content: counter(sec, lower-greek) " "; }`,
  cases: [["counter()", `<div class="c"><div>a</div><div>b</div><div>c</div></div>`], ["counter(x, upper-roman)", `<div class="c r"><div>a</div><div>b</div><div>c</div></div>`], ["counters()", `<div class="s"><ol><li>one<ol><li>sub<li>sub<ol><li>deep</ol></ol><li>two</ol></div>`], ["decimal-leading-zero", `<div class="c z"><div>a</div><div>b</div></div>`], ["lower-greek", `<div class="c g"><div>a</div><div>b</div></div>`]],
});
def("fn-grid", {
  css: `.g { display: grid; width: 320px; gap: 2px; background: #eee; margin: 2px 0; } .g > div { background: #9cf; height: 16px; overflow: hidden; white-space: nowrap; }`,
  cases: ["repeat(3, 1fr)", "repeat(auto-fill, minmax(60px, 1fr))", "repeat(auto-fit, minmax(60px, 1fr))", "minmax(100px, 1fr) 2fr", "fit-content(80px) 1fr", "repeat(2, 50px [a] 1fr)", "min-content max-content auto"].map((v) => [v, `<div class="g" style="grid-template-columns: ${v}"><div>one</div><div>two longer</div><div>three</div></div>`]),
});
def("fn-easing", {
  css: `@keyframes w { from { width: 0; } to { width: 300px; } } .e { height: 10px; background: #36c; margin: 2px 0; animation: w 1s paused; animation-delay: -0.4s; }`,
  cases: ["linear", "ease", "ease-in", "ease-out", "ease-in-out", "cubic-bezier(0.1, 0.7, 1, 0.1)", "steps(4)", "steps(4, jump-start)", "steps(3, jump-none)", "step-start", "step-end", "linear(0, 0.8 20%, 1)"].map((v) => [v, `<div class="e" style="animation-timing-function: ${v}"></div>`]),
});
def("fn-transform", {
  css: `.x { width: 50px; height: 20px; background: #36c; margin: 18px 30px; display: inline-block; } .w { perspective: 200px; display: inline-block; }`,
  cases: ["translate(10px, 5px)", "translateX(20%)", "scale(1.5, 0.5)", "rotate(30deg)", "skew(20deg, 5deg)", "matrix(1, 0.2, -0.2, 1, 5, 0)", "rotateY(45deg)", "translate3d(10px, 0, 20px)", "scale3d(1, 1.2, 1)", "matrix3d(1,0,0,0, 0,1,0,0, 0,0,1,0, 10,5,0,1)", "perspective(100px) rotateX(30deg)", "rotate(10deg) translate(20px) scale(0.8)"].map((v) => [v, `<div class="w"><div class="x" style="transform: ${v}"></div></div>`]),
});
def("fn-filter", {
  css: `.f { width: 80px; height: 30px; display: inline-block; margin: 6px; background: linear-gradient(90deg, #c33, #36c); }`,
  cases: ["blur(2px)", "brightness(1.5)", "contrast(0.4)", "drop-shadow(3px 3px 2px #000)", "grayscale(1)", "hue-rotate(90deg)", "invert(0.8)", "opacity(0.4)", "saturate(3)", "sepia(1)", "grayscale(0.5) blur(1px)"].map((v) => [v, `<div class="f" style="filter: ${v}"></div>`]),
});
def("fn-shapes", {
  css: `.s { width: 120px; height: 60px; background: linear-gradient(#36c, #c63); display: inline-block; margin: 4px; }`,
  cases: ["inset(10px 20px round 8px)", "circle(25px at 50% 50%)", "ellipse(50px 25px)", "polygon(50% 0, 100% 100%, 0 100%)", "path('M 0 0 L 120 0 L 60 60 Z')", "rect(5px 100px 50px 10px round 5px)", "xywh(10px 10px 80px 40px)", "circle(closest-side)", "polygon(evenodd, 0 0, 100% 0, 100% 100%, 0 100%, 25% 25%, 75% 25%, 75% 75%, 25% 75%)"].map((v) => [v, `<div class="s" style="clip-path: ${v}"></div>`]),
});

// ----------------------------------------------------------------------
// Cascade

def("cascade-origins-important", {
  css: `p { color: #c00 !important; } p.x { color: #36c; } .y { font-weight: bold !important; } .ua-override { display: inline; } b { font-weight: normal; }`,
  cases: [["author !important beats more specific normal", `<p class="t x">red wins</p>`], ["inline style vs !important", `<p class="t" style="color: green">still red</p>`], ["inline !important", `<p class="t" style="color: green !important">green</p>`], ["author beats UA", `<div class="ua-override t">inline div</div> <b>normal b</b>`], ["important in a later rule", `<div class="t y" style="font-weight: 100">bold</div>`]],
});
def("cascade-specificity", {
  css: `#i { background: #9d9; } .c.c.c { background: #f99; } div.c { color: #36c; } .c { color: #c00; } div div { border-color: #c0c; } .w div { border-color: #0cc; } :where(#i) { outline: 3px solid red; } :is(#i, .q) { outline: 2px solid #36c; } [id="i"] { padding: 10px; } #i { padding: 4px; }`,
  cases: [["id beats classes", `<div class="w"><div id="i" class="c t">id</div></div>`], ["type+class beats class", `<div class="c t">class</div>`], ["equal specificity: later wins", `<div class="w"><div class="t">later</div></div>`]],
});
def("cascade-source-order", {
  css: `.o { background: #f99; } .o { background: #9d9; } .p { color: red; color: #36c; } .q { width: 100px; width: bogus; }`,
  cases: [["later rule wins", `<div class="t o">o</div>`], ["later declaration wins", `<div class="t p">p</div>`], ["invalid declarations are dropped", `<div class="t q">q</div>`]],
});
def("cascade-global-keywords", {
  css: `.par { color: #c00; border: 3px solid #36c; font-style: italic; } .k { border: 2px solid #999; padding: 2px; margin: 2px; }`,
  cases: ["initial", "inherit", "unset", "revert"].map((k) => [k, `<div class="par"><div class="k" style="color: ${k}; border-color: ${k}; font-style: ${k}; display: ${k === "inherit" ? "block" : k}">${k}</div></div>`]),
});
def("cascade-revert-layer", {
  css: `@layer a { .r { background: #9d9; color: #036; } } @layer b { .r { background: #f99; } .r.rl { background: revert-layer; color: revert-layer; } } .u { color: #c00; } .u.rl2 { color: revert-layer; }`,
  cases: [["revert-layer falls back to the previous layer", `<div class="t r rl">reverted to layer a</div>`], ["without revert-layer", `<div class="t r">layer b</div>`], ["unlayered revert-layer reverts to layers", `<div class="t r u rl2">unlayered</div>`]],
});
def("cascade-inheritance", {
  css: `.p { color: #c00; font: italic 16px Georgia; border: 2px solid #36c; padding: 6px; letter-spacing: 1px; visibility: visible; }`,
  cases: [["inherited and non-inherited properties", `<div class="p">parent <span>span inherits color/font</span><div class="t">block child</div></div>`], ["explicit inherit of a non-inherited property", `<div class="p"><div style="border: inherit; padding: inherit">inherits border</div></div>`]],
});
def("cascade-all", {
  css: `.p { color: #c00; font-style: italic; } .a { background: #9cf; border: 2px solid #36c; }`,
  cases: ["initial", "inherit", "unset", "revert"].map((k) => [`all: ${k}`, `<div class="p"><div class="a" style="all: ${k}">all ${k} <b>bold</b></div></div>`]),
});
def("cascade-error-recovery", {
  css: `.e1 { color: #c00; background: #9d9 } .e2 { color: ; background: #9cf; } .e3 { background: #fc9; unknown-prop: 1; width: 100px; }
.e4 { background: red; } .e4 {{ background: blue; }} .e4b { background: #9d9; }
.e5 { background: #9d9; background: url(; } .e6 { background: #f99 } } .e7 { background: #9d9; }
.e8 { background: rgb(1,2); background: #9cf; } .e9 { width: 100 px; width: 120px; }
.e10 { background: #9d9; ; ; color: #036; }`,
  cases: ["e1 missing semicolon at end", "e2 empty value", "e3 unknown property", "e4b after bad block", "e5 bad url", "e7 after stray brace", "e8 bad function", "e9 bad dimension", "e10 empty declarations"].map((l) => [l, `<div class="t ${l.split(" ")[0]}">${l}</div>`]),
});
def("cascade-custom-properties", {
  css: `:root { --main: #36c; --pad: 6px; } .c1 { background: var(--main); color: white; padding: var(--pad); } .c2 { --main: #c63; } .c3 { --main: initial; background: var(--main, #9d9); } .c4 { --pad: inherit; } .c5 { --x: 10px !important; } .c5 { --x: 50px; } .c5 > div { width: var(--x); height: 8px; background: #000; }`,
  cases: [["custom property", `<div class="t c1">main</div>`], ["override in subtree", `<div class="c2"><div class="t c1">override</div></div>`], ["initial (guaranteed-invalid)", `<div class="t c3">initial</div>`], ["inherit", `<div class="c4"><div class="t c1">inherit</div></div>`], ["!important custom property", `<div class="c5"><div></div></div>`]],
});
// ----------------------------------------------------------------------
// Bidirectional text

def("text-bidi", {
  css: `.b { width: 240px; font: 16px Arial; } .r { direction: rtl; }`,
  cases: [
    ["rtl paragraph with Latin text and punctuation", `<p class="t b r">The quick brown fox jumps over the lazy dog.</p>`],
    ["Hebrew in an ltr paragraph", `<p class="t b">Hello שלום עולם world.</p>`],
    ["Hebrew paragraph (rtl)", `<p class="t b r">שלום עולם, זה טקסט בעברית.</p>`],
    ["numbers in rtl", `<p class="t b r">מחיר 123 שקלים</p>`],
    ["rtl with an atomic inline", `<p class="t b r">abc <img src="${IMG}/ghost.png" width="16" height="16"> def!</p>`],
  ],
});

def("text-vertical", {
  css: `.v { height: 140px; font: 14px Arial; border: 2px solid #357; padding: 4px; margin: 4px 0; } .rl { writing-mode: vertical-rl; } .lr { writing-mode: vertical-lr; } .slr { writing-mode: sideways-lr; } .v p { margin: 0 0 6px; } .v b { color: #c00; } .ib { display: inline-block; vertical-align: top; }`,
  cases: [
    ["vertical-rl paragraphs", `<div class="v rl"><p>First paragraph of <b>vertical</b> text.</p><p>Second paragraph.</p></div>`],
    ["vertical-lr paragraphs", `<div class="v lr"><p>First paragraph of <b>vertical</b> text.</p><p>Second one.</p></div>`],
    ["sideways-lr", `<div class="v slr">Sideways text read from bottom to top.</div>`],
    ["fixed width", `<div class="v rl" style="width: 120px">Short text.</div>`],
    ["inline-block", `<div>before <span class="v rl ib">vertical inline-block</span> after</div>`],
  ],
});

def("cascade-style-sources", {
  head: `<link rel="stylesheet" href="assets/linked.css"><link rel="stylesheet" href="assets/linked-print.css" media="print"><link rel="alternate stylesheet" href="assets/linked-alt.css" title="alt"><style>.s2 { background: #9cf; }</style><style media="print">.s4 { background: #f99; }</style>`,
  cases: [["<link rel=stylesheet>", `<div class="t s1">linked</div>`], ["<style>", `<div class="t s2">style</div>`], ["style attribute", `<div class="t" style="background: #fc9">attribute</div>`], ["media=print sources", `<div class="t s3 s4">print only</div>`], ["alternate stylesheet is disabled", `<div class="t s5">alternate</div>`]],
});

// ----------------------------------------------------------------------

function page(name, entry) {
  const body = entry.cases.map(([label, html]) => `<div class="case"><div class="label">${esc(label)}</div>\n${html}\n</div>`).join("\n");
  return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
${MARKER}
<title>${esc(name)}</title>
<style>
${entry.prelude ?? ""}
${BASE_CSS}
${entry.css ?? ""}
</style>
${entry.head ?? ""}
</head>
<body>
${body}
</body>
</html>
`;
}

/// Supporting style sheets for the @import / <link> pages.
const ASSETS = {
  "import-a.css": `.i1 { background: #9d9; }\n`,
  "import-b.css": `.i2 { background: #9cf; }\n`,
  "import-print.css": `.i3 { background: #f99; }\n`,
  "import-layer.css": `.i5 { background: #f99; }\n`,
  "import-supports.css": `.i6 { background: #9d9; }\n`,
  "import-supports-no.css": `.i7 { background: #f99; }\n`,
  "linked.css": `@import "linked-nested.css";\n.s1 { background: #9d9; }\n`,
  "linked-nested.css": `.s1 { border-color: #c0c; }\n`,
  "linked-print.css": `.s3 { background: #f99; }\n`,
  "linked-alt.css": `.s5 { background: #f99; }\n`,
};

const args = process.argv.slice(2);
const force = args.includes("--force");
const only = args.filter((a) => !a.startsWith("--"));
mkdirSync(join(outDir, "assets"), { recursive: true });
for (const [file, text] of Object.entries(ASSETS)) writeFileSync(join(outDir, "assets", file), text);
let written = 0;
let kept = 0;
for (const [name, entry] of Object.entries(T)) {
  if (only.length && !only.includes(name)) continue;
  const file = join(outDir, `${name}.html`);
  if (existsSync(file) && !readFileSync(file, "utf8").includes(MARKER) && !force) {
    kept++;
    continue;
  }
  writeFileSync(file, page(name, entry));
  written++;
}
console.log(`${Object.keys(T).length} features: wrote ${written} page(s), kept ${kept} hand-written page(s)`);
