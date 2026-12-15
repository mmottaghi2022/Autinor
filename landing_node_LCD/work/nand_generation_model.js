//
//  nand_generation_model.js -- host-side model of the NAND object store, used to test the
//  power-fail behaviour of two allocation strategies WITHOUT touching hardware or production source.
//
//  Modelled faithfully from firmware_2/app/store.c:
//    page 2048 B, block 64 pages, erase granularity = block, a page programs only once per erase
//    directory = magic + seq + count + entries + CRC-32 in one page, copies in block 0 / block 1
//    dir_commit(): erase destination block -> write -> READ BACK AND COMPARE -> only then accept
//    END checks length and CRC before anything is written; ABORT touches no NAND
//    allocation is block-aligned and the target blocks are erased first
//    on overlap with live entries the entries are DROPPED AND COMMITTED FIRST  (store.c:323-335)
//
//  Not modelled: NAND timing, ECC, the spare area, disk.c's FAT volume, the renderer.
//
//  BASELINE = the current store (append log, drop-before-erase, one commit per object)
//  STAGED   = proposed two-generation staging: the active COMPLETE directory is never rewritten;
//             uploads go to the inactive slot as STATE_STAGING; APPLY promotes it to COMPLETE.
//
"use strict";

const PAGE = 2048;
const PER_BLK = 64;

class PowerCut extends Error {}

const CRC_TAB = (() => {
  const t = new Int32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = (c & 1) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
    t[n] = c;
  }
  return t;
})();

function crc32(buf) {
  let c = 0xFFFFFFFF;
  for (let i = 0; i < buf.length; i++) c = CRC_TAB[(c ^ buf[i]) & 0xFF] ^ (c >>> 8);
  return (c ^ 0xFFFFFFFF) >>> 0;
}

class Nand {
  constructor(blocks) {
    this.blocks = blocks;
    this.page = new Map();
    this.badBlocks = new Set();
    this.ops = 0;
    this.cutAt = 0;
    this.cuts = 0;
  }
  _tick() {
    this.ops++;
    if (this.cutAt && this.ops >= this.cutAt) { this.cutAt = 0; this.cuts++; throw new PowerCut(); }
  }
  isErased(p) { const v = this.page.get(p); return v === undefined || v === null; }
  eraseBlock(b) {
    this._tick();
    if (this.badBlocks.has(b)) return false;
    for (let i = 0; i < PER_BLK; i++) this.page.set(b * PER_BLK + i, null);
    return true;
  }
  programPage(p, buf) {
    if (this.badBlocks.has(Math.floor(p / PER_BLK))) { this._tick(); return false; }
    if (!this.isErased(p)) { this._tick(); return false; }
    if (this.torn && this.cutAt === this.ops + 1) {          // power lost DURING the program:
      const out = Buffer.alloc(PAGE, 0xFF);                  // half the page is written
      Buffer.from(buf.subarray(0, Math.floor(buf.length / 2))).copy(out, 0);
      this.page.set(p, out);
      this._tick();
    }
    this._tick();
    const out = Buffer.alloc(PAGE, 0xFF);
    Buffer.from(buf).copy(out, 0);
    this.page.set(p, out);
    return true;
  }
  readPage(p) { const v = this.page.get(p); return v ? v : Buffer.alloc(PAGE, 0xFF); }
}

// ------------------------------------------------------------ directory ----
// 16 B header + 24 x 20 B entries + 4 B CRC = 500 B, exactly store.c's struct sizes.
// The header's unused `rsv` becomes  state | gen<<8  -- no size change.
const DIR_MAGIC = 0x32444952;
const ENT_MAX = 24;
const SLOT_USED = 0xA5;
const COMPLETE = 1;
const STAGING = 0;

