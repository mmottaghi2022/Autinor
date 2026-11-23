// crc-check.js -- print the CRC-32 of every object in a pack, using the designer's implementation
// (same polynomial as Lcd_node_gui/index.html and tools/lcd-upload.js). Used to prove that
// tools/lcd-upload-uart.ps1 computes the identical CRC before a single byte goes on the wire.
const fs = require('fs');
const bin = fs.readFileSync(process.argv[2]);
function crc32(buf) {
  let c, crc = 0xFFFFFFFF;
  for (let i = 0; i < buf.length; i++) {
    c = (crc ^ buf[i]) & 0xFF;
    for (let k = 0; k < 8; k++) c = (c & 1) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
    crc = (crc >>> 8) ^ c;
  }
  return (crc ^ 0xFFFFFFFF) >>> 0;
}
let p = 5;
for (let i = 0; i < bin[4]; i++) {
  const id = bin[p], len = bin[p + 1] | (bin[p + 2] << 8);
  const d = bin.slice(p + 3, p + 3 + len);
  console.log(`obj ${id} ${len} B crc 0x${crc32(d).toString(16).toUpperCase().padStart(8, '0')}  ${d.slice(0, 4).toString('latin1')}`);
  p += 3 + len;
}
