//
//  wifi-scan.js -- find the SLCAN dongle on the local WiFi network (diagnostic, not production).
//
//  The cached address in tools/out/ican-wifi.txt goes stale: a DHCP lease can move, and the old
//  address then belongs to some other device that answers ping but refuses TCP 8090 - which every tool
//  reports as "the node did not answer".
//
//  This scans the local /24 for TCP 8090 and identifies each hit with the SLCAN "V" command (the
//  dongle answers "V<version>\r"). Read-only: no CAN traffic is generated.
//
//  usage:  node work/wifi-scan.js [--port 8090] [--ms 250]
//
'use strict';
const net = require('net');
const os = require('os');

function arg(name, def) {
  const i = process.argv.indexOf('--' + name);
  return i > 0 && process.argv[i + 1] ? process.argv[i + 1] : def;
}
const PORT = parseInt(arg('port', '8090'), 10);
const MS = parseInt(arg('ms', '250'), 10);

function localNets() {
  const out = [];
  const ifs = os.networkInterfaces();
  for (const name of Object.keys(ifs)) {
    for (const a of ifs[name] || []) {
      if (a.family === 'IPv4' && !a.internal) out.push({ name, addr: a.address, mask: a.netmask });
    }
  }
  return out;
}

function tryHost(ip) {
  return new Promise(res => {
    const s = new net.Socket();
    let done = false, rx = '';
    const finish = v => { if (!done) { done = true; s.destroy(); res(v); } };
    s.setTimeout(MS, () => finish(null));
    s.once('error', () => finish(null));
    s.once('connect', () => {
      s.write('V\r');
      setTimeout(() => finish(rx ? rx.trim() : '(open, no V reply)'), 500);
    });
    s.on('data', d => { rx += d.toString('latin1'); });
    s.connect(PORT, ip);
  });
}

(async () => {
  const nets = localNets();
  if (!nets.length) { console.log('no IPv4 interface found'); process.exit(2); }

  const hits = [];
  for (const n of nets) {
    const base = n.addr.split('.').slice(0, 3).join('.');
    console.log(`interface ${n.name}: ${n.addr}/${n.mask}  scanning ${base}.1-254 : ${PORT}  timeout ${MS} ms`);
    const hosts = [];
    for (let i = 1; i <= 254; i++) hosts.push(`${base}.${i}`);
    for (let i = 0; i < hosts.length; i += 32) {
      const batch = hosts.slice(i, i + 32);
      const r = await Promise.all(batch.map(ip => tryHost(ip)));
      r.forEach((v, k) => { if (v !== null) hits.push({ iface: n.name, ip: batch[k], v }); });
    }
  }

  console.log('');
  if (!hits.length) console.log(`no device answered on ${PORT} on any interface`);
  for (const h of hits) console.log(`  ${h.ip}:${PORT}  via ${h.iface}  ->  ${JSON.stringify(h.v)}`);
  console.log('(a dongle answers "V<version>", e.g. "V1.7")');
  process.exit(0);
})();
