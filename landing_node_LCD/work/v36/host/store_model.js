/*
 *  store_model.js -- executable model of firmware_4/app/store.c AFTER the R1/R3/R4 repair.
 *
 *  Why a model and not the C: there is no C compiler on this machine (node/git/python only), so the patch
 *  cannot be compiled or linked here. This file mirrors the patched functions one-for-one -- same names, same
 *  order of checks, same return codes -- so the tests can prove the ALGORITHM and the transaction behaviour.
 *  Every function carries the store.c line range it corresponds to; a reviewer can diff the two side by side.
 *
 *  Return codes are the firmware's: 0 ok, 2 bad kind/len, 5 len or CRC mismatch, 6 NAND write problem,
 *  7 no upload open, 8 directory full, 9 no safe free run / erase refused.
 */
'use strict';

const { PAGE_SIZE, PAGES_PER_BLK, DATA_FIRST_PG, DATA_LAST_PG, NAND_OK } = require('./nand_sim.js');

// store.h:17-22
const STORE_FONT = 1, STORE_LAYOUT = 2, STORE_MAP = 3, STORE_SET = 4, STORE_ARROW = 5, STORE_BG = 6;

const DIR_MAGIC = 0x32444952;         // "RID2"
const ENT_MAX = 24;
const BUSY_MAX = ENT_MAX + 2;         // store.c: BUSY_MAX (a generation differs by at most one entry)
const SLOT_USED = 0xA5;
const DIR_A_PAGE = 0;
const DIR_B_PAGE = PAGES_PER_BLK;

// ---------------------------------------------------------------- crc32 (crc32.c)
const T = (() => {
  const t = new Uint32Array(256);
  for (let i = 0; i < 256; i++) {
    let c = i;
    for (let k = 0; k < 8; k++) c = (c & 1) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
    t[i] = c >>> 0;
  }
  return t;
})();
function crc32(buf) {
  let c = 0xFFFFFFFF;
  for (let i = 0; i < buf.length; i++) c = T[(c ^ buf[i]) & 0xFF] ^ (c >>> 8);
  return (c ^ 0xFFFFFFFF) >>> 0;
}

// ---------------------------------------------------------------- directory record (store.c:36-55)
// Directory = magic u32, seq u32, nextPage u32, count u16, rsv u16, ent[24] (20 B each), crc u32  = 500 B
const DIR_BYTES = 4 + 4 + 4 + 2 + 2 + ENT_MAX * 20 + 4;

function emptyDir() {
  return { magic: DIR_MAGIC, seq: 1, nextPage: DATA_FIRST_PG, count: 0, rsv: 0, crc: 0, ent: [] };
}
function cloneDir(d) {
  return { magic: d.magic, seq: d.seq, nextPage: d.nextPage, count: d.count, rsv: d.rsv, crc: d.crc,
           ent: d.ent.map(e => Object.assign({}, e)) };
}
function dirToBytes(d) {
  const b = Buffer.alloc(DIR_BYTES, 0);
  b.writeUInt32LE(d.magic >>> 0, 0);
  b.writeUInt32LE(d.seq >>> 0, 4);
  b.writeUInt32LE(d.nextPage >>> 0, 8);
  b.writeUInt16LE(d.count & 0xFFFF, 12);
  b.writeUInt16LE(d.rsv & 0xFFFF, 14);
  for (let i = 0; i < ENT_MAX; i++) {
    const o = 16 + i * 20;
    const e = d.ent[i];
    if (!e) continue;
    b[o] = e.used; b[o + 1] = e.kind; b[o + 2] = e.index; b[o + 3] = e.rsv || 0;
    b.writeUInt32LE(e.startPage >>> 0, o + 4);
    b.writeUInt32LE(e.pages >>> 0, o + 8);
    b.writeUInt32LE(e.len >>> 0, o + 12);
    b.writeUInt32LE(e.crc >>> 0, o + 16);
  }
  b.writeUInt32LE(d.crc >>> 0, DIR_BYTES - 4);
  return b;
}
function bytesToDir(b) {
  const d = { magic: b.readUInt32LE(0), seq: b.readUInt32LE(4), nextPage: b.readUInt32LE(8),
              count: b.readUInt16LE(12), rsv: b.readUInt16LE(14), crc: b.readUInt32LE(DIR_BYTES - 4), ent: [] };
  for (let i = 0; i < ENT_MAX; i++) {
    const o = 16 + i * 20;
    d.ent.push({ used: b[o], kind: b[o + 1], index: b[o + 2], rsv: b[o + 3],
                 startPage: b.readUInt32LE(o + 4), pages: b.readUInt32LE(o + 8),
                 len: b.readUInt32LE(o + 12), crc: b.readUInt32LE(o + 16) });
  }
  return d;
}

