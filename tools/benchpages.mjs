// Generates the synthetic pages tools/vsedge.mjs was run on (docs/performance.md):
// article, bigtable, dashboard, deepnest, flat1000 (1 000 sibling paragraphs),
// d20 (tests/pages/destiny2-inventory.html with its body repeated 20 more times;
// it needs tests/pages/assets next to it), app (for the interaction benchmarks)
// and portal (a large style sheet, heavy inline content, nested grid and flex,
// a table with spans: see below).
// Usage: node tools/benchpages.mjs <out dir>
import fs from 'fs';
const W = (process.argv[2] ?? '.').replace(/[/]?$/, '/');
const words = 'lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod tempor incididunt ut labore et dolore magna aliqua enim ad minim veniam quis nostrud exercitation ullamco laboris nisi aliquip ex ea commodo consequat'.split(' ');
let seed = 1; const rnd = (n) => { seed = (seed * 1103515245 + 12345) & 0x7fffffff; return seed % n; };
const sentence = (n) => Array.from({ length: n }, () => words[rnd(words.length)]).join(' ');
// 1. Article
{
  let s = `<!doctype html><html><head><meta charset=utf-8><title>Article</title><style>
body{font-family:Georgia,serif;max-width:760px;margin:0 auto;padding:24px;line-height:1.6;color:#222}
h1{font-size:2.2em;margin:.6em 0} h2{border-bottom:1px solid #ddd;padding-bottom:4px;margin-top:1.6em}
p{margin:.8em 0} a{color:#0645ad} blockquote{border-left:4px solid #ccc;margin:1em 0;padding:.2em 1em;color:#555;font-style:italic}
code{background:#f4f4f4;padding:1px 4px;border-radius:3px;font-family:Consolas,monospace} figure{margin:1em 0;text-align:center} figcaption{font-size:.85em;color:#666}
ul li{margin:.2em 0} .note{background:#fff8e1;border:1px solid #ffe082;padding:8px 12px;border-radius:4px}
nav.toc{float:right;width:220px;margin:0 0 1em 1em;border:1px solid #ddd;padding:8px;font-size:.9em;background:#fafafa}
</style></head><body><h1>A Long Article</h1><nav class=toc><b>Contents</b><ol>`;
  for (let i = 0; i < 12; i++) s += `<li><a href="#s${i}">Section ${i + 1}</a></li>`;
  s += `</ol></nav>`;
  for (let i = 0; i < 12; i++) {
    s += `<h2 id=s${i}>Section ${i + 1}: ${sentence(3)}</h2>`;
    for (let j = 0; j < 12; j++) {
      s += `<p>${sentence(20)} <a href="#">${sentence(2)}</a> ${sentence(15)} <em>${sentence(3)}</em> <code>${words[rnd(words.length)]}()</code> ${sentence(18)}.</p>`;
      if (j % 5 == 2) s += `<blockquote>${sentence(25)}</blockquote>`;
      if (j % 6 == 4) s += `<ul>${Array.from({ length: 4 }, () => `<li>${sentence(8)}</li>`).join('')}</ul>`;
      if (j % 7 == 5) s += `<div class=note><strong>Note:</strong> ${sentence(16)}</div>`;
    }
  }
  fs.writeFileSync(W + 'article.html', s + '</body></html>');
}
// 2. Big table
{
  let s = `<!doctype html><html><head><meta charset=utf-8><style>
body{font:13px/1.4 Segoe UI,Arial,sans-serif;margin:16px} table{border-collapse:collapse;width:100%}
th,td{border:1px solid #ccc;padding:4px 6px;text-align:left} th{background:#eee;position:sticky;top:0}
tbody tr:nth-child(even){background:#f8f8f8} td.num{text-align:right;font-variant-numeric:tabular-nums} .bad{color:#c00} .good{color:#080}
</style></head><body><h1>Report</h1><table><thead><tr>${['ID', 'Name', 'Region', 'Owner', 'Status', 'Qty', 'Price', 'Total'].map(h => `<th>${h}</th>`).join('')}</tr></thead><tbody>`;
  for (let i = 0; i < 400; i++) {
    const q = rnd(500), p = rnd(10000) / 100;
    s += `<tr><td>${1000 + i}</td><td>${sentence(2)}</td><td>${words[rnd(words.length)]}</td><td>${sentence(2)}</td><td class=${q % 3 ? 'good' : 'bad'}>${q % 3 ? 'ok' : 'late'}</td><td class=num>${q}</td><td class=num>${p.toFixed(2)}</td><td class=num>${(q * p).toFixed(2)}</td></tr>`;
  }
  fs.writeFileSync(W + 'bigtable.html', s + '</tbody></table></body></html>');
}
// 3. Dashboard
{
  let s = `<!doctype html><html><head><meta charset=utf-8><style>
*{box-sizing:border-box} body{margin:0;font:14px system-ui,Segoe UI,sans-serif;background:#f3f4f6;color:#111}
header{display:flex;align-items:center;justify-content:space-between;padding:12px 20px;background:#1f2937;color:#fff}
header nav a{color:#cbd5e1;margin-left:16px;text-decoration:none} main{display:grid;grid-template-columns:240px 1fr;gap:16px;padding:16px}
aside{background:#fff;border-radius:8px;padding:12px;box-shadow:0 1px 3px rgba(0,0,0,.1)} aside li{padding:4px 0}
.cards{display:grid;grid-template-columns:repeat(auto-fill,minmax(220px,1fr));gap:12px}
.card{background:#fff;border-radius:8px;padding:12px;box-shadow:0 1px 3px rgba(0,0,0,.12);display:flex;flex-direction:column;gap:6px}
.card h3{margin:0;font-size:15px} .row{display:flex;justify-content:space-between;align-items:center} .badge{background:#e0e7ff;color:#3730a3;border-radius:999px;padding:2px 8px;font-size:12px}
.bar{height:6px;background:#e5e7eb;border-radius:3px;overflow:hidden} .bar>i{display:block;height:100%;background:linear-gradient(90deg,#60a5fa,#2563eb)}
button{border:0;background:#2563eb;color:#fff;border-radius:6px;padding:6px 10px}
</style></head><body><header><b>Dashboard</b><nav>${['Home', 'Reports', 'Settings', 'Help'].map(x => `<a href=#>${x}</a>`).join('')}</nav></header><main><aside><ul>`;
  for (let i = 0; i < 20; i++) s += `<li>${sentence(2)}</li>`;
  s += `</ul></aside><section class=cards>`;
  for (let i = 0; i < 300; i++) s += `<div class=card><div class=row><h3>${sentence(2)}</h3><span class=badge>${rnd(99)}</span></div><p style="margin:0">${sentence(12)}</p><div class=bar><i style="width:${rnd(100)}%"></i></div><div class=row><small>${sentence(2)}</small><button>Open</button></div></div>`;
  fs.writeFileSync(W + 'dashboard.html', s + '</section></main></body></html>');
}
// 4. Deep nesting
{
  let s = `<!doctype html><html><head><style>div{padding:2px;border-left:1px solid #ddd} span{color:#555}</style></head><body>`;
  for (let k = 0; k < 40; k++) { let open = ''; let close = ''; for (let d = 0; d < 25; d++) { open += `<div><span>${words[rnd(words.length)]}</span>`; close += '</div>'; } s += open + `<p>${sentence(10)}</p>` + close; }
  fs.writeFileSync(W + 'deepnest.html', s + '</body></html>');
}
console.log('ok');
// 5. 1 000 sibling paragraphs
{
  let s = '<!doctype html><html><head><style>p{margin:4px 0}</style></head><body>\n';
  for (let i = 0; i < 1000; i++) s += `<p>Paragraph number ${i} with some text in it.</p>\n`;
  fs.writeFileSync(W + 'flat1000.html', s + '</body></html>');
}
// 7. An application UI: a settings panel (rows of labels, checkboxes, text
// fields, selects and buttons) with :hover, :focus, :checked styling and
// transitions, a sidebar and a scrolling list, for the interaction
// benchmarks (tools/vsedge-interact.mjs).
{
  let s = `<!doctype html><html><head><meta charset=utf-8><title>App</title><style>
*{box-sizing:border-box} body{margin:0;font:14px "Segoe UI",Arial,sans-serif;color:#1f2937;background:#f3f4f6}
.app{display:grid;grid-template-columns:220px 1fr;height:100vh}
aside{background:#111827;color:#d1d5db;padding:12px;overflow:auto}
aside a{display:block;padding:6px 10px;border-radius:6px;color:inherit;text-decoration:none;transition:background-color .15s}
aside a:hover{background:#374151;color:#fff} aside a.on{background:#2563eb;color:#fff}
main{overflow:auto;padding:16px 24px}
h1{font-size:20px;margin:0 0 12px} .group{background:#fff;border:1px solid #e5e7eb;border-radius:10px;margin-bottom:16px}
.group h2{font-size:14px;margin:0;padding:10px 14px;border-bottom:1px solid #e5e7eb}
.row{display:flex;align-items:center;gap:12px;padding:8px 14px;border-bottom:1px solid #f3f4f6;transition:background-color .12s}
.row:hover{background:#f9fafb} .row:last-child{border-bottom:0}
.row label{flex:1} .row label small{display:block;color:#6b7280}
.row input[type=checkbox]{width:16px;height:16px;accent-color:#2563eb}
.row input[type=text]{width:220px;padding:5px 8px;border:1px solid #d1d5db;border-radius:6px;font:inherit}
.row input[type=text]:focus{outline:2px solid #93c5fd;border-color:#2563eb}
.row:has(input:checked) label{color:#1d4ed8}
.row select{padding:4px 6px;border:1px solid #d1d5db;border-radius:6px;font:inherit}
button{border:1px solid #d1d5db;background:#fff;border-radius:6px;padding:5px 12px;font:inherit;transition:background-color .12s,box-shadow .12s}
button:hover{background:#f3f4f6} button:focus-visible{box-shadow:0 0 0 3px #bfdbfe} button.primary{background:#2563eb;border-color:#2563eb;color:#fff}
.pill{font-size:12px;padding:1px 8px;border-radius:999px;background:#ecfdf5;color:#047857}
</style></head><body><div class=app><aside><b style="display:block;padding:6px 10px;color:#fff">Settings</b>`;
  for (let i = 0; i < 24; i++) s += `<a href="#g${i}" class="${i === 0 ? 'on' : ''}">${sentence(2)}</a>`;
  s += `</aside><main><h1>Preferences <button id=more popovertarget=menu>More</button> <button id=del type=button commandfor=confirm command=show-modal>Reset all</button></h1>`;
  s += `<div id=menu popover style="margin:0;inset:auto;top:48px;left:300px;width:180px;padding:4px;border:1px solid #d1d5db;border-radius:8px;box-shadow:0 8px 24px rgba(0,0,0,.15)">`;
  for (let i = 0; i < 6; i++) s += `<a href="#m${i}" style="display:block;padding:6px 10px;color:inherit;text-decoration:none">${sentence(2)}</a>`;
  s += `</div><dialog id=confirm style="border:0;border-radius:12px;padding:20px;width:360px;box-shadow:0 20px 50px rgba(0,0,0,.3)"><h2 style="margin:0 0 8px;font-size:16px">${sentence(3)}</h2><p>${sentence(16)}</p><form method=dialog style="display:flex;gap:8px;justify-content:flex-end"><button value=cancel>Cancel</button><button value=ok class=primary autofocus>Reset</button></form></dialog>`;
  for (let g = 0; g < 24; g++) {
    s += `<section class=group id=g${g}><h2>${sentence(3)}</h2>`;
    for (let r = 0; r < 10; r++) {
      const id = `c${g}_${r}`;
      s += `<div class=row><label for=${id}>${sentence(3)}<small>${sentence(8)}</small></label>`;
      if (r % 3 === 0) s += `<input type=text value="${words[rnd(words.length)]}">`;
      else if (r % 3 === 1) s += `<select><option>${sentence(1)}</option><option>${sentence(1)}</option></select>`;
      else s += `<span class=pill>${sentence(1)}</span>`;
      s += `<input type=checkbox id=${id}${rnd(2) ? ' checked' : ''}><button${r === 9 ? ' class=primary' : ''}>${r === 9 ? 'Save' : 'Edit'}</button></div>`;
    }
    s += `</section>`;
  }
  fs.writeFileSync(W + 'app.html', s + '</main></div></body></html>');
}
// 6. The Destiny page with its body repeated 20 more times
{
  const d1 = fs.readFileSync(new URL('../tests/pages/destiny2-inventory.html', import.meta.url), 'utf8');
  const open = d1.indexOf('>', d1.indexOf('<body')) + 1;
  const close = d1.lastIndexOf('</body>');
  const body = d1.slice(open, close);
  fs.writeFileSync(W + 'd20.html', d1.slice(0, open) + body.repeat(21) + d1.slice(close));
}
// 8. A portal: what the pages above leave out of the first render. A large
// component style sheet of which most rules match nothing (BEM classes,
// attribute selectors, :is()/:where()/:not()/:nth-child()/:has(), long
// descendant chains), custom properties with var() chains and calc(); a long
// article of heavily mixed inline content (nested spans, links, inline-blocks,
// emoji, Hebrew and Arabic runs, long paragraphs); a dashboard of nested grid
// and flex containers; and a large table with row and column spans.
{
  // (Its own generator: the one above loses its low bits to rounding, which
  // the small ranges used here would show.)
  let state = 0x9e3779b9;
  const rnd = (n) => {
    state = (state + 0x6d2b79f5) | 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) % n;
  };
  const sentence = (n) => Array.from({ length: n }, () => words[rnd(words.length)]).join(' ');
  let css = `:root{--u:4px;--u2:calc(var(--u)*2);--u3:calc(var(--u)*3);--u4:calc(var(--u2)*2);--gap:var(--u3);--pad:var(--u4);
--ink:#1b1f24;--ink-2:#57606a;--line:#d0d7de;--bg:#f6f8fa;--card:#fff;--accent:#0969da;--accent-2:#8250df;--ok:#1a7f37;--warn:#9a6700;--bad:#cf222e;
--radius:6px;--radius-lg:calc(var(--radius)*2);--font-ui:"Segoe UI",Arial,sans-serif;--font-text:Georgia,"Times New Roman",serif;--font-mono:Consolas,"Courier New",monospace;
--panel-pad:var(--pad);--panel-gap:var(--gap);--head-h:calc(var(--u)*12);--col-min:calc(var(--u)*60);--shade:rgba(27,31,36,.12);--link:var(--accent);--link-hover:var(--accent-2)}
*,*::before,*::after{box-sizing:border-box}
body{margin:0;font:14px/1.5 var(--font-ui);color:var(--ink);background:var(--bg)}
a{color:var(--link);text-decoration:none} a:hover{color:var(--link-hover);text-decoration:underline}
h1,h2,h3,h4{margin:0;line-height:1.25} p{margin:0 0 var(--u3)}
.top{display:flex;align-items:center;gap:var(--u4);height:var(--head-h);padding:0 var(--pad);background:#24292f;color:#fff}
.top__brand{font-weight:600;font-size:16px} .top__nav{display:flex;flex:1;gap:var(--u3);flex-wrap:wrap;overflow:hidden;height:20px}
.top__nav a{color:#d0d7de} .top__nav a[aria-current]{color:#fff;font-weight:600} .top__nav a:nth-child(4n+1)::after{content:"\\2022";margin-left:var(--u2);color:#6e7781}
.top__user{display:inline-flex;align-items:center;gap:var(--u2)} .avatar{display:inline-block;width:24px;height:24px;border-radius:50%;background:linear-gradient(135deg,var(--accent),var(--accent-2))}
.wrap{max-width:1280px;margin:0 auto;padding:var(--pad)}
.sec{margin-bottom:calc(var(--pad)*2)} .sec>h2{font-size:20px;padding-bottom:var(--u2);margin-bottom:var(--u4);border-bottom:1px solid var(--line)}
.story{display:grid;grid-template-columns:minmax(0,1fr) 300px;gap:calc(var(--gap)*2)}
.story__body{font:16px/1.65 var(--font-text)} .story__body p:first-of-type{font-size:18px}
.story__body p:nth-of-type(7n+3){padding-left:var(--u4);border-left:3px solid var(--line);color:var(--ink-2)}
.story__body :is(em,i){color:#4a2f7a} .story__body :where(strong,b){font-weight:700;color:#000}
.story__body code{font:13px var(--font-mono);background:rgba(175,184,193,.2);padding:1px 5px;border-radius:var(--radius)}
.story__body kbd{display:inline-block;font:12px var(--font-mono);padding:0 5px;border:1px solid var(--line);border-bottom-width:2px;border-radius:4px;background:#fff;vertical-align:middle}
.story__body mark{background:#fff8c5;padding:0 2px} .story__body sup{font-size:11px;line-height:0}
.story__body a[href^="#ref"]{font-size:12px;vertical-align:super;line-height:0} .story__body a:not([href^="#ref"]){border-bottom:1px dotted currentColor}
.chip{display:inline-block;font:12px/18px var(--font-ui);padding:0 var(--u2);border:1px solid var(--line);border-radius:10px;background:var(--card);vertical-align:baseline;white-space:nowrap}
.chip[data-kind="ok"]{color:var(--ok);border-color:currentColor} .chip[data-kind="warn"]{color:var(--warn);border-color:currentColor} .chip[data-kind|="bad"]{color:var(--bad);border-color:currentColor}
.chip:has(> .dot){padding-left:var(--u)} .dot{display:inline-block;width:8px;height:8px;border-radius:50%;background:currentColor;margin-right:var(--u)}
.q{quotes:"\\201C" "\\201D";font-style:italic} .q::before{content:open-quote} .q::after{content:close-quote}
.side{font-size:13px} .side__box{background:var(--card);border:1px solid var(--line);border-radius:var(--radius);padding:var(--u3);margin-bottom:var(--gap)}
.side__box h3{font-size:13px;text-transform:uppercase;letter-spacing:.04em;color:var(--ink-2);margin-bottom:var(--u2)}
.side__box ol{margin:0;padding-left:20px} .side__box li+li{margin-top:var(--u)} .side__box li:nth-child(-n+3){font-weight:600}
.tags{display:flex;flex-wrap:wrap;gap:var(--u)}
.board{display:grid;grid-template-columns:repeat(auto-fill,minmax(var(--col-min),1fr));gap:var(--panel-gap)}
.panel{display:flex;flex-direction:column;gap:var(--u2);background:var(--card);border:1px solid var(--line);border-radius:var(--radius-lg);padding:var(--panel-pad);box-shadow:0 1px 2px var(--shade)}
.panel--wide{grid-column:span 2} .panel:nth-child(9n+1){border-top:3px solid var(--accent)} .panel:has(.chip[data-kind|="bad"]){border-color:var(--bad)}
.panel__head{display:flex;align-items:center;justify-content:space-between;gap:var(--u2)} .panel__head h3{font-size:14px;flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.stats{display:grid;grid-template-columns:repeat(3,1fr);gap:var(--u2)} .stat{display:flex;flex-direction:column;padding:var(--u2);background:var(--bg);border-radius:var(--radius)}
.stat b{font-size:18px;font-variant-numeric:tabular-nums} .stat small{color:var(--ink-2);font-size:11px} .stat:nth-child(3n) b{color:var(--accent)}
.rows{display:flex;flex-direction:column;margin:0;padding:0;list-style:none} .rows li{display:flex;align-items:center;gap:var(--u2);padding:var(--u) 0;border-top:1px solid var(--bg)}
.rows li>span:first-child{flex:1 1 0;min-width:0} .rows li>span:last-child{flex:none;color:var(--ink-2);font-variant-numeric:tabular-nums} .rows li:nth-of-type(odd)>span:first-child{font-weight:600}
.meter{flex:0 0 72px;height:6px;border-radius:3px;background:var(--line);overflow:hidden} .meter>i{display:block;height:100%;background:var(--ok)} .meter>i[data-level="high"]{background:var(--bad)} .meter>i[data-level="mid"]{background:var(--warn)}
.panel__foot{display:flex;flex-wrap:wrap;gap:var(--u2);margin-top:auto;padding-top:var(--u2);border-top:1px solid var(--line);font-size:12px;color:var(--ink-2)} .panel__foot>:last-child{margin-left:auto}
.ledger{border-collapse:collapse;width:100%;font-size:13px;background:var(--card)} .ledger caption{caption-side:top;text-align:left;padding:var(--u2) 0;color:var(--ink-2)}
.ledger :is(th,td){border:1px solid var(--line);padding:var(--u) var(--u2);text-align:left;vertical-align:top}
.ledger thead th{background:#eaeef2;font-weight:600} .ledger thead tr:first-child th[colspan]{text-align:center}
.ledger tbody tr:nth-child(even)>td:not([rowspan]){background:#fafbfc} .ledger td.n{text-align:right;font-variant-numeric:tabular-nums;white-space:nowrap}
.ledger td[rowspan]{background:#f0f6ff;font-weight:600;vertical-align:middle} .ledger tr.sum>td{background:#fff8c5;font-weight:600} .ledger tr.sum>td[colspan]{text-align:right}
.ledger td:has(> .chip){white-space:nowrap} .ledger tbody tr:has(td.neg) td.n:last-child{color:var(--bad)}
.foot{columns:4;column-gap:var(--pad);font-size:12px;color:var(--ink-2);padding:var(--pad);border-top:1px solid var(--line)} .foot a{display:block;padding:1px 0}
`;
  // The component library: most of it matches nothing on this page.
  const parts = ['head', 'body', 'foot', 'title', 'icon', 'label', 'value', 'list', 'item', 'link', 'media', 'meta', 'action', 'badge', 'row', 'cell'];
  const mods = ['primary', 'muted', 'compact', 'active', 'disabled', 'danger', 'lg', 'sm'];
  for (let c = 0; c < 70; c++) {
    const n = `c${c}`;
    css += `.${n}{display:block;margin:0 0 var(--gap);padding:var(--u${1 + (c % 3) + 1});border:1px solid var(--line);border-radius:var(--radius)}\n`;
    for (let p = 0; p < parts.length; p++) {
      const pn = `.${n}__${parts[p]}`;
      css += `${pn}{padding:${p % 5}px ${(p * 3) % 7}px;color:var(--ink${p % 2 ? '-2' : ''});font-size:${11 + (p % 6)}px}\n`;
      if (p % 2 === 0) css += `${pn}--${mods[(p + c) % mods.length]}{background:var(--bg);border-left:${1 + (p % 3)}px solid var(--accent)}\n`;
      if (p % 3 === 0) css += `.${n} > ${pn} + ${pn}{margin-top:calc(var(--u)*${1 + (p % 4)})}\n`;
      if (p % 4 === 1) css += `.${n}:hover ${pn}, .${n}:focus-within ${pn}{color:var(--accent)}\n`;
      if (p % 4 === 2) css += `.${n} ${pn}:nth-child(${2 + (p % 3)}n+${c % 3}){opacity:.${5 + (p % 5)}}\n`;
      if (p % 5 === 3) css += `.${n}:has(${pn}--${mods[p % mods.length]}) ${pn}{font-weight:600}\n`;
      if (p % 5 === 4) css += `.${n}[data-state="${mods[(c + p) % mods.length]}"] ${pn}:not(.is-hidden){text-decoration:underline}\n`;
      if (p % 6 === 5) css += `:is(.${n}, .c${(c + 1) % 70}) :where(${pn}, .c${(c + 1) % 70}__${parts[p]}) a[href$=".pdf"]{color:var(--bad)}\n`;
    }
    css += `.wrap .sec .${n} .${n}__list > .${n}__item:first-child:last-child span{float:none}\n`;
    css += `@media (max-width:${600 + c * 10}px){.${n}{padding:var(--u)} .${n}__media{display:none}}\n`;
  }
  // Utilities.
  for (let k = 0; k <= 12; k++) for (const [a, prop] of [['mt', 'margin-top'], ['mb', 'margin-bottom'], ['ml', 'margin-left'], ['mr', 'margin-right'], ['pt', 'padding-top'], ['pb', 'padding-bottom'], ['pl', 'padding-left'], ['pr', 'padding-right']]) css += `.u-${a}-${k}{${prop}:calc(var(--u)*${k})}\n`;
  for (const [n, v] of [['ink', '--ink'], ['mute', '--ink-2'], ['ok', '--ok'], ['warn', '--warn'], ['bad', '--bad'], ['accent', '--accent']]) css += `.t-${n}{color:var(${v})} .b-${n}{border-color:var(${v})} .bg-${n}{background-color:var(${v});color:#fff}\n`;
  css += `.u-b{font-weight:600} .u-i{font-style:italic} .u-nw{white-space:nowrap} .u-up{text-transform:uppercase} .u-sm{font-size:12px} .u-mono{font-family:var(--font-mono)}\n`;

  const chip = () => { const k = ['ok', 'warn', 'bad-1', 'info'][rnd(4)]; return `<span class=chip data-kind="${k}">${rnd(2) ? '<i class=dot></i>' : ''}${words[rnd(words.length)]}</span>`; };
  const emoji = ['\u{1F600}', '\u{1F680}', '✨', '\u{1F4C8}', '\u{1F525}', '✅', '\u{1F9ED}', '\u{1F4A1}'];
  const rtl = ['שלום עולם', 'טקסט לדוגמה', 'مرحبا بالعالم', 'نص تجريبي'];
  // Mixed inline content of about n words.
  const inline = (n) => {
    let s = '';
    let ref = 0;
    while (n > 0) {
      const k = 2 + rnd(7);
      n -= k;
      switch (rnd(16)) {
        case 0: s += `<a href="#">${sentence(Math.min(k, 3))}</a> `; break;
        case 1: s += `<em>${sentence(k)}</em> `; break;
        case 2: s += `<strong>${sentence(Math.min(k, 4))}</strong> `; break;
        case 3: s += `<code>${words[rnd(words.length)]}.${words[rnd(words.length)]}()</code> `; break;
        case 4: s += chip() + ' '; break;
        case 5: s += `<span class="u-b t-accent">${sentence(2)} <span class=u-i>${sentence(2)} <span class=t-bad>${words[rnd(words.length)]}</span></span></span> `; break;
        case 6: s += `${sentence(k)} ${emoji[rnd(emoji.length)]} `; break;
        case 7: s += `${sentence(2)} <span lang=${rnd(2) ? 'he' : 'ar'}>${rtl[rnd(rtl.length)]}</span> ${sentence(2)} `; break;
        case 8: s += `<kbd>Ctrl</kbd>+<kbd>${String.fromCharCode(65 + rnd(26))}</kbd> `; break;
        case 9: s += `<mark>${sentence(2)}</mark><a href="#ref${++ref}">[${ref}]</a> `; break;
        case 10: s += `<span class=q>${sentence(k)}</span> `; break;
        case 11: s += `<abbr title="${sentence(3)}">${words[rnd(words.length)].toUpperCase()}</abbr> ${sentence(k)}, `; break;
        default: s += sentence(k + 4) + (rnd(3) ? ' ' : '. '); n -= 4;
      }
    }
    return s.trim();
  };
  let s = `<!doctype html><html lang=en><head><meta charset=utf-8><title>Portal</title><style>\n${css}</style></head><body>`;
  s += `<header class=top><span class=top__brand>Portal</span><nav class=top__nav>`;
  for (let i = 0; i < 28; i++) s += `<a href="#n${i}"${i === 2 ? ' aria-current=page' : ''}>${words[rnd(words.length)]}</a>`;
  s += `</nav><span class=top__user><i class=avatar></i>${sentence(2)}</span></header><div class=wrap>`;
  // The article.
  s += `<section class=sec><h2>${sentence(6)}</h2><div class=story><article class=story__body>`;
  for (let i = 0; i < 70; i++) {
    if (i % 10 === 0) s += `<h3 class="u-mt-4 u-mb-2">${sentence(5)}</h3>`;
    s += `<p${i % 9 === 4 ? ' class="u-pl-4 t-mute"' : ''}>${inline(70 + rnd(90))}.</p>`;
  }
  s += `</article><aside class=side>`;
  for (let b = 0; b < 8; b++) {
    s += `<div class=side__box><h3>${sentence(2)}</h3>`;
    if (b % 2) { s += `<div class=tags>`; for (let i = 0; i < 18; i++) s += chip(); s += `</div>`; }
    else { s += `<ol>`; for (let i = 0; i < 10; i++) s += `<li><a href="#">${sentence(3 + rnd(4))}</a> <span class="u-sm t-mute">${rnd(900)}</span></li>`; s += `</ol>`; }
    s += `</div>`;
  }
  s += `</aside></div></section>`;
  // The dashboard.
  s += `<section class=sec><h2>${sentence(4)}</h2><div class=board>`;
  for (let i = 0; i < 160; i++) {
    s += `<div class="panel${i % 11 === 5 ? ' panel--wide' : ''}"><div class=panel__head><h3>${sentence(2 + rnd(4))}</h3>${chip()}</div><div class=stats>`;
    for (let k = 0; k < 6; k++) s += `<div class=stat><b>${rnd(10000)}</b><small>${sentence(1 + rnd(2))}</small></div>`;
    s += `</div><ul class=rows>`;
    for (let k = 0; k < 5; k++) { const v = rnd(100); s += `<li><span>${sentence(2 + rnd(3))}</span><span class=meter><i style="width:${v}%" data-level="${v > 80 ? 'high' : v > 50 ? 'mid' : 'low'}"></i></span><span>${v}%</span></li>`; }
    s += `</ul><div class=panel__foot><span>${sentence(2)}</span><span>${emoji[rnd(emoji.length)]} ${rnd(60)} min</span><a href="#">${words[rnd(words.length)]}</a></div></div>`;
  }
  s += `</div></section>`;
  // The table: groups of rows share a first cell (rowspan), each ends in a
  // subtotal row (colspan), under a two-row header.
  s += `<section class=sec><h2>${sentence(4)}</h2><table class=ledger><caption>${sentence(10)}</caption><thead><tr><th rowspan=2>Group</th><th rowspan=2>ID</th><th colspan=3>Party</th><th colspan=4>Amounts</th><th rowspan=2>Status</th></tr><tr><th>Name</th><th>Region</th><th>Owner</th><th>Qty</th><th>Price</th><th>Tax</th><th>Total</th></tr></thead><tbody>`;
  for (let g = 0; g < 60; g++) {
    const rows = 3 + rnd(5);
    let sum = 0;
    for (let r = 0; r < rows; r++) {
      const q = rnd(500), p = rnd(10000) / 100, neg = rnd(9) === 0;
      const total = (neg ? -1 : 1) * q * p;
      sum += total;
      s += `<tr>${r === 0 ? `<td rowspan=${rows}>${sentence(1 + rnd(2))}</td>` : ''}<td>${10000 + g * 10 + r}</td><td>${sentence(1 + rnd(3))}</td><td>${words[rnd(words.length)]}</td><td><a href="#">${sentence(2)}</a></td><td class=n>${q}</td><td class=n>${p.toFixed(2)}</td><td class=n>${(total * 0.2).toFixed(2)}</td><td class="n${neg ? ' neg' : ''}">${total.toFixed(2)}</td><td>${chip()}</td></tr>`;
    }
    s += `<tr class=sum><td colspan=8>${sentence(2)}</td><td class=n>${sum.toFixed(2)}</td><td></td></tr>`;
  }
  s += `</tbody></table></section></div><footer class=foot>`;
  for (let i = 0; i < 120; i++) s += `<a href="#f${i}">${sentence(1 + rnd(3))}</a>`;
  fs.writeFileSync(W + 'portal.html', s + '</footer></body></html>');
}
