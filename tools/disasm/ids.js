// ids.js -- list large immediates / literal loads inside given function dumps (CAN id hunting)
// usage: node ids.js _fns_19D08.txt _fns_19894.txt ...
const fs = require('fs');
const path = require('path');
const OUT = path.join(__dirname, '..', 'out');
const out = [];
for (const f of process.argv.slice(2)) {
  const lines = fs.readFileSync(path.join(OUT, f), 'utf8').split(/\r?\n/);
  out.push('', '='.repeat(90), 'FILE ' + f, '='.repeat(90));
  lines.forEach((l, i) => {
    // immediates >= 0x100 in cmp/mov/movw/sub/add, or literal loads
    if (/(cmp|movs?\.?w?|movw|subs?\.?w?|adds?\.?w?|ubfx|and)\b[^;]*#0x[1-9a-fA-F][0-9a-fA-F]{2,}/.test(l) ||
        (/ldr\s+r\d+,\s*\[pc/.test(l) && /= 0x0{4,}[0-9a-fA-F]{3,}/.test(l))) {
      out.push(l);
    }
  });
}
fs.writeFileSync(path.join(OUT, '_ids.txt'), out.join('\r\n') + '\r\n', 'utf8');
console.log(out.length + ' lines -> _ids.txt');
