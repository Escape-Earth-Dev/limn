// Writes tests/bench/animations.html: the animation stress page measured by
// `limn animbench` and tools/browseranim.mjs. Sections (each measured alone
// and all together):
//   #compositor   320 boxes animating transform / opacity
//   #paint        320 boxes animating colours, borders and shadows
//   #layout       168 boxes animating width / height / margin / padding
//   #transitions  240 boxes with transitions, started by toggling the class
//                 "on" on the section (the benchmarks do, twice a second)
//   #ui           a mixed "application" screen: spinners, progress bars,
//                 pulsing badges, skeleton lines, typing dots, sliding
//                 panels, toasts and a marquee, among ordinary text
// Usage: node tools/gen-anim-bench.mjs
import { mkdirSync, writeFileSync } from "node:fs";

const hex = (n) => Math.round(n).toString(16).padStart(2, "0");
// (A fixed palette: hue steps, as #rrggbb.)
const hue = (h, s = 0.65, l = 0.55) => {
  const k = (n) => (n + h / 30) % 12;
  const a = s * Math.min(l, 1 - l);
  const f = (n) => l - a * Math.max(-1, Math.min(k(n) - 3, Math.min(9 - k(n), 1)));
  return "#" + hex(255 * f(0)) + hex(255 * f(8)) + hex(255 * f(4));
};
const easings = ["linear", "ease", "ease-in-out", "cubic-bezier(.68,-0.55,.27,1.55)", "steps(6)", "ease-out", "ease-in", "cubic-bezier(.2,.8,.2,1)"];

