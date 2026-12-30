//
//  lcd-can-doctor.js -- walk the CAN bus one floor at a time and make every landing node answer.
//
//      node tools/lcd-can-doctor.js                          (auto-detect the WiFi dongle, 100 kbit/s)
//      node tools/lcd-can-doctor.js --host 192.168.1.52 --floors 16
//      node tools/lcd-can-doctor.js --from 1 --floors 12 --repeat 3      (stability test)
//      node tools/lcd-can-doctor.js --all                    (one broadcast, list whoever answers)
//      node tools/lcd-can-doctor.js --kbps 500               (dedicated bus, firmware CAN_RATE_KBPS=500)
//      node tools/lcd-can-doctor.js --json > doctor.json     (for a report)
//
//  Protocol (docs\lcd-node-doctor.md). V2.43: request and answer share the doctor's own address, 0x7E0 -
//  a dedicated id that is not an iCan address, so the controller ignores the whole conversation:
//
//      request  0x7E0  DLC 8   d0 = 0, d2 bit0 = 1 ("NODE ALIVE"), d3 = floor to interrogate (0 = every node)
//      answer   0x7E0  DLC 8   d0 'N', d1 floor, d2 version major, d3 version minor,
//                              d4 flags (1 content ready, 2 pictures, 4 OOS, 8 CAN not at 100k),
//                              d5 uptime/5 s, d6 TEC, d7 REC
//
//  "d0 = 'N'" is the whole discriminator: without it a node would read another node's answer as a request
//  (d2 of an answer is the version major, whose bit0 can be set) and two nodes would echo each other forever.
//  Older nodes (V2.40..V2.42) answer on 0x7E1; both ids are accepted here.
//
//  Asking floor by floor is deliberate: two nodes answering a broadcast can collide, and then "no answer"
//  would be a statement about arbitration instead of about that landing. With one floor per request a
//  missing line in the table is a fact about that stop.
//
'use strict';

const net  = require('net');
const fs   = require('fs');
const path = require('path');

const argv = process.argv.slice(2);
const arg = (name, def) => {
    // V2.40: support BOTH forms. The first version returned `true` for "--host 192.168.1.52" because it found
    // the flag and never looked at the next token, so the dongle address became the string "true"
    // (getaddrinfo ENOTFOUND true).
    const i = argv.findIndex(a => a === '--' + name || a.startsWith('--' + name + '='));
    if (i < 0) return def;
    const tok = argv[i];
    if (tok.includes('=')) return tok.split('=').slice(1).join('=');
    const next = argv[i + 1];
    if (next === undefined || next.startsWith('--')) return true;
    return next;
};
const HOST    = String(arg('host', '') || '');
const PORT    = parseInt(arg('port', 8090), 10);
// V2.49: the bus rate is ONE fact, not a default per tool. The dongle has a single SLCAN channel and the rate
// lives on the device, so every module (server poller, canlab ping/FIND, this doctor, the uploader) must open it
// at the same rate or they silently undo each other's setting. The web GUI writes the chosen rate to
// tools/out/can-kbps.txt; read it here unless --kbps says otherwise.
function sharedKbps(fallback) {
    try {
        const f = path.join(__dirname, '..', '..', 'tools', 'out', 'can-kbps.txt');
        const v = fs.readFileSync(f, 'utf8').trim();
        if (/^\d+$/.test(v)) return parseInt(v, 10);
    } catch (e) { }
    return fallback;
}
const KBPS    = parseInt(arg('kbps', sharedKbps(100)), 10);
const FROM    = parseInt(arg('from', 1), 10);
const FLOORS  = parseInt(arg('floors', 32), 10);
const REPEAT  = parseInt(arg('repeat', 1), 10);
const WAIT    = parseInt(arg('timeout', 180), 10);
const WATCH   = parseInt(arg('watch', 0), 10);      // > 0: listen only, report nodes + call buttons
const ALL     = !!arg('all', false);
const JSONOUT = !!arg('json', false);
// watch mode: give every V4.6 node its short id ('S' channel, RAM only) so the table can key on UID+SID.
// Works at the field rate (100 kbit/s); skipped above it (the node answers SID_* at 100 only).
const SIDASSIGN = !arg('no-sid', false);
let   watchT0 = 0;
const watchLog = [];                                // { t, id, data, at } for 0x040+n, 0x02C, 0x02D, 0x7E0/0x7E1
const hmsOf = ms => new Date(ms || Date.now()).toTimeString().slice(0, 8);   // local HH:MM:SS

