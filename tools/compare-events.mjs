// Compares Limn's handling of the interaction test pages with Edge's: for
// each page with a recording (tests/reference/interact/<name>.json, made by
// tools/capture-events.mjs), runs `limn interact <page>` and compares, step
// by step, the DOM events (type, target, relatedTarget, button(s), detail,
// key, inputType, data) and the state afterwards.
// Usage: node tools/compare-events.mjs [-v] [page.html ...]   (default: all)
import { spawnSync } from "node:child_process";
import { readFileSync, readdirSync, existsSync } from "node:fs";
import { join, basename, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const exe = join(root, "zig-out", "bin", process.platform === "win32" ? "limn.exe" : "limn");
const args = process.argv.slice(2);
const verbose = args.includes("-v");
const pages = args.filter((a) => a !== "-v");
const files = pages.length ? pages : readdirSync(join(root, "tests", "interact")).filter((f) => f.endsWith(".html")).map((f) => join("tests", "interact", f));

// Limn's own events (not DOM events) aren't in the recordings.
const LIMN_ONLY = new Set(["action", "navigate", "model", "clipboard_write", "clipboard_read"]);
const MOUSEISH = (t) => t.startsWith("pointer") || t.startsWith("mouse") || t.includes("click") || t === "contextmenu" || t === "wheel";

function norm(e) {
  let s = `${e.type} ${e.target}`;
  if (e.related) s += ` <${e.related}`;
  if (MOUSEISH(e.type)) s += ` b${e.button} bs${e.buttons} d${e.detail ?? 0}`;
  if (e.key !== undefined) s += ` key=${JSON.stringify(e.key)}`;
  if (e.inputType) s += ` ${e.inputType}`;
  if (e.data !== undefined) s += ` data=${JSON.stringify(e.data)}`;
  if (e.type === "wheel") s += ` dx${e.deltaX} dy${e.deltaY}`;
  return s;
}

function collapse(list) {
  const out = [];
  for (const s of list) if (!(s.startsWith("scroll ") && out[out.length - 1] === s)) out.push(s);
  return out;
}

function stateDiffs(a, b) {
  const out = [];
  for (const k of ["active", "hover", "focusVisible", "scroll", "controls", "open", "scrolled"]) {
    const x = JSON.stringify(a[k] ?? null), y = JSON.stringify(b[k] ?? null);
    if (x !== y) out.push(`${k}: edge ${x} limn ${y}`);
  }
  return out;
}

let failed = 0, steps = 0, stepsOk = 0;
for (const f of files) {
  const name = basename(f, ".html");
  const refFile = join(root, "tests", "reference", "interact", name + ".json");
  if (!existsSync(refFile)) { console.log(`SKIP ${name}: no recording`); continue; }
  const ref = JSON.parse(readFileSync(refFile, "utf8"));
  const r = spawnSync(exe, ["interact", f], { cwd: root, encoding: "utf8", maxBuffer: 1 << 26 });
  if (r.status !== 0) { failed++; console.log(`FAIL ${name}: limn exited ${r.status}\n${(r.stderr || "").split("\n").slice(-12).join("\n")}`); continue; }
  let ours;
  try { ours = JSON.parse(r.stdout); } catch (e) { failed++; console.log(`FAIL ${name}: bad JSON: ${e.message}\n${r.stdout.slice(0, 400)}`); continue; }
  let pageOk = true;
  const lines = [];
  for (let i = 0; i < ref.steps.length; i++) {
    steps++;
    // (Steps with a known difference: their "known" note says what; the
    // events of the types it names are left out.)
    const known = ref.steps[i].step.known;
    const skip = (e) => known !== undefined && e.type === "wheel";
    const es = collapse(ref.steps[i].events.filter((e) => !skip(e)).map(norm));
    const os = collapse((ours.steps[i]?.events ?? []).filter((e) => !LIMN_ONLY.has(e.type) && !skip(e)).map(norm));
    // (A step followed by a wait leaves a smooth scroll midway: its
    // positions depend on frame timing; the wait's end state is compared.)
    const midway = ref.steps[i + 1]?.step?.wait !== undefined;
    let sd = stateDiffs(ref.steps[i].state, ours.steps[i]?.state ?? {});
    if (midway) sd = sd.filter((d) => !d.startsWith("scroll:") && !d.startsWith("scrolled:"));
    let k = 0;
    while (k < es.length && k < os.length && es[k] === os[k]) k++;
    const evOk = k === es.length && k === os.length;
    if (evOk && sd.length === 0) { stepsOk++; continue; }
    pageOk = false;
    lines.push(`  step ${i} ${JSON.stringify(ref.steps[i].step)}`);
    if (!evOk) {
      lines.push(`    events differ at #${k}: edge ${es[k] ?? "(end)"}  |  limn ${os[k] ?? "(end)"}`);
      if (verbose) {
        lines.push(`      edge: ${es.join(" ; ")}`);
        lines.push(`      limn: ${os.join(" ; ")}`);
      }
    }
    for (const d of sd) lines.push(`    state ${d}`);
  }
  if (pageOk) console.log(`ok   ${name} (${ref.steps.length} steps)`);
  else { failed++; console.log(`FAIL ${name}`); console.log(lines.join("\n")); }
}
console.log(`${files.length} pages, ${steps} steps: ${stepsOk} match Edge, ${steps - stepsOk} differ; pages failing ${failed}`);
process.exit(failed ? 1 : 0);
