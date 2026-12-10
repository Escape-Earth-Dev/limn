// Captures reference data from headless Edge/Chrome for test pages:
//   tests/reference/<group>/<page>/dom.txt      DOM tree (html5lib test format)
//   tests/reference/<group>/<page>/styles.json  computed styles per element
//   tests/reference/<group>/<page>/w<W>.json    geometry (element + text rects) at width W
//   tests/reference/<group>/<page>/w<W>.png     full-page screenshot (group "pages" only)
//
// Usage: node tools/capture.mjs [page ...] [--widths 320,800,1280]
//   (pages: .html paths, group names "pages"/"elements", or page names;
//    default: every page in tests/pages and tests/elements)

import { mkdirSync, writeFileSync, readdirSync, existsSync, readFileSync } from "node:fs";
import { basename, join, dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { Browser } from "./cdp.mjs";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
export const DEFAULT_WIDTHS = [320, 480, 800, 1024, 1366, 1920];
export const VIEWPORT_HEIGHT = 900;

// Properties compared by the style check (getComputedStyle names), shared
// with the Zig side (harness/dump.zig embeds the same file).
export const STYLE_PROPS = readFileSync(join(root, "harness", "style-props.txt"), "utf8").split(/\r?\n/).filter(Boolean);

// Runs inside the page.
function extractDom() {
  const lines = [];
  const pad = (d) => "| " + "  ".repeat(d);
  function attrs(el, d) {
    const list = Array.from(el.attributes).map((a) => [a.prefix ? `${a.prefix} ${a.localName}` : a.name, a.value]);
    list.sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0));
    for (const [n, v] of list) lines.push(`${pad(d)}${n}="${v}"`);
  }
  function walk(n, d) {
    switch (n.nodeType) {
      case 1: {
        const ns = n.namespaceURI;
        const prefix = ns === "http://www.w3.org/2000/svg" ? "svg " : ns === "http://www.w3.org/1998/Math/MathML" ? "math " : "";
        lines.push(`${pad(d)}<${prefix}${n.localName}>`);
        attrs(n, d + 1);
        if (n.localName === "template" && n.content) {
          lines.push(`${pad(d + 1)}content`);
          for (const c of n.content.childNodes) walk(c, d + 2);
        }
        for (const c of n.childNodes) walk(c, d + 1);
        break;
      }
      case 3: lines.push(`${pad(d)}"${n.data}"`); break;
      case 8: lines.push(`${pad(d)}<!-- ${n.data} -->`); break;
      case 7: lines.push(`${pad(d)}<?${n.target} ${n.data}>`); break;
      case 10: {
        const ids = n.publicId || n.systemId ? ` "${n.publicId}" "${n.systemId}"` : "";
        lines.push(`${pad(d)}<!DOCTYPE ${n.name}${ids}>`);
        break;
      }
    }
  }
  for (const c of document.childNodes) walk(c, 0);
  return lines.join("\n") + "\n";
}

function extractStyles(props) {
  // Deduplicated: each distinct style row once.
  const styles = [];
  const index = new Map();
  const elements = [];
  const walk = (el) => {
    const cs = getComputedStyle(el);
    const row = props.map((p) => cs.getPropertyValue(p));
    const key = JSON.stringify(row);
    let i = index.get(key);
    if (i === undefined) {
      i = styles.length;
      styles.push(row);
      index.set(key, i);
    }
    elements.push([el.localName, i]);
    for (const c of el.children) walk(c);
  };
  walk(document.documentElement);
  return { props, styles, elements };
}

export function extractGeometry() {
  const round = (v) => Math.round(v * 1000) / 1000;
  const rect = (r) => [round(r.x), round(r.y), round(r.width), round(r.height)];
  const nodes = [];
  const range = document.createRange();
  function textFragments(t) {
    // Group visible (non-zero width) characters by line.
    const frags = [];
    let cur = null;
    for (let i = 0; i < t.data.length; i++) {
      range.setStart(t, i);
      range.setEnd(t, i + 1);
      const rs = range.getClientRects();
      if (rs.length === 0) continue;
      const r = rs[rs.length - 1];
      if (r.width === 0) continue;
      if (cur && Math.abs(r.y - cur.y) < 0.01 && r.x >= cur.x - 0.01) {
        cur.end = i + 1;
        cur.right = Math.max(cur.right, r.x + r.width);
        cur.h = Math.max(cur.h, r.height);
      } else {
        if (cur) frags.push(cur);
        cur = { start: i, end: i + 1, x: r.x, y: r.y, right: r.x + r.width, h: r.height };
      }
    }
    if (cur) frags.push(cur);
    return frags.map((f) => [f.start, f.end, round(f.x), round(f.y), round(f.right - f.x), round(f.h)]);
  }
  function walk(n, d = 0) {
    if (n.nodeType === 1) {
      nodes.push({ k: "e", tag: n.localName, d, r: Array.from(n.getClientRects(), rect) });
      for (const c of n.childNodes) walk(c, d + 1);
    } else if (n.nodeType === 3) {
      nodes.push({ k: "t", d, f: textFragments(n) });
    }
  }
  walk(document.documentElement);
  const de = document.documentElement;
  return {
    viewport: [innerWidth, innerHeight],
    size: [de.scrollWidth, de.scrollHeight],
    nodes,
  };
}

