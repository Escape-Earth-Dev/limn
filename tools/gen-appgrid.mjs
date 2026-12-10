// Generates the interactive stress pages tests/interact/appgrid*.html: an
// application UI (no scripts) for the interactive-update benchmarks
// (tools/vsbrowsers-interact.mjs, `limn interbench`):
//   - a top bar with tabs (panels shown by a class), a search field, a
//     popover menu and a modal dialog
//   - a sidebar tree (nested lists and <details>) in its own scroller, with
//     scrollers nested in it, :hover, :has() and sibling-combinator styles
//   - "Orders": a strip of KPI tiles with data-text / data-class bindings and
//     a data grid of ROWS rows (a sticky header, :hover rows revealing
//     buttons, a checkbox per row with :has(:checked), bound cells) in a
//     scroller
//   - "Boards": cards with :has() and sibling-combinator hover effects
//   - "Settings": a long form (text fields, selects, checkboxes, textareas)
//     with :focus, :focus-within, :placeholder-shown and :has() styles
//   - an activity feed (zebra striped: :nth-child) in a scroller that takes
//     inserts and removes like a virtual list
// The same document is written three times, with a different tab shown:
// appgrid.html (Orders), appgrid-boards.html, appgrid-form.html.
// Usage: node tools/gen-appgrid.mjs [rows=2000] [out dir=tests/interact]
import fs from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const ROWS = +(process.argv[2] ?? 2000);
const outDir = process.argv[3] ?? join(root, "tests", "interact");

let seed = 7;
// (xorshift32: the low bits of an LCG repeat with short periods.)
const rnd = (n) => { seed ^= seed << 13; seed ^= seed >>> 17; seed ^= seed << 5; seed >>>= 0; return seed % n; };
const pick = (a) => a[rnd(a.length)];
const first = ["Ada", "Grace", "Linus", "Margaret", "Dennis", "Barbara", "Ken", "Radia", "Edsger", "Hedy", "Alan", "Joan", "Donald", "Frances", "Tim", "Sophie"];
const last = ["Lovelace", "Hopper", "Torvalds", "Hamilton", "Ritchie", "Liskov", "Thompson", "Perlman", "Dijkstra", "Lamarr", "Turing", "Clarke", "Knuth", "Allen", "Lee", "Wilson"];
const things = ["Widget", "Gasket", "Sprocket", "Bracket", "Flange", "Coupler", "Valve", "Bearing", "Gear", "Spindle", "Rotor", "Housing"];
const adj = ["Steel", "Brass", "Compact", "Heavy", "Precision", "Sealed", "Twin", "Micro", "Chrome", "Carbon"];
const companies = ["Acme Corp", "Globex", "Initech", "Umbrella", "Hooli", "Stark Industries", "Wayne Enterprises", "Wonka", "Tyrell", "Cyberdyne", "Soylent", "Aperture"];
const statuses = [["ok", "Shipped"], ["ok", "Delivered"], ["late", "Late"], ["hold", "On hold"], ["new", "New"]];
const verbs = ["approved", "shipped", "edited", "commented on", "archived", "reopened", "assigned", "flagged"];
const words = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon".split(" ");
const sentence = (n) => Array.from({ length: n }, () => pick(words)).join(" ");
const name = () => `${pick(first)} ${pick(last)}`;

