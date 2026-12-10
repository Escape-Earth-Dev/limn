// Edge's numbers for a page in one browser session, as JSON (for
// tools/vsedge.mjs): load stages from its trace (best of 5 loads), the
// memory of the page's renderer process, and the style + layout time of
// DOM mutations (like tools/edgemutate.mjs and `limn mutbench`).
// Usage: node tools/edgeprofile.mjs <page.html> [width] [mutation width]
import { Browser } from "./cdp.mjs";
import { resolve } from "node:path";
import { execFileSync } from "node:child_process";
import { setTimeout as sleep } from "node:timers/promises";

const file = process.argv[2];
const width = +(process.argv[3] ?? 1366);
const mutWidth = +(process.argv[4] ?? 800);
const url = "file:///" + resolve(file).replace(/\\/g, "/");

// Renderer processes under the browser: pid -> { pws, commit, peak } (bytes).
function renderers(root) {
  const ps = `
$procs = Get-CimInstance Win32_Process | Select-Object ProcessId, ParentProcessId, PrivatePageCount, PeakPageFileUsage, CommandLine
$perf = Get-CimInstance Win32_PerfRawData_PerfProc_Process | Select-Object IDProcess, WorkingSetPrivate
@{ procs = $procs; perf = $perf } | ConvertTo-Json -Depth 3 -Compress`;
  const out = JSON.parse(execFileSync("powershell", ["-NoProfile", "-Command", ps], { encoding: "utf8", maxBuffer: 1 << 26 }));
  const pws = new Map(out.perf.map((p) => [p.IDProcess, +p.WorkingSetPrivate]));
  const kids = new Map();
  for (const p of out.procs) {
    if (!kids.has(p.ParentProcessId)) kids.set(p.ParentProcessId, []);
    kids.get(p.ParentProcessId).push(p);
  }
  const res = new Map();
  const visit = (pid) => {
    for (const p of kids.get(pid) ?? []) {
      if (/--type=renderer/.test(p.CommandLine ?? "")) res.set(p.ProcessId, { pws: pws.get(p.ProcessId) ?? 0, commit: +p.PrivatePageCount, peak: +p.PeakPageFileUsage * 1024 });
      visit(p.ProcessId);
    }
  };
  visit(root);
  return res;
}

const STAGES = {
  parse: ["ParseHTML"],
  css: ["ParseAuthorStyleSheet"],
  style: ["UpdateLayoutTree", "RecalculateStyles"],
  layout: ["Layout"],
  paint: ["PrePaint", "Paint", "Layerize", "UpdateLayer", "PaintArtifactCompositor::Update", "Commit"],
};

const b = await Browser.launch();
await b.send("Page.enable");
await b.send("Runtime.enable");
const ev = (expr) => b.send("Runtime.evaluate", { expression: expr, awaitPromise: true, returnByValue: true }).then((r) => r.result.value);
const frame = "new Promise(r => requestAnimationFrame(() => requestAnimationFrame(() => setTimeout(r, 0))))";
const events = [];
b.listeners.push((m) => { if (m.method === "Tracing.dataCollected") events.push(...m.params.value); });

await sleep(1500);
const before = renderers(b.proc.pid);

// 1. One plain load, and the memory of the page's renderer.
await b.send("Emulation.setDeviceMetricsOverride", { width, height: 900, deviceScaleFactor: 1, mobile: false });
{
  const loaded = b.waitFor("Page.loadEventFired");
  await b.send("Page.navigate", { url });
  await loaded;
  await ev(frame);
}
// (A new process, else the one that grew most.)
await sleep(1500);
await b.send("HeapProfiler.collectGarbage").catch(() => {});
await sleep(500);
const after = renderers(b.proc.pid);
let pick = null;
for (const [pid, m] of after) {
  const old = before.get(pid);
  const grow = old ? m.pws - old.pws : Infinity;
  if (!pick || grow > pick.grow || (grow === pick.grow && m.pws > pick.m.pws)) pick = { pid, m, grow };
}
// Which renderer holds the page is made certain by allocating 64 MB in it and
// seeing which one grows (Opera GX starts extension and spare renderers as a
// page loads, which the guess above can pick); the numbers are from before.
await ev("window.__probe = new Uint8Array(64 << 20).fill(1), 1");
await sleep(500);
const probed = renderers(b.proc.pid);
await ev("window.__probe = null, 1");
let jump = null;
for (const [pid, m] of probed) {
  const grow = m.pws - (after.get(pid)?.pws ?? 0);
  if (after.has(pid) && grow > 48 << 20 && (!jump || grow > jump.grow)) jump = { pid, grow };
}
if (jump) pick = { pid: jump.pid, m: after.get(jump.pid) };
else process.stderr.write("page renderer not found by the probe; guessed\n");
const mem = pick ? { pid: pick.pid, pws: pick.m.pws / 1048576, commit: pick.m.commit / 1048576, peak: pick.m.peak / 1048576 } : null;

// 2. Loads (best of 5 by style + layout).
let load = null;
for (let i = 0; i < 5; i++) {
  events.length = 0;
  await b.send("Tracing.start", { traceConfig: { includedCategories: ["devtools.timeline", "disabled-by-default-devtools.timeline", "blink", "loading"] }, transferMode: "ReportEvents" });
  const loaded = b.waitFor("Page.loadEventFired");
  await b.send("Page.navigate", { url });
  await loaded;
  await ev(frame);
  const done = b.waitFor("Tracing.tracingComplete");
  await b.send("Tracing.end");
  await done;
  const s = {};
  for (const [k, names] of Object.entries(STAGES)) {
    let t = 0;
    for (const e of events) if (names.includes(e.name) && e.ph === "X" && e.dur) t += e.dur;
    s[k] = t / 1000;
  }
  if (!load || s.style + s.layout < load.style + load.layout) load = s;
}

// 3. Mutations at the mutation width (median of 5 runs, per mutation).
await b.send("Emulation.setDeviceMetricsOverride", { width: mutWidth, height: 900, deviceScaleFactor: 1, mobile: false });
await ev(frame);
const runs = [];
for (let run = 0; run < 5; run++) {
  runs.push(await ev(`(() => {
    const all = Array.from(document.body.querySelectorAll('*'));
    const step = Math.max(1, Math.floor(all.length / 60));
    const els = all.filter((_, i) => i % step === 0).slice(0, 60);
    void document.body.offsetHeight;
    const out = {};
    const time = (name, fn) => { const t0 = performance.now(); const n = fn(); out[name] = (performance.now() - t0) / Math.max(n, 1); };
    time('remove', () => {
      let n = 0;
      for (const e of els) {
        const p = e.parentNode, next = e.nextSibling;
        p.removeChild(e); void document.body.offsetHeight;
        p.insertBefore(e, next); void document.body.offsetHeight;
        n += 2;
      }
      return n;
    });
    time('text', () => {
      let n = 0;
      for (const e of els) {
        let t = e.firstChild;
        while (t && t.nodeType !== 3) t = t.nextSibling;
        if (!t) continue;
        const old = t.data;
        t.data = old + ' changed'; void document.body.offsetHeight;
        t.data = old; void document.body.offsetHeight;
        n += 2;
      }
      return n;
    });
    return out;
  })()`));
}
const med = (k) => runs.map((r) => r[k]).sort((a, c) => a - c)[2];
const best = (k) => Math.min(...runs.map((r) => r[k]));
console.log(JSON.stringify({ load, mem, mut: { text: med("text"), remove: med("remove"), text_best: best("text"), remove_best: best("remove") } }));
await b.close();