// ---------------------------------------------------------------- R4: kind_index_max / dir_validate (store.c:126-220)
function kindIndexMax(kind) {
  switch (kind) {
    case STORE_FONT:   return 8;
    case STORE_LAYOUT: return 3;
    case STORE_ARROW:  return 2;
    case STORE_BG:     return 3;
    case STORE_MAP:    return 0;
    case STORE_SET:    return 0;
    default:           return 0xFF;
  }
}

function dirImgOverlaps(d, pg, pages) {
  if (!d) return 0;
  for (let i = 0; i < d.count && i < ENT_MAX; i++) {
    const e = d.ent[i];
    if (e.used !== SLOT_USED || !e.pages) continue;
    if (e.startPage < pg + pages && pg < e.startPage + e.pages) return 1;
  }
  return 0;
}

/** 1 = this copy is structurally usable, 0 = reject it. Mirrors dir_validate() exactly. */
function dirValidate(d) {
  if (!d) return 0;
  if (d.magic !== DIR_MAGIC) return 0;
  if (d.crc !== crc32(dirToBytes(Object.assign(cloneDir(d), { crc: 0 })).slice(0, DIR_BYTES - 4))) return 0;
  if (d.count > ENT_MAX) return 0;
  if (d.nextPage > DATA_LAST_PG) return 0;
  for (let i = 0; i < d.count && i < ENT_MAX; i++) {
    const e = d.ent[i];
    if (e.used !== SLOT_USED) continue;
    if (kindIndexMax(e.kind) === 0xFF) return 0;
    if (e.index > kindIndexMax(e.kind)) return 0;
    if (!e.len || !e.pages) return 0;
    if (Math.ceil(e.len / PAGE_SIZE) !== e.pages) return 0;
    if (e.startPage < DATA_FIRST_PG) return 0;
    if (e.startPage % PAGES_PER_BLK !== 0) return 0;
    if (e.startPage + e.pages > DATA_LAST_PG) return 0;
    for (let k = 0; k < i; k++) {
      const o = d.ent[k];
      if (o.used !== SLOT_USED || !o.pages) continue;
      if (o.startPage < e.startPage + e.pages && e.startPage < o.startPage + o.pages) return 0;
    }
  }
  return 1;
}

module.exports = {
  STORE_FONT, STORE_LAYOUT, STORE_MAP, STORE_SET, STORE_ARROW, STORE_BG,
  DIR_MAGIC, ENT_MAX, SLOT_USED, DIR_A_PAGE, DIR_B_PAGE, DIR_BYTES,
  crc32, emptyDir, cloneDir, dirToBytes, bytesToDir, kindIndexMax, dirImgOverlaps, dirValidate,
};

// ---------------------------------------------------------------- the store (store.c:268-460)
class Store {
  constructor(nand) { this.nand = nand; this.reset(); }

  reset() {
    this.s_dir = emptyDir();
    // V3.6 R1: compact range sets instead of two full Directory copies (the C uses BusySet, 106 B each)
    this.setA = { n: 0, full: 0, r: [] };
    this.setB = { n: 0, full: 0, r: [] };
    this.s_genLive = this.setA;      // ranges of the generation s_dir came from
    this.s_genOld  = this.setB;      // ranges of the other copy, while it can still be selected
    this.s_oldOk = 0;
    this.s_slot = 0;
    this.s_upOn = 0; this.s_needWrap = 0;
    this.s_upKind = 0; this.s_upIdx = 0; this.s_upLen = 0; this.s_upCrc = 0; this.s_upCrcRun = 0xFFFFFFFF;
    this.s_upStart = 0; this.s_upPages = 0; this.s_upWritten = 0; this.s_upBuf = []; this.s_upFill = 0;
    this.dbgCmCode = 0xFF;
    this.wasBlank = false;
  }

