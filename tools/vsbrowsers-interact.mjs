// Interaction and application-update speed, Limn against several Chromium
// browsers: tools/vsedge-interact.mjs with a column per browser, Limn's
// stages, and the application-update plans (tools/appgrid-plans.mjs).
// For each page and scenario, each browser's main-thread time per action
// (tools/edgeinteract.mjs; the best median of `runs` runs, and the best
// action) and Limn's View.input() + View.frame() time per action (`limn
// interbench`, best of 5 passes per action) with its stages, on the same
// inputs: the first browser chooses the targets, the others and Limn replay
// them. Writes a Markdown table and JSON.
// Usage: node tools/vsbrowsers-interact.mjs <out prefix> <runs>
//          [--browser "Name=C:\path\browser.exe"]...   (default: Edge, cdp.mjs's)
//          [--scenarios hover,click,...] [--ops <plan.json>]... [--raster]
//          [--exe zig-out/bin/limn.exe] [--limn-only] [--plan-dir <dir>] <page.html>...
// --ops plans apply to the first page.
import { execFileSync } from "node:child_process";
import { writeFileSync, existsSync, rmSync, readFileSync } from "node:fs";
import { basename, join } from "node:path";
import { tmpdir } from "node:os";

const argv = process.argv.slice(2);
const [prefix, runsArg] = argv.splice(0, 2);
const runs = +runsArg || 3;
const browsers = [];
const opsPlans = [];
let scenarios = ["hover", "click", "type", "scroll", "tab", "overlay", "animate"];
let exe = "zig-out/bin/limn.exe";
let limnOnly = false;
let rasterFlag = false;
// Where the scenarios' plans (the targets a browser chose) are kept, to
// replay them later (--limn-only with the plans there asks no browser).
let planDir = null;
const pages = [];
for (let i = 0; i < argv.length; i++) {
  if (argv[i] === "--browser") { const [name, ...rest] = argv[++i].split("="); browsers.push({ name, exe: rest.join("=") }); }
  else if (argv[i] === "--scenarios") scenarios = argv[++i].split(",").filter(Boolean);
  else if (argv[i] === "--ops") opsPlans.push(argv[++i]);
  else if (argv[i] === "--exe") exe = argv[++i];
  else if (argv[i] === "--limn-only") limnOnly = true;
  else if (argv[i] === "--plan-dir") planDir = argv[++i];
  else if (argv[i] === "--raster") rasterFlag = true;
  else pages.push(argv[i]);
}
if (browsers.length === 0) browsers.push({ name: "Edge", exe: null });

function browserRun(br, page, sc, plan, reuse) {
  const env = { ...process.env };
  if (br.exe) env.BROWSER = br.exe;
  if (reuse) env.LIMN_REUSE_PLAN = "1"; else delete env.LIMN_REUSE_PLAN;
  let best = null;
  for (let r = 0; r < runs; r++) {
    try {
      const out = JSON.parse(execFileSync("node", ["tools/edgeinteract.mjs", page, sc, plan], { encoding: "utf8", maxBuffer: 1 << 26, env, windowsHide: true }).trim().split("\n").pop());
      if (out.skip) return { skip: true };
      if (!best || (out.median !== null && out.median < best.median)) best = out;
    } catch (e) {
      process.stderr.write(`${br.name} ${page} ${sc}: ${e.message.split("\n")[0]}\n`);
    }
    reuse = true;
    env.LIMN_REUSE_PLAN = "1";
  }
  return best;
}

