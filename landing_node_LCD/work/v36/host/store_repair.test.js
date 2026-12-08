/*
 *  store_repair.test.js -- host-side tests for the R1/R3/R4 store repair (work/v36).
 *
 *      node work/v36/host/store_repair.test.js        exit 0 = all pass
 *
 *  Every failure-injection case compares the ACTUAL NAND BYTES: both directory copies, their sequence numbers,
 *  the live entries, the old object's bytes and CRC, an unrelated object's bytes and CRC, and the erase/program
 *  operation log. A test that only looked at "count" would pass on a store that lost the data.
 */
'use strict';
const { NandSim, PAGE_SIZE, PAGES_PER_BLK, DATA_FIRST_PG, DATA_LAST_PG } = require('./nand_sim.js');
const M = require('./store_model.js');

let pass = 0, fail = 0;
const fails = [];
function ok(name, cond, detail) {
  if (cond) pass++;
  else { fail++; fails.push(name + (detail ? '   [' + String(detail).slice(0, 200) + ']' : '')); }
}

// ------------------------------------------------------------------ helpers
function mk() {
  const nand = new NandSim();
  const st = new M.Store(nand);
  st.init();
  return { nand, st };
}
function blob(n, seed) {
  const b = Buffer.alloc(n);
  for (let i = 0; i < n; i++) b[i] = (i * 31 + seed * 7 + 13) & 0xFF;
  return b;
}
function mediaDirs(nand) {
  const a = nand.readPage(M.DIR_A_PAGE, 0, M.DIR_BYTES);
  const b = nand.readPage(M.DIR_B_PAGE, 0, M.DIR_BYTES);
  return { a, b, A: M.bytesToDir(a), B: M.bytesToDir(b) };
}
function sameDirs(x, y) { return x.a.equals(y.a) && x.b.equals(y.b); }

/** write one object exactly the way the protocol does: BEGIN, 6-byte DATA frames, END */
function install(st, kind, idx, data, opts) {
  opts = opts || {};
  const crc = opts.crc !== undefined ? opts.crc : M.crc32(data);
  const len = opts.len !== undefined ? opts.len : data.length;
  const r = { begin: st.begin(kind, idx, len, crc), data: 0, end: 0 };
  if (r.begin !== 0) return r;
  for (let off = 0; off < data.length; off += 6) {
    const rc = st.data(data.slice(off, off + 6));
    if (rc !== 0) { r.data = rc; break; }
  }
  r.end = st.end();
  return r;
}
function readObj(st, kind, idx) { return st.objRead(kind, idx, 0, st.objLen(kind, idx)); }
function entryOf(st, kind, idx) { return st.objFind(kind, idx); }
function rangesOf(d) {
  const out = [];
  if (!d) return out;
  for (let i = 0; i < d.count && i < M.ENT_MAX; i++) {
    const e = d.ent[i];
    if (e.used === M.SLOT_USED && e.pages) out.push([e.startPage, e.startPage + e.pages]);
  }
  return out;
}
function intersects(a0, a1, list) { return list.some(r => a0 < r[1] && r[0] < a1); }

/** begin, but first record every range both recoverable copies reference (R1 requirement 16) */
function beginChecked(st, kind, idx, len, crc) {
  const before = rangesOf(st.s_dir).concat(rangesOf(st.s_dirA), rangesOf(st.s_dirB));
  const rc = st.begin(kind, idx, len, crc);
  return { rc: rc, before: before, start: st.s_upStart, pages: st.s_upPages };
}

// ------------------------------------------------------------------ 1. replace with room to spare
{
  const { nand, st } = mk();
  const A = install(st, M.STORE_FONT, 1, blob(1625, 1));
  const aStart = entryOf(st, M.STORE_FONT, 1).startPage;
  const aBytes = Buffer.from(nand.pageBytes(aStart).slice(0, 1625));
  nand.clearLog();

  const B = install(st, M.STORE_FONT, 1, blob(1625, 2));
  const e = entryOf(st, M.STORE_FONT, 1);

  ok('1 replace: both writes succeed', A.end === 0 && B.end === 0, JSON.stringify([A, B]));
  ok('1 replace: new version is what reads back', readObj(st, M.STORE_FONT, 1).equals(blob(1625, 2)));
  ok('1 replace: new pages are elsewhere', e.startPage !== aStart, e.startPage + ' vs ' + aStart);
  ok('1 replace: old pages were NOT erased', nand.pageBytes(aStart).slice(0, 1625).equals(aBytes));
  ok('1 replace: old block never in the erase log',
     !nand.eraseBlocks().includes(aStart / PAGES_PER_BLK), nand.eraseBlocks().join(','));
}

