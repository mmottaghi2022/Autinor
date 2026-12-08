/*
 *  store_legacy_check.js -- does the repair actually change the outcome?
 *
 *  This runs the SAME scenario against (a) the pre-patch allocator, reconstructed from store.c.orig
 *  STORE_Begin() lines 450-499, and (b) the repaired one. If both survived, the tests above would be
 *  meaningless. Expected result: the legacy store loses the object, the repaired store keeps it.
 *
 *      node work/v36/host/store_legacy_check.js
 */
'use strict';
const { NandSim, PAGE_SIZE, PAGES_PER_BLK, DATA_FIRST_PG, DATA_LAST_PG, NAND_OK } = require('./nand_sim.js');
const M = require('./store_model.js');

/** the allocator as it was before the patch: align, wrap, drop live entries, COMMIT the drop, then erase */
class LegacyStore extends M.Store {
  dirOverlaps(pg, pages) { return M.dirImgOverlaps(this.s_dir, pg, pages); }

  dirDropRange(pg, pages) {
    let dropped = 0;
    for (let i = 0; i < this.s_dir.count && i < M.ENT_MAX; i++) {
      const e = this.s_dir.ent[i];
      if (e.used !== M.SLOT_USED || !e.pages) continue;
      if (e.startPage >= pg + pages || pg >= e.startPage + e.pages) continue;
      e.used = 0;
      dropped = 1;
    }
    return dropped;
  }

  begin(kind, index, len, crc) {
    if (this.s_upOn) this.abort();
    if (!len || kind < M.STORE_FONT || kind > M.STORE_BG) return 2;

    this.s_upKind = kind; this.s_upIdx = index; this.s_upLen = len; this.s_upCrc = crc >>> 0;
    this.s_upCrcRun = 0xFFFFFFFF; this.s_upWritten = 0; this.s_upFill = 0; this.s_upBuf = [];
    this.s_upPages = Math.ceil(len / PAGE_SIZE);

    let start = Math.ceil(this.s_dir.nextPage / PAGES_PER_BLK) * PAGES_PER_BLK;
    if (this.s_needWrap) { start = DATA_FIRST_PG; this.s_needWrap = 0; }

    const blocks = Math.ceil(this.s_upPages / PAGES_PER_BLK);
    if (start + blocks * PAGES_PER_BLK > DATA_LAST_PG) {
      start = DATA_FIRST_PG;
      if (blocks * PAGES_PER_BLK > DATA_LAST_PG - DATA_FIRST_PG) { this.s_upOn = 0; return 9; }
    }
    if (this.dirOverlaps(start, blocks * PAGES_PER_BLK)) {      // <-- the hazard
      this.dirDropRange(start, blocks * PAGES_PER_BLK);
      if (this.dirCommit() !== 0) { this.s_upOn = 0; return 9; }
    }
    this.s_upStart = start;
    for (let b = 0; b < blocks; b++) {
      if (this.nand.eraseBlock(start / PAGES_PER_BLK + b) !== NAND_OK) { this.s_upOn = 0; return 9; }
    }
    this.s_upOn = 1;
    return 0;
  }
}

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

function scenario(StoreClass) {
  const nand = new NandSim();
  const st = new StoreClass(nand);
  st.init();
  const good = blob(1625, 1);
  install(st, M.STORE_FONT, 1, good);                  // the pack the operator already shipped
  install(st, M.STORE_MAP, 0, blob(900, 2));

  // the append pointer is aimed at a live object again - what a wraparound does in the field
  st.s_dir.nextPage = entryOfStart(st, M.STORE_FONT, 1);

  const rc = st.begin(M.STORE_ARROW, 0, 1625, M.crc32(blob(1625, 3)));
  st.abort();                                          // the upload dies here, as it did on 14/22

  const after = st.objRead(M.STORE_FONT, 1, 0, st.objLen(M.STORE_FONT, 1));
  st.powerCycle();
  const afterReboot = st.objRead(M.STORE_FONT, 1, 0, st.objLen(M.STORE_FONT, 1));
  return {
    begin: rc,
    fontStillLive: !!after,
    fontIntact: !!after && after.equals(good),
    fontIntactAfterReboot: !!afterReboot && afterReboot.equals(good),
    count: st.s_dir.count,
  };
}
function entryOfStart(st, kind, index) {
  const e = st.objFind(kind, index);
  return e ? e.startPage : DATA_FIRST_PG;
}

const legacy = scenario(LegacyStore);
const fixed = scenario(M.Store);

console.log('pre-patch allocator : ' + JSON.stringify(legacy));
console.log('repaired allocator  : ' + JSON.stringify(fixed));

const legacyLoses = !legacy.fontIntact || !legacy.fontIntactAfterReboot;
const fixedKeeps = fixed.fontIntact && fixed.fontIntactAfterReboot;
console.log('');
console.log('legacy loses the object : ' + legacyLoses);
console.log('repair keeps the object : ' + fixedKeeps);
if (legacyLoses && fixedKeeps) { console.log('DISCRIMINATION OK - the tests above would have caught the old bug'); process.exit(0); }
console.log('DISCRIMINATION FAILED - the scenario no longer separates the two allocators');
process.exit(1);
