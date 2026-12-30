/*
 *  v46-batch-plan.js -- V4.6 GUI batch request -> ONE shared pack + plan file + uploader argv.
 *
 *      node tools/v46-batch-plan.js <request.json> <outDir>
 *
 *  request.json : { "nodes": [ { "uid": "<24 hex>", "sid": 1, "packName": "design.pkr",
 *                                "pack": "<base64 of a PK01/PK02 pack>" }, ... ] }
 *  prints       : { "ok": true, "plan": "<outDir>\\v46-plan.txt", "argv": ["--plan", ..., "--port", "8090"],
 *                   "pack": { file, name, bytes, objects },
 *                   "nodes": [ { index, uid, sid, packName, bytes, objects, planSid }, ... ] }
 *               or { "ok": false, "error": "..." }  (exit 1)
 *
 *  V4.6 is ONE BROADCAST stream: every node receives the same pack, so the request must carry the SAME
 *  pack bytes and the SAME session id on every line; anything else is refused here.  The temporary
 *  SIDs (1..N) are assigned by the uploader in plan order - they are not in the plan.  uid[0..3] (the
 *  tag every V4.4/V4.6 answer carries) must be distinct, or the answers could not be attributed.
 *
 *  Never touches the attempt counter, never opens a socket, never starts the uploader.  Refuses while
 *  the shared upload lock names a live process.
 */
'use strict';

const fs = require('fs');
const path = require('path');
const U = require('./uid-core.js');
const A = require('./v44-attempt.js');

const MAX_NODES = 64;
const MAX_PACK = 8 * 1024 * 1024;

function fail(error) { process.stdout.write(JSON.stringify({ ok: false, error: String(error) }) + '\n'); process.exit(1); }

function parsePack(buf) {
  if (!Buffer.isBuffer(buf) || buf.length < 5) return { ok: false, error: 'pack too short' };
  const magic = buf.slice(0, 4).toString('latin1');
  if (magic !== 'PK01' && magic !== 'PK02') return { ok: false, error: 'not a node pack (magic "' + magic + '")' };
  const lb = (magic === 'PK02') ? 4 : 2;
  const count = buf[4];
  let q = 5;
  const objs = [];
  for (let i = 0; i < count; i++) {
    if (q + 1 + lb > buf.length) return { ok: false, error: 'pack truncated at object ' + (i + 1) };
    const kind = buf[q];
    const len = lb === 4
      ? ((buf[q + 1] | (buf[q + 2] << 8) | (buf[q + 3] << 16) | (buf[q + 4] << 24)) >>> 0)
      : (buf[q + 1] | (buf[q + 2] << 8));
    const start = q + 1 + lb;
    if (start + len > buf.length) return { ok: false, error: 'pack truncated in object ' + (i + 1) };
    if (kind < 1 || kind > 6) return { ok: false, error: 'object ' + (i + 1) + ' has kind ' + kind };
    objs.push(len);
    q = start + len;
  }
  if (!objs.length) return { ok: false, error: 'pack has no objects' };
  return { ok: true, magic: magic, objs: objs, objects: objs.length,
           bytes: objs.reduce(function (a, b) { return a + b; }, 0) };
}

