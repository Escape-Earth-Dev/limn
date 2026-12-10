// Ours against Edge (and other Chromium browsers) on a set of pages, several
// runs each (medians): load stages (ours: `limn bench`, best of 10 in a
// run; a browser: its trace, best of 5 loads in a run), memory with the page
// shown (ours: the whole process, `limn render --viewport --timings` after
// raster; a browser: the page's renderer process, tools/edgeprofile.mjs),
// and DOM mutations (ours: `limn mutbench`, mean per mutation; a browser:
// median of 5 runs per mutation). Writes a JSON and a Markdown report.
// Other browsers are added with --browser "Name=C:\path\to\browser.exe"
// (repeatable; Edge is always measured).
// Usage: node tools/vsedge.mjs <out prefix> <runs> [--browser Name=exe]... <page.html>...
import { execFileSync, spawnSync } from "node:child_process";
import { writeFileSync } from "node:fs";
import { basename, join } from "node:path";
import { tmpdir } from "node:os";

const [prefix, runsArg, ...rest] = process.argv.slice(2);
const runs = +runsArg;
const browsers = [{ name: "Edge", exe: null }];
const pages = [];
for (let i = 0; i < rest.length; i++) {
  if (rest[i] === "--browser") {
    const [name, ...path] = rest[++i].split("=");
    browsers.push({ name, exe: path.join("=") });
  } else pages.push(rest[i]);
}
const exe = "zig-out/bin/limn.exe";
// A browser's numbers (tools/edgeprofile.mjs with BROWSER set), or null.
const profile = (page, browser) => {
  const env = browser ? { ...process.env, BROWSER: browser } : process.env;
  let out;
  try {
    out = execFileSync("node", ["tools/edgeprofile.mjs", page], { encoding: "utf8", maxBuffer: 1 << 26, stdio: ["ignore", "pipe", "pipe"], env });
  } catch (e) {
    out = (e.stdout ?? "") + (e.stderr ?? "");
  }
  const line = out.split("\n").find((l) => l.startsWith("{"));
  return line ? JSON.parse(line) : null;
};
// Our tools print to stderr.
const ours = (args) => {
  const r = spawnSync(exe, args, { encoding: "utf8", maxBuffer: 1 << 26 });
  return (r.stdout ?? "") + (r.stderr ?? "");
};
const num = (re, s) => {
  const m = re.exec(s);
  return m ? +m[1] : NaN;
};
const median = (xs) => {
  const v = xs.filter((x) => !Number.isNaN(x)).sort((a, b) => a - b);
  return v.length ? v[Math.floor((v.length - 1) / 2)] : NaN;
};

