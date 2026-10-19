// iCan firmware (iCan.hex, Cortex-M / Thumb-2): disassembly + function recovery.
// usage: node ican.js [--img FILE] [--out DIR]
'use strict';
const fs = require('fs');
const path = require('path');
const { loadCapstone, Capstone, Const } = require('capstone-wasm');

const args = {};
for (let i = 2; i < process.argv.length; i += 2) args[process.argv[i].replace(/^--/, '')] = process.argv[i + 1];
const TOOLS = 'D:\\Projects\\Autinor\\tools';
const IMG = args.img || path.join(TOOLS, 'out', 'ican-fw.bin');
const OUT = args.out || path.join(TOOLS, 'out');

const img = fs.readFileSync(IMG);
const LOG = [];
const log = (s) => { LOG.push(s); console.log(s); };

// ---------- strings ----------
const strAt = new Map(), strList = [];
(() => {
  let cur = '', start = 0;
  for (let i = 0; i <= img.length; i++) {
    const c = i < img.length ? img[i] : 0;
    if (c >= 0x20 && c < 0x7f) { if (!cur) start = i; cur += String.fromCharCode(c); }
    else { if (cur.length >= 4) { strAt.set(start, cur); strList.push([start, cur]); } cur = ''; }
  }
})();

// nearest string start at or just after w (pointers often point inside a framed string)
const strNear = (w) => { for (let d = 0; d <= 4; d++) if (strAt.has(w + d)) return w + d; return -1; };

// ---------- helpers ----------
const rd32 = (a) => (a + 4 <= img.length) ? img.readUInt32LE(a) : 0;
const inImg = (a) => a >= 0 && a < img.length;
const isPtrCode = (v) => (v & 1) === 1 && inImg(v - 1) && v - 1 >= 0x100;
const isRam = (v) => v >= 0x20000000 && v < 0x20010000;
const isPeriph = (v) => v >= 0x40000000 && v < 0x60000000;

// code ranges present in the image (from hex record coverage)
const SEGS = [[0x100, 0x2727C], [0x37C00, 0x3BA40], [0x3FC00, 0x3FF28], [0x3FFE0, 0x40000]];
const inCode = (a) => SEGS.some(([s, e]) => a >= s && a < e);