  // ---- generation range sets (store.c:173-239: gen_clear/gen_add/gen_from_dir/gen_merge_dir/gen_overlaps)
  genClear(g) { g.n = 0; g.full = 0; g.r = []; }

  genAdd(g, start, pages) {
    if (!pages) return;
    if (start > 0xFFFF || pages > 0xFFFF || g.n >= BUSY_MAX) { g.full = 1; return; }
    for (let i = 0; i < g.n; i++) if (g.r[i].start === start && g.r[i].pages === pages) return;
    g.r.push({ start: start, pages: pages });
    g.n++;
  }

  genFromDir(g, d) {
    this.genClear(g);
    for (let i = 0; i < d.count && i < ENT_MAX; i++) {
      const e = d.ent[i];
      if (e.used !== SLOT_USED || !e.pages) continue;
      this.genAdd(g, e.startPage, e.pages);
    }
  }

  genMergeDir(g, d) {
    for (let i = 0; i < d.count && i < ENT_MAX; i++) {
      const e = d.ent[i];
      if (e.used !== SLOT_USED || !e.pages) continue;
      this.genAdd(g, e.startPage, e.pages);
    }
  }

  genOverlaps(g, pg, pages) {
    if (g.full) return 1;
    for (let i = 0; i < g.n; i++) {
      if (g.r[i].start < pg + pages && pg < g.r[i].start + g.r[i].pages) return 1;
    }
    return 0;
  }

  /** ranges a set describes, for assertions in the tests */
  genRanges(g) { return g.full ? null : g.r.map(x => [x.start, x.start + x.pages]); }

  // ---- directory (store.c:110-192) ---------------------------------------------------------------
  dirFind(kind, index) {
    for (let i = 0; i < this.s_dir.count && i < ENT_MAX; i++) {
      const e = this.s_dir.ent[i];
      if (e.used === SLOT_USED && e.kind === kind && e.index === index) return e;
    }
    return null;
  }

  dirPut(e) {
    const p = this.dirFind(e.kind, e.index);
    if (p) { Object.assign(p, e); return 0; }
    if (this.s_dir.count >= ENT_MAX) return -1;
    this.s_dir.ent[this.s_dir.count++] = Object.assign({}, e);
    return 0;
  }

  dirLoad() {
    const ra = this.nand.readPage(DIR_A_PAGE, 0, DIR_BYTES);
    const rb = this.nand.readPage(DIR_B_PAGE, 0, DIR_BYTES);
    const a = ra ? bytesToDir(ra) : null;
    const b = rb ? bytesToDir(rb) : null;
    const okA = a ? dirValidate(a) : 0;
    const okB = b ? dirValidate(b) : 0;

    this.s_genLive = this.setA;                 // roles are re-established on every load
    this.s_genOld = this.setB;
    this.wasBlank = (!okA && !okB);

    if (!okA && !okB) {
      this.s_dir = emptyDir();
      this.genClear(this.s_genLive);
      this.genClear(this.s_genOld);
      this.s_oldOk = 0;
      this.s_slot = 0;
      return 0;
    }
    // R1: the winner is the live generation, the other copy's ranges stay protected
    if (okA && (!okB || a.seq >= b.seq)) {
      this.s_dir = a; this.s_slot = 0;
      this.genFromDir(this.s_genLive, this.s_dir);
      this.genFromDir(this.s_genOld, b);
      this.s_oldOk = okB;
    } else {
      this.s_dir = b; this.s_slot = 1;
      this.genFromDir(this.s_genLive, this.s_dir);
      this.genFromDir(this.s_genOld, a);
      this.s_oldOk = okA;
    }
    if (this.s_dir.nextPage < DATA_FIRST_PG) this.s_dir.nextPage = DATA_FIRST_PG;
    return 0;
  }

