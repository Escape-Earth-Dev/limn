// Builds a visual comparison gallery: for each test page and width, the
// browser's full screenshot (text included), our rendering and a diff image,
// with an index page to browse them.
//
//   node tools/gallery.mjs [page|group ...] [--recapture] [--widths 320,800]
//
// Output: tests/out/gallery/index.html (open it in a browser) and
//   tests/out/gallery/<group>/<page>/w<W>-{browser,ours,diff}.png
//
// The "pages" group reuses the full screenshots in tests/reference; other
// groups are captured here with headless Edge (cached; --recapture refreshes
// them). Our renderings come from zig-out/bin/limn.exe (run `zig build`
// first).

import { existsSync, mkdirSync, writeFileSync, statSync, readFileSync } from "node:fs";
import { basename, join, dirname, relative } from "node:path";
import { fileURLToPath } from "node:url";
import { execFile } from "node:child_process";
import { cpus } from "node:os";
import { Browser } from "./cdp.mjs";
import { listPages, groupOf, refDirFor, applyStates, extractGeometry, GROUP_CONFIG, VIEWPORT_HEIGHT } from "./capture.mjs";
import { readPng, writePng } from "./png.mjs";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const outRoot = join(root, "tests", "out", "gallery");
const exe = join(root, "zig-out", "bin", process.platform === "win32" ? "limn.exe" : "limn");

const args = process.argv.slice(2);
let recapture = false;
let widthsArg = null;
const sel = [];
for (let i = 0; i < args.length; i++) {
  if (args[i] === "--recapture") recapture = true;
  else if (args[i] === "--widths") widthsArg = args[++i].split(",").map(Number);
  else sel.push(args[i]);
}
if (!existsSync(exe)) {
  console.error(`missing ${exe}: run \`zig build\` first`);
  process.exit(1);
}

const pages = listPages(sel);
const widthsFor = (page) => {
  if (widthsArg) return widthsArg;
  const g = groupOf(page);
  // Pages have full references at every width; the rest use two widths.
  return g === "pages" ? GROUP_CONFIG.pages.widths : [320, 800];
};
const dirFor = (page) => join(outRoot, groupOf(page), basename(page, ".html"));
const newer = (a, b) => existsSync(a) && (!existsSync(b) || statSync(a).mtimeMs >= statSync(b).mtimeMs);

// --- Browser screenshots.
let browser = null;
try {
  for (const page of pages) {
    const dir = dirFor(page);
    mkdirSync(dir, { recursive: true });
    for (const w of widthsFor(page)) {
      const shot = join(dir, `w${w}-browser.png`);
      const ref = join(refDirFor(page), `w${w}.png`);
      if (groupOf(page) === "pages" && existsSync(ref)) {
        writeFileSync(shot, readFileSync(ref));
        continue;
      }
      if (!recapture && newer(shot, page)) continue;
      if (!browser) {
        browser = await Browser.launch();
        await browser.setup();
      }
      await browser.load(page, w, VIEWPORT_HEIGHT);
      const pts = await applyStates(browser);
      const geo = await browser.evaluate(extractGeometry);
      writeFileSync(shot, await browser.screenshot(w, Math.max(geo.size[1], VIEWPORT_HEIGHT)));
      if (pts.active) await browser.send("Input.dispatchMouseEvent", { type: "mouseReleased", x: pts.active[0], y: pts.active[1], button: "left", clickCount: 1 });
    }
    process.stdout.write(`\rbrowser: ${basename(page)}`.padEnd(60));
  }
} finally {
  if (browser) await browser.close();
}
process.stdout.write("\n");

// --- Our renderings and diffs (in parallel).
const run = (file, w, out) => new Promise((res) => {
  execFile(exe, ["render", file, "--width", String(w), "--height", String(VIEWPORT_HEIGHT), "-o", out], { cwd: root, maxBuffer: 1 << 26 }, (err, _o, stderr) => res(err ? (stderr || String(err)).trim().split("\n").pop() : null));
});

