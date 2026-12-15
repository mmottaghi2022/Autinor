// label_scan2.js -- second pass: is there ANY free-text label table in the iCAN image?
//   a) two letters packed into a 16-bit word ('G'<<8|'F' = 0x4746, both endiannesses)
//   b) every short NUL-terminated string in the rodata region, in address order
const fs = require('fs');
const path = require('path');
const bin = fs.readFileSync(path.join(__dirname, '..', 'out', 'ican-fw.bin'));

console.log('--- a) packed two-character words ---');
for (const w of [0x4746, 0x4647, 0x4731, 0x3147, 0x5042]) {          // GF, FG, G1, 1G, PB
  const hits = [];
  for (let i = 0; i + 1 < bin.length; i += 2) {
    if (bin[i] === (w & 0xff) && bin[i + 1] === (w >> 8)) hits.push(i);
  }
  console.log(`0x${w.toString(16)} ("${String.fromCharCode(w & 0xff)}${String.fromCharCode(w >> 8)}") x${hits.length}` +
    (hits.length ? ' at ' + hits.slice(0, 8).map(a => '0x' + a.toString(16)).join(' ') : ''));
}

console.log('\n--- b) short strings in 0x38000..0x40000 (rodata / wording area) ---');
let i = 0x38000;
const runs = [];
while (i < 0x40000) {
  if (bin[i] >= 0x20 && bin[i] < 0x7f) {
    let j = i;
    while (j < 0x40000 && bin[j] >= 0x20 && bin[j] < 0x7f) j++;
    if (j < 0x40000 && bin[j] === 0 && (j - i) <= 3) runs.push({ at: i, s: bin.slice(i, j).toString('latin1') });
    i = j;
  } else i++;
}
console.log(`total short: ${runs.length}`);
let line = '', prev = -99, col = 0;
for (const r of runs) {
  if (r.at - prev > 8 && col) { console.log('  ' + line); line = ''; col = 0; }
  line += `${r.s}@0x${r.at.toString(16)} `;
  prev = r.at; col++;
  if (col >= 8) { console.log('  ' + line); line = ''; col = 0; }
}
if (line) console.log('  ' + line);