  dirCommit() {
    const next = this.s_slot ? 0 : 1;
    const page = next ? DIR_B_PAGE : DIR_A_PAGE;
    const blk = page / PAGES_PER_BLK;

    this.s_dir.seq = (this.s_dir.seq + 1) >>> 0;
    this.s_dir.crc = 0;
    this.s_dir.crc = crc32(dirToBytes(this.s_dir).slice(0, DIR_BYTES - 4));
    const out = dirToBytes(this.s_dir);

    if (this.nand.eraseBlock(blk) !== NAND_OK) return this.commitFailed(1);
    if (this.nand.writePage(out, page, 0, DIR_BYTES) !== NAND_OK) return this.commitFailed(2);

    const rb = this.nand.readPage(page, 0, DIR_BYTES);
    if (!rb) return this.commitFailed(3);                        // written, read-back refused
    if (!rb.equals(out)) return this.commitFailed(4);            // written, read-back differs

    this.dbgCmCode = 0;
    this.s_slot = next;
    const t = this.s_genLive;                    // swap: what was live becomes "the other copy"
    this.s_genLive = this.s_genOld;
    this.s_genOld = t;
    this.genFromDir(this.s_genLive, this.s_dir);
    this.s_oldOk = 1;
    return 0;
  }

  // ---- R1 allocator (store.c:486-500) ------------------------------------------------------------
  /** every commit failure ends the same way (store.c: dir_commit_failed): protect the union */
  commitFailed(code) {
    this.dbgCmCode = code;
    this.genMergeDir(this.s_genOld, this.s_dir);
    this.s_oldOk = 1;
    return -1;
  }

  dirBusyRange(pg, pages) {
    if (dirImgOverlaps(this.s_dir, pg, pages)) return 1;
    if (this.s_oldOk && this.genOverlaps(this.s_genOld, pg, pages)) return 1;
    return 0;
  }

  allocRun(blocks) {
    if (!blocks) return 0;
    const need = blocks * PAGES_PER_BLK;
    if (need > DATA_LAST_PG - DATA_FIRST_PG) return 0;

    let from = this.s_dir.nextPage;
    if (from < DATA_FIRST_PG || from > DATA_LAST_PG) from = DATA_FIRST_PG;
    from = Math.ceil(from / PAGES_PER_BLK) * PAGES_PER_BLK;
    if (from + need > DATA_LAST_PG) from = DATA_FIRST_PG;
    if (this.s_needWrap) from = DATA_FIRST_PG;

    for (let lap = 0; lap < 2; lap++) {
      for (let cand = (lap === 0 ? from : DATA_FIRST_PG); cand + need <= DATA_LAST_PG; cand += PAGES_PER_BLK) {
        if (lap === 1 && cand >= from) break;
        if (!this.dirBusyRange(cand, need)) return cand;
      }
    }
    return 0;
  }

  // ---- lifecycle (store.c:714, :450, :268-448) ----------------------------------------------------
  init() {
    this.dirLoad();
    if (this.wasBlank) this.dirCommit();       // store.c:876 "blank device: publish an empty directory"
    return 0;
  }

  abort() { this.s_upOn = 0; this.s_upFill = 0; this.s_upBuf = []; }

  begin(kind, index, len, crc) {
    if (this.s_upOn) this.abort();
    if (!len || kind < STORE_FONT || kind > STORE_BG) return 2;

    this.s_upKind = kind; this.s_upIdx = index; this.s_upLen = len; this.s_upCrc = crc >>> 0;
    this.s_upCrcRun = 0xFFFFFFFF; this.s_upWritten = 0; this.s_upFill = 0; this.s_upBuf = [];
    this.s_upPages = Math.ceil(len / PAGE_SIZE);

    const blocks = Math.ceil(this.s_upPages / PAGES_PER_BLK);
    const start = this.allocRun(blocks);
    if (!start) { this.s_upOn = 0; return 9; }          // clean failure: nothing erased, dropped or committed
    this.s_upStart = start;
    this.s_needWrap = 0;

    for (let b = 0; b < blocks; b++) {
      if (this.nand.eraseBlock(start / PAGES_PER_BLK + b) !== NAND_OK) { this.s_upOn = 0; return 9; }
    }
    this.s_upOn = 1;
    return 0;
  }

  data(buf) {
    if (!this.s_upOn) return 7;
    const room = this.s_upLen - (this.s_upWritten + this.s_upFill);
    const len = Math.min(buf.length, room);
    for (let i = 0; i < len; i++) {
      let c = (this.s_upCrcRun ^ buf[i]) >>> 0;
      for (let k = 0; k < 8; k++) c = (c & 1) ? ((c >>> 1) ^ 0xEDB88320) : (c >>> 1);
      this.s_upCrcRun = c >>> 0;
      this.s_upBuf.push(buf[i]);
      if (this.s_upBuf.length >= PAGE_SIZE) {
        const page = this.s_upStart + (this.s_upWritten / PAGE_SIZE);
        if (this.nand.writePage(Buffer.from(this.s_upBuf), page, 0, PAGE_SIZE) !== NAND_OK) { this.s_needWrap = 1; return 6; }
        this.s_upWritten += PAGE_SIZE;
        this.s_upBuf = []; this.s_upFill = 0;
      } else {
        this.s_upFill = this.s_upBuf.length;
      }
    }
    return 0;
  }

