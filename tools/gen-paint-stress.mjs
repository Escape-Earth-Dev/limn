// Generates the paint / raster stress page: one section per drawing
// primitive at scale (box shadows, gradients, borders, clips, opacity groups,
// transforms, filters, text, images) and a "realistic UI" composition.
// Usage: node tools/gen-paint-stress.mjs                 -> tests/bench/paint-stress.html (all sections)
//        node tools/gen-paint-stress.mjs --split <dir>   -> also <dir>/paint-<section>.html, one page per section
//                                                           (plus paint-backdrop.html: backdrop-filter, which the
//                                                           combined page leaves out because lists with it are
//                                                           not band-rendered)
// The pages use the images of tests/pages/assets by relative URL (split pages must be on the same drive).
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
let seed = 7;
const rnd = (n) => { seed = (Math.imul(seed, 1103515245) + 12345) & 0x7fffffff; return (seed >>> 8) % n; };
const words = 'lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod tempor incididunt ut labore et dolore magna aliqua enim ad minim veniam quis nostrud exercitation ullamco laboris nisi aliquip ex ea commodo consequat'.split(' ');
const sentence = (n) => Array.from({ length: n }, () => words[rnd(words.length)]).join(' ');
const pick = (a) => a[rnd(a.length)];
const hues = ['#e53935', '#d81b60', '#8e24aa', '#5e35b1', '#3949ab', '#1e88e5', '#039be5', '#00acc1', '#00897b', '#43a047', '#7cb342', '#c0ca33', '#fdd835', '#ffb300', '#fb8c00', '#f4511e'];
const imgs = ['ace-of-spades', 'blue-scout', 'chest', 'cloak', 'emblem', 'fatebringer', 'gauntlets', 'ghost', 'gjallarhorn', 'helmet', 'hothead', 'legs', 'ship', 'sparrow', 'sunshot', 'the-messenger', 'vigilance-wing', 'mida-multi-tool', 'green-sidearm'];
const icons = ['element-arc', 'element-kinetic', 'element-solar', 'element-stasis', 'element-strand', 'element-void'];

