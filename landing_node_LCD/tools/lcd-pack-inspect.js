#!/usr/bin/env node
/**
 * lcd-pack-inspect.js -- print and validate a Lcd_node_gui pack (the .bin the designer produces).
 *
 *   node tools/lcd-pack-inspect.js "%USERPROFILE%\Downloads\lcd-node-pack.bin"
 *
 * It is also the reference parser: the firmware's map.c / layout.c / font.c must read exactly the
 * structures printed here (docs/lcd-node-protocol.md §4).
 */
'use strict';
const fs = require('fs');

const file = process.argv[2];
if (!file) { console.error('usage: lcd-pack-inspect.js <pack.bin>'); process.exit(2); }
const b = fs.readFileSync(file);

function bad(msg) { console.error('INVALID: ' + msg); process.exit(1); }
function u8(p) { return b[p]; }
function u16(p) { return b[p] | (b[p + 1] << 8); }
function u32(p) { return (b[p] | (b[p + 1] << 8) | (b[p + 2] << 16) | (b[p + 3] << 24)) >>> 0; }
function str(p, n) { let s = ''; for (let i = 0; i < n; i++) s += String.fromCharCode(b[p + i]); return s; }

const PACK_MAGIC = str(0, 4);
if (PACK_MAGIC !== 'PK01' && PACK_MAGIC !== 'PK02') bad('no PK01/PK02 magic');
/* PK01 = u16 object length (max 64 KB, which is what capped the background), PK02 = u32 length. */
const LENB = (PACK_MAGIC === 'PK02') ? 4 : 2;
const count = u8(4);
console.log(`${file}: ${b.length} B, ${count} object(s)\n`);

const TYPE = { 1: 'text', 2: 'floor', 3: 'arrow', 4: 'call', 5: 'rect', 6: 'line', 7: 'name', 8: 'bitmap' };
const PAL = ['black', 'white', 'amber', 'green', 'red', 'blue'];
const ALIGN = ['left', 'centre', 'right'];
const VALIGN = ['top', 'middle', 'bottom'];

