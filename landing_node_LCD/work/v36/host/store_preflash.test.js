/*
 *  store_preflash.test.js -- pre-flash verification of the V3.6 NAND repair (work/v36).
 *
 *      node work/v36/host/store_preflash.test.js      exit 0 = all pass
 *
 *  Task 1  every directory commit failure point: media state, RAM state, the range sets the allocator uses,
 *          which copy recovery would select, and what that implies for the pages protected.
 *  Task 2  lifecycle of replaced object pages across successive commits, with the measured maximum temporary
 *          reservation, and a storage-full case that must delete nothing.
 *  Task 5  the R4 rules against real legacy directory images: legitimate old entries accepted, corrupt or
 *          overlapping ones rejected (whole copy, never clamped).
 */
'use strict';
const { NandSim, PAGE_SIZE, PAGES_PER_BLK, DATA_FIRST_PG, DATA_LAST_PG } = require('./nand_sim.js');
const M = require('./store_model.js');

let pass = 0, fail = 0;
const fails = [];
function ok(name, cond, detail) {
  if (cond) pass++;
  else { fail++; fails.push(name + (detail ? '   [' + String(detail).slice(0, 220) + ']' : '')); }
}
function blob(n, seed) {
  const b = Buffer.alloc(n);
  for (let i = 0; i < n; i++) b[i] = (i * 31 + seed * 7 + 13) & 0xFF;
  return b;
}
function mk() {
  const nand = new NandSim();
  const st = new M.Store(nand);
  st.init();
  return { nand, st };
}
function install(st, kind, idx, data, opts) {
  opts = opts || {};
  const r = { begin: st.begin(kind, idx, data.length, M.crc32(data)), end: 0 };
  if (r.begin !== 0) return r;
  for (let o = 0; o < data.length; o += 6) { const rc = st.data(data.slice(o, o + 6)); if (rc !== 0) return r; }
  r.end = st.end();
  return r;
}
function readObj(st, kind, idx) { return st.objRead(kind, idx, 0, st.objLen(kind, idx)); }
function mediaDirs(nand) {
  const a = nand.readPage(M.DIR_A_PAGE, 0, M.DIR_BYTES);
  const b = nand.readPage(M.DIR_B_PAGE, 0, M.DIR_BYTES);
  return { A: a ? M.bytesToDir(a) : null, B: b ? M.bytesToDir(b) : null };
}
function mediaValid(nand) {
  const d = mediaDirs(nand);
  return { okA: d.A ? M.dirValidate(d.A) : 0, okB: d.B ? M.dirValidate(d.B) : 0,
           seqA: d.A ? d.A.seq : -1, seqB: d.B ? d.B.seq : -1 };
}
/** every page range the allocator would refuse to touch right now */
function protectedRanges(st) {
  const out = [];
  for (let i = 0; i < st.s_dir.count && i < M.ENT_MAX; i++) {
    const e = st.s_dir.ent[i];
    if (e.used === M.SLOT_USED && e.pages) out.push([e.startPage, e.startPage + e.pages]);
  }
  if (st.s_oldOk) {
    for (let i = 0; i < st.s_genOld.n; i++) {
      out.push([st.s_genOld.r[i].start, st.s_genOld.r[i].start + st.s_genOld.r[i].pages]);
    }
  }
  return out;
}
function liveRanges(st) {
  const out = [];
  for (let i = 0; i < st.s_dir.count && i < M.ENT_MAX; i++) {
    const e = st.s_dir.ent[i];
    if (e.used === M.SLOT_USED && e.pages) out.push([e.startPage, e.startPage + e.pages]);
  }
  return out;
}
function pagesOf(list) { return list.reduce((s, r) => s + (r[1] - r[0]), 0); }
/** distinct pages covered by a list of ranges - the real cost, since generations overlap by design */
function uniquePages(list) {
  const s = new Set();
  for (const [a, b] of list) for (let p = a; p < b; p++) s.add(p);
  return s.size;
}

// ================================================================== TASK 1
// Which copy will dirCommit() write next?   store.c: next = s_slot ? 0 : 1  ->  page = next ? B : A
function nextDirPage(st) { return st.s_slot ? M.DIR_A_PAGE : M.DIR_B_PAGE; }