const results = [];
for (const [pi, page] of pages.entries()) {
  const jobs = scenarios.map((sc) => (planDir
    ? { sc, plan: join(planDir, `${basename(page, ".html")}-${sc}.json`), own: false, kept: true }
    : { sc, plan: join(tmpdir(), `limn-plan-${process.pid}-${basename(page)}-${sc}.json`), own: true }));
  if (pi === 0) for (const p of opsPlans) jobs.push({ sc: JSON.parse(readFileSync(p, "utf8")).scenario, plan: p, own: false });
  for (const job of jobs) {
    const row = { page: basename(page), scenario: job.sc, browsers: {} };
    let skip = false;
    if (!limnOnly || job.own || (job.kept && !existsSync(job.plan))) {
      for (const [bi, br] of browsers.entries()) {
        if (limnOnly && bi > 0) break;
        const out = browserRun(br, page, job.sc, job.plan, bi > 0);
        if (!out || out.skip) { if (bi === 0) skip = true; if (skip) break; continue; }
        row.browsers[br.name] = { median: out.median, best: out.best, n: out.n, stages: out.stages };
      }
    }
    if (skip || !existsSync(job.plan)) { process.stderr.write(`- ${row.page} ${job.sc}: skipped\n`); continue; }
    try {
      const out = JSON.parse(execFileSync(exe, ["interbench", page, job.plan, ...(rasterFlag ? ["--raster"] : [])], { encoding: "utf8", maxBuffer: 1 << 26, windowsHide: true }).trim().split("\n").pop());
      if (out.skip) continue;
      row.limn = { median: out.median, best: out.best, n: out.n, stages: out.stages, counts: out.counts };
    } catch (e) {
      process.stderr.write(`limn ${page} ${job.sc}: ${e.message.split("\n")[0]}\n`);
    }
    if (job.own) rmSync(job.plan, { force: true });
    results.push(row);
    process.stderr.write(`${row.page} ${job.sc}: limn ${row.limn?.median?.toFixed(4)} ms` + browsers.map((b) => `, ${b.name} ${row.browsers[b.name]?.median?.toFixed(4) ?? "-"} ms`).join("") + "\n");
  }
}

const fmt = (x) => (x === null || x === undefined ? "–" : x < 0.1 ? x.toFixed(4) : x.toFixed(3));
const names = limnOnly ? [] : browsers.map((b) => b.name);
let md = `| page | scenario | actions | Limn median (best) | ${names.map((n) => `${n} median (best) | Limn / ${n}`).join(" | ")}${names.length ? " |" : ""} Limn stages: input / style / layout / paint${rasterFlag ? " / damage raster" : ""} |\n|---|---|---:|---:|${names.map(() => "---:|---:|").join("")}---|\n`;
for (const r of results) {
  const l = r.limn;
  const cols = names.map((n) => {
    const b = r.browsers[n];
    if (!b || b.median === null || b.median === undefined || b.n === 0) return "– | –";
    return `${fmt(b.median)} (${fmt(b.best)}) | ${l && b.median ? (l.median / b.median).toFixed(2) : "–"}`;
  });
  const st = l?.stages;
  md += `| ${r.page} | ${r.scenario} | ${l?.n ?? 0} | ${l ? `${fmt(l.median)} (${fmt(l.best)})` : "–"} | ${cols.join(" | ")}${names.length ? " |" : ""} ${st ? `${fmt(st.input)} / ${fmt(st.style)} / ${fmt(st.layout)} / ${fmt(st.paint)}${rasterFlag ? ` / ${fmt(st.raster)}` : ""}` : "–"} |\n`;
}
md += `\nms per action. Limn: View.input() + View.frame() (best of 5 passes per action; the median and the best action); its stages are means per action (input: hit testing, events, default actions and the application's DOM calls; style, layout and paint (the display list) wherever they ran)${rasterFlag ? "; damage raster: redrawing what the frame damaged in a viewport canvas, not part of the action's time" : ""}. Browsers: main-thread hit testing, event dispatch, style, layout, paint and layerization after the input, from a trace (best median of ${runs} runs); scripts aren't counted. Neither includes rasterizing.\n`;
writeFileSync(prefix + ".json", JSON.stringify(results, null, 1));
writeFileSync(prefix + ".md", md);
console.log(md);
