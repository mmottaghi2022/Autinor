/*
 *  nand_sim.js -- deterministic NAND model for the store-repair tests (work/v36).
 *
 *  Geometry is the real one (nand.h:4, store.c:19-34):
 *      page  = 2048 B, block = 64 pages
 *      page 0            directory copy A
 *      page 64           directory copy B
 *      pages 128..32767  object data
 *      page 32768..      FAT volume  -> ANY access here aborts the test (R1 requirement 15)
 *
 *  It records every operation so a test can assert on what the store actually did (erase/program/read), and it
 *  can inject the failures the repair report enumerates: an erase that fails, a program that fails, and a
 *  program that is cut short (power loss while a page is being written).
 */
'use strict';

const PAGE_SIZE = 2048;
const PAGES_PER_BLK = 64;
const DATA_FIRST_PG = 2 * PAGES_PER_BLK;                       // 128
const DATA_LAST_PG = 512 * PAGES_PER_BLK;                      // 32768 - first FAT page
const NAND_OK = 0;
const NAND_ERR = 1;

class NandSim {
  constructor() {
    this.pages = new Map();        // pageNo -> Buffer(2048)
    this.ops = [];                 // { op, page|block, fault }
    this.failEraseBlocks = new Set();
    this.failProgramPages = new Set();
    this.shortProgramPages = new Set();
    this.failReadPages = new Set();
    this.reads = 0;
  }

  // ---- guards -------------------------------------------------------------------------------------
  _guard(page, what) {
    if (!Number.isInteger(page) || page < 0 || page >= DATA_LAST_PG) {
      throw new Error('FAT-VOLUME VIOLATION: ' + what + ' at page ' + page +
                      ' (object area ends at ' + DATA_LAST_PG + ')');
    }
  }

  // ---- primitive operations (same contracts as nand.c) --------------------------------------------
  eraseBlock(block) {
    const first = block * PAGES_PER_BLK;
    this._guard(first, 'erase');
    this._guard(first + PAGES_PER_BLK - 1, 'erase');
    if (this.failEraseBlocks.has(block)) {
      this.ops.push({ op: 'erase', block: block, fault: 'fail' });
      return NAND_ERR;
    }
    for (let i = 0; i < PAGES_PER_BLK; i++) this.pages.delete(first + i);
    this.ops.push({ op: 'erase', block: block });
    return NAND_OK;
  }

  writePage(buf, page, addrInPage, len) {
    this._guard(page, 'program');
    if (this.failProgramPages.has(page)) {
      this.ops.push({ op: 'prog', page: page, fault: 'fail' });
      return NAND_ERR;
    }
    const prev = this.pages.get(page) || Buffer.alloc(PAGE_SIZE, 0xFF);
    const next = Buffer.from(prev);
    let n = len;
    if (this.shortProgramPages.has(page)) {          // power cut mid-program: only half the bytes land
      n = Math.max(1, Math.floor(len / 2));
      this.ops.push({ op: 'prog', page: page, fault: 'short', bytes: n });
    } else {
      this.ops.push({ op: 'prog', page: page, bytes: n });
    }
    buf.copy(next, addrInPage, 0, n);
    this.pages.set(page, next);
    return NAND_OK;
  }

  readPage(page, addrInPage, len) {
    this._guard(page, 'read');
    this.reads++;
    if (this.failReadPages.has(page)) {
      this.ops.push({ op: 'read', page: page, fault: 'fail' });
      return null;                                  // the model's NAND_ERR: no bytes, status failed
    }
    this.ops.push({ op: 'read', page: page });
    const p = this.pages.get(page) || Buffer.alloc(PAGE_SIZE, 0xFF);
    return Buffer.from(p.slice(addrInPage, addrInPage + len));
  }

  isErased(page) {
    const p = this.pages.get(page);
    if (!p) return true;
    for (let i = 0; i < p.length; i++) if (p[i] !== 0xFF) return false;
    return true;
  }

  // ---- test helpers -------------------------------------------------------------------------------
  clearLog() { this.ops = []; }
  erases()   { return this.ops.filter(o => o.op === 'erase'); }
  progs()    { return this.ops.filter(o => o.op === 'prog'); }
  eraseBlocks() { return this.erases().map(o => o.block); }
  dirtyOps() { return this.ops.filter(o => o.op === 'erase' || o.op === 'prog'); }

  /** raw bytes of a page range, for "did anything change" assertions */
  pageBytes(page) { return Buffer.from(this.pages.get(page) || Buffer.alloc(PAGE_SIZE, 0xFF)); }

  /** copy of the whole media, to prove a failed operation changed nothing */
  snapshot() {
    const m = new Map();
    for (const [k, v] of this.pages) m.set(k, Buffer.from(v));
    return m;
  }
  sameAs(snap) {
    if (snap.size !== this.pages.size) return false;
    for (const [k, v] of snap) {
      const cur = this.pages.get(k);
      if (!cur || !cur.equals(v)) return false;
    }
    return true;
  }
}

module.exports = {
  NandSim, PAGE_SIZE, PAGES_PER_BLK, DATA_FIRST_PG, DATA_LAST_PG, NAND_OK, NAND_ERR,
};
