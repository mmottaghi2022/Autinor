#!/usr/bin/env node
/**
 * lcd-pack-render.js -- draw a PK01 pack on the PC the way firmware/app/layout.c draws it.
 *
 *   node tools/lcd-pack-render.js <pack.bin> [out.png] [--dat=12|10]
 *
 * The panel is a slow one-way debugging channel. This renders the same elements with the same
 * arithmetic (fit factor, alignment, text shrink, FNT1 glyph bits) into a PNG, so a layout bug is
 * visible in seconds on the PC instead of a flash + grab round trip.
 *
 * --dat selects where the glyph bitmaps are read from:
 *   10 = what font.c does today  (m->dataOff = 10 + count) - the FNT1 header is
 *        "FNT1" slot cw ch bpp u16 count = 10 bytes and the codes start at byte 10
 *   12 = the old, buggy offset (bitmaps shifted by two bytes), kept for comparing against old packs
 */
'use strict';
const fs = require('fs');
const zlib = require('zlib');

const file = process.argv[2];
if (!file) { console.error('usage: lcd-pack-render.js <pack.bin> [out.png] [--dat=12|10]'); process.exit(2); }
const out = (process.argv[3] && process.argv[3].charAt(0) !== '-') ? process.argv[3] : 'panel-pack.png';
const dat = (process.argv.find(function (a) { return a.indexOf('--dat=') === 0; }) || '--dat=10').slice(6) | 0;

const W = 854, H = 480;
const b = fs.readFileSync(file);
function u8(p) { return b[p]; }
function u16(p) { return b[p] | (b[p + 1] << 8); }
function u32(p) { return (b[p] | (b[p + 1] << 8) | (b[p + 2] << 16) | (b[p + 3] << 24)) >>> 0; }
function str(p, n) { let s = ''; for (let i = 0; i < n; i++) s += String.fromCharCode(b[p + i]); return s; }
const PACK_MAGIC = str(0, 4);
if (PACK_MAGIC !== 'PK01' && PACK_MAGIC !== 'PK02') { console.error('not a PK01/PK02 pack'); process.exit(1); }
/* PK01 = u16 object length (the 64 KB cap), PK02 = u32 length */
const LENB = (PACK_MAGIC === 'PK02') ? 4 : 2;

/* 0x00BBGGRR, as board.h defines them */
const PALRGB = [0x000000, 0xFFFFFF, 0xFFA500, 0x00FF00, 0xFF0000, 0x0000FF];
function pal(i) { return (i < PALRGB.length) ? PALRGB[i] : 0x000000; }   /* PAL_NONE -> black, like PAL_Color() */

const fb = Buffer.alloc(W * H * 3, 0);
function px(x, y, rgb) {
  if (x < 0 || y < 0 || x >= W || y >= H) return;
  const o = (y * W + x) * 3;
  fb[o] = (rgb >> 16) & 255; fb[o + 1] = (rgb >> 8) & 255; fb[o + 2] = rgb & 255;
}
function fill(x, y, w, h, rgb) {
  for (let j = 0; j < h; j++) for (let i = 0; i < w; i++) px(x + i, y + j, rgb);
}

const fonts = {}, layouts = [], mapRows = [], bgs = {};
{
  const n = u8(4);
  let p = 5;
  for (let i = 0; i < n; i++) {
    const len = (LENB === 4) ? u32(p + 1) : u16(p + 1), s = p + 1 + LENB, e = s + len, magic = str(s, 4);
    if (magic === 'FNT1') {
      const slot = u8(s + 4), cw = u8(s + 5), ch = u8(s + 6), cnt = u16(s + 8);
      const codes = [];
      for (let k = 0; k < cnt; k++) codes.push(u8(s + 10 + k));
      fonts[slot] = { cw: cw, ch: ch, count: cnt, codes: codes, data: s + dat + cnt, end: e };
    } else if (magic === 'LYT1') {
      const cnt = u8(s + 6), bg = u8(s + 5);
      let q = s + 7;
      const els = [];
      for (let k = 0; k < cnt; k++) {
        els.push({
          type: u8(q), x: u16(q + 1), y: u16(q + 3), w: u16(q + 5), h: u16(q + 7),
          font: u8(q + 9), align: u8(q + 10), valign: u8(q + 11), fg: u8(q + 12),
          bg: u8(q + 13), size: u8(q + 14), arrow: u8(q + 15), text: ''
        });
        q += 16;
      }
      for (let k = 0; k < cnt; k++) {
        if (els[k].type === 1 || els[k].type === 7) {
          let l = 0; while (q + l < e && b[q + l] !== 0) l++;
          els[k].text = str(q, l);
          q += l + 1;
        }
      }
      layouts.push({ idx: u8(s + 4), bg: bg, els: els });
    } else if (magic === 'MAP1') {
      const cnt = u8(s + 4);
      let q = s + 5;
      for (let r = 0; r < cnt; r++) {
        const crep = u8(q), fmt = u8(q + 1), sl = u8(q + 2);
        mapRows.push({ crep: crep, fmt: fmt, label: str(q + 3, sl) });
        q += 3 + sl;
      }
    } else if (magic === 'BGD1') {
      bgs[u8(s + 4)] = { w: u16(s + 5), h: u16(s + 7), fmt: u8(s + 9), s: s + 10, e: e };
    }
    p = e;
  }
}
const d = layouts[0];
if (!d) { console.error('no LYT1 in the pack'); process.exit(1); }