const SCMD = { 10: 'S0', 20: 'S1', 50: 'S2', 100: 'S3', 125: 'S4', 250: 'S5', 500: 'S6', 800: 'S7', 1000: 'S8' }[KBPS] || 'S3';

// The dongle's address is cached by the other tools (tools\out\ican-wifi.txt).
function dongleHost() {
    if (HOST) return HOST;
    if (process.env.ICAN_DONGLE_IP) return process.env.ICAN_DONGLE_IP;
    const cache = path.join(__dirname, '..', '..', 'tools', 'out', 'ican-wifi.txt');
    try {
        const t = fs.readFileSync(cache, 'utf8').trim().split(/\s+/)[0];
        if (/^\d+\.\d+\.\d+\.\d+$/.test(t)) return t;
    } catch (e) { }
    return '';
}

const host = dongleHost();
if (!host) {
    console.error('no dongle address: pass --host <ip> or set ICAN_DONGLE_IP');
    process.exit(2);
}

let sock = new net.Socket();        // let: closeLink() drops the handle after the polite close
sock.setNoDelay(true);
let connected = false;              // the 4 s timeout below guards the CONNECT only, not a quiet bus
let rx = '';
const replies = [];                 // payloads of 0x7E1 answers
const seenIds = new Map();          // id -> count, for the listen phase

sock.on('data', d => {
    rx += d.toString('latin1');
    let i;
    while ((i = rx.indexOf('\r')) >= 0) {
        const line = rx.slice(0, i).trim();
        rx = rx.slice(i + 1);
        const m = /^t([0-9A-Fa-f]{3})(\d)([0-9A-Fa-f]*)$/.exec(line);
        if (!m) continue;
        const id = parseInt(m[1], 16);
        seenIds.set(id, (seenIds.get(id) || 0) + 1);
        const data = Buffer.from(m[3], 'hex');
        // V2.43: the node answers on the doctor's OWN address - 0x7E0 with d0 'N' - so the request and the
        // answer share one id (0x7E0 is not an iCan address; the controller ignores it either way). 0x7E1
        // is still accepted, for a node that was flashed before that change.
        if ((id === 0x7E0 && data[0] === 0x4E) || id === 0x7E1) replies.push(data);
        if (id === 0x2A1 && data[0] === 0x02) identSeen.push({ at: Date.now(), minor: data[3] });   // IDENT (pingNode): d2 model, d3 minor
        // V2.42: whatever the doctor is asked to explain - a call button (0x040+n), a lamp echo (0x02C/0x02D)
        // or a node answer (0x7E0/0x7E1) - is kept with a timestamp so the watch mode can print it as it happens.
        if (WATCH > 0 && ((id >= 0x40 && id <= 0x7F) || id === 0x2C || id === 0x2D || id === 0x7E0 || id === 0x7E1)) {
            watchLog.push({ t: watchT0 ? (Date.now() - watchT0) : 0, id, data, at: Date.now() });
        }
    }
});
sock.on('error', e => { console.error('socket:', e.message); process.exit(1); });
// A blackholed dongle address (stale ican-wifi.txt, dongle on USB only) otherwise costs the OS default
// (~20 s) before the ETIMEDOUT - the page reads that as "no answer at all". Fail fast and say where.
sock.setTimeout(4000);
sock.on('timeout', () => {
    if (connected) return;              // a quiet bus is not a dead dongle
    console.error('socket: ' + host + ':8090 did not answer within 4 s (stale address, or the dongle is on USB)');
    process.exit(1);
});