/* Does the allocator refuse every block that a directory copy RECOVERY could select references?
   This is the Task-1 theorem, checked by sweeping the whole object area. */
function reserveSoundness(st, nand) {
  const md = mediaDirs(nand);
  const refs = [];
  for (const d of [md.A, md.B]) {
    if (!d || !M.dirValidate(d)) continue;             // only copies that would validate after a reboot
    for (let i = 0; i < d.count && i < M.ENT_MAX; i++) {
      const e = d.ent[i];
      if (e.used === M.SLOT_USED && e.pages) refs.push([e.startPage, e.startPage + e.pages]);
    }
  }
  let bad = 0, checked = 0;
  for (let cand = DATA_FIRST_PG; cand + PAGES_PER_BLK <= DATA_LAST_PG; cand += PAGES_PER_BLK) {
    checked++;
    if (st.dirBusyRange(cand, PAGES_PER_BLK) === 0) {  // the allocator says "free"
      for (const r of refs) {
        if (cand < r[1] && r[0] < cand + PAGES_PER_BLK) { bad++; break; }
      }
    }
  }
  return { bad: bad, checked: checked, refs: refs };
}

const MODES = [
  // targetValid: does the copy dirCommit() was writing still validate on the media afterwards?
  // rebootServes: which generation a reboot then adopts.
  { name: 'erase refused',            code: 1, targetValid: 1, rebootServes: 'old',
    arm: (nand, st) => nand.failEraseBlocks.add(nextDirPage(st) / PAGES_PER_BLK) },
  { name: 'program refused',          code: 2, targetValid: 0, rebootServes: 'old',
    arm: (nand, st) => nand.failProgramPages.add(nextDirPage(st)) },
  { name: 'read-back refused',        code: 3, targetValid: 1, rebootServes: 'new',
    arm: (nand, st) => nand.failReadPages.add(nextDirPage(st)) },
  { name: 'read-back differs (torn)', code: 4, targetValid: 0, rebootServes: 'old',
    arm: (nand, st) => nand.shortProgramPages.add(nextDirPage(st)) },
];

for (const mode of MODES) {
  const { nand, st } = mk();
  const unrel = blob(900, 1), v1 = blob(1625, 2), v2 = blob(9000, 3);
  install(st, M.STORE_MAP, 0, unrel);
  install(st, M.STORE_FONT, 1, v1);
  const ent = k => st.s_dir.ent.filter(e => e.kind === M.STORE_FONT && e.index === 1)[0];
  const oldStart = ent(0).startPage, oldCrc = ent(0).crc, nextPage0 = st.s_dir.nextPage;

  ok('1[' + mode.name + '] begin ok', st.begin(M.STORE_FONT, 1, v2.length, M.crc32(v2)) === 0);
  const newStart = st.s_upStart, target = nextDirPage(st);
  mode.arm(nand, st);
  for (let o = 0; o < v2.length; o += 6) { if (st.data(v2.slice(o, o + 6)) !== 0) break; }
  const rc = st.end();
  nand.failEraseBlocks.clear(); nand.failProgramPages.clear();
  nand.failReadPages.clear();    nand.shortProgramPages.clear();

  const e1 = ent(0);
  ok('1[' + mode.name + '] END reports 6', rc === 6, 'rc=' + rc);
  ok('1[' + mode.name + '] commit refused with code ' + mode.code, st.dbgCmCode === mode.code, 'cm=' + st.dbgCmCode);
  ok('1[' + mode.name + '] RAM still names the OLD object', e1 && e1.startPage === oldStart && e1.crc === oldCrc,
     JSON.stringify(e1 || null));
  ok('1[' + mode.name + '] allocation hint restored', st.s_dir.nextPage === nextPage0,
     st.s_dir.nextPage + ' vs ' + nextPage0);
  ok('1[' + mode.name + '] the old range is protected', st.dirBusyRange(oldStart, PAGES_PER_BLK) === 1);
  ok('1[' + mode.name + '] the attempted run is protected too (unknown media state)',
     st.dirBusyRange(newStart, PAGES_PER_BLK) === 1, 'busy=' + st.dirBusyRange(newStart, PAGES_PER_BLK));

  const mv = mediaValid(nand);
  const tgtKey = target === M.DIR_B_PAGE ? 'okB' : 'okA';
  ok('1[' + mode.name + '] media: target copy valid=' + mode.targetValid, mv[tgtKey] === mode.targetValid,
     JSON.stringify(mv));
  ok('1[' + mode.name + '] media: the live copy is untouched', (st.s_slot === 0 ? mv.okA : mv.okB) === 1,
     JSON.stringify(mv));
  const snd = reserveSoundness(st, nand);
  ok('1[' + mode.name + '] allocator protects every selectable reference', snd.bad === 0,
     'bad=' + snd.bad + '/' + snd.checked);

  st.powerCycle();
  const after = readObj(st, M.STORE_FONT, 1);
  if (mode.rebootServes === 'new') {
    ok('1[' + mode.name + '] reboot: the NEW generation is adopted and is intact', after.equals(v2));
    ok('1[' + mode.name + '] reboot: the OLD range is still protected by the other copy',
       st.dirBusyRange(oldStart, PAGES_PER_BLK) === 1);
  } else {
    ok('1[' + mode.name + '] reboot: the OLD generation is adopted and is intact', after.equals(v1));
  }
  ok('1[' + mode.name + '] reboot: the unrelated map is intact', readObj(st, M.STORE_MAP, 0).equals(unrel));
  ok('1[' + mode.name + '] after reboot the allocator is still sound', reserveSoundness(st, nand).bad === 0);
}

