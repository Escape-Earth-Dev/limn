// Minimal PNG decode/encode (8-bit RGB/RGBA/gray, non-interlaced) using zlib.

import { inflateSync, deflateSync } from "node:zlib";
import { readFileSync, writeFileSync } from "node:fs";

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

export function decodePng(buf) {
  let p = 8, w = 0, h = 0, colorType = 0, bitDepth = 0;
  const idat = [];
  while (p < buf.length) {
    const len = buf.readUInt32BE(p);
    const type = buf.toString("ascii", p + 4, p + 8);
    const data = buf.subarray(p + 8, p + 8 + len);
    if (type === "IHDR") {
      w = data.readUInt32BE(0); h = data.readUInt32BE(4);
      bitDepth = data[8]; colorType = data[9];
    } else if (type === "IDAT") idat.push(data);
    p += 12 + len;
  }
  if (bitDepth !== 8) throw new Error("only 8-bit PNGs supported");
  const ch = { 0: 1, 2: 3, 4: 2, 6: 4 }[colorType];
  const raw = inflateSync(Buffer.concat(idat));
  const stride = w * ch;
  const out = Buffer.alloc(w * h * 4);
  let prev = Buffer.alloc(stride);
  for (let y = 0; y < h; y++) {
    const f = raw[y * (stride + 1)];
    const line = Buffer.from(raw.subarray(y * (stride + 1) + 1, (y + 1) * (stride + 1)));
    for (let i = 0; i < stride; i++) {
      const a = i >= ch ? line[i - ch] : 0;
      const b = prev[i];
      const c = i >= ch ? prev[i - ch] : 0;
      let v = line[i];
      switch (f) {
        case 1: v += a; break;
        case 2: v += b; break;
        case 3: v += (a + b) >> 1; break;
        case 4: { const pa = Math.abs(b - c), pb = Math.abs(a - c), pc = Math.abs(a + b - 2 * c); v += pa <= pb && pa <= pc ? a : pb <= pc ? b : c; break; }
      }
      line[i] = v & 0xff;
    }
    for (let x = 0; x < w; x++) {
      const o = (y * w + x) * 4;
      if (ch === 1) { out[o] = out[o + 1] = out[o + 2] = line[x]; out[o + 3] = 255; }
      else if (ch === 2) { out[o] = out[o + 1] = out[o + 2] = line[x * 2]; out[o + 3] = line[x * 2 + 1]; }
      else if (ch === 3) { out[o] = line[x * 3]; out[o + 1] = line[x * 3 + 1]; out[o + 2] = line[x * 3 + 2]; out[o + 3] = 255; }
      else { line.copy(out, o, x * 4, x * 4 + 4); }
    }
    prev = line;
  }
  return { width: w, height: h, data: out };
}

export function encodePng(img) {
  const { width: w, height: h, data } = img;
  const raw = Buffer.alloc((w * 4 + 1) * h);
  for (let y = 0; y < h; y++) {
    raw[y * (w * 4 + 1)] = 0;
    data.copy(raw, y * (w * 4 + 1) + 1, y * w * 4, (y + 1) * w * 4);
  }
  const chunk = (type, d) => {
    const len = Buffer.alloc(4); len.writeUInt32BE(d.length);
    const td = Buffer.concat([Buffer.from(type, "ascii"), d]);
    const crc = Buffer.alloc(4); crc.writeUInt32BE(crc32(td));
    return Buffer.concat([len, td, crc]);
  };
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4); ihdr[8] = 8; ihdr[9] = 6;
  return Buffer.concat([Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]), chunk("IHDR", ihdr), chunk("IDAT", deflateSync(raw)), chunk("IEND", Buffer.alloc(0))]);
}

export const readPng = (path) => decodePng(readFileSync(path));
export const writePng = (path, img) => writeFileSync(path, encodePng(img));

export function crop(img, x, y, w, h) {
  const out = { width: w, height: h, data: Buffer.alloc(w * h * 4, 255) };
  for (let yy = 0; yy < h; yy++) {
    const sy = y + yy;
    if (sy < 0 || sy >= img.height) continue;
    for (let xx = 0; xx < w; xx++) {
      const sx = x + xx;
      if (sx < 0 || sx >= img.width) continue;
      img.data.copy(out.data, (yy * w + xx) * 4, (sy * img.width + sx) * 4, (sy * img.width + sx) * 4 + 4);
    }
  }
  return out;
}

/// Side by side [a | b | diff] with optional integer zoom.
export function sideBySide(a, b, zoom = 1) {
  const w = Math.max(a.width, b.width), h = Math.max(a.height, b.height);
  const gap = 4;
  const outW = (w * 3 + gap * 2) * zoom, outH = h * zoom;
  const out = { width: outW, height: outH, data: Buffer.alloc(outW * outH * 4, 255) };
  const put = (img, ox, fn) => {
    for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
      const px = fn(x, y);
      for (let zy = 0; zy < zoom; zy++) for (let zx = 0; zx < zoom; zx++) {
        const o = (((y * zoom + zy) * outW) + (ox + x) * zoom + zx) * 4;
        out.data[o] = px[0]; out.data[o + 1] = px[1]; out.data[o + 2] = px[2]; out.data[o + 3] = 255;
      }
    }
  };
  const get = (img, x, y) => (x < img.width && y < img.height) ? img.data.subarray((y * img.width + x) * 4, (y * img.width + x) * 4 + 4) : [255, 255, 255, 255];
  put(a, 0, (x, y) => get(a, x, y));
  put(b, w + gap, (x, y) => get(b, x, y));
  put(a, 2 * (w + gap), (x, y) => {
    const p = get(a, x, y), q = get(b, x, y);
    const d = Math.max(Math.abs(p[0] - q[0]), Math.abs(p[1] - q[1]), Math.abs(p[2] - q[2]));
    return d < 8 ? [255, 255, 255] : [255, 255 - Math.min(255, d * 2), 255 - Math.min(255, d * 2)];
  });
  return out;
}

/// Mean absolute difference (0..255) and fraction of differing pixels (> 32).
export function diffStats(a, b) {
  const w = Math.min(a.width, b.width), h = Math.min(a.height, b.height);
  let sum = 0, bad = 0;
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    const i = (y * a.width + x) * 4, j = (y * b.width + x) * 4;
    const d = Math.max(Math.abs(a.data[i] - b.data[j]), Math.abs(a.data[i + 1] - b.data[j + 1]), Math.abs(a.data[i + 2] - b.data[j + 2]));
    sum += d;
    if (d > 32) bad++;
  }
  return { mean: sum / (w * h), badFraction: bad / (w * h) };
}

if (process.argv[1] && process.argv[1].endsWith("png.mjs")) {
  // node tools/png.mjs <ref.png> <ours.png> <out.png> [x y w h] [zoom]
  const [refPath, oursPath, outPath, x = "0", y = "0", w = "800", h = "600", zoom = "1"] = process.argv.slice(2);
  const a = crop(readPng(refPath), +x, +y, +w, +h);
  const b = crop(readPng(oursPath), +x, +y, +w, +h);
  writePng(outPath, sideBySide(a, b, +zoom));
  console.log(diffStats(a, b));
}
