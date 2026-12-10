// Edge's main-thread time per interaction (what Limn's View.input() +
// View.frame() do): for a page and a scenario, the inputs are dispatched one
// at a time, each followed by a frame, and the trace's hit testing, event
// dispatch, style, layout and paint events after each input are summed
// (top-level ones only). The targets are chosen in the page and written to
// a plan file that `limn interbench` replays, so both get the same inputs.
// Scenarios:
//   hover   the mouse moves over 60 elements spread over the viewport
//   click   30 checkboxes (or buttons) are clicked
//   type    a text field is clicked, then 30 characters are typed
//   scroll  the wheel scrolls the page 20 times by 100 px
//   tab     Tab moves the focus 30 times
//   animate 60 frames pass with the page's animations running (no input):
//           the work of each frame (main thread)
//   overlay buttons opening a modal dialog or a popover are clicked 15
//           times each, Escape closing it after each (60 actions)
//   ops:<name>  what an application does to the document: the plan file is
//           read, not written (tools/appgrid-plans.mjs makes them); each of
//           its `frames` is a list of operations (text, class, attr, bind,
//           clone, remove: see harness/interbench.zig) applied by a script,
//           then a frame. The script's own time isn't counted: the style,
//           layout and paint work it causes is.
// Usage: node tools/edgeinteract.mjs <page.html> <scenario> <plan.json> [width] [height]
// Prints JSON: { scenario, n, median, best, actions: [ms...] }.
// The browser is cdp.mjs's (the BROWSER environment variable, else Edge).
// With LIMN_REUSE_PLAN set and the plan file there, its targets are used
// instead of being chosen again (the same inputs for every browser).
import { Browser } from "./cdp.mjs";
import { resolve } from "node:path";
import { writeFileSync, readFileSync, existsSync } from "node:fs";
import { keyParams } from "./capture-events.mjs";

const [file, scenario, planFile] = process.argv.slice(2);
const width = +(process.argv[5] ?? 1366);
const height = +(process.argv[6] ?? 900);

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
// Clicks don't navigate or submit (Limn reports those to the application).
await ev(`document.addEventListener("click", (e) => { if (e.target.closest && e.target.closest("a[href]")) e.preventDefault(); }, true); document.addEventListener("submit", (e) => e.preventDefault(), true); 0`);