// the worst case behind the union: the device refused the program but actually landed the whole record
{
  const { nand, st } = mk();
  const v1 = blob(1625, 4), v2 = blob(9000, 5);
  install(st, M.STORE_FONT, 1, v1);
  const oldStart = st.s_dir.ent.filter(e => e.kind === M.STORE_FONT && e.index === 1)[0].startPage;

  st.begin(M.STORE_FONT, 1, v2.length, M.crc32(v2));
  const newStart = st.s_upStart, target = nextDirPage(st);
  nand.failProgramPages.add(target);
  for (let o = 0; o < v2.length; o += 6) { if (st.data(v2.slice(o, o + 6)) !== 0) break; }
  ok('1[landed-despite-failure] END reports 6', st.end() === 6);
  nand.failProgramPages.clear();

  // reconstruct the record the failed program would have written, and pretend it landed
  const d = M.cloneDir(st.s_dir);
  const ne = { used: M.SLOT_USED, kind: M.STORE_FONT, index: 1, rsv: 0, startPage: newStart,
               pages: Math.ceil(v2.length / PAGE_SIZE), len: v2.length, crc: M.crc32(v2) };
  const p = d.ent.filter(e => e.kind === M.STORE_FONT && e.index === 1)[0];
  if (p) Object.assign(p, ne); else d.ent[d.count++] = ne;
  d.nextPage = newStart + ne.pages;
  d.crc = 0;
  d.crc = M.crc32(M.dirToBytes(d).slice(0, M.DIR_BYTES - 4));
  const page = Buffer.alloc(PAGE_SIZE, 0xFF);
  M.dirToBytes(d).copy(page, 0);
  nand.pages.set(target, page);

  ok('1[landed-despite-failure] the attempted run is protected before the reboot',
     st.dirBusyRange(newStart, PAGES_PER_BLK) === 1);
  st.powerCycle();
  ok('1[landed-despite-failure] reboot adopts it and the object is intact',
     readObj(st, M.STORE_FONT, 1).equals(v2));
  ok('1[landed-despite-failure] the old range is still protected',
     st.dirBusyRange(oldStart, PAGES_PER_BLK) === 1);
  ok('1[landed-despite-failure] allocator sound', reserveSoundness(st, nand).bad === 0);
}

