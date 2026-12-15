//
//  ps-run.js -- short-command runner for the PowerShell diagnostics in this folder.
//
//  The interactive PowerShell in this session mangles long command lines and writes UTF-16, so every
//  hardware step is wrapped: this script spawns one clean PowerShell (ExecutionPolicy Bypass) and
//  writes the output as UTF-8 to C:/Temp/psout.txt.
//
//  usage (keep the command itself short):
//      node ps-run.js stopgui                 stop the GUI server that holds COM4/8088
//      node ps-run.js status                  dongle-wifi.ps1 -StatusOnly   (V, P, W?)
//      node ps-run.js cycle                   dongle-wifi.ps1 -Cycle        (W0 -> WC -> poll)
//      node ps-run.js set <ssid> <pass>       dongle-wifi.ps1 -Ssid -Pass   (provision)
//      node ps-run.js bridge                  dongle-bridge-diag.ps1        (UART pair / baud)
//
'use strict';
const { execFileSync } = require('child_process');
const fs = require('fs');
const path = require('path');

const HERE = __dirname;
const OUT = 'C:/Temp/psout.txt';
const PS = 'powershell';
const wifiScript = path.join(HERE, 'dongle-wifi.ps1');
const brScript = path.join(HERE, 'dongle-bridge-diag.ps1');

const cmd = (process.argv[2] || 'status').toLowerCase();
const a3 = process.argv[3] || '';
const a4 = process.argv[4] || '';

function run(args, label) {
  let out = '';
  try {
    out = execFileSync(PS, args, { encoding: 'utf8', timeout: 120000, windowsHide: true });
  } catch (e) {
    out = (e.stdout || '') + (e.stderr || '') + '\n[exit ' + (e.status === undefined ? '?' : e.status) + ']';
  }
  fs.writeFileSync(OUT, '### ' + label + '\n' + out, 'utf8');
  console.log('### ' + label + ' -> ' + OUT + ' (' + out.length + ' chars)');
  // echo the tail so a short terminal shows the important part
  const tail = out.trim().split('\n').slice(-12).join('\n');
  if (tail) console.log(tail);
}

if (cmd === 'stopgui') {
  const ps = "Get-NetTCPConnection -LocalPort 8088 -State Listen -ErrorAction SilentlyContinue | " +
             "ForEach-Object { Stop-Process -Id $_.OwningProcess -Force; 'stopped ' + $_.OwningProcess }";
  run(['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ps], 'stopgui');
} else if (cmd === 'startgui') {
  // restart the GUI with the dongle port pinned, then prove it found it
  const ps = "Start-Process powershell -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File'," +
             "'D:\\Projects\\Autinor\\tools\\icangui-web.ps1','-Dongle','COM4' -WindowStyle Minimized";
  run(['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ps], 'startgui');
  setTimeout(() => {
    const http = require('http');
    const get = p => new Promise(res => {
      const r = http.get({ host: '127.0.0.1', port: 8088, path: p, timeout: 6000 }, x => {
        let b = ''; x.on('data', d => { b += d; }); x.on('end', () => res(b));
      });
      r.on('timeout', () => { r.destroy(); res('(timeout)'); });
      r.on('error', e => res('(error ' + e.message + ')'));
    });
    (async () => {
      const st = await get('/api/status');
      let line = '### gui after restart: ' + String(st).slice(0, 300);
      console.log(line);
      fs.appendFileSync(OUT, '\n' + line + '\n', 'utf8');
      const wf = await get('/api/wifi');
      line = '### /api/wifi: ' + String(wf).slice(0, 200);
      console.log(line);
      fs.appendFileSync(OUT, line + '\n', 'utf8');
    })();
  }, 6000);
} else if (cmd === 'status') {
  run(['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', wifiScript, '-Com', 'COM4', '-StatusOnly'], 'wifi status');
} else if (cmd === 'cycle') {
  run(['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', wifiScript, '-Com', 'COM4', '-Cycle'], 'wifi cycle');
} else if (cmd === 'set') {
  if (!a3) { console.log('usage: node ps-run.js set <ssid> <pass>'); process.exit(2); }
  run(['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', wifiScript, '-Com', 'COM4', '-Ssid', a3, '-Pass', a4],
      'wifi set "' + a3 + '"');
} else if (cmd === 'upload500') {
  const pack = process.argv[3] || 'D:/Projects/Autinor/tools/out/lcd-pack-123601.bin';
  run(['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', path.join(HERE, 'can-upload-com.ps1'),
       '-Com', 'COM4', '-Kbps', '500', '-Pack', pack], 'upload at 500k over COM4');
} else if (cmd === 'canprobe') {
  run(['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', path.join(HERE, 'dongle-can-probe.ps1'),
       '-Com', 'COM4'], 'node test over USB');
} else if (cmd === 'bridge') {
  run(['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', brScript, '-Com', 'COM4'], 'bridge diag');
} else {
  console.log('unknown command: ' + cmd);
  process.exit(2);
}
