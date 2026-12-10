// Paint and raster: ours against Edge (and other Chromium browsers) on a set of
// pages. Ours: `limn bench` (display list build; raster of the whole page on
// all threads and with --serial on one; raster of one viewport with --frame),
// best of 10 iterations per run. A browser: tools/browserpaint.mjs (read its
// header for what its numbers include), best of its loads per run. The tables
// show the median and the best of the runs. Writes <out>.json and <out>.md.
// Usage: node tools/vspaint.mjs <out prefix> <runs> [--browser Name=exe]... <page.html>...
import { execFileSync, spawnSync } from "node:child_process";
import { writeFileSync } from "node:fs";
import { basename } from "node:path";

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
const exe = process.env.LIMN_EXE ?? "zig-out/bin/limn.exe";
const num = (re, s) => { const m = re.exec(s); return m ? +m[1] : NaN; };
const ours = (page, extra, iters) => {
  const r = spawnSync(exe, ["bench", page, "--iters", String(iters), ...extra], { encoding: "utf8", maxBuffer: 1 << 26 });
  const s = (r.stdout ?? "") + (r.stderr ?? "");
  return { paint: num(/paint\s+([\d.]+) ms/, s), raster: num(/raster\s+([\d.]+) ms/, s), mpx: num(/canvas\s+([\d.]+) Mpx/, s) };
};
const browser = (page, bexe) => {
  const env = bexe ? { ...process.env, BROWSER: bexe } : process.env;
  for (let tries = 0; tries < 3; tries++) {
    let out;
    try {
      out = execFileSync("node", ["tools/browserpaint.mjs", page, "1366", "5"], { encoding: "utf8", maxBuffer: 1 << 26, stdio: ["ignore", "pipe", "pipe"], env });
    } catch (e) {
      out = (e.stdout ?? "") + (e.stderr ?? "");
    }
    const line = out.split("\n").find((l) => l.startsWith("{"));
    if (line) return JSON.parse(line);
  }
  return null;
};
const ok = (xs) => xs.filter((x) => x != null && !Number.isNaN(x)).sort((a, b) => a - b);
const median = (xs) => { const v = ok(xs); return v.length ? v[Math.floor((v.length - 1) / 2)] : NaN; };
const best = (xs) => { const v = ok(xs); return v.length ? v[0] : NaN; };

const results = [];
const versions = {};
for (const page of pages) {
  const row = { page: basename(page), ours: [], browsers: Object.fromEntries(browsers.map((b) => [b.name, []])) };
  for (let r = 0; r < runs; r++) {
    const a = ours(page, [], 10);
    const s = ours(page, ["--serial"], 4);
    const f = ours(page, ["--frame"], 10);
    // (--warm: glyphs, gradient tables, decoded images and the canvas kept, as on a redraw.)
    const aw = ours(page, ["--warm"], 10);
    const sw = ours(page, ["--serial", "--warm"], 4);
    const fw = ours(page, ["--frame", "--warm"], 20);
    row.ours.push({ paint: a.paint, raster: a.raster, raster_serial: s.raster, frame: f.raster, raster_warm: aw.raster, raster_serial_warm: sw.raster, frame_warm: fw.raster, mpx: a.mpx });
    for (const br of browsers) {
      const j = browser(page, br.exe);
      if (j) versions[br.name] = j.version + (j.gpu ? ` (GPU feature status: rasterization ${j.gpu.rasterization}, compositing ${j.gpu.gpu_compositing})` : "");
      // A document taller than the browser's viewport limit is not fully rasterized: no "full" numbers.
      // Nor is a viewport the browser's window doesn't cover, in a browser that rasterizes its window
      // (Opera GX): no raster numbers then.
      const covers = (m) => m.window && m.window[0] >= 0.95 * 1366 && m.window[1] >= 0.95 * m.height;
      const whole = j && j.docHeight <= j.full.height && covers(j.full);
      const frameOk = j && covers(j.frame);
      row.browsers[br.name].push(j ? {
        paint: j.full.best.paint, pipeline: j.full.best.pipeline,
        raster_cpu: whole ? j.full.best.raster_cpu : NaN, raster_wall: whole ? j.full.best.raster_wall : NaN, decode: whole ? j.full.best.decode : NaN,
        frame_cpu: frameOk ? j.frame.best.raster_cpu : NaN, frame_wall: frameOk ? j.frame.best.raster_wall : NaN, tasks: j.full.best.raster_tasks, docHeight: j.docHeight,
        window_full: j.full.window, window_frame: j.frame.window,
      } : {});
    }
    process.stderr.write(".");
  }
  results.push(row);
  process.stderr.write(` ${row.page}\n`);
}

const f = (x) => (x == null || Number.isNaN(x) ? "–" : x < 1 ? x.toFixed(3) : x < 100 ? x.toFixed(1) : x.toFixed(0));
const mb = (xs, k) => `${f(median(xs.map((x) => x[k])))} (${f(best(xs.map((x) => x[k])))})`;
let md = `Median (best) of ${runs} runs, ms. Browsers: ${Object.entries(versions).map(([n, v]) => `${n} = ${v}`).join("; ")}.\n\n`;
md += `### Paint (display list)\n\n| page | Limn paint |${browsers.map((b) => ` ${b.name} Paint | ${b.name} paint pipeline |`).join("")}\n|---|---:|${browsers.map(() => "---:|---:|").join("")}\n`;
for (const r of results) md += `| ${r.page} | ${mb(r.ours, "paint")} |${browsers.map((b) => ` ${mb(r.browsers[b.name], "paint")} | ${mb(r.browsers[b.name], "pipeline")} |`).join("")}\n`;
md += `\n### Raster, whole page\n\nLimn: cold (a load: glyphs rasterized, images decoded, canvas allocated) / warm (a redraw).\n\n| page | Mpx | Limn 1 thread cold | Limn 1 thread warm | Limn all threads cold (wall) | Limn all threads warm (wall) |${browsers.map((b) => ` ${b.name} raster CPU | ${b.name} raster wall | ${b.name} image decode |`).join("")}\n|---|---:|---:|---:|---:|---:|${browsers.map(() => "---:|---:|---:|").join("")}\n`;
for (const r of results) md += `| ${r.page} | ${r.ours[0].mpx} | ${mb(r.ours, "raster_serial")} | ${mb(r.ours, "raster_serial_warm")} | ${mb(r.ours, "raster")} | ${mb(r.ours, "raster_warm")} |${browsers.map((b) => ` ${mb(r.browsers[b.name], "raster_cpu")} | ${mb(r.browsers[b.name], "raster_wall")} | ${mb(r.browsers[b.name], "decode")} |`).join("")}\n`;
md += `\n### Raster, one 1366x900 viewport\n\n| page | Limn all threads cold (wall) | Limn all threads warm (wall) |${browsers.map((b) => ` ${b.name} raster CPU | ${b.name} raster wall |`).join("")}\n|---|---:|---:|${browsers.map(() => "---:|---:|").join("")}\n`;
for (const r of results) md += `| ${r.page} | ${mb(r.ours, "frame")} | ${mb(r.ours, "frame_warm")} |${browsers.map((b) => ` ${mb(r.browsers[b.name], "frame_cpu")} | ${mb(r.browsers[b.name], "frame_wall")} |`).join("")}\n`;
writeFileSync(prefix + ".json", JSON.stringify({ versions, results }, null, 1));
writeFileSync(prefix + ".md", md);
console.log(md);
