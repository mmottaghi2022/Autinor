//
//  survey-dongle.js -- read-only survey of the two dongle source trees (diagnostic, not production).
//
//  Answers three questions that decide how the WiFi lost its credentials:
//    1. does the NEW image (can_dongle_v2) even contain the WiFi bridge?
//    2. which sources does its CMakeLists compile?
//    3. are SSID/password baked into any sdkconfig, or only in NVS?
//
//  Writes UTF-8 to C:/Temp/survey.txt (PowerShell's own redirection produces UTF-16, which is why the
//  terminal listings looked like garbage).
//
'use strict';
const fs = require('fs');
const path = require('path');

const ROOT = 'D:/Projects/Autinor/firmware';
const OUT = 'C:/Temp/survey.txt';
const lines = [];
const say = s => lines.push(s);

function ls(dir) {
  try { return fs.readdirSync(dir, { withFileTypes: true }).map(d => (d.isDirectory() ? d.name + '/' : d.name)); }
  catch (e) { return ['<cannot list: ' + e.code + '>']; }
}
function readIf(p) { try { return fs.readFileSync(p, 'utf8'); } catch (e) { return null; } }
function grep(file, re, max) {
  const t = readIf(file); if (t === null) return ['<missing>'];
  const hits = [];
  t.split(/\r?\n/).forEach((l, i) => { if (re.test(l) && hits.length < (max || 12)) hits.push((i + 1) + ': ' + l.trim()); });
  return hits.length ? hits : ['<no match>'];
}

for (const tree of ['can_dongle', 'can_dongle_v2']) {
  const base = path.join(ROOT, tree);
  say('================ ' + base);
  say('main/ :');
  for (const f of ls(path.join(base, 'main'))) say('   ' + f);
  say('root  :');
  for (const f of ls(base)) if (!/^(build|managed_components|\.git)/.test(f)) say('   ' + f);
  say('');
  say('CMakeLists (main) SRCS:');
  for (const h of grep(path.join(base, 'main', 'CMakeLists.txt'), /\.c\b|SRCS|idf_component_register/i, 25)) say('   ' + h);
  say('');
  say('wifi_bridge.c present? ' + fs.existsSync(path.join(base, 'main', 'wifi_bridge.c')));
  say('wifi_bridge.c: NVS / W-command lines');
  for (const h of grep(path.join(base, 'main', 'wifi_bridge.c'),
      /nvs_|"W|WS|WP|WC|W0|esp_wifi_set_config|wifi_port|WIFI_PORT/i, 20)) say('   ' + h);
  say('');
  say('slcan.c: W command dispatch');
  for (const h of grep(path.join(base, 'main', 'slcan.c'), /case 'W'|WifiCmd|wifi_cmd|WS<|WP</i, 12)) say('   ' + h);
  say('');
  say('sdkconfig SSID/password:');
  for (const f of ['sdkconfig.defaults', 'sdkconfig', 'sdkconfig.defaults.esp32s3']) {
    const p = path.join(base, f);
    if (!fs.existsSync(p)) { say('   ' + f + ': <absent>'); continue; }
    const hits = grep(p, /WIFI_SSID|WIFI_PASSWORD|WIFI_AUTH/i, 6);
    hits.forEach(h => say('   ' + f + ' ' + h));
  }
  say('');
}

// what the GUI/tools think the dongle address is, and where credentials might be cached
say('================ cached address / settings files');
for (const p of ['D:/Projects/Autinor/tools/out/ican-wifi.txt', 'D:/Projects/Autinor/tools/out/can-kbps.txt']) {
  const t = readIf(p);
  say('   ' + p + ': ' + (t === null ? '<absent>' : JSON.stringify(t.trim())));
}
say('');
say('================ files under tools/out mentioning wifi/ssid/pass');
const outDir = 'D:/Projects/Autinor/tools/out';
for (const f of ls(outDir)) {
  if (!/\.(txt|json|ps1|js)$/i.test(f)) continue;
  const t = readIf(path.join(outDir, f)); if (!t) continue;
  if (/ssid|password|passwd|wifi/i.test(t)) say('   ' + f + '  (' + t.length + ' B)');
}

fs.writeFileSync(OUT, lines.join('\n'), 'utf8');
console.log('written ' + OUT + ' (' + lines.length + ' lines)');