/* The design's background object, decoded exactly as layout.c bg_draw does it. Without this the spec image
   showed only the palette colour instead of the picture, so a pack's background could never be checked
   before flashing. Colours are the node's 0x00BBGGRR words - the same form pal() hands to fill(). */
function drawBg(o) {
  if (!o) return;
  if (o.fmt === 0) {
    fill(0, 0, W, H, (b[o.s] | (b[o.s + 1] << 8) | (b[o.s + 2] << 16) | (b[o.s + 3] << 24)) >>> 0);
    return;
  }
  if (o.fmt === 1) {                                  /* (u16 run, u32 colour) per line */
    let q = o.s;
    for (let y = 0; y < Math.min(o.h, H); y++) {
      let x = 0;
      while (x < o.w && q + 6 <= o.e) {
        const run = u16(q);
        const col = (b[q + 2] | (b[q + 3] << 8) | (b[q + 4] << 16) | (b[q + 5] << 24)) >>> 0;
        q += 6;
        for (let k = 0; k < run && x < o.w; k++, x++) px(x, y, col);
      }
    }
    return;
  }
  if (o.fmt === 2) {                                  /* 16 colours, 2 px per byte, even-padded rows */
    const pal4 = [];
    for (let j = 0; j < 16; j++) {
      const p0 = o.s + j * 4;
      pal4.push((b[p0] | (b[p0 + 1] << 8) | (b[p0 + 2] << 16) | (b[p0 + 3] << 24)) >>> 0);
    }
    const rw = (((o.w + 1) >> 1) + 1) & ~1;
    for (let y = 0; y < Math.min(o.h, H); y++) {
      for (let x = 0; x < Math.min(o.w, W); x++) {
        const byte = b[o.s + 64 + y * rw + (x >> 1)];
        px(x, y, pal4[(x & 1) ? (byte & 15) : (byte >> 4)]);
      }
    }
    return;
  }
  if (o.fmt === 3) {                                  /* 24-bit raw, three bytes per pixel: B, G, R */
    const nw = Math.min(o.w, W), nh = Math.min(o.h, H);
    for (let y = 0; y < nh; y++) {
      for (let x = 0; x < nw; x++) {
        const q = o.s + (y * o.w + x) * 3;
        if (q + 2 >= o.e) return;
        /* the pack carries B, G, R (what LCD_Pixel puts on the bus); px() wants 0xRRGGBB */
        px(x, y, (b[q + 2] << 16) | (b[q + 1] << 8) | b[q]);
      }
    }
  }
}

fill(0, 0, W, H, pal(d.bg));
drawBg(bgs[d.idx]);

/* the design's extent -> fit factor, exactly as LAYOUT_Render */
let bw = 0, bh = 0;
for (const e of d.els) { bw = Math.max(bw, e.x + e.w); bh = Math.max(bh, e.y + e.h); }
let fit = 256, ox = 0, oy = 0;
if (bw && bh && (bw > W || bh > H)) {
  const fx = Math.floor(W * 256 / bw), fy = Math.floor(H * 256 / bh);
  fit = Math.min(fx, fy); if (fit < 32) fit = 32;
  ox = Math.floor((W - Math.floor(bw * fit / 256)) / 2);
  oy = Math.floor((H - Math.floor(bh * fit / 256)) / 2);
}
function scaleEl(s) {
  return {
    type: s.type, text: s.text, font: s.font, align: s.align, valign: s.valign,
    fg: s.fg, bg: s.bg, arrow: s.arrow,
    x: ox + Math.floor(s.x * fit / 256), y: oy + Math.floor(s.y * fit / 256),
    w: Math.floor(s.w * fit / 256), h: Math.floor(s.h * fit / 256),
    size: Math.floor(s.size * fit / 256)
  };
}
const plan = [];

function drawChar(f, x, y, code, fgc, bg, scale) {
  const idx = f.codes.indexOf(code);
  if (idx < 0) return 0;
  const rowBytes = Math.ceil(f.cw / 8), gb = rowBytes * f.ch;
  const off = f.data + idx * gb;
  const bits = [];
  for (let k = 0; k < gb; k++) bits.push(off + k < f.end ? b[off + k] : 0);
  const bit = function (row, col) { return (bits[row * rowBytes + (col >> 3)] >> (7 - (col & 7))) & 1; };
  if (bg !== 255) fill(x, y, f.cw * scale, f.ch * scale, pal(bg));
  for (let row = 0; row < f.ch; row++)
    for (let col = 0; col < f.cw; col++)
      if (bit(row, col))
        fill(x + col * scale, y + row * scale, scale, scale, fgc);
  return 1;
}

