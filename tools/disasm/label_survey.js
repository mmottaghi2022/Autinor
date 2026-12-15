// label_survey.js -- hunt for the display text / font tables in the iCAN image.
//
// Why: CREP_n is only an 8-bit index (it feeds a 7-segment font in the CAN-IO node, so "GF" is not
// expressible there). If the controller itself can show arbitrary characters, the labels must be
// a table in this image: either NUL-terminated short strings ("G", "GF", "P1") or a glyph array.
//
//   node tools/disasm/label_survey.js [image]
//
const fs = require('fs');
const path = require('path');
const img = process.argv[2] || path.join(__dirname, '..', 'out', 'ican-fw.bin');
const bin = fs.readFileSync(img);
console.log(`image ${img}  ${bin.length} bytes`);

// ---- 1. occurrences of the string GF (any context) -------------------------
function findAll(buf, needle) {
  const out = [];
  const n = Buffer.from(needle, 'latin1');
  let i = 0;
  while ((i = buf.indexOf(n, i)) !== -1) { out.push(i); i++; }
  return out;
}
for (const s of ['GF', 'G\x00', 'P1', 'N1', 'B1']) {
  const hits = findAll(bin, s).filter(a => a < bin.length - 4);
  console.log(`"${s.replace('\x00', '\\0')}" x${hits.length}` + (hits.length ? ' at ' + hits.slice(0, 10).map(a => '0x' + a.toString(16)).join(' ') : ''));
}

// ---- 2. short printable strings and clusters -------------------------------
const shorts = [];
let i = 0;
while (i < bin.length) {
  if (bin[i] >= 0x20 && bin[i] < 0x7f) {
    let j = i;
    while (j < bin.length && bin[j] >= 0x20 && bin[j] < 0x7f) j++;
    const s = bin.slice(i, j).toString('latin1');
    if (j < bin.length && bin[j] === 0x00 && s.length <= 4 && /^[A-Z0-9][A-Z0-9]?$/.test(s)) shorts.push({ at: i, s });
    i = j;
  } else i++;
}
console.log(`\nshort upper/number strings (<=2 chars, NUL terminated): ${shorts.length}`);

// a label table is a *run* of such strings packed close together
const clusters = [];
let cur = [];
for (const h of shorts) {
  if (cur.length && h.at - cur[cur.length - 1].at <= 6) cur.push(h);
  else { if (cur.length >= 6) clusters.push(cur); cur = [h]; }
}
if (cur.length >= 6) clusters.push(cur);
console.log(`clusters of >=6: ${clusters.length}`);
for (const c of clusters.slice(0, 20)) {
  console.log(`  0x${c[0].at.toString(16)} (${c.length}): ` + c.map(x => x.s).join(' '));
}

// ---- 3. a 7-segment glyph table (0x3F, 0x06, 0x5B, 0x4F ...) ---------------
const seg = [0x3F, 0x06, 0x5B, 0x4F, 0x66, 0x6D, 0x7D, 0x07, 0x7F, 0x6F];
const found = [];
for (let a = 0; a < bin.length - 40; a++) {
  let ok = true;
  for (let k = 0; k < seg.length; k++) {
    // try both byte-packed and 32-bit packed layouts
    if (bin[a + k] !== seg[k]) { ok = false; break; }
  }
  if (ok) found.push({ at: a, layout: 'byte' });
}
for (let a = 0; a < bin.length - 40; a++) {
  let ok = true;
  for (let k = 0; k < seg.length; k++) {
    if (bin[a + k * 4] !== seg[k] || bin[a + k * 4 + 1] !== 0 || bin[a + k * 4 + 2] !== 0 || bin[a + k * 4 + 3] !== 0) { ok = false; break; }
  }
  if (ok) found.push({ at: a, layout: 'u32' });
}
console.log(`\n7-segment table (0x3F,0x06,0x5B,...): ${found.length} hit(s)` +
  (found.length ? ' at ' + found.map(f => '0x' + f.at.toString(16) + ' ' + f.layout).join(', ') : ''));
