/* mocktest.js -- does the mock node answer at all? In-process, async, no child process. */
'use strict';
const net = require('net');
const mock = require('./mock-node.js');

mock.start(0, (server, st, port) => {
  console.log('mock listening on ' + port);
  const c = new net.Socket();
  c.setNoDelay(true);
  let rx = '';
  c.on('data', d => { rx += d.toString('latin1'); });
  c.connect(port, '127.0.0.1', () => {
    const step = (line, ms) => new Promise(r => { c.write(line + '\r'); setTimeout(r, ms); });
    (async () => {
      await step('C', 120); await step('S6', 120); await step('O', 120);
      await step('t2A080100000000000000', 400);           // PING
      console.log('after PING   : ' + JSON.stringify(rx));
      await step('t2A080B92B94754011027', 400);           // TARGET tag
      console.log('after TARGET : ' + JSON.stringify(rx));
      await step('t2A080C92B9475431' + '3801', 150);      // UID_LO
      await step('t2A080D35014132343301', 600);           // UID_HI
      console.log('after UID    : ' + JSON.stringify(rx));
      c.end();
      server.close();
      console.log('objects=' + st.objects.length + ' applied=' + st.applied + ' open=' + st.open);
      process.exit(0);
    })();
  });
  c.on('error', e => { console.log('client error: ' + e.message); process.exit(1); });
});
setTimeout(() => { console.log('TIMEOUT - nothing answered'); process.exit(2); }, 6000);