function drawText(e, s, tag) {
  const f = fonts[e.font];
  if (!f || !s || !s.length) { plan.push(`  ${tag}: NOTHING (font${e.font} ${f ? 'present' : 'MISSING'}, text "${s}")`); return; }
  /* round, like layout.c scale_for(): the element's size is scaled by the design-extent fit, so 255 px
     can arrive as 247 px and a floor() would drop the whole multiple and halve the text */
  let scale = (e.size > f.ch) ? Math.min(Math.round(e.size / f.ch), 8) : 1;
  let tw = f.cw * scale * s.length, th = f.ch * scale;
  while (scale > 1 && ((e.w && tw > e.w) || (e.h && th > e.h) || (e.x + tw > W))) {
    scale--; tw = f.cw * scale * s.length; th = f.ch * scale;
  }
  let x = e.x, y = e.y;
  if (e.w) { if (e.align === 1) x = e.x + Math.max(0, Math.floor((e.w - tw) / 2)); else if (e.align === 2) x = e.x + Math.max(0, e.w - tw); }
  if (e.h) { if (e.valign === 1) y = e.y + Math.max(0, Math.floor((e.h - th) / 2)); else if (e.valign === 2) y = e.y + Math.max(0, e.h - th); }
  if (e.bg !== 255 && e.w && e.h) fill(e.x, e.y, e.w, e.h, pal(e.bg));
  let drawn = 0;
  for (let i = 0; i < s.length; i++) drawn += drawChar(f, x + i * f.cw * scale, y, s.charCodeAt(i), pal(e.fg), e.bg, scale);
  plan.push(`  ${tag}: "${s}" at ${x},${y} scale ${scale} -> ${tw}x${th}, font${e.font} cell ${f.cw}x${f.ch}, ${drawn}/${s.length} glyphs found`);
}

const floor = (mapRows.length ? mapRows[0].label : '');
for (const s of d.els) {
  const e = scaleEl(s);
  if (e.x >= W || e.y >= H) { plan.push(`  type ${e.type} at ${e.x},${e.y} off panel -> skipped`); continue; }
  switch (e.type) {
    case 1: case 7: drawText(e, e.text, 'text '); break;
    case 2: drawText(e, floor, 'floor'); break;
    case 3: plan.push(`  arrow: ${e.x},${e.y} ${e.w}x${e.h} - no ARR1 in this pack, nothing drawn`); break;
    case 4: fill(e.x, e.y, e.w || 40, e.h || 40, 0x000000); plan.push(`  call : ${e.x},${e.y} ${e.w}x${e.h} bg=255 -> PAL_Color(255)=BLACK (invisible on black)`); break;
    case 5: fill(e.x, e.y, e.w, e.h, pal(e.fg)); plan.push(`  rect : ${e.x},${e.y} ${e.w}x${e.h} #${pal(e.fg).toString(16).padStart(6, '0')}`); break;
    case 6: fill(e.x, e.y, e.w || W, e.h || 2, pal(e.fg)); plan.push(`  line : ${e.x},${e.y} ${e.w}x${e.h}`); break;
    default: plan.push(`  type ${e.type} not drawn by the firmware`);
  }
}

const raw = Buffer.alloc((W * 3 + 1) * H);
for (let y = 0; y < H; y++) {
  raw[y * (W * 3 + 1)] = 0;
  fb.copy(raw, y * (W * 3 + 1) + 1, y * W * 3, (y + 1) * W * 3);
}
const crcTable = [];
for (let n = 0; n < 256; n++) { let c = n; for (let k = 0; k < 8; k++) c = (c & 1) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1); crcTable[n] = c >>> 0; }
function crc32(buf) { let c = 0xFFFFFFFF; for (const v of buf) c = crcTable[(c ^ v) & 255] ^ (c >>> 8); return (c ^ 0xFFFFFFFF) >>> 0; }
function chunk(type, data) {
  const len = Buffer.alloc(4); len.writeUInt32BE(data.length, 0);
  const td = Buffer.concat([Buffer.from(type, 'ascii'), data]);
  const crc = Buffer.alloc(4); crc.writeUInt32BE(crc32(td), 0);
  return Buffer.concat([len, td, crc]);
}
const ihdr = Buffer.alloc(13);
ihdr.writeUInt32BE(W, 0); ihdr.writeUInt32BE(H, 4); ihdr[8] = 8; ihdr[9] = 2;
fs.writeFileSync(out, Buffer.concat([
  Buffer.from([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
  chunk('IHDR', ihdr), chunk('IDAT', zlib.deflateSync(raw, { level: 9 })), chunk('IEND', Buffer.alloc(0))
]));

console.log(`${file} -> ${out}   glyphs read from header+${dat}+count`);
console.log(`fit=${fit} ox=${ox} oy=${oy}, extent ${bw}x${bh}, ${d.els.length} element(s), floor "${floor}"`);
for (const l of plan) console.log(l);