function serDir(d) {
  const b = Buffer.alloc(500, 0);
  b.writeUInt32LE(DIR_MAGIC, 0);
  b.writeUInt32LE(d.seq >>> 0, 4);
  b.writeUInt32LE(d.nextPage >>> 0, 8);
  b.writeUInt16LE(d.ent.length, 12);
  b.writeUInt16LE(((d.state & 0xFF) | ((d.gen & 0xFF) << 8)) & 0xFFFF, 14);
  d.ent.forEach((e, i) => {
    const o = 16 + i * 20;
    b.writeUInt8(SLOT_USED, o);
    b.writeUInt8(e.kind, o + 1);
    b.writeUInt8(e.index, o + 2);
    b.writeUInt8(0, o + 3);
    b.writeUInt32LE(e.startPage >>> 0, o + 4);
    b.writeUInt32LE(e.pages >>> 0, o + 8);
    b.writeUInt32LE(e.len >>> 0, o + 12);
    b.writeUInt32LE(e.crc >>> 0, o + 16);
  });
  b.writeUInt32LE(crc32(b.subarray(0, 496)), 496);
  return b;
}

function parseDir(b) {
  if (b.readUInt32LE(0) !== DIR_MAGIC) return null;
  if (b.readUInt32LE(496) !== crc32(b.subarray(0, 496))) return null;
  const d = {
    seq: b.readUInt32LE(4), nextPage: b.readUInt32LE(8),
    state: b.readUInt16LE(14) & 0xFF, gen: (b.readUInt16LE(14) >> 8) & 0xFF, ent: [],
  };
  const n = Math.min(b.readUInt16LE(12), ENT_MAX);
  for (let i = 0; i < n; i++) {
    const o = 16 + i * 20;
    if (b.readUInt8(o) !== SLOT_USED) continue;
    d.ent.push({
      kind: b.readUInt8(o + 1), index: b.readUInt8(o + 2),
      startPage: b.readUInt32LE(o + 4), pages: b.readUInt32LE(o + 8),
      len: b.readUInt32LE(o + 12), crc: b.readUInt32LE(o + 16),
    });
  }
  return d;
}

const DIR_PAGE = [0, PER_BLK];
function cloneDir(d) { return JSON.parse(JSON.stringify(d)); }
function readSlots(n) { return { a: parseDir(n.readPage(DIR_PAGE[0])), b: parseDir(n.readPage(DIR_PAGE[1])) }; }

function commitTo(n, slot, d) {
  const page = DIR_PAGE[slot];
  if (!n.eraseBlock(Math.floor(page / PER_BLK))) return false;
  const buf = serDir(d);
  if (!n.programPage(page, buf)) return false;
  const rb = n.readPage(page);
  for (let i = 0; i < buf.length; i++) if (rb[i] !== buf[i]) return false;
  return true;
}

function findEnt(d, kind, index) { return d.ent.find(e => e.kind === kind && e.index === index) || null; }
function putEnt(d, e) {
  const p = findEnt(d, e.kind, e.index);
  if (p) { Object.assign(p, e); return true; }
  if (d.ent.length >= ENT_MAX) return false;
  d.ent.push(e); return true;
}
function referenced(d) {
  const s = new Set();
  if (!d) return s;
  for (const e of d.ent) for (let i = 0; i < e.pages; i++) s.add(e.startPage + i);
  return s;
}