const results = [];
for (const page of pages) {
  const o = [];
  const e = Object.fromEntries(browsers.map((b) => [b.name, []]));
  for (let r = 0; r < runs; r++) {
    const bench = ours(["bench", page, "--iters", "10"]);
    const render = ours(["render", page, "-o", join(tmpdir(), "vsedge-tmp.png"), "--viewport", "--timings", "--width", "1366"]);
    const peaks = [...render.matchAll(/peak memory: working set [\d.]+ MB, private ([\d.]+) MB; private working set now ([\d.]+) MB/g)];
    const shown = peaks[1] ?? peaks[0];
    const text = ours(["mutbench", page, "--kind", "text", "--rounds", "5"]);
    const remove = ours(["mutbench", page, "--kind", "remove", "--rounds", "5"]);
    o.push({
      parse: num(/parse\+css\s+([\d.]+) ms/, bench),
      style: num(/styles\s+([\d.]+) ms/, bench),
      layout: num(/layout\s+([\d.]+) ms/, bench),
      paint: num(/paint\s+([\d.]+) ms/, bench),
      pws: shown ? +shown[2] : NaN,
      peak: shown ? +shown[1] : NaN,
      text: num(/\(text\):.*total ([\d.]+) ms/, text),
      remove: num(/\(remove\):.*total ([\d.]+) ms/, remove),
    });
    for (const br of browsers) {
      let ej = null;
      for (let tries = 0; tries < 3 && !ej; tries++) ej = profile(page, br.exe);
      e[br.name].push({
        parse: ej ? ej.load.parse + ej.load.css : NaN,
        style: ej ? ej.load.style : NaN,
        layout: ej ? ej.load.layout : NaN,
        paint: ej ? ej.load.paint : NaN,
        pws: ej?.mem ? ej.mem.pws : NaN,
        peak: ej?.mem ? ej.mem.peak : NaN,
        text: ej ? ej.mut.text : NaN,
        remove: ej ? ej.mut.remove : NaN,
      });
    }
    process.stderr.write(".");
  }
  const keys = Object.keys(o[0]);
  const ok = (xs) => xs.filter((x) => !Number.isNaN(x));
  const row = { page: basename(page), ours: {}, ours_worst: {}, browsers: {}, runs: { ours: o, ...e } };
  for (const k of keys) {
    row.ours[k] = median(o.map((x) => x[k]));
    const ov = ok(o.map((x) => x[k]));
    row.ours_worst[k] = ov.length ? Math.max(...ov) : NaN;
  }
  for (const br of browsers) {
    const m = (row.browsers[br.name] = { median: {}, best: {} });
    for (const k of keys) {
      m.median[k] = median(e[br.name].map((x) => x[k]));
      const ev = ok(e[br.name].map((x) => x[k]));
      m.best[k] = ev.length ? Math.min(...ev) : NaN;
    }
  }
  results.push(row);
  process.stderr.write(` ${row.page}\n`);
}

const metrics = [
  ["parse", "parse + CSS (ms)"],
  ["style", "styles at load (ms)"],
  ["layout", "layout at load (ms)"],
  ["paint", "paint at load (ms)"],
  ["text", "text change (ms)"],
  ["remove", "remove / put back (ms)"],
  ["pws", "private working set (MB)"],
  ["peak", "peak committed (MB)"],
];
const fmt = (x) => (Number.isNaN(x) ? "–" : x < 1 ? x.toFixed(3) : x.toFixed(1));
let md = "";
const summary = [];
for (const br of browsers) {
  const wins = Object.fromEntries(metrics.map(([k]) => [k, { ours: 0, them: 0, robust: 0, ratio: 0 }]));
  md += `### Ours / ${br.name}\n\n| page | ${metrics.map(([, l]) => l).join(" | ")} |\n|---|${metrics.map(() => "---:").join("|")}|\n`;
  for (const r of results) {
    const m = r.browsers[br.name];
    md += `| ${r.page} |`;
    for (const [k] of metrics) {
      const a = r.ours[k], b = m.median[k];
      if (!Number.isNaN(a) && !Number.isNaN(b)) {
        wins[k][a < b ? "ours" : "them"]++;
        // (Robust: every run of ours below every run of the browser.)
        if (r.ours_worst[k] < m.best[k]) wins[k].robust++;
        wins[k].ratio = Math.max(wins[k].ratio, a / b);
      }
      md += ` ${fmt(a)} / ${fmt(b)}${a < b ? "" : " ✗"} |`;
    }
    md += "\n";
  }
  md += `\nOurs / ${br.name} (medians of ${runs} runs); ✗ marks where ${br.name} is lower.\n\n`;
  summary.push({ br, wins });
}
md += `### Summary\n\n| metric |${summary.map(({ br }) => ` pages ours lower than ${br.name} | every run of ours beat every run of ${br.name} | highest ours / ${br.name} |`).join("")}\n|---|${summary.map(() => "---:|---:|---:|").join("")}\n`;
for (const [k, l] of metrics) md += `| ${l} |${summary.map(({ wins }) => ` ${wins[k].ours}/${wins[k].ours + wins[k].them} | ${wins[k].robust} | ${wins[k].ratio.toFixed(2)} |`).join("")}\n`;
writeFileSync(prefix + ".json", JSON.stringify(results, null, 1));
writeFileSync(prefix + ".md", md);
console.log(md);
