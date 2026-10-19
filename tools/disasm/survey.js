// Image survey: block entropy, thumb-prologue density, pointer-table runs, hexdump.
'use strict';
const fs = require('fs');
const path = require('path');
const IMG = process.argv[2] || 'D:\\Projects\\Autinor\\tools\\out\\ican-fw.bin';
const OUT = process.argv[3] || 'D:\\Projects\\Autinor\\tools\\out\\ican-fw-survey.txt';
const img = fs.readFileSync(IMG);
const L = [];
const p = (s) => L.push(s);

function entropy(buf) {
  const c = new Array(256).fill(0);
  for (const b of buf) c[b]++;
  let h = 0;
  for (const n of c) if (n) { const q = n / buf.length; h -= q * Math.log2(q); }
  return h;
}
function printable(buf) {
  let n = 0;
  for (const b of buf) if (b >= 0x20 && b < 0x7f) n++;
  return n / buf.length;
}
function codeDensity(buf) {
  // 32-bit thumb: 'push {..,lr}' = 2D E9 / B5 xx ; str/ldr spill with 4-sp regs
  let n = 0;
  for (let i = 0; i + 3 < buf.length; i += 2) {
    const h0 = buf[i] | (buf[i + 1] << 8);
    if ((h0 & 0xFF00) === 0xB500) n++;
    else if (h0 === 0xE92D) n++;
  }
  return n;
}

p(`image ${img.length} bytes`);
p('');
p('offset    len    entropy  printable  prologues   guess');
const BLK = 4096;
for (let a = 0; a < img.length; a += BLK) {
  const b = img.subarray(a, Math.min(img.length, a + BLK));
  let nz = 0; for (const x of b) if (x !== 0xFF && x !== 0) nz++;
  if (nz === 0) continue;
  const h = entropy(b), pr = printable(b), pd = codeDensity(b);
  let guess = 'data';
  if (h > 7.2 && pr < 0.15) guess = 'compressed/encrypted';
  else if (pd > 40) guess = 'code';
  else if (pr > 0.75) guess = 'text';
  p(`${a.toString(16).toUpperCase().padStart(6, '0')}  ${b.length.toString().padStart(5)}  ${h.toFixed(2)}     ${pr.toFixed(2)}       ${pd.toString().padStart(4)}      ${guess}`);
}

// pointer-table runs: consecutive words that are plausible flash code pointers
p('');
p('dense code-pointer runs (>=6 consecutive words, word value odd, 0x100..0x30000):');
let run = 0, runStart = 0;
const flush = (end) => { if (run >= 6) p(`  0x${runStart.toString(16)} .. 0x${end.toString(16)}  ${run} entries`); };
for (let a = 0; a + 4 <= img.length; a += 4) {
  const v = img.readUInt32LE(a);
  const ok = (v & 1) === 1 && v - 1 >= 0x100 && v - 1 < 0x30000;
  if (ok) { if (!run) runStart = a; run++; }
  else { flush(a); run = 0; }
}
flush(img.length);

// hexdump helper
const dump = (a, n) => {
  p('');
  p(`---- hexdump 0x${a.toString(16)} .. 0x${(a + n - 1).toString(16)} ----`);
  for (let i = a; i < a + n && i < img.length; i += 16) {
    const row = img.subarray(i, Math.min(img.length, i + 16));
    const hex = Array.from(row).map((b) => b.toString(16).padStart(2, '0')).join(' ');
    const asc = Array.from(row).map((b) => (b >= 0x20 && b < 0x7f) ? String.fromCharCode(b) : '.').join('');
    p(`${i.toString(16).toUpperCase().padStart(6, '0')}: ${hex.padEnd(48)} ${asc}`);
  }
};
dump(0x100, 0x60);        // startup + literal pool
dump(0x26FA0, 0xC0);      // version strings
dump(0x37C00, 0x80);
dump(0x3FC00, 0x80);
dump(0x3FFD0, 0x40);
dump(0x1F000, 0x80);

// words around startup literal pool
p('');
p('startup literals:');
for (let a = 0x140; a < 0x1A2; a += 4) p(`  0x${a.toString(16)}: 0x${img.readUInt32LE(a).toString(16).toUpperCase().padStart(8, '0')}`);

fs.writeFileSync(OUT, L.join('\r\n'), 'utf8');
console.log('written ' + OUT + ' (' + L.length + ' lines)');