// The plan: points (viewport coordinates) or key presses.
const isOps = scenario.startsWith("ops:");
const reuse = isOps || (process.env.LIMN_REUSE_PLAN && existsSync(planFile));
const plan = reuse ? JSON.parse(readFileSync(planFile, "utf8")) : await ev(`(() => {
  const vw = ${width}, vh = ${height};
  const visible = (el) => { const r = el.getBoundingClientRect(); return r.width > 2 && r.height > 2 && r.left >= 0 && r.top >= 0 && r.right <= vw && r.bottom <= vh ? r : null; };
  const center = (r) => [Math.round(r.left + r.width / 2), Math.round(r.top + r.height / 2)];
  const sc = ${JSON.stringify(scenario)};
  if (sc === "hover") {
    const els = Array.from(document.body.querySelectorAll("*")).filter((e) => visible(e) && document.elementFromPoint(...center(e.getBoundingClientRect())) === e);
    const step = Math.max(1, Math.floor(els.length / 60));
    return { points: els.filter((_, i) => i % step === 0).slice(0, 60).map((e) => center(e.getBoundingClientRect())) };
  }
  if (sc === "click") {
    let els = Array.from(document.querySelectorAll("input[type=checkbox]")).filter(visible);
    if (els.length === 0) els = Array.from(document.querySelectorAll("button, summary")).filter(visible);
    return { points: els.slice(0, 30).map((e) => center(e.getBoundingClientRect())) };
  }
  if (sc === "type") {
    const f = Array.from(document.querySelectorAll("input:not([type]), input[type=text], textarea")).find(visible);
    return f ? { field: center(f.getBoundingClientRect()), text: "the quick brown fox jumps over" } : { skip: true };
  }
  if (sc === "scroll") return { points: Array.from({ length: 20 }, () => [Math.round(vw / 2), Math.round(vh / 2)]), dy: 100 };
  if (sc === "tab") return { keys: 30 };
  if (sc === "animate") return document.getAnimations().length ? { frames: 60 } : { skip: true };
  if (sc === "overlay") {
    const els = Array.from(document.querySelectorAll("button[commandfor][command=show-modal], button[popovertarget]")).filter(visible);
    if (els.length === 0) return { skip: true };
    const pts = [];
    for (let i = 0; i < 30; i++) pts.push(center(els[i % els.length].getBoundingClientRect()));
    return { points: pts, escape: true };
  }
  return { skip: true };
})()`);
plan.scenario = scenario;
plan.width = width;
plan.height = height;
if (!reuse) writeFileSync(planFile, JSON.stringify(plan));
// The operations of an application's frame (as harness/interbench.zig's
// applyOps; bindings as src/bind.zig: data-text, data-class).
if (isOps) await ev(`window.__limnOps = (() => {
  const binds = new Map();
  const add = (k, b) => { let l = binds.get(k); if (!l) binds.set(k, l = []); l.push(b); };
  for (const e of document.querySelectorAll("[data-text]")) add(e.getAttribute("data-text").trim(), { e, kind: "text" });
  for (const e of document.querySelectorAll("[data-class]")) for (const part of e.getAttribute("data-class").split(",")) {
    const i = part.indexOf(":");
    if (i < 0) continue;
    let key = part.slice(i + 1).trim();
    const neg = key.startsWith("!");
    if (neg) key = key.slice(1).trim();
    add(key, { e, kind: "class", cls: part.slice(0, i).trim(), neg });
  }
  const truthy = (v) => typeof v === "string" ? v.length > 0 && v !== "false" && v !== "0" : !!v;
  const byId = (id) => document.getElementById(id);
  return (ops) => {
    for (const o of ops) {
      switch (o[0]) {
        case "text": byId(o[1]).textContent = o[2]; break;
        case "class": byId(o[1]).className = o[2]; break;
        case "attr": if (o[3] === null) byId(o[1]).removeAttribute(o[2]); else byId(o[1]).setAttribute(o[2], o[3]); break;
        case "bind": for (const b of binds.get(o[1]) ?? []) {
          if (b.kind === "text") { const s = String(o[2]); if (b.e.textContent !== s) b.e.textContent = s; }
          else b.e.classList.toggle(b.cls, truthy(o[2]) !== b.neg);
        } break;
        case "clone": { const c = byId(o[1]).cloneNode(true); c.id = o[3]; const p = byId(o[2]); p.insertBefore(c, p.firstChild); break; }
        case "remove": byId(o[1]).remove(); break;
        default: throw new Error("op " + o[0]);
      }
    }
  };
})(); 0`);
if (plan.skip || (plan.points && plan.points.length === 0)) {
  console.log(JSON.stringify({ scenario, skip: true }));
  await b.close();
  process.exit(0);
}

// The setup outside the timed actions.
if (scenario === "type") {
  const [x, y] = plan.field;
  await b.send("Input.dispatchMouseEvent", { type: "mousePressed", x, y, button: "left", buttons: 1, clickCount: 1 });
  await b.send("Input.dispatchMouseEvent", { type: "mouseReleased", x, y, button: "left", buttons: 0, clickCount: 1 });
  await frame();
}
if (scenario === "hover") {
  await b.send("Input.dispatchMouseEvent", { type: "mouseMoved", x: 1, y: 1, button: "none" });
  await frame();
}
if (isOps) for (const ops of plan.setup ?? []) {
  await ev(`__limnOps(${JSON.stringify(ops)}); 0`);
  await frame();
}

