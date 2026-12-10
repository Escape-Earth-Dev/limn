// Minimal Chrome DevTools Protocol driver for headless Microsoft Edge / Chrome.
// Uses Node's built-in WebSocket and fetch, so no npm packages are needed.

import { spawn } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, rmSync } from "node:fs";
import { join, resolve } from "node:path";
import { tmpdir } from "node:os";
import { setTimeout as sleep } from "node:timers/promises";

const BROWSER_CANDIDATES = [
  process.env.BROWSER,
  "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe",
  "C:\\Program Files\\Microsoft\\Edge\\Application\\msedge.exe",
  "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe",
  "C:\\Program Files (x86)\\Google\\Chrome\\Application\\chrome.exe",
].filter(Boolean);

export function findBrowser() {
  const found = BROWSER_CANDIDATES.find((p) => existsSync(p));
  if (!found) throw new Error("No Chromium-based browser found; set BROWSER env var");
  return found;
}

export class Browser {
  static async launch() {
    const profile = join(tmpdir(), `limn-ref-${process.pid}`);
    rmSync(profile, { recursive: true, force: true });
    mkdirSync(profile, { recursive: true });
    const proc = spawn(findBrowser(), [
      "--headless=new",
      "--remote-debugging-port=0",
      `--user-data-dir=${profile}`,
      "--no-first-run",
      "--no-default-browser-check",
      "--disable-extensions",
      "--disable-gpu",
      "--hide-scrollbars",
      "--force-device-scale-factor=1",
      "--force-color-profile=srgb",
      "--font-render-hinting=none",
      "about:blank",
    ], { stdio: "ignore" });

    const portFile = join(profile, "DevToolsActivePort");
    for (let i = 0; i < 200 && !existsSync(portFile); i++) await sleep(50);
    let port;
    for (let i = 0; i < 100; i++) {
      const text = existsSync(portFile) ? readFileSync(portFile, "utf8") : "";
      port = parseInt(text.split("\n")[0], 10);
      if (port) break;
      await sleep(50);
    }
    if (!port) throw new Error("browser did not report a DevTools port");

    const targets = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
    const page = targets.find((t) => t.type === "page");
    const b = new Browser(proc, profile);
    b.port = port;
    await b.connect(page.webSocketDebuggerUrl);
    return b;
  }

  constructor(proc, profile) {
    this.proc = proc;
    this.profile = profile;
    this.nextId = 1;
    this.pending = new Map();
    this.listeners = [];
  }

  connect(url) {
    return new Promise((res, rej) => {
      this.ws = new WebSocket(url);
      this.ws.onopen = () => res();
      this.ws.onerror = (e) => rej(e);
      this.ws.onmessage = (ev) => {
        const msg = JSON.parse(ev.data);
        if (msg.id && this.pending.has(msg.id)) {
          const { resolve, reject } = this.pending.get(msg.id);
          this.pending.delete(msg.id);
          if (msg.error) reject(new Error(`${msg.error.message} ${msg.error.data ?? ""}`));
          else resolve(msg.result);
        } else if (msg.method) {
          for (const l of this.listeners) l(msg);
        }
      };
    });
  }

  send(method, params = {}) {
    const id = this.nextId++;
    this.ws.send(JSON.stringify({ id, method, params }));
    return new Promise((resolve, reject) => this.pending.set(id, { resolve, reject }));
  }

  waitFor(method) {
    return new Promise((res) => {
      const l = (msg) => {
        if (msg.method === method) {
          this.listeners = this.listeners.filter((x) => x !== l);
          res(msg.params);
        }
      };
      this.listeners.push(l);
    });
  }

  async setup() {
    await this.send("Page.enable");
    await this.send("Runtime.enable");
    // Pages are parsed with scripting disabled, like our renderer.
    await this.send("Emulation.setScriptExecutionDisabled", { value: true });
    await this.send("Emulation.setScrollbarsHidden", { hidden: true });
    // References use the light color scheme regardless of the OS theme.
    await this.send("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: "light" }] });
    // The page behaves as focused, so :focus matches after element.focus().
    await this.send("Emulation.setFocusEmulationEnabled", { enabled: true });
  }

  async load(file, width, height) {
    this.viewportHeight = height;
    await this.send("Emulation.setDeviceMetricsOverride", {
      width, height, deviceScaleFactor: 1, mobile: false,
    });
    const loaded = this.waitFor("Page.loadEventFired");
    await this.send("Page.navigate", { url: "file:///" + resolve(file).replace(/\\/g, "/") });
    await loaded;
  }

  async evaluate(fn, ...args) {
    const expr = `(${fn.toString()})(...${JSON.stringify(args)})`;
    const r = await this.send("Runtime.evaluate", { expression: expr, returnByValue: true });
    if (r.exceptionDetails) throw new Error(JSON.stringify(r.exceptionDetails));
    return r.result.value;
  }

  async screenshot(width, height) {
    const r = await this.send("Page.captureScreenshot", {
      format: "png",
      // Capturing beyond the viewport resizes it, which drops :active.
      captureBeyondViewport: height > (this.viewportHeight ?? 0),
      clip: { x: 0, y: 0, width, height, scale: 1 },
    });
    return Buffer.from(r.data, "base64");
  }

  async close() {
    try { await this.send("Browser.close"); } catch {}
    this.proc.kill();
    await sleep(200);
    try { rmSync(this.profile, { recursive: true, force: true }); } catch {}
  }
}