const css = `
*{box-sizing:border-box}
html,body{height:100%}
body{margin:0;font:13px/1.35 "Segoe UI",Arial,sans-serif;color:#1f2937;background:#f3f4f6}
button,input,select,textarea{font:inherit}
.app{display:grid;grid-template-columns:240px minmax(0,1fr) 300px;grid-template-rows:48px minmax(0,1fr);height:100vh}
.top{grid-column:1/-1;display:flex;align-items:center;gap:12px;padding:0 14px;background:#111827;color:#e5e7eb}
.brand{font-size:16px;color:#fff;margin-right:8px}
.tabs{display:flex;gap:2px;align-self:flex-end}
.tab{border:0;background:transparent;color:#9ca3af;padding:10px 14px;border-radius:6px 6px 0 0}
.tab:hover{color:#fff;background:#1f2937}
.tab.on{background:#f3f4f6;color:#111827;font-weight:600}
.tab.on + .tab{border-left:1px solid #374151}
.top .grow{flex:1}
#search{width:240px;padding:5px 9px;border:1px solid #374151;border-radius:6px;background:#1f2937;color:#fff}
#search:focus{outline:2px solid #60a5fa;border-color:#60a5fa}
#search:placeholder-shown{font-style:italic}
.btn{border:1px solid #d1d5db;background:#fff;color:#111827;border-radius:6px;padding:5px 12px}
.btn:hover{background:#eef2ff;border-color:#a5b4fc}
.btn:active{background:#e0e7ff}
.btn:focus-visible{box-shadow:0 0 0 3px #bfdbfe}
.btn.primary{background:#2563eb;border-color:#2563eb;color:#fff}
.btn.primary:hover{background:#1d4ed8}

.side{background:#fff;border-right:1px solid #e5e7eb;overflow:auto;padding:8px 6px}
.side h2,.feed h2{font-size:11px;text-transform:uppercase;letter-spacing:.06em;color:#6b7280;margin:6px 8px}
.tree,.tree ul{list-style:none;margin:0;padding:0}
.tree ul{padding-left:14px;border-left:1px solid #e5e7eb;margin-left:10px}
.tree a{display:flex;align-items:center;gap:6px;padding:3px 8px;border-radius:5px;color:inherit;text-decoration:none}
.tree a:hover{background:#f3f4f6}
.tree a.sel{background:#dbeafe;color:#1d4ed8;font-weight:600}
.tree li:has(> a.sel) > ul{border-left-color:#93c5fd}
.tree a:hover + ul{border-left-color:#9ca3af}
.tree a .n{margin-left:auto;font-size:11px;color:#6b7280;background:#f3f4f6;border-radius:999px;padding:0 6px}
.tree a:hover .n{background:#e5e7eb;color:#111827}
.tree summary{padding:4px 8px;border-radius:5px;font-weight:600;cursor:default}
.tree summary:hover{background:#f3f4f6}
.tree details[open] > summary{color:#111827}
.tree details:not([open]) > summary{color:#6b7280}
.tree .sub{max-height:132px;overflow:auto;border:1px solid #f3f4f6;border-radius:6px;margin:2px 0 6px 10px}
.tree .sub a ~ a{border-top:1px solid #f9fafb}

.main{display:flex;flex-direction:column;min-width:0;min-height:0;padding:10px 12px}
.panel{display:none;min-height:0;flex:1}
.panel.on{display:flex;flex-direction:column}
.kpis{display:grid;grid-template-columns:repeat(8,minmax(0,1fr));gap:8px;margin-bottom:10px}
.kpi{background:#fff;border:1px solid #e5e7eb;border-radius:8px;padding:6px 8px;min-width:0}
.kpi small{display:block;color:#6b7280;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.kpi b{font-size:17px;font-variant-numeric:tabular-nums}
.kpi i{font-style:normal;font-size:11px;margin-left:4px}
.kpi i.up{color:#047857} .kpi i.down{color:#b91c1c}
.kpi:hover{border-color:#93c5fd}
.kpi:has(i.down){background:#fef2f2}

.grid{flex:1;min-height:0;overflow:auto;background:#fff;border:1px solid #e5e7eb;border-radius:8px}
.row{display:grid;grid-template-columns:34px 76px minmax(0,1.4fr) minmax(0,1fr) 96px 64px 84px 150px;align-items:center;height:32px;padding:0 8px;border-bottom:1px solid #f1f5f9}
.row > span{overflow:hidden;white-space:nowrap;text-overflow:ellipsis;padding-right:8px}
.row.head{position:sticky;top:0;z-index:1;background:#f8fafc;border-bottom:1px solid #e5e7eb;font-weight:600;color:#374151}
.row:not(.head):hover{background:#f1f5f9}
.row .act{visibility:hidden;display:flex;gap:4px;justify-content:flex-end;overflow:visible}
.row:hover .act{visibility:visible}
.row:has(input:checked){background:#eff6ff}
.row:has(input:checked):hover{background:#dbeafe}
.row.sel{background:#fef9c3}
.row.sel + .row{border-top:1px solid #facc15}
.row.hide{display:none}
.row .id{color:#6b7280;font-variant-numeric:tabular-nums}
.row .num{text-align:right;font-variant-numeric:tabular-nums}
.row .name{font-weight:600}
.row:hover .name{color:#1d4ed8}
.row input[type=checkbox]{width:14px;height:14px;margin:0;accent-color:#2563eb}
.row button{border:1px solid #d1d5db;background:#fff;border-radius:5px;padding:1px 8px;font-size:12px}
.row button:hover{background:#2563eb;border-color:#2563eb;color:#fff}
.pill{display:inline-block;font-size:11px;padding:1px 8px;border-radius:999px;background:#e5e7eb;color:#374151}
.pill.ok{background:#ecfdf5;color:#047857}
.pill.late{background:#fef2f2;color:#b91c1c}
.pill.hold{background:#fffbeb;color:#b45309}
.pill.new{background:#eff6ff;color:#1d4ed8}

.cards{flex:1;min-height:0;overflow:auto;display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:10px;align-content:start;padding:2px}
.card{background:#fff;border:1px solid #e5e7eb;border-radius:10px;padding:10px 12px;display:flex;flex-direction:column;gap:6px;min-width:0}
.card h3{margin:0;font-size:14px}
.card p{margin:0;color:#4b5563}
.card .meta{display:flex;justify-content:space-between;align-items:center;color:#6b7280;font-size:12px}
.card .star{border:0;background:#f3f4f6;border-radius:5px;padding:1px 7px;color:#6b7280}
.card:hover{border-color:#60a5fa;box-shadow:0 4px 14px rgba(37,99,235,.18)}
.card:hover h3{color:#1d4ed8}
.card:hover + .card{border-left-color:#60a5fa}
.card:has(.star:hover){background:#fffbeb}
.card:has(.star:hover) h3{color:#b45309}
.card .star:hover{background:#fde68a;color:#92400e}
.cards:has(.card:hover) .card:not(:hover) .meta{color:#9ca3af}
.card .bar{height:5px;background:#e5e7eb;border-radius:3px;overflow:hidden}
.card .bar i{display:block;height:100%;background:#3b82f6}
.card:hover .bar i{background:#1d4ed8}

.form{flex:1;min-height:0;overflow:auto;background:#fff;border:1px solid #e5e7eb;border-radius:8px;padding:6px 14px}
.form fieldset{border:1px solid #e5e7eb;border-radius:8px;margin:10px 0;padding:6px 12px 10px}
.form legend{font-weight:600;padding:0 6px}
.form fieldset:focus-within{border-color:#93c5fd}
.form fieldset:focus-within legend{color:#1d4ed8}
.f{display:flex;align-items:center;gap:10px;padding:4px 6px;border-radius:6px}
.f:hover{background:#f9fafb}
.f:focus-within{background:#eff6ff}
.f label{width:200px;color:#374151}
.f:focus-within label{font-weight:600}
.f input[type=text],.f select,.f textarea{flex:1;min-width:0;padding:4px 8px;border:1px solid #d1d5db;border-radius:6px;background:#fff;color:inherit}
.f textarea{height:44px;resize:none}
.f input[type=text]:focus,.f select:focus,.f textarea:focus{outline:2px solid #93c5fd;border-color:#2563eb}
.f input:placeholder-shown{background:#fafafa}
.f:has(input:checked) label{color:#047857}
.f input[type=checkbox]{width:15px;height:15px;accent-color:#2563eb}
.f .hint{color:#9ca3af;font-size:12px;width:120px}
.f:focus-within .hint{color:#2563eb}

.feed{background:#fff;border-left:1px solid #e5e7eb;display:flex;flex-direction:column;min-height:0;padding:8px 0 0}
.list{flex:1;min-height:0;overflow:auto}
.item{display:flex;gap:8px;align-items:baseline;padding:6px 10px;border-bottom:1px solid #f3f4f6}
.item:nth-child(odd){background:#fafafa}
.item:first-child{border-top:2px solid #2563eb}
.item:hover{background:#eef2ff}
.item b{white-space:nowrap}
.item span{flex:1;min-width:0;color:#4b5563}
.item time{color:#9ca3af;font-size:11px;white-space:nowrap}
.item.fresh b{color:#1d4ed8}
.item.fresh + .item{border-top:1px dashed #93c5fd}

#menu{margin:0;inset:auto;top:44px;left:980px;width:190px;padding:4px;border:1px solid #d1d5db;border-radius:8px;background:#fff;box-shadow:0 8px 24px rgba(0,0,0,.15)}
#menu a{display:block;padding:6px 10px;border-radius:5px;color:inherit;text-decoration:none}
#menu a:hover{background:#f3f4f6}
#dlg{border:0;border-radius:12px;padding:18px 20px;width:420px;box-shadow:0 20px 50px rgba(0,0,0,.3)}
#dlg::backdrop{background:rgba(17,24,39,.45)}
#dlg h2{margin:0 0 10px;font-size:16px}
#dlg .f label{width:110px}
#dlg .foot{display:flex;gap:8px;justify-content:flex-end;margin-top:12px}
`;

