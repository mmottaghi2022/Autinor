// bittiming.js -- dump the 19-TQ CAN bit-timing table at 0x2660C and decode it
const fs = require('fs');
const path = require('path');
const b = fs.readFileSync(path.join(__dirname, '..', 'out', 'ican-fw.bin'));
const out = ['=== CAN bit-timing table @ 0x2660C (u16 entries) ==='];
for (let i = 0; i < 48; i += 2) {
  const a = 0x2660c + i;
  const v = b.readUInt16LE(a);
  const brp = v & 0x3f, sjw = (v >> 6) & 3, tseg2 = (v >> 8) & 7, tseg1 = (v >> 12) & 0xf;
  out.push(`  ${a.toString(16).toUpperCase()}  ${v.toString(16).toUpperCase().padStart(4, '0')}  BRP=${brp} SJW=${sjw} TSEG2=${tseg2} TSEG1=${tseg1}  -> 1+${tseg1}+${tseg2} = ${1 + tseg1 + tseg2} TQ  @ BRP=${brp + 1}`);
}
fs.writeFileSync(path.join(__dirname, '..', 'out', '_bittiming.txt'), out.join('\r\n') + '\r\n', 'utf8');
console.log(out.join('\n'));
