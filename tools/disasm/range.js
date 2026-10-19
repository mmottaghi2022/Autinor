// range.js -- print an address range from the linear annotated listing.
// usage: node range.js 1F900 1FCD0  -> tools/out/_range.txt (and stdout)
const fs = require('fs');
const path = require('path');
const OUT = path.join(__dirname, '..', 'out');
const lo = parseInt(process.argv[2], 16), hi = parseInt(process.argv[3], 16);
const rows = fs.readFileSync(path.join(OUT, 'ican-fw.linear.dis'), 'utf8').split(/\r?\n/).filter((l) => {
  const m = /^\s*([0-9A-Fa-f]{4,8}):/.exec(l);
  if (!m) return false;
  const a = parseInt(m[1], 16);
  return a >= lo && a < hi;
});
const file = path.join(OUT, `_range_${process.argv[2]}_${process.argv[3]}.txt`);
fs.writeFileSync(file, rows.join('\r\n') + '\r\n', 'utf8');
console.log(`0x${lo.toString(16)}..0x${hi.toString(16)}: ${rows.length} instructions -> ${file}`);