function tree() {
  let s = `<ul class=tree>`;
  let leaf = 0;
  for (let g = 0; g < 10; g++) {
    s += `<li><details${g % 4 === 3 ? "" : " open"}><summary>${pick(adj)} ${pick(things)}s</summary><ul>`;
    for (let i = 0; i < 6; i++) {
      const sel = g === 0 && i === 1;
      s += `<li><a href="#t${leaf}" id=t${leaf}${sel ? " class=sel" : ""}>${pick(companies)}<span class=n>${rnd(90) + 1}</span></a>`;
      leaf++;
      if (i % 3 === 1) {
        s += `<ul>`;
        for (let k = 0; k < 4; k++) { s += `<li><a href="#t${leaf}" id=t${leaf}>${pick(things)} ${rnd(900) + 100}<span class=n>${rnd(20)}</span></a></li>`; leaf++; }
        s += `</ul>`;
      }
      s += `</li>`;
    }
    s += `</ul>`;
    if (g % 3 === 0) {
      // A scroller nested in the sidebar's.
      s += `<div class=sub>`;
      for (let k = 0; k < 14; k++) { s += `<a href="#t${leaf}" id=t${leaf}>${name()}<span class=n>${rnd(9)}</span></a>`; leaf++; }
      s += `</div>`;
    }
    s += `</details></li>`;
  }
  return s + `</ul>`;
}