let css = `
html { background: #0f172a }
body { margin: 0; font: 13px/1.4 Arial, sans-serif; color: #e2e8f0 }
section { padding: 6px 16px 10px }
h2 { margin: 2px 0 8px; font-size: 15px; font-weight: bold }
.grid { display: flex; flex-wrap: wrap; gap: 8px }

/* transform / opacity */
.t { width: 30px; height: 30px; border-radius: 6px; animation-duration: 2s; animation-iteration-count: infinite }
@keyframes spin { to { transform: rotate(360deg) } }
@keyframes slide { from { transform: translateX(-6px) } to { transform: translateX(6px) } }
@keyframes bob { 0% { transform: translateY(0) } 25% { transform: translateY(-5px) } 50% { transform: translateY(0) } 75% { transform: translateY(5px) } 100% { transform: translateY(0) } }
@keyframes throb { 0%, 100% { transform: scale(1) } 50% { transform: scale(.6) } }
@keyframes fade { from { opacity: 1 } to { opacity: .15 } }
@keyframes tumble { 0% { transform: rotate(0) scale(1); opacity: 1 } 30% { transform: rotate(120deg) scale(.7); opacity: .6 } 60% { transform: rotate(200deg) scale(1.1); opacity: .9 } 100% { transform: rotate(360deg) scale(1); opacity: 1 } }
@keyframes orbit { 0% { transform: translate(4px, 0) } 25% { transform: translate(0, 4px) } 50% { transform: translate(-4px, 0) } 75% { transform: translate(0, -4px) } 100% { transform: translate(4px, 0) } }
@keyframes skew { from { transform: skewX(-12deg) } to { transform: skewX(12deg) } }
.t0 { animation-name: spin }
.t1 { animation-name: slide; animation-direction: alternate }
.t2 { animation-name: bob }
.t3 { animation-name: throb }
.t4 { animation-name: fade; animation-direction: alternate }
.t5 { animation-name: tumble }
.t6 { animation-name: orbit }
.t7 { animation-name: skew; animation-direction: alternate }

/* paint only */
.p { width: 30px; height: 30px; border: 3px solid #475569; border-radius: 4px; box-sizing: border-box; font-size: 11px; line-height: 24px; text-align: center; animation-duration: 3s; animation-iteration-count: infinite }
@keyframes bg { 0% { background-color: #1d4ed8 } 33% { background-color: #be123c } 66% { background-color: #15803d } 100% { background-color: #1d4ed8 } }
@keyframes ink { from { color: #f8fafc } to { color: #f59e0b } }
@keyframes edge { 0% { border-color: #475569 } 50% { border-color: #f43f5e } 100% { border-color: #22d3ee } }
@keyframes glow { 0%, 100% { box-shadow: 0 0 0 0 rgba(56, 189, 248, 0) } 50% { box-shadow: 0 0 5px 2px rgba(56, 189, 248, .9) } }
@keyframes both { 0% { background-color: #312e81; color: #fde68a } 40% { background-color: #9d174d; color: #ffffff } 70% { background-color: #065f46; color: #a7f3d0 } 100% { background-color: #312e81; color: #fde68a } }
.p0 { animation-name: bg }
.p1 { animation-name: ink; animation-direction: alternate; background-color: #1e293b }
.p2 { animation-name: edge; animation-direction: alternate; background-color: #1e293b }
.p3 { animation-name: glow; background-color: #0369a1 }
.p4 { animation-name: both }

/* layout */
.rows { display: flex; flex-wrap: wrap; gap: 6px 24px }
.row { width: 300px; height: 14px; background: #1e293b }
.w { height: 14px; background: #38bdf8; animation: grow 2.4s infinite alternate }
@keyframes grow { 0% { width: 10% } 40% { width: 85% } 70% { width: 45% } 100% { width: 100% } }
.eq { display: flex; align-items: flex-end; gap: 3px; height: 64px; margin-top: 10px }
.h { width: 14px; background: #a78bfa; animation: rise 1.6s infinite alternate }
@keyframes rise { 0% { height: 6px } 30% { height: 60px } 60% { height: 24px } 100% { height: 48px } }
.m { width: 60px; height: 12px; margin-top: 4px; background: #34d399; animation: shove 2s infinite alternate }
@keyframes shove { from { margin-left: 0 } to { margin-left: 220px } }
.pads { display: flex; flex-wrap: wrap; gap: 6px; margin-top: 10px; height: 44px }
.pd { background: #fb7185; border-radius: 3px; font-size: 11px; height: 14px; animation: puff 1.8s infinite alternate }
@keyframes puff { from { padding: 0 2px } to { padding: 6px 12px } }

/* transitions */
.x { width: 30px; height: 30px; border-radius: 6px; background-color: #334155; transition: transform .4s ease, background-color .4s linear, opacity .4s ease-in-out }
.on .x { transform: translateX(6px) rotate(45deg); background-color: #f97316; opacity: .6 }
.xw { height: 10px; width: 80px; margin-top: 4px; background: #22d3ee; transition: width .4s ease-out }
.on .xw { width: 280px }
.xrows { display: flex; flex-wrap: wrap; gap: 0 24px; margin-top: 8px }
.xrow { width: 300px }

/* a mixed screen */
.app { display: flex; gap: 14px }
.side { width: 220px; background: #1e293b; border-radius: 8px; padding: 10px; overflow: hidden }
.side p { margin: 0 0 6px }
.panel { background: #334155; border-radius: 6px; padding: 8px; margin-bottom: 8px; animation: panel 3s ease-in-out infinite alternate }
@keyframes panel { 0% { transform: translateX(-110%) } 35%, 100% { transform: translateX(0) } }
.cards { flex: 1; display: grid; grid-template-columns: repeat(4, 1fr); gap: 10px }
.card { background: #1e293b; border: 1px solid #334155; border-radius: 8px; padding: 10px }
.card h3 { margin: 0 0 6px; font-size: 13px; display: flex; align-items: center; gap: 8px }
.card p { margin: 6px 0; color: #94a3b8 }
.spinner { width: 14px; height: 14px; border: 2px solid #475569; border-top-color: #38bdf8; border-radius: 50%; animation: spin .9s linear infinite }
.badge { margin-left: auto; padding: 1px 8px; border-radius: 999px; background: #7c3aed; color: #fff; font-size: 11px; font-weight: normal; animation: pulse 1.6s ease-in-out infinite }
@keyframes pulse { 50% { background-color: #c026d3; opacity: .65; transform: scale(.92) } }
.track { height: 6px; border-radius: 3px; background: #334155; overflow: hidden }
.bar { height: 6px; background: #22c55e; animation: load 4s linear infinite }
@keyframes load { from { width: 0% } to { width: 100% } }
.sk { height: 8px; border-radius: 4px; background: #475569; margin-top: 6px; animation: shimmer 1.2s ease-in-out infinite alternate }
.sk.short { width: 60% }
@keyframes shimmer { from { opacity: .35 } to { opacity: 1 } }
.dots { display: flex; gap: 4px; margin-top: 8px }
.dot { width: 6px; height: 6px; border-radius: 50%; background: #94a3b8; animation: hop 1s infinite }
@keyframes hop { 0%, 60%, 100% { transform: translateY(0) } 30% { transform: translateY(-5px) } }
.toasts { width: 220px }
.toast { background: #0e7490; border-radius: 6px; padding: 8px 10px; margin-bottom: 8px; animation: toast 5s infinite }
@keyframes toast { 0% { transform: translateY(12px); opacity: 0 } 10%, 80% { transform: translateY(0); opacity: 1 } 100% { transform: translateY(-8px); opacity: 0 } }
.marquee { overflow: hidden; white-space: nowrap; margin-top: 10px; background: #1e293b; border-radius: 6px; padding: 6px 0 }
.marquee span { display: inline-block; animation: scroll 14s linear infinite }
@keyframes scroll { to { transform: translateX(-50%) } }
`;

let body = "";
const rnd = (() => { let s = 12345; return () => (s = (s * 1103515245 + 12345) & 0x7fffffff) / 0x7fffffff; })();
const delay = (max) => `-${Math.round(rnd() * max)}ms`;