function safeBase(name, index) {
  let s = String(name === undefined || name === null ? '' : name);
  s = s.replace(/[\\/]/g, '_').replace(/[\x00-\x1f<>:"|?*]/g, '_').trim();
  if (!s) s = 'pack-' + index + '.pkr';
  if (s.length > 80) s = s.slice(0, 80);
  return s;
}

function validate(req) {
  if (!req || typeof req !== 'object') return { ok: false, error: 'body is not a JSON object' };
  if (!Array.isArray(req.nodes)) return { ok: false, error: 'nodes[] is required' };
  if (req.nodes.length < 1) return { ok: false, error: 'select at least one node' };
  if (req.nodes.length > MAX_NODES) return { ok: false, error: 'at most ' + MAX_NODES + ' nodes per batch' };
  const out = [];
  const tags = new Map();
  let ses = 0, packBuf = null, packName = '', packInfo = null;
  for (let i = 0; i < req.nodes.length; i++) {
    const n = req.nodes[i] || {};
    const p = U.parseUid24(n.uid);
    if (!p.ok) return { ok: false, error: 'node ' + (i + 1) + ': ' + p.error };
    const sid = (n.sid === undefined || n.sid === null || n.sid === '') ? 1 : Number(n.sid);
    if (!Number.isInteger(sid) || sid < 1 || sid > 127) return { ok: false, error: 'node ' + (i + 1) + ': sid must be 1..127' };
    if (!ses) ses = sid;
    else if (ses !== sid) {
      return { ok: false, error: 'a V4.6 batch is ONE session: node ' + (i + 1) + ' has sid ' + sid + ', the batch ' + ses };
    }
    if (typeof n.pack !== 'string' || !n.pack.trim()) return { ok: false, error: 'node ' + (i + 1) + ': no pack supplied' };
    let buf;
    try { buf = Buffer.from(n.pack.replace(/\s+/g, ''), 'base64'); }
    catch (e) { return { ok: false, error: 'node ' + (i + 1) + ': pack is not base64' }; }
    if (!buf || buf.length < 5) return { ok: false, error: 'node ' + (i + 1) + ': pack is empty or not base64' };
    if (buf.length > MAX_PACK) return { ok: false, error: 'node ' + (i + 1) + ': pack too large' };
    const pk = parsePack(buf);
    if (!pk.ok) return { ok: false, error: 'node ' + (i + 1) + ': ' + pk.error };
    if (!packBuf) { packBuf = buf; packName = safeBase(n.packName, i + 1); packInfo = pk; }
    else if (!buf.equals(packBuf)) {
      return { ok: false, error: 'V4.6 is ONE broadcast stream: every node receives the same pack - node ' + (i + 1) + ' ships a different pack' };
    }
    const tag = U.tagOf(p.bytes) >>> 0;
    if (tags.has(tag)) {
      return { ok: false, error: 'node ' + (i + 1) + ' and node ' + tags.get(tag) + ' share uid[0..3] (tag 0x' + tag.toString(16) + '): their answers could not be told apart' };
    }
    tags.set(tag, i + 1);
    out.push({ index: i + 1, uid: p.hex, sid: ses, packName: packName, bytes: pk.bytes, objects: pk.objects, buf: buf });
  }
  /* V4.6f: nodes the GUI detected on the same bus that are NOT ticked for this batch.  They travel to the
     planner so the engine can clear their SID (SID_SET 0) before it assigns its own - a SID is RAM only
     and TARGET_SID addresses by SID alone, so a stale SID 1 on an unticked node would open a session on
     it and push the same DATA stream into a node the operator did not pick.  Optional. */
  const others = [];
  for (const o of (Array.isArray(req.others) ? req.others : [])) {
    const raw = (o && typeof o === 'object') ? (o.uid || o.uidHex || '') : (o || '');
    const p = U.parseUid24(String(raw).replace(/[^0-9A-Fa-f]/g, ''));
    if (!p.ok) return { ok: false, error: 'other node: ' + p.error };
    if (out.some(n => n.uid === p.hex)) continue;             /* ticked: it is a batch node, not an "other" */
    if (others.indexOf(p.hex) < 0) others.push(p.hex);
  }
  if (others.length > MAX_NODES) return { ok: false, error: 'at most ' + MAX_NODES + ' other nodes' };
  return { ok: true, nodes: out, others: others,
           pack: { buf: packBuf, name: packName, bytes: packInfo.bytes, objects: packInfo.objects } };
}

function main() {
  const reqFile = process.argv[2];
  const outDir = process.argv[3];
  if (!reqFile || !outDir) fail('usage: v46-batch-plan.js <request.json> <outDir>');
  let req;
  try { req = JSON.parse(fs.readFileSync(reqFile, 'utf8')); }
  catch (e) { fail('request is not valid JSON: ' + e.message); }

  const lk = A.readLock(outDir);
  if (lk) fail('an upload is already in progress (' + lk.kind + ', pid ' + lk.pid + ') - only one upload can run at a time');

  const v = validate(req);
  if (!v.ok) fail(v.error);

  const batchId = new Date().toISOString().replace(/[-:.]/g, '').slice(0, 15);
  const dir = path.join(outDir, 'v46-packs', batchId);
  fs.mkdirSync(dir, { recursive: true });
  const packFile = path.join(dir, v.pack.name);
  fs.writeFileSync(packFile, v.pack.buf);

  const planLines = ['# V4.6 broadcast batch plan written by tools/v46-batch-plan.js'];
  for (const n of v.nodes) planLines.push('uid=' + n.uid + ' sid=' + n.sid + ' pack=' + packFile);
  /* V4.6f: nodes on the bus that are NOT in this batch - the uploader clears their SID before the batch */
  for (const u of (v.others || [])) planLines.push('other=' + u);
  const plan = path.join(outDir, 'v46-plan.txt');
  fs.writeFileSync(plan, planLines.join('\n') + '\n');

  const argv = ['--plan', plan, '--port', '8090'];
  process.stdout.write(JSON.stringify({
    ok: true, plan: plan, argv: argv,
    pack: { file: packFile, name: v.pack.name, bytes: v.pack.bytes, objects: v.pack.objects },
    nodes: v.nodes.map(function (n) { return { index: n.index, uid: n.uid, sid: n.sid, packName: n.packName, bytes: n.bytes, objects: n.objects, planSid: n.index }; }),
    others: v.others || [],
  }) + '\n');
  process.exit(0);
}

if (require.main === module) main();
module.exports = { parsePack, safeBase, validate };

