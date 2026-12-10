// Edge's memory for a page (headless, software raster): the browser's
// process tree at about:blank and with the page loaded, per process type.
// Usage: node tools/edgemem.mjs <page.html> [width] [height]
import { Browser } from "./cdp.mjs";
import { resolve } from "node:path";
import { execFileSync } from "node:child_process";
import { setTimeout as sleep } from "node:timers/promises";

const file = process.argv[2];
const width = +(process.argv[3] ?? 1366);
const height = +(process.argv[4] ?? 900);

// The process tree under `root`: { pid, type, ws, pws } (bytes; pws is the
// private working set, Task Manager's "Memory" column).
function tree(root) {
  const ps = `
$procs = Get-CimInstance Win32_Process | Select-Object ProcessId, ParentProcessId, WorkingSetSize, PrivatePageCount, PeakPageFileUsage, CommandLine
$perf = Get-CimInstance Win32_PerfRawData_PerfProc_Process | Select-Object IDProcess, WorkingSetPrivate
@{ procs = $procs; perf = $perf } | ConvertTo-Json -Depth 3 -Compress`;
  const out = JSON.parse(execFileSync("powershell", ["-NoProfile", "-Command", ps], { encoding: "utf8", maxBuffer: 1 << 26 }));
  const pws = new Map(out.perf.map((p) => [p.IDProcess, +p.WorkingSetPrivate]));
  const kids = new Map();
  for (const p of out.procs) {
    if (!kids.has(p.ParentProcessId)) kids.set(p.ParentProcessId, []);
    kids.get(p.ParentProcessId).push(p);
  }
  const res = [];
  const visit = (pid) => {
    for (const p of kids.get(pid) ?? []) {
      const m = /--type=([\w-]+)/.exec(p.CommandLine ?? "");
      const sub = /--utility-sub-type=([\w.]+)/.exec(p.CommandLine ?? "");
      res.push({ pid: p.ProcessId, type: m ? m[1] + (sub ? `(${sub[1].split(".").pop()})` : "") : "browser", ws: +p.WorkingSetSize, pws: pws.get(p.ProcessId) ?? 0, commit: +p.PrivatePageCount, peak: +p.PeakPageFileUsage * 1024 });
      visit(p.ProcessId);
    }
  };
  const self = out.procs.find((p) => p.ProcessId === root);
  if (self) res.push({ pid: root, type: "browser", ws: +self.WorkingSetSize, pws: pws.get(root) ?? 0 });
  visit(root);
  return res;
}

const mb = (b) => (b / 1048576).toFixed(1);
function report(label, procs) {
  let ws = 0, pws = 0;
  for (const p of procs) { ws += p.ws; pws += p.pws; }
  const byType = procs.map((p) => `${p.type} ${mb(p.pws)}`).join(", ");
  console.log(`${label}: total private working set ${mb(pws)} MB (working set ${mb(ws)} MB) — ${byType}`);
  return procs;
}

const b = await Browser.launch();
await b.send("Page.enable");
await b.send("Runtime.enable");
await b.send("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 1, mobile: false });
const ev = (expr) => b.send("Runtime.evaluate", { expression: expr, awaitPromise: true, returnByValue: true }).then((r) => r.result.value);
const frame = "new Promise(r => requestAnimationFrame(() => requestAnimationFrame(() => setTimeout(r, 0))))";

await sleep(2000);
const blank = report("about:blank", tree(b.proc.pid));

const loaded = b.waitFor("Page.loadEventFired");
await b.send("Page.navigate", { url: "file:///" + resolve(file).replace(/\\/g, "/") });
await loaded;
await ev(frame);
await sleep(2000);
await b.send("HeapProfiler.collectGarbage").catch(() => {});
await sleep(500);
const page = report("page loaded", tree(b.proc.pid));

const rendererOf = (procs) => procs.filter((p) => p.type === "renderer").reduce((a, p) => a + p.pws, 0);
const total = (procs) => procs.reduce((a, p) => a + p.pws, 0);
for (const p of page.filter((p) => p.type === "renderer")) console.log(`renderer ${p.pid}: private working set ${mb(p.pws)} MB, commit ${mb(p.commit)} MB, peak commit ${mb(p.peak)} MB`);
console.log(`page cost: renderer +${mb(rendererOf(page) - rendererOf(blank))} MB, all processes +${mb(total(page) - total(blank))} MB`);
const heap = await b.send("Runtime.getHeapUsage").catch(() => null);
if (heap) console.log(`JS heap used ${mb(heap.usedSize)} MB of ${mb(heap.totalSize)} MB`);
await b.close();
