/*
 *  lcd-can-link.js -- is the dedicated dongle<->node CAN pair actually connected?
 *
 *  Why this exists: a pack upload that fails looks the same for four different faults, and the
 *  uploader cannot tell them apart (it only counts committed objects). This asks the dongle
 *  directly and prints one verdict line, so "the pair is not wired" stops being mistaken for
 *  "the bit rate is wrong":
 *
 *    V       the dongle's SLCAN firmware answers (V1013 = the CANable-style firmware we run)
 *    S3/S6   the rate command is accepted
 *    F       status flags. 0x02 = TX FIFO full, i.e. frames have been queued and NOT acknowledged
 *            by anybody: the dongle is driving CANH/CANL, there is no second node on the pair.
 *            0x00 after a burst = the frames went out and were acknowledged (the node is there).
 *            0x04 / 0x08 / 0x10 = error warning / passive / bus off, same story in harsher words.
 *    answers 0x2A1 frames the node sends back to our 0x2A0 PING - the round trip, not just the TX
 *
 *  Usage:
 *      node tools/lcd-can-link.js                       # 500 kbit/s, 4 s, 30 ms between frames
 *      node tools/lcd-can-link.js --kbps 100            # 100 kbit/s (a field-rate node)
 *      node tools/lcd-can-link.js --sec 8 --gap 20
 *      node tools/lcd-can-link.js --host 192.168.1.52 --port 8090
 *
 *  Exit code: 0 = the node answered, 1 = no answer (link/rate/transceiver), 2 = could not talk to the dongle.
 */
'use strict';

const net = require('net');
const fs  = require('fs');
const path = require('path');

function argOf(name, def) {
  const i = process.argv.indexOf('--' + name);
  if (i < 0) return def;
  const v = process.argv[i + 1];
  if (v === undefined || v.startsWith('--')) return true;
  return v;
}

// The dongle address: --host, then ICAN_DONGLE_IP, then tools/out/ican-wifi.txt (the GUI writes it).
function dongleHost() {
  const fromArg = argOf('host', '');
  if (fromArg && fromArg !== true) return String(fromArg);
  if (process.env.ICAN_DONGLE_IP) return process.env.ICAN_DONGLE_IP;
  try {
    const f = path.join(__dirname, 'out', 'ican-wifi.txt');
    const m = fs.readFileSync(f, 'utf8').match(/(\d{1,3}(?:\.\d{1,3}){3})/);
    if (m) return m[1];
  } catch (e) { }
  return '192.168.1.52';
}

// The rate the whole bench runs at: tools/out/can-kbps.txt, written by the web GUI (/api/canrate). One dongle,
// one SLCAN channel, one rate - a per-tool default is exactly how two modules end up fighting over the bus.
function sharedKbps() {
  try {
    const v = fs.readFileSync(path.join(__dirname, '..', '..', 'tools', 'out', 'can-kbps.txt'), 'utf8').trim();
    if (/^\d+$/.test(v)) return parseInt(v, 10);
  } catch (e) { }
  return 100;
}
const KBPS  = parseInt(argOf('kbps', sharedKbps()), 10);
const SECS  = parseFloat(argOf('sec', '4'));
const GAP   = parseInt(argOf('gap', '30'), 10);
const HOST  = dongleHost();
const PORT  = parseInt(argOf('port', '8090'), 10);
const SCMD  = ({ 100: 'S3', 125: 'S4', 250: 'S5', 500: 'S6' })[KBPS];

if (!SCMD) {
  console.log('unsupported --kbps ' + KBPS + ' (100 / 125 / 250 / 500)');
  process.exit(2);
}

const STATUS = {
  0x01: 'RX FIFO full', 0x02: 'TX FIFO full (frames sent, nobody acknowledged them)',
  0x04: 'error warning', 0x08: 'error passive', 0x10: 'bus off'
};
function statusText(hex) {
  const v = parseInt(hex, 16);
  if (!v) return 'idle/clean - frames were acknowledged if any were sent';
  const out = [];
  for (const bit of Object.keys(STATUS)) { if (v & Number(bit)) out.push(STATUS[bit]); }
  return out.length ? out.join(' + ') : ('flags 0x' + hex);
}

