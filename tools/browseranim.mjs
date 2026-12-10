// A Chromium browser's time per animation frame on a page (what `limn
// animbench` measures for Limn): N frames pass with the page's animations
// running, and the trace's main-thread work of each frame is summed:
// animation updates, style, layout, pre-paint, paint and layerization
// (top-level events only). Transform and opacity animations run on the
// browser's compositor thread, and rasterizing happens on other threads or
// in the GPU process: --all-threads adds the time every thread of the
// renderer and GPU processes spent running tasks, per frame.
// Usage: node tools/browseranim.mjs <page.html> [--only ID] [--frames N]
//          [--toggle ID] [--all-threads] [--width W] [--height H]
//   --only ID    everything in <body> but that element is removed first
//   --toggle ID  the class "on" of that element (default: transitions) is
//                set or removed every 30 frames (starts its transitions)
// The browser: the BROWSER environment variable (default: Edge), headless.
// Prints JSON: { only, n, median, best, mean, style, layout, paint, anim, ... }.
import { Browser } from "./cdp.mjs";
import { resolve } from "node:path";

const args = process.argv.slice(2);
const file = args[0];
const opt = (name, def) => { const i = args.indexOf(name); return i >= 0 && i + 1 < args.length ? args[i + 1] : def; };
const only = opt("--only", null);
const frames = +opt("--frames", 240);
const toggle = opt("--toggle", "transitions");
const width = +opt("--width", 1366);
const height = +opt("--height", 900);
const allThreads = args.includes("--all-threads");

