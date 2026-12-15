// dump_ctx.js -- byte + text dump around an offset, to see what a string sits in.
//   node tools/disasm/dump_ctx.js 0x187f1 [radius]
const fs = require('fs');
const path = require('path');
const img = path.join(__dirname, '..', 'out', 'ican-fw.bin');
const bin = fs.readFileSync(img);
const at = parseInt(process.argv[2] || '0', 16);
const r = parseInt(process.argv[3] || '96', 10);
const from = Math.max(0, at - r), to = Math.min(bin.length, at + r);
const chunk = bin.slice(from, to);
console.log(`image ${bin.length} bytes, dump 0x${from.toString(16)}..0x${to.toString(16)} (0x${at.toString(16)} marked *)`);
for (let off = 0; off < chunk.length; off += 16) {
  const a = from + off;
  const line = chunk.slice(off, off + 16);
  const hex = Array.from(line).map(b => b.toString(16).padStart(2, '0')).join(' ');
  const txt = Array.from(line).map(b => (b >= 0x20 && b < 0x7f) ? String.fromCharCode(b) : '.').join('');
  const mark = (at >= a && at < a + 16) ? '*' : ' ';
  console.log(`${mark} 0x${a.toString(16).padStart(5, '0')}  ${hex.padEnd(47)}  ${txt}`);
}