const sleep = ms => new Promise(r => setTimeout(r, ms));

/* Close the way this dongle needs (see icangui-web.ps1 /api/can/close): channel closed first ('C'), then
   the socket shut down in BOTH directions, the dongle's own FIN awaited, and only then the handle dropped.
   It used to be "sock.write('C'); sock.end(); process.exit()" - the process exits with the socket still
   open, the peer gets a RST, and the dongle's single SLCAN client task (slcan.c slcan_net_client()) can be
   left wedged: it answers ping but accepts no TCP client until it is power-cycled. */
async function closeLink() {
    const s = sock;
    if (!s) return;
    sock = null;
    try { s.write('C\r'); await sleep(150); } catch (e) { }
    const clean = await new Promise(res => {
        let done = false;
        const fin = ok => { if (!done) { done = true; res(!!ok); } };
        s.once('close', () => fin(true));
        s.once('end', () => fin(true));          /* the dongle closed its side */
        try { s.end(); } catch (e) { fin(false); }
        setTimeout(() => fin(false), 2000);      /* never hang on a dongle that does not answer */
    });
    if (clean) { try { s.destroy(); } catch (e) { } }
}

function slcan(id, bytes) {
    const hex = bytes.map(b => (b & 255).toString(16).padStart(2, '0')).join('').toUpperCase();
    sock.write('t' + id.toString(16).toUpperCase().padStart(3, '0') + bytes.length + hex + '\r');
}
function alive(floor) { slcan(0x7E0, [0, 0, 1, floor & 0x3F, 0, 0, 0, 0]); }

/* ---- V4.6 identity on the field bus: discovery ('I') + short id ('S') --------------------------------
 * WHY (2026-12-26 bench): four nodes on the 100 kbit/s iCan bus (3 x V4.6, 1 x V2.44).  The doctor used
 * to key its table by FLOOR, and the 0x4E answer carries nothing else - three V4.6 nodes all at floor 0
 * merged into one row, and their 0x4E answers collide anyway (identical id, different uptime -> the
 * lowest wins, the others lose arbitration and never retransmit: NART).
 *
 * What IS available at 100 kbit/s:
 *   discovery  host -> 0x7E0 ['I' 0x49, 0x00, seed lo, seed hi, round, mask lo, FRESH, mask hi]
 *              node -> 0x7E0 ['I', 0x81, uid[0..5]] then 3 ms later ['I', 0x82, uid[6..9], floor, flags]
 *                       then 3 ms later ['I', 0x83, uid[6..11]]   (V4.5+; V2.44 answers nothing at all)
 *   short id   host -> 0x7E0 ['S' 0x53, 0x01, uid[0..5]]  ['S', 0x02, uid[6..11]]  ['S', 0x03, sid lo, sid hi, 0,0,0,0]
 *              node -> 0x7E0 ['S', 0x83, sid lo, sid hi, uid[0..3]]   (SID_ACK, only from the UID owner)
 *
 * THE CORRELATION PROBLEM: the dongle delivers the nine discovery frames of three nodes inside ~17 ms, so
 * a time cluster ("20 ms") cannot group them - that is how a host invents a phantom node (uid[0..5] of one
 * board with uid[6..11] of another; identify reported 4 nodes where there are 3).  Two content checks
 * replace the clock:
 *   1. a node answers 0x81 -> 0x82 -> 0x83 in that ORDER, and 0x82 and 0x83 share uid[6..9];
 *   2. the SID_ACK is the proof: a node accepts SID_SET only when ALL TWELVE UID bytes are its own
 *      (firmware sid_request()), and the ack repeats uid[0..3] - so an assigned SID that comes back
 *      with the expected tag can only have been produced by a node that really owns that 24-hex UID.
 *      A phantom UID is answered by nobody and is dropped.
 * The short id is RAM-only on the node (cleared by boot, OP_APPLY, session expiry) and harmless on the
 * field bus: it only re-times the node's upload answers, which do not exist here. */
