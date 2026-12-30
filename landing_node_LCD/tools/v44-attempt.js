/*
 *  v44-attempt.js -- the V4.4 attempt-id counter, fail closed.
 *
 *      tools/out/v44-attempt.txt   (plain key=value, ASCII)
 *          format=1
 *          series=<yyyymmddThhmmssZ>-<4 hex>
 *          provisioned_by=<user>@<host>
 *          provisioned_at=<iso8601>
 *          last=<0..65535>          the last id ALLOCATED (0 before the first)
 *          state=idle|allocating|recovery
 *
 *  Rules (S-B1 D5):
 *    - missing, corrupt, allocating or recovery: every identified upload is REFUSED before any wire
 *      activity.  Nothing is ever auto-provisioned; a missing file is not "a fresh install".
 *    - provisioning and series retirement are explicit operator commands (--confirm; a retiring host
 *      must also pass --retire-attempt-series once tools/out/v36-gen.txt shows it has run before).
 *    - allocate = write-ahead: id = last+1 written with state=allocating (temp file, fsync, close,
 *      atomic rename, read-back) BEFORE the BEGIN2 that carries it.
 *    - finish (state=idle) after the attempt reached a terminal verdict.  A crash leaves
 *      state=allocating, which the next run reports as RECOVERY REQUIRED.
 *    - never wraps: last == 65535 -> state=recovery, no id handed out.
 *    - Windows: the rename is atomic for readers/writers; the durability of the directory entry across
 *      an abrupt power loss is NOT guaranteed by the API used here (documented limitation).
 */
'use strict';

const fs = require('fs');
const path = require('path');

const FORMAT = 1;
const ATT_MAX = 0xFFFF;
const STATES = ['idle', 'allocating', 'recovery'];

function counterFile(dir) { return path.join(dir, 'v44-attempt.txt'); }
function lockFile(dir) { return path.join(dir, 'upload-lock.txt'); }

function newSeries(now) {
  const t = (now || new Date()).toISOString().replace(/[-:]/g, '').replace(/\.\d+Z$/, 'Z');
  const r = Math.floor(Math.random() * 0x10000).toString(16).padStart(4, '0');
  return t + '-' + r;
}

function parse(text) {
  const o = {};
  for (const raw of String(text).split(/\r?\n/)) {
    const ln = raw.trim();
    if (!ln || ln.startsWith('#')) continue;
    const i = ln.indexOf('=');
    if (i < 1) return { ok: false, error: 'not a key=value line: ' + ln };
    o[ln.slice(0, i)] = ln.slice(i + 1);
  }
  if (o.format !== String(FORMAT)) return { ok: false, error: 'unknown format ' + o.format };
  if (!o.series || !/^[0-9A-Za-z-]+$/.test(o.series)) return { ok: false, error: 'bad series' };
  if (!/^\d+$/.test(o.last || '')) return { ok: false, error: 'bad last ' + o.last };
  const last = parseInt(o.last, 10);
  if (last < 0 || last > ATT_MAX) return { ok: false, error: 'last out of range: ' + o.last };
  if (STATES.indexOf(o.state) < 0) return { ok: false, error: 'bad state ' + o.state };
  return { ok: true, format: FORMAT, series: o.series, last: last, state: o.state,
           provisioned_by: o.provisioned_by || '', provisioned_at: o.provisioned_at || '' };
}

function serialize(o) {
  return ['# lcd-node V4.4 attempt counter - do not edit; see tools/lcd-can-v44-upload.js',
          'format=' + FORMAT,
          'series=' + o.series,
          'provisioned_by=' + (o.provisioned_by || ''),
          'provisioned_at=' + (o.provisioned_at || ''),
          'last=' + o.last,
          'state=' + o.state].join('\n') + '\n';
}

/** status: ok | unprovisioned | corrupt | allocating | recovery */
function load(dir) {
  const f = counterFile(dir);
  let text;
  try { text = fs.readFileSync(f, 'utf8'); }
  catch (e) {
    if (e && e.code === 'ENOENT') return { status: 'unprovisioned', file: f };
    return { status: 'corrupt', error: 'unreadable: ' + e.message, file: f };
  }
  const p = parse(text);
  if (!p.ok) return { status: 'corrupt', error: p.error, file: f };
  if (p.state === 'allocating') return Object.assign({ status: 'allocating', file: f }, p);
  if (p.state === 'recovery') return Object.assign({ status: 'recovery', file: f }, p);
  return Object.assign({ status: 'ok', file: f }, p);
}

