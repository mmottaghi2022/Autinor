/*
 *  lcd-disc-hash.js -- the discovery slot function, shared by the simulator and the test tool.
 *
 *  It MUST match firmware_2/app/proto.c's disc_slot() bit for bit. If it does not, the host masks the wrong
 *  slot and a board that is present looks absent - so the code lives in ONE place in JavaScript and
 *  tools/lcd-can-ident.js additionally checks it against the ARRIVAL TIME of the real answers on every run.
 *
 *      proto.c:
 *          uint32_t h = UID_Word(0) ^ (UID_Word(1) * 0x9E3779B1UL) ^ (UID_Word(2) * 0x85EBCA77UL);
 *          h ^= ((uint32_t)seed << 16) | (uint32_t)round;
 *          h += 0x9E3779B9UL;
 *          h ^= h >> 16;  h *= 0x7FEB352DUL;
 *          h ^= h >> 15;  h *= 0x846CA68BUL;
 *          h ^= h >> 16;
 *          return (uint8_t)(h & (DISC_SLOTS - 1));
 *
 *  Math.imul / >>> 0 is an exact 32-bit model of that on any JavaScript engine.
 */
'use strict';

const SLOTS    = 16;
const SLOT_MS  = 40;
const MASK_ALL = 0xFFFF;

/* 12 little-endian UID bytes -> the three 32-bit words the firmware hashes. */
function wordsOf(uid12) {
  const w = [];
  for (let i = 0; i < 3; i++) {
    w.push((uid12[i * 4] | (uid12[i * 4 + 1] << 8) | (uid12[i * 4 + 2] << 16) | (uid12[i * 4 + 3] << 24)) >>> 0);
  }
  return w;
}

function wordsOfHex(hex24) {
  const b = [];
  for (let i = 0; i < 12; i++) b.push(parseInt(hex24.substr(i * 2, 2), 16));
  return wordsOf(b);
}

function discSlot(w, seed, round) {
  let h = (w[0] ^ Math.imul(w[1], 0x9E3779B1) ^ Math.imul(w[2], 0x85EBCA77)) >>> 0;
  h = (h ^ ((((seed & 0xFFFF) << 16) >>> 0) | (round & 0xFF))) >>> 0;
  h = (h + 0x9E3779B9) >>> 0;
  h = (h ^ (h >>> 16)) >>> 0;
  h = Math.imul(h, 0x7FEB352D) >>> 0;
  h = (h ^ (h >>> 15)) >>> 0;
  h = Math.imul(h, 0x846CA68B) >>> 0;
  h = (h ^ (h >>> 16)) >>> 0;
  return h & (SLOTS - 1);
}

/* The slot mask for a round: every slot, minus the slots the UIDs already found will occupy this round.
 * Never fewer than 12 free slots - see the note in lcd-disc-sim.js: masking past that starves the boards
 * that are still missing, which looks exactly like a dead board. */
function maskFor(knownHex, seed, round) {
  let m = MASK_ALL;
  for (const k of knownHex) m &= ~(1 << discSlot(wordsOfHex(k), seed, round)) & 0xFFFF;
  let free = 0;
  for (let b = 0; b < SLOTS; b++) if (m & (1 << b)) free++;
  return (free < 12) ? MASK_ALL : m;
}

module.exports = { SLOTS, SLOT_MS, MASK_ALL, wordsOf, wordsOfHex, discSlot, maskFor };
