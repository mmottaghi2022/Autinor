// Index every PC-relative load (literal pool) and ADR in the image:
// codeAddr | reg | literalAddr | value  + symbolic annotation.
'use strict';
const fs = require('fs');
const path = require('path');
const { loadCapstone, Capstone, Const } = require('capstone-wasm');
const IMG = 'D:\\Projects\\Autinor\\tools\\out\\ican-fw.bin';
const OUT = 'D:\\Projects\\Autinor\\tools\\out\\ican-fw.literals.csv';
const img = fs.readFileSync(IMG);
const SEGS = [[0x100, 0x2727C], [0x37C00, 0x3BA40], [0x3FC00, 0x3FF28], [0x3FFE0, 0x40000]];

// strings for annotation
const strAt = new Map();
(() => {
  let cur = '', start = 0;
  for (let i = 0; i <= img.length; i++) {
    const c = i < img.length ? img[i] : 0;
    if (c >= 0x20 && c < 0x7f) { if (!cur) start = i; cur += String.fromCharCode(c); }
    else { if (cur.length >= 5) strAt.set(start, cur); cur = ''; }
  }
})();
const nearestStr = (a) => { for (let d = 0; d <= 4; d++) { if (strAt.has(a + d)) return strAt.get(a + d); } return null; };

(async () => {
  await loadCapstone();
  const md = new Capstone(Const.CS_ARCH_ARM, Const.CS_MODE_THUMB | Const.CS_MODE_MCLASS);
  const rows = [];
  const scanRange = (s, e) => {
    let a = s;
    while (a < e) {
      const end = Math.min(e, a + 0x1000);
      let insns;
      try { insns = md.disasm(img.subarray(a, end), { address: a }); } catch (x) { a += 2; continue; }
      for (const ins of insns) {
        const ad = Number(ins.address), mn = ins.mnemonic, ops = ins.opStr;
        let la = -1;
        const m = /\[pc, #(-?0x[0-9a-fA-F]+)\]/.exec(ops);
        if (mn.startsWith('ldr') && m) {
          const imm = parseInt(m[1], 16) * (m[1][0] === '-' ? -1 : 1);
          la = ((ad + 4) & ~3) + imm;
        } else if (mn === 'adr') {
          const m2 = /#(0x[0-9a-fA-F]+)/.exec(ops);
          if (m2) la = ((ad + 4) & ~3) + parseInt(m2[1], 16);
        }
        if (la > 0 && la + 4 <= img.length) {
          const v = img.readUInt32LE(la);
          const reg = (ops.match(/^(r\d+|ip|sl|fp)/) || [])[1] || '';
          const str = nearestStr(v);
          rows.push([ad, reg, la, v, mn === 'adr' ? 'adr' : 'ldr', str ? str.slice(0, 80).replace(/[\r\n]/g, ' ') : '']);
        }
      }
      const nxt = insns.length ? Number(insns[insns.length - 1].address) + insns[insns.length - 1].size : a + 2;
      a = nxt > a ? nxt : a + 2;
    }
  };
  for (const [s, e] of SEGS) scanRange(s, e);

  const out = ['CodeAddr,Reg,PoolAddr,Value,Kind,String'];
  for (const r of rows) {
    out.push([`0x${r[0].toString(16).toUpperCase()}`, r[1], `0x${r[2].toString(16).toUpperCase()}`,
      `0x${r[3].toString(16).toUpperCase().padStart(8, '0')}`, r[4], `"${r[5]}"`].join(','));
  }
  fs.writeFileSync(OUT, out.join('\r\n'), 'utf8');
  console.log(`literals: ${rows.length} -> ${OUT}`);
})().catch((e) => { console.error('FAIL', (e && e.stack) || e); process.exit(1); });
