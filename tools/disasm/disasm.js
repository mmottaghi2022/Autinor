// iCan firmware: Thumb-2 disassembly + function recovery + annotation.
// usage: node disasm.js [--img FILE] [--out DIR] [--max-funcs N]
'use strict';
const fs = require('fs');
const path = require('path');
const { loadCapstone, Capstone, Const } = require('capstone-wasm');

const args = {};
for (let i = 2; i < process.argv.length; i += 2) args[process.argv[i].replace(/^--/, '')] = process.argv[i + 1];
const TOOLS = 'D:\\Projects\\Autinor\\tools';
const IMG = args.img || path.join(TOOLS, 'out', 'ican-fw.bin');
const OUT = args.out || path.join(TOOLS, 'out');
const MAXF = args['max-funcs'] ? parseInt(args['max-funcs'], 10) : 1e9;

const img = fs.readFileSync(IMG);
const LOG = [];
const log = (s) => { LOG.push(s); };

// ---------- strings ----------
const strAt = new Map();          // addr -> string
const strList = [];
(() => {
  let cur = '', start = 0;
  for (let i = 0; i <= img.length; i++) {
    const c = i < img.length ? img[i] : 0;
    if (c >= 0x20 && c < 0x7f) { if (!cur) start = i; cur += String.fromCharCode(c); }
    else { if (cur.length >= 4) { strAt.set(start, cur); strList.push([start, cur]); } cur = ''; }
  }
})();

// ---------- helpers ----------
const rd32 = (a) => (a + 4 <= img.length) ? img.readUInt32LE(a) : 0;
const inImg = (a) => a >= 0 && a < img.length;
const isCodePtr = (v) => (v & 1) === 1 && inImg(v - 1) && v - 1 >= 0x100 && v - 1 < 0x30000;
const isFlashPtr = (v) => (v & 1) === 0 && inImg(v) && v >= 0x100 && v < 0x30000;
const isRam = (v) => v >= 0x20000000 && v < 0x20010000;
const isPeriph = (v) => v >= 0x40000000 && v < 0x60000000;

