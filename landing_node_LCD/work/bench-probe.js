//
//  bench-probe.js -- read-only CAN bench probe (diagnostic, not production).
//
//  One TCP session per rate. For each rate it prints the dongle's version and TWAI state (`V`, `P`),
//  then asks the bus three independent ways and prints EVERY byte that comes back:
//
//      1. doctor request   0x7E0  [00 00 01 00 00 00 00 00]   (answer: 0x7E0, d0 = 'N')
//      2. PING             0x2A0  [01 00 00 00 00 00 00 00]   (answer: 0x2A1, status 2 = IDENT)
//      3. `P` again        -- TEC/REC after transmitting tell "no ACK" from "never sent"
//
//  `V` is the discriminator the other tools lack: the dongle answers it unconditionally, so an empty
//  reply means the SLCAN session is NOT being serviced (another client holds 8090) - which every other
//  tool mis-reports as "the node did not answer".
//
//  usage:  node work/bench-probe.js [--host 192.168.1.52] [--ms 1200] [--rates 100,500]
//
'use strict';
const net = require('net');
const fs = require('fs');

const OUT = 'C:/Temp/bench.txt';
fs.writeFileSync(OUT, '');
function say(s) { console.log(s); fs.appendFileSync(OUT, s + '\n'); }

function arg(name, def) {
  const i = process.argv.indexOf('--' + name);
  return i > 0 && process.argv[i + 1] ? process.argv[i + 1] : def;
}
const HOST = arg('host', '192.168.1.52');
const MS = parseInt(arg('ms', '1500'), 10);
const N = parseInt(arg('repeat', '1'), 10);
const RATES = String(arg('rates', '100')).split(',').map(s => parseInt(s, 10));
const SCMD = { 10: 'S0', 20: 'S1', 50: 'S2', 100: 'S3', 125: 'S4', 250: 'S5', 500: 'S6', 800: 'S7' };

const sleep = ms => new Promise(r => setTimeout(r, ms));

async function probe(kbps) {
  const sock = new net.Socket();
  sock.setNoDelay(true);
  let rx = '', log = [];
  sock.on('data', d => {
    rx += d.toString('latin1');
    let i;
    while ((i = rx.indexOf('\r')) >= 0) {
      const line = rx.slice(0, i);
      rx = rx.slice(i + 1);
      if (line.length) log.push(line);
    }
  });
  const take = () => { const c = log.slice(); log.length = 0; return c; };

  const connected = await new Promise(res => {
    sock.setTimeout(2500, () => res(false));
    sock.once('error', () => res(false));
    sock.once('connect', () => res(true));
    sock.connect(8090, HOST);
  });
  if (!connected) { say(`--- ${kbps} kbit/s: TCP connect to ${HOST}:8090 FAILED`); return; }
  sock.setTimeout(0);

  sock.write('V\r'); await sleep(400);
  const v = take();
  say(`=== ${kbps} kbit/s   dongle V -> ${JSON.stringify(v)}`);
  if (!v.length) { say('    !! SLCAN slot not serviced'); sock.end(); return; }

  sock.write('C\r'); await sleep(150);
  sock.write(SCMD[kbps] + '\r'); await sleep(200);
  sock.write('O\r'); await sleep(400);
  const opened = take();
  sock.write('P\r'); await sleep(300);
  say(`    open ${SCMD[kbps]} ${JSON.stringify(opened)}   P -> ${JSON.stringify(take())}`);

  // passive listen: does anything at all talk? (controller traffic shows up here)
  const passive = [];
  const t0 = Date.now();
  while (Date.now() - t0 < 1500) {
    for (const l of take()) passive.push(l);
    await sleep(50);
  }
  say(`    passive 1.5 s -> ${passive.length} frame(s) ${passive.length ? JSON.stringify(passive.slice(0, 8)) : ''}`);

  let docHits = 0, pingHits = 0;
  for (let k = 0; k < N; k++) {
    sock.write('t7E08' + '0000010000000000' + '\r'); await sleep(MS);
    const doc = take();
    if (doc.length) { docHits++; say(`    doctor 0x7E0 #${k + 1} -> ${JSON.stringify(doc)}`); }
    sock.write('t2A08' + '0100000000000000' + '\r'); await sleep(MS);
    const ping = take();
    if (ping.length) { pingHits++; say(`    PING   0x2A0 #${k + 1} -> ${JSON.stringify(ping)}`); }
    await sleep(300);
  }
  say(`    ${N} try/tries: doctor answered ${docHits}, PING answered ${pingHits}`);
  if (!docHits && !pingHits) say('    -> nothing answered at this rate');

  sock.write('P\r'); await sleep(300);
  say(`    P after       -> ${JSON.stringify(take())}`);

  sock.write('C\r'); await sleep(100);
  sock.end();
}

(async () => {
  say(`bench probe ${HOST}:8090  rates=${RATES.join(',')}  listen=${MS} ms per request`);
  for (const r of RATES) { await probe(r); await sleep(300); }
  setTimeout(() => process.exit(0), 100);
})();