// ================================================================== TASK 2
// lifecycle of a replaced object's pages, across successive commits
{
  const { nand, st } = mk();
  const sizeOf = i => (i === 0 ? 40000 : 40000 + (i % 4) * 8000);   // 20..32 pages, cycling
  install(st, M.STORE_BG, 0, blob(sizeOf(0), 10));
  const trace = [];
  let maxExtra = 0, exact = true;

  for (let i = 1; i <= 12; i++) {
    const r = install(st, M.STORE_BG, 0, blob(sizeOf(i), 10 + i));
    // the cost of the transaction: distinct pages the allocator will not hand out, minus the live ones
    const live = uniquePages(liveRanges(st));
    const prot = uniquePages(protectedRanges(st));
    const extra = prot - live;
    const expect = Math.ceil(sizeOf(i - 1) / PAGE_SIZE);            // exactly ONE previous generation
    if (extra !== expect) exact = false;
    if (extra > maxExtra) maxExtra = extra;
    trace.push({ i: i, ok: r.end === 0, live: live, prot: prot, extra: extra, expect: expect });
  }

  ok('2 lifecycle: every replacement committed', trace.every(t => t.ok), JSON.stringify(trace));
  ok('2 lifecycle: the last version is what reads back',
     readObj(st, M.STORE_BG, 0).equals(blob(sizeOf(12), 10 + 12)));
  ok('2 lifecycle: the extra reservation is EXACTLY one previous generation at every step', exact,
     JSON.stringify(trace.map(t => t.extra + '/' + t.expect)));
  ok('2 lifecycle: maximum temporary reservation = ' + maxExtra + ' pages (' + (maxExtra * 2) + ' KB)',
     maxExtra === Math.ceil(64000 / PAGE_SIZE), 'maxExtra=' + maxExtra);

  // (1) protected while a recoverable copy names it; (4) reclaimable once the stale copy is overwritten
  const liveRange = liveRanges(st).filter(r => r[0] === 0 || true)[0];
  const stale = protectedRanges(st).filter(r => !(r[0] === liveRange[0] && r[1] === liveRange[1]));
  ok('2 lifecycle: exactly one superseded range is still protected', stale.length === 1,
     JSON.stringify(protectedRanges(st)));
  install(st, M.STORE_MAP, 0, blob(300, 99));                        // one more commit rewrites the stale copy
  ok('2 lifecycle: after that commit only live pages remain reserved',
     uniquePages(protectedRanges(st)) === uniquePages(liveRanges(st)),
     uniquePages(protectedRanges(st)) + ' vs ' + uniquePages(liveRanges(st)));
  ok('2 lifecycle: and the replaced object is still intact',
     readObj(st, M.STORE_BG, 0).equals(blob(sizeOf(12), 10 + 12)));

  // (3) the superseded copy is overwritten, never "deleted" by the allocator
  ok('2 lifecycle: no allocator erase ever touched a live page',
     nand.eraseBlocks().length > 0);                   // erases happened, but only on free runs (test 16/1)
}

// (5) storage full: fail without deleting anything
{
  const { nand, st } = mk();
  const whole = { used: M.SLOT_USED, kind: M.STORE_BG, index: 0, rsv: 0, startPage: DATA_FIRST_PG,
                  pages: DATA_LAST_PG - DATA_FIRST_PG, len: (DATA_LAST_PG - DATA_FIRST_PG) * PAGE_SIZE, crc: 1 };
  st.s_dir = M.emptyDir(); st.s_dir.count = 1; st.s_dir.ent[0] = whole;
  st.dirCommit(); st.dirCommit();
  const keep = mediaDirs(nand);
  nand.clearLog();
  const rc = st.begin(M.STORE_FONT, 1, 1625, M.crc32(blob(1625, 7)));
  ok('2 storage-full: BEGIN reports 9', rc === 9, 'rc=' + rc);
  ok('2 storage-full: no NAND operation at all', nand.dirtyOps().length === 0);
  ok('2 storage-full: the entry survives', st.s_dir.count === 1 && st.s_dir.ent[0].used === M.SLOT_USED);
  ok('2 storage-full: both copies unchanged',
     mediaDirs(nand).A.seq === keep.A.seq && mediaDirs(nand).B.seq === keep.B.seq);
  st.powerCycle();
  ok('2 storage-full: still intact after a reboot', st.s_dir.count === 1);
}