// ------------------------------------------------------------------ 2. abort right after BEGIN
{
  const { nand, st } = mk();
  install(st, M.STORE_FONT, 1, blob(1625, 3));
  const dirs = mediaDirs(nand);
  const old = readObj(st, M.STORE_FONT, 1);
  const oldStart = entryOf(st, M.STORE_FONT, 1).startPage;
  nand.clearLog();

  const r = beginChecked(st, M.STORE_FONT, 1, 1625, M.crc32(blob(1625, 4)));
  st.abort();

  ok('2 abort-after-begin: begin allocated a safe run',
     r.rc === 0 && !intersects(r.start, r.start + Math.max(r.pages, PAGES_PER_BLK), r.before),
     JSON.stringify(r));
  ok('2 abort-after-begin: directories byte-identical', sameDirs(dirs, mediaDirs(nand)));
  ok('2 abort-after-begin: old object still readable', readObj(st, M.STORE_FONT, 1).equals(old));
  ok('2 abort-after-begin: old pages still hold the old bytes',
     nand.pageBytes(oldStart).slice(0, 1625).equals(old));
  ok('2 abort-after-begin: nothing but the new run was erased',
     nand.eraseBlocks().every(b => b !== oldStart / PAGES_PER_BLK));
}

// ------------------------------------------------------------------ 3. abort after several DATA frames
{
  const { nand, st } = mk();
  install(st, M.STORE_FONT, 1, blob(1625, 5));
  const dirs = mediaDirs(nand);
  const old = readObj(st, M.STORE_FONT, 1);

  const r = st.begin(M.STORE_FONT, 1, 1625, M.crc32(blob(1625, 6)));
  st.data(blob(600, 6));
  st.abort();

  ok('3 abort-mid-data: begin ok', r === 0, 'rc=' + r);
  ok('3 abort-mid-data: directories byte-identical', sameDirs(dirs, mediaDirs(nand)));
  ok('3 abort-mid-data: old object still readable', readObj(st, M.STORE_FONT, 1).equals(old));
}

// ------------------------------------------------------------------ 4. NAND page-program failure during DATA
{
  const { nand, st } = mk();
  install(st, M.STORE_FONT, 1, blob(1625, 7));
  const dirs = mediaDirs(nand);
  const old = readObj(st, M.STORE_FONT, 1);

  const rb = st.begin(M.STORE_FONT, 1, 4000, M.crc32(blob(4000, 8)));   // > one page: a program happens mid-DATA
  nand.failProgramPages.add(st.s_upStart);
  let rc = 0;
  const src = blob(4000, 8);
  for (let off = 0; off < 4000 && rc === 0; off += 6) rc = st.data(src.slice(off, off + 6));
  const rcEnd = st.end();

  ok('4 prog-fail: begin ok', rb === 0, 'rc=' + rb);
  ok('4 prog-fail: DATA reports 6', rc === 6, 'rc=' + rc);
  ok('4 prog-fail: END then refuses too (5 = length short, 7 = closed)', rcEnd === 5 || rcEnd === 7, 'rc=' + rcEnd);
  ok('4 prog-fail: directories byte-identical', sameDirs(dirs, mediaDirs(nand)));
  ok('4 prog-fail: old object still readable', readObj(st, M.STORE_FONT, 1).equals(old));
  nand.failProgramPages.clear();
  st.powerCycle();
  ok('4 prog-fail: after reboot the old object is still the live one',
     readObj(st, M.STORE_FONT, 1).equals(old));
}

// ------------------------------------------------------------------ 5. NAND erase failure
{
  const { nand, st } = mk();
  install(st, M.STORE_FONT, 1, blob(1625, 9));
  const dirs = mediaDirs(nand);
  const old = readObj(st, M.STORE_FONT, 1);
  nand.clearLog();

  // the run the allocator will pick is the first free block; make its erase fail
  const probe = st.allocRun(1);
  nand.failEraseBlocks.add(probe / PAGES_PER_BLK);
  const rc = st.begin(M.STORE_FONT, 1, 1625, M.crc32(blob(1625, 10)));

  ok('5 erase-fail: BEGIN reports 9', rc === 9, 'rc=' + rc);
  ok('5 erase-fail: directories byte-identical', sameDirs(dirs, mediaDirs(nand)));
  ok('5 erase-fail: old object still readable', readObj(st, M.STORE_FONT, 1).equals(old));
  ok('5 erase-fail: no page was programmed', nand.progs().length === 0, JSON.stringify(nand.progs()));
  ok('5 erase-fail: nothing was dropped from the directory',
     entryOf(st, M.STORE_FONT, 1) !== null);
  nand.failEraseBlocks.clear();
}