/// Diff image: matching pixels as a faded copy of the browser's, differing
/// ones in red (stronger for bigger differences). Returns the image and the
/// percentage of clearly differing pixels.
function diff(a, b) {
  const w = Math.max(a.width, b.width), h = Math.max(a.height, b.height);
  const out = { width: w, height: h, data: Buffer.alloc(w * h * 4, 255) };
  let bad = 0;
  const px = (img, x, y) => (x < img.width && y < img.height) ? (y * img.width + x) * 4 : -1;
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    const i = px(a, x, y), j = px(b, x, y), o = (y * w + x) * 4;
    const pa = i < 0 ? [255, 255, 255] : [a.data[i], a.data[i + 1], a.data[i + 2]];
    const pb = j < 0 ? [255, 255, 255] : [b.data[j], b.data[j + 1], b.data[j + 2]];
    const d = (i < 0) !== (j < 0) ? 255 : Math.max(Math.abs(pa[0] - pb[0]), Math.abs(pa[1] - pb[1]), Math.abs(pa[2] - pb[2]));
    if (d > 32) bad++;
    if (d < 8) {
      const g = (pa[0] * 0.3 + pa[1] * 0.59 + pa[2] * 0.11) * 0.25 + 255 * 0.75;
      out.data[o] = out.data[o + 1] = out.data[o + 2] = g;
    } else {
      const k = Math.min(1, d / 96);
      out.data[o] = 255;
      out.data[o + 1] = out.data[o + 2] = Math.round(200 * (1 - k));
    }
    out.data[o + 3] = 255;
  }
  return { img: out, pct: (bad * 100) / (w * h) };
}

const jobs = pages.flatMap((page) => widthsFor(page).map((w) => ({ page, w })));
const results = [];
let next = 0, done = 0;
async function worker() {
  while (next < jobs.length) {
    const { page, w } = jobs[next++];
    const dir = dirFor(page);
    const shot = join(dir, `w${w}-browser.png`);
    const ours = join(dir, `w${w}-ours.png`);
    const r = { group: groupOf(page), name: basename(page, ".html"), w, dir: relative(outRoot, dir).replace(/\\/g, "/") };
    if (!existsSync(shot)) r.error = "no browser screenshot";
    else {
      const err = await run(page, w, ours);
      if (err) r.error = err;
      else {
        const d = diff(readPng(shot), readPng(ours));
        writePng(join(dir, `w${w}-diff.png`), d.img);
        r.pct = Math.round(d.pct * 100) / 100;
      }
    }
    results.push(r);
    process.stdout.write(`\rrendered ${++done}/${jobs.length}`);
  }
}
await Promise.all(Array.from({ length: Math.max(1, cpus().length - 1) }, worker));
process.stdout.write("\n");

// --- Index page. Merges with entries from earlier runs on other pages.
const dataPath = join(outRoot, "results.json");
let all = existsSync(dataPath) ? JSON.parse(readFileSync(dataPath, "utf8")) : [];
const key = (r) => `${r.group}/${r.name}/${r.w}`;
const fresh = new Set(results.map(key));
all = all.filter((r) => !fresh.has(key(r))).concat(results);
all.sort((a, b) => a.group.localeCompare(b.group) || a.name.localeCompare(b.name) || a.w - b.w);
writeFileSync(dataPath, JSON.stringify(all));

const known = readFileSync(join(root, "tests", "reference", "known-failures.txt"), "utf8");
writeFileSync(join(outRoot, "index.html"), indexHtml(all, known));
console.log(`gallery: ${join(outRoot, "index.html")}`);

