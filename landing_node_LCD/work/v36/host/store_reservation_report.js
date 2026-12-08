/*
 *  store_reservation_report.js -- prints the page-reservation lifecycle of a repeatedly replaced object.
 *
 *      node work/v36/host/store_reservation_report.js
 *
 *  Output feeds §3 of work/v36/NAND_PRE_FLASH_VERIFICATION.md: for each replacement it shows the live pages,
 *  the pages the allocator refuses to hand out, and the difference - the temporary over-reservation.
 */
'use strict';
const { NandSim, PAGE_SIZE, PAGES_PER_BLK } = require('./nand_sim.js');
const M = require('./store_model.js');

function blob(n, seed) {
  const b = Buffer.alloc(n);
  for (let i = 0; i < n; i++) b[i] = (i * 31 + seed * 7 + 13) & 0xFF;
  return b;
}
function install(st, kind, idx, data) {
  const rc0 = st.begin(kind, idx, data.length, M.crc32(data));
  if (rc0 !== 0) return rc0;
  for (let o = 0; o < data.length; o += 6) { const rc = st.data(data.slice(o, o + 6)); if (rc !== 0) return rc; }
  return st.end();
}
function pages(ranges) {
  const s = new Set();
  for (const [a, b] of ranges) for (let p = a; p < b; p++) s.add(p);
  return s.size;
}
function liveRanges(st) {
  const out = [];
  for (let i = 0; i < st.s_dir.count; i++) {
    const e = st.s_dir.ent[i];
    if (e.used === M.SLOT_USED && e.pages) out.push([e.startPage, e.startPage + e.pages]);
  }
  return out;
}
function protectedRanges(st) {
  const out = liveRanges(st);
  if (st.s_oldOk) for (let i = 0; i < st.s_genOld.n; i++) {
    out.push([st.s_genOld.r[i].start, st.s_genOld.r[i].start + st.s_genOld.r[i].pages]);
  }
  return out;
}

const st = new M.Store(new NandSim());
st.init();
const sizeOf = i => (i === 0 ? 40000 : 40000 + (i % 4) * 8000);
install(st, M.STORE_BG, 0, blob(sizeOf(0), 10));

console.log('step  size(B)  pages  live  reserved  extra  expected  ranges');
console.log('   0  ' + String(sizeOf(0)).padStart(7) + '  ' +
            String(pages(liveRanges(st))).padStart(5) + '  ' +
            String(pages(liveRanges(st))).padStart(4) + '  ' +
            String(pages(protectedRanges(st))).padStart(8) + '  ' +
            String(pages(protectedRanges(st)) - pages(liveRanges(st))).padStart(5) + '  ' +
            String(0).padStart(8) + '  ' + JSON.stringify(protectedRanges(st)));
let maxExtra = 0;
for (let i = 1; i <= 12; i++) {
  install(st, M.STORE_BG, 0, blob(sizeOf(i), 10 + i));
  const live = pages(liveRanges(st));
  const prot = pages(protectedRanges(st));
  const extra = prot - live;
  const expect = Math.ceil(sizeOf(i - 1) / PAGE_SIZE);
  if (extra > maxExtra) maxExtra = extra;
  console.log(String(i).padStart(4) + '  ' + String(sizeOf(i)).padStart(7) + '  ' +
              String(live).padStart(5) + '  ' + String(live).padStart(4) + '  ' +
              String(prot).padStart(8) + '  ' + String(extra).padStart(5) + '  ' +
              String(expect).padStart(8) + '  ' + JSON.stringify(protectedRanges(st)));
}
console.log('');
console.log('maximum temporary reservation: ' + maxExtra + ' pages = ' + (maxExtra * PAGE_SIZE) + ' B = ' +
            (maxExtra * PAGE_SIZE / 1024).toFixed(0) + ' KB');
console.log('object area: ' + ((32768 - 128) * PAGE_SIZE / 1024 / 1024).toFixed(1) + ' MB (' +
            (32768 - 128) + ' pages) -> the peak costs ' +
            (100 * maxExtra / (32768 - 128)).toFixed(2) + ' % of it');
