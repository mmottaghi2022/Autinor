//
//  gui-status.js -- read the running GUI server's own view of its links (diagnostic, not production).
//
//  /api/status returns `dongle = (DongleSp ? Dongle : '')`, i.e. the port name ONLY when the serial port
//  object exists (icangui-web.ps1:2536). /api/wifi with no query returns its status/error. Together they
//  say whether "the dongle port is not open" is a missing port name or a failed open.
//
'use strict';
const http = require('http');
const fs = require('fs');

const OUT = 'C:/Temp/gui.txt';
const lines = [];
function get(path) {
  return new Promise(res => {
    const req = http.get({ host: '127.0.0.1', port: 8088, path, timeout: 8000 }, r => {
      let b = '';
      r.on('data', d => { b += d; });
      r.on('end', () => res({ status: r.statusCode, body: b }));
    });
    req.on('timeout', () => { req.destroy(); res({ status: 0, body: '(timeout)' }); });
    req.on('error', e => res({ status: 0, body: '(error: ' + e.message + ')' }));
  });
}

(async () => {
  for (const p of ['/api/status', '/api/wifi']) {
    const r = await get(p);
    lines.push(p + '  ->  HTTP ' + r.status);
    try {
      const j = JSON.parse(r.body);
      lines.push(JSON.stringify(j, null, 1).split('\n').slice(0, 40).join('\n'));
    } catch (e) {
      lines.push(String(r.body).slice(0, 400));
    }
    lines.push('');
  }
  fs.writeFileSync(OUT, lines.join('\n'), 'utf8');
  console.log('written ' + OUT);
})();
