// Interaction speed, Limn against Edge: for each page and scenario
// (tools/edgeinteract.mjs: hover, click, type, scroll, tab), Edge's
// main-thread time per action (best median of `runs` runs) and Limn's
// View.input() + View.frame() time per action (`limn interbench`, best of 5
// passes per action), on the same inputs. Writes a Markdown table and JSON.
// Usage: node tools/vsedge-interact.mjs <out prefix> <runs> <page.html>...
import { execFileSync } from "node:child_process";
import { writeFileSync } from "node:fs";
import { basename, join } from "node:path";
import { tmpdir } from "node:os";

const [prefix, runsArg, ...pages] = process.argv.slice(2);
const runs = +runsArg || 3;
const scenarios = ["hover", "click", "type", "scroll", "tab", "overlay", "animate"];
const exe = "zig-out/bin/limn.exe";
const results = [];
for (const page of pages) {
  for (const sc of scenarios) {
    const plan = join(tmpdir(), `limn-plan-${basename(page)}-${sc}.json`);
    let edge = null;
    for (let r = 0; r < runs; r++) {
      try {
        const out = JSON.parse(execFileSync("node", ["tools/edgeinteract.mjs", page, sc, plan], { encoding: "utf8", maxBuffer: 1 << 26 }).trim().split("\n").pop());
        if (out.skip) { edge = { skip: true }; break; }
        if (!edge || (out.median !== null && out.median < edge.median)) edge = out;
      } catch (e) {
        process.stderr.write(`edge ${page} ${sc}: ${e.message.split("\n")[0]}\n`);
      }
    }
    if (!edge || edge.skip) { process.stderr.write(`- ${basename(page)} ${sc}: skipped\n`); continue; }
    let limn = null;
    try {
      limn = JSON.parse(execFileSync(exe, ["interbench", page, plan], { encoding: "utf8", maxBuffer: 1 << 26 }).trim().split("\n").pop());
    } catch (e) {
      process.stderr.write(`limn ${page} ${sc}: ${e.message.split("\n")[0]}\n`);
    }
    const row = { page: basename(page), scenario: sc, edge: edge.median, edge_best: edge.best, edge_n: edge.n, limn: limn?.median ?? null, limn_best: limn?.best ?? null, limn_n: limn?.n ?? 0 };
    results.push(row);
    process.stderr.write(`${row.page} ${sc}: limn ${row.limn?.toFixed(4)} ms, edge ${row.edge?.toFixed(4)} ms\n`);
  }
}
const fmt = (x) => (x === null || x === undefined ? "–" : x < 0.1 ? x.toFixed(4) : x.toFixed(3));
let md = `| page | scenario | actions | Limn (ms, median) | Edge (ms, median) | Limn / Edge |\n|---|---|---:|---:|---:|---:|\n`;
for (const r of results) {
  const ratio = r.limn !== null && r.edge ? (r.limn / r.edge).toFixed(2) : "–";
  md += `| ${r.page} | ${r.scenario} | ${r.limn_n} | ${fmt(r.limn)} | ${fmt(r.edge)} | ${ratio} |\n`;
}
md += `\nPer action: Limn's View.input() + View.frame() (best of 5 passes); Edge's main-thread hit testing, event dispatch, style, layout, paint and layerization after the input (best median of ${runs} runs). Neither includes rasterizing.\n`;
writeFileSync(prefix + ".json", JSON.stringify(results, null, 1));
writeFileSync(prefix + ".md", md);
console.log(md);
