// fn_dump.js -- dump whole recovered functions that contain given addresses.
// usage: node fn_dump.js 18A2A 19D08 1F600 ...
const fs = require('fs');
const path = require('path');
const OUT = path.join(__dirname, '..', 'out');
const fns = fs.readFileSync(path.join(OUT, 'ican-fw.functions.csv'), 'utf8')
  .split(/\r?\n/).slice(1).filter(Boolean).map((l) => {
    const c = l.split(',');
    return { name: c[0], start: parseInt(c[1], 16), end: parseInt(c[2], 16), size: +c[3], insns: +c[4], calls: c[6] };
  });
const dis = fs.readFileSync(path.join(OUT, 'ican-fw.dis'), 'utf8').split(/\r?\n/);

const want = process.argv.slice(2).map((h) => parseInt(h, 16));
const out = [];
for (const a of want) {
  const f = fns.find((x) => a >= x.start && a < x.end);
  out.push('', '='.repeat(100));
  if (!f) { out.push(`no recovered function contains 0x${a.toString(16).toUpperCase()}`); continue; }
  out.push(`TARGET 0x${a.toString(16).toUpperCase()} -> ${f.name}  0x${f.start.toString(16).toUpperCase()}..0x${f.end.toString(16).toUpperCase()}  size=${f.size} insns=${f.insns}`);
  out.push(`callsOut=${f.calls}`);
  out.push('='.repeat(100));
  const i0 = dis.findIndex((l) => l.startsWith(f.name + ':'));
  if (i0 < 0) { out.push('body not found in ican-fw.dis'); continue; }
  out.push(dis[i0 - 3], dis[i0 - 2], dis[i0 - 1]);
  let i = i0;
  while (i < dis.length && !(i > i0 && /^-{20,}$/.test(dis[i].trim()) && false)) {
    out.push(dis[i]);
    i++;
    if (i >= dis.length) break;
    if (dis[i] && dis[i].startsWith('; ') && dis[i + 1] && dis[i + 1].startsWith('; ') && /size=0x/.test(dis[i + 1])) break;
  }
}
const file = path.join(OUT, `_fns_${process.argv[2]}.txt`);
fs.writeFileSync(file, out.join('\n') + '\n', 'utf8');
console.log(`wrote ${out.length} lines to ${file}`);
