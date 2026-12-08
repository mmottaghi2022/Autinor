/*
 *  uid-core.js -- V3.6: this file is now a POINTER.
 *
 *  The implementation moved to `landing_node_LCD/tools/uid-core.js` when A1 integrated it into
 *  `tools/lcd-can-ident.js`, so there is exactly ONE copy of the logic: the production tool requires it
 *  directly, and this development area keeps the same `require('./uid-core.js')` path working for the
 *  offline suite (`uid-core.test.js`, 54 assertions) and for the V3.6 documents.
 *
 *  Do not add code here. Edit `tools/uid-core.js`.
 */
'use strict';

module.exports = require('../../../tools/uid-core.js');