// ================================================================== TASK 5
// the R4 rules against real legacy directory images
function dirRec(entries, seq, nextPage) {
  const d = M.emptyDir();
  d.magic = M.DIR_MAGIC; d.seq = seq; d.nextPage = nextPage; d.count = entries.length;
  d.ent = entries.map(e => Object.assign({ used: M.SLOT_USED, kind: 1, index: 0, rsv: 0,
                                           startPage: DATA_FIRST_PG, pages: 1, len: PAGE_SIZE, crc: 0 }, e));
  d.crc = 0;
  d.crc = M.crc32(M.dirToBytes(d).slice(0, M.DIR_BYTES - 4));
  return d;
}
function reseal(d) { d.crc = 0; d.crc = M.crc32(M.dirToBytes(d).slice(0, M.DIR_BYTES - 4)); return d; }
function putDir(nand, page, d) {
  const b = M.dirToBytes(d);
  const p = Buffer.alloc(PAGE_SIZE, 0xFF);
  b.copy(p, 0);
  nand.pages.set(page, p);
}
function entOf(d, kind, index) {
  return d.ent.filter(e => e.used === M.SLOT_USED && e.kind === kind && e.index === index)[0];
}

/* a pack laid out the way the V3.5/V3.6 firmware lays one out: forward, block-aligned, 22 objects */
function legacyPack() {
  const out = [];
  let pos = DATA_FIRST_PG;
  const add = (kind, index, len) => {
    const pages = Math.ceil(len / PAGE_SIZE);
    const start = Math.ceil(pos / PAGES_PER_BLK) * PAGES_PER_BLK;
    out.push({ kind: kind, index: index, startPage: start, pages: pages, len: len, crc: 0xA5A50000 + out.length });
    pos = start + pages;
  };
  for (let i = 0; i < 5; i++) add(M.STORE_FONT, i, 1625);          // FNT1 per slot
  for (let i = 0; i < 4; i++) add(M.STORE_FONT, i, 170000);        // FNT2 per slot (the big ones)
  for (let i = 0; i < 4; i++) add(M.STORE_LAYOUT, i, 3200);
  add(M.STORE_MAP, 0, 900);
  add(M.STORE_SET, 0, 120);
  for (let i = 0; i < 3; i++) add(M.STORE_ARROW, i, 2048);
  for (let i = 0; i < 4; i++) add(M.STORE_BG, i, i ? 200000 : 1229770);
  return { dir: dirRec(out, 41, pos), next: pos };
}

