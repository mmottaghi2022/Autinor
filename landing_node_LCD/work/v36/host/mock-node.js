/*
 *  mock-node.js -- a V3.6 node emulated over the SLCAN text protocol on a TCP socket.
 *
 *  It exists so tools/lcd-can-v36-upload.js can be proven WITHOUT a dongle and WITHOUT a CAN bus: the same
 *  text lines the dongle forwards are parsed here, and the same answer frames are written back.
 *
 *  Emulated (firmware_4/app/proto.c): PING -> IDENT; TARGET -> 8B 01 (silence for a wrong tag);
 *  UID_LO/UID_HI -> one half silent, the pair -> 8B 02 (wrong) or 8B 00 (accepted, after ~20 ms);
 *  BEGIN/BEGIN2 -> NAK 10 unless the session is open; DATA -> ACK every 16 with the next sequence;
 *  END -> NAK 11 for a wrong sid, NAK 5 for a bad CRC, else ACK 0; APPLY -> NAK 11 or ACK 0.
 *
 *  Env modes:  MOCK_NO_ACCEPT=1 (pair matches, session never opens)
 *              MOCK_OLD_FW=1    (V2: TARGET is an unknown opcode -> NAK 1)
 *              MOCK_SILENT=1    (receive everything, answer nothing)
 */
'use strict';
const net = require('net');

const UID = [0x92, 0xB9, 0x47, 0x54, 0x31, 0x38, 0x35, 0x01, 0x41, 0x32, 0x34, 0x33];
const TAG = (UID[0] | (UID[1] << 8) | (UID[2] << 16) | (UID[3] << 24)) >>> 0;

function crc32(buf) {
  let c = 0xFFFFFFFF;
  for (let i = 0; i < buf.length; i++) {
    c ^= buf[i];
    for (let k = 0; k < 8; k++) c = (c & 1) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
  }
  return (c ^ 0xFFFFFFFF) >>> 0;
}

function start(port, cb) {
  const st = { sid: 0, open: false, lo: null, hi: null, xfer: null, objects: [], applied: 0, naks: [] };
  const server = net.createServer(sock => {
    sock.setNoDelay(true);
    let buf = '';
    const frame = bytes => sock.write('t2A1' + bytes.length.toString(16).toUpperCase() +
                                      bytes.map(b => b.toString(16).padStart(2, '0').toUpperCase()).join('') + '\r');
    const ack = d => frame([0x00, d & 0xFF, 0, 0, 0, 0, 0, 0]);
    const nak = c => { st.naks.push(c); frame([0x01, c & 0xFF, 0, 0, 0, 0, 0, 0]); };
    const ses = d => frame([0x8B, d & 0xFF, 0, 0, 0, 0, 0, 0]);
    const silent = process.env.MOCK_SILENT === '1';

    function handle(f) {
      const sid = f[5] & 0x7F;
      switch (f[0]) {
        case 0x01: frame([0x02, 0x00, 1, 6, 3, 0, 0, 0]); break;              // PING -> IDENT v3.6
        case 0x0B: {                                                           // TARGET
          if (process.env.MOCK_OLD_FW === '1') { nak(1); break; }
          const t = (f[1] | (f[2] << 8) | (f[3] << 16) | (f[4] << 24)) >>> 0;
          if (t !== TAG) break;                                                // not me: silence
          if (!sid) { ses(5); break; }
          st.sid = sid; st.open = false; st.lo = null; st.hi = null;
          ses(1);                                                             // 8B 01
          break;
        }
        case 0x0C:                                                             // UID_LO
        case 0x0D: {                                                           // UID_HI
          if (!st.sid || (f[7] & 0x7F) !== st.sid) break;
          if (f[0] === 0x0C) st.lo = f.slice(1, 7); else st.hi = f.slice(1, 7);
          if (!st.lo || !st.hi) break;                                         // one half: silent, by design
          if (JSON.stringify(st.lo.concat(st.hi)) !== JSON.stringify(UID)) { ses(2); st.open = false; break; }
          if (process.env.MOCK_NO_ACCEPT === '1') break;
          setTimeout(() => { st.open = true; ses(0); }, 20);
          break;
        }
        case 0x02:                                                             // BEGIN
        case 0x08: {                                                           // BEGIN2
          if (!st.open) { nak(10); break; }
          const len = (f[0] === 0x08) ? ((f[2] | (f[3] << 8) | (f[4] << 16) | (f[5] << 24)) >>> 0)
                                      : (f[2] | (f[3] << 8));
          const crc = (f[0] === 0x08) ? 0
                                      : ((f[4] | (f[5] << 8) | (f[6] << 16) | (f[7] << 24)) >>> 0);
          st.xfer = { kind: f[1], len, crc, buf: [], expect: 0 };
          ack(0);
          break;
        }
        case 0x03: {                                                           // DATA
          if (!st.open) { nak(10); break; }
          if (!st.xfer) { nak(7); break; }
          if (f[1] !== st.xfer.expect) { nak(9); break; }
          for (let k = 0; k < 6; k++) st.xfer.buf.push(f[2 + k]);
          st.xfer.expect = (st.xfer.expect + 1) & 0xFF;
          if ((st.xfer.buf.length / 6) % 16 === 0) ack(st.xfer.expect);
          break;
        }
        case 0x04: {                                                           // END
          if (!st.xfer) { nak(7); break; }
          if ((f[6] & 0xFF) !== st.sid) { nak(11); break; }
          if (f[5] === 1) st.xfer.crc = ((f[1] | (f[2] << 8) | (f[3] << 16) | (f[4] << 24)) >>> 0);
          const data = st.xfer.buf.slice(0, st.xfer.len);
          if (data.length !== st.xfer.len || crc32(Buffer.from(data)) !== st.xfer.crc) { nak(5); break; }
          st.objects.push({ kind: st.xfer.kind, data });
          st.xfer = null;
          ack(0);
          break;
        }
        case 0x05:                                                             // APPLY
          if ((f[7] & 0xFF) !== st.sid) { nak(11); break; }
          st.applied = f[1];
          ack(0);
          break;
        default:
          nak(1);
      }
    }

    sock.on('data', d => {
      buf += d.toString('latin1');
      let i;
      while ((i = buf.indexOf('\r')) >= 0) {
        const line = buf.slice(0, i).trim();
        buf = buf.slice(i + 1);
        if (!line) { if (!silent) sock.write('\r'); continue; }
        if (line === 'C' || line === 'O' || /^S\d$/.test(line)) { if (!silent) sock.write('\r'); continue; }
        const m = /^t([0-9A-Fa-f]{3})([0-9A-Fa-f])([0-9A-Fa-f]*)$/.exec(line);
        if (!m || silent) continue;
        const id = parseInt(m[1], 16), n = parseInt(m[2], 16), f = [];
        for (let k = 0; k < n; k++) f.push(parseInt(m[3].substr(k * 2, 2), 16));
        if (id !== 0x2A0 || !f.length) continue;
        handle(f);
      }
    });
    sock.on('error', () => { });
  });
  server.listen(port, '127.0.0.1', () => cb(server, st, server.address().port));
}

module.exports = { start, UID, TAG, crc32 };