function indexHtml(data, knownText) {
  return `<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Render Comparisons</title>
<style>
:root { --bg: #f6f7f9; --card: #fff; --fg: #1d2330; --muted: #667085; --line: #e3e6ec; --bad: #c92a2a; --ok: #2b8a3e; --warn: #b7791f; }
@media (prefers-color-scheme: dark) { :root { --bg: #14171c; --card: #1d2128; --fg: #e6e9ef; --muted: #98a2b3; --line: #2c323c; --bad: #ff6b6b; --ok: #69db7c; --warn: #fcc419; } }
* { box-sizing: border-box; }
body { margin: 0; background: var(--bg); color: var(--fg); font: 14px/1.4 system-ui, sans-serif; }
header { position: sticky; top: 0; z-index: 1; background: var(--card); border-bottom: 1px solid var(--line); padding: 12px 16px; display: flex; flex-wrap: wrap; gap: 10px; align-items: center; }
header h1 { font-size: 17px; margin: 0 12px 0 0; }
input, select { font: inherit; padding: 4px 8px; border: 1px solid var(--line); border-radius: 6px; background: var(--bg); color: var(--fg); }
.summary { color: var(--muted); margin-left: auto; }
main { padding: 16px; }
.card { background: var(--card); border: 1px solid var(--line); border-radius: 8px; margin-bottom: 16px; overflow: hidden; }
.card h2 { margin: 0; padding: 8px 12px; font-size: 14px; display: flex; gap: 10px; align-items: baseline; border-bottom: 1px solid var(--line); }
.card h2 .g { color: var(--muted); font-weight: normal; }
.pct { margin-left: auto; font-variant-numeric: tabular-nums; }
.pct.ok { color: var(--ok); } .pct.warn { color: var(--warn); } .pct.bad { color: var(--bad); }
.tag { font-size: 11px; padding: 1px 6px; border-radius: 9px; border: 1px solid var(--line); color: var(--muted); font-weight: normal; }
.cols { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: 8px; padding: 8px; }
.cols figure { margin: 0; min-width: 0; }
.cols figcaption { font-size: 12px; color: var(--muted); margin-bottom: 4px; }
.cols .frame { max-height: 70vh; overflow: auto; border: 1px solid var(--line); background: #fff; }
.cols img { display: block; width: 100%; height: auto; }
.cols.actual img { width: auto; max-width: none; }
.err { padding: 8px 12px; color: var(--bad); }
@media (max-width: 700px) { .cols { grid-template-columns: 1fr; } }
</style></head><body>
<header>
  <h1>Browser vs ours</h1>
  <input id="q" type="search" placeholder="Filter pages…">
  <select id="group"><option value="">All groups</option></select>
  <select id="width"></select>
  <select id="sort"><option value="name">Sort by name</option><option value="diff">Most different first</option></select>
  <label><input id="actual" type="checkbox"> Actual size</label>
  <span class="summary" id="summary"></span>
</header>
<main id="list"></main>
<script>
const DATA = ${JSON.stringify(data)};
const KNOWN = ${JSON.stringify(knownText.split(/\r?\n/).map((l) => l.replace(/#.*/, "").trim()).filter(Boolean))};
const $ = (id) => document.getElementById(id);
const groups = [...new Set(DATA.map((r) => r.group))];
groups.forEach((g) => $("group").add(new Option(g, g)));
const widths = [...new Set(DATA.map((r) => r.w))].sort((a, b) => a - b);
widths.forEach((w) => $("width").add(new Option(w + "px wide", w)));
$("width").value = widths.includes(800) ? 800 : widths[0];
const known = (r) => KNOWN.some((k) => k === r.group + "/" + r.name || k === r.group + "/" + r.name + " pixels");
function render() {
  const q = $("q").value.toLowerCase(), g = $("group").value, w = +$("width").value;
  let rows = DATA.filter((r) => r.w === w && (!g || r.group === g) && (!q || (r.group + "/" + r.name).toLowerCase().includes(q)));
  if ($("sort").value === "diff") rows.sort((a, b) => (b.pct ?? 101) - (a.pct ?? 101));
  $("summary").textContent = rows.length + " page(s)";
  const cls = $("actual").checked ? "cols actual" : "cols";
  $("list").innerHTML = rows.map((r) => {
    const p = r.pct == null ? "" : '<span class="pct ' + (r.pct < 1 ? "ok" : r.pct < 5 ? "warn" : "bad") + '" title="pixels differing by more than 32/255, text included">' + r.pct.toFixed(2) + '% differ</span>';
    const tag = known(r) ? '<span class="tag">known failure</span>' : "";
    const body = r.error ? '<div class="err">' + r.error.replace(/</g, "&lt;") + "</div>" :
      '<div class="' + cls + '">' + [["browser", "Browser (Edge)"], ["ours", "Ours"], ["diff", "Difference"]].map(([k, label]) =>
        '<figure><figcaption>' + label + '</figcaption><div class="frame"><a href="' + r.dir + "/w" + r.w + "-" + k + '.png" target="_blank"><img loading="lazy" src="' + r.dir + "/w" + r.w + "-" + k + '.png" alt="' + label + '"></a></div></figure>').join("") + "</div>";
    return '<section class="card"><h2><span class="g">' + r.group + '/</span>' + r.name + tag + p + "</h2>" + body + "</section>";
  }).join("");
}
["q", "group", "width", "sort", "actual"].forEach((id) => $(id).addEventListener("input", render));
render();
</script></body></html>`;
}