const events = [];
b.listeners.push((m) => { if (m.method === "Tracing.dataCollected") events.push(...m.params.value); });
await b.send("Tracing.start", { traceConfig: { includedCategories: ["devtools.timeline", "disabled-by-default-devtools.timeline"] }, transferMode: "ReportEvents" });
const animate = scenario === "animate";
const anchorType = { hover: "mousemove", click: "mousedown", type: "keydown", scroll: "wheel", tab: "keydown", overlay: "mousedown|keydown" }[scenario];
let n = 0;
if (isOps) {
  for (const ops of plan.frames) {
    // (The time stamp marks where the frame's work begins in the trace.)
    await ev(`console.timeStamp("limn-op"); __limnOps(${JSON.stringify(ops)}); 0`);
    await frame();
    n++;
  }
} else if (plan.points) {
  for (const [x, y] of plan.points) {
    if (scenario === "hover") await b.send("Input.dispatchMouseEvent", { type: "mouseMoved", x, y, button: "none" });
    if (scenario === "click" || scenario === "overlay") {
      await b.send("Input.dispatchMouseEvent", { type: "mouseMoved", x, y, button: "none" });
      await b.send("Input.dispatchMouseEvent", { type: "mousePressed", x, y, button: "left", buttons: 1, clickCount: 1 });
      await b.send("Input.dispatchMouseEvent", { type: "mouseReleased", x, y, button: "left", buttons: 0, clickCount: 1 });
    }
    if (scenario === "scroll") await b.send("Input.dispatchMouseEvent", { type: "mouseWheel", x, y, deltaX: 0, deltaY: plan.dy, button: "none" });
    await frame();
    n++;
    if (plan.escape) {
      const kp = keyParams("Escape");
      await b.send("Input.dispatchKeyEvent", { type: "rawKeyDown", ...kp });
      await b.send("Input.dispatchKeyEvent", { type: "keyUp", key: kp.key, code: kp.code, windowsVirtualKeyCode: kp.windowsVirtualKeyCode });
      await frame();
      n++;
    }
  }
} else if (scenario === "type") {
  for (const ch of plan.text) {
    const kp = keyParams(ch);
    await b.send("Input.dispatchKeyEvent", { type: "keyDown", ...kp });
    await b.send("Input.dispatchKeyEvent", { type: "keyUp", key: kp.key, code: kp.code, windowsVirtualKeyCode: kp.windowsVirtualKeyCode });
    await frame();
    n++;
  }
} else if (animate) {
  await ev(`new Promise((r) => { let n = 0; const f = () => { if (++n > ${plan.frames}) r(); else requestAnimationFrame(f); }; requestAnimationFrame(f); })`);
  n = plan.frames;
} else if (scenario === "tab") {
  for (let i = 0; i < plan.keys; i++) {
    const kp = keyParams("Tab");
    await b.send("Input.dispatchKeyEvent", { type: "rawKeyDown", ...kp });
    await b.send("Input.dispatchKeyEvent", { type: "keyUp", key: kp.key, code: kp.code, windowsVirtualKeyCode: kp.windowsVirtualKeyCode });
    await frame();
    n++;
  }
}
const done = b.waitFor("Tracing.tracingComplete");
await b.send("Tracing.end");
await done;
await b.close();

// The renderer's main thread.
const main = events.find((e) => e.name === "thread_name" && e.args?.name === "CrRendererMain");
const onMain = (e) => main && e.pid === main.pid && e.tid === main.tid;
const NAMES = new Set(["Animation", "UpdateAnimations", "HitTest", "EventDispatch", "UpdateLayoutTree", "RecalculateStyles", "Layout", "PrePaint", "Paint", "Layerize", "UpdateLayer", "PaintArtifactCompositor::Update", "ScrollLayer", "UpdateLayerTree", "IntersectionObserverController::computeIntersections"]);
const work = events.filter((e) => onMain(e) && e.ph === "X" && NAMES.has(e.name)).sort((a, c) => a.ts - c.ts);
// (Top-level only: events inside another counted one are part of it.)
const top = [];
for (const e of work) {
  const last = top[top.length - 1];
  if (last && e.ts < last.ts + last.dur) continue;
  top.push(e);
}
const anchorTypes = (anchorType ?? "").split("|");
if (process.env.LIMN_DUMP) { const c = {}; for (const e of events) if (onMain(e)) c[e.name + " " + e.ph] = (c[e.name + " " + e.ph] || 0) + 1; console.error(JSON.stringify(c)); }
// (Animation frames: each main-thread frame begins one.)
const anchors = animate
  ? events.filter((e) => onMain(e) && e.name === "AnimationFrame" && e.ph === "b").sort((a, c) => a.ts - c.ts)
  : isOps
    ? events.filter((e) => onMain(e) && e.name === "TimeStamp" && e.args?.data?.message === "limn-op").sort((a, c) => a.ts - c.ts)
    : events.filter((e) => onMain(e) && e.name === "EventDispatch" && anchorTypes.includes(e.args?.data?.type)).sort((a, c) => a.ts - c.ts);
const actions = [];
for (let i = 0; i < anchors.length; i++) {
  // (From just before the anchor: its hit test.)
  const lead = animate || isOps ? 0 : 2000;
  const from = anchors[i].ts - lead;
  const to = i + 1 < anchors.length ? anchors[i + 1].ts - lead : Infinity;
  let sum = 0;
  for (const e of top) if (e.ts >= from && e.ts < to) sum += e.dur;
  actions.push(sum / 1000);
}
const sorted = [...actions].sort((a, c) => a - c);
// The mean per action of each kind of work (ms).
const stages = {};
if (anchors.length) {
  const lead = animate || isOps ? 0 : 2000;
  for (const e of top) if (e.ts >= anchors[0].ts - lead) stages[e.name] = (stages[e.name] ?? 0) + e.dur / 1000 / anchors.length;
  for (const k of Object.keys(stages)) stages[k] = +stages[k].toFixed(5);
}
console.log(JSON.stringify({ scenario, n: actions.length, median: sorted[Math.floor(sorted.length / 2)] ?? null, best: sorted[0] ?? null, stages, actions }));
