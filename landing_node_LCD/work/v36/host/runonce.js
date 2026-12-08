/* runonce.js -- one upload against the mock, child output passthrough, hard 30 s wall. */
'use strict';
const path = require('path'), fs = require('fs'), os = require('os');
const { spawn } = require('child_process');
const mock = require('./mock-node.js');

const TOOL = path.resolve(__dirname, '..', '..', '..', 'tools', 'lcd-can-v36-upload.js');
const UID = '92B947543138350141323433';

const o1 = Buffer.concat([Buffer.from('SET1', 'latin1'), Buffer.from([0, 1, 2, 3, 4, 5])]);
const parts = [Buffer.from('PK02', 'latin1'), Buffer.from([1])];
const len = Buffer.alloc(4); len.writeUInt32LE(o1.length, 0);
parts.push(Buffer.from([4]), len, o1);
const tmp = path.join(os.tmpdir(), 'runonce.bin');
fs.writeFileSync(tmp, Buffer.concat(parts));
console.log('pack: ' + tmp + '  ' + o1.length + ' B object');

mock.start(0, (server, st, port) => {
  console.log('mock listening on ' + port);
  const args = [TOOL, tmp, '--uid', UID, '--host', '127.0.0.1', '--port', String(port),
                '--kbps', '500', '--gen', '1000'];
  console.log('child: node ' + args.slice(1).join(' '));
  const ch = spawn(process.execPath, args, { stdio: ['ignore', 'pipe', 'pipe'] });
  ch.stdout.on('data', d => process.stdout.write('[tool] ' + d.toString()));
  ch.stderr.on('data', d => process.stdout.write('[tool:err] ' + d.toString()));
  ch.on('close', code => {
    console.log('[child exit ' + code + ']');
    console.log('[mock] objects=' + st.objects.length + ' applied=' + st.applied + ' open=' + st.open +
                ' naks=' + JSON.stringify(st.naks));
    try { server.close(); } catch (e) { }
    process.exit(0);
  });
});
setTimeout(() => { console.log('TIMEOUT after 30 s'); process.exit(3); }, 30000);
