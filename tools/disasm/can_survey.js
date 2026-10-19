// can_survey.js -- locate CAN0/CAN1 (Stellaris LM3S 0x40040000/0x40041000) use in the iCAN image.
// Reports: (1) flash literals pointing at the CAN blocks, (2) disassembly lines that load them,
// (3) context windows, (4) CAN-ish strings, (5) every small-immediate that could be a CAN id.
// Usage: node can_survey.js  ->  tools/out/ican-fw.can.txt
const fs = require('fs');
const path = require('path');

const OUT = path.join(__dirname, '..', 'out');
const bin = fs.readFileSync(path.join(OUT, 'ican-fw.bin'));
const hex = (n) => '0x' + n.toString(16).toUpperCase().padStart(4, '0');

const lines = [];
const log = (s) => lines.push(s);

// ---------- 1. u32 literals inside the CAN0/CAN1 blocks (Stellaris + Tiva bases) ----------
const inCan = (w) => (w >= 0x40040000 && w < 0x40042000) || (w >= 0x40050000 && w < 0x40052000);
log('=== 1. u32 literals inside CAN0/CAN1 (0x40040000/0x40041000, also Tiva 0x4005xxxx) ===');
const hits = [];
for (let i = 0; i + 4 <= bin.length; i++) {
  const w = bin.readUInt32LE(i);
  if (inCan(w)) hits.push([i, w]);
}
hits.sort((a, b) => a[0] - b[0]);
for (const [off, w] of hits) {
  const port = (w & 0x1000) ? 1 : 0;
  log(`  flash ${'0x' + off.toString(16).toUpperCase()}  ->  ${'0x' + w.toString(16).toUpperCase()}   (CAN${port} + 0x${(w & 0xfff).toString(16)})`);
}
log(`  total: ${hits.length}`);
const canVals = new Set(hits.map((h) => h[1]));

// ---------- 2. disassembly lines that materialise those literals ----------
const dis = fs.readFileSync(path.join(OUT, 'ican-fw.linear.dis'), 'utf8').split(/\r?\n/);
const canPat = /=\s*0x4004[01][0-9A-Fa-f]{3}|=\s*0x4005[01][0-9A-Fa-f]{3}/;
log('', '=== 2. instruction addresses loading a CAN block base ===');
const loadAt = [];
dis.forEach((ln, idx) => {
  if (!canPat.test(ln)) return;
  const m = /^\s*([0-9A-F]{5}):/.exec(ln);
  loadAt.push({ idx, addr: m ? parseInt(m[1], 16) : -1, text: ln.trim() });
});
for (const l of loadAt) log(`  L${l.idx + 1}  ${l.text}`);
log(`  total: ${loadAt.length}`);

// ---------- 3. contexts ----------
log('', '=== 3. context (+/- 22 lines) around each loader ===');
const shown = new Set();
for (const l of loadAt) {
  const key = Math.floor(l.idx / 40);
  if (shown.has(key)) continue;
  shown.add(key);
  log('', `---- around line ${l.idx + 1} ----`);
  for (let i = Math.max(0, l.idx - 22); i <= Math.min(dis.length - 1, l.idx + 22); i++) log('  ' + dis[i]);
}

// ---------- 4. CAN-ish strings ----------
log('', '=== 4. strings mentioning CAN / bus / palier / colonne ===');
const strPath = path.join(OUT, 'ican-fw.strings.txt');
if (fs.existsSync(strPath)) {
  const pat = /CAN|BUS|PALIER|COLONNE|CABINE|VERTICAL|HORIZ|NODE|ADRESSAGE|TRAME/i;
  fs.readFileSync(strPath, 'utf8').split(/\r?\n/).forEach((s) => {
    if (pat.test(s) && s.trim().length > 3) log('  ' + s.trim());
  });
}

fs.writeFileSync(path.join(OUT, 'ican-fw.can.txt'), lines.join('\n') + '\n', 'utf8');
console.log(lines.slice(0, 40).join('\n'));
console.log(`\nwrote ${lines.length} lines to tools/out/ican-fw.can.txt`);
