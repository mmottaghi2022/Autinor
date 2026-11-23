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
//  Protocol (docs\lcd-node-doctor.md), four bytes of sense on top of the existing alive frame:
//
//      request  0x7E0  DLC 8   d2 bit0 = 1 ("NODE ALIVE"), d3 = floor to interrogate (0 = every node)
//      answer   0x7E1  DLC 8   d0 'N', d1 floor, d2 version major, d3 version minor,
//                              d4 flags (1 content ready, 2 pictures, 4 OOS, 8 CAN not at 100k),
//                              d5 uptime/5 s, d6 TEC, d7 REC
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
const KBPS    = parseInt(arg('kbps', 100), 10);
const FROM    = parseInt(arg('from', 1), 10);
const FLOORS  = parseInt(arg('floors', 32), 10);
const REPEAT  = parseInt(arg('repeat', 1), 10);
const WAIT    = parseInt(arg('timeout', 180), 10);
const ALL     = !!arg('all', false);
const JSONOUT = !!arg('json', false);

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

const sock = new net.Socket();
sock.setNoDelay(true);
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
        if (id === 0x7E1) replies.push(Buffer.from(m[3], 'hex'));
    }
});
sock.on('error', e => { console.error('socket:', e.message); process.exit(1); });

const sleep = ms => new Promise(r => setTimeout(r, ms));
function slcan(id, bytes) {
    const hex = bytes.map(b => (b & 255).toString(16).padStart(2, '0')).join('').toUpperCase();
    sock.write('t' + id.toString(16).toUpperCase().padStart(3, '0') + bytes.length + hex + '\r');
}
function alive(floor) { slcan(0x7E0, [0, 0, 1, floor & 0x3F, 0, 0, 0, 0]); }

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
    for (const c of ['C', SCMD, 'O']) { sock.write(c + '\r'); await sleep(120); }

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

    sock.write('C\r');
    await sleep(80);
    sock.end();
    process.exit(got === rows.length ? 0 : 1);
});

sock.connect(PORT, host);