const css = `
*{box-sizing:border-box}
body{margin:0;font:13px/1.4 "Segoe UI",Arial,sans-serif;color:#1c2330;background:#eef1f6}
h2{margin:0;padding:10px 16px;font-size:15px;background:#1c2330;color:#fff;letter-spacing:.04em}
section{padding:14px 16px 18px;display:flex;flex-wrap:wrap;gap:14px;align-content:flex-start}
.sh{width:150px;height:84px;background:#fff;display:flex;align-items:center;justify-content:center;font-size:11px;color:#667}
.gr{width:200px;height:110px}
.bd{width:150px;height:70px;background:#fff;padding:4px;font-size:11px}
.cl{width:210px;height:120px;overflow:hidden;position:relative;background:#fff}
.cl img{width:100%;height:100%;object-fit:cover;display:block}
.cl .cap{position:absolute;left:0;right:0;bottom:0;padding:4px 8px;background:rgba(0,0,0,.55);color:#fff;font-size:11px}
.op{padding:10px;background:#3949ab;color:#fff;width:300px}
.op div{padding:8px;margin-top:6px}
.tfw{width:160px;height:120px;display:flex;align-items:center;justify-content:center}
.tf{width:110px;height:70px;background:#fff;border:2px solid #3949ab;border-radius:8px;padding:6px;font-size:11px;box-shadow:0 2px 6px rgba(0,0,0,.3)}
.fl{width:200px;height:110px;position:relative;overflow:hidden;color:#fff;font-weight:600;padding:8px}
.tx{width:430px}
.tx p{margin:0 0 6px}
.im{background-color:#dde3ee;border:1px solid #b8c2d6}
.ui{display:grid;grid-template-columns:220px 1fr;gap:0;padding:0;height:900px;background:#f3f5f9;overflow:hidden}
.ui .side{background:linear-gradient(180deg,#1f2a44,#111827);color:#cbd5e1;padding:14px}
.ui .side .brand{font-size:18px;font-weight:700;color:#fff;margin-bottom:14px;display:flex;align-items:center;gap:8px}
.ui .side .brand i{width:28px;height:28px;border-radius:8px;background:conic-gradient(from 45deg,#60a5fa,#a78bfa,#f472b6,#60a5fa);display:block}
.ui .nav{padding:8px 10px;border-radius:8px;margin:2px 0;display:flex;align-items:center;gap:8px}
.ui .nav.on{background:rgba(96,165,250,.18);color:#fff;box-shadow:inset 3px 0 0 #60a5fa}
.ui .nav b{margin-left:auto;background:#ef4444;color:#fff;border-radius:10px;padding:0 7px;font-size:11px}
.ui .dot{width:8px;height:8px;border-radius:50%}
.ui .main{padding:0 18px 18px;overflow:hidden}
.ui .top{height:56px;display:flex;align-items:center;gap:12px;border-bottom:1px solid #dfe4ee;margin:0 -18px 14px;padding:0 18px;background:#fff;box-shadow:0 1px 4px rgba(15,23,42,.08)}
.ui .search{flex:1;max-width:420px;height:32px;border:1px solid #cbd5e1;border-radius:16px;padding:6px 14px;color:#94a3b8;background:#f8fafc}
.ui .av{width:34px;height:34px;border-radius:50%;overflow:hidden;border:2px solid #fff;box-shadow:0 0 0 2px #60a5fa}
.ui .av img{width:100%;height:100%;object-fit:cover;display:block}
.ui .btn{padding:6px 14px;border-radius:6px;background:linear-gradient(180deg,#3b82f6,#2563eb);color:#fff;font-weight:600;box-shadow:0 1px 2px rgba(37,99,235,.5),inset 0 1px 0 rgba(255,255,255,.25)}
.ui .btn.ghost{background:#fff;color:#334155;border:1px solid #cbd5e1;box-shadow:none}
.ui .kpis{display:grid;grid-template-columns:repeat(4,1fr);gap:14px;margin-bottom:14px}
.ui .card{background:#fff;border-radius:12px;padding:14px;box-shadow:0 1px 3px rgba(15,23,42,.1),0 8px 24px rgba(15,23,42,.06);border:1px solid #e5e9f2}
.ui .kpi .v{font-size:26px;font-weight:700;letter-spacing:-.02em}
.ui .kpi .d{font-size:11px;padding:1px 6px;border-radius:9px;display:inline-block}
.ui .up{background:#dcfce7;color:#166534}.ui .down{background:#fee2e2;color:#991b1b}
.ui .bar{height:6px;border-radius:3px;background:#e5e9f2;margin-top:10px;overflow:hidden}
.ui .bar i{display:block;height:100%;border-radius:3px;background:linear-gradient(90deg,#34d399,#3b82f6)}
.ui .cols{display:grid;grid-template-columns:2fr 1fr;gap:14px}
.ui .chart{height:190px;display:flex;align-items:flex-end;gap:6px;padding-top:10px;border-bottom:1px solid #cbd5e1;background:repeating-linear-gradient(0deg,transparent 0 37px,#eef1f6 37px 38px)}
.ui .chart i{flex:1;border-radius:4px 4px 0 0;background:linear-gradient(180deg,#60a5fa,#2563eb);box-shadow:0 0 6px rgba(37,99,235,.35)}
.ui table{width:100%;border-collapse:collapse;font-size:12px;margin-top:8px}
.ui th{text-align:left;color:#64748b;font-weight:600;border-bottom:1px solid #e2e8f0;padding:6px 8px}
.ui td{padding:6px 8px;border-bottom:1px solid #f1f5f9}
.ui tr:nth-child(even) td{background:#f8fafc}
.ui .tag{padding:1px 8px;border-radius:10px;font-size:11px;border:1px solid}
.ui .item{display:flex;gap:10px;align-items:center;padding:7px 0;border-bottom:1px dashed #e2e8f0}
.ui .thumb{width:40px;height:40px;border-radius:8px;overflow:hidden;background:#0f172a;box-shadow:0 2px 6px rgba(0,0,0,.25)}
.ui .thumb img{width:100%;height:100%;display:block}
.ui .toast{position:absolute;right:24px;bottom:24px;width:280px;padding:12px 14px;border-radius:10px;background:rgba(15,23,42,.92);color:#fff;box-shadow:0 12px 40px rgba(15,23,42,.45);opacity:.96}
.ui h3{margin:0 0 6px;font-size:14px}
.ui .muted{color:#64748b;font-size:11px}
`;