// ============================================================= BASELINE =====
// The current store: append-only log, block-aligned, drop-and-commit on overlap, one commit per object.
class Baseline {
  constructor(nand, firstPg, lastPg) {
    this.n = nand; this.firstPg = firstPg; this.lastPg = lastPg; this.dir = null; this.slot = 0;
  }
  boot() {
    const { a, b } = readSlots(this.n);
    if (a && (!b || a.seq >= b.seq)) { this.dir = a; this.slot = 0; }
    else if (b) { this.dir = b; this.slot = 1; }
    else { this.dir = { seq: 1, state: COMPLETE, gen: 1, nextPage: this.firstPg, ent: [] }; this.slot = 0; }
    if (this.dir.nextPage < this.firstPg) this.dir.nextPage = this.firstPg;
    return this.dir;
  }
  _overlaps(pg, pages) { return this.dir.ent.some(e => e.startPage < pg + pages && pg < e.startPage + e.pages); }
  _commit(d) {
    const other = this.slot ? 0 : 1;
    if (!commitTo(this.n, other, d)) return false;
    this.dir = d; this.slot = other; return true;
  }
  uploadObject(kind, index, bytes) {
    const crc = crc32(bytes);
    const pages = Math.ceil(bytes.length / PAGE);
    const blocks = Math.ceil(pages / PER_BLK);
    let start = Math.ceil(this.dir.nextPage / PER_BLK) * PER_BLK;
    if (start + blocks * PER_BLK > this.lastPg) start = this.firstPg;
    if (start + blocks * PER_BLK > this.lastPg) return { err: 9 };

    if (this._overlaps(start, blocks * PER_BLK)) {
      // store.c:323-335 -- entries whose pages are about to be erased are dropped FIRST, and that
      // commit is what makes the previously active pack partially disappear
      this.dir.ent = this.dir.ent.filter(e => !(e.startPage < start + blocks * PER_BLK && start < e.startPage + e.pages));
      const d = cloneDir(this.dir); d.seq++;
      if (!this._commit(d)) return { err: 9 };
    }
    for (let b = 0; b < blocks; b++) if (!this.n.eraseBlock(Math.floor(start / PER_BLK) + b)) return { err: 9 };
    for (let p = 0; p < pages; p++) {
      if (!this.n.programPage(start + p, bytes.subarray(p * PAGE, Math.min(bytes.length, (p + 1) * PAGE)))) return { err: 6 };
    }
    putEnt(this.dir, { kind, index, startPage: start, pages, len: bytes.length, crc });
    const d = cloneDir(this.dir); d.seq++; d.nextPage = start + pages;
    if (!this._commit(d)) return { err: 6 };
    return { ok: 1 };
  }
}

// =============================================================== STAGED =====
// Proposed: the active COMPLETE directory is never rewritten. A new generation is staged in the
// inactive slot with state=STAGING; APPLY promotes it to COMPLETE. Allocation never touches a page
// referenced by the active or staged directory (tier 1) and may reclaim pages referenced only by an
// older COMPLETE generation (tier 2, delayed reclamation).
class Staged {
  constructor(nand, firstPg, lastPg) {
    this.n = nand; this.firstPg = firstPg; this.lastPg = lastPg;
    this.active = null; this.slot = 0; this.stage = null; this.stageSlot = -1; this.other = null;
  }
  boot() {
    const { a, b } = readSlots(this.n);
    const cand = [];
    if (a) cand.push({ d: a, s: 0 });
    if (b) cand.push({ d: b, s: 1 });
    this.stage = null; this.stageSlot = -1;
    if (!cand.length) {
      this.active = { seq: 1, state: COMPLETE, gen: 1, nextPage: this.firstPg, ent: [] };
      this.slot = 0; this.other = null; return this.active;
    }
    const complete = cand.filter(c => c.d.state === COMPLETE);
    const pool = complete.length ? complete : cand;      // a STAGING dir is never preferred
    pool.sort((x, y) => y.d.seq - x.d.seq);
    this.active = pool[0].d; this.slot = pool[0].s;
    this.other = cand.find(c => c.s !== this.slot) || null;
    return this.active;
  }
  _refUnion() {
    const s = new Set();
    for (const p of referenced(this.active)) s.add(p);
    if (this.stage) for (const p of referenced(this.stage)) s.add(p);
    if (this.other) for (const p of referenced(this.other.d)) s.add(p);
    return s;
  }
  _onlyOther() {
    const mine = new Set();
    for (const p of referenced(this.active)) mine.add(p);
    if (this.stage) for (const p of referenced(this.stage)) mine.add(p);
    const s = new Set();
    if (this.other) for (const p of referenced(this.other.d)) if (!mine.has(p)) s.add(p);
    return s;
  }
  _findRun(pages, skip) {
    const blocks = Math.ceil(pages / PER_BLK);
    const b0 = Math.floor(this.firstPg / PER_BLK), b1 = Math.floor(this.lastPg / PER_BLK);
    skip = skip || new Set();
    for (let pass = 0; pass < 2; pass++) {
      const banned = this._refUnion();
      if (pass === 1) for (const p of this._onlyOther()) banned.delete(p);
      for (let b = b0; b + blocks <= b1; b++) {
        if (skip.has(b)) continue;
        let free = true;
        for (let i = 0; i < blocks * PER_BLK; i++) if (banned.has(b * PER_BLK + i)) { free = false; break; }
        if (free) return b * PER_BLK;
      }
    }
    return -1;
  }
  _allocAndErase(pages) {                                // bad-block handling: skip and retry
    const blocks = Math.ceil(pages / PER_BLK);
    const skip = new Set();
    for (let t = 0; t < 8; t++) {
      const start = this._findRun(pages, skip);
      if (start < 0) return -1;
      let ok = true;
      for (let b = 0; b < blocks; b++) {
        const blk = Math.floor(start / PER_BLK) + b;
        if (!this.n.eraseBlock(blk)) { skip.add(blk); ok = false; break; }
      }
      if (ok) return start;
    }
    return -1;
  }
  uploadObject(kind, index, bytes) {
    const crc = crc32(bytes);
    const pages = Math.ceil(bytes.length / PAGE);
    if (!this.stage) {
      const st = cloneDir(this.active);
      st.seq++; st.state = STAGING; st.gen = (this.active.gen % 255) + 1; st.nextPage = 0;
      this.stageSlot = this.slot ? 0 : 1;                // the INACTIVE slot
      if (!commitTo(this.n, this.stageSlot, st)) { this.stage = null; return { err: 6 }; }
      this.stage = st;
    }
    const start = this._allocAndErase(pages);
    if (start < 0) return { err: 9 };
    for (let p = 0; p < pages; p++) {
      if (!this.n.programPage(start + p, bytes.subarray(p * PAGE, Math.min(bytes.length, (p + 1) * PAGE)))) return { err: 6 };
    }
    putEnt(this.stage, { kind, index, startPage: start, pages, len: bytes.length, crc });
    const d = cloneDir(this.stage);
    if (!commitTo(this.n, this.stageSlot, d)) { this.stage = null; return { err: 6 }; }
    this.stage = d;
    return { ok: 1 };
  }
  activate() {                                           // = APPLY
    if (!this.stage) return { err: 7 };
    const d = cloneDir(this.stage);
    d.state = COMPLETE; d.seq++;
    if (!commitTo(this.n, this.stageSlot, d)) return { err: 6 };
    this.other = { d: this.active, s: this.slot };
    this.active = d; this.slot = this.stageSlot;
    this.stage = null; this.stageSlot = -1;
    return { ok: 1 };
  }
}