let p = 5, problems = 0;
for (let i = 0; i < count; i++) {
  const id = u8(p);
  const len = (LENB === 4) ? u32(p + 1) : u16(p + 1);
  const start = p + 1 + LENB, end = start + len;
  const magic = str(start, 4);
  console.log(`--- object ${i + 1}: id ${id}  ${len} B  "${magic}"`);
  if (end > b.length) { console.log(`    !! length runs past the file (${end} > ${b.length})`); problems++; break; }

  if (magic === 'FNT1') {
    const slot = u8(start + 4), cw = u8(start + 5), ch = u8(start + 6), bpp = u8(start + 7);
    const n = u16(start + 8);
    const glyphBytes = Math.ceil(cw / 8) * ch;
    const need = 10 + n + n * glyphBytes;
    let codes = [];
    for (let k = 0; k < n; k++) codes.push(u8(start + 10 + k));
    console.log(`    slot ${slot}  cell ${cw}x${ch}  ${bpp} bpp  ${n} glyph(s): ` +
      codes.map(function (c) { return (c >= 32 && c < 127) ? String.fromCharCode(c) : ('#' + c); }).join(''));
    console.log(`    payload ${len} B, expected ${need} B  ${need === len ? 'ok' : '<-- MISMATCH'}`);
    if (need !== len) problems++;
  } else if (magic === 'LYT1' || magic === 'LYT2' || magic === 'LYT3') {
    /* V5.0: LYT2 = 18-byte records (spacing + 16-bit height), LYT3 = 24-byte records - six more bytes carry
       the element's full colour (fg R,G,B at p[18..20], bg R,G,B at p[21..23]); the palette bytes p[12]/p[13]
       are still there (a V4.6 node reads them, and p[13] == 255 still means "no fill"). */
    const v   = (magic === 'LYT3') ? 3 : (magic === 'LYT2' ? 2 : 1);
    const rec = (v === 3) ? 24 : (v === 2 ? 18 : 16);
    const idx = u8(start + 4), bg = u8(start + 5), n = u8(start + 6);
    const hex2 = function (c) { return ('0' + c.toString(16)).slice(-2); };
    console.log(`    layout ${idx} (${magic})  background ${PAL[bg] || bg}  ${n} element(s)`);
    let q = start + 7;
    for (let e = 0; e < n; e++) {
      const t = u8(q), x = u16(q + 1), y = u16(q + 3), w = u16(q + 5), h = u16(q + 7);
      const font = u8(q + 9), al = u8(q + 10), va = u8(q + 11), fg = u8(q + 12), bgc = u8(q + 13);
      const arrow = u8(q + 15);
      const size = (v >= 2) ? (u8(q + 14) | (u8(q + 17) << 8)) : u8(q + 14);
      const fgTxt = (v === 3) ? ('#' + hex2(u8(q + 18)) + hex2(u8(q + 19)) + hex2(u8(q + 20))) : (PAL[fg] || fg);
      const bgTxt = (v === 3 && bgc !== 255) ? (' fill #' + hex2(u8(q + 21)) + hex2(u8(q + 22)) + hex2(u8(q + 23))) : '';
      console.log(`      ${(TYPE[t] || ('type' + t)).padEnd(6)} x${String(x).padStart(4)} y${String(y).padStart(4)} ` +
        `${String(w).padStart(4)}x${String(h).padStart(3)}  font${font} ${ALIGN[al]}/${VALIGN[va]} ` +
        `${fgTxt}${bgTxt}  size ${size || 'slot'}${t === 3 ? ('  arrow set ' + arrow) : ''}`);
      q += rec;
    }
    q = start + 7 + n * rec;
    let sCount = 0;
    while (q < end) {
      let l = 0; while (q + l < end && b[q + l] !== 0) l++;
      console.log(`      text: "${str(q, l)}"`);
      q += l + 1; sCount++;
    }
    console.log(`    ${sCount} string(s); payload ${len} B, elements+strings end at ${q - start} B  ${q === end ? 'ok' : '<-- trailing bytes'}`);
    if (q !== end) problems++;
  } else if (magic === 'MAP1') {
    const n = u8(start + 4);
    console.log(`    ${n} CREP row(s):`);
    let q = start + 5;
    for (let r = 0; r < n; r++) {
      const crep = u8(q), fmt = u8(q + 1), sl = u8(q + 2);
      console.log(`      CREP ${String(crep).padStart(2)} -> design ${fmt}  "${str(q + 3, sl)}"`);
      q += 3 + sl;
    }
    console.log(`    payload ${len} B, parsed ${q - start} B  ${q === end ? 'ok' : '<-- MISMATCH'}`);
    if (q !== end) problems++;
  } else if (magic === 'SET1') {
    console.log(`    orientation ${u8(start + 4)}  protocol ${u8(start + 5)}  beep ${u8(start + 6)}  ` +
      `floor ${u8(start + 7)}  active layout ${u8(start + 8)}  map rows ${u8(start + 9)}`);
  } else if (magic === 'BGD1') {
    /* "BGD1" u8 designIndex u16 w u16 h u8 format, payload from byte 10.
       0 = solid (one u32 colour), 1 = line RLE (u16 run, u32 colour per run). */
    const idx = u8(start + 4), w = u16(start + 5), h = u16(start + 7), fmt = u8(start + 9);
    console.log(`    design ${idx}, ${w}x${h}, format ${fmt}` +
      (fmt === 0 ? ' (solid)' : fmt === 1 ? ' (line RLE)' : fmt === 2 ? ' (4 bpp, 16 colours)' : ' (unknown)') +
      `, payload ${len - 10} B`);
    if (fmt === 0 && len !== 14) { console.log('    !! format 0 is a 14-byte object (header + one u32 colour)'); problems++; }
    if (fmt === 2) {
      /* must be exactly palette (64 B) + one even-padded byte pair per row */
      const rw = ((((w + 1) >> 1) + 1) & ~1);
      const need = 10 + 64 + rw * h;
      console.log(`    4 bpp: ${rw} B/row x ${h}, expected ${need} B ${need === len ? 'ok' : '<-- MISMATCH'}`);
      if (need !== len) problems++;
    }
  } else if (magic === 'ARR1') {
    /* "ARR1" u8 arrow set u16 w u16 h u8 pad, then ceil(w/8) bytes per row for h rows, MSB first,
       1 = lit. Three of these travel in every pack (up / down / both) and the inspector used to report
       them as "unknown object type", i.e. as three problems. */
    const set = u8(start + 4), w = u16(start + 5), h = u16(start + 7);
    const rb = (w + 7) >> 3, need = 10 + rb * h;
    console.log(`    arrow set ${set} (0 up, 1 down, 2 both)  ${w}x${h}  ${rb} B/row`);
    console.log(`    payload ${len} B, expected ${need} B  ${need === len ? 'ok' : '<-- MISMATCH'}`);
    if (need !== len) problems++;
  } else {
    console.log('    unknown object type');
    problems++;
  }
  p = end;
}
if (p !== b.length) { console.log(`\ntrailing ${b.length - p} byte(s) after the last object`); problems++; }
console.log('');
console.log(problems === 0 ? 'PACK OK - every object parses cleanly' : `PACK HAS ${problems} PROBLEM(S)`);
process.exit(problems === 0 ? 0 : 1);
