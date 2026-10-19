// Map serial parameter addresses -> firmware code references.
// RAM(base 0x20000000)+addr is how the firmware touches each parameter.
'use strict';
const fs = require('fs');
const OUT = 'D:\\Projects\\Autinor\\tools\\out\\';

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

// --- parameters ---
const defs = readCsv(OUT + 'ican-defs.csv');
const head = defs[0];
const col = (n) => head.indexOf(n);
const params = [];
for (let i = 1; i < defs.length; i++) {
  const r = defs[i];
  if (!r || r.length < 12) continue;
  const addr = parseInt(r[col('AddrHex')], 16);
  const bits = parseInt(r[col('Bits')] || '8', 10) || 8;
  params.push({
    addr, bits, name: r[col('Name')], region: r[col('Region')],
    type: r[col('Type')], fmt: r[col('Format')], enumT: r[col('EnumTable')],
    source: r[col('Source')], start: addr, end: addr + Math.max(1, Math.ceil(bits / 8))
  });
}
params.sort((a, b) => a.start - b.start);

// --- functions (for name lookup) ---
const funcs = [];
const fcsv = readCsv(OUT + 'ican-fw.functions.csv');
for (let i = 1; i < fcsv.length; i++) {
  const r = fcsv[i]; if (!r || r.length < 3) continue;
  funcs.push({ name: r[0], start: parseInt(r[1], 16), end: parseInt(r[2], 16) });
}
const fnOf = (a) => { for (const f of funcs) if (a >= f.start && a < f.end) return f.name; return '?'; };

// --- literals ---
const lits = readCsv(OUT + 'ican-fw.literals.csv');
const hits = new Map();       // param index -> [{code, pool, val}]
let ramRefs = 0;
for (let i = 1; i < lits.length; i++) {
  const r = lits[i]; if (!r || r.length < 4) continue;
  const v = parseInt(r[3], 16);
  if (!(v >= 0x20000000 && v < 0x20010000)) continue;
  ramRefs++;
  const off = v - 0x20000000;
  for (let k = 0; k < params.length; k++) {
    const p = params[k];
    if (off >= p.start && off < p.end) {
      if (!hits.has(k)) hits.set(k, []);
      hits.get(k).push({ code: parseInt(r[0], 16), pool: r[2], val: r[3] });
      break;
    }
  }
}

// merge register-relative accesses (ican-fw-regxref.csv) into the same map
try {
  const rx = readCsv(OUT + 'ican-fw-regxref.csv');
  for (let i = 1; i < rx.length; i++) {
    const r = rx[i]; if (!r || r.length < 4) continue;
    const off = parseInt(r[3], 16);
    for (let k = 0; k < params.length; k++) {
      const p = params[k];
      if (off >= p.start && off < p.end) {
        if (!hits.has(k)) hits.set(k, []);
        hits.get(k).push({ code: parseInt(r[0], 16), pool: '-', val: 'reg+' + off.toString(16) });
        break;
      }
    }
  }
} catch (e) { console.log('note: no regxref yet'); }

const out = ['AddrHex,AddrDec,Name,Bits,Type,Format,EnumTable,Region,RefCount,Functions,RefAddresses'];
let refTotal = 0;
for (let k = 0; k < params.length; k++) {
  const p = params[k], h = hits.get(k) || [];
  refTotal += h.length;
  const fns = [...new Set(h.map((x) => fnOf(x.code)))].join(' ');
  const addrs = h.map((x) => `0x${x.code.toString(16)}`).join(' ');
  out.push([p.addr.toString(16).toUpperCase().padStart(5, '0'), p.addr, p.name, p.bits, p.type,
    `"${p.fmt}"`, p.enumT, p.region, h.length, `"${fns}"`, `"${addrs}"`].join(','));
}
fs.writeFileSync(OUT + 'ican-fw-param-xref.csv', out.join('\r\n'), 'utf8');

console.log(`params: ${params.length}   RAM literal refs: ${ramRefs}   matched refs: ${refTotal}`);
console.log(`params with firmware refs: ${hits.size}`);
const top = [...hits.entries()].sort((a, b) => b[1].length - a[1].length).slice(0, 25);
for (const [k, h] of top) {
  console.log(`  ${params[k].addr.toString(16).toUpperCase().padStart(5, '0')} ${params[k].name.padEnd(12)} x${String(h.length).padStart(3)}  ${[...new Set(h.map((x) => fnOf(x.code)))].slice(0, 4).join(' ')}`);
}