// ============================================================== harness =====
const FIRST_PG = 2 * PER_BLK;                  // store.c: DATA_FIRST_PG

function packBytes(id, k, i, len) {
  const b = Buffer.alloc(len);
  let s = (id * 7919 + k * 131 + i * 17 + 1) >>> 0;
  for (let n = 0; n < len; n++) { s = (s * 1103515245 + 12345) >>> 0; b[n] = (s >>> 16) & 0xFF; }
  return b;
}
const PACK_DEF = [{ k: 1, i: 0, len: 3 * PAGE }, { k: 2, i: 0, len: 2 * PAGE + 100 },
                  { k: 3, i: 0, len: 4 * PAGE }, { k: 6, i: 0, len: 5 * PAGE }];
function packObjs(id) { return PACK_DEF.map(o => ({ k: o.k, i: o.i, b: packBytes(id, o.k, o.i, o.len) })); }

function readObj(nand, e) {
  const out = Buffer.alloc(e.len);
  for (let p = 0; p < e.pages; p++)
    nand.readPage(e.startPage + p).copy(out, p * PAGE, 0, Math.max(0, Math.min(PAGE, e.len - p * PAGE)));
  return out;
}

function classify(nand, dir) {
  if (!dir || !dir.ent.length) return 'EMPTY';
  const P = { 1: packObjs(1), 2: packObjs(2) };
  const from = new Set();
  let corrupt = false;
  for (const e of dir.ent) {
    const got = readObj(nand, e);
    if (crc32(got) !== e.crc) { corrupt = true; continue; }
    let hit = 0;
    for (const id of [1, 2]) {
      const w = P[id].find(o => o.k === e.kind && o.i === e.index);
      if (w && w.b.equals(got)) hit = id;
    }
    if (!hit) corrupt = true; else from.add(hit);
  }
  if (corrupt) return 'CORRUPT';
  if (from.size > 1) return 'MIXED';
  const id = [...from][0];
  const miss = P[id].filter(o => !dir.ent.some(e => e.kind === o.k && e.index === o.i)).length;
  return miss ? 'PARTIAL' : (id === 1 ? 'OLD' : 'NEW');
}