body += `<section id="compositor"><h2>Transform and opacity (320)</h2><div class="grid">\n`;
for (let i = 0; i < 320; i++) {
  body += `<div class="t t${i % 8}" style="background:${hue((i * 37) % 360)};animation-delay:${delay(2000)};animation-timing-function:${easings[(i >> 3) % easings.length]}"></div>`;
  if (i % 16 === 15) body += "\n";
}
body += `</div></section>\n`;

body += `<section id="paint"><h2>Colours, borders and shadows (320)</h2><div class="grid">\n`;
for (let i = 0; i < 320; i++) {
  body += `<div class="p p${i % 5}" style="animation-delay:${delay(3000)};animation-timing-function:${easings[(i >> 2) % easings.length]}">${i % 5 === 1 || i % 5 === 4 ? i % 100 : ""}</div>`;
  if (i % 16 === 15) body += "\n";
}
body += `</div></section>\n`;

body += `<section id="layout"><h2>Width, height, margin and padding (168)</h2><div class="rows">\n`;
for (let i = 0; i < 48; i++) body += `<div class="row"><div class="w" style="animation-delay:${delay(2400)};animation-timing-function:${easings[i % easings.length]}"></div></div>\n`;
body += `</div><div class="eq">\n`;
for (let i = 0; i < 60; i++) body += `<div class="h" style="animation-delay:${delay(1600)};animation-timing-function:${easings[i % 4]}"></div>`;
body += `\n</div><div class="rows">\n`;
for (let i = 0; i < 28; i++) body += `<div class="row" style="background:none;height:16px"><div class="m" style="animation-delay:${delay(2000)}"></div></div>\n`;
body += `</div><div class="pads">\n`;
for (let i = 0; i < 32; i++) body += `<div class="pd" style="animation-delay:${delay(1800)}">${i}</div>`;
body += `\n</div></section>\n`;

body += `<section id="transitions"><h2>Transitions (240)</h2><div class="grid">\n`;
for (let i = 0; i < 200; i++) {
  body += `<div class="x" style="transition-delay:${(i % 10) * 8}ms"></div>`;
  if (i % 20 === 19) body += "\n";
}
body += `</div><div class="xrows">\n`;
for (let i = 0; i < 40; i++) body += `<div class="xrow"><div class="xw" style="transition-delay:${(i % 8) * 10}ms"></div></div>`;
body += `\n</div></section>\n`;

const titles = ["Build pipeline", "Deployments", "Search index", "Media encoder", "Mail queue", "Backups", "Analytics", "Thumbnails", "Billing run", "Imports", "Exports", "Reports"];
const texts = [
  "Compiling sources and running the unit tests for the main branch.",
  "Rolling out version 4.2 to the second region, one instance at a time.",
  "Rebuilding the index after the schema change; queries stay online.",
  "Transcoding uploaded videos into three sizes for streaming.",
];
body += `<section id="ui"><h2>A mixed screen</h2><div class="app">\n<div class="side"><p>Activity</p>\n`;
for (let i = 0; i < 6; i++) body += `<div class="panel" style="animation-delay:${-i * 400}ms">Worker ${i + 1} picked up a job<div class="dots"><div class="dot"></div><div class="dot" style="animation-delay:.15s"></div><div class="dot" style="animation-delay:.3s"></div></div></div>\n`;
body += `</div>\n<div class="cards">\n`;
for (let i = 0; i < 12; i++) {
  body += `<div class="card"><h3><div class="spinner" style="animation-delay:${-i * 70}ms"></div>${titles[i]}<span class="badge" style="animation-delay:${-i * 130}ms">${i % 3 === 0 ? "live" : i % 3 === 1 ? "queued" : "new"}</span></h3>`;
  body += `<div class="track"><div class="bar" style="animation-delay:${-i * 330}ms"></div></div><p>${texts[i % texts.length]}</p>`;
  body += `<div class="sk" style="animation-delay:${-i * 90}ms"></div><div class="sk short" style="animation-delay:${-i * 90 - 200}ms"></div></div>\n`;
}
body += `</div>\n<div class="toasts">\n`;
for (let i = 0; i < 4; i++) body += `<div class="toast" style="animation-delay:${-i * 1250}ms">Saved change ${i + 1} to the project settings.</div>\n`;
body += `</div></div>\n<div class="marquee"><span>`;
for (let i = 0; i < 2; i++) body += "Release 4.2 is rolling out &middot; Two workers are restarting &middot; Nightly backup finished in 4 minutes &middot; Search index is 82% rebuilt &middot; Mail queue is empty &middot; ";
body += `</span></div></section>\n`;

const html = `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="generator" content="tools/gen-anim-bench.mjs">
<title>Animation stress test</title>
<style>${css}</style>
</head>
<body>
${body}</body>
</html>
`;
mkdirSync("tests/bench", { recursive: true });
writeFileSync("tests/bench/animations.html", html);
console.log(`tests/bench/animations.html: ${html.length} bytes`);