const sections = {
  shadows() {
    let s = '';
    for (let i = 0; i < 96; i++) {
      const blur = [2, 4, 8, 12, 16, 24, 32, 48][i % 8];
      const r = [0, 4, 12, 42][(i >> 3) % 4];
      const c = hues[i % hues.length];
      let sh;
      switch (i % 6) {
        case 0: sh = `0 ${blur / 4}px ${blur}px rgba(0,0,0,.35)`; break;
        case 1: sh = `${blur / 3}px ${blur / 3}px ${blur}px ${blur / 8}px ${c}`; break;
        case 2: sh = `inset 0 0 ${blur}px ${c}`; break;
        case 3: sh = `0 1px 2px rgba(0,0,0,.3), 0 ${blur / 2}px ${blur}px rgba(0,0,0,.2), 0 0 0 1px rgba(0,0,0,.08)`; break;
        case 4: sh = `inset 0 2px ${blur / 2}px rgba(0,0,0,.4), 0 0 ${blur}px ${blur / 6}px ${c}`; break;
        default: sh = `0 0 0 ${1 + (i % 4)}px ${c}, 0 ${blur / 2}px ${blur * 1.5}px -${blur / 4}px rgba(0,0,0,.6)`;
      }
      s += `<div class=sh style="border-radius:${r}px;box-shadow:${sh}">${blur}px</div>`;
    }
    // A few large ones.
    for (let i = 0; i < 4; i++) s += `<div class=sh style="width:310px;height:170px;margin:30px;border-radius:${i * 14}px;box-shadow:0 20px ${40 + i * 20}px ${i * 4}px rgba(20,30,60,.45), inset 0 0 ${20 + i * 10}px ${hues[i * 3]}">large ${40 + i * 20}px</div>`;
    return ['Box shadows', s];
  },
  gradients() {
    let s = '';
    const stops = () => { const n = 2 + rnd(4); return Array.from({ length: n }, () => pick(hues)).join(','); };
    for (let i = 0; i < 48; i++) {
      let g;
      switch (i % 8) {
        case 0: g = `linear-gradient(${rnd(360)}deg,${stops()})`; break;
        case 1: g = `linear-gradient(${['to right', 'to bottom', '90deg', '180deg'][i % 4 >> 0]},${stops()})`; break;
        case 2: g = `radial-gradient(circle at ${20 + rnd(60)}% ${20 + rnd(60)}%,${stops()})`; break;
        case 3: g = `radial-gradient(ellipse farthest-corner,${stops()})`; break;
        case 4: g = `conic-gradient(from ${rnd(360)}deg at ${30 + rnd(40)}% ${30 + rnd(40)}%,${stops()},${pick(hues)})`; break;
        case 5: g = `repeating-linear-gradient(${rnd(180)}deg,${pick(hues)} 0 ${6 + rnd(10)}px,${pick(hues)} ${6 + rnd(10)}px ${20 + rnd(12)}px)`; break;
        case 6: g = `repeating-radial-gradient(circle,${pick(hues)} 0 8px,${pick(hues)} 8px 18px)`; break;
        default: g = `linear-gradient(${rnd(360)}deg,rgba(255,255,255,.7),rgba(255,255,255,0) 60%),repeating-conic-gradient(${pick(hues)} 0 20deg,${pick(hues)} 20deg 40deg)`;
      }
      s += `<div class=gr style="background:${g};border-radius:${[0, 10, 55][i % 3]}px"></div>`;
    }
    s += `<div class=gr style="width:100%;height:160px;background:linear-gradient(115deg,#0f172a,#3b82f6 40%,#f472b6 75%,#fde68a)"></div>`;
    s += `<div class=gr style="width:100%;height:160px;background:radial-gradient(circle at 30% 40%,#fff,#60a5fa 30%,#1e3a8a 70%,#020617)"></div>`;
    return ['Gradients', s];
  },
  borders() {
    let s = '';
    const styles = ['solid', 'dashed', 'dotted', 'double', 'groove', 'ridge', 'inset', 'outset'];
    for (let i = 0; i < 112; i++) {
      const st = styles[i % 8];
      const w = [1, 2, 3, 5, 8, 12][(i >> 3) % 6];
      const r = [0, 6, 16, 35][(i >> 2) % 4];
      const c = hues[(i * 5) % hues.length];
      let b = `border:${w}px ${st} ${c}`;
      if (i % 7 == 3) b = `border-style:${st};border-width:${w}px ${w * 2}px ${w}px ${Math.max(1, w / 2)}px;border-color:${c} ${hues[(i + 4) % 16]} ${hues[(i + 8) % 16]} ${hues[(i + 12) % 16]}`;
      if (i % 11 == 5) b += `;border-radius:${r}px ${r * 2}px / ${r * 2}px ${r}px`; else b += `;border-radius:${r}px`;
      s += `<div class=bd style="${b}">${w}px ${st}</div>`;
    }
    return ['Borders', s];
  },
  clips() {
    let s = '';
    for (let i = 0; i < 36; i++) {
      const r = [0, 8, 20, 60][i % 4];
      const inner = i % 3 == 0
        ? `<img src="ASSETS/${imgs[i % imgs.length]}.png"><div class=cap>${sentence(3)}</div>`
        : i % 3 == 1
          ? `<div style="width:260px;height:160px;margin:-20px;background:linear-gradient(${i * 37}deg,${pick(hues)},${pick(hues)})"></div><div class=cap>${sentence(3)}</div>`
          : `<div style="padding:8px;width:280px">${sentence(40)}</div><div style="position:absolute;right:-20px;top:-20px;width:70px;height:70px;border-radius:50%;background:${pick(hues)};overflow:hidden"><div style="width:100px;height:30px;margin-top:30px;background:rgba(255,255,255,.6)"></div></div>`;
      s += `<div class=cl style="border-radius:${r}px${i % 5 == 4 ? ';border:4px solid ' + pick(hues) : ''}">${inner}</div>`;
    }
    // Nested rounded clips.
    for (let i = 0; i < 6; i++) s += `<div class=cl style="width:320px;height:150px;border-radius:30px;background:${hues[i]}"><div style="overflow:hidden;border-radius:24px;margin:12px;height:126px;background:#fff"><div style="overflow:hidden;border-radius:50%;width:140px;height:140px;margin:-10px 0 0 30px;background:repeating-linear-gradient(45deg,${hues[i + 5]} 0 10px,#fff 10px 20px)"><div style="margin:50px 0 0 -10px;width:200px">${sentence(12)}</div></div></div></div>`;
    return ['Overflow clips', s];
  },
  opacity() {
    let s = '';
    for (let i = 0; i < 16; i++) {
      const o = [0.9, 0.7, 0.5, 0.35][i % 4];
      s += `<div class=op style="opacity:${o};background:${hues[i]}">${sentence(5)}<div style="opacity:.8;background:#fff;color:#223">${sentence(4)}<div style="opacity:.6;background:${hues[(i + 6) % 16]};color:#fff;border-radius:8px">${sentence(4)}<div style="opacity:.5;background:#000;border-radius:8px">${sentence(3)}</div></div></div></div>`;
    }
    s += `<div style="opacity:.85;width:100%;height:150px;background:linear-gradient(90deg,#1e3a8a,#be185d);padding:14px;color:#fff;font-size:22px"><div style="opacity:.7;background:#fff;color:#111;padding:10px;border-radius:12px;width:60%">${sentence(14)}</div></div>`;
    return ['Opacity groups', s];
  },
  transforms() {
    let s = '';
    for (let i = 0; i < 40; i++) {
      const t = [`rotate(${(i * 13) % 90 - 45}deg)`, `scale(${0.6 + (i % 5) * 0.2})`, `rotate(${i * 7}deg) scale(${0.8 + (i % 3) * 0.2})`, `skewX(${(i % 7) * 5 - 15}deg)`, `translate(${i % 9}px,${i % 5}px) rotate(${i % 2 ? 3 : -3}deg)`][i % 5];
      s += `<div class=tfw><div class=tf style="transform:${t};border-color:${hues[i % 16]}">${sentence(6)}</div></div>`;
    }
    s += `<div class=tfw style="width:420px;height:260px"><div class=tf style="width:300px;height:170px;transform:rotate(-8deg);background:linear-gradient(135deg,#fde68a,#f472b6);font-size:14px">${sentence(30)}</div></div>`;
    s += `<div class=tfw style="width:420px;height:260px"><div class=tf style="width:150px;height:90px;transform:scale(2.2) rotate(4deg);font-size:9px"><img src="ASSETS/emblem.png" style="width:30px;height:30px;float:left;margin-right:4px">${sentence(16)}</div></div>`;
    return ['Transforms', s];
  },
  // Scale and translation only (zoomed panels, hover and press effects).
  scaled() {
    let s = `<div style="transform:scale(1.25);transform-origin:0 0;width:1060px;height:540px;margin:0 270px 150px 0;display:flex;flex-wrap:wrap;gap:14px;align-content:flex-start">`;
    for (let i = 0; i < 16; i++) {
      s += `<div style="width:250px;height:120px;background:#fff;border:1px solid #cbd5e1;border-left:4px solid ${hues[i]};border-radius:10px;box-shadow:0 2px 10px rgba(0,0,0,.25);padding:10px;overflow:hidden"><b style="display:block;background:linear-gradient(90deg,${hues[(i + 5) % 16]},${hues[(i + 9) % 16]});color:#fff;border-radius:6px;padding:2px 8px">${sentence(2)}</b>${sentence(7)}<div style="height:8px;border-radius:4px;background:#e5e9f2;margin-top:8px;overflow:hidden"><i style="display:block;height:100%;width:${30 + i * 4}%;background:${hues[i]}"></i></div></div>`;
    }
    s += `</div>`;
    for (let i = 0; i < 8; i++) s += `<div class=tfw><div class=tf style="transform:scale(${[0.75, 0.9, 1.1, 1.3][i % 4]});border-color:${hues[i * 2]}">${sentence(6)}</div></div>`;
    return ['Scaled content', s];
  },
  filters() {
    let s = '';
    const fs_ = ['blur(2px)', 'blur(6px)', 'drop-shadow(4px 4px 6px rgba(0,0,0,.6))', 'grayscale(1)', 'hue-rotate(120deg)', 'brightness(1.4) contrast(1.2)', 'sepia(.8)', 'invert(1)', 'saturate(2.5)', 'opacity(.5)', 'drop-shadow(0 0 10px #f0f) blur(1px)', 'contrast(.5) blur(3px)'];
    for (let i = 0; i < 24; i++) {
      s += `<div class=fl style="filter:${fs_[i % fs_.length]};background:linear-gradient(${i * 31}deg,${hues[i % 16]},${hues[(i + 7) % 16]});border-radius:${i % 2 ? 14 : 0}px"><img src="ASSETS/${imgs[i % imgs.length]}.png" style="width:64px;height:64px;float:right">${fs_[i % fs_.length]}</div>`;
    }
    return ['Filters', s];
  },
  backdrop() {
    let s = `<div style="position:relative;width:100%;height:420px;background:url(ASSETS/ship.png) 0 0/160px 160px,linear-gradient(45deg,#f472b6,#60a5fa)">`;
    for (let i = 0; i < 10; i++) s += `<div style="position:absolute;left:${20 + i * 130}px;top:${30 + (i % 3) * 110}px;width:180px;height:120px;border-radius:16px;padding:10px;color:#fff;background:rgba(255,255,255,.18);border:1px solid rgba(255,255,255,.5);backdrop-filter:${['blur(8px)', 'blur(16px) saturate(1.6)', 'grayscale(1)', 'blur(4px) brightness(.7)'][i % 4]}">${sentence(8)}</div>`;
    return ['Backdrop filters', s + '</div>'];
  },
  text() {
    let s = '';
    const fams = ['"Segoe UI",sans-serif', 'Georgia,serif', 'Consolas,monospace', 'Arial,sans-serif', '"Times New Roman",serif', 'Verdana,sans-serif'];
    for (let i = 0; i < 24; i++) {
      const size = [10, 11, 12, 13, 14, 16, 18, 22, 28, 36, 48][i % 11];
      const deco = ['', 'text-decoration:underline', 'text-decoration:line-through', 'text-decoration:underline wavy #e11', 'text-decoration:underline dotted', 'text-decoration:underline overline double #06c', 'text-decoration:underline dashed 2px'][i % 7];
      const shadow = ['', 'text-shadow:1px 1px 0 rgba(0,0,0,.35)', 'text-shadow:0 2px 4px rgba(0,0,0,.5)', 'text-shadow:0 0 8px #0af,0 0 2px #fff', ''][i % 5];
      const n = Math.max(6, Math.round(2600 / (size * size) * 6));
      const dark = i % 4 == 3;
      s += `<div class=tx style="font:${i % 3 == 2 ? 'italic ' : ''}${i % 4 == 1 ? 700 : 400} ${size}px/1.35 ${fams[i % fams.length]};color:${dark ? '#f8fafc' : hues[(i * 3) % 16]};${dark ? 'background:#111827;padding:8px;' : ''}${shadow}"><p style="${deco}">${sentence(n)}</p><p>${sentence(n)} <b>${sentence(3)}</b> <i>${sentence(3)}</i> <u>${sentence(2)}</u> <s>${sentence(2)}</s></p></div>`;
    }
    return ['Text', s];
  },
  images() {
    let s = '';
    for (let i = 0; i < 40; i++) {
      const w = [24, 32, 48, 64, 96, 128, 180, 250][i % 8];
      s += `<img class=im src="ASSETS/${imgs[i % imgs.length]}.png" style="width:${w}px;height:${i % 5 == 2 ? w * 0.6 : w}px${i % 4 == 1 ? ';border-radius:50%' : i % 4 == 3 ? ';border-radius:12px;object-fit:cover' : ''}${i % 9 == 7 ? ';image-rendering:pixelated' : ''}">`;
    }
    for (let i = 0; i < 12; i++) {
      const bg = [
        `url(ASSETS/${icons[i % 6]}.png) repeat`,
        `url(ASSETS/${icons[i % 6]}.png) 0 0/24px 24px repeat`,
        `url(ASSETS/${imgs[i]}.png) center/cover no-repeat`,
        `url(ASSETS/${icons[i % 6]}.png) space, linear-gradient(#fff,#cde)`,
        `url(ASSETS/${icons[i % 6]}.png) 5px 7px/40px 30px round`,
        `url(ASSETS/${imgs[i]}.png) center/contain no-repeat,url(ASSETS/${icons[i % 6]}.png) 0 0/16px repeat`,
      ][i % 6];
      s += `<div class=im style="width:310px;height:150px;background:${bg};border-radius:${i % 2 ? 18 : 0}px"></div>`;
    }
    return ['Images', s];
  },
  ui() {
    let s = `<div class=side><div class=brand><i></i>Nimbus</div>`;
    const navs = ['Overview', 'Analytics', 'Customers', 'Orders', 'Inventory', 'Campaigns', 'Reports', 'Billing', 'Integrations', 'Settings'];
    navs.forEach((n, i) => { s += `<div class="nav${i == 1 ? ' on' : ''}"><span class=dot style="background:${hues[i]}"></span>${n}${i % 4 == 2 ? `<b>${3 + i}</b>` : ''}</div>`; });
    s += `<div class=card style="margin-top:18px;background:rgba(255,255,255,.06);border-color:rgba(255,255,255,.12);color:#e2e8f0;box-shadow:none"><h3>Storage</h3><div class=muted style="color:#94a3b8">71% of 200 GB used</div><div class=bar style="background:rgba(255,255,255,.15)"><i style="width:71%"></i></div></div></div>`;
    s += `<div class=main><div class=top><div class=search>Search orders, customers, reports</div><span class="btn ghost">Export</span><span class=btn>New report</span>`;
    for (let i = 0; i < 3; i++) s += `<div class=av><img src="ASSETS/${imgs[i + 4]}.png"></div>`;
    s += `</div><div class=kpis>`;
    const kp = [['Revenue', '$128,430', '+12.4%', 1], ['Orders', '3,912', '+4.1%', 1], ['Refunds', '87', '-2.3%', 0], ['Conversion', '3.74%', '+0.6%', 1]];
    kp.forEach(([n, val, d, up], i) => { s += `<div class="card kpi"><div class=muted>${n}</div><div class=v>${val}</div><span class="d ${up ? 'up' : 'down'}">${d}</span> <span class=muted>vs last month</span><div class=bar><i style="width:${40 + i * 15}%"></i></div></div>`; });
    s += `</div><div class=cols><div><div class=card><h3>Revenue by week</h3><div class=muted>${sentence(9)}</div><div class=chart>`;
    for (let i = 0; i < 26; i++) s += `<i style="height:${20 + ((i * 37) % 75)}%"></i>`;
    s += `</div></div><div class=card style="margin-top:14px"><h3>Recent orders</h3><table><tr><th>Order</th><th>Customer</th><th>Status</th><th>Items</th><th>Total</th></tr>`;
    const st = [['Paid', '#166534', '#dcfce7'], ['Pending', '#92400e', '#fef3c7'], ['Refunded', '#991b1b', '#fee2e2'], ['Shipped', '#1e40af', '#dbeafe']];
    for (let i = 0; i < 9; i++) { const t = st[i % 4]; s += `<tr><td>#${10480 + i * 7}</td><td>${sentence(2)}</td><td><span class=tag style="color:${t[1]};background:${t[2]};border-color:${t[1]}">${t[0]}</span></td><td>${1 + (i * 3) % 7}</td><td>$${(40 + i * 23.5).toFixed(2)}</td></tr>`; }
    s += `</table></div></div><div><div class=card><h3>Top products</h3>`;
    for (let i = 0; i < 7; i++) s += `<div class=item><div class=thumb><img src="ASSETS/${imgs[i]}.png"></div><div><div><b>${sentence(2)}</b></div><div class=muted>${sentence(4)}</div></div><div style="margin-left:auto;font-weight:700">$${(19 + i * 12.25).toFixed(2)}</div></div>`;
    s += `</div><div class=card style="margin-top:14px;background:linear-gradient(135deg,#312e81,#be185d);color:#fff;border:0"><h3>Upgrade to Pro</h3><div style="opacity:.85">${sentence(14)}</div><div style="margin-top:10px"><span class="btn ghost">Learn more</span></div></div></div></div>`;
    s += `<div class=toast><b>Export finished</b><div style="opacity:.8;font-size:12px">${sentence(8)}</div></div></div>`;
    return ['Realistic UI', s, 'ui'];
  },
};

function page(names, assets) {
  seed = 7;
  let body = '';
  for (const n of names) {
    const [title, html, cls] = sections[n]();
    body += `<h2>${title}</h2><section${cls ? ` class=${cls} style="position:relative"` : ''}>${html}</section>\n`;
  }
  return `<!doctype html>\n<html><head><meta charset=utf-8><title>Paint / raster stress</title><style>${css}</style></head><body>\n${body}</body></html>\n`.replaceAll('ASSETS', assets);
}

const combined = ['shadows', 'gradients', 'borders', 'clips', 'opacity', 'transforms', 'scaled', 'filters', 'text', 'images', 'ui'];
fs.mkdirSync(path.join(root, 'tests/bench'), { recursive: true });
fs.writeFileSync(path.join(root, 'tests/bench/paint-stress.html'), page(combined, '../pages/assets'));
const split = process.argv.indexOf('--split');
if (split > 0) {
  const dir = process.argv[split + 1];
  fs.mkdirSync(dir, { recursive: true });
  const abs = path.relative(path.resolve(dir), path.join(root, 'tests/pages/assets')).replaceAll('\\', '/');
  for (const n of Object.keys(sections)) fs.writeFileSync(path.join(dir, `paint-${n}.html`), page([n], abs));
}
