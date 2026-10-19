// Full linear Thumb-2 listing of a range (annotated), for grep-style analysis.
// usage: node linear.js <startHex> <endHex> <outFile>
'use strict';
const fs = require('fs');
const { loadCapstone, Capstone, Const } = require('capstone-wasm');
const img = fs.readFileSync('D:\\Projects\\Autinor\\tools\\out\\ican-fw.bin');
const s = parseInt(process.argv[2] || '100', 16);
const e = parseInt(process.argv[3] || '20000', 16);
const outFile = process.argv[4] || 'D:\\Projects\\Autinor\\tools\\out\\ican-fw.linear.dis';

const strAt = new Map();
(() => {
  let cur = '', st = 0;
  for (let i = 0; i <= img.length; i++) {
    const c = i < img.length ? img[i] : 0;
    if (c >= 0x20 && c < 0x7f) { if (!cur) st = i; cur += String.fromCharCode(c); }
    else { if (cur.length >= 5) strAt.set(st, cur); cur = ''; }
  }
})();

(async () => {
  await loadCapstone();
  const md = new Capstone(Const.CS_ARCH_ARM, Const.CS_MODE_THUMB | Const.CS_MODE_MCLASS);
  const out = [];
  let a = s;
  while (a < e) {
    const end = Math.min(e, a + 0x1000);
    let insns = [];
    try { insns = md.disasm(img.subarray(a, end), { address: a }); } catch (x) { }
    for (const ins of insns) {
      const ad = Number(ins.address), mn = ins.mnemonic, ops = ins.opStr;
      let c = '';
      const m = /\[pc, #(-?0x[0-9a-fA-F]+)\]/.exec(ops);
      if (mn.startsWith('ldr') && m) {
        const imm = parseInt(m[1], 16) * (m[1][0] === '-' ? -1 : 1);
        const la = ((ad + 4) & ~3) + imm;
        if (la + 4 <= img.length) {
          const v = img.readUInt32LE(la);
          c = `; = 0x${v.toString(16).toUpperCase().padStart(8, '0')}`;
          if (strAt.has(v)) c += ` "${strAt.get(v).slice(0, 60)}"`;
        }
      }
      const hx = Array.from(ins.bytes).map((b) => b.toString(16).padStart(2, '0')).join(' ');
      out.push(`${ad.toString(16).toUpperCase().padStart(5, '0')}:  ${hx.padEnd(20)} ${(mn + ' ' + ops).padEnd(44)}${c}`);
    }
    const nxt = insns.length ? Number(insns[insns.length - 1].address) + insns[insns.length - 1].size : a + 2;
    a = nxt > a ? nxt : a + 2;
  }
  fs.writeFileSync(outFile, out.join('\r\n'), 'utf8');
  console.log(`linear: ${out.length} instructions -> ${outFile}`);
})().catch((ev) => { console.error('FAIL', (ev && ev.stack) || ev); process.exit(1); });