function litAddr(addr, opStr) {
  const m = /\[pc, #(-?0x[0-9a-fA-F]+)\]/.exec(opStr);
  if (!m) return -1;
  const imm = parseInt(m[1], 16) * (m[1][0] === '-' ? -1 : 1);
  return ((addr + 4) & ~3) + imm;
}
function branchTarget(mn, opStr) {
  if (!/^(b|bl|blx)$/.test(mn.split('.')[0])) return -1;
  const m = /^(?:#)?(0x[0-9a-fA-F]+)$/.exec(opStr.trim());
  return m ? parseInt(m[1], 16) : -1;
}
const isRet = (mn, opStr) =>
  (mn === 'bx' && opStr.trim() === 'lr') ||
  (mn === 'pop' && /\bpc\b/.test(opStr)) ||
  (mn === 'mov' && /^\s*pc,\s*lr/.test(opStr)) ||
  (mn === 'ldr' && /^\s*pc,/.test(opStr));


(async () => {
  await loadCapstone();
  const md = new Capstone(Const.CS_ARCH_ARM, Const.CS_MODE_THUMB | Const.CS_MODE_MCLASS);
  const v = Capstone.version();
  log(`capstone ${v.major}.${v.minor}  image ${img.length} bytes (0x${img.length.toString(16)})`);

  // ---------- entry points ----------
  const entries = [];
  for (let i = 0; i < 0x100; i += 4) {
    const w = rd32(i);
    if (isCodePtr(w)) entries.push({ addr: w - 1, why: `vector[0x${i.toString(16)}]` });
  }
  entries.push({ addr: rd32(4) & ~1, why: 'reset' });

  // ---------- pass 1: function discovery ----------
  const funcs = new Map();
  const queue = [];
  const push = (a, why) => { if (!funcs.has(a)) { funcs.set(a, { start: a, end: 0, why, done: false }); queue.push(a); } };
  for (const e of entries) push(e.addr, e.why);

  let examined = 0;
  while (queue.length && funcs.size < MAXF) {
    const f = funcs.get(queue.shift());
    if (f.done) continue;
    f.done = true;
    const start = f.start;
    let pos = start, n = 0;
    const bytes = img.subarray(start, Math.min(img.length, start + 4096));
    const insns = md.disasm(bytes, { address: start });
    for (const ins of insns) {
      const a = Number(ins.address);
      if (a !== pos) break;                 // data inside function body
      n++; examined++;
      const mn = ins.mnemonic, ops = ins.opStr;
      const t = branchTarget(mn, ops);
      if ((mn === 'bl' || mn === 'blx') && t > 0 && isCodePtr(t)) push(t - 1, `${mn}@0x${a.toString(16)}`);
      if (mn === 'b' && t > 0 && isCodePtr(t) && (t - 1 < start || t - 1 > start + 4096)) push(t - 1, `tail@0x${a.toString(16)}`);
      if (mn === 'ldr' && ops.includes('[pc')) {
        const la = litAddr(a, ops);
        if (la > 0 && la + 4 <= img.length) {
          const w = rd32(la);
          if (isCodePtr(w)) push(w - 1, `lit@0x${la.toString(16)}`);
        }
      }
      pos = a + ins.size;
      if (isRet(mn, ops)) break;
      if (n > 1500) break;
    }
    f.end = pos > start ? pos : start + 2;
  }
  log(`pass1: ${funcs.size} functions, ${examined} instructions`);


  // ---------- pass 2: emit ----------
  const sorted = [...funcs.values()].sort((a, b) => a.start - b.start);
  const startSet = new Set(sorted.map((f) => f.start));
  const nameOf = (a) => `sub_${a.toString(16).toUpperCase().padStart(5, '0')}`;

  const lines = [], rows = [], callGraph = [];
  const fmtWord = (w) => {
    const p = [`0x${w.toString(16).toUpperCase().padStart(8, '0')}`];
    if (isCodePtr(w) && startSet.has(w - 1)) p.push(`-> ${nameOf(w - 1)}`);
    if (isRam(w)) p.push('RAM');
    if (isPeriph(w)) p.push('PERIPH');
    if (strAt.has(w)) p.push(`"${strAt.get(w).replace(/[\r\n]/g, ' ')}"`);
    return p.join('  ');
  };

  for (const f of sorted) {
    let pos = f.start, n = 0, pool = 0;
    const calls = [], strs = [];
    const bytes = img.subarray(f.start, Math.min(img.length, Math.max(f.end, f.start + 2)));
    const insns = md.disasm(bytes, { address: f.start });
    lines.push('');
    lines.push('; ' + '-'.repeat(74));
    lines.push(`; ${nameOf(f.start)}   size=0x${(f.end - f.start).toString(16)}   origin=${f.why}`);
    lines.push('; ' + '-'.repeat(74));
    lines.push(`${nameOf(f.start)}:`);
    for (const ins of insns) {
      const a = Number(ins.address);
      if (a >= f.end) break;
      if (a !== pos) { lines.push(`    ; ---- gap 0x${pos.toString(16)} .. 0x${(a - 1).toString(16)} ----`); pos = a; }
      n++;
      const mn = ins.mnemonic, ops = ins.opStr;
      const t = branchTarget(mn, ops);
      let c = '';
      if (mn === 'bl' && t > 0) { calls.push(t - 1); c = `; ${nameOf(t - 1)}`; }
      else if (mn === 'blx' && t > 0) { calls.push(t - 1); c = `; ${nameOf(t - 1)}`; }
      else if (mn === 'b' && t > 0) {
        if (t - 1 < f.start || t - 1 >= f.end) { calls.push(t - 1); c = `; tail -> ${nameOf(t - 1)}`; }
        else c = `; L${t.toString(16)}`;
      } else if (/^(cbz|cbnz|beq|bne|bcs|bcc|bhi|bls|bge|blt|bgt|ble|bmi|bpl|bvs|bvc)$/.test(mn) && t > 0) {
        c = `; L${t.toString(16)}`;
      } else if (mn === 'ldr' && ops.includes('[pc')) {
        const la = litAddr(a, ops);
        if (la > 0 && la + 4 <= img.length) {
          const w = rd32(la);
          pool++;
          c = `; = ${fmtWord(w)}`;
          if (strAt.has(w)) strs.push(w);
        }
      }
      const hex = Array.from(ins.bytes).map((b) => b.toString(16).padStart(2, '0')).join(' ');
      lines.push(`  ${a.toString(16).toUpperCase().padStart(5, '0')}:  ${hex.padEnd(20)} ${(mn + ' ' + ops).padEnd(42)} ${c}`);
      pos = a + ins.size;
      if (isRet(mn, ops)) break;
    }
    const uc = [...new Set(calls)];
    rows.push({
      name: nameOf(f.start),
      addr: '0x' + f.start.toString(16).toUpperCase().padStart(5, '0'),
      end: '0x' + f.end.toString(16).toUpperCase().padStart(5, '0'),
      size: f.end - f.start, insns: n, pool, calls: uc.length,
      strings: [...new Set(strs)].map((s) => strAt.get(s)).join(' | ').replace(/"/g, '""'),
      origin: f.why
    });
    if (uc.length) callGraph.push(`${nameOf(f.start)} -> ${uc.map(nameOf).join(', ')}`);
  }


  fs.writeFileSync(path.join(OUT, 'ican-fw.dis'), lines.join('\r\n'), 'utf8');
  const csv = ['Name,Addr,End,Size,Insns,PoolLoads,CallsOut,StringRefs,Origin'];
  for (const r of rows) csv.push([r.name, r.addr, r.end, r.size, r.insns, r.pool, r.calls, `"${r.strings}"`, r.origin].join(','));
  fs.writeFileSync(path.join(OUT, 'ican-fw.functions.csv'), csv.join('\r\n'), 'utf8');
  fs.writeFileSync(path.join(OUT, 'ican-fw.calls.txt'), callGraph.join('\r\n'), 'utf8');
  fs.writeFileSync(path.join(OUT, 'ican-fw.strings.txt'),
    strList.map(([a, s]) => `0x${a.toString(16).toUpperCase().padStart(6, '0')}\t${s}`).join('\r\n'), 'utf8');

  log(`pass2: ${rows.length} functions, ${lines.length} lines, ${rows.reduce((s, r) => s + r.insns, 0)} instructions`);
  fs.writeFileSync(path.join(OUT, 'ican-fw.disasm.log'), LOG.join('\r\n') + '\r\n', 'utf8');
  console.log(LOG.join('\n'));
})().catch((e) => { console.error('FAIL', (e && e.stack) || e); process.exit(1); });
