'use strict';
/*
 * build_fw.js -- build one firmware tree and print the summary lines of its build log.
 *
 *     node work\v48\build_fw.js firmware_5
 *
 * build.ps1 writes the full log to <tree>\out\build.txt; this only runs it and prints the lines a bench
 * cares about (errors, FLASH/RAM, the merged image). Exit code = the build's.
 */
const fs = require('fs');
const path = require('path');
const cp = require('child_process');

const tree = process.argv[2] || 'firmware_5';
const root = path.resolve(__dirname, '..', '..');
const ps1 = path.join(root, tree, 'app', 'build.ps1');
if (!fs.existsSync(ps1)) { console.error('no build.ps1 at ' + ps1); process.exit(2); }

const r = cp.spawnSync('powershell', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ps1],
                       { cwd: root, encoding: 'utf8' });
const logFile = path.join(root, tree, 'out', 'build.txt');
const lines = fs.existsSync(logFile) ? fs.readFileSync(logFile, 'utf8').split(/\r?\n/) : [];
const keep = lines.filter(function (l) {
  return /error|FLASH:|RAM:|built:|image v|--- merge|no boot|APP_VERSION|not found/i.test(l);
});
console.log('== ' + tree + ' (build.ps1 exit ' + r.status + ')');
keep.forEach(function (l) { console.log('  ' + String(l).trim()); });
const bin = path.join(root, tree, 'app', 'out', 'lcdnode.bin');
if (fs.existsSync(bin)) console.log('  app bin: ' + fs.statSync(bin).size + ' B');
const outDir = path.join(root, tree, 'out');
if (fs.existsSync(outDir)) {
  fs.readdirSync(outDir).filter(function (f) { return /^lcdnode-full-.*\.bin$/.test(f); })
    .forEach(function (f) {
      const p = path.join(outDir, f);
      const h = require('crypto').createHash('sha256').update(fs.readFileSync(p)).digest('hex');
      console.log('  image: ' + f + '  ' + fs.statSync(p).size + ' B  sha256 ' + h);
    });
}
process.exit(r.status || 0);