function cloneNand(n) {
  const m = new Nand(n.blocks);
  for (const [k, v] of n.page) m.page.set(k, v ? Buffer.from(v) : null);
  for (const b of n.badBlocks) m.badBlocks.add(b);
  return m;
}
function writePack(s, id) {
  for (const o of packObjs(id)) { const r = s.uploadObject(o.k, o.i, o.b); if (r.ok !== 1) return r; }
  return { ok: 1 };
}

// every entry of this directory must read back with a matching CRC and the expected count
function verifyDir(nand, dir, want) {
  if (!dir || dir.ent.length !== want) return 'entries=' + (dir ? dir.ent.length : -1);
  for (const e of dir.ent) if (crc32(readObj(nand, e)) !== e.crc) return 'crc k' + e.kind + 'i' + e.index;
  return 'ok';
}

function sweep(name, Store, blocks, step2, torn, expectMixed) {
  const lastPg = blocks * PER_BLK;
  const dev = new Nand(blocks);
  const s1 = new Store(dev, FIRST_PG, lastPg); s1.boot();
  if (writePack(s1, 1).ok !== 1) throw new Error(name + ': pack 1 failed');
  if (s1.activate) { if (s1.activate().ok !== 1) throw new Error(name + ': activate 1 failed'); }
  const rb0 = new Store(dev, FIRST_PG, lastPg);
  if (classify(dev, rb0.boot()) !== 'OLD') throw new Error(name + ': pack 1 not OLD after reboot');

  const probe = cloneNand(dev);
  const sp = new Store(probe, FIRST_PG, lastPg); sp.boot();
  step2(sp);
  const total = probe.ops;

  const seen = {}; let bad = 0, first = null;
  for (let cut = 1; cut <= total; cut++) {
    const d = cloneNand(dev); d.cutAt = cut; d.torn = !!torn;
    const s = new Store(d, FIRST_PG, lastPg);
    try { s.boot(); step2(s); } catch (e) { if (!(e instanceof PowerCut)) throw e; }
    d.cutAt = 0;
    const rb = new Store(d, FIRST_PG, lastPg);
    const c = classify(d, rb.boot());
    seen[c] = (seen[c] || 0) + 1;
    if (c !== 'OLD' && c !== 'NEW') { bad++; first = first || ('cut ' + cut + ' -> ' + c); }
  }
  const s = Object.keys(seen).sort().map(k => k + '=' + seen[k]).join(' ');
  const good = expectMixed ? (bad > 0) : (bad === 0);
  const tag = expectMixed ? (bad > 0 ? 'defect  ' : 'FAIL    ') : (bad ? 'FAIL ' : 'pass ');
  return { name, total, bad, text: tag + name.padEnd(40) + ' ops=' +
    String(total).padStart(3) + '  ' + s + (first ? '   first bad: ' + first : '') };
}

const out = [];
function say(x) { out.push(x); }
function check(name, cond, extra) { say((cond ? 'pass ' : 'FAIL ') + name.padEnd(40) + (extra || '')); }

say('NAND generation / power-fail model   page=' + PAGE + 'B  block=' + PER_BLK +
    ' pages  data area from page ' + FIRST_PG);
say('');

// ---- 1/2: the current store -- these two are EXPECTED to reproduce the defect ------
say(sweep('BASELINE 64 blk (no wrap)', Baseline, 64, s => writePack(s, 2), false, true).text);
say(sweep('BASELINE  8 blk (log wrap)', Baseline, 8, s => writePack(s, 2), false, true).text);
say('');

// ---- 3/4: the proposed staging ----------------------------------------------
const stage2 = s => { const r = writePack(s, 2); if (r.ok === 1) s.activate(); return r; };
say(sweep('STAGED   64 blk', Staged, 64, stage2).text);
say(sweep('STAGED    8 blk (cannot hold 2 packs)', Staged, 8, stage2).text);
say('');