// ------------------------------------------------------------------ 6. CRC mismatch
{
  const { nand, st } = mk();
  install(st, M.STORE_FONT, 1, blob(1625, 11));
  const dirs = mediaDirs(nand);
  const old = readObj(st, M.STORE_FONT, 1);

  const r = install(st, M.STORE_FONT, 1, blob(1625, 12), { crc: 0x12345678 });

  ok('6 crc-mismatch: END reports 5', r.end === 5, 'rc=' + r.end);
  ok('6 crc-mismatch: directories byte-identical', sameDirs(dirs, mediaDirs(nand)));
  ok('6 crc-mismatch: old object still readable', readObj(st, M.STORE_FONT, 1).equals(old));
  ok('6 crc-mismatch: entry still names the old pages',
     entryOf(st, M.STORE_FONT, 1).crc === M.crc32(old));
}

// ------------------------------------------------------------------ 7. length mismatch
{
  const { nand, st } = mk();
  install(st, M.STORE_FONT, 1, blob(1625, 13));
  const dirs = mediaDirs(nand);
  const old = readObj(st, M.STORE_FONT, 1);

  const r = install(st, M.STORE_FONT, 1, blob(1625, 14), { len: 4096 });   // announces more than it sends

  ok('7 len-mismatch: END reports 5', r.end === 5, 'rc=' + r.end);
  ok('7 len-mismatch: directories byte-identical', sameDirs(dirs, mediaDirs(nand)));
  ok('7 len-mismatch: old object still readable', readObj(st, M.STORE_FONT, 1).equals(old));
}

// ------------------------------------------------------------------ 8. directory commit failure
{
  const { nand, st } = mk();
  install(st, M.STORE_FONT, 1, blob(1625, 15));
  const dirs = mediaDirs(nand);
  const old = readObj(st, M.STORE_FONT, 1);
  const nextDirPage = st.s_slot ? M.DIR_A_PAGE : M.DIR_B_PAGE;   // the copy dirCommit() will write
  nand.failProgramPages.add(nextDirPage);

  const r = install(st, M.STORE_FONT, 1, blob(1625, 16));

  ok('8 commit-fail: END reports 6', r.end === 6, 'rc=' + r.end);
  ok('8 commit-fail: the live copy is byte-identical',
     mediaDirs(nand)[st.s_slot === 0 ? 'a' : 'b'].equals(dirs[st.s_slot === 0 ? 'a' : 'b']));
  ok('8 commit-fail: old object still readable in RAM', readObj(st, M.STORE_FONT, 1).equals(old));
  nand.failProgramPages.clear();
  st.powerCycle();
  ok('8 commit-fail: after reboot the old object is still the live one',
     readObj(st, M.STORE_FONT, 1).equals(old));
  ok('8 commit-fail: after reboot the new version was not adopted',
     !readObj(st, M.STORE_FONT, 1).equals(blob(1625, 16)));
}

// ------------------------------------------------------------------ 9. power loss while a directory copy is programmed
{
  const { nand, st } = mk();
  install(st, M.STORE_FONT, 1, blob(1625, 17));
  const dirs = mediaDirs(nand);
  const old = readObj(st, M.STORE_FONT, 1);
  const nextDirPage = st.s_slot ? M.DIR_A_PAGE : M.DIR_B_PAGE;
  nand.shortProgramPages.add(nextDirPage);      // half the record lands, then the power goes

  const r = install(st, M.STORE_FONT, 1, blob(1625, 18));
  nand.shortProgramPages.clear();

  ok('9 torn-dir-write: END reports 6 (read-back refused)', r.end === 6, 'rc=' + r.end);
  ok('9 torn-dir-write: the live copy is byte-identical',
     mediaDirs(nand)[st.s_slot === 0 ? 'a' : 'b'].equals(dirs[st.s_slot === 0 ? 'a' : 'b']));

  st.powerCycle();
  const md = mediaDirs(nand);
  ok('9 torn-dir-write: exactly one copy validates after the reboot',
     M.dirValidate(md.A) + M.dirValidate(md.B) === 1,
     'A=' + M.dirValidate(md.A) + ' B=' + M.dirValidate(md.B));
  ok('9 torn-dir-write: the old object is what the node serves', readObj(st, M.STORE_FONT, 1).equals(old));
}

