// Edge's style + layout time for DOM mutations, like `limn mutate` /
// `limn mutbench`: per kind (remove and re-insert elements, insert and
// remove a copy, change text and back), layout forced after each change,
// timed in the page.
// Usage: node tools/edgemutate.mjs <page.html> [limit] [width]
import { Browser } from "./cdp.mjs";
import { resolve } from "node:path";

const file = process.argv[2];
const limit = +(process.argv[3] ?? 60);
const width = +(process.argv[4] ?? 800);
const b = await Browser.launch();
await b.send("Page.enable");
await b.send("Runtime.enable");
await b.send("Emulation.setDeviceMetricsOverride", { width, height: 900, deviceScaleFactor: 1, mobile: false });
const loaded = b.waitFor("Page.loadEventFired");
await b.send("Page.navigate", { url: "file:///" + resolve(file).replace(/\\/g, "/") });
await loaded;
const ev = (expr) => b.send("Runtime.evaluate", { expression: expr, awaitPromise: true, returnByValue: true }).then((r) => r.result.value);

const runs = [];
for (let run = 0; run < 5; run++) {
  runs.push(await ev(`(() => {
    const all = Array.from(document.body.querySelectorAll('*'));
    const step = Math.max(1, Math.floor(all.length / ${limit}));
    const els = all.filter((_, i) => i % step === 0).slice(0, ${limit});
    void document.body.offsetHeight;
    const out = {};
    const time = (name, fn) => {
      const t0 = performance.now();
      const n = fn();
      const t = performance.now() - t0;
      out[name] = { ms: t / Math.max(n, 1), n };
    };
    time('remove/insert', () => {
      let n = 0;
      for (const e of els) {
        const p = e.parentNode, next = e.nextSibling;
        p.removeChild(e); void document.body.offsetHeight;
        p.insertBefore(e, next); void document.body.offsetHeight;
        n += 2;
      }
      return n;
    });
    time('copy insert/remove', () => {
      let n = 0;
      for (const e of els) {
        const p = e.parentNode, next = e.nextSibling;
        const c = e.cloneNode(true);
        p.insertBefore(c, next); void document.body.offsetHeight;
        p.removeChild(c); void document.body.offsetHeight;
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
for (const kind of Object.keys(runs[0])) {
  const ms = runs.map((r) => r[kind].ms).sort((a, c) => a - c);
  console.log(`${kind}: ${runs[0][kind].n} mutations, style + layout per mutation best ${ms[0].toFixed(4)} ms, median ${ms[2].toFixed(4)} ms`);
}
await b.close();