const DISC_CHAR = 0x49, DISC_REQ = 0x00, DISC_ANS0 = 0x81, DISC_ANS1 = 0x82, DISC_ANS2 = 0x83;
const SID_CHAR = 0x53, SID_REQ_LO = 0x01, SID_REQ_HI = 0x02, SID_REQ_SET = 0x03, SID_ANS = 0x83;
const hex2b = n => (n & 255).toString(16).toUpperCase().padStart(2, '0');

function discRequest(seed, round) {
    slcan(0x7E0, [DISC_CHAR, DISC_REQ, seed & 0xFF, (seed >>> 8) & 0xFF, round & 0xFF, 0x00, 0x01, 0x00]);
}

/** One node's answers, in arrival order: 0x81, then 0x82 / 0x83 (3 ms apart on the wire).  The pairing is
 *  by ORDER plus the uid[6..9] check between 0x82 and 0x83 - never by time (the dongle bursts them). */
function discoveryCandidates(log) {
    const parts = log.filter(e => (e.id === 0x7E0 || e.id === 0x7E1) && e.data[0] === DISC_CHAR && e.data[1] !== DISC_REQ);
    const out = new Map();                     /* uid -> { uid, floor, flags, at } */
    for (let i = 0; i < parts.length; i++) {
        const p0 = parts[i];
        if (p0.data[1] !== DISC_ANS0) continue;
        let p1 = null, p2 = null, j = i + 1;
        while (j < parts.length && (!p1 || !p2)) {
            const q = parts[j];
            if (q.data[1] === DISC_ANS0) break;                 /* the next node starts here */
            if (q.data[1] === DISC_ANS1 && !p1) p1 = q;
            else if (q.data[1] === DISC_ANS2 && !p2) p2 = q;
            j++;
        }
        if (p1 && p2) {                                          /* both carry uid[6..9]: they must agree */
            let same = true;
            for (let k = 0; k < 4; k++) if (p1.data[2 + k] !== p2.data[2 + k]) same = false;
            if (!same) continue;
        }
        if (!p1 && !p2) continue;
        const lo = Array.from(p0.data.slice(2, 8));
        const hi = p2 ? Array.from(p2.data.slice(2, 8)) : Array.from(p1.data.slice(2, 6));
        const uid = lo.concat(hi).map(hex2b).join('');
        const floor = p1 ? p1.data[6] : -1;
        const flg = p1 ? p1.data[7] : -1;
        if (!out.has(uid)) out.set(uid, { uid, floor, flags: flg, at: hmsOf(p0.at) });
    }
    /* a 20-hex (old firmware) candidate whose 20 hex are the prefix of a known 24-hex one is the SAME node
       seen in a round where its 0x83 was lost - never a second node */
    const full = [...out.keys()].filter(u => u.length === 24);
    for (const u of [...out.keys()]) {
        if (u.length === 20 && full.some(f => f.startsWith(u))) out.delete(u);
    }
    return [...out.values()];
}

/** Targeted PING (0x2A0 op 0x01 + uid[0..3] LE): the V4.3+ node whose tag matches answers IDENT (0x2A1
 *  status 2, d1 = APP_VERSION_MINOR).  The old V2.44 ignores the tag and answers every PING with minor 44,
 *  so only a minor below 40 is taken as the targeted node's own answer. */
let identSeen = [];
async function pingNode(uid) {
    const u = Buffer.from(uid, 'hex');
    for (let attempt = 0; attempt < 2; attempt++) {
        identSeen = [];
        slcan(0x2A0, [0x01, u[0], u[1], u[2], u[3], 0, 0, 0]);
        const t0 = Date.now();
        while (Date.now() - t0 < 200) {
            const hit = identSeen.find(x => x.minor < 40);
            if (hit) return '4.' + hit.minor;
            await sleep(10);
        }
    }
    return null;
}