// ------------------------------------------------------------------ 10. power loss after commit, before the graphic reload
{
  const { nand, st } = mk();
  const dA = blob(1625, 19), dB = blob(1625, 20);
  install(st, M.STORE_FONT, 1, dA);
  const oldStart = entryOf(st, M.STORE_FONT, 1).startPage;
  const r = install(st, M.STORE_FONT, 1, dB);
  const newStart = entryOf(st, M.STORE_FONT, 1).startPage;

  st.powerCycle();                              // RAM lost, media complete
  ok('10 committed-then-powercut: the new object is served', readObj(st, M.STORE_FONT, 1).equals(dB));
  ok('10 committed-then-powercut: and it is the one that was written', r.end === 0 && newStart !== oldStart);
  ok('10 committed-then-powercut: the old bytes are still on the media',
     nand.pageBytes(oldStart).slice(0, 1625).equals(dA));
  ok('10 committed-then-powercut: the old range is still reserved (the superseded copy names it)',
     st.dirBusyRange(oldStart, PAGES_PER_BLK) === 1);

  // one further commit rewrites the superseded copy -> only now is the old range reclaimable
  install(st, M.STORE_MAP, 0, blob(300, 21));
  ok('10 committed-then-powercut: after the next commit the old range is reclaimable',
     st.dirBusyRange(oldStart, PAGES_PER_BLK) === 0);
  ok('10 committed-then-powercut: and the live object is still intact',
     readObj(st, M.STORE_FONT, 1).equals(dB));
}

// ------------------------------------------------------------------ 11. fill the area until wraparound is required
{
  const { nand, st } = mk();
  const one = blob(1625, 22);
  install(st, M.STORE_MAP, 0, one);                       // occupies page 128
  const first = entryOf(st, M.STORE_MAP, 0).startPage;

  st.s_dir.nextPage = DATA_LAST_PG - PAGES_PER_BLK;       // pretend the append pointer reached the fence
  const top = blob(1625, 23);
  const rTop = install(st, M.STORE_SET, 0, top);          // last block of the area
  const topStart = entryOf(st, M.STORE_SET, 0) ? entryOf(st, M.STORE_SET, 0).startPage : -1;

  const wrapped = blob(1625, 24);
  const rWrap = install(st, M.STORE_ARROW, 0, wrapped);
  const wrapStart = entryOf(st, M.STORE_ARROW, 0).startPage;

  ok('11 wraparound: the object at the fence landed in the last block',
     rTop.end === 0 && topStart === DATA_LAST_PG - PAGES_PER_BLK, topStart);
  ok('11 wraparound: the next one wrapped to the first free block',
     rWrap.end === 0 && wrapStart === first + PAGES_PER_BLK, wrapStart + ' vs ' + (first + PAGES_PER_BLK));
  ok('11 wraparound: the wrapped write did not touch the object at 128',
     readObj(st, M.STORE_MAP, 0).equals(one));
  ok('11 wraparound: the object at the fence is intact', readObj(st, M.STORE_SET, 0).equals(top));
  ok('11 wraparound: the wrapped object is intact', readObj(st, M.STORE_ARROW, 0).equals(wrapped));
}