  end() {
    if (!this.s_upOn) return 7;
    if (this.s_upWritten + this.s_upFill !== this.s_upLen) { this.s_upOn = 0; return 5; }
    if (((this.s_upCrcRun ^ 0xFFFFFFFF) >>> 0) !== (this.s_upCrc >>> 0)) { this.s_upOn = 0; return 5; }
    if (this.s_upFill) {
      const page = this.s_upStart + (this.s_upWritten / PAGE_SIZE);
      const pb = Buffer.from(this.s_upBuf);
      if (this.nand.writePage(pb, page, 0, pb.length) !== NAND_OK) { this.s_upOn = 0; return 6; }
    }

    const e = { used: SLOT_USED, kind: this.s_upKind, index: this.s_upIdx, rsv: 0,
                startPage: this.s_upStart, pages: this.s_upPages, len: this.s_upLen, crc: this.s_upCrc };
    this.s_upOn = 0;

    // R3 rollback state: exactly what dirPut() can change (the C keeps 30 bytes, not a Directory copy)
    const p0 = this.dirFind(this.s_upKind, this.s_upIdx);
    const hadPrev = !!p0;
    const prev = hadPrev ? Object.assign({}, p0) : null;
    const count0 = this.s_dir.count;
    const nextPage0 = this.s_dir.nextPage;

    if (this.dirPut(e) !== 0) return 8;                        // directory full: s_dir untouched
    this.s_dir.nextPage = this.s_upStart + this.s_upPages;
    if (this.dirCommit() !== 0) {
      if (hadPrev) {
        const q = this.dirFind(this.s_upKind, this.s_upIdx);
        if (q) Object.assign(q, prev);
      } else if (this.s_dir.count > count0) {
        this.s_dir.count = count0;                            // the appended entry is uncommitted
      }
      this.s_dir.nextPage = nextPage0;
      return 6;
    }
    return 0;
  }

  wipe() {
    for (const e of this.s_dir.ent) { e.used = 0; e.kind = 0; e.index = 0; e.pages = 0; e.len = 0; }
    this.s_dir.count = 0;
    this.s_dir.nextPage = DATA_FIRST_PG;
    if (this.dirCommit() !== 0) {
      // s_dir is already empty in RAM; the copy that is still live on the media holds the pre-wipe entries
      this.s_genOld.n = this.s_genLive.n;
      this.s_genOld.full = this.s_genLive.full;
      this.s_genOld.r = this.s_genLive.r.map(x => ({ start: x.start, pages: x.pages }));
      this.s_oldOk = (this.s_genOld.n || this.s_genOld.full) ? 1 : 0;
      return -1;
    }
    this.genClear(this.s_genOld);
    this.s_oldOk = 0;
    this.genFromDir(this.s_genLive, this.s_dir);
    return 0;
  }

  // ---- read path (store.c:522-562) ----------------------------------------------------------------
  objFind(kind, index) { return this.dirFind(kind, index); }

  objLen(kind, index) {
    const e = this.dirFind(kind, index);
    return e ? e.len : 0;
  }

  objRead(kind, index, off, len) {
    const e = this.dirFind(kind, index);
    if (!e || off >= e.len) return null;
    const n = Math.min(len, e.len - off);
    const out = Buffer.alloc(n);
    let done = 0;
    while (done < n) {
      const byteAddr = e.startPage * PAGE_SIZE + off + done;
      const page = Math.floor(byteAddr / PAGE_SIZE);
      const addr = byteAddr % PAGE_SIZE;
      const chunk = Math.min(n - done, PAGE_SIZE - addr);
      this.nand.readPage(page, addr, chunk).copy(out, done);
      done += chunk;
    }
    return out;
  }

  /** reboot: RAM state is lost, the media is not. */
  powerCycle() { this.reset(); this.dirLoad(); }
}

module.exports.Store = Store;