/// Test page groups: tests/<group>/*.html, references in tests/reference/<group>/<name>/.
///   widths: viewport widths captured;
///   png: full screenshots (for visual inspection);
///   notext: screenshots with text made invisible, compared pixel by pixel
///           by the reference tests (painting of boxes, borders, images...).
export const GROUP_CONFIG = {
  pages: { widths: DEFAULT_WIDTHS, png: true, notext: true },
  elements: { widths: DEFAULT_WIDTHS, png: false, notext: false },
  css: { widths: [320, 800], png: false, notext: true },
  "css-features": { widths: [320, 800], png: false, notext: true },
};
export const GROUPS = Object.keys(GROUP_CONFIG);

/// The reference directory of a test page.
export function refDirFor(page) {
  return join(root, "tests", "reference", groupOf(page), basename(page, ".html"));
}

export function groupOf(page) {
  return basename(dirname(resolve(page)));
}

// Hides all text (glyphs, decorations, markers, carets) for the pixel
// comparison screenshots; boxes keep their colors (currentColor is not
// changed).
const HIDE_TEXT_CSS = `* { -webkit-text-fill-color: transparent !important; text-shadow: none !important;
  text-decoration-color: transparent !important; caret-color: transparent !important;
  transition: none !important; }
::marker { color: transparent !important; }
/* No ::first-line / ::first-letter here: styling them creates boxes and changes layout. */`;

function hideText(css) {
  const s = document.createElement("style");
  s.id = "__hide_text";
  s.textContent = css;
  document.documentElement.appendChild(s);
}

/// Applies the dynamic states a page asks for: `data-hover`, `data-active`
/// and `data-focus` attributes on elements (the reference tests set the
/// same states on our side).
export async function applyStates(browser) {
  const pts = await browser.evaluate(() => {
    const center = (sel) => {
      const el = document.querySelector(sel);
      if (!el) return null;
      const r = el.getBoundingClientRect();
      return [r.x + r.width / 2, r.y + r.height / 2];
    };
    const f = document.querySelector("[data-focus]");
    if (f) f.focus();
    return { hover: center("[data-hover]"), active: center("[data-active]") };
  });
  if (pts.hover) await browser.send("Input.dispatchMouseEvent", { type: "mouseMoved", x: pts.hover[0], y: pts.hover[1] });
  if (pts.active) {
    await browser.send("Input.dispatchMouseEvent", { type: "mouseMoved", x: pts.active[0], y: pts.active[1] });
    await browser.send("Input.dispatchMouseEvent", { type: "mousePressed", x: pts.active[0], y: pts.active[1], button: "left", buttons: 1, clickCount: 1 });
  }
  return pts;
}

export async function capturePage(browser, page, widthsOverride) {
  const dir = refDirFor(page);
  const cfg = GROUP_CONFIG[groupOf(page)] ?? GROUP_CONFIG.elements;
  const widths = widthsOverride ?? cfg.widths;
  mkdirSync(dir, { recursive: true });
  for (const [i, w] of widths.entries()) {
    await browser.load(page, w, VIEWPORT_HEIGHT);
    const pts = await applyStates(browser);
    if (i === 0) {
      writeFileSync(join(dir, "dom.txt"), await browser.evaluate(extractDom));
      // URLs are resolved by the browser to absolute file: URLs; make them
      // relative to the page so references don't depend on the checkout path.
      const base = "file:///" + resolve(dirname(page)).replace(/\\/g, "/") + "/";
      const styles = await browser.evaluate(extractStyles, STYLE_PROPS);
      const up = "file:///" + resolve(dirname(page), "..").replace(/\\/g, "/") + "/";
      const json = JSON.stringify(styles).split(base).join("").split(up).join("../").replace(/\],\[/g, "],\n[");
      writeFileSync(join(dir, "styles.json"), json);
    }
    const geo = await browser.evaluate(extractGeometry);
    writeFileSync(join(dir, `w${w}.json`), JSON.stringify(geo));
    const height = Math.max(geo.size[1], VIEWPORT_HEIGHT);
    if (cfg.png) writeFileSync(join(dir, `w${w}.png`), await browser.screenshot(w, height));
    if (cfg.notext) {
      await browser.evaluate(hideText, HIDE_TEXT_CSS);
      writeFileSync(join(dir, `w${w}-notext.png`), await browser.screenshot(w, height));
    }
    if (pts.active) await browser.send("Input.dispatchMouseEvent", { type: "mouseReleased", x: pts.active[0], y: pts.active[1], button: "left", clickCount: 1 });
  }
  return dir;
}

/// All test pages, or those selected by `args`: a path to an .html file, a
/// group name ("pages", "elements", "css"), or a page name in any group.
export function listPages(args = []) {
  const all = GROUPS.flatMap((g) => {
    const dir = join(root, "tests", g);
    return existsSync(dir) ? readdirSync(dir).filter((f) => f.endsWith(".html")).sort().map((f) => join(dir, f)) : [];
  });
  if (args.length === 0) return all;
  return args.flatMap((a) => {
    if (a.endsWith(".html")) return [a];
    if (GROUPS.includes(a)) return all.filter((p) => basename(dirname(p)) === a);
    const found = all.filter((p) => basename(p, ".html") === a);
    if (found.length === 0) throw new Error(`no test page named ${a}`);
    return found;
  });
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  const args = process.argv.slice(2);
  let widths = null;
  const pages = [];
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--widths") widths = args[++i].split(",").map(Number);
    else pages.push(args[i]);
  }
  const browser = await Browser.launch();
  try {
    await browser.setup();
    for (const p of listPages(pages)) {
      const dir = await capturePage(browser, p, widths);
      console.log(`captured ${basename(p)} -> ${dir}`);
    }
  } finally {
    await browser.close();
  }
}
