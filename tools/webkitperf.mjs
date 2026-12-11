// WebKit's performance-test pages, made static for an engine without
// JavaScript: node tools/webkitperf.mjs <dir>
//
// Fetches pages from WebKit's PerformanceTests (at a fixed commit) into
// <dir>/raw and writes static versions to <dir>/pages: comments and
// scripts removed, and the test's #target shown (its runTest sets
// `display: block` and lays it out at a few widths). Parser/html5-full-render
// renders the HTML5 spec (resources/html5.html); the Layout pages are
// static content that the tests lay out again and again. WebKit's runner
// times those relayouts with JavaScript; we time loading the static page
// instead, in Limn and in Edge:
//
//   node tools/webkitperf.mjs <dir>
//   node tools/vsedge.mjs <out> 3 <dir>/pages/*.html
import { mkdirSync, writeFileSync, readFileSync, existsSync } from "node:fs";
import { join } from "node:path";

const commit = "d8ce05fab22e7bb2dc20246f27a90e54877e30ce";
const base = `https://raw.githubusercontent.com/WebKit/WebKit/${commit}/PerformanceTests`;
const files = [
  "Parser/resources/html5.html",
  "Layout/fixed-grid-lots-of-data.html",
  "Layout/fixed-grid-lots-of-stretched-data.html",
  "Layout/auto-grid-lots-of-data.html",
  "Layout/flexbox-lots-of-data.html",
  "Layout/chapter-reflow.html",
  "Layout/complex-columns.html",
  "Layout/JapaneseLineLayout.html",
  "Layout/LineLayoutJapanese.html",
  "Layout/chinese-line-breaking.html",
  "Layout/ArabicLineLayout.html",
  "Layout/fixed-pitch-arbitrary-break-long-text.html",
];

function makeStatic(html) {
  // (Comments first: the spec has `<script>` in them.)
  let s = html.replace(/<!--[\s\S]*?-->/g, "");
  s = s.replace(/<script\b[\s\S]*?<\/script>/gi, "");
  s = s.replace(/(id="target"[^>]*?style="[^"]*?)display:\s*none;?/i, "$1display: block;");
  return s;
}

const dir = process.argv[2];
if (!dir) {
  console.error("usage: node tools/webkitperf.mjs <dir>");
  process.exit(1);
}
mkdirSync(join(dir, "raw"), { recursive: true });
mkdirSync(join(dir, "pages"), { recursive: true });
for (const f of files) {
  const name = f.split("/").pop();
  const raw = join(dir, "raw", name);
  if (!existsSync(raw)) {
    const res = await fetch(`${base}/${f}`);
    if (!res.ok) throw new Error(`${f}: HTTP ${res.status}`);
    writeFileSync(raw, Buffer.from(await res.arrayBuffer()));
  }
  const out = makeStatic(readFileSync(raw, "utf8"));
  writeFileSync(join(dir, "pages", name), out);
  console.log(`${name}: ${out.length} bytes`);
}