const b = await Browser.launch();
await b.send("Page.enable");
await b.send("Runtime.enable");
await b.send("Emulation.setFocusEmulationEnabled", { enabled: true });
await b.send("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 1, mobile: false });
const loaded = b.waitFor("Page.loadEventFired");
await b.send("Page.navigate", { url: "file:///" + resolve(file).split("\\").join("/") });
await loaded;
const ev = (expr) => b.send("Runtime.evaluate", { expression: expr, awaitPromise: true, returnByValue: true }).then((r) => r.result.value);
const frame = () => ev("new Promise(r => requestAnimationFrame(() => requestAnimationFrame(() => setTimeout(r, 0))))");
await frame();
if (only) {
  const ok = await ev(`(() => { const keep = document.getElementById(${JSON.stringify(only)}); if (!keep) return false; for (const n of Array.from(document.body.childNodes)) if (n !== keep) n.remove(); return true; })()`);
  if (!ok) { console.log(JSON.stringify({ only, error: "no such element" })); await b.close(); process.exit(1); }
  await frame();
}
const running = await ev("document.getAnimations().length");

const events = [];
b.listeners.push((m) => { if (m.method === "Tracing.dataCollected") events.push(...m.params.value); });
const cats = ["devtools.timeline", "disabled-by-default-devtools.timeline"];
if (allThreads) cats.push("toplevel");
await b.send("Tracing.start", { traceConfig: { includedCategories: cats }, transferMode: "ReportEvents" });
// The frames: one requestAnimationFrame callback each; the class toggles
// every 30 frames (in the callback: styled with that frame).
const fps = await ev(`new Promise((r) => {
  const el = document.getElementById(${JSON.stringify(toggle)});
  let n = 0, on = false;
  const t0 = performance.now();
  const f = () => {
    if (n >= ${frames}) return r(1000 * n / (performance.now() - t0));
    if (el && n % 30 === 0) { on = !on; el.className = on ? "on" : ""; }
    n++;
    requestAnimationFrame(f);
  };
  requestAnimationFrame(f);
})`);
const done = b.waitFor("Tracing.tracingComplete");
await b.send("Tracing.end");
await done;
await b.close();

// The renderer's main thread.
const main = events.find((e) => e.name === "thread_name" && e.args?.name === "CrRendererMain");
const onMain = (e) => main && e.pid === main.pid && e.tid === main.tid;
const GROUP = {
  Animation: "anim", UpdateAnimations: "anim",
  UpdateLayoutTree: "style", RecalculateStyles: "style",
  Layout: "layout",
  PrePaint: "paint", Paint: "paint", Layerize: "paint", UpdateLayer: "paint", "PaintArtifactCompositor::Update": "paint", UpdateLayerTree: "paint",
  HitTest: "other", EventDispatch: "other", ScrollLayer: "other", "IntersectionObserverController::computeIntersections": "other",
};
const work = events.filter((e) => onMain(e) && e.ph === "X" && GROUP[e.name]).sort((a, c) => a.ts - c.ts);
// (Top-level only: events inside another counted one are part of it.)
const top = [];
for (const e of work) {
  const last = top[top.length - 1];
  if (last && e.ts < last.ts + last.dur) continue;
  top.push(e);
}
if (process.env.LIMN_DUMP) {
  const c = {};
  const names = new Map();
  for (const e of events) if (e.name === "thread_name") names.set(e.pid + ":" + e.tid, e.args?.name);
  for (const e of events) if (e.ph === "X") { const k = names.get(e.pid + ":" + e.tid) + " " + e.name; c[k] = (c[k] || 0) + e.dur / 1000; }
  console.error(JSON.stringify(Object.fromEntries(Object.entries(c).sort((x, y) => y[1] - x[1]).slice(0, 60).map(([k, v]) => [k, +v.toFixed(2)])), null, 1));
}
// (Each main-thread frame begins an AnimationFrame.)
const anchors = events.filter((e) => onMain(e) && e.name === "AnimationFrame" && e.ph === "b").sort((a, c) => a.ts - c.ts);
const actions = [];
const parts = { anim: 0, style: 0, layout: 0, paint: 0, other: 0 };
for (let i = 0; i < anchors.length; i++) {
  const from = anchors[i].ts;
  const to = i + 1 < anchors.length ? anchors[i + 1].ts : Infinity;
  let sum = 0;
  for (const e of top) if (e.ts >= from && e.ts < to) { sum += e.dur; parts[GROUP[e.name]] += e.dur / 1000; }
  actions.push(sum / 1000);
}
// (The frames of the measurement: the last `frames` anchors.)
const used = actions.slice(-frames);
const sorted = [...used].sort((a, c) => a - c);
const n = Math.max(1, anchors.length);
const out = {
  only: only ?? "all", animations: running, n: used.length, fps: +fps.toFixed(1),
  median: sorted[Math.floor(sorted.length / 2)] ?? null, best: sorted[0] ?? null, p90: sorted[Math.floor(sorted.length * 0.9)] ?? null,
  mean: used.reduce((a, c) => a + c, 0) / Math.max(1, used.length),
  anim: parts.anim / n, style: parts.style / n, layout: parts.layout / n, paint: parts.paint / n,
};
if (allThreads) {
  // Time running tasks, per thread kind of the renderer and GPU processes,
  // between the first and the last frame (per frame).
  const names = new Map();
  const procs = new Map();
  for (const e of events) {
    if (e.name === "thread_name") names.set(e.pid + ":" + e.tid, e.args?.name);
    if (e.name === "process_name") procs.set(e.pid, e.args?.name);
  }
  const t0 = anchors[0]?.ts ?? 0;
  const t1 = anchors[anchors.length - 1]?.ts ?? 0;
  const tasks = events.filter((e) => e.ph === "X" && (e.name === "ThreadControllerImpl::RunTask" || e.name === "ThreadPool_RunTask" || e.name === "SimpleWatcher::OnHandleReady" || e.name === "MessagePumpForIO::ProcessInternalIOEvent") && e.ts >= t0 && e.ts < t1);
  // (Top-level per thread.)
  const byThread = new Map();
  for (const e of tasks) {
    const k = e.pid + ":" + e.tid;
    if (!byThread.has(k)) byThread.set(k, []);
    byThread.get(k).push(e);
  }
  const per = {};
  for (const [k, list] of byThread) {
    list.sort((a, c) => a.ts - c.ts);
    let end = -Infinity, sum = 0;
    for (const e of list) {
      if (e.ts < end) continue;
      sum += e.dur;
      end = e.ts + e.dur;
    }
    const pid = +k.split(":")[0];
    const proc = procs.get(pid) ?? "?";
    const page = main && pid === main.pid;
    if (!(page || proc === "GPU Process")) continue;
    let name = (names.get(k) ?? "?").replace(/\d+$/, "").replace(/\/\d+$/, "");
    if (/ThreadPool|CompositorTileWorker/.test(name)) name = "workers";
    const key = (page ? "renderer " : "gpu ") + name;
    per[key] = (per[key] || 0) + sum / 1000 / Math.max(1, anchors.length - 1);
  }
  out.threads = Object.fromEntries(Object.entries(per).filter(([, v]) => v >= 0.001).map(([k, v]) => [k, +v.toFixed(4)]));
  out.all_threads = +Object.values(per).reduce((a, c) => a + c, 0).toFixed(4);
}
for (const k of ["median", "best", "p90", "mean", "anim", "style", "layout", "paint"]) if (typeof out[k] === "number") out[k] = +out[k].toFixed(4);
console.log(JSON.stringify(out));