/** temp file -> fsync -> close -> rename -> read back. */
function writeAtomic(file, text) {
  const tmp = file + '.tmp';
  const fd = fs.openSync(tmp, 'w');
  try {
    fs.writeSync(fd, text);
    fs.fsyncSync(fd);
  } finally {
    fs.closeSync(fd);
  }
  fs.renameSync(tmp, file);
  const back = fs.readFileSync(file, 'utf8');
  if (back !== text) throw new Error('counter read-back mismatch after rename');
}

function provision(dir, opt) {
  const o = opt || {};
  if (o.confirm !== true) return { ok: false, reason: 'confirm',
    text: 'provisioning writes a NEW attempt-id series: pass --confirm' };
  if (!o.retire) {
    if (fs.existsSync(counterFile(dir))) {
      return { ok: false, reason: 'exists',
        text: 'tools\\out\\v44-attempt.txt already exists - use --retire-attempt-series (after the ' +
              'S-B1 recovery: batch stopped, dongle power-cycled, every node power-cycled)' };
    }
    if (o.genFileExists) {
      return { ok: false, reason: 'established',
        text: 'tools\\out\\v36-gen.txt exists: this host has run uploads before, so a missing counter ' +
              'file is NOT a fresh install. Confirm the S-B1 recovery and pass --retire-attempt-series' };
    }
  }
  const obj = {
    series: newSeries(), last: 0, state: 'idle',
    provisioned_by: (o.by || (process.env.USERNAME || process.env.USER || 'unknown')),
    provisioned_at: new Date().toISOString(),
  };
  fs.mkdirSync(dir, { recursive: true });
  writeAtomic(counterFile(dir), serialize(obj));
  return { ok: true, series: obj.series, last: 0, retired: !!o.retire };
}
function retire(dir, opt) { return provision(dir, Object.assign({}, opt, { retire: true })); }

function allocate(dir) {
  const st = load(dir);
  if (st.status !== 'ok') return { ok: false, reason: st.status, text: st.error || '' };
  if (st.last >= ATT_MAX) {
    const o2 = Object.assign({}, st, { state: 'recovery' });
    writeAtomic(counterFile(dir), serialize(o2));
    return { ok: false, reason: 'exhausted',
      text: 'attempt id 65535 was already used: the series is exhausted, it never wraps' };
  }
  const id = st.last + 1;
  writeAtomic(counterFile(dir), serialize(Object.assign({}, st, { last: id, state: 'allocating' })));
  return { ok: true, id, series: st.series };
}

/** the attempt reached a terminal verdict: back to idle, same last. */
function finish(dir) {
  const st = load(dir);
  if (st.status !== 'allocating') return { ok: false, reason: st.status };
  writeAtomic(counterFile(dir), serialize(Object.assign({}, st, { state: 'idle' })));
  return { ok: true };
}

function markRecovery(dir) {
  const st = load(dir);
  if (st.status !== 'ok' && st.status !== 'allocating') return { ok: false, reason: st.status };
  writeAtomic(counterFile(dir), serialize(Object.assign({}, st, { state: 'recovery' })));
  return { ok: true };
}

/* --------------------------------------------------------------------- lock ------------------------ */

function pidAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try { process.kill(pid, 0); return true; }
  catch (e) { return !!(e && e.code === 'EPERM'); }
}

/** {kind, pid, started} of a LIVE holder, else null (a dead pid's lock is removed). */
function readLock(dir) {
  const f = lockFile(dir);
  let text;
  try { text = fs.readFileSync(f, 'utf8'); } catch (e) { return null; }
  const o = {};
  for (const ln of String(text).split(/\r?\n/)) {
    const i = ln.indexOf('=');
    if (i > 0) o[ln.slice(0, i).trim()] = ln.slice(i + 1).trim();
  }
  const pid = parseInt(o.pid || '0', 10);
  if (!pidAlive(pid)) { try { fs.unlinkSync(f); } catch (e) { } return null; }
  return { kind: o.kind || '', pid: pid, started: o.started || '' };
}

function acquireLock(dir, kind, pid) {
  fs.mkdirSync(dir, { recursive: true });
  const cur = readLock(dir);
  if (cur) return { ok: false, holder: cur };
  fs.writeFileSync(lockFile(dir),
    'kind=' + kind + '\npid=' + pid + '\nstarted=' + new Date().toISOString() + '\n');
  return { ok: true };
}

function releaseLock(dir, pid) {
  const cur = readLock(dir);
  if (cur && cur.pid === pid) { try { fs.unlinkSync(lockFile(dir)); } catch (e) { } return true; }
  return false;
}

module.exports = {
  FORMAT, ATT_MAX, STATES, counterFile, lockFile, newSeries, parse, serialize,
  load, writeAtomic, provision, retire, allocate, finish, markRecovery,
  pidAlive, readLock, acquireLock, releaseLock,
};

