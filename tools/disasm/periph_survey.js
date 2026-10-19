// periph_survey.js -- histogram of peripheral base literals in the iCAN image
const fs = require('fs');
const path = require('path');
const OUT = path.join(__dirname, '..', 'out');
const bin = fs.readFileSync(path.join(OUT, 'ican-fw.bin'));
const hex = (n) => '0x' + n.toString(16).toUpperCase().padStart(8, '0');
const blk = new Map(), all = new Map();
for (let i = 0; i + 4 <= bin.length; i++) {
  const w = bin.readUInt32LE(i);
  if ((w & 0xFFFF0000) === 0x40000000 || (w & 0xFFFF0000) === 0xE0000000) {
    const b = w & 0xFFFFF000;
    blk.set(b, (blk.get(b) || 0) + 1);
    all.set(w, (all.get(w) || 0) + 1);
  }
}
const rows = [...blk.entries()].sort((a, b) => b[1] - a[1]);
const out = ['=== 4 KB peripheral blocks referenced as u32 literals ==='];
for (const [b, n] of rows) out.push(`  ${hex(b)}  x${n}`);
out.push('', '=== exact words (top 60) ===');
for (const [w, n] of [...all.entries()].sort((a, b) => b[1] - a[1]).slice(0, 60)) out.push(`  ${hex(w)}  x${n}`);
fs.writeFileSync(path.join(OUT, 'ican-fw.periph.txt'), out.join('\n') + '\n', 'utf8');
console.log(out.join('\n'));
