// Captures missing browser references for the given test pages, then runs
// the reference tests on them.
//
//   node tools/compare.mjs [page ...] [--recapture] [-v]
//
// Pages are .html paths, group names (pages, elements, css) or page names.

import { existsSync } from "node:fs";
import { basename, join } from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { dirname } from "node:path";
import { Browser } from "./cdp.mjs";
import { capturePage, listPages, refDirFor, groupOf } from "./capture.mjs";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const args = process.argv.slice(2);
let recapture = false;
let verbose = false;
const pages = [];
for (const a of args) {
  if (a === "--recapture") recapture = true;
  else if (a === "-v") verbose = true;
  else pages.push(a);
}

const pageList = listPages(pages);
let browser = null;
try {
  for (const page of pageList) {
    const refDir = refDirFor(page);
    if (recapture || !existsSync(join(refDir, "dom.txt"))) {
      if (!browser) {
        browser = await Browser.launch();
        await browser.setup();
      }
      await capturePage(browser, page);
      console.log(`captured ${basename(page)}`);
    }
  }
} finally {
  if (browser) await browser.close();
}

const filters = pageList.map((p) => `${groupOf(p)}/${basename(p, ".html")}`);
const r = spawnSync("zig", ["build", "reftest", "--", ...(verbose ? ["-v"] : []), ...(pages.length ? filters : [])], { cwd: root, stdio: "inherit", shell: true });
process.exitCode = r.status ?? 1;