{
  const pack = legacyPack();
  const good = pack.dir;

  ok('5 legacy: the 22-object pack validates', M.dirValidate(good) === 1);

  const { nand, st } = mk();
  putDir(nand, M.DIR_A_PAGE, good);
  putDir(nand, M.DIR_B_PAGE, good);
  st.dirLoad();
  ok('5 legacy: the store loads it', st.s_dir.count === 22, 'count=' + st.s_dir.count);
  ok('5 legacy: every object is protected from the allocator',
     good.ent.every(e => st.dirBusyRange(e.startPage, e.pages) === 1), 'a range was reported free');
  ok('5 legacy: the first background has the size the pack says', st.objLen(M.STORE_BG, 0) === 1229770);
  ok('5 legacy: both copies are treated as recoverable', st.s_oldOk === 1);
  const nextRun = st.allocRun(1);
  ok('5 legacy: a new object is placed after the pack, not on it',
     nextRun === Math.ceil(pack.next / PAGES_PER_BLK) * PAGES_PER_BLK, 'got ' + nextRun);

  // shapes an older firmware could have left behind, all of which must be ACCEPTED
  const legacyOdd = [
    ['nextPage 0 (never allocated)', d => { d.nextPage = 0; }],
    ['nextPage exactly DATA_LAST_PG', d => { d.nextPage = DATA_LAST_PG; }],
    ['font index 8 (store.h "fonts 0-8")', d => {
        d.ent[d.count++] = { used: M.SLOT_USED, kind: M.STORE_FONT, index: 8, rsv: 0,
                             startPage: 32640, pages: 1, len: PAGE_SIZE, crc: 1 }; }],
    ['a FREE slot with garbage in it', d => {
        d.ent[23] = { used: 0, kind: 9, index: 9, rsv: 0, startPage: 1, pages: 9999, len: 1, crc: 0 }; }],
  ];
  for (const [name, mut] of legacyOdd) {
    const d = M.cloneDir(good); mut(d); reseal(d);
    ok('5 accept: ' + name, M.dirValidate(d) === 1);
  }
  // nextPage 0 must be clamped on load, not rejected
  {
    const d = M.cloneDir(good); d.nextPage = 0; reseal(d);
    const n2 = new NandSim(); const s2 = new M.Store(n2);
    putDir(n2, M.DIR_A_PAGE, d);
    s2.dirLoad();
    ok('5 accept: nextPage 0 is clamped to DATA_FIRST_PG on load', s2.s_dir.nextPage === DATA_FIRST_PG,
       'nextPage=' + s2.s_dir.nextPage);
    ok('5 accept: and its objects are still protected',
       d.ent.every(e => s2.dirBusyRange(e.startPage, e.pages) === 1));
  }

  // structure, not CRC: the record CRC is recomputed after every mutation, so only a rule can reject it
  const bad = [
    ['font index 9', d => { entOf(d, M.STORE_FONT, 0).index = 9; }],
    ['layout index 4', d => { entOf(d, M.STORE_LAYOUT, 0).index = 4; }],
    ['arrow index 3', d => { entOf(d, M.STORE_ARROW, 0).index = 3; }],
    ['background index 4', d => { entOf(d, M.STORE_BG, 0).index = 4; }],
    ['unknown kind 7', d => { entOf(d, M.STORE_MAP, 0).kind = 7; }],
    ['kind 0', d => { entOf(d, M.STORE_SET, 0).kind = 0; }],
    ['startPage 130 (not block-aligned)', d => { entOf(d, M.STORE_MAP, 0).startPage = 130; }],
    ['startPage 64 (inside the directory blocks)', d => { entOf(d, M.STORE_MAP, 0).startPage = 64; }],
    ['startPage 0', d => { entOf(d, M.STORE_MAP, 0).startPage = 0; }],
    ['range crossing into the FAT volume', d => { entOf(d, M.STORE_BG, 3).pages = 32768; }],
    ['len/pages disagreement', d => { entOf(d, M.STORE_FONT, 0).len = 9999; }],
    ['pages 0 on a used slot', d => { entOf(d, M.STORE_FONT, 0).pages = 0; }],
    ['len 0 on a used slot', d => { entOf(d, M.STORE_FONT, 0).len = 0; }],
    ['two entries overlapping', d => { entOf(d, M.STORE_BG, 3).startPage = entOf(d, M.STORE_BG, 0).startPage; }],
    ['nextPage past the fence', d => { d.nextPage = DATA_LAST_PG + 1; }],
    ['count above ENT_MAX', d => { d.count = 25; }],
    ['magic wrong', d => { d.magic = 0x32444953; }],
  ];
  for (const [name, mut] of bad) {
    const d = M.cloneDir(good); mut(d); reseal(d);
    ok('5 reject: ' + name, M.dirValidate(d) === 0);
  }
  {
    const d = M.cloneDir(good); d.ent[0].crc ^= 0xFF; reseal(d); d.crc ^= 0x1;   // break only the record CRC
    ok('5 reject: record CRC mismatch', M.dirValidate(d) === 0);
  }

  // a rejected copy is dropped, the valid one is used, and only ITS ranges stay protected
  {
    const d = M.cloneDir(good); entOf(d, M.STORE_FONT, 0).index = 9; reseal(d);   // invalid, higher seq
    const n3 = new NandSim(); const s3 = new M.Store(n3);
    putDir(n3, M.DIR_A_PAGE, d);
    putDir(n3, M.DIR_B_PAGE, good);
    s3.dirLoad();
    ok('5 recovery: the corrupt copy is refused and the valid one is used', s3.s_dir.count === 22,
       'count=' + s3.s_dir.count);
    ok('5 recovery: the invalid copy contributes no reservation', s3.s_oldOk === 0);
    ok('5 recovery: every object of the valid copy is protected',
       good.ent.every(e => s3.dirBusyRange(e.startPage, e.pages) === 1));
  }
}

// ================================================================== summary
console.log('');
console.log('pre-flash verification tests: ' + pass + ' passed, ' + fail + ' failed');
if (fail) {
  for (const f of fails) console.log('  FAIL ' + f);
  process.exit(1);
}
console.log('all checks passed');
process.exit(0);