const s = new net.Socket();
s.setNoDelay(true);
let rx = '';
const lines = [];
s.on('data', d => {
  rx += d.toString('latin1');
  let i;
  while ((i = rx.indexOf('\r')) >= 0) { lines.push(rx.slice(0, i)); rx = rx.slice(i + 1); }
});
s.on('error', e => {
  console.log('dongle ' + HOST + ':' + PORT + ' -> ' + e.message);
  console.log('VERDICT: cannot reach the dongle. Another client may hold its single SLCAN socket');
  console.log('         (stop the GUI server, or wait for the doctor window to end).');
  process.exit(2);
});
s.setTimeout(6000);
s.on('timeout', () => {
  console.log('VERDICT: the dongle accepted the TCP connection but said nothing.');
  process.exit(2);
});

const sleep = ms => new Promise(r => setTimeout(r, ms));

s.connect(PORT, HOST, async () => {
  const ask = async (cmd, wait) => {
    const n0 = lines.length;
    s.write(cmd + '\r');
    await sleep(wait || 300);
    return lines.slice(n0).filter(x => x !== '').join(' ');
  };

  console.log('dongle ' + HOST + ':' + PORT + '  rate ' + KBPS + ' kbit/s (' + SCMD + ')');
  await ask('C', 350);                       // close first: the rate is only accepted while closed
  await ask(SCMD, 350);
  await ask('O', 350);
  const aV = await ask('V', 350);
  console.log('  firmware : ' + (aV || '(no version answer)'));

  const n0 = lines.length;
  const t0 = Date.now();
  const timer = setInterval(() => { try { s.write('t2A0801000000000000\r'); } catch (e) { } }, GAP);
  await sleep(Math.round(SECS * 1000));
  clearInterval(timer);
  let answers = 0, others = 0;
  for (const ln of lines.slice(n0)) {
    if (/^t2A1/i.test(ln)) answers++;
    else if (/^t[0-9A-Fa-f]{3}/.test(ln)) others++;
  }
  const secs = (Date.now() - t0) / 1000;
  const frames = Math.round(secs * 1000 / GAP);

  const aF = await ask('F', 400);
  const mF = /F([0-9A-Fa-f]{2})/.exec(aF);
  console.log('  sent     : ' + frames + ' x 0x2A0 PING in ' + secs.toFixed(1) + ' s');
  console.log('  heard    : ' + answers + ' x 0x2A1 answer, ' + others + ' other frame(s)');
  if (mF) console.log('  status   : F' + mF[1] + ' = ' + statusText(mF[1]));
  else console.log('  status   : ' + (aF || 'F not supported by this firmware'));

  let code;
  if (answers > 0) {
    console.log('VERDICT: the pair works at ' + KBPS + ' kbit/s - the node answered ' + answers + ' time(s).');
    code = 0;
  } else {
    code = 1;
    console.log('VERDICT: no answer from a node at ' + KBPS + ' kbit/s.');
    if (mF && (parseInt(mF[1], 16) & 0x1F)) {
      console.log('         The dongle transmitted but nothing acknowledged it (status above): check CANH/CANL');
      console.log('         between the dongle and this node, the 120 ohm termination, and the transceiver supply.');
    } else {
      console.log('         The dongle reports a clean bus, so the node is deaf at this rate: confirm the node');
      console.log('         build rate (a 500 kbit/s build is deaf at 100 and the other way round).');
    }
  }
  if (process.argv.indexOf('--trace') >= 0) console.log('  trace: ' + lines.slice(-12).join(' | '));
  s.write('C\r');
  await sleep(120);
  s.destroy();
  process.exit(code);
});