function kpis() {
  const labels = ["Revenue", "Orders", "Avg order", "Refunds", "New customers", "Returning", "Conversion", "Cart size", "Open tickets", "SLA", "Stock value", "Backorders", "On time", "Late", "Units", "Margin"];
  let s = `<div class=kpis>`;
  for (let i = 0; i < 16; i++) {
    const up = rnd(3) !== 0;
    s += `<div class=kpi><small>${labels[i]}</small><b data-text="kpi.v${i}">${rnd(9000) + 1000}</b><i class="${up ? "up" : "down"}" data-class="up:kpi.u${i}, down:!kpi.u${i}" data-text="kpi.d${i}">${up ? "+" : "-"}${rnd(90) / 10}%</i></div>`;
  }
  return s + `</div>`;
}

function grid() {
  let s = `<div class=grid id=grid><div class="row head"><span></span><span>Order</span><span>Item</span><span>Customer</span><span>Status</span><span class=num>Qty</span><span class=num>Total</span><span></span></div>`;
  for (let i = 0; i < ROWS; i++) {
    const [cls, label] = pick(statuses);
    const qty = rnd(40) + 1;
    const total = (qty * (rnd(9000) + 100)) / 100;
    s += `<div class=row id=r${i}><span><input type=checkbox${rnd(11) === 0 ? " checked" : ""}></span><span class=id>#${10000 + i}</span><span class=name>${pick(adj)} ${pick(things)} ${rnd(90) + 10}</span><span>${pick(companies)}</span><span><span class="pill ${cls}" id=s${i}>${label}</span></span><span class=num id=q${i} data-text="o${i}.qty">${qty}</span><span class=num id=p${i} data-text="o${i}.total">${total.toFixed(2)}</span><span class=act><button>Edit</button><button>Ship</button></span></div>`;
  }
  return s + `</div>`;
}

