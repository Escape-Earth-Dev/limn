// Generates one test page per CSS property in tests/css/<property>.html
// (the "css" reftest group). Each page renders the property with a range of
// values; the reftest compares computed styles, layout geometry and pixels
// (text hidden) against headless Edge.
//
// Pages written by hand (without the generator marker) are left alone.
//
// Usage: node tools/gen-css-tests.mjs [--force] [property ...]

import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const outDir = join(root, "tests", "css");
const MARKER = '<meta name="generator" content="tools/gen-css-tests.mjs">';
const IMG = "../pages/assets";

const esc = (s) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
const attr = (s) => s.replace(/&/g, "&amp;").replace(/"/g, "&quot;");

const BASE_CSS = `body { font: 14px/1.25 Arial, sans-serif; margin: 8px; }
.case { margin: 0 0 6px; }
.label { font-size: 11px; color: #555; }
.t { background: #cde; border: 2px solid #357; padding: 4px; }
.box { background: #fd9; border: 1px solid #a60; width: 40px; height: 20px; }
.c { background: #eee; border: 1px dashed #999; }`;

const TEXT = "The quick brown fox jumps over the lazy dog.";
const LONG = "Pack my box with five dozen liquor jugs. How vexingly quick daft zebras jump! Sphinx of black quartz, judge my vow.";

// ----------------------------------------------------------------------
// Case builders. Each returns { css?, cases: [[label, html]] }.

/// The property on a block with text.
function block(prop, values, { inner = TEXT, cls = "t", extra = "", wrap = null } = {}) {
  return values.map((v) => {
    const el = `<div class="${cls}" style="${attr(`${extra}${prop}: ${v}`)}">${inner}</div>`;
    return [`${prop}: ${v}`, wrap ? wrap(el) : el];
  });
}

/// The property on an inline-block-ish fixed box inside a container.
function sized(prop, values, opts = {}) {
  return block(prop, values, { inner: "", cls: "box", wrap: (el) => `<div class="c">${el}</div>`, ...opts });
}

/// The property on a container (e.g. inherited text properties).
function para(prop, values, { inner = LONG, extra = "width: 260px; " } = {}) {
  return block(prop, values, { inner, extra, cls: "t" });
}

const FLEX_ITEMS = `<div class="fi" style="width:40px">a</div><div class="fi" style="width:70px;height:30px">bb</div><div class="fi">ccc</div><div class="fi" style="width:50px">dddd</div>`;
const FLEX_CSS = `.fx { display: flex; background: #eee; border: 1px solid #888; width: 300px; min-height: 40px; }
.fi { background: #cde; border: 1px solid #357; padding: 2px; }`;

function flexContainer(prop, values, { items = FLEX_ITEMS, extra = "" } = {}) {
  return values.map((v) => [`${prop}: ${v}`, `<div class="fx" style="${attr(`${extra}${prop}: ${v}`)}">${items}</div>`]);
}

function flexItem(prop, values, { extra = "", container = "" } = {}) {
  return values.map((v) => [
    `${prop}: ${v}`,
    `<div class="fx" style="${attr(container)}"><div class="fi" style="width:40px">a</div><div class="fi" style="${attr(`${extra}${prop}: ${v}`)}">item</div><div class="fi" style="width:30px">c</div></div>`,
  ]);
}

const GRID_CSS = `.gr { display: grid; background: #eee; border: 1px solid #888; width: 300px; }
.gi { background: #cde; border: 1px solid #357; padding: 2px; }`;
const GRID_ITEMS = `<div class="gi">1</div><div class="gi">2</div><div class="gi">3</div><div class="gi">4</div><div class="gi">5</div>`;

function gridContainer(prop, values, { items = GRID_ITEMS, extra = "grid-template-columns: 1fr 1fr 1fr; " } = {}) {
  return values.map((v) => [`${prop}: ${v}`, `<div class="gr" style="${attr(`${extra}${prop}: ${v}`)}">${items}</div>`]);
}

function gridItem(prop, values, { extra = "", container = "grid-template-columns: repeat(4, 1fr); grid-auto-rows: 24px;" } = {}) {
  return values.map((v) => [
    `${prop}: ${v}`,
    `<div class="gr" style="${attr(container)}"><div class="gi">a</div><div class="gi" style="background:#fd9;${attr(`${extra}${prop}: ${v}`)}">item</div><div class="gi">c</div><div class="gi">d</div><div class="gi">e</div></div>`,
  ]);
}

const MC_CSS = `.mc { width: 300px; background: #eee; border: 1px solid #888; column-count: 2; }`;
function multicol(prop, values, { extra = "" } = {}) {
  return values.map((v) => [`${prop}: ${v}`, `<div class="mc" style="${attr(`${extra}${prop}: ${v}`)}">${LONG} ${TEXT}</div>`]);
}

const TABLE_CSS = `table { border: 2px solid #357; } td, th { border: 1px solid #888; padding: 3px; }`;
const TABLE_BODY = `<caption>caption</caption><tr><th>h1</th><th>header two</th></tr><tr><td>a</td><td>b b b</td></tr><tr><td></td><td>long cell text here</td></tr>`;
function table(prop, values, { extra = "", body = TABLE_BODY } = {}) {
  return values.map((v) => [`${prop}: ${v}`, `<table style="${attr(`${extra}${prop}: ${v}`)}">${body}</table>`]);
}

function list(prop, values, { extra = "" } = {}) {
  return values.map((v) => [`${prop}: ${v}`, `<ul style="${attr(`${extra}${prop}: ${v}`)}"><li>one</li><li>two</li><li>three</li></ul>`]);
}

/// Positioned child in a relative container.
function positioned(prop, values, { extra = "position: absolute; " } = {}) {
  return values.map((v) => [
    `${prop}: ${v}`,
    `<div class="c" style="position: relative; height: 60px; width: 300px"><div class="box" style="${attr(`${extra}${prop}: ${v}`)}"></div></div>`,
  ]);
}

function image(prop, values, { extra = "width: 120px; height: 60px; " } = {}) {
  return values.map((v) => [
    `${prop}: ${v}`,
    `<div class="c"><img src="${IMG}/emblem.png" alt="" style="${attr(`${extra}border: 1px solid #357; ${prop}: ${v}`)}"></div>`,
  ]);
}

function transformBox(prop, values, { extra = "" } = {}) {
  return values.map((v) => [
    `${prop}: ${v}`,
    `<div class="c" style="height: 70px; padding: 10px 40px"><div class="t" style="${attr(`width: 80px; height: 30px; ${extra}${prop}: ${v}`)}"></div></div>`,
  ]);
}

/// Values that only affect computed style (no rendering in a static page).
function computedOnly(prop, values, opts = {}) {
  return block(prop, values, { inner: "text", ...opts });
}

function inlineText(prop, values, { extra = "" } = {}) {
  return values.map((v) => [`${prop}: ${v}`, `<p class="c">before <span style="${attr(`${extra}${prop}: ${v}`)}">styled text span</span> after</p>`]);
}

// ----------------------------------------------------------------------
// Values

const LEN = ["0", "10px", "1.5em", "2rem", "5%", "calc(10px + 2%)"];
const SIZES = ["auto", "120px", "50%", "10em", "min-content", "max-content", "fit-content", "fit-content(80px)", "calc(50% - 20px)"];
const MIN_SIZES = ["auto", "0", "200px", "50%", "min-content", "max-content", "fit-content"];
const MAX_SIZES = ["none", "100px", "30%", "min-content", "max-content", "fit-content", "calc(100px + 5%)"];
const MARGINS = ["0", "10px", "-5px", "5%", "auto", "1em", "calc(5px + 1%)"];
const PADS = ["0", "10px", "5%", "1em", "calc(4px + 2%)"];
const BWIDTHS = ["thin", "medium", "thick", "0", "6px", "0.5em"];
const BSTYLES = ["none", "hidden", "dotted", "dashed", "solid", "double", "groove", "ridge", "inset", "outset"];
const COLORS = ["red", "#0a0", "rgb(0 0 255 / 50%)", "hsl(30 100% 50%)", "currentcolor", "transparent", "oklch(0.6 0.15 250)", "color-mix(in srgb, red 30%, blue)"];
const RADII = ["0", "8px", "50%", "10px 20px", "20px / 10px", "30%"];
const BLENDS = ["normal", "multiply", "screen", "overlay", "darken", "lighten", "color-dodge", "color-burn", "hard-light", "soft-light", "difference", "exclusion", "hue", "saturation", "color", "luminosity"];
const ALIGN_C = ["normal", "start", "end", "center", "flex-start", "flex-end", "space-between", "space-around", "space-evenly", "stretch", "safe center", "left", "right"];
const ALIGN_I = ["normal", "stretch", "start", "end", "center", "flex-start", "flex-end", "baseline", "last baseline", "self-start", "self-end", "anchor-center"];
const EASINGS = ["ease", "linear", "ease-in", "ease-out", "ease-in-out", "step-start", "step-end", "steps(4, jump-both)", "cubic-bezier(0.1, 0.7, 1, 0.1)", "linear(0, 0.25 75%, 1)"];
const TIMES = ["0s", "1s", "250ms", "-2s", "1.5s, 2s"];

const sides = ["top", "right", "bottom", "left"];
const logicalSides = ["block-start", "block-end", "inline-start", "inline-end"];

// ----------------------------------------------------------------------
// The table: property -> { cases, css?, html? }

const T = {};
const def = (name, cases, css = "") => {
  T[name] = { cases, css };
};

// Display & box generation
def("display", [
  ...block("display", ["block", "inline", "inline-block", "flow-root", "list-item", "none", "contents", "flex", "inline-flex", "grid", "inline-grid", "table", "inline table", "block flow-root", "inline flow-root"], { inner: `<span class="box" style="display:inline-block"></span> child <b>bold</b>`, wrap: (el) => `<div class="c">before ${el} after</div>` }),
]);
def("visibility", [
  ...block("visibility", ["visible", "hidden", "collapse"], { wrap: (el) => `<div class="c">${el}</div>` }),
  ["collapse table row", `<table class="c"><tr><td>a</td><td>b</td></tr><tr style="visibility: collapse"><td>c</td><td>d</td></tr><tr><td>e</td><td>f</td></tr></table>`],
  ["hidden parent visible child", `<div class="t" style="visibility: hidden">hidden <span style="visibility: visible">visible child</span></div>`],
]);
def("box-sizing", block("box-sizing", ["content-box", "border-box"], { extra: "width: 200px; height: 40px; padding: 10px; border-width: 5px; " }));

// Sizing
for (const p of ["width", "inline-size"]) def(p, sized(p, SIZES, { inner: "w" }).concat(block(p, ["max-content", "min-content", "fit-content"], { wrap: (el) => `<div class="c" style="width: 200px">${el}</div>` })));
for (const p of ["height", "block-size"]) def(p, sized(p, ["auto", "30px", "50%", "3em", "min-content", "max-content", "fit-content", "calc(10px + 1em)"], { extra: "width: 60px; " }).map(([l, h]) => [l, `<div style="height: 80px">${h}</div>`]));
for (const p of ["min-width", "min-inline-size"]) def(p, sized(p, MIN_SIZES, { extra: "width: 30px; " }));
for (const p of ["max-width", "max-inline-size"]) def(p, block(p, MAX_SIZES));
for (const p of ["min-height", "min-block-size"]) def(p, block(p, ["auto", "0", "50px", "3em", "min-content", "fit-content"], { inner: "x" }));
for (const p of ["max-height", "max-block-size"]) def(p, block(p, ["none", "20px", "2em", "min-content", "max-content"], { inner: LONG, extra: "width: 200px; overflow: hidden; " }));

// Margin & padding
def("margin", block("margin", ["0", "10px", "10px 20px", "5px 10% 15px", "1px 2px 3px 4px", "0 auto", "-5px 0 0", "1em 2em"], { extra: "width: 200px; ", wrap: (el) => `<div class="c">${el}</div>` }));
for (const s of sides) def(`margin-${s}`, block(`margin-${s}`, MARGINS, { extra: "width: 200px; ", wrap: (el) => `<div class="c" style="display: flow-root">${el}</div>` }));
def("padding", block("padding", ["0", "10px", "10px 20px", "5px 10% 15px", "1px 2px 3px 4px", "1em 2em"], { wrap: (el) => `<div class="c">${el}</div>` }));
for (const s of sides) def(`padding-${s}`, block(`padding-${s}`, PADS, { wrap: (el) => `<div class="c">${el}</div>` }));
def("margin-block", block("margin-block", ["10px", "5px 20px", "auto", "1em 0"], { extra: "width: 200px; ", wrap: (el) => `<div class="c" style="display: flow-root">${el}</div>` }));
def("margin-inline", block("margin-inline", ["10px", "5px 20px", "auto", "10%"], { extra: "width: 200px; ", wrap: (el) => `<div class="c">${el}</div>` }));
for (const s of ["block-start", "block-end", "inline-start", "inline-end"]) def(`margin-${s}`, block(`margin-${s}`, MARGINS, { extra: "width: 200px; ", wrap: (el) => `<div class="c" style="display: flow-root">${el}</div>` }));
def("padding-block", block("padding-block", ["10px", "5px 20px", "1em 0"], { wrap: (el) => `<div class="c">${el}</div>` }));
def("padding-inline", block("padding-inline", ["10px", "5px 20px", "10%"], { wrap: (el) => `<div class="c">${el}</div>` }));
for (const s of ["block-start", "block-end", "inline-start", "inline-end"]) def(`padding-${s}`, block(`padding-${s}`, PADS, { wrap: (el) => `<div class="c">${el}</div>` }));

// Borders & outline
const bwrap = { wrap: (el) => `<div class="c">${el}</div>`, extra: "border-color: #357; " };
def("border", block("border", ["none", "1px solid red", "3px dashed #0a0", "medium double", "4px groove #888", "thick ridge orange", "5px inset #36c", "5px outset #36c", "2px dotted"], { cls: "t", ...bwrap, extra: "" }));
for (const s of sides) def(`border-${s}`, block(`border-${s}`, ["none", "2px solid red", "4px dashed #0a0", "6px double #357", "thick groove"], { extra: "border: 1px solid #ccc; ", wrap: bwrap.wrap }));
def("border-width", block("border-width", ["1px", "thin medium thick", "0 4px", "1px 2px 3px 4px", "0.3em"], { extra: "border-style: solid; ", wrap: bwrap.wrap }));
for (const s of sides) def(`border-${s}-width`, block(`border-${s}-width`, BWIDTHS, { extra: "border: 2px solid #357; ", wrap: bwrap.wrap }));
def("border-style", block("border-style", ["solid dashed", "dotted solid double groove", "inset outset", ...BSTYLES.slice(0, 4)], { extra: "border-width: 4px; border-color: #357; ", wrap: bwrap.wrap }));
for (const s of sides) def(`border-${s}-style`, block(`border-${s}-style`, BSTYLES, { extra: "border: 4px solid #357; ", wrap: bwrap.wrap }));
def("border-color", block("border-color", ["red", "red green", "red green blue", "red green blue orange", "currentcolor", "rgb(0 0 0 / 30%)"], { extra: "border-width: 4px; border-style: solid; ", wrap: bwrap.wrap }));
for (const s of sides) def(`border-${s}-color`, block(`border-${s}-color`, COLORS, { extra: "border: 4px solid #357; ", wrap: bwrap.wrap }));
def("border-radius", block("border-radius", RADII.concat(["10px 20px 30px 40px / 5px 10px", "50% 0"]), { extra: "border: 3px solid #357; height: 40px; ", wrap: bwrap.wrap }));
for (const c of ["top-left", "top-right", "bottom-right", "bottom-left"]) def(`border-${c}-radius`, block(`border-${c}-radius`, ["0", "10px", "50%", "20px 10px", "30% 5px"], { extra: "border: 3px solid #357; height: 40px; ", wrap: bwrap.wrap }));
for (const d of ["block", "inline"]) {
  def(`border-${d}`, block(`border-${d}`, ["2px solid red", "4px dashed #0a0", "none"], { extra: "border: 1px solid #ccc; ", wrap: bwrap.wrap }));
  for (const e of ["start", "end"]) def(`border-${d}-${e}`, block(`border-${d}-${e}`, ["2px solid red", "4px double #0a0", "none"], { extra: "border: 1px solid #ccc; ", wrap: bwrap.wrap }));
  for (const k of ["width", "style", "color"]) {
    const vals = k === "width" ? ["1px", "4px 8px", "thick"] : k === "style" ? ["solid", "dashed double", "none"] : ["red", "red blue", "currentcolor"];
    def(`border-${d}-${k}`, block(`border-${d}-${k}`, vals, { extra: "border: 3px solid #357; ", wrap: bwrap.wrap }));
    for (const e of ["start", "end"]) {
      const v2 = k === "width" ? ["1px", "6px", "thick"] : k === "style" ? ["solid", "dashed", "double", "none"] : ["red", "#0a0", "currentcolor"];
      def(`border-${d}-${e}-${k}`, block(`border-${d}-${e}-${k}`, v2, { extra: "border: 3px solid #357; ", wrap: bwrap.wrap }));
    }
  }
}
for (const c of ["start-start", "start-end", "end-start", "end-end"]) def(`border-${c}-radius`, block(`border-${c}-radius`, ["0", "12px", "50%", "20px 8px"], { extra: "border: 3px solid #357; height: 40px; ", wrap: bwrap.wrap }));
const BI_SRC = `url(${IMG}/emblem.png)`;
def("border-image", block("border-image", [`${BI_SRC} 30 round`, `${BI_SRC} 20 / 10px stretch`, `linear-gradient(red, blue) 1`, `${BI_SRC} 30 fill / 15px / 5px space`, "none"], { extra: "border: 15px solid #357; height: 40px; ", wrap: bwrap.wrap }));
def("border-image-source", block("border-image-source", ["none", BI_SRC, "linear-gradient(45deg, red, gold)", "radial-gradient(circle, #fff, #036)"], { extra: "border: 12px solid #357; border-image-slice: 25; height: 40px; ", wrap: bwrap.wrap }));
def("border-image-slice", block("border-image-slice", ["30", "10%", "10 20", "30 fill", "5 10 15 20"], { extra: `border: 12px solid #357; border-image-source: ${BI_SRC}; height: 40px; `, wrap: bwrap.wrap }));
def("border-image-width", block("border-image-width", ["1", "10px", "50%", "auto", "5px 20px"], { extra: `border: 12px solid #357; border-image-source: ${BI_SRC}; border-image-slice: 30; height: 40px; `, wrap: bwrap.wrap }));
def("border-image-outset", block("border-image-outset", ["0", "5px", "1", "2px 8px"], { extra: `border: 12px solid #357; border-image-source: ${BI_SRC}; border-image-slice: 30; height: 40px; margin: 10px; `, wrap: bwrap.wrap }));
def("border-image-repeat", block("border-image-repeat", ["stretch", "repeat", "round", "space", "round stretch"], { extra: `border: 15px solid #357; border-image-source: ${BI_SRC}; border-image-slice: 30; height: 40px; `, wrap: bwrap.wrap }));
def("outline", block("outline", ["none", "2px solid red", "3px dashed #0a0", "5px double #357", "4px groove orange", "auto"], { extra: "margin: 8px; ", wrap: bwrap.wrap }));
def("outline-color", block("outline-color", COLORS.slice(0, 6), { extra: "outline: 3px solid; margin: 6px; ", wrap: bwrap.wrap }));
def("outline-style", block("outline-style", ["none", "auto", "dotted", "dashed", "solid", "double", "groove", "ridge", "inset", "outset"], { extra: "outline-width: 4px; outline-color: #a33; margin: 6px; ", wrap: bwrap.wrap }));
def("outline-width", block("outline-width", BWIDTHS, { extra: "outline-style: solid; outline-color: #a33; margin: 6px; ", wrap: bwrap.wrap }));
def("outline-offset", block("outline-offset", ["0", "4px", "-6px", "0.5em"], { extra: "outline: 2px solid #a33; margin: 8px; ", wrap: bwrap.wrap }));
def("box-shadow", block("box-shadow", ["none", "4px 4px #888", "0 0 8px rgb(0 0 0 / 50%)", "inset 0 0 10px #036", "2px 2px 0 4px red", "-3px -3px 5px -2px blue, 6px 6px 0 green", "inset 5px 5px 0 #fd9, 0 0 0 3px #357"], { extra: "margin: 12px; border-radius: 6px; ", wrap: bwrap.wrap }));

// Backgrounds
const bg = (p, vals, extra = "") => def(p, block(p, vals, { extra: `height: 50px; ${extra}`, wrap: bwrap.wrap }));
bg("background", ["none", "#fd9", `url(${IMG}/chest.png) no-repeat 10px 5px`, `linear-gradient(red, blue)`, `url(${IMG}/ghost.png) center / contain no-repeat, linear-gradient(to right, #fff, #357)`, "radial-gradient(circle at 20% 30%, gold, transparent 60%) #036", `repeat-x url(${IMG}/element-arc.png) left bottom / 20px`]);
bg("background-color", COLORS);
bg("background-image", ["none", `url(${IMG}/chest.png)`, "linear-gradient(45deg, red, blue)", "linear-gradient(to right, red 20%, yellow 20% 40%, green 80%)", "repeating-linear-gradient(45deg, #357 0 5px, #cde 5px 10px)", "radial-gradient(red, green, blue)", "radial-gradient(closest-side circle at 30% 40%, white, black)", "repeating-radial-gradient(circle, #357 0 4px, #fd9 4px 8px)", "conic-gradient(red, yellow, lime, aqua, blue, magenta, red)", "conic-gradient(from 90deg at 30% 50%, #357 25%, #fd9 0 50%, #cde 0)", "linear-gradient(in oklch, red, blue)", "linear-gradient(to top right, #fff, #036)", "linear-gradient(red, 30%, blue)"], "background-repeat: no-repeat; ");
bg("background-position", ["0 0", "center", "right bottom", "20px 10px", "50% 25%", "right 10px top 5px", "center bottom 4px"], `background: url(${IMG}/element-void.png) no-repeat #eef; `);
bg("background-position-x", ["0", "center", "right", "30px", "75%", "right 10px"], `background: url(${IMG}/element-void.png) no-repeat #eef; `);
bg("background-position-y", ["0", "center", "bottom", "10px", "75%", "bottom 5px"], `background: url(${IMG}/element-void.png) no-repeat #eef; `);
bg("background-size", ["auto", "contain", "cover", "20px", "50% auto", "auto 30px", "100% 100%", "10px 40px"], `background: url(${IMG}/emblem.png) no-repeat #eef; `);
bg("background-repeat", ["repeat", "repeat-x", "repeat-y", "no-repeat", "space", "round", "repeat no-repeat", "round space"], `background-image: url(${IMG}/element-solar.png); background-size: 22px; `);
bg("background-origin", ["padding-box", "border-box", "content-box"], `background: url(${IMG}/element-arc.png) no-repeat #eef; border: 8px dashed rgb(0 0 0 / 40%); padding: 10px; `);
bg("background-clip", ["border-box", "padding-box", "content-box", "text"], `background: linear-gradient(90deg, #fd9, #36c); border: 8px dashed rgb(0 0 0 / 40%); padding: 10px; `);
bg("background-attachment", ["scroll", "fixed", "local"], `background: url(${IMG}/element-strand.png) #eef; overflow: auto; `);
bg("background-blend-mode", BLENDS, `background: url(${IMG}/chest.png), linear-gradient(90deg, #f00, #00f); `);

// Colour & compositing
def("color", inlineText("color", COLORS.concat(["light-dark(red, blue)", "LinkText", "rgb(from red r g 100)", "lab(50 40 -20)", "color(display-p3 0.2 0.6 0.3)", "hwb(200 10% 20%)"])));
def("opacity", block("opacity", ["1", "0.5", "0", "25%", "0.8"], { wrap: (el) => `<div class="c" style="background: repeating-linear-gradient(90deg, #000 0 10px, #fff 10px 20px)">${el}</div>` }));
def("color-scheme", block("color-scheme", ["normal", "light", "dark", "light dark", "only dark"], { inner: `text <input value="input"> <button>button</button> <a href="#">link</a>`, extra: "background: Canvas; color: CanvasText; " }));
def("accent-color", block("accent-color", ["auto", "red", "#36c", "rgb(0 160 0)"], { inner: `<input type="checkbox" checked> <input type="radio" checked> <progress value="0.6"></progress> <input type="range">` }));
def("mix-blend-mode", block("mix-blend-mode", BLENDS.concat(["plus-lighter"]), { extra: "background: #36c; color: #fff; ", wrap: (el) => `<div class="c" style="background: linear-gradient(90deg, #f80, #0c8); padding: 6px">${el}</div>` }));
def("isolation", block("isolation", ["auto", "isolate"], { inner: `<div class="box" style="mix-blend-mode: multiply; background: #f00"></div>`, extra: "background: #fd9; " }));

// Fonts
const FAM = ["Arial", "'Times New Roman', serif", "Georgia", "'Courier New', monospace", "Verdana", "sans-serif", "serif", "monospace", "system-ui", "cursive", "fantasy", "Consolas, monospace", "'Segoe UI'", "Impact", "Tahoma"];
def("font", para("font", ["16px Arial", "italic bold 12px/30px Georgia, serif", "small-caps 700 1.2em 'Courier New'", "condensed oblique 14px sans-serif", "caption", "menu", "message-box", "status-bar", "small-caption", "icon", "300 18px/1 Verdana"], { inner: TEXT }));
def("font-family", para("font-family", FAM, { inner: TEXT }));
def("font-size", para("font-size", ["xx-small", "x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large", "smaller", "larger", "10px", "1.5em", "150%", "2rem", "calc(10px + 0.5em)", "clamp(10px, 4vw, 20px)"], { inner: TEXT }));
def("font-weight", para("font-weight", ["normal", "bold", "100", "300", "500", "600", "800", "900", "bolder", "lighter", "450"], { inner: TEXT }));
def("font-style", para("font-style", ["normal", "italic", "oblique", "oblique 10deg"], { inner: TEXT }));
def("line-height", para("line-height", ["normal", "1", "1.5", "20px", "2em", "150%", "0", "calc(1em + 4px)"], { inner: LONG }));
def("font-variant-numeric", para("font-variant-numeric", ["normal", "lining-nums", "oldstyle-nums", "proportional-nums", "tabular-nums", "diagonal-fractions", "stacked-fractions", "ordinal", "slashed-zero", "tabular-nums slashed-zero"], { inner: "0123456789 1/2 1st 10.01" }));
for (const p of ["font-stretch", "font-width"]) def(p, para(p, ["normal", "ultra-condensed", "condensed", "semi-expanded", "expanded", "75%", "125%"], { inner: TEXT }));
def("font-variant", para("font-variant", ["normal", "small-caps", "all-small-caps", "none", "common-ligatures tabular-nums", "petite-caps"], { inner: TEXT }));
def("font-variant-caps", para("font-variant-caps", ["normal", "small-caps", "all-small-caps", "petite-caps", "all-petite-caps", "unicase", "titling-caps"], { inner: TEXT }));
def("font-variant-ligatures", para("font-variant-ligatures", ["normal", "none", "common-ligatures", "no-common-ligatures", "discretionary-ligatures", "contextual"], { inner: "office ffi fl Th" }));
def("font-feature-settings", para("font-feature-settings", ["normal", "'liga' 0", "'smcp'", "'kern' off", "'tnum', 'zero'"], { inner: TEXT + " 0123" }));
def("font-variation-settings", para("font-variation-settings", ["normal", "'wght' 700", "'wdth' 75, 'wght' 300"], { inner: TEXT }));
def("font-kerning", para("font-kerning", ["auto", "normal", "none"], { inner: "AVATAR Toward WAVE Yo" }));
def("font-optical-sizing", para("font-optical-sizing", ["auto", "none"], { inner: TEXT }));
def("font-synthesis", para("font-synthesis", ["weight style small-caps", "none", "weight", "style"], { inner: `<b>bold</b> <i>italic</i> <span style="font-variant: small-caps">Small Caps</span>`, extra: "font-family: 'Segoe UI Light', Arial; " }));
for (const k of ["weight", "style", "small-caps"]) def(`font-synthesis-${k}`, para(`font-synthesis-${k}`, ["auto", "none"], { inner: `<b>bold</b> <i>italic</i> <span style="font-variant: small-caps">Small Caps</span>` }));
def("font-size-adjust", para("font-size-adjust", ["none", "0.5", "ex-height 0.6", "cap-height 0.7", "from-font"], { inner: TEXT }));

// Text
const tp = (p, vals, inner = LONG, extra) => def(p, para(p, vals, { inner, extra }));
tp("text-align", ["start", "end", "left", "right", "center", "justify", "match-parent", "-webkit-center"]);
tp("text-indent", ["0", "20px", "-10px", "10%", "2em", "20px hanging", "2em each-line"]);
tp("text-transform", ["none", "capitalize", "uppercase", "lowercase", "full-width", "full-size-kana"], "hello world. ﬁne straße ǆ");
tp("letter-spacing", ["normal", "0", "2px", "-1px", "0.2em", "10%"]);
tp("word-spacing", ["normal", "0", "10px", "-3px", "1em", "50%"]);
tp("white-space", ["normal", "pre", "nowrap", "pre-wrap", "pre-line", "break-spaces", "preserve nowrap"], "  leading   spaces\n and a newline  and   tabs\there  that run on beyond the width of the box ");
tp("white-space-collapse", ["collapse", "preserve", "preserve-breaks", "preserve-spaces", "break-spaces"], "  leading   spaces\n and a newline  and   more   text that wraps around ");
tp("text-wrap", ["wrap", "nowrap", "balance", "pretty", "stable"]);
tp("text-wrap-mode", ["wrap", "nowrap"]);
tp("text-wrap-style", ["auto", "balance", "pretty", "stable"]);
tp("overflow-wrap", ["normal", "break-word", "anywhere"], "Supercalifragilisticexpialidocious_with_a_very_long_unbreakable_token and normal words", "width: 120px; ");
tp("word-break", ["normal", "break-all", "keep-all", "break-word", "auto-phrase"], "Supercalifragilisticexpialidocious_long_token words 日本語のテキストです", "width: 120px; ");
tp("line-break", ["auto", "loose", "normal", "strict", "anywhere"], "日本語「テキスト」です。ー ー and some english text-with-hyphens", "width: 120px; ");
tp("tab-size", ["8", "4", "0", "20px", "2"], "a\tb\tc\n\tindented", "white-space: pre; ");
tp("hyphens", ["none", "manual", "auto"], "An extra&shy;ordinarily hyphen&shy;ation&shy;worthy incomprehensibilities", "width: 110px; ");
tp("hyphenate-character", ["auto", "'='", "'—'"], "An extra&shy;ordinarily hyphen&shy;ation&shy;worthy incomprehensibilities", "width: 110px; hyphens: manual; ");
tp("text-overflow", ["clip", "ellipsis", "'--'"], LONG, "width: 180px; white-space: nowrap; overflow: hidden; ");
tp("line-clamp", ["none", "1", "2", "3"], LONG, "width: 180px; overflow: hidden; display: -webkit-box; -webkit-box-orient: vertical; ");
def("vertical-align", block("vertical-align", ["baseline", "sub", "super", "text-top", "text-bottom", "middle", "top", "bottom", "5px", "-30%", "1em"].map((v) => v), { inner: "", cls: "box", extra: "display: inline-block; ", wrap: (el) => `<div class="c" style="line-height: 40px">Text ${el} <span style="font-size: 24px">Big</span></div>` }));
def("text-decoration", inlineText("text-decoration", ["none", "underline", "overline", "line-through", "underline dotted red", "underline wavy #0a0", "underline overline double blue", "line-through 3px", "underline dashed"]));
def("text-decoration-line", inlineText("text-decoration-line", ["none", "underline", "overline", "line-through", "underline overline line-through", "spelling-error", "grammar-error"]));
def("text-decoration-style", inlineText("text-decoration-style", ["solid", "double", "dotted", "dashed", "wavy"], { extra: "text-decoration-line: underline; " }));
def("text-decoration-color", inlineText("text-decoration-color", COLORS.slice(0, 6), { extra: "text-decoration-line: underline; " }));
def("text-decoration-thickness", inlineText("text-decoration-thickness", ["auto", "from-font", "1px", "4px", "0.2em", "20%"], { extra: "text-decoration-line: underline; " }));
def("text-underline-offset", inlineText("text-underline-offset", ["auto", "0", "4px", "-2px", "0.3em", "20%"], { extra: "text-decoration-line: underline; " }));
def("text-underline-position", inlineText("text-underline-position", ["auto", "under", "from-font", "left", "right"], { extra: "text-decoration-line: underline; " }));
def("text-decoration-skip-ink", inlineText("text-decoration-skip-ink", ["auto", "none", "all"], { extra: "text-decoration-line: underline; font-size: 20px; " }));
def("text-shadow", inlineText("text-shadow", ["none", "1px 1px #888", "2px 2px 3px red", "0 0 5px blue", "-1px 0 #0a0, 1px 0 #00a", "3px 3px 0 rgb(0 0 0 / 30%)"], { extra: "font-size: 20px; " }));
tp("text-rendering", ["auto", "optimizeSpeed", "optimizeLegibility", "geometricPrecision"], TEXT);
tp("text-align-last", ["auto", "start", "end", "left", "right", "center", "justify"], LONG, "text-align: justify; ");
tp("text-box", ["normal", "trim-both cap alphabetic", "trim-start text", "trim-end ex alphabetic"], TEXT, "font-size: 30px; ");
tp("text-box-trim", ["none", "trim-start", "trim-end", "trim-both"], TEXT, "font-size: 30px; ");
tp("text-box-edge", ["auto", "text", "cap alphabetic", "ex alphabetic"], TEXT, "font-size: 30px; text-box-trim: trim-both; ");
def("quotes", inlineText("quotes", ["auto", "none", "'«' '»'", "'\"' '\"' \"'\" \"'\"", "'[' ']' '<' '>'"]).map(([l, h]) => [l, h.replace("styled text span", "<q>outer <q>inner</q> quote</q>")]));
tp("user-select", ["auto", "text", "none", "contain", "all"], TEXT);

// Lists & generated content
def("content", [
  ["::before normal", `<div class="t gen1">text</div>`],
  ["::before string", `<div class="t gen2">text</div>`],
  ["::after attr()", `<div class="t gen3" data-x="ATTR">text</div>`],
  ["counter()", `<div class="t gen4">text</div>`],
  ["open/close-quote", `<div class="t gen5">quoted</div>`],
  ["url()", `<div class="t gen6">image</div>`],
  ["none", `<div class="t gen7">none</div>`],
  ["content on element", `<div class="t" style="content: 'replaced'">original</div>`],
  ["alt text", `<div class="t gen8">alt</div>`],
], `.gen1::before { content: normal; }
.gen2::before { content: "before "; color: red; } .gen2::after { content: " after" ; font-weight: bold; }
.gen3::after { content: " [" attr(data-x) "]"; }
.gen4 { counter-reset: n 4; } .gen4::before { content: counter(n) ". " counter(n, upper-roman) " "; }
.gen5::before { content: open-quote; } .gen5::after { content: close-quote; }
.gen6::before { content: url(${IMG}/element-arc.png); }
.gen7::before { content: none; }
.gen8::before { content: "★" / "star"; }`);
def("list-style", list("list-style", ["disc", "circle inside", "square outside", "decimal", "none", `url(${IMG}/element-arc.png) inside`, "upper-roman inside", "'→ '"]));
def("list-style-type", list("list-style-type", ["disc", "circle", "square", "decimal", "decimal-leading-zero", "lower-roman", "upper-roman", "lower-alpha", "upper-alpha", "lower-greek", "lower-latin", "armenian", "georgian", "hebrew", "cjk-ideographic", "hiragana", "katakana", "disclosure-open", "disclosure-closed", "none", "'* '", "\"\\2713  \""]));
def("list-style-position", list("list-style-position", ["outside", "inside"]));
def("list-style-image", list("list-style-image", ["none", `url(${IMG}/element-arc.png)`, "linear-gradient(red, blue)"]));
def("counter-reset", [
  ...["none", "item", "item 5", "item -2", "a 1 b 2", "reversed(item)"].map((v) => [`counter-reset: ${v}`, `<div class="t" style="counter-reset: ${attr(v)}"><span class="ci">x</span><span class="ci">y</span></div>`]),
], `.ci { counter-increment: item; } .ci::before { content: counter(item) " "; }`);
def("counter-increment", [
  ...["none", "item", "item 2", "item -1", "item 0"].map((v) => [`counter-increment: ${v}`, `<div class="t" style="counter-reset: item"><span style="counter-increment: ${attr(v)}" class="cs">x</span><span style="counter-increment: ${attr(v)}" class="cs">y</span></div>`]),
  ["list-item ol", `<ol><li>a</li><li style="counter-increment: list-item 5">b</li><li>c</li></ol>`],
], `.cs::before { content: counter(item) " "; }`);
def("counter-set", [
  ...["none", "item 10", "item", "item -3"].map((v) => [`counter-set: ${v}`, `<div class="t" style="counter-reset: item 1"><span class="cs">x</span><span style="counter-set: ${attr(v)}" class="cs">y</span><span class="cs">z</span></div>`]),
  ["list-item ol", `<ol><li>a</li><li style="counter-set: list-item 7">b</li><li>c</li></ol>`],
], `.cs { counter-increment: item; } .cs::before { content: counter(item) " "; }`);

// Positioning & stacking
def("position", positioned("position", ["static", "relative", "absolute", "fixed", "sticky"], { extra: "top: 10px; left: 20px; " }));
for (const s of sides) def(s, positioned(s, ["auto", "0", "10px", "-5px", "25%", "calc(10% + 5px)"]));
def("inset", positioned("inset", ["auto", "0", "5px 10px", "10px 20px 15px 40px", "10% auto auto 30%"], { extra: "position: absolute; width: auto; height: auto; " }));
def("inset-block", positioned("inset-block", ["auto", "5px", "5px 10px", "10%"]));
def("inset-inline", positioned("inset-inline", ["auto", "5px", "20px 100px", "10%"], { extra: "position: absolute; width: auto; " }));
for (const s of logicalSides) def(`inset-${s}`, positioned(`inset-${s}`, ["auto", "0", "10px", "25%"]));
def("z-index", [
  ...["auto", "0", "1", "-1", "10"].map((v) => [`z-index: ${v}`, `<div class="c" style="position: relative; height: 50px"><div class="box" style="position: absolute; left: 10px; top: 5px; background: #f99; z-index: ${v}"></div><div class="box" style="position: absolute; left: 30px; top: 15px; z-index: 0"></div></div>`]),
]);
def("float", block("float", ["none", "left", "right", "inline-start", "inline-end"], { inner: "", cls: "box", wrap: (el) => `<div class="c" style="width: 300px">${el}${LONG}</div>` }));
def("clear", block("clear", ["none", "left", "right", "both", "inline-start", "inline-end"], { inner: "cleared", wrap: (el) => `<div class="c" style="width: 300px"><div class="box" style="float:left;height:40px"></div><div class="box" style="float:right;height:60px"></div>${el}</div>` }));

// Overflow
const OV = ["visible", "hidden", "clip", "scroll", "auto"];
for (const p of ["overflow", "overflow-x", "overflow-y"]) def(p, block(p, p === "overflow" ? OV.concat(["hidden visible", "clip scroll"]) : OV, { inner: LONG, extra: "width: 150px; height: 40px; ", wrap: (el) => `<div class="c" style="height: 70px">${el}</div>` }));
def("overflow-clip-margin", block("overflow-clip-margin", ["0px", "10px", "content-box", "padding-box 5px", "border-box"], { inner: `<div style="width: 220px; height: 70px; background: #f99"></div>`, extra: "overflow: clip; width: 150px; height: 40px; margin: 12px; padding: 4px; ", wrap: (el) => `<div class="c" style="height: 80px">${el}</div>` }));
def("scrollbar-gutter", block("scrollbar-gutter", ["auto", "stable", "stable both-edges"], { inner: TEXT, extra: "overflow: auto; width: 200px; " }));
def("scrollbar-width", block("scrollbar-width", ["auto", "thin", "none"], { inner: LONG, extra: "overflow: scroll; width: 200px; height: 40px; " }));
def("scrollbar-color", block("scrollbar-color", ["auto", "red blue", "#357 #cde"], { inner: LONG, extra: "overflow: scroll; width: 200px; height: 40px; " }));
def("scroll-behavior", computedOnly("scroll-behavior", ["auto", "smooth"]));

// Flexbox
def("flex-direction", flexContainer("flex-direction", ["row", "row-reverse", "column", "column-reverse"]));
def("flex-wrap", flexContainer("flex-wrap", ["nowrap", "wrap", "wrap-reverse"], { extra: "width: 150px; " }));
def("flex-flow", flexContainer("flex-flow", ["row wrap", "column", "row-reverse wrap-reverse", "column nowrap"], { extra: "width: 150px; " }));
def("flex-grow", flexItem("flex-grow", ["0", "1", "2", "0.5"]));
def("flex-shrink", flexItem("flex-shrink", ["1", "0", "3"], { extra: "width: 200px; ", container: "width: 200px" }));
def("flex-basis", flexItem("flex-basis", ["auto", "0", "100px", "50%", "content", "min-content", "max-content", "fit-content"]));
def("flex", flexItem("flex", ["initial", "none", "auto", "1", "2 1 50px", "0 0 80px", "1 30%"]));
def("order", flexItem("order", ["0", "-1", "1", "5"]));
def("justify-content", flexContainer("justify-content", ALIGN_C).concat(gridContainer("justify-content", ["start", "center", "space-between", "end"], { extra: "grid-template-columns: 50px 50px; " })));
def("align-items", flexContainer("align-items", ALIGN_I, { extra: "height: 60px; " }).concat(gridContainer("align-items", ["start", "center", "end", "stretch"], { extra: "grid-template-columns: 1fr 1fr; grid-auto-rows: 50px; " })));
def("align-self", flexItem("align-self", ["auto", "normal", "stretch", "start", "end", "center", "flex-start", "flex-end", "baseline", "last baseline", "self-start"], { container: "height: 50px" }));
def("align-content", flexContainer("align-content", ALIGN_C.filter((v) => !["left", "right"].includes(v)), { extra: "flex-wrap: wrap; width: 150px; height: 120px; " }).concat(block("align-content", ["center", "end"], { extra: "height: 60px; " })));
def("justify-items", gridContainer("justify-items", ["normal", "stretch", "start", "end", "center", "left", "right", "legacy center", "baseline"]));
def("justify-self", gridItem("justify-self", ["auto", "normal", "stretch", "start", "end", "center", "left", "right"]).concat(block("justify-self", ["center"], { extra: "width: 100px; " })));
def("place-content", gridContainer("place-content", ["normal", "center", "end start", "space-between center", "stretch"], { extra: "grid-template-columns: 60px 60px; height: 100px; " }));
def("place-items", gridContainer("place-items", ["normal", "center", "end start", "stretch"], { extra: "grid-template-columns: 1fr 1fr; grid-auto-rows: 40px; " }));
def("place-self", gridItem("place-self", ["auto", "center", "end start", "stretch"], { container: "grid-template-columns: repeat(4, 1fr); grid-auto-rows: 40px;" }));
for (const p of ["gap", "row-gap", "column-gap"]) def(p, flexContainer(p, ["normal", "0", "10px", "5%", p === "gap" ? "10px 20px" : "1em"], { extra: "flex-wrap: wrap; width: 160px; " }).concat(gridContainer(p, ["8px", "2em"])).concat(p !== "row-gap" ? multicol(p, ["normal", "40px"]) : []));

// Grid
const G = (p, vals, opts) => def(p, gridContainer(p, vals, opts));
G("grid-template-columns", ["none", "100px 1fr", "repeat(3, 1fr)", "1fr 2fr 1fr", "minmax(50px, 1fr) 100px", "repeat(auto-fill, minmax(60px, 1fr))", "repeat(auto-fit, 70px)", "[a] 50px [b] auto [c]", "fit-content(80px) 1fr", "min-content max-content", "subgrid"], { extra: "" });
G("grid-template-rows", ["none", "30px 50px", "repeat(2, 20px)", "1fr 2fr", "min-content auto", "masonry"], { extra: "grid-template-columns: 1fr 1fr 1fr; height: 120px; " });
G("grid-template-areas", ["none", "'a a b' 'c d d'", "'a . b' 'a c c'"], { extra: "grid-template-columns: 1fr 1fr 1fr; ", items: `<div class="gi" style="grid-area: a">a</div><div class="gi" style="grid-area: b">b</div><div class="gi" style="grid-area: c">c</div><div class="gi" style="grid-area: d">d</div>` });
G("grid-template", ["none", "30px 40px / 1fr 2fr", "'a a' 30px 'b c' 40px / 1fr 1fr"], { extra: "" });
G("grid-auto-columns", ["auto", "50px", "1fr", "minmax(40px, auto)", "40px 80px"], { extra: "grid-auto-flow: column; " });
G("grid-auto-rows", ["auto", "30px", "1fr", "minmax(20px, auto)", "20px 40px"], { extra: "grid-template-columns: 1fr 1fr; height: 150px; " });
G("grid-auto-flow", ["row", "column", "dense", "row dense", "column dense"], { extra: "grid-template-columns: repeat(3, 1fr); grid-template-rows: 30px 30px; ", items: `<div class="gi" style="grid-column: span 2">wide</div><div class="gi">1</div><div class="gi" style="grid-column: span 3">wider</div><div class="gi">2</div><div class="gi">3</div>` });
for (const p of ["grid-row-start", "grid-row-end", "grid-column-start", "grid-column-end"]) def(p, gridItem(p, ["auto", "1", "3", "-1", "span 2", "a", "2 a"], { container: "grid-template-columns: [a] repeat(4, 1fr); grid-template-rows: [a] 24px 24px 24px;" }));
for (const p of ["grid-row", "grid-column"]) def(p, gridItem(p, ["auto", "1 / 3", "2 / span 2", "span 3", "-1 / 1", "1"], { container: "grid-template-columns: repeat(4, 1fr); grid-template-rows: 24px 24px 24px;" }));
def("grid-area", gridItem("grid-area", ["auto", "1 / 1 / 3 / 3", "2 / 2", "span 2 / span 3", "x"], { container: "grid-template-columns: repeat(4, 1fr); grid-template-areas: '. x x .' '. x x .'; grid-auto-rows: 24px;" }));
G("grid", ["none", "30px 40px / 1fr 1fr", "auto-flow / 1fr 1fr 1fr", "auto-flow dense 30px / 50px 50px", "'a b' 30px / 1fr 2fr"], { extra: "" });

// Multi-column
const M = (p, vals, extra = "") => def(p, multicol(p, vals, { extra }));
M("columns", ["auto", "2", "100px", "3 80px", "auto 120px"], "column-count: auto; ");
M("column-count", ["auto", "1", "2", "3"]);
M("column-width", ["auto", "80px", "150px", "10em"], "column-count: auto; ");
M("column-rule", ["none", "1px solid red", "3px dashed #357", "5px double green"]);
M("column-rule-width", ["thin", "medium", "4px"], "column-rule-style: solid; ");
M("column-rule-style", ["none", "solid", "dotted", "dashed", "double", "groove", "inset"], "column-rule-width: 4px; column-rule-color: #357; ");
M("column-rule-color", ["red", "#357", "currentcolor"], "column-rule: 3px solid; ");
def("column-span", [["column-span: none", `<div class="mc">${LONG}<h4 style="column-span: none; margin: 0; background: #fd9">heading</h4>${TEXT}</div>`], ["column-span: all", `<div class="mc">${LONG}<h4 style="column-span: all; margin: 0; background: #fd9">heading</h4>${TEXT}</div>`]]);
M("column-fill", ["balance", "auto", "balance-all"], "height: 120px; ");

// Tables
const TB = (p, vals, extra) => def(p, table(p, vals, { extra }));
TB("border-collapse", ["separate", "collapse"]);
TB("border-spacing", ["0", "2px", "10px 4px", "0.5em"]);
TB("caption-side", ["top", "bottom"]);
TB("table-layout", ["auto", "fixed"], "width: 250px; ");
TB("empty-cells", ["show", "hide"], "background: #eee; ");

// Replaced elements
def("object-fit", image("object-fit", ["fill", "contain", "cover", "none", "scale-down"]));
def("object-position", image("object-position", ["50% 50%", "left top", "right bottom", "10px 20px", "-20px center"], { extra: "width: 120px; height: 60px; object-fit: none; " }));
def("image-rendering", image("image-rendering", ["auto", "smooth", "high-quality", "pixelated", "crisp-edges"], { extra: "width: 192px; height: 200px; " }).map(([l, h]) => [l, h.replace("emblem.png", "element-arc.png")]));

// Transforms
const TR = (p, vals, extra) => def(p, transformBox(p, vals, { extra }));
TR("transform", ["none", "translate(10px, 5px)", "rotate(15deg)", "scale(1.2, 0.8)", "skew(10deg, 5deg)", "matrix(1, 0.2, -0.2, 1, 5, 0)", "rotate(45deg) translateX(10px)", "translate(-50%, 10%)", "perspective(100px) rotateY(30deg)", "rotateX(40deg)", "scale3d(0.8, 0.8, 1) translateZ(10px)", "matrix3d(1,0,0,0, 0,1,0,0, 0,0,1,0, 10,5,0,1)"]);
TR("transform-origin", ["50% 50%", "left top", "right bottom", "10px 20px", "center 100%", "0 0 10px"], "transform: rotate(20deg); ");
TR("translate", ["none", "10px", "10px 20%", "-5px 5px 10px"]);
TR("rotate", ["none", "20deg", "-0.1turn", "x 40deg", "1 1 0 45deg"]);
TR("scale", ["none", "1.5", "0.5 1", "120% 80%", "1 1 2"]);
TR("transform-box", ["view-box", "content-box", "border-box", "fill-box", "stroke-box"], "transform: rotate(10deg); transform-origin: 0 0; padding: 10px; ");
def("perspective", transformBox("perspective", ["none", "100px", "300px", "2em"]).map(([l, h]) => [l, h.replace('style="width: 80px; height: 30px; perspective', 'style="width: 80px; height: 30px; transform: rotateY(40deg); perspective')]).concat([["perspective on parent", `<div class="c" style="perspective: 150px; height: 60px; padding: 10px 40px"><div class="t" style="width: 80px; height: 30px; transform: rotateX(45deg)"></div></div>`]]));
def("perspective-origin", ["50% 50%", "left top", "right bottom", "20px 80%"].map((v) => [`perspective-origin: ${v}`, `<div class="c" style="perspective: 150px; perspective-origin: ${v}; height: 60px; padding: 10px 40px"><div class="t" style="width: 80px; height: 30px; transform: rotateY(40deg)"></div></div>`]));
def("transform-style", ["flat", "preserve-3d"].map((v) => [`transform-style: ${v}`, `<div class="c" style="perspective: 200px; height: 70px; padding: 10px 40px"><div class="t" style="transform-style: ${v}; transform: rotateY(30deg); width: 100px; height: 40px"><div class="box" style="transform: rotateX(45deg)"></div></div></div>`]));
def("backface-visibility", ["visible", "hidden"].map((v) => [`backface-visibility: ${v}`, `<div class="c" style="height: 50px; padding: 5px 40px"><div class="t" style="backface-visibility: ${v}; transform: rotateY(180deg); width: 100px; height: 30px">back</div></div>`]));

// Effects
const FILTERS = ["none", "blur(3px)", "brightness(150%)", "contrast(50%)", "grayscale(100%)", "hue-rotate(90deg)", "invert(1)", "opacity(0.4)", "saturate(3)", "sepia(80%)", "drop-shadow(3px 3px 2px #333)", "grayscale(1) blur(1px)"];
def("filter", block("filter", FILTERS, { inner: `<img src="${IMG}/chest.png" alt="" width="40" height="40"> filtered`, extra: "background: linear-gradient(90deg, #f80, #08f); " }));
def("backdrop-filter", block("backdrop-filter", ["none", "blur(4px)", "grayscale(1)", "invert(1)", "brightness(0.5) saturate(2)"], { inner: "backdrop", extra: "background: rgb(255 255 255 / 30%); width: 150px; ", wrap: (el) => `<div class="c" style="background: repeating-linear-gradient(45deg, #f00 0 6px, #00f 6px 12px); padding: 8px">${el}</div>` }));
def("clip-path", block("clip-path", ["none", "inset(10px 20px)", "inset(5px round 10px)", "circle(40%)", "circle(20px at 30% 50%)", "ellipse(60px 20px at center)", "polygon(50% 0, 100% 100%, 0 100%)", "polygon(evenodd, 0 0, 100% 0, 100% 100%, 0 100%, 30% 30%, 70% 30%, 70% 70%, 30% 70%)", "padding-box", "content-box", "xywh(10px 5px 50% 20px round 5px)", "rect(5px 100px 30px 10px)"], { inner: TEXT, extra: "height: 40px; padding: 6px; background: #36c; " }));
def("mask", block("mask", ["none", "linear-gradient(black, transparent)", "conic-gradient(black 25%, transparent 0) center / 40px 40px repeat", "radial-gradient(circle, black 50%, transparent 51%)"], { inner: "", extra: "height: 60px; background: #36c; " }));
def("mask-image", block("mask-image", ["none", "linear-gradient(to right, black, transparent)", "radial-gradient(closest-side, black 60%, transparent)", "repeating-linear-gradient(90deg, black 0 5px, transparent 5px 10px)"], { inner: "", extra: "height: 50px; background: #36c; " }));
def("mask-mode", block("mask-mode", ["match-source", "alpha", "luminance"], { inner: "", extra: "height: 50px; background: #36c; mask-image: linear-gradient(90deg, rgb(255 255 255 / 100%), rgb(0 0 0 / 50%)); " }));
def("mask-repeat", block("mask-repeat", ["repeat", "no-repeat", "repeat-x", "space", "round"], { inner: "", extra: "height: 50px; background: #36c; mask-image: radial-gradient(circle, black 60%, transparent 61%); mask-size: 30px 30px; " }));
def("mask-position", block("mask-position", ["0 0", "center", "right bottom", "20px 10px"], { inner: "", extra: "height: 50px; background: #36c; mask-image: radial-gradient(circle, black 60%, transparent 61%); mask-size: 30px 30px; mask-repeat: no-repeat; " }));
def("mask-clip", block("mask-clip", ["border-box", "padding-box", "content-box", "no-clip"], { inner: "", extra: "height: 50px; padding: 8px; border: 6px solid #a33; background: #36c; mask-image: linear-gradient(black, black); " }));
def("mask-origin", block("mask-origin", ["border-box", "padding-box", "content-box"], { inner: "", extra: "height: 50px; padding: 8px; border: 6px solid #a33; background: #36c; mask-image: radial-gradient(circle, black 60%, transparent 61%); mask-size: 30px 30px; mask-repeat: no-repeat; " }));
def("mask-size", block("mask-size", ["auto", "contain", "cover", "20px", "50% 100%"], { inner: "", extra: "height: 50px; background: #36c; mask-image: radial-gradient(circle, black 60%, transparent 61%); " }));
def("mask-composite", block("mask-composite", ["add", "subtract", "intersect", "exclude"], { inner: "", extra: "height: 50px; background: #36c; mask-image: linear-gradient(90deg, black, transparent), linear-gradient(black, transparent); " }));

// Transitions & animations (computed values; paused animations at a fixed time render deterministically)
const C = (p, vals) => def(p, computedOnly(p, vals));
C("transition", ["none", "all 1s", "opacity 0.5s ease-in 100ms", "color 2s, background-color 1s linear", "width 1s steps(3)", "display 1s allow-discrete"]);
C("transition-property", ["all", "none", "opacity", "width, height", "--custom"]);
C("transition-duration", TIMES.filter((t) => t !== "-2s"));
C("transition-delay", TIMES);
C("transition-timing-function", EASINGS);
C("transition-behavior", ["normal", "allow-discrete"]);
const ANIM_CSS = `@keyframes slide { from { transform: translateX(0); background-color: #cde; } to { transform: translateX(150px); background-color: #f80; } }
@keyframes grow { 0% { width: 20px; } 50% { width: 200px; } 100% { width: 100px; } }
.an { width: 60px; height: 20px; background: #cde; border: 1px solid #357; }`;
const anim = (p, vals, extra) => def(p, vals.map((v) => [`${p}: ${v}`, `<div class="c"><div class="an" style="${attr(`${extra}${p}: ${v}`)}"></div></div>`]), ANIM_CSS);
anim("animation", ["none", "slide 10s linear -5s paused", "grow 4s ease-in -1s paused", "slide 2s steps(4) -1s paused both", "slide 10s linear -2s paused reverse", "slide 10s linear -15s paused 2 alternate"], "");
anim("animation-name", ["none", "slide", "grow", "unknown"], "animation-duration: 10s; animation-delay: -5s; animation-play-state: paused; animation-timing-function: linear; ");
anim("animation-duration", ["auto", "0s", "10s", "20s"], "animation-name: slide; animation-delay: -5s; animation-play-state: paused; animation-timing-function: linear; animation-fill-mode: both; ");
anim("animation-timing-function", EASINGS, "animation-name: slide; animation-duration: 10s; animation-delay: -3s; animation-play-state: paused; ");
anim("animation-delay", ["0s", "-2s", "-5s", "-9s", "5s"], "animation-name: slide; animation-duration: 10s; animation-play-state: paused; animation-timing-function: linear; ");
anim("animation-iteration-count", ["1", "2", "infinite", "0.5", "0"], "animation-name: slide; animation-duration: 4s; animation-delay: -6s; animation-play-state: paused; animation-timing-function: linear; animation-fill-mode: forwards; ");
anim("animation-direction", ["normal", "reverse", "alternate", "alternate-reverse"], "animation-name: slide; animation-duration: 4s; animation-delay: -5s; animation-iteration-count: 3; animation-play-state: paused; animation-timing-function: linear; ");
anim("animation-fill-mode", ["none", "forwards", "backwards", "both"], "animation-name: slide; animation-duration: 2s; animation-delay: -5s; animation-play-state: paused; animation-timing-function: linear; ");
anim("animation-play-state", ["paused", "running, paused"], "animation-name: slide; animation-duration: 10s; animation-delay: -5s; animation-timing-function: linear; ");
anim("animation-composition", ["replace", "add", "accumulate"], "transform: translateY(5px); animation-name: slide; animation-duration: 10s; animation-delay: -5s; animation-play-state: paused; animation-timing-function: linear; ");

// Interaction
C("cursor", ["auto", "default", "pointer", "text", "move", "not-allowed", "grab", "crosshair", "wait", "help", "zoom-in", "col-resize", "none", `url(${IMG}/element-arc.png) 4 4, pointer`]);
C("pointer-events", ["auto", "none", "visiblePainted", "all"]);
def("appearance", block("appearance", ["auto", "none", "menulist-button", "textfield", "button"], { inner: `<input value="text"> <button>btn</button> <select><option>opt</option></select> <input type="checkbox" checked>`, extra: "" }).map(([l, h]) => [l, h.replace(/<(input|button|select)/g, (m) => `${m} style="appearance: ${l.split(": ")[1]}"`)]));
def("caret-color", block("caret-color", ["auto", "red", "transparent"], { inner: `<input value="text">` }));
def("resize", block("resize", ["none", "both", "horizontal", "vertical", "block", "inline"], { inner: TEXT, extra: "overflow: auto; width: 200px; height: 40px; " }).concat([["textarea resize: none", `<textarea style="resize: none">text</textarea>`]]));

// Containment
const CQ_CSS = `.cq { container-type: inline-size; width: 300px; background: #eee; }
.cq-small { width: 150px; }
@container (min-width: 200px) { .cqi { background: #9d9; padding: 10px; } }
@container named (max-width: 160px) { .cqn { background: #d99; } }
@container (width < 200px) { .cqi { font-size: 10px; } }`;
def("container", [["container: none", `<div class="t" style="container: none"><div class="cqi">item</div></div>`], ["container: named / inline-size", `<div class="t cq-small" style="container: named / inline-size"><div class="cqi cqn">item</div></div>`], ["container: x / size", `<div class="t" style="container: x / size; height: 40px; width: 250px"><div class="cqi">item</div></div>`]], CQ_CSS);
def("container-type", [["normal", `<div class="t" style="container-type: normal"><div class="cqi">item</div></div>`], ["inline-size", `<div class="t" style="container-type: inline-size; width: 250px"><div class="cqi">wide</div></div>`], ["inline-size narrow", `<div class="t cq-small" style="container-type: inline-size"><div class="cqi">narrow</div></div>`], ["size", `<div class="t" style="container-type: size; width: 220px; height: 40px"><div class="cqi">size</div></div>`]], CQ_CSS);
def("container-name", [["named", `<div class="t cq-small" style="container-name: named; container-type: inline-size"><div class="cqn">named</div></div>`], ["other", `<div class="t cq-small" style="container-name: other; container-type: inline-size"><div class="cqn">other</div></div>`], ["two names", `<div class="t cq-small" style="container-name: a named; container-type: inline-size"><div class="cqn">two</div></div>`]], CQ_CSS);
def("contain", block("contain", ["none", "strict", "content", "size", "inline-size", "layout", "style", "paint", "size layout"], { inner: `child <div class="box" style="position: absolute; left: 180px"></div>`, extra: "width: 160px; " }));
def("content-visibility", block("content-visibility", ["visible", "hidden", "auto"], { inner: TEXT, extra: "contain-intrinsic-size: 100px 30px; " }));
def("contain-intrinsic-size", block("contain-intrinsic-size", ["none", "100px", "120px 40px", "auto 50px"], { inner: "", extra: "contain: size; display: inline-block; " }));
for (const p of ["contain-intrinsic-width", "contain-intrinsic-height", "contain-intrinsic-inline-size", "contain-intrinsic-block-size"]) def(p, block(p, ["none", "60px", "auto 30px"], { inner: "", extra: "contain: size; display: inline-block; " }));
C("will-change", ["auto", "transform", "opacity, scroll-position", "contents"]);
def("zoom", block("zoom", ["normal", "1", "2", "50%", "1.5"], { inner: `zoomed <span class="box" style="display: inline-block"></span>`, extra: "width: 120px; " }));

// Writing modes and cascade-wide properties
tp("direction", ["ltr", "rtl"], TEXT);
tp("unicode-bidi", ["normal", "embed", "isolate", "bidi-override", "isolate-override", "plaintext"], TEXT);
tp("writing-mode", ["horizontal-tb", "vertical-rl", "vertical-lr", "sideways-rl", "sideways-lr"], TEXT, "height: 120px; ");
def("all", block("all", ["initial", "inherit", "unset", "revert", "revert-layer"], { inner: `text <b>bold</b>`, wrap: (el) => `<div class="c" style="color: #a33; font-style: italic">${el}</div>` }));

// ----------------------------------------------------------------------

function page(name, entry) {
  const cases = entry.cases.map(([label, html]) => `<div class="case"><div class="label">${esc(label)}</div>\n${html}\n</div>`).join("\n");
  return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
${MARKER}
<title>${esc(name)}</title>
<style>
${BASE_CSS}
${FLEX_CSS}
${GRID_CSS}
${MC_CSS}
${TABLE_CSS}
${entry.css ?? ""}
</style>
</head>
<body>
${cases}
</body>
</html>
`;
}

const args = process.argv.slice(2);
const force = args.includes("--force");
const only = args.filter((a) => !a.startsWith("--"));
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
console.log(`${Object.keys(T).length} properties: wrote ${written} page(s), kept ${kept} hand-written page(s)`);