/** Ask the node that owns `uid` to take `sid`; true when SID_ACK came back with the matching uid[0..3].
 *  Tried twice: a node that is busy answering a collided 0x4E broadcast can miss the SET. */
async function assignSid(uid, sid) {
    const u = Buffer.from(uid, 'hex');
    const tagWant = uid.slice(0, 8);
    for (let attempt = 0; attempt < 2; attempt++) {
        const from = watchLog.length;
        slcan(0x7E0, [SID_CHAR, SID_REQ_LO].concat(Array.from(u.slice(0, 6))));
        await sleep(10);
        slcan(0x7E0, [SID_CHAR, SID_REQ_HI].concat(Array.from(u.slice(6, 12))));
        await sleep(10);
        slcan(0x7E0, [SID_CHAR, SID_REQ_SET, sid & 0xFF, (sid >>> 8) & 0xFF, 0, 0, 0, 0]);
        const t0 = Date.now();
        while (Date.now() - t0 < 300) {
            for (let i = from; i < watchLog.length; i++) {
                const e = watchLog[i];
                if (e.id !== 0x7E0 && e.id !== 0x7E1) continue;
                if (e.data[0] !== SID_CHAR || e.data[1] !== SID_ANS) continue;
                const gotSid = e.data[2] | (e.data[3] << 8);
                const gotTag = [e.data[4], e.data[5], e.data[6], e.data[7]].map(hex2b).join('');
                if (gotSid === sid && gotTag === tagWant) return true;
            }
            await sleep(5);
        }
    }
    return false;
}

function flags(f) {
    const s = [];
    if (f & 1) s.push('ready');
    if (f & 2) s.push('pictures');
    if (f & 4) s.push('OOS');
    if (f & 8) s.push('can!=100k');
    return s.length ? s.join('+') : '-';
}

async function ask(floor) {
    replies.length = 0;
    const t0 = Date.now();
    alive(floor);
    while (Date.now() - t0 < WAIT) {
        if (replies.length) {
            const d = replies[0];
            if (d[0] === 0x4E && (floor === 0 || d[1] === floor)) {
                return { floor: d[1], ms: Date.now() - t0, ver: d[2] + '.' + d[3], flags: d[4],
                         up: d[5] * 5, tec: d[6], rec: d[7] };
            }
        }
        await sleep(3);
    }
    return null;
}