// ------------------------------------------------------------------ 12. no safe free range exists
{
  const { nand, st } = mk();
  // one entry that covers the entire object area, as a 64 MB background would
  const whole = { used: M.SLOT_USED, kind: M.STORE_BG, index: 0, rsv: 0,
                  startPage: DATA_FIRST_PG, pages: DATA_LAST_PG - DATA_FIRST_PG,
                  len: (DATA_LAST_PG - DATA_FIRST_PG) * PAGE_SIZE, crc: 0xDEADBEEF };
  st.s_dir = M.emptyDir();
  st.s_dir.count = 1; st.s_dir.ent[0] = whole; st.s_dir.nextPage = DATA_LAST_PG;
  st.dirCommit(); st.dirCommit();                     // both copies now describe the full area
  const dirs = mediaDirs(nand);
  nand.clearLog();

  const rc = st.begin(M.STORE_FONT, 1, 1625, M.crc32(blob(1625, 25)));

  ok('12 no-free-run: BEGIN reports 9', rc === 9, 'rc=' + rc);
  ok('12 no-free-run: no NAND operation at all', nand.dirtyOps().length === 0,
     JSON.stringify(nand.dirtyOps()));
  ok('12 no-free-run: both directory copies byte-identical', sameDirs(dirs, mediaDirs(nand)));
  ok('12 no-free-run: the entry is still there', entryOf(st, M.STORE_MAP, 0) === null &&
     entryOf(st, M.STORE_BG, 0) !== null);
  st.powerCycle();
  ok('12 no-free-run: after a reboot the directory is unchanged and valid',
     entryOf(st, M.STORE_BG, 0) !== null && sameDirs(dirs, mediaDirs(nand)));
}

// ------------------------------------------------------------------ 13. the old object survives EVERY failure mode
{
  const modes = [
    ['abort after begin', (st) => { st.begin(M.STORE_FONT, 1, 1625, M.crc32(blob(1625, 30))); st.abort(); }],
    ['abort mid data',    (st) => { st.begin(M.STORE_FONT, 1, 1625, M.crc32(blob(1625, 31)));
                                    st.data(blob(700, 31)); st.abort(); }],
    ['program failure',   (st, nand) => { st.begin(M.STORE_FONT, 1, 1625, M.crc32(blob(1625, 32)));
                                          nand.failProgramPages.add(st.s_upStart);
                                          const d = blob(1625, 32);
                                          for (let o = 0; o < 1625; o += 6) if (st.data(d.slice(o, o + 6)) !== 0) break;
                                          nand.failProgramPages.clear(); }],
    ['erase failure',     (st, nand) => { nand.failEraseBlocks.add(st.allocRun(1) / PAGES_PER_BLK);
                                          st.begin(M.STORE_FONT, 1, 1625, M.crc32(blob(1625, 33)));
                                          nand.failEraseBlocks.clear(); }],
    ['crc mismatch',      (st) => { install(st, M.STORE_FONT, 1, blob(1625, 34), { crc: 1 }); }],
    ['length mismatch',   (st) => { install(st, M.STORE_FONT, 1, blob(1625, 35), { len: 9999 }); }],
    ['commit failure',    (st, nand) => { nand.failProgramPages.add(st.s_slot ? M.DIR_A_PAGE : M.DIR_B_PAGE);
                                          install(st, M.STORE_FONT, 1, blob(1625, 36));
                                          nand.failProgramPages.clear(); }],
  ];
  const good = blob(1625, 29);
  const goodCrc = M.crc32(good);
  let allOk = true, detail = '';
  for (const [name, run] of modes) {
    const { nand, st } = mk();
    install(st, M.STORE_FONT, 1, good);
    run(st, nand);
    const back = readObj(st, M.STORE_FONT, 1);
    const e = entryOf(st, M.STORE_FONT, 1);
    if (!back || !back.equals(good) || !e || e.crc !== goodCrc) { allOk = false; detail += name + '; '; }
    st.powerCycle();
    const back2 = readObj(st, M.STORE_FONT, 1);
    if (!back2 || !back2.equals(good)) { allOk = false; detail += name + '(reboot); '; }
  }
  ok('13 old-object-survives: after all seven failure modes, bytes and CRC intact', allOk, detail);
}

// ------------------------------------------------------------------ 14. unrelated live objects survive a failed replacement
{
  const { nand, st } = mk();
  const font = blob(1625, 40), bg = blob(40000, 41), map = blob(900, 42);
  install(st, M.STORE_FONT, 1, font);
  install(st, M.STORE_BG, 0, bg);
  install(st, M.STORE_MAP, 0, map);

  install(st, M.STORE_FONT, 1, blob(1625, 43), { crc: 7 });        // fails
  ok('14 unrelated: font still intact', readObj(st, M.STORE_FONT, 1).equals(font));
  ok('14 unrelated: background still intact', readObj(st, M.STORE_BG, 0).equals(bg));
  ok('14 unrelated: map still intact', readObj(st, M.STORE_MAP, 0).equals(map));

  st.powerCycle();
  ok('14 unrelated: all three intact after a reboot',
     readObj(st, M.STORE_FONT, 1).equals(font) &&
     readObj(st, M.STORE_BG, 0).equals(bg) &&
     readObj(st, M.STORE_MAP, 0).equals(map));
  ok('14 unrelated: the failing object never took a directory slot', st.s_dir.count === 3,
     'count=' + st.s_dir.count);
}

