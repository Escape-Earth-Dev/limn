// Writes the application-update plans for tests/interact/appgrid.html
// (tools/gen-appgrid.mjs): what an application does to the document, one
// list of operations per frame, replayed by `limn interbench` through the
// View's DOM and binding API and by tools/edgeinteract.mjs in a browser
// (scenario "ops:<name>"). 30 timed frames each:
//   bind    a live tick: 16 KPI tiles (value, delta text, up/down class) and
//           the quantity and total of the 24 rows in view, through data
//           bindings (96 values a frame)
//   select  the selection moves down a row (class changes; a sibling
//           combinator styles the next row)
//   status  the status pills of 20 rows change text and class
//   feed    a new item is inserted at the top of the activity feed and the
//           last one removed (zebra stripes: :nth-child)
//   filter  40 more rows of the grid are hidden (then shown again)
//   tabs    the next tab's panel is shown (classes on the tabs and panels)
// Usage: node tools/appgrid-plans.mjs <out dir>
import { writeFileSync, mkdirSync } from "node:fs";
import { join } from "node:path";

const out = process.argv[2] ?? ".";
mkdirSync(out, { recursive: true });
const N = 30;
const plans = {};

plans.bind = { frames: Array.from({ length: N }, (_, f) => {
  const ops = [];
  for (let i = 0; i < 16; i++) {
    const v = 1000 + ((f * 373 + i * 1013) % 9000);
    const up = (f + i) % 3 !== 0;
    ops.push(["bind", `kpi.v${i}`, String(v)], ["bind", `kpi.d${i}`, `${up ? "+" : "-"}${((f * 7 + i * 3) % 90) / 10}%`], ["bind", `kpi.u${i}`, up]);
  }
  for (let i = 0; i < 24; i++) {
    const q = 1 + ((f * 5 + i * 7) % 40);
    ops.push(["bind", `o${i}.qty`, String(q)], ["bind", `o${i}.total`, (q * (100 + ((f * 131 + i * 977) % 9000)) / 100).toFixed(2)]);
  }
  return ops;
}) };

plans.select = { frames: Array.from({ length: N }, (_, f) => {
  const ops = [];
  if (f > 0) ops.push(["class", `r${f + 2}`, "row"]);
  ops.push(["class", `r${f + 3}`, "row sel"]);
  return ops;
}) };

const statuses = [["ok", "Shipped"], ["ok", "Delivered"], ["late", "Late"], ["hold", "On hold"], ["new", "New"]];
plans.status = { frames: Array.from({ length: N }, (_, f) => {
  const ops = [];
  for (let j = 0; j < 20; j++) {
    const [cls, label] = statuses[(f + j * 3) % statuses.length];
    ops.push(["text", `s${j}`, label], ["class", `s${j}`, `pill ${cls}`]);
  }
  return ops;
}) };

plans.feed = { frames: Array.from({ length: N }, (_, f) => {
  const ops = [["clone", "a0", "feed", `n${f}`], ["class", `n${f}`, "item fresh"]];
  if (f > 0) ops.push(["class", `n${f - 1}`, "item"]);
  ops.push(["remove", `a${299 - f}`]);
  return ops;
}) };

plans.filter = { frames: Array.from({ length: N }, (_, f) => {
  const ops = [];
  const block = f < N / 2 ? f : f - N / 2;
  for (let j = 0; j < 40; j++) ops.push(["class", `r${block * 40 + j}`, f < N / 2 ? "row hide" : "row"]);
  return ops;
}) };

const tabs = ["grid", "boards", "form"];
plans.tabs = { frames: Array.from({ length: N }, (_, f) => {
  const from = tabs[f % 3], to = tabs[(f + 1) % 3];
  return [["class", `tab-${from}`, "tab"], ["class", `tab-${to}`, "tab on"], ["class", `panel-${from}`, "panel"], ["class", `panel-${to}`, "panel on"]];
}) };

for (const [name, plan] of Object.entries(plans)) {
  const file = join(out, `appgrid-${name}.json`);
  writeFileSync(file, JSON.stringify({ scenario: `ops:${name}`, width: 1366, height: 900, ...plan }));
  console.log(file);
}