// ---- 5: bad blocks are skipped, the pack still completes --------------------
{
  const blocks = 32, lastPg = blocks * PER_BLK;
  const dev = new Nand(blocks);
  const a = new Staged(dev, FIRST_PG, lastPg); a.boot();
  writePack(a, 1); a.activate();
  const b = new Staged(dev, FIRST_PG, lastPg); b.boot();
  dev.badBlocks.add(6); dev.badBlocks.add(7);              // the first two free blocks
  const r = writePack(b, 2);
  b.activate();
  const rb = new Staged(dev, FIRST_PG, lastPg);
  const c = classify(dev, rb.boot());
  check('STAGED skips bad blocks 6,7', r.ok === 1 && c === 'NEW', 'result=' + c);
}

// ---- 6: capacity exhaustion keeps the previous pack -------------------------
{
  const blocks = 6, lastPg = blocks * PER_BLK;             // room for one 4-block pack only
  const dev = new Nand(blocks);
  const a = new Staged(dev, FIRST_PG, lastPg); a.boot();
  writePack(a, 1); a.activate();
  const b = new Staged(dev, FIRST_PG, lastPg); b.boot();
  const r = writePack(b, 2);
  const rb = new Staged(dev, FIRST_PG, lastPg);
  const c = classify(dev, rb.boot());
  check('STAGED exhausted -> NAK 9, old kept', r.ok !== 1 && c === 'OLD',
        'err=' + r.err + ' active=' + c);
}

// ---- 7: a staged but un-activated pack is never used -----------------------
{
  const blocks = 32, lastPg = blocks * PER_BLK;
  const dev = new Nand(blocks);
  const a = new Staged(dev, FIRST_PG, lastPg); a.boot();
  writePack(a, 1); a.activate();
  const b = new Staged(dev, FIRST_PG, lastPg); b.boot();
  writePack(b, 2);                                         // no activate()
  const rb = new Staged(dev, FIRST_PG, lastPg);
  const c = classify(dev, rb.boot());
  check('STAGED staged-not-activated stays OLD', c === 'OLD', 'active=' + c);
}

// ---- 8: a completed and activated pack really becomes the active one --------
{
  const blocks = 64, lastPg = blocks * PER_BLK;
  const dev = new Nand(blocks);
  const a = new Staged(dev, FIRST_PG, lastPg); a.boot();
  writePack(a, 1); a.activate();
  const b = new Staged(dev, FIRST_PG, lastPg); b.boot();
  writePack(b, 2);
  const act = b.activate();
  const rb = new Staged(dev, FIRST_PG, lastPg);
  const c = classify(dev, rb.boot());
  check('STAGED completed+activated -> NEW', act.ok === 1 && c === 'NEW', 'result=' + c);
}

// ---- 9: two generations fit in 10 blocks; a third needs tier-2 reclamation ---
{
  const blocks = 10, lastPg = blocks * PER_BLK;            // blocks 2..9 = 8 = two 4-block packs
  const dev = new Nand(blocks);
  let s = new Staged(dev, FIRST_PG, lastPg); s.boot(); writePack(s, 1); s.activate();
  s = new Staged(dev, FIRST_PG, lastPg); s.boot();
  const r2 = writePack(s, 2); s.activate();
  let rb = new Staged(dev, FIRST_PG, lastPg);
  const c2 = classify(dev, rb.boot());
  s = new Staged(dev, FIRST_PG, lastPg); s.boot();
  const r3 = writePack(s, 2);                              // third generation, same bytes
  const a3 = s.activate();
  rb = new Staged(dev, FIRST_PG, lastPg);
  const v = verifyDir(dev, rb.boot(), 4);
  check('STAGED 10 blk: two generations fit', r2.ok === 1 && c2 === 'NEW', 'result=' + c2);
  check('STAGED 10 blk: 3rd gen reclaims (tier 2)', r3.ok === 1 && a3.ok === 1 && v === 'ok', 'v=' + v);
}

// ---- 10: power lost DURING a page program (half-written page) ---------------
say(sweep('STAGED   64 blk, torn pages', Staged, 64, stage2, true).text);
say(sweep('BASELINE 64 blk, torn pages', Baseline, 64, s => writePack(s, 2), true, true).text);

const fails = out.filter(l => l.startsWith('FAIL')).length;
say('');
say(fails ? (fails + ' FAILURE(S)') : 'all checks passed');
console.log(out.join('\n'));
process.exitCode = fails ? 1 : 0;
