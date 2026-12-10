// Generates the procedural PNG icons used by tests/pages/destiny2-inventory.html.
// Pure Node (zlib only). Run: node tools/gen-icons.mjs

import { deflateSync } from "node:zlib";
import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const outDir = join(dirname(fileURLToPath(import.meta.url)), "..", "tests", "pages", "assets");
mkdirSync(outDir, { recursive: true });

const crcTable = new Uint32Array(256).map((_, n) => {
  let c = n;
  for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
  return c >>> 0;
});
function crc32(buf) {
  let c = 0xffffffff;
  for (const b of buf) c = crcTable[(c ^ b) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}
function chunk(type, data) {
  const len = Buffer.alloc(4);
  len.writeUInt32BE(data.length);
  const td = Buffer.concat([Buffer.from(type, "ascii"), data]);
  const crc = Buffer.alloc(4);
  crc.writeUInt32BE(crc32(td));
  return Buffer.concat([len, td, crc]);
}
function png(w, h, pixel) {
  const raw = Buffer.alloc((w * 4 + 1) * h);
  for (let y = 0; y < h; y++) {
    raw[y * (w * 4 + 1)] = 0;
    for (let x = 0; x < w; x++) {
      const [r, g, b, a] = pixel(x, y);
      const o = y * (w * 4 + 1) + 1 + x * 4;
      raw[o] = r; raw[o + 1] = g; raw[o + 2] = b; raw[o + 3] = a;
    }
  }
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(w, 0);
  ihdr.writeUInt32BE(h, 4);
  ihdr[8] = 8; ihdr[9] = 6; ihdr[10] = 0; ihdr[11] = 0; ihdr[12] = 0;
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk("IHDR", ihdr),
    chunk("IDAT", deflateSync(raw)),
    chunk("IEND", Buffer.alloc(0)),
  ]);
}

const hex = (s) => [parseInt(s.slice(1, 3), 16), parseInt(s.slice(3, 5), 16), parseInt(s.slice(5, 7), 16)];
const mix = (a, b, t) => a.map((v, i) => Math.round(v + (b[i] - v) * t));
const rarity = {
  exotic: hex("#ceae33"),
  legendary: hex("#522f65"),
  rare: hex("#5076a3"),
  uncommon: hex("#366f42"),
  common: hex("#c3bcb4"),
};

// An item icon: rarity-tinted gradient, a frame, and a glyph made of simple shapes.
function itemIcon(name, tier, glyph, accent) {
  const base = rarity[tier];
  const acc = hex(accent);
  const size = 96;
  const buf = png(size, size, (x, y) => {
    const t = (x + y) / (2 * size);
    let c = mix(mix(base, [10, 10, 14], 0.35), base, t);
    const cx = x - size / 2, cy = y - size / 2;
    const r = Math.hypot(cx, cy);
    let on = false;
    switch (glyph) {
      case "ring": on = r > 22 && r < 30; break;
      case "diamond": on = Math.abs(cx) + Math.abs(cy) < 26; break;
      case "cross": on = (Math.abs(cx) < 6 && Math.abs(cy) < 30) || (Math.abs(cy) < 6 && Math.abs(cx) < 30); break;
      case "bars": on = Math.abs(cy) < 28 && (Math.floor((x + 4) / 12) % 2 === 0) && Math.abs(cx) < 30; break;
      case "chevron": on = Math.abs(Math.abs(cx) - (cy + 14)) < 7 && cy > -14 && cy < 22; break;
      case "dot": on = r < 16; break;
      case "triangle": on = cy > -26 && cy < 22 && Math.abs(cx) < (cy + 26) * 0.6; break;
      case "helmet": on = (r < 28 && cy < 6) || (Math.abs(cx) < 18 && cy >= 6 && cy < 24); break;
      default: on = false;
    }
    if (on) c = mix(c, acc, 0.85);
    if (x < 3 || y < 3 || x >= size - 3 || y >= size - 3) c = mix(base, [255, 255, 255], 0.35);
    return [...c, 255];
  });
  writeFileSync(join(outDir, name + ".png"), buf);
}

const icons = [
  ["ace-of-spades", "exotic", "ring", "#f4f0e6"],
  ["fatebringer", "legendary", "diamond", "#e8c7ff"],
  ["mida-multi-tool", "exotic", "chevron", "#fff7c9"],
  ["vigilance-wing", "legendary", "triangle", "#ffe0f4"],
  ["sunshot", "exotic", "dot", "#ff8a3d"],
  ["the-messenger", "legendary", "bars", "#cfe8ff"],
  ["gjallarhorn", "exotic", "cross", "#ffd27a"],
  ["hothead", "legendary", "dot", "#ff6a3d"],
  ["blue-scout", "rare", "chevron", "#d6ecff"],
  ["green-sidearm", "uncommon", "diamond", "#d9ffd6"],
  ["helmet", "legendary", "helmet", "#efe6ff"],
  ["gauntlets", "legendary", "bars", "#efe6ff"],
  ["chest", "exotic", "triangle", "#fff2b5"],
  ["legs", "legendary", "cross", "#efe6ff"],
  ["cloak", "rare", "chevron", "#d6ecff"],
  ["ghost", "legendary", "ring", "#ffffff"],
  ["sparrow", "rare", "triangle", "#d6ecff"],
  ["ship", "common", "diamond", "#3c3c3c"],
];
for (const i of icons) itemIcon(...i);

// Emblem: 474x96 banner with diagonal stripes.
writeFileSync(join(outDir, "emblem.png"), png(474, 96, (x, y) => {
  const t = x / 474;
  let c = mix(hex("#1d2c3a"), hex("#3f6f8f"), t);
  if (((x + y * 2) >> 4) % 5 === 0) c = mix(c, [255, 255, 255], 0.12);
  if (x > 8 && x < 88 && y > 8 && y < 88) c = mix(hex("#d8c27a"), hex("#7a5a22"), (y - 8) / 80);
  return [...c, 255];
}));

// Element icons: 16x16 discs.
for (const [name, col] of [["solar", "#f0631e"], ["arc", "#7aecf3"], ["void", "#b185df"], ["kinetic", "#ffffff"], ["strand", "#35e366"], ["stasis", "#4d88ff"]]) {
  const c = hex(col);
  writeFileSync(join(outDir, `element-${name}.png`), png(16, 16, (x, y) => {
    const r = Math.hypot(x - 7.5, y - 7.5);
    return r < 7 ? [...c, 255] : [0, 0, 0, 0];
  }));
}
console.log("icons written to", outDir);