sock.on('connect', async () => {
    connected = true;
    sock.setTimeout(0);                 // from here on, silence means a quiet bus, never a dead link
    for (const c of ['C', SCMD, 'O']) { sock.write(c + '\r'); await sleep(120); }

    if (WATCH > 0) {
        // ---- watch mode (V2.42): who is alive, and WHICH BUTTON each node presses --------------------
        // This is the BTN-jack debugger: a node writes 0x040+floor with data 1 up / 2 down / 3 both when its
        // contact closes, and the controller's echo (0x02C up / 0x02D down) proves the call was registered and
        // the lamp should be lit. Watching both tells "the button does nothing" apart from "the node never saw
        // it" / "the controller never registered it".
        watchT0 = Date.now();
        if (!JSONOUT) console.log('CAN doctor - watching ' + WATCH + ' s at ' + KBPS + ' kbit/s (' + SCMD + ')' +
                                  ' - press the call buttons now');
        // Repeated broadcast, not one shot: a single request is easy to lose, and "no node answered" then
        // says nothing about the shaft. 700 ms is slower than any node's answer, faster than a repaint.
        let lastPing = 0, lastDisc = 0, discRound = 0;
        const end = Date.now() + WATCH * 1000;
        while (Date.now() < end) {
            if (Date.now() - lastPing >= 700) { alive(0); lastPing = Date.now(); }
            /* one identity round per second (16 slots x 40 ms = 640 ms + the dongle's round trip): two or
               three rounds fit in a 3 s window, and the call buttons are still watched the whole time */
            if (Date.now() - lastDisc >= 1000) {
                discRound = (discRound % 255) + 1;
                discRequest(((Date.now() & 0xFFFF) ^ ((discRound * 40503) & 0xFFFF)) & 0xFFFF, discRound);
                lastDisc = Date.now();
            }
            await sleep(50);
        }

        const aliveRows = [], calls = [], lamps = [];
        for (const e of watchLog) {
            if ((e.id === 0x7E0 || e.id === 0x7E1) && e.data[0] === 0x4E) {
                aliveRows.push({ floor: e.data[1], ver: e.data[2] + '.' + e.data[3], flags: e.data[4],
                                 up: e.data[5] * 5, tec: e.data[6], rec: e.data[7], t: e.t, at: hmsOf(e.at) });
            } else if (e.id >= 0x40 && e.id <= 0x7F) {
                calls.push({ floor: e.id - 0x40, mask: e.data[0] || 0, t: e.t, at: hmsOf(e.at) });
            } else if (e.id === 0x2C || e.id === 0x2D) {
                const fl = [];
                for (let n = 0; n < 64; n++) if (e.data[n >> 3] & (1 << (n & 7))) fl.push(n);
                lamps.push({ which: (e.id === 0x2C ? 'up' : 'down'), floors: fl, t: e.t, at: hmsOf(e.at) });
            }
        }

        /* ---- NODES BY UID (V4.6): discovery gives the UID, the short id ('S') proves it -------------------
           Before this the table was keyed by floor, and the 0x4E answer has no UID: three V4.6 nodes at
           floor 0 collapsed into one row.  Now: discovery candidates first, sorted by UID so the SID
           numbers are stable, then one 'S' trio per node - the SID_ACK (sid + uid[0..3]) is the proof that
           a node really owns that 24-hex UID, which is what makes a mis-paired ("phantom") UID harmless.
           The 0x4E answer (floor, version, TEC, REC, uptime) is attached only where it is unambiguous:
           exactly one node and exactly one alive answer for that floor. */
        const nodes = discoveryCandidates(watchLog)
            .map(c => ({ uid: c.uid, uid10: c.uid.slice(0, 20), sid: null, sidOk: false, verified: false,
                         floor: c.floor, flags: c.flags, ver: null, up: null, tec: null, rec: null, at: c.at }))
            .sort((a, b) => (a.uid < b.uid ? -1 : (a.uid > b.uid ? 1 : 0)));
        let sidNo = 0, sidOk = 0, phantomsDropped = 0;
        if (SIDASSIGN && KBPS === 100) {
            for (const n of nodes) {
                if (n.uid.length !== 24) continue;              /* 'S' carries the full 96-bit UID */
                sidNo++;
                n.sid = sidNo;
                n.sidOk = await assignSid(n.uid, sidNo);
                n.verified = n.sidOk;
                if (n.sidOk) sidOk++;
            }
            /* A candidate that did NOT answer SID_ACK is either a node without 'S' (V4.5) or a mis-paired
               ("phantom") UID - uid[0..5] of one node with uid[6..11] of another, which is what the dongle's
               burst delivery makes possible (three nodes answer inside ~17 ms).  A phantom shows itself: both
               of its halves belong to VERIFIED nodes.  Drop those, then renumber so the SIDs are 1..N. */
            const ver = nodes.filter(n => n.verified);
            const halves = new Set();
            for (const n of ver) { halves.add('L' + n.uid.slice(0, 12)); halves.add('R' + n.uid.slice(12, 24)); }
            /* V4.7: a 20-hex candidate (uid[0..9], a round whose 0x83 frame was lost) can be a phantom too:
               uid[0..5] of one node + uid[6..9] of another.  Seen 15:01:49 as 50FF6C067587 58334450 =
               node 2's low half + node 1's bytes 6..9, with floor 5, no version and no SID - it stayed in
               the table as a fourth "node".  Same rule as below: both halves belong to VERIFIED nodes. */
            const hi10 = new Set();
            for (const n of ver) hi10.add(n.uid.slice(12, 20));
            const isPhantom = n => {
                if (n.verified) return false;
                if (!halves.has('L' + n.uid.slice(0, 12))) return false;
                if (n.uid.length === 24) return halves.has('R' + n.uid.slice(12, 24));
                if (n.uid.length === 20) return hi10.has(n.uid.slice(12, 20));
                return false;
            };
            const phantoms = nodes.filter(isPhantom);
            for (const p of phantoms) {
                const at = nodes.indexOf(p);
                if (at >= 0) nodes.splice(at, 1);
                phantomsDropped++;
            }
            if (phantomsDropped) {
                sidNo = 0; sidOk = 0;
                for (const n of nodes) {
                    if (n.uid.length !== 24) continue;
                    sidNo++;
                    n.sid = sidNo;
                    n.sidOk = await assignSid(n.uid, sidNo);
                    n.verified = n.sidOk;
                    if (n.sidOk) sidOk++;
                }
            }
        }
        /* version per verified node: the 0x4E answer cannot be attributed at floor 0 (three nodes collide),
           but a targeted PING answers at 100 kbit/s with IDENT d1 = APP_VERSION_MINOR */
        for (const n of nodes) {
            if (n.verified && !n.ver) n.ver = await pingNode(n.uid);
        }
        const aliveByFloor = new Map();
        for (const a of aliveRows) aliveByFloor.set(a.floor, (aliveByFloor.get(a.floor) || []).concat([a]));
        for (const n of nodes) {
            const mine = nodes.filter(x => x.floor === n.floor).length;
            const ans = aliveByFloor.get(n.floor) || [];
            if (mine === 1 && ans.length === 1) {
                n.ver = ans[0].ver; n.up = ans[0].up; n.tec = ans[0].tec; n.rec = ans[0].rec;
                if (n.flags === -1) n.flags = ans[0].flags;
            }
        }
        for (const [fl, rows] of aliveByFloor) {               /* nodes that do not answer discovery at all */
            if (nodes.some(n => n.floor === fl)) continue;
            const a = rows[rows.length - 1];
            nodes.push({ uid: '', uid10: '', sid: null, sidOk: false, verified: false, floor: a.floor,
                         flags: a.flags, ver: a.ver, up: a.up, tec: a.tec, rec: a.rec, at: a.at });
        }
        const maskTxt = m => (m === 3 ? 'UP+DOWN' : m === 1 ? 'UP' : m === 2 ? 'DOWN' : ('mask ' + m));

        if (JSONOUT) {
            console.log(JSON.stringify({ ok: true, mode: 'watch', secs: WATCH, kbps: KBPS,
                                         started: hmsOf(watchT0), finished: hmsOf(Date.now()),
                                         nodes, alive: aliveRows, calls, lamps,
                                         sidAssign: SIDASSIGN, sidTried: sidNo, sidOk, phantoms: phantomsDropped,
                                         ids: [...seenIds.entries()].map(e => ({ id: '0x' + e[0].toString(16).toUpperCase().padStart(3, '0'), n: e[1] })) }));
        } else {
            console.log('');
            console.log('--- nodes on this bus, by UID (' + nodes.length + ') ---');
            if (!nodes.length) console.log('  nobody answered 0x7E0 - wrong pair, wrong rate, or no node on this bus');
            nodes.forEach(n => console.log('  uid ' + (n.uid || '(no UID: does not answer discovery)').padEnd(24) +
                                           '  sid ' + (n.sid ? String(n.sid) : '-').padStart(2) +
                                           '  ' + (n.verified ? 'verified' : (n.sid ? 'NOT verified' : '          ')) +
                                           '  floor ' + String(n.floor).padStart(2) + '  ' +
                                           (n.ver ? ('v' + n.ver.padEnd(5) + '  TEC ' + n.tec + ' REC ' + n.rec + '  up ' + n.up + 's') : '')));
            console.log('--- call buttons seen (' + calls.length + ') ---');
            if (!calls.length) console.log('  none - the BTN contact never closed, or the node has no floor set');
            calls.forEach(c => console.log('  +' + (c.t / 1000).toFixed(2) + ' s  floor ' + String(c.floor).padStart(2, ' ') +
                                           '  ' + maskTxt(c.mask)));
            console.log('--- lamp echoes from the controller (' + lamps.length + ') ---');
            if (!lamps.length) console.log('  none - the call was not registered, so no lamp');
            lamps.forEach(l => console.log('  +' + (l.t / 1000).toFixed(2) + ' s  lamp ' + l.which.toUpperCase().padEnd(4) +
                                           '  floors [' + l.floors.join(',') + ']'));
        }
        await closeLink();
        process.exit(0);
    }

    if (!JSONOUT) {
        console.log('CAN doctor - dongle ' + host + ':' + PORT + '   bus ' + KBPS + ' kbit/s (' + SCMD + ')');
        console.log('listening 1.2 s to see who talks ...');
    }
    seenIds.clear();
    await sleep(1200);
    const bus = [...seenIds.entries()].sort((a, b) => b[1] - a[1]);
    if (!JSONOUT) {
        if (!bus.length) console.log('  the bus is SILENT - no frame at all in 1.2 s (wiring / termination / rate?)');
        else bus.forEach(([id, n]) => console.log('  0x' + id.toString(16).toUpperCase().padStart(3, '0') + ' x' + n));
    }

    const rows = [];
    const list = ALL ? [0] : Array.from({ length: FLOORS }, (_, k) => FROM + k);
    for (const f of list) {
        const hits = [];
        for (let r = 0; r < REPEAT; r++) {
            const a = await ask(f);
            if (a) hits.push(a);
            if (REPEAT > 1) await sleep(40);
        }
        const best = hits[0] || null;
        rows.push({ asked: f, answered: hits.length, best });
        if (!JSONOUT) {
            const label = (f === 0) ? 'all  ' : ('floor ' + String(f).padStart(2, ' '));
            if (best) {
                console.log('  ' + label + '  NODE ' + String(best.floor).padStart(2, ' ') +
                            '  v' + best.ver.padEnd(5) + '  ' + flags(best.flags).padEnd(22) +
                            '  up ' + String(best.up).padStart(5) + 's  TEC ' + best.tec + ' REC ' + best.rec +
                            '  (' + best.ms + ' ms' + (REPEAT > 1 ? ', ' + hits.length + '/' + REPEAT + ' answers' : '') + ')');
            } else {
                console.log('  ' + label + '  -- no answer --' + (REPEAT > 1 ? '  (' + hits.length + '/' + REPEAT + ')' : ''));
            }
        }
    }

    const got = rows.filter(r => r.answered).length;
    const missing = rows.filter(r => !r.answered).map(r => r.asked);
    const summary = {
        host, kbps: KBPS,
        busFrames: bus.reduce((a, e) => a + e[1], 0),
        busIds: bus.map(e => ({ id: '0x' + e[0].toString(16).toUpperCase().padStart(3, '0'), n: e[1] })),
        asked: rows.length, answered: got, missing, rows
    };

    if (JSONOUT) {
        console.log(JSON.stringify(summary, null, 2));
    } else {
        console.log('');
        console.log('--- summary ---');
        console.log('  asked      : ' + rows.length + ' address(es)');
        console.log('  answered   : ' + got);
        console.log('  silent     : ' + (missing.length ? missing.join(', ') : 'none'));
        console.log('  bus frames : ' + summary.busFrames + ' in 1.2 s before the scan');
    }

    await closeLink();
    process.exit(got === rows.length ? 0 : 1);
});

sock.connect(PORT, host);

