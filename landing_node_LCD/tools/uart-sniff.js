/* Passive UART sniffer on the dongle's iCAN bridge (:8089).
   Logs every byte the bridge delivers, with a timestamp, to tools\out\uart-sniff.log.
   Used to correlate the vendor tool's menu actions with what it writes to the iCAN.
   Stops when %TEMP%\sniff-stop exists (or after MAX_MIN minutes). */
const net = require('net'), fs = require('fs'), path = require('path');
const HOST = process.argv[2] || '192.168.1.52';
const PORT = parseInt(process.argv[3] || '8089', 10);
const MAX_MIN = parseFloat(process.argv[4] || '30');
const OUT = path.join(__dirname, 'out', 'uart-sniff.log');
const STOP = path.join(process.env.TEMP || '.', 'sniff-stop');

function ts() { const d = new Date(); return d.toTimeString().slice(0, 8) + '.' + String(d.getMilliseconds()).padStart(3, '0'); }
function hexs(b) { return b.toString('hex').replace(/../g, '$& ').trim(); }
function asciis(b) { let s = ''; for (const c of b) s += (c >= 32 && c < 127) ? String.fromCharCode(c) : '.'; return s; }
function log(s) { try { fs.appendFileSync(OUT, s + '\n', 'utf8'); } catch (e) { } }

log('# ---- sniff session start ' + new Date().toISOString() + '  ' + HOST + ':' + PORT + ' ----');
let sock = null, bytes = 0, frames = 0;

function connect() {
  if (fs.existsSync(STOP)) { log('# stop file seen - exiting'); process.exit(0); }
  sock = new net.Socket();
  sock.setNoDelay(true);
  sock.on('data', d => {
    bytes += d.length; frames++;
    log(ts() + ' RX ' + String(d.length).padStart(3) + 'B  ' + hexs(d) + '  |' + asciis(d) + '|');
  });
  sock.on('error', e => log(ts() + ' ERR ' + e.message));
  sock.on('close', () => { log(ts() + ' closed - reconnecting in 2 s'); setTimeout(connect, 2000); });
  sock.connect(PORT, HOST, () => log(ts() + ' connected to ' + HOST + ':' + PORT + ' (passive, nothing sent)'));
}
connect();
setInterval(() => { if (fs.existsSync(STOP)) { log('# stop file seen - ' + bytes + ' B in ' + frames + ' reads'); process.exit(0); } }, 1000);
setTimeout(() => { log('# max time reached - ' + bytes + ' B in ' + frames + ' reads'); process.exit(0); }, MAX_MIN * 60000);
