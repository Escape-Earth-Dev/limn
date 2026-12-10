// Records in Edge what the input scripts of the interaction test pages do:
// for each step, the DOM events dispatched (in order, with their targets)
// and the state afterwards (focused element, hovered element, form control
// values, open <details>/<dialog>, scroll positions). Writes
// tests/reference/interact/<name>.json, which `limn interact` compares with.
//
// A page's script is a <script type="application/json" id="limn-input">
// holding a list of steps (coordinates are viewport CSS px; each step takes
// 50 ms unless it says otherwise with "wait"):
//   {"move": [x, y]}                      the mouse moves there
//   {"down": [x, y], "button": "left"}    a button is pressed ("count": click count)
//   {"up": [x, y], "button": "left"}      ... and released
//   {"click": [x, y], "count": 1}         down + up
//   {"key": "Tab", "shift": true}         a key is pressed and released
//   {"type": "hello"}                     text typed key by key
//   {"wheel": [x, y, dx, dy]}             the mouse wheel turns
//   {"tap": [x, y]}                       a finger touches and lifts
//   {"touchdown": [x, y]}, {"touchmove": [x, y]}, {"touchup": [x, y]}
//                                         a finger touches, moves, lifts
//   {"wait": 600}                         time passes (ms)
// (A page whose script has touch steps is captured with touch emulation.)
// JavaScript runs only here, in Edge, to record what happened.
// Usage: node tools/capture-events.mjs [--shot] [page.html ...]   (default: all)
// --shot: saves a screenshot after the steps to tests/out/interact/<name>-edge.png
// instead of the recording.
import { Browser } from "./cdp.mjs";
import { readFileSync, writeFileSync, mkdirSync, readdirSync } from "node:fs";
import { join, basename, dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { setTimeout as sleep } from "node:timers/promises";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const dir = join(root, "tests", "interact");
const outDir = join(root, "tests", "reference", "interact");
const WIDTH = 800, HEIGHT = 600;

export const EVENT_TYPES = [
  "pointerover", "pointerenter", "pointerdown", "pointermove", "pointerup", "pointercancel", "pointerout", "pointerleave",
  "gotpointercapture", "lostpointercapture",
  "mouseover", "mouseenter", "mousedown", "mousemove", "mouseup", "mouseout", "mouseleave",
  "click", "dblclick", "auxclick", "contextmenu",
  "focus", "blur", "focusin", "focusout",
  "keydown", "keypress", "keyup", "beforeinput", "input", "change",
  "toggle", "beforetoggle", "command", "submit", "reset", "invalid", "select",
  "wheel", "scroll", "scrollend",
  "close", "cancel",
];

// Installed in the page before it loads: logs every event of EVENT_TYPES at
// the window (capture phase sees them all).
const recorder = (types) => {
  window.__log = [];
  const desc = (n) => {
    if (n === window) return "window";
    if (n === document) return "document";
    if (!n || n.nodeType !== 1) return n ? "#node" : null;
    if (n.id) return "#" + n.id;
    const parts = [];
    let x = n;
    while (x && x.nodeType === 1 && !x.id) {
      const p = x.parentElement;
      if (!p) { parts.unshift(x.localName); break; }
      let i = 1;
      for (let s = x.previousElementSibling; s; s = s.previousElementSibling) i++;
      parts.unshift(`${x.localName}:nth-child(${i})`);
      x = p;
    }
    if (x && x.nodeType === 1 && x.id) parts.unshift("#" + x.id);
    return parts.join(">");
  };
  window.__desc = desc;
  // (Enter/leave events don't propagate: listened to on every element.)
  const perElement = ["pointerenter", "pointerleave", "mouseenter", "mouseleave"];
  document.addEventListener("DOMContentLoaded", () => {
    for (const el of [document.documentElement, ...document.documentElement.querySelectorAll("*")]) {
      for (const t of perElement) el.addEventListener(t, (e) => log(e));
    }
  });
  const log = (e) => {
    const r = { type: e.type, target: desc(e.target) };
    if (e.relatedTarget !== undefined && e.relatedTarget !== null) r.related = desc(e.relatedTarget);
    if (e instanceof MouseEvent) {
      r.button = e.button;
      r.buttons = e.buttons;
      r.detail = e.detail;
    }
    if (e instanceof PointerEvent) r.pointerType = e.pointerType;
    window.__log.push(r);
  };
  for (const t of types) {
    if (perElement.includes(t)) continue;
    window.addEventListener(t, (e) => {
      const r = { type: e.type, target: desc(e.target) };
      if (e.relatedTarget !== undefined && e.relatedTarget !== null) r.related = desc(e.relatedTarget);
      if (e instanceof MouseEvent) {
        r.button = e.button;
        r.buttons = e.buttons;
        if (e.type.startsWith("pointer") || e.type.includes("click") || e.type.startsWith("mouse") || e.type === "contextmenu") r.detail = e.detail;
      }
      if (e instanceof PointerEvent) r.pointerType = e.pointerType;
      if (e instanceof KeyboardEvent) {
        r.key = e.key;
        r.code = e.code;
        if (e.repeat) r.repeat = true;
      }
      if (e instanceof InputEvent) {
        r.inputType = e.inputType;
        if (e.data !== null) r.data = e.data;
      }
      if (e instanceof WheelEvent) {
        r.deltaX = e.deltaX;
        r.deltaY = e.deltaY;
      }
      if (typeof ToggleEvent !== "undefined" && e instanceof ToggleEvent) r.value = e.newState;
      if (typeof CommandEvent !== "undefined" && e instanceof CommandEvent) {
        r.value = e.command;
        if (e.source) r.related = desc(e.source);
      }
      window.__log.push(r);
    }, { capture: true });
  }
  // Submitting doesn't navigate (Limn leaves that to the application).
  window.addEventListener("submit", (e) => { if ((e.submitter?.formMethod || e.target.method) !== "dialog") e.preventDefault(); });
};

// The state after a step.
const snapshot = () => {
  const desc = window.__desc;
  const hovered = document.querySelectorAll(":hover");
  const s = {
    active: desc(document.activeElement),
    hover: hovered.length ? desc(hovered[hovered.length - 1]) : null,
    focusVisible: desc(document.querySelector(":focus-visible")),
    scroll: [Math.round(window.scrollX), Math.round(window.scrollY)],
    controls: {},
    open: [],
    scrolled: {},
  };
  for (const el of document.querySelectorAll("input, textarea, select")) {
    if (!el.id) continue;
    const c = {};
    if (el.type === "checkbox" || el.type === "radio") {
      c.checked = el.checked;
      if (el.indeterminate) c.indeterminate = true;
    } else c.value = el.value;
    if ((el.localName === "textarea" || (el.localName === "input" && /^(text|search|url|tel|password|email|)$/.test(el.type))) && document.activeElement === el) {
      c.selection = [el.selectionStart, el.selectionEnd];
    }
    s.controls[el.id] = c;
  }
  for (const el of document.querySelectorAll("details[open], dialog[open], [popover]:popover-open")) s.open.push(desc(el));
  for (const el of document.querySelectorAll("*")) {
    if (el.scrollTop || el.scrollLeft) s.scrolled[desc(el)] = [Math.round(el.scrollLeft), Math.round(el.scrollTop)];
  }
  return s;
};

const VK = {
  Backspace: 8, Tab: 9, Enter: 13, Shift: 16, Control: 17, Alt: 18, Escape: 27, " ": 32, PageUp: 33, PageDown: 34,
  End: 35, Home: 36, ArrowLeft: 37, ArrowUp: 38, ArrowRight: 39, ArrowDown: 40, Delete: 46,
};
const CODE = {
  Backspace: "Backspace", Tab: "Tab", Enter: "Enter", Escape: "Escape", " ": "Space", PageUp: "PageUp", PageDown: "PageDown",
  End: "End", Home: "Home", ArrowLeft: "ArrowLeft", ArrowUp: "ArrowUp", ArrowRight: "ArrowRight", ArrowDown: "ArrowDown", Delete: "Delete",
};

/// The key event parameters for a key name (a single character or a
/// named key).
export function keyParams(key) {
  if (key.length === 1) {
    const up = key.toUpperCase();
    const isLetter = /[A-Z]/.test(up);
    const isDigit = /[0-9]/.test(key);
    const code = key === " " ? "Space" : isLetter ? "Key" + up : isDigit ? "Digit" + key : ({ ".": "Period", ",": "Comma", "-": "Minus", "/": "Slash" }[key] ?? "");
    const vk = key === " " ? 32 : isLetter ? up.charCodeAt(0) : isDigit ? key.charCodeAt(0) : ({ ".": 190, ",": 188, "-": 189, "/": 191 }[key] ?? 0);
    return { key, code, windowsVirtualKeyCode: vk, text: key, unmodifiedText: key };
  }
  return { key, code: CODE[key] ?? key, windowsVirtualKeyCode: VK[key] ?? 0, text: key === "Enter" ? "\r" : undefined };
}

async function pressKey(b, step) {
  const kp = keyParams(step.key);
  const modifiers = (step.alt ? 1 : 0) | (step.ctrl ? 2 : 0) | (step.meta ? 4 : 0) | (step.shift ? 8 : 0);
  if (step.shift) await b.send("Input.dispatchKeyEvent", { type: "rawKeyDown", key: "Shift", code: "ShiftLeft", windowsVirtualKeyCode: 16, modifiers });
  await b.send("Input.dispatchKeyEvent", { type: kp.text ? "keyDown" : "rawKeyDown", modifiers, ...kp, text: step.ctrl ? undefined : kp.text });
  await b.send("Input.dispatchKeyEvent", { type: "keyUp", modifiers, key: kp.key, code: kp.code, windowsVirtualKeyCode: kp.windowsVirtualKeyCode });
  if (step.shift) await b.send("Input.dispatchKeyEvent", { type: "keyUp", key: "Shift", code: "ShiftLeft", windowsVirtualKeyCode: 16, modifiers: 0 });
}

const BUTTON_BIT = { left: 1, right: 2, middle: 4 };

async function runStep(b, step, mouse) {
  if (step.move) {
    [mouse.x, mouse.y] = step.move;
    await b.send("Input.dispatchMouseEvent", { type: "mouseMoved", x: mouse.x, y: mouse.y, button: "none", buttons: mouse.buttons });
  } else if (step.down || step.up || step.click) {
    const button = step.button ?? "left";
    const at = step.down ?? step.up ?? step.click;
    [mouse.x, mouse.y] = at;
    const count = step.count ?? 1;
    if (step.down || step.click) {
      mouse.buttons |= BUTTON_BIT[button];
      await b.send("Input.dispatchMouseEvent", { type: "mousePressed", x: mouse.x, y: mouse.y, button, buttons: mouse.buttons, clickCount: count });
    }
    if (step.up || step.click) {
      mouse.buttons &= ~BUTTON_BIT[button];
      await b.send("Input.dispatchMouseEvent", { type: "mouseReleased", x: mouse.x, y: mouse.y, button, buttons: mouse.buttons, clickCount: count });
    }
  } else if (step.key) {
    await pressKey(b, step);
  } else if (step.type !== undefined) {
    for (const ch of step.type) await pressKey(b, { key: ch });
  } else if (step.wheel) {
    const [x, y, dx, dy] = step.wheel;
    await b.send("Input.dispatchMouseEvent", { type: "mouseWheel", x, y, deltaX: dx, deltaY: dy, button: "none", buttons: mouse.buttons });
  } else if (step.tap || step.touchdown || step.touchmove || step.touchup) {
    const at = step.tap ?? step.touchdown ?? step.touchmove ?? step.touchup;
    const pt = [{ x: at[0], y: at[1], id: 1, radiusX: 1, radiusY: 1, force: 1 }];
    if (step.tap || step.touchdown) await b.send("Input.dispatchTouchEvent", { type: "touchStart", touchPoints: pt });
    if (step.touchmove) await b.send("Input.dispatchTouchEvent", { type: "touchMove", touchPoints: pt });
    if (step.tap || step.touchup) await b.send("Input.dispatchTouchEvent", { type: "touchEnd", touchPoints: [] });
  } else if (step.wait) {
    await sleep(step.wait);
  }
}

export function inputScript(html) {
  const m = /<script type="application\/json" id="limn-input">([\s\S]*?)<\/script>/.exec(html);
  if (!m) throw new Error("no limn-input script");
  return JSON.parse(m[1]);
}

async function capture(b, file) {
  const steps = inputScript(readFileSync(file, "utf8"));
  const touch = steps.some((s) => s.tap || s.touchdown || s.touchmove || s.touchup);
  await b.send("Emulation.setTouchEmulationEnabled", { enabled: touch, maxTouchPoints: 1 });
  await b.send("Emulation.setDeviceMetricsOverride", { width: WIDTH, height: HEIGHT, deviceScaleFactor: 1, mobile: false });
  const loaded = b.waitFor("Page.loadEventFired");
  await b.send("Page.navigate", { url: "file:///" + resolve(file).replace(/\\/g, "/") });
  await loaded;
  const frame = "new Promise(r => requestAnimationFrame(() => requestAnimationFrame(() => setTimeout(r, 0))))";
  await b.send("Runtime.evaluate", { expression: frame, awaitPromise: true });
  // The pointer starts outside the page.
  const mouse = { x: -1, y: -1, buttons: 0 };
  await b.send("Runtime.evaluate", { expression: "window.__log.length = 0", returnByValue: true });
  const out = [];
  for (const step of steps) {
    await runStep(b, step, mouse);
    await b.send("Runtime.evaluate", { expression: frame, awaitPromise: true });
    const r = await b.send("Runtime.evaluate", { expression: `(() => { const e = window.__log.splice(0); return { events: e, state: (${snapshot.toString()})() }; })()`, returnByValue: true });
    if (r.exceptionDetails) throw new Error(JSON.stringify(r.exceptionDetails));
    out.push({ step, ...r.result.value });
  }
  return out;
}

if (process.argv[1] && resolve(process.argv[1]) === resolve(fileURLToPath(import.meta.url))) {
  const shot = process.argv.includes("--shot");
  const argv = process.argv.slice(2).filter((a) => a !== "--shot");
  const files = argv.length ? argv : readdirSync(dir).filter((f) => f.endsWith(".html")).map((f) => join(dir, f));
  mkdirSync(outDir, { recursive: true });
  const b = await Browser.launch();
  await b.send("Page.enable");
  await b.send("Runtime.enable");
  await b.send("Emulation.setScrollbarsHidden", { hidden: true });
  await b.send("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: "light" }] });
  await b.send("Emulation.setFocusEmulationEnabled", { enabled: true });
  await b.send("Page.addScriptToEvaluateOnNewDocument", { source: `(${recorder.toString()})(${JSON.stringify(EVENT_TYPES)})` });
  for (const f of files) {
    const res = await capture(b, f);
    const name = basename(f, ".html");
    if (shot) {
      // (--shot: the page as it looks after the steps, for comparing with `limn interact --png`.)
      mkdirSync(join(root, "tests", "out", "interact"), { recursive: true });
      writeFileSync(join(root, "tests", "out", "interact", name + "-edge.png"), await b.screenshot(WIDTH, HEIGHT));
      console.log(name, "screenshot");
      continue;
    }
    writeFileSync(join(outDir, name + ".json"), JSON.stringify({ width: WIDTH, height: HEIGHT, steps: res }, null, 1));
    console.log(name, res.length, "steps,", res.reduce((n, s) => n + s.events.length, 0), "events");
  }
  await b.close();
}