function litAddr(addr, opStr) {
  const m = /\[pc, #(-?0x[0-9a-fA-F]+)\]/.exec(opStr);
  if (!m) return -1;
  const imm = parseInt(m[1], 16) * (m[1][0] === '-' ? -1 : 1);
  return ((addr + 4) & ~3) + imm;
}
function branchTarget(mn, opStr) {
  const base = mn.split('.')[0];
  if (!/^(b|bl|blx)$/.test(base)) return -1;
  const m = /^(?:#)?(0x[0-9a-fA-F]+)$/.exec(opStr.trim());
  return m ? parseInt(m[1], 16) : -1;
}
const isRet = (mn, opStr) =>
  (mn === 'bx' && opStr.trim() === 'lr') ||
  (mn === 'pop' && /\bpc\b/.test(opStr)) ||
  (mn === 'mov' && /^\s*pc,\s*lr/.test(opStr)) ||
  (mn === 'ldr' && /^\s*pc,/.test(opStr));
const isCond = /^(cbz|cbnz|beq|bne|bcs|bcc|bhi|bls|bge|blt|bgt|ble|bmi|bpl|bvs|bvc)$/;


(async () => {
  await loadCapstone();
  const md = new Capstone(Const.CS_ARCH_ARM, Const.CS_MODE_THUMB | Const.CS_MODE_MCLASS);
  const ver = Capstone.version();
  log(`capstone ${ver.major}.${ver.minor} | image 0x${img.length.toString(16)} bytes | segments ${SEGS.map(([s, e]) => `0x${s.toString(16)}-0x${e.toString(16)}`).join(', ')}`);

  // ---------------- pass A: linear sweep -> candidate function starts ----------------
  const cand = new Map();   // addr -> why
  const add = (a, why) => { if (a != null && a >= 0x100 && inCode(a) && !cand.has(a)) cand.set(a, why); };

  for (let i = 0; i < 0x100; i += 4) {
    const w = rd32(i);
    if (isPtrCode(w)) add(w - 1, `vector[0x${i.toString(16)}]`);
  }

  let swept = 0;
  const scan = (buf, base) => {
    let insns;
    try { insns = md.disasm(buf, { address: base }); }
    catch (e) { return []; }
    for (const ins of insns) {
      const a = Number(ins.address), mn = ins.mnemonic, ops = ins.opStr;
      swept++;
      if (mn === 'bl' || mn === 'blx') {
        const t = branchTarget(mn, ops);
        if (t > 0 && inCode(t & ~1)) add(t & ~1, `${mn}@0x${a.toString(16)}`);
      } else if (mn === 'b') {
        const t = branchTarget(mn, ops);
        if (t > 0 && inCode(t & ~1)) add(t & ~1, `b@0x${a.toString(16)}`);
      } else if (mn === 'ldr' && ops.includes('[pc')) {
        const la = litAddr(a, ops);
        if (la > 0 && la + 4 <= img.length) {
          const w = rd32(la);
          if (isPtrCode(w)) add(w - 1, `ptr@0x${la.toString(16)}`);
        }
      }
    }
    return insns;
  };
  for (const [s, e] of SEGS) {
    let a = s;
    while (a < e) {
      const chunkEnd = Math.min(e, a + 0x1000);
      const insns = scan(img.subarray(a, chunkEnd), a);
      let next = chunkEnd;
      if (insns.length) {
        const last = insns[insns.length - 1];
        next = Number(last.address) + last.size;
      }
      a = next > a ? next : a + 2;          // guarantee progress
    }
  }
  log(`passA: ${cand.size} candidate starts from ${swept} swept instructions`);

  // ---------------- pass B: refine each function body ----------------
  const nameOf = (a) => `sub_${a.toString(16).toUpperCase().padStart(5, '0')}`;
  const starts = [...cand.keys()].sort((x, y) => x - y);
  const funcs = new Map();
  let lastEnd = 0;

  for (const start of starts) {
    if (funcs.has(start)) continue;
    if (start < lastEnd) continue;                  // inside a previously decoded body
    const bytes = img.subarray(start, Math.min(img.length, start + 4096));
    const insns = md.disasm(bytes, { address: start });
    let pos = start, end = start, n = 0, gap = 0;
    for (const ins of insns) {
      const a = Number(ins.address);
      if (a !== pos) {
        if (a - pos > 0x40) break;              // too much non-code: stop
        gap += a - pos; pos = a;
      }
      n++;
      const mn = ins.mnemonic, ops = ins.opStr;
      const t = branchTarget(mn, ops);
      if ((mn === 'bl' || mn === 'blx') && t > 0) add(t & ~1, `${mn}@0x${a.toString(16)}`);
      if (mn === 'b' && t > 0 && (t - 1 < start || t - 1 >= start + 0x800)) { end = a + ins.size; break; } // tail call
      if (isCond.test(mn) && t > 0 && t > start + 0x1000) break;
      pos = a + ins.size;
      end = pos;
      if (isRet(mn, ops)) break;
      if (n > 2000) break;
    }
    if (end <= start) end = start + 2;
    funcs.set(start, { start, end, insns: n, gap, why: cand.get(start) || 'x' });
    lastEnd = end;
  }
  log(`passB: ${funcs.size} functions, ${[...funcs.values()].reduce((s, f) => s + f.insns, 0)} instructions`);

  // ---------------- pass C: emit ----------------
  const ordered = [...funcs.values()].sort((a, b) => a.start - b.start);
  const startSet = new Set(ordered.map((f) => f.start));
  const lines = [], rows = [], calls = [], xrefs = new Map();

  const fmtWord = (w) => {
    const p = [`0x${w.toString(16).toUpperCase().padStart(8, '0')}`];
    if (isPtrCode(w) && startSet.has(w - 1)) p.push(`-> ${nameOf(w - 1)}`);
    if (isRam(w)) p.push('RAM');
    if (isPeriph(w)) p.push('PERIPH');
    if (strAt.has(w)) p.push(`"${strAt.get(w).slice(0, 90).replace(/[\r\n]/g, ' ')}"`);
    return p.join('  ');
  };

  for (const f of ordered) {
    const bytes = img.subarray(f.start, Math.min(img.length, Math.max(f.end, f.start + 2)));
    const insns = md.disasm(bytes, { address: f.start });
    let pos = f.start, n = 0, pool = 0;
    const callee = [], strs = [];
    const body = [];
    for (const ins of insns) {
      const a = Number(ins.address);
      if (a >= f.end) break;
      if (a !== pos) { body.push(`    ; ---- data 0x${pos.toString(16)}..0x${(a - 1).toString(16)} ----`); pos = a; }
      n++;
      const mn = ins.mnemonic, ops = ins.opStr;
      const t = branchTarget(mn, ops);
      let c = '';
      if ((mn === 'bl' || mn === 'blx') && t > 0) { callee.push(t & ~1); c = `; ${nameOf(t & ~1)}`; }
      else if (mn === 'b' && t > 0) {
        if (t - 1 < f.start || t - 1 >= f.end) { callee.push(t & ~1); c = `; tail -> ${nameOf(t & ~1)}`; }
        else c = `; L${t.toString(16)}`;
      } else if (isCond.test(mn) && t > 0) c = `; L${t.toString(16)}`;
      else if (mn === 'ldr' && ops.includes('[pc')) {
        const la = litAddr(a, ops);
        if (la > 0 && la + 4 <= img.length) {
          const w = rd32(la);
          pool++;
          c = `; = ${fmtWord(w)}`;
          const sw = strNear(w);
          if (sw !== -1) {
            strs.push(sw);
            if (!xrefs.has(sw)) xrefs.set(sw, new Set());
            xrefs.get(sw).add(nameOf(f.start));
          }
        }
      } else if (mn === 'adr') {
        const m2 = /#(0x[0-9a-fA-F]+)/.exec(ops);
        if (m2) {
          const t = ((a + 4) & ~3) + parseInt(m2[1], 16);
          const sw = strNear(t);
          if (sw !== -1) {
            pool++;
            c = `; -> 0x${t.toString(16).toUpperCase()}  "${strAt.get(sw).slice(0, 60)}"`;
            strs.push(sw);
            if (!xrefs.has(sw)) xrefs.set(sw, new Set());
            xrefs.get(sw).add(nameOf(f.start));
          }
        }
      }
      const hx = Array.from(ins.bytes).map((b) => b.toString(16).padStart(2, '0')).join(' ');
      body.push(`  ${a.toString(16).toUpperCase().padStart(5, '0')}:  ${hx.padEnd(20)} ${(mn + ' ' + ops).padEnd(44)}${c}`);
      pos = a + ins.size;
      if (isRet(mn, ops)) break;
    }
    const uc = [...new Set(callee)];
    lines.push('', '; ' + '-'.repeat(78),
      `; ${nameOf(f.start)}   size=0x${(f.end - f.start).toString(16)}  insns=${n}  origin=${f.why}`,
      '; ' + '-'.repeat(78), `${nameOf(f.start)}:`);
    lines.push(...body);
    if (uc.length) calls.push(`${nameOf(f.start)} -> ${uc.map(nameOf).join(', ')}`);
    rows.push([nameOf(f.start), '0x' + f.start.toString(16).toUpperCase().padStart(5, '0'),
      '0x' + f.end.toString(16).toUpperCase().padStart(5, '0'), f.end - f.start, n, pool, uc.length,
      `"${[...new Set(strs)].map((s) => strAt.get(s)).join(' | ').replace(/"/g, '""')}"`, f.why]);
  }

  fs.writeFileSync(path.join(OUT, 'ican-fw.dis'), lines.join('\r\n'), 'utf8');
  const csv = ['Name,Addr,End,Size,Insns,PoolLoads,CallsOut,StringRefs,Origin'];
  for (const r of rows) csv.push(r.join(','));
  fs.writeFileSync(path.join(OUT, 'ican-fw.functions.csv'), csv.join('\r\n'), 'utf8');
  fs.writeFileSync(path.join(OUT, 'ican-fw.calls.txt'), calls.join('\r\n'), 'utf8');
  fs.writeFileSync(path.join(OUT, 'ican-fw.strings.txt'),
    strList.map(([a, s]) => `0x${a.toString(16).toUpperCase().padStart(6, '0')}\t${s}`).join('\r\n'), 'utf8');
  const xr = [];
  for (const [a, set] of [...xrefs.entries()].sort((x, y) => x[0] - y[0]))
    xr.push(`0x${a.toString(16).toUpperCase().padStart(6, '0')}\t${[...set].join(',')}\t${strAt.get(a).slice(0, 120)}`);
  fs.writeFileSync(path.join(OUT, 'ican-fw.xref.txt'), xr.join('\r\n'), 'utf8');

  log(`passC: ${rows.length} functions / ${lines.length} lines / ${rows.reduce((s, r) => s + r[4], 0)} instructions emitted`);
  fs.writeFileSync(path.join(OUT, 'ican-fw.disasm.log'), LOG.join('\r\n') + '\r\n', 'utf8');
})().catch((e) => { console.error('FAIL', (e && e.stack) || e); process.exit(1); });

