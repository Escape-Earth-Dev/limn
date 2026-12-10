// Edge pipeline timings for a page (headless, from its own trace): load, a
// full restyle + relayout per frame, and single-element recolors.
// Usage: node tools/edgebench.mjs <page.html> [width]
import { Browser } from "./cdp.mjs";
import { resolve } from "node:path";

const file = process.argv[2];
const width = +(process.argv[3] ?? 1366);
const b = await Browser.launch();
await b.send("Page.enable");
await b.send("Runtime.enable");
await b.send("Emulation.setDeviceMetricsOverride", { width, height: 900, deviceScaleFactor: 1, mobile: false });

const events = [];
b.listeners.push((m) => { if (m.method === "Tracing.dataCollected") events.push(...m.params.value); });
async function trace(fn) {
  events.length = 0;
  await b.send("Tracing.start", {
    traceConfig: { includedCategories: ["devtools.timeline", "disabled-by-default-devtools.timeline", "blink", "cc", "loading"] },
    transferMode: "ReportEvents",
  });
  await fn();
  const done = b.waitFor("Tracing.tracingComplete");
  await b.send("Tracing.end");
  await done;
  return events.slice();
}
const ev = (expr) => b.send("Runtime.evaluate", { expression: expr, awaitPromise: true, returnByValue: true }).then((r) => r.result.value);
const frame = "new Promise(r => requestAnimationFrame(() => requestAnimationFrame(() => setTimeout(r, 0))))";

const STAGES = {
  parse: ["ParseHTML"],
  css: ["ParseAuthorStyleSheet"],
  style: ["UpdateLayoutTree", "RecalculateStyles"],
  layout: ["Layout"],
  paint: ["PrePaint", "Paint", "Layerize", "UpdateLayer", "PaintArtifactCompositor::Update", "Commit"],
  raster: ["RasterTask", "ImageDecodeTask"],
};
function sum(evs) {
  const out = {};
  for (const [k, names] of Object.entries(STAGES)) {
    let t = 0;
    for (const e of evs) if (names.includes(e.name) && e.ph === "X" && e.dur) t += e.dur;
    out[k] = t / 1000;
  }
  return out;
}
function fmt(o, n = 1) {
  let total = 0;
  const parts = Object.entries(o).map(([k, v]) => { total += v / n; return `${k} ${(v / n).toFixed(2)}`; });
  return parts.join(" | ") + ` | total ${total.toFixed(2)} ms`;
}

// 1. Cold load (best of 5).
let best;
for (let i = 0; i < 5; i++) {
  const evs = await trace(async () => {
    const loaded = b.waitFor("Page.loadEventFired");
    await b.send("Page.navigate", { url: "file:///" + resolve(file).replace(/\\/g, "/") });
    await loaded;
    await ev(frame);
  });
  const s = sum(evs);
  const tot = Object.values(s).reduce((a, c) => a + c, 0);
  if (!best || tot < best.tot) best = { s, tot };
}
console.log("load:            " + fmt(best.s));

// 2. Full restyle + relayout + repaint (html display toggle), per frame.
const N = 30;
let evs = await trace(async () => {
  for (let i = 0; i < N; i++) {
    await ev(`document.documentElement.style.display='none'; void document.body.offsetHeight; document.documentElement.style.display=''; ${frame}`);
  }
});
console.log("full update:     " + fmt(sum(evs), N));

// 3. Recolor each element in turn (like our attrs test), per frame.
const count = await ev(`(window.__els = Array.from(document.body.querySelectorAll('*'))).length`);
evs = await trace(async () => {
  for (let i = 0; i < count; i++) {
    await ev(`(()=>{const e=window.__els[${i}]; e.style.color = e.style.color ? '' : 'rgb(255,0,0)';})(), ${frame}`);
  }
});
console.log(`recolor element: ${fmt(sum(evs), count)}  (${count} elements)`);

// 4. Same, style+layout only (forced synchronously, timed in page).
const ms = await ev(`(()=>{const els=window.__els; const t=performance.now(); for (const e of els){ e.style.color='rgb(0,0,255)'; void document.body.offsetHeight; } return (performance.now()-t)/els.length;})()`);
console.log(`recolor style+layout only (in-page timer): ${ms.toFixed(3)} ms`);
const ms2 = await ev(`(()=>{const t=performance.now(); for (let i=0;i<${N};i++){ document.documentElement.style.display='none'; void document.body.offsetHeight; document.documentElement.style.display=''; void document.body.offsetHeight; } return (performance.now()-t)/${N};})()`);
console.log(`full restyle+layout only (in-page timer): ${ms2.toFixed(3)} ms`);
await b.close();
