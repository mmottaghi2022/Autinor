// Pass 2 of the parameter xref: track RAM base registers inside each function and
// attribute every [base + imm] access to a serial address.
// usage: node map_params2.js
'use strict';
const fs = require('fs');
const { loadCapstone, Capstone, Const } = require('capstone-wasm');
const OUT = 'D:\\Projects\\Autinor\\tools\\out\\';
const img = fs.readFileSync(OUT + 'ican-fw.bin');

function readCsv(file) {
  const txt = fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, '');
  const rows = []; let row = [], cur = '', q = false;
  for (let i = 0; i < txt.length; i++) {
    const c = txt[i];
    if (q) { if (c === '"') { if (txt[i + 1] === '"') { cur += '"'; i++; } else q = false; } else cur += c; }
    else if (c === '"') q = true;
    else if (c === ',') { row.push(cur); cur = ''; }
    else if (c === '\n') { row.push(cur); rows.push(row); row = []; cur = ''; }
    else if (c !== '\r') cur += c;
  }
  if (cur.length || row.length) { row.push(cur); rows.push(row); }
  return rows;
}

const funcs = readCsv(OUT + 'ican-fw.functions.csv').slice(1)
  .filter((r) => r && r.length >= 3)
  .map((r) => ({ name: r[0], start: parseInt(r[1], 16), end: parseInt(r[2], 16) }))
  .filter((f) => f.end > f.start);

const REG = '(r(?:1[0-2]|[0-9])|sb|sl|fp|ip|lr)';
const isRam = (v) => v >= 0x20000000 && v < 0x20010000;

(async () => {
  await loadCapstone();
  const md = new Capstone(Const.CS_ARCH_ARM, Const.CS_MODE_THUMB | Const.CS_MODE_MCLASS);
  const acc = [];   // {addr: serial offset, code, fn}

  for (const f of funcs) {
    const base = {};     // reg -> ram address
    let insns = [];
    try { insns = md.disasm(img.subarray(f.start, Math.min(img.length, f.end)), { address: f.start }); }
    catch (e) { continue; }
    for (const ins of insns) {
      const a = Number(ins.address), mn = ins.mnemonic, ops = ins.opStr;
      // 1) literal load of a RAM base
      const lp = /\[pc, #(-?0x[0-9a-fA-F]+)\]/.exec(ops);
      if (/^ldr/.test(mn) && lp) {
        const neg = lp[1][0] === '-';
        const imm = (neg ? -1 : 1) * parseInt(neg ? lp[1].slice(1) : lp[1], 16);
        const la = ((a + 4) & ~3) + imm;
        if (la >= 0 && la + 4 <= img.length) {
          const v = img.readUInt32LE(la);
          const d = (ops.match(new RegExp('^' + REG)) || [])[1];
          if (d && isRam(v)) base[d] = v; else if (d) delete base[d];
        }
        continue;
      }
      // 2) base arithmetic: add/sub reg, reg, #imm
      const ar = new RegExp('^(?:add|sub|adds|subs)(?:\\.w)?\\s+' + REG + ',\\s*' + REG + ',\\s*#(0x[0-9a-fA-F]+)$').exec(mn + ' ' + ops);
      if (ar) {
        const d = ar[1], s = ar[2], imm = parseInt(ar[3], 16) * (mn.startsWith('sub') ? -1 : 1);
        if (base[s] !== undefined) base[d] = base[s] + imm; else delete base[d];
        continue;
      }
      // 3) memory access [reg, #imm] / [reg]
      const mm = new RegExp('\\[(' + REG + ')(?:,\\s*#(0x[0-9a-fA-F]+))?\\]', 'g');
      let m, used = false;
      while ((m = mm.exec(ops))) {
        const r = m[1], off = m[2] ? parseInt(m[2], 16) : 0;
        if (Number.isFinite(base[r]) && base[r] !== undefined && Number.isFinite(base[r] + off)) {
          acc.push({ ram: base[r] + off, code: a, fn: f.name }); used = true;
        }
      }
      if (!used && /^bl /.test(mn)) { delete base.r0; delete base.r1; delete base.r2; delete base.r3; delete base.ip; delete base.lr; }
    }
  }
  const out = ['CodeAddr,Function,RamAddr,SerialAddr'];
  for (const x of acc) out.push([`0x${x.code.toString(16).toUpperCase()}`, x.fn,
    `0x${x.ram.toString(16).toUpperCase()}`, (x.ram - 0x20000000).toString(16).toUpperCase().padStart(5, '0')].join(','));
  fs.writeFileSync(OUT + 'ican-fw-regxref.csv', out.join('\r\n'), 'utf8');
  console.log(`reg-relative RAM accesses: ${acc.length} in ${funcs.length} functions`);
  const uniq = new Set(acc.map((x) => x.ram));
  console.log(`distinct RAM addresses touched: ${uniq.size}`);
})().catch((e) => { console.error('FAIL', (e && e.stack) || e); process.exit(1); });
