// Extract chosen object(s) from a real pack into a standalone PK02, so pacing can be measured on the
// production code path without risking the 2.7 MB pack.
//   node make-mini-pack.js <src.bin> <out.bin> [objectIndex,...]
'use strict';
const fs = require('fs');
const [src, out, pick] = process.argv.slice(2);
if (!src || !out) { console.error('usage: make-mini-pack.js <src.bin> <out.bin> [idx,...]'); process.exit(2); }

const bin = fs.readFileSync(src);
const magic = bin.toString('latin1', 0, 4);
if (magic !== 'PK01' && magic !== 'PK02') { console.error('not a pack'); process.exit(2); }
const count = bin[4];
const lenBytes = magic === 'PK02' ? 4 : 2;
const objs = [];
let p = 5;
for (let i = 0; i < count; i++) {
  const id = bin[p];
  const len = lenBytes === 4 ? bin.readUInt32LE(p + 1) : bin.readUInt16LE(p + 1);
  const start = p + 1 + lenBytes;
  objs.push({ id, data: bin.subarray(start, start + len) });
  p = start + len;
}

const want = pick ? pick.split(',').map(Number) : objs.map((_, i) => i).filter(i => objs[i].data.length <= 8000);
const chosen = want.map(i => objs[i]).filter(Boolean);

const parts = [Buffer.from('PK02', 'latin1'), Buffer.from([chosen.length])];
for (const o of chosen) {
  const h = Buffer.alloc(5);
  h[0] = o.id;
  h.writeUInt32LE(o.data.length, 1);
  parts.push(h, o.data);
}
fs.writeFileSync(out, Buffer.concat(parts));
console.log(`wrote ${out}: ${chosen.length} object(s), ${Buffer.concat(parts).length} B`);
chosen.forEach((o, i) => console.log(`   kind ${o.id}  ${o.data.length} B  (source index ${want[i]})`));