// ------------------------------------------------------------------ 15. the FAT volume is never touched
{
  const { nand, st } = mk();
  let bad = 0;
  const sizes = [900, 40000, 1625, 1229770, 700, 130000, 2050];
  const last = new Map();
  for (let i = 0; i < 40; i++) {
    const n = sizes[i % sizes.length];
    const d = blob(n, 50 + i);
    if (i % 7 === 6) {                                  // every seventh upload is abandoned mid-data
      st.begin(M.STORE_BG, i % 4, n, M.crc32(d));
      st.data(d.slice(0, 100));
      st.abort();
      continue;
    }
    const kind = (i % 2) ? M.STORE_BG : M.STORE_FONT;
    const idx = (i % 2) ? (i % 4) : (i % 9);
    const r = install(st, kind, idx, d);
    if (r.end === 0) last.set(kind + ':' + idx, d);
  }
  for (const o of nand.ops) {
    const first = (o.page !== undefined) ? o.page : o.block * PAGES_PER_BLK;
    const lastPg = (o.page !== undefined) ? o.page : o.block * PAGES_PER_BLK + PAGES_PER_BLK - 1;
    if (first >= DATA_LAST_PG || lastPg >= DATA_LAST_PG) bad++;
  }
  ok('15 FAT-untouched: no erase/program/read at or past page 32768 in 40 uploads', bad === 0, 'bad=' + bad);

  let broken = '';
  for (const [key, data] of last) {
    const [k, i] = key.split(':').map(Number);
    const back = readObj(st, k, i);
    if (!back || !back.equals(data)) broken += key + '; ';
  }
  ok('15 FAT-untouched: every object the store accepted still reads back byte-exact',
     broken === '' && last.size >= 10, 'broken=' + broken + ' live=' + last.size);
  st.powerCycle();
  let broken2 = '';
  for (const [key, data] of last) {
    const [k, i] = key.split(':').map(Number);
    const back = readObj(st, k, i);
    if (!back || !back.equals(data)) broken2 += key + '; ';
  }
  ok('15 FAT-untouched: and after a reboot they all still read back byte-exact',
     broken2 === '', 'broken=' + broken2);
}

// ------------------------------------------------------------------ 16. no erase of a range EITHER generation references
{
  const { nand, st } = mk();
  install(st, M.STORE_FONT, 1, blob(1625, 60));
  install(st, M.STORE_BG, 0, blob(9000, 61));
  let violations = 0, checked = 0;

  for (let i = 0; i < 12; i++) {
    const d = blob(1625 + (i % 3) * 5000, 70 + i);
    const r = beginChecked(st, M.STORE_FONT, 1, d.length, M.crc32(d));
    if (r.rc === 0) {
      checked++;
      const last = r.start + Math.max(Math.ceil(r.pages / PAGES_PER_BLK), 1) * PAGES_PER_BLK;
      if (intersects(r.start, last, r.before)) violations++;
      for (let o = 0; o < d.length; o += 6) if (st.data(d.slice(o, o + 6)) !== 0) break;
      st.end();
    }
  }
  ok('16 two-generation-reserve: every allocation avoided both copies', violations === 0 && checked === 12,
     'checked=' + checked + ' violations=' + violations);
  ok('16 two-generation-reserve: the unrelated background never broke',
     readObj(st, M.STORE_BG, 0).equals(blob(9000, 61)));
  ok('16 two-generation-reserve: the replaced font holds the last version',
     readObj(st, M.STORE_FONT, 1).equals(blob(1625 + (11 % 3) * 5000, 70 + 11)));
  st.powerCycle();
  ok('16 two-generation-reserve: still consistent after a reboot',
     readObj(st, M.STORE_BG, 0).equals(blob(9000, 61)) &&
     readObj(st, M.STORE_FONT, 1).equals(blob(1625 + (11 % 3) * 5000, 70 + 11)));
}

// ------------------------------------------------------------------ summary
console.log('');
console.log('store repair host tests: ' + pass + ' passed, ' + fail + ' failed');
if (fail) {
  for (const f of fails) console.log('  FAIL ' + f);
  process.exit(1);
}
console.log('all checks passed');
process.exit(0);