function cards() {
  let s = `<div class=cards id=cards>`;
  for (let i = 0; i < 160; i++) {
    s += `<div class=card id=k${i}><div class=meta><span>${pick(companies)}</span><button class=star>Star</button></div><h3>${pick(adj)} ${pick(things)} rollout</h3><p>${sentence(9)}</p><div class=bar><i style="width:${rnd(100)}%"></i></div><div class=meta><span>${name()}</span><span>${rnd(28) + 1} days</span></div></div>`;
  }
  return s + `</div>`;
}

function form() {
  let s = `<form class=form id=form>`;
  let n = 0;
  for (let g = 0; g < 36; g++) {
    s += `<fieldset><legend>${pick(adj)} ${pick(things)} settings</legend>`;
    for (let r = 0; r < 8; r++) {
      const id = `f${n++}`;
      s += `<div class=f><label for=${id}>${sentence(2)}</label>`;
      if (r % 4 === 0) s += `<input type=text id=${id} value="${pick(words)}">`;
      else if (r % 4 === 1) s += `<input type=text id=${id} placeholder="${sentence(2)}">`;
      else if (r % 4 === 2) s += r === 2 ? `<select id=${id}><option>${pick(words)}</option><option>${pick(words)}</option><option>${pick(words)}</option></select>` : `<textarea id=${id}>${sentence(5)}</textarea>`;
      else s += `<input type=checkbox id=${id}${rnd(2) ? " checked" : ""}>`;
      s += `<span class=hint>${sentence(2)}</span></div>`;
    }
    s += `</fieldset>`;
  }
  return s + `</form>`;
}

function feed() {
  let s = `<div class=list id=feed>`;
  for (let i = 0; i < 300; i++) s += `<div class=item id=a${i}><b>${name()}</b><span>${pick(verbs)} order #${10000 + rnd(ROWS)}</span><time>${rnd(59) + 1}m</time></div>`;
  return s + `</div>`;
}

function page(active) {
  seed = 7;
  const on = (t) => (t === active ? " on" : "");
  let s = `<!doctype html><html lang=en><head><meta charset=utf-8><meta name=generator content="tools/gen-appgrid.mjs"><title>App grid: ${active}</title><style>${css}</style></head><body><div class=app>`;
  s += `<header class=top><b class=brand>Ledger</b><nav class=tabs><button class="tab${on("grid")}" id=tab-grid data-action=tab-grid>Orders</button><button class="tab${on("boards")}" id=tab-boards data-action=tab-boards>Boards</button><button class="tab${on("form")}" id=tab-form data-action=tab-form>Settings</button></nav><span class=grow></span><input type=text id=search placeholder="Search orders"><button class=btn id=more popovertarget=menu>More</button><button class="btn primary" id=new type=button commandfor=dlg command=show-modal>New order</button></header>`;
  s += `<aside class=side><h2>Catalog</h2>${tree()}</aside>`;
  s += `<main class=main><section class="panel${on("grid")}" id=panel-grid>${kpis()}${grid()}</section><section class="panel${on("boards")}" id=panel-boards>${cards()}</section><section class="panel${on("form")}" id=panel-form>${form()}</section></main>`;
  s += `<aside class=feed><h2>Activity</h2>${feed()}</aside></div>`;
  s += `<div id=menu popover>`;
  for (const x of ["Export CSV", "Import", "Print", "Archive selected", "Preferences", "Help"]) s += `<a href="#m">${x}</a>`;
  s += `</div><dialog id=dlg><h2>New order</h2><form method=dialog><div class=f><label for=d1>Customer</label><input type=text id=d1 autofocus></div><div class=f><label for=d2>Item</label><input type=text id=d2 placeholder="Search items"></div><div class=f><label for=d3>Quantity</label><input type=text id=d3 value=1></div><div class=f><label for=d4>Rush</label><input type=checkbox id=d4></div><div class=foot><button class=btn value=cancel>Cancel</button><button class="btn primary" value=ok>Create</button></div></form></dialog>`;
  return s + `</body></html>\n`;
}

for (const [tab, file] of [["grid", "appgrid.html"], ["boards", "appgrid-boards.html"], ["form", "appgrid-form.html"]]) {
  const html = page(tab);
  fs.writeFileSync(join(outDir, file), html);
  console.log(`${file}: ${(html.length / 1024).toFixed(0)} KB`);
}
