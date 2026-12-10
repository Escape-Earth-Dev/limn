// Paint and raster times of a page in headless Edge (or the Chromium browser in
// BROWSER), from its own trace, as JSON (for tools/vspaint.mjs).
// Usage: node tools/browserpaint.mjs <page.html> [width] [loads]
//
// Two viewports are measured, `loads` traced loads each (best and median):
//   full:  the viewport is as tall as the document (up to 24 000 px), so every
//          tile of the page is in view and rasterized: compare with `limn bench`
//          (the whole page).
//   frame: 1366x900, as `limn bench --frame`; the browser also rasterizes tiles
//          around the viewport ahead of scrolling, which is included.
// What the numbers are:
//   paint       "Paint" events: the main thread recording the display items
//               (compare with our display list build).
//   pipeline    PrePaint + Paint + Layerize + UpdateLayer + Commit (what
//               tools/edgeprofile.mjs calls paint).
//   raster_cpu  the sum of the "RasterTask" events: thread time of the raster
//               workers playing display items into tiles. The browser runs with
//               --disable-gpu (tools/cdp.mjs), so this is Skia's CPU rasterizer
//               in the renderer process, like our software rasterizer (with GPU
//               raster most of it would be in the GPU process and not show here).
//   raster_wall the time during which at least one RasterTask was running.
//   decode      "ImageDecodeTask" events (ours decodes inside raster).
// `window` ([outerWidth, outerHeight]) is the browser window during the
// measurement: a browser that rasterizes its window rather than the emulated
// viewport (Opera GX) is only comparable when the window covers the viewport.
// Not included: the display compositor drawing the tiles to the screen (viz),
// tiles the browser finds to be one solid color (not rasterized at all), and
// anything in other processes.
import { Browser } from "./cdp.mjs";
import { resolve } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

const file = process.argv[2];
const width = +(process.argv[3] ?? 1366);
const loads = +(process.argv[4] ?? 7);
const url = "file:///" + resolve(file).replace(/\\/g, "/");

const b = await Browser.launch();
await b.send("Page.enable");
await b.send("Runtime.enable");
const ev = (expr) => b.send("Runtime.evaluate", { expression: expr, awaitPromise: true, returnByValue: true }).then((r) => r.result.value);
const frame = "new Promise(r => requestAnimationFrame(() => requestAnimationFrame(() => setTimeout(r, 0))))";
const events = [];
b.listeners.push((m) => { if (m.method === "Tracing.dataCollected") events.push(...m.params.value); });
const version = (await b.send("Browser.getVersion")).product;
// Whether tiles are rasterized on the CPU (what raster_cpu assumes): the
// browser's GPU feature status, asked on its browser-level endpoint.
const gpu = await (async () => {
  try {
    const info = await (await fetch(`http://127.0.0.1:${b.port}/json/version`)).json();
    const ws = new WebSocket(info.webSocketDebuggerUrl);
    await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
    const reply = new Promise((res) => { ws.onmessage = (m) => res(JSON.parse(m.data)); });
    ws.send(JSON.stringify({ id: 1, method: "SystemInfo.getInfo" }));
    const r = await reply;
    ws.close();
    const fs = r.result?.gpu?.featureStatus ?? {};
    return { rasterization: fs.rasterization ?? null, gpu_compositing: fs.gpu_compositing ?? null };
  } catch {
    return null;
  }
})();

const navigate = async () => {
  const loaded = b.waitFor("Page.loadEventFired");
  await b.send("Page.navigate", { url });
  await loaded;
  await ev(frame);
};
await b.send("Emulation.setDeviceMetricsOverride", { width, height: 900, deviceScaleFactor: 1, mobile: false });
await navigate();
const docHeight = await ev("Math.ceil(document.documentElement.getBoundingClientRect().height)");

const sumOf = (names) => { let t = 0; for (const e of events) if (names.includes(e.name) && e.ph === "X" && e.dur) t += e.dur; return t / 1000; };
const unionOf = (name) => {
  const iv = events.filter((e) => e.name === name && e.ph === "X" && e.dur).map((e) => [e.ts, e.ts + e.dur]).sort((a, c) => a[0] - c[0]);
  let t = 0, end = -Infinity;
  for (const [s, e] of iv) { if (s > end) { t += e - s; end = e; } else if (e > end) { t += e - end; end = e; } }
  return t / 1000;
};
// The browser's window is made as large as the viewport too: Opera GX
// rasterizes what its window shows (660x310 when headless), whatever the
// emulated viewport is. `window` in the result is what it became.
const setWindow = async (w, h) => {
  try {
    const { windowId } = await b.send("Browser.getWindowForTarget");
    await b.send("Browser.setWindowBounds", { windowId, bounds: { windowState: "normal" } });
    await b.send("Browser.setWindowBounds", { windowId, bounds: { left: 0, top: 0, width: w, height: h } });
  } catch {}
};
async function measure(height) {
  await setWindow(width, height);
  await b.send("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 1, mobile: false });
  await navigate();
  const win = JSON.parse(await ev("JSON.stringify([outerWidth, outerHeight])"));
  const runs = [];
  for (let i = 0; i < loads; i++) {
    events.length = 0;
    await b.send("Tracing.start", { traceConfig: { includedCategories: ["devtools.timeline", "disabled-by-default-devtools.timeline", "blink", "cc", "loading"] }, transferMode: "ReportEvents" });
    await navigate();
    // (Raster workers finish after the load event.)
    await sleep(400);
    await ev(frame);
    const done = b.waitFor("Tracing.tracingComplete");
    await b.send("Tracing.end");
    await done;
    runs.push({
      paint: sumOf(["Paint"]),
      pipeline: sumOf(["PrePaint", "Paint", "Layerize", "UpdateLayer", "PaintArtifactCompositor::Update", "Commit"]),
      raster_cpu: sumOf(["RasterTask"]),
      raster_wall: unionOf("RasterTask"),
      raster_tasks: events.filter((e) => e.name === "RasterTask" && e.ph === "X").length,
      decode: sumOf(["ImageDecodeTask"]),
    });
  }
  const out = { height, window: win, runs, best: {}, median: {} };
  for (const k of Object.keys(runs[0])) {
    const v = runs.map((r) => r[k]).sort((a, c) => a - c);
    out.best[k] = v[0];
    out.median[k] = v[Math.floor((v.length - 1) / 2)];
  }
  return out;
}
const fullHeight = Math.min(Math.max(docHeight, 900), 24000);
const full = await measure(fullHeight);
const frameRes = await measure(900);
console.log(JSON.stringify({ version, gpu, width, docHeight, full, frame: frameRes }));
await b.close();
