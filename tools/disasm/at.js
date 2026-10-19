// Disassemble linearly from one or more entry addresses (Thumb-2), annotated.
// usage: node at.js 14D62 120 [14D8A 80 ...]
'use strict';
const fs = require('fs');
const { loadCapstone, Capstone, Const } = require('capstone-wasm');
const img = fs.readFileSync('D:\\Projects\\Autinor\\tools\\out\\ican-fw.bin');
const baseStr = (() => { let c = '', st = 0; const m = new Map();
  for (let i = 0; i <= img.length; i++) { const b = i < img.length ? img[i] : 0;
    if (b >= 0x20 && b < 0x7f) { if (!c) st = i; c += String.fromCharCode(b); }
    else { if (c.length >= 5) m.set(st, c); c = ''; } } return m; })();

(async () => {
  await loadCapstone();
  const md = new Capstone(Const.CS_ARCH_ARM, Const.CS_MODE_THUMB | Const.CS_MODE_MCLASS);
  const out = [];
  for (let k = 2; k + 1 < process.argv.length; k += 2) {
    const start = parseInt(process.argv[k], 16), limit = parseInt(process.argv[k + 1], 10) || 100;
    out.push('', '; ' + '-'.repeat(70), `; ---- entry 0x${start.toString(16).toUpperCase()} ----`, '; ' + '-'.repeat(70));
    let insns = [];
    try { insns = md.disasm(img.subarray(start, Math.min(img.length, start + 0x1000)), { address: start }); }
    catch (e) { out.push('    ; undecodable'); continue; }
    let n = 0;
    for (const ins of insns) {
      const a = Number(ins.address), mn = ins.mnemonic, ops = ins.opStr;
      let c = '';
      const m = /\[pc, #(-?0x[0-9a-fA-F]+)\]/.exec(ops);
      if (mn.startsWith('ldr') && m) {
        const imm = parseInt(m[1], 16) * (m[1][0] === '-' ? -1 : 1);
        const la = ((a + 4) & ~3) + imm;
        if (la + 4 <= img.length) {
          const v = img.readUInt32LE(la);
          c = `; = 0x${v.toString(16).toUpperCase().padStart(8, '0')}`;
          if (baseStr.has(v)) c += ` "${baseStr.get(v).slice(0, 70)}"`;
          else if (v >= 0x20000000 && v < 0x20010000) c += ' RAM';
        }
      }
      const hx = Array.from(ins.bytes).map((b) => b.toString(16).padStart(2, '0')).join(' ');
      out.push(`${a.toString(16).toUpperCase().padStart(5, '0')}:  ${hx.padEnd(20)} ${(mn + ' ' + ops).padEnd(44)}${c}`);
      n++;
      if (n >= limit) break;
      if ((mn === 'bx' && ops.trim() === 'lr') || (mn === 'pop' && /\bpc\b/.test(ops)) || (mn === 'b' && /^#/.test(ops.trim()) && false)) break;
    }
  }
  const text = out.join('\r\n');
  fs.writeFileSync('D:\\Projects\\Autinor\\tools\\out\\_at.txt', text, 'utf8');
  console.log(text);
})().catch((e) => { console.error('FAIL', (e && e.stack) || e); process.exit(1); });
