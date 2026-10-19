// ctx.js -- print N lines of context around every match of a regex in a file
// usage: node ctx.js <file> <regex> <before> <after> > out
const fs = require('fs');
const [file, re, b, a] = process.argv.slice(2);
const before = +(b || 12), after = +(a || 12);
const lines = fs.readFileSync(file, 'utf8').split(/\r?\n/);
const rx = new RegExp(re);
const out = [];
for (let i = 0; i < lines.length; i++) {
  if (!rx.test(lines[i])) continue;
  out.push('', `---- match @ line ${i + 1} ----`);
  for (let j = Math.max(0, i - before); j <= Math.min(lines.length - 1, i + after); j++) out.push(lines[j]);
}
fs.writeFileSync(file.replace(/\.txt$/, '') + '_ctx.txt', out.join('\r\n') + '\r\n', 'utf8');
console.log(`${out.length} lines -> ${file.replace(/\.txt$/, '')}_ctx.txt`);
