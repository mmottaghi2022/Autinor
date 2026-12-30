'use strict';
/*
 * V5.0 - smoke test of the render PREVIEW in Lcd_node_gui/index.html, without a browser.
 *
 * Why: the page's canvas is the only place the operator can see the proposal before the firmware is
 * changed, so the preview itself has to be verified: it must run in BOTH modes ("v5" = the proposal,
 * "v46" = what the node draws today) and the two must differ exactly where the milestone says they do.
 *
 * How: the first <script> block of index.html is run in a Node `vm` context with a stub DOM and a stub
 * 2D context whose measureText() reports a synthetic PROPORTIONAL face (tabular digits, a wide 'G').
 * The stub records every fillText()/fillRect()/drawImage() call, so the pen positions can be read back.
 *
 *   node work\v48\preview_render_check.js
 *
 * Exit code 0 = every check passed.
 */
const fs = require('fs');
const path = require('path');
const vm = require('vm');

const PAGE = path.join(__dirname, '..', '..', 'Lcd_node_gui', 'index.html');
const html = fs.readFileSync(PAGE, 'utf8');
const m = html.match(/<script>([\s\S]*?)<\/script>/);
if (!m) { console.error('no <script> block in ' + PAGE); process.exit(2); }
const src = m[1];

let pass = 0, fail = 0;
function check(ok, what) {
  if (ok) pass++; else fail++;
  console.log((ok ? '  ok   ' : '  FAIL ') + what);
}

/* ---------------------------------------------------------------- stub DOM ------------------------- */
const log = [];                     /* every draw call: { k: 'text'|'rect'|'image', ... } */
const pxCtl = { fill: null };       /* synthetic pixels for getImageData (the arrow threshold test) */

function fontPx(fontStr) {
  const mm = /(\d+)px/.exec(String(fontStr || ''));
  return mm ? parseInt(mm[1], 10) : 16;
}
/* synthetic face: 0.60 em per glyph, 'G' 0.72, '1'/'i' 0.34, 'F' 0.56 - i.e. PROPORTIONAL */
function advanceOf(ch, px) {
  const k = (ch === 'G') ? 0.72 : (ch === '1' || ch === 'i') ? 0.34 : (ch === 'F') ? 0.56 :
            (ch === ' ') ? 0.28 : 0.60;
  return px * k;
}

function stubCtx(canvas) {
  const c = {
    canvas: canvas,
    font: '', fillStyle: '', strokeStyle: '', textBaseline: '', letterSpacing: '',
    imageSmoothingEnabled: true,
    save() { }, restore() { }, beginPath() { }, arc() { }, fill() { }, stroke() { },
    moveTo() { }, lineTo() { }, clearRect() { }, setTransform() { }, translate() { }, scale() { },
    fillRect(x, y, w, h) { log.push({ k: 'rect', x: x, y: y, w: w, h: h, c: c.fillStyle }); },
    drawImage(img, sx, sy, sw, sh, dx, dy, dw, dh) {
      log.push({ k: 'image', img: img, sx: sx, sy: sy, sw: sw, sh: sh, dx: dx, dy: dy, dw: dw, dh: dh });
    },
    fillText(t, x, y) { log.push({ k: 'text', t: String(t), x: x, y: y, font: c.font }); },
    measureText(t) {
      const px = fontPx(c.font);
      const s = String(t);
      const w = advanceOf(s[0] || ' ', px);
      return {
        width: advanceOf(s, px) * s.length,
        actualBoundingBoxLeft: -0.06 * px,
        actualBoundingBoxRight: w + 0.04 * px,
        actualBoundingBoxAscent: 0.72 * px,
        actualBoundingBoxDescent: 0.20 * px
      };
    },
    getImageData(x, y, w, h) {
      const d = pxCtl.fill ? pxCtl.fill(w, h) : new Uint8ClampedArray(w * h * 4);
      return { data: d, width: w, height: h };
    }
  };
  return c;
}

const els = {};
let seq = 0;
function fakeEl(id) {
  if (els[id]) return els[id];
  const e = {
    id: id || '', value: '', checked: false, textContent: '', innerHTML: '', className: '',
    style: {}, options: [], children: [], width: 854, height: 480, selectedIndex: 0, files: null,
    appendChild(c) { this.children.push(c); return c; },
    addEventListener() { }, removeEventListener() { }, click() { }, focus() { }, blur() { },
    setAttribute() { }, getAttribute() { return null; }, remove() { },
    querySelector() { return fakeEl('__q' + (seq++)); }, querySelectorAll() { return []; },
    getBoundingClientRect() { return { left: 0, top: 0, width: 854, height: 480 }; },
    getContext() { if (!this._ctx) this._ctx = stubCtx(this); return this._ctx; },
    classList: { add() { }, remove() { }, toggle() { }, contains() { return false; } }
  };
  els[id] = e;
  return e;
}

const document = {
  getElementById: function (id) { return fakeEl(id); },
  createElement: function (t) { return fakeEl('__' + t + (seq++)); },
  querySelector: function () { return fakeEl('__q' + (seq++)); },
  querySelectorAll: function () { return []; },
  addEventListener: function () { },
  body: fakeEl('body')
};

const sandbox = {
  document: document,
  console: console,
  window: { addEventListener: function () { }, innerWidth: 1400, innerHeight: 900, location: { href: '' } },
  Image: function () { return { src: '', width: 0, height: 0, complete: false, naturalWidth: 0 }; },
  FileReader: function () { return { readAsDataURL: function () { } }; },
  Blob: function () { },
  URL: { createObjectURL: function () { return ''; }, revokeObjectURL: function () { } },
  localStorage: { getItem: function () { return null; }, setItem: function () { }, removeItem: function () { } },
  fetch: function () { return Promise.reject(new Error('no network in this test')); },
  setTimeout: setTimeout, clearTimeout: clearTimeout, setInterval: setInterval, clearInterval: clearInterval,
  alert: function () { }, prompt: function () { return null; }, confirm: function () { return false; }
};
sandbox.self = sandbox.window;
sandbox.globalThis = sandbox;

const ctxObj = vm.createContext(sandbox);
try {
  vm.runInContext(src, ctxObj, { filename: 'index.html<script>' });
} catch (e) {
  console.error('the page script threw while loading: ' + e.message);
  console.error(e.stack);
  process.exit(2);
}

/* A second script in the SAME context sees the page's top-level let/const, so the probe runs inside the
   page's own scope. */
function page(code) { return vm.runInContext(code, ctxObj, { filename: 'probe' }); }

console.log('V5 render preview - ' + path.basename(PAGE));

/* 1. both modes must draw the built-in presets without throwing */
page("document.getElementById('pmode').value = 'v5'");
log.length = 0;
let okV5 = true, okV46 = true;
try { page('draw()'); } catch (e) { okV5 = false; console.error('  v5 draw() threw: ' + e.message); }
const nV5 = log.length;
page("document.getElementById('pmode').value = 'v46'");
log.length = 0;
try { page('draw()'); } catch (e) { okV46 = false; console.error('  v46 draw() threw: ' + e.message); }
const nV46 = log.length;
check(okV5 && nV5 > 0, 'draw() runs in the V5 proposal mode (' + nV5 + ' draw calls)');
check(okV46 && nV46 > 0, 'draw() runs in the V4.6 mode (' + nV46 + ' draw calls)');

/* 2. the floor element: the run follows the glyph advances in v5, the single cell in v46 */
const fw = page("(function(){" +
  "var e=formats[cur].els.filter(function(x){return x.type==='floor';})[0];" +
  "var sp=fontSpec(e), rr=slotRaster(e), em=rr.em||sp.px;" +
  "document.getElementById('pmode').value='v5'; var a=runWidth5(e,'10');" +
  "document.getElementById('pmode').value='v46'; var b=runWidth(e,2), c=cellAdvance(e);" +
  "return {v5:a, v46:b, cell:c, adv1:glyphAdvance('1',sp.family,sp.bold,em), adv0:glyphAdvance('0',sp.family,sp.bold,em)};})()");
console.log('  floor "10": v46 run = ' + fw.v46 + ' px (2 cells of ' + fw.cell + '), v5 run = ' + fw.v5 +
            ' px (advance 1 = ' + fw.adv1 + ', 0 = ' + fw.adv0 + ')');
check(fw.v5 === fw.adv1 + fw.adv0, 'v5 run width = sum of the glyph advances');
check(fw.v5 < fw.v46, 'the proposal is tighter than two cells for "10"');

/* 3. the pen: v5 steps by the advance; v46 by the cell PLUS the change of the ink centring (that is the
      defect: the drawn origins move by cw + (inkOffset(next) - inkOffset(this))). */
function pens(mode, text) {
  log.length = 0;
  page("(function(){" +
    "var e=formats[cur].els.filter(function(x){return x.type==='floor';})[0];" +
    "document.getElementById('pmode').value='" + mode + "';" +
    "e.x=200;" +
    "var keepTextOf=textOf; textOf=function(){return '" + text + "';};" +
    "var keepState=state; state=function(){return {crep:1,label:'" + text + "',fmt:cur,oos:0,arrow:0,call:false};};" +
    "drawEl(e, state(), false); textOf=keepTextOf; state=keepState;})()");
  return log.filter(function (d) { return d.k === 'text'; });
}
const p5 = pens('v5', '10'), p46 = pens('v46', '10');
check(p5.length === 2 && p46.length === 2, 'one fillText per glyph in both modes (' + p5.length + '/' + p46.length + ')');
if (p5.length === 2 && p46.length === 2) {
  const s5 = Math.round(p5[1].x - p5[0].x), s46 = Math.round(p46[1].x - p46[0].x);
  const dxi = page("(function(){var e=formats[cur].els.filter(function(x){return x.type==='floor';})[0];" +
    "var sp=fontSpec(e), rr=slotRaster(e), em=rr.em||sp.px;" +
    "return {i:inkOffset('1',sp.family,sp.bold,em,rr.cellW), z:inkOffset('0',sp.family,sp.bold,em,rr.cellW)};})()");
  console.log('  pen step for "10": v5 = ' + s5 + ' px, v46 = ' + s46 + ' px (cell ' + fw.cell +
              ' + inkOffset 0->1 = ' + Math.round(dxi.z - dxi.i) + ')');
  check(s5 === Math.round(fw.adv1), 'v5 steps by the advance of the first glyph');
  check(s46 === Math.round(fw.cell + dxi.z - dxi.i), 'v46 steps by the cell + the change of the ink centring');
  check(s5 < s46, 'the proposal packs the digits closer');
}

/* 4. arrow mask (V5.1): the V5 mask is the picture's INK FITTED INTO THE ARROW BOX keeping its aspect (one
      mask pixel = one panel pixel); the V4.6 mask is still the whole raster rectangle that the node
      stretches. The picture here is a 500x500 png whose ink is the middle 50 % of the frame - a square
      arrow - and the arrow box is 80x40 (NOT square): the mask must stay square. */
function centreBlock(w, h) {                 /* the middle 50 % of any raster: a square arrow */
  const d = new Uint8ClampedArray(w * h * 4);
  for (let y = Math.floor(h / 4); y < Math.ceil(h * 3 / 4); y++)
    for (let x = Math.floor(w / 4); x < Math.ceil(w * 3 / 4); x++) {
      const i = (y * w + x) * 4; d[i] = 255; d[i + 1] = 255; d[i + 2] = 255; d[i + 3] = 255;
    }
  return d;
}
pxCtl.fill = centreBlock;
const mk = page("(function(){" +
  "var img=new Image(); img.naturalWidth=500; img.naturalHeight=500; img.width=500; img.height=500;" +
  "arrowImages[0]=img; arrowMaskPx=0;" +
  "var keep=formats.map(function(f){return f?f.els.map(function(e){return {w:e.w,h:e.h};}):[];});" +
  "formats.forEach(function(f){ if(f&&f.els) f.els.forEach(function(e){ if(e.type==='arrow'){ e.w=80; e.h=40; } }); });" +
  "document.getElementById('pmode').value='v5'; var a=arrowMaskCanvas(0,'#fff');" +
  "document.getElementById('pmode').value='v46'; var b=arrowMaskCanvas(0,'#fff');" +
  "formats.forEach(function(f,n){ if(f&&f.els) f.els.forEach(function(e,k){ var o=keep[n][k]; if(o){ e.w=o.w; e.h=o.h; } }); });" +
  "arrowMaskPx=0;" +
  "return {w5:a?a.width:0,h5:a?a.height:0,w46:b?b.width:0,h46:b?b.height:0,box:arrowSize()};})()");
console.log('  arrow mask canvas: v46 ' + mk.w46 + 'x' + mk.h46 + ' px (stretched into 80x40), v5 ' + mk.w5 + 'x' +
            mk.h5 + ' px (fitted into 80x40 keeping the aspect)');
check(mk.w5 === mk.h5 && mk.w5 > 0, 'v5 keeps the picture aspect: a square arrow in an 80x40 box stays square (' +
      mk.w5 + 'x' + mk.h5 + ')');
check(mk.w5 === 64, 'v5 fits the ink into the box at 1:1: a 50 % ink block of a 500 px picture in a 64 px box ' +
      'is 64 px (' + mk.w5 + ')');
check(mk.w46 === 80 && mk.h46 === 64, 'v46 keeps the whole mask raster rectangle (' + mk.w46 + 'x' +
      mk.h46 + ') - the frame on the glass');
pxCtl.fill = null;

/* 5. the TEST FLOOR box: the typed string reaches the floor label, the CREP map is untouched, and the
      hint reports the two run widths / any glyph the slot does not carry */
const tf = page("(function(){" +
  "var before=MAP.map(function(m){return m.label;}).join('|');" +
  "document.getElementById('ptest').value='10';" +
  "var st=state();" +
  "var e=formats[cur].els.filter(function(x){return x.type==='floor';})[0];" +
  "var shown=textOf(e, st);" +
  "draw(); var hint=document.getElementById('ptestinfo').textContent;" +
  "document.getElementById('ptest').value='';" +
  "var after=MAP.map(function(m){return m.label;}).join('|');" +
  "return {shown:shown, hint:hint, same:(before===after), off:state().label};})()");
check(tf.shown === '10', 'the test string becomes the floor text (' + JSON.stringify(tf.shown) + ')');
check(tf.same, 'the CREP map is untouched by the test string');
check(/V5 \d+ px, V4\.6 \d+ px/.test(tf.hint), 'the hint reports the run width in both modes: ' + JSON.stringify(tf.hint));
check(tf.off !== '10', 'an empty test box goes back to the CREP label (' + JSON.stringify(tf.off) + ')');

const miss = page("(function(){document.getElementById('ptest').value='Z';" +
  "draw(); var h=document.getElementById('ptestinfo').textContent;" +
  "document.getElementById('ptest').value=''; draw(); return h;})()");
check(/not in the slot: Z/.test(miss), 'a character the slot does not carry is named: ' + JSON.stringify(miss));

/* 6. V5.0 removed the floor's centre anchor: x is the left edge, so it can be dragged to the panel edge,
      and the pack must write align = 0 (the node draws a box-less text from x when align == 0) */
const ed = page("(function(){" +
  "var e=formats[cur].els.filter(function(x){return x.type==='floor';})[0];" +
  "document.getElementById('ptest').value='1';" +
  "document.getElementById('pmode').value='v5'; var a=edgeInfo(e);" +
  "document.getElementById('pmode').value='v46'; var b=edgeInfo(e);" +
  "e.x=0; fitCurrent(e); var xmin=e.x, w=e.w;" +
  "var els=formats[cur].els, i=-1; for(var k=0;k<els.length;k++) if(els[k].type==='floor'){i=k;break;}" +
  "var o=layoutObject(cur, fontTable()); var align=o[7+i*18+10];" +
  "var f=slotRaster(e); var null_anchor=centreAnchor(e);" +
  "document.getElementById('ptest').value=''; draw();" +
  "return {v5:a, v46:b, xmin:xmin, w:w, align:align, anchored:null_anchor};})()");
check(ed.anchored === false, 'the floor is no longer centre-anchored');
check(ed.xmin === 0, 'the floor can be dragged to the panel edge (x = ' + ed.xmin + ', box ' + ed.w + ')');
check(ed.align === 0, 'the pack writes align = 0 for the floor (left edge of the run): ' + ed.align);
check(/edge stop 0 px left/.test(ed.v5), 'the edge readout: ' + JSON.stringify(ed.v5));
check(ed.v5 !== ed.v46, 'the two modes still differ on the right-hand stop: ' + JSON.stringify(ed.v46));

/* 7. V5.0 colour picker: the Windows dialog's RGB is snapped to the node palette (app.c PAL_Color) */
const col = page("(function(){return {amber: nearestPal('#ffb000'), white: nearestPal('#f8f8f8')," +
  " blue: nearestPal('#1e90ff'), black: nearestPal('#101010'), red: nearestPal('#d03030')};})()");
check(col.amber === 2, 'an exact palette colour is left alone (#ffb000 -> amber, index ' + col.amber + ')');
check(col.white === 1, '#f8f8f8 snaps to white (index ' + col.white + ')');
check(col.blue === 5, '#1e90ff (dodger blue) snaps to the node blue (index ' + col.blue + ')');
check(col.black === 0, '#101010 snaps to black (index ' + col.black + ')');
check(col.red === 4, '#d03030 snaps to red (index ' + col.red + ')');

/* 8. V5.0 full colour: a colour that is not a palette entry switches the layout record to LYT3 (+6 bytes) */
const lyt = page("(function(){" +
  "var e=formats[cur].els.filter(function(x){return x.type==='floor';})[0];" +
  "var a=layoutObject(cur, fontTable());" +                         /* palette colours only -> LYT2 */
  "e.fgHex='#1e90ff'; e.fg=nearestPal('#1e90ff'); var b=layoutObject(cur, fontTable());" +   /* picked colour -> LYT3 */
  "var out={a:String.fromCharCode(a[0],a[1],a[2],a[3]), b:String.fromCharCode(b[0],b[1],b[2],b[3])," +
  "  la:a.length, lb:b.length, n:b[6]};" +
  "var i0=formats[cur].els.indexOf(e), rec=7+i0*24;" +
  "out.fg=[b[rec+18],b[rec+19],b[rec+20]]; out.bg=[b[rec+21],b[rec+22],b[rec+23]]; out.idx=b[rec+12];" +
  "delete e.fgHex;" +
  "return out;})()");
check(lyt.a === 'LYT2', 'an all-palette design still ships LYT2 (a V4.6 node reads it): ' + lyt.a);
check(lyt.b === 'LYT3', 'a picked element colour switches that design to LYT3: ' + lyt.b);
check(lyt.fg[0] === 0x1e && lyt.fg[1] === 0x90 && lyt.fg[2] === 0xff,
      'the record carries the RGB that was picked: ' + lyt.fg.join(','));
check(lyt.lb === lyt.la + 6 * lyt.n, 'LYT3 adds exactly 6 bytes per element (' + lyt.la + ' -> ' + lyt.lb +
      ', ' + lyt.n + ' elements)');
check(lyt.idx === 5, 'the palette byte of the record still names the nearest entry (blue = 5): ' + lyt.idx);

/* 9. V5.0: the floor slot always carries 0-9 G F P B L - ; any other character comes from a MAP label */
const fc = page("(function(){" +
  "var keep=MAP.slice(); MAP=[{crep:1,label:'Z9',fmt:0}];" +
  "var tbl=fontTable();" +
  "var e=formats[cur].els.filter(function(x){return x.type==='floor';})[0];" +
  "var codes=charset(e._slot, tbl).map(function(c){return String.fromCharCode(c);}).join('');" +
  "MAP=keep; return codes;})()");
const want = '0123456789GFPBL-'.split('');
check(want.every(function (c) { return fc.indexOf(c) >= 0; }),
      'the floor slot always carries 0-9 G F P B L - : "' + fc + '"');
check(fc.indexOf('Z') >= 0, 'a MAP label still adds its own glyphs (Z from "Z9"): "' + fc + '"');
check(/^[\x20-\x7e]*$/.test(fc) && fc.indexOf(' ') >= 0, 'the slot still carries the space (menu/strings)');

/* 10. V5.0 arrow threshold: an OPAQUE arrow picture must survive; a light OPAQUE background must not be ink.
       Regression: an earlier rule also required alpha < 250 for ink, which threw away every fully opaque PNG
       (the operator's D:\arrow up.png is one) - the mask came out empty and the arrow vanished. */
function cntBits(rows, W, H) {
  let n = 0;
  for (let y = 0; y < H; y++) for (let x = 0; x < W; x++)
    if ((rows[y][x >> 3] >> (7 - (x & 7))) & 1) n++;
  return n;
}
function bitAt(rows, x, y) { return (rows[y][x >> 3] >> (7 - (x & 7))) & 1; }

pxCtl.fill = function (w, h) {              /* A: transparent background, opaque white 2x2 block at (1,1) */
  const d = new Uint8ClampedArray(w * h * 4);
  for (let y = 1; y <= 2; y++) for (let x = 1; x <= 2; x++) {
    const i = (y * w + x) * 4; d[i] = 255; d[i + 1] = 255; d[i + 2] = 255; d[i + 3] = 255;
  }
  return d;
};
const mA = page('arrowBitmapFromImage(null, 8, 8, 2)');
check(cntBits(mA, 8, 8) === 4 && bitAt(mA, 1, 1) === 1,
      'V5 threshold: an opaque arrow on a transparent background is ink (' + cntBits(mA, 8, 8) + ' px)');

pxCtl.fill = function (w, h) {              /* B: all-opaque white picture with a dark 2x2 arrow at (3,3) */
  const d = new Uint8ClampedArray(w * h * 4);
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    const i = (y * w + x) * 4;
    const dark = x >= 3 && x <= 4 && y >= 3 && y <= 4;
    d[i] = d[i + 1] = d[i + 2] = dark ? 0 : 255; d[i + 3] = 255;
  }
  return d;
};
const mB = page('arrowBitmapFromImage(null, 8, 8, 2)');
check(cntBits(mB, 8, 8) === 4 && bitAt(mB, 3, 3) === 1 && bitAt(mB, 0, 0) === 0,
      'V5 threshold: a dark arrow on an opaque white picture is the ink, the background is cleared (' +
      cntBits(mB, 8, 8) + ' px)');
const mD = page('arrowBitmapFromImage(null, 8, 8, 1)');
check(cntBits(mD, 8, 8) === 60, 'V4.6 threshold: the same white picture lights everything but the arrow (' +
      cntBits(mD, 8, 8) + ' px) - the frame the V5 rule removes');

pxCtl.fill = function (w, h) {              /* C: opaque black picture, white 2x2 arrow */
  const d = new Uint8ClampedArray(w * h * 4);
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    const i = (y * w + x) * 4;
    const on = x >= 2 && x <= 3 && y >= 5 && y <= 6;
    d[i] = d[i + 1] = d[i + 2] = on ? 255 : 0; d[i + 3] = 255;
  }
  return d;
};
const mC = page('arrowBitmapFromImage(null, 8, 8, 2)');
check(cntBits(mC, 8, 8) === 4 && bitAt(mC, 2, 5) === 1,
      'V5 threshold: a white arrow on an opaque black picture stays as it is (' + cntBits(mC, 8, 8) + ' px)');
pxCtl.fill = function (w, h) {              /* E: fat opaque arrow on a transparent canvas (no inversion) */
  const d = new Uint8ClampedArray(w * h * 4);
  for (let y = 1; y < h - 1; y++) for (let x = 1; x < w - 1; x++) {
    const i = (y * w + x) * 4; d[i] = 240; d[i + 1] = 240; d[i + 2] = 240; d[i + 3] = 255;
  }
  return d;
};
const mE = page('arrowBitmapFromImage(null, 8, 8, 2)');
check(cntBits(mE, 8, 8) === 36, 'V5 threshold: a fat arrow on a transparent canvas keeps all its ink (' +
      cntBits(mE, 8, 8) + ' px)');
pxCtl.fill = null;

/* 11. "I uploaded the arrow and it still shows the default arrows". The canvas draws the picture of the set
       the arrow SELECTOR asks for (0 stop -> the canvas shows BOTH so the element stays visible, 1 up,
       2 down, 3 both) - the node's own rule (layout.c:525-527: arrows 0 = nothing, 1 up, 2 down, 3 both).
       So a picture uploaded for "up" is on screen only while the selector says up. The designer now names
       the set on screen, paints a 72x72 picture of every mask in the panel and gives each row a `show`
       button that moves the selector. */
pxCtl.fill = centreBlock;               /* a 500 px png whose ink is the middle 50 %: a square arrow */
page("(function(){" +
  "arrowMaskPx = 0;" +
  "var fi = -1, ei = -1;" +
  "formats.forEach(function (f, n) { if (f && f.els) f.els.forEach(function (x, k) {" +
  "  if (x.type === 'arrow' && fi < 0) { fi = n; ei = k; } }); });" +
  "cur = fi; sel = ei;" +
  "var img = new Image(); img.naturalWidth = 500; img.naturalHeight = 500; img.width = 500; img.height = 500;" +
  "arrowImages[0] = img;" +
  "document.getElementById('pmode').value = 'v5'; document.getElementById('pa').value = '1';})()");
log.length = 0;
page('draw()');
const upImgs = log.filter(function (d) { return d.k === 'image'; });
const srcRef = page('arrowImages[0]');          /* the source picture: its own rasterisation passes are not it */
const drawn = upImgs.filter(function (d) { return d.img !== srcRef; });
const boxEl = page("(function(){var e=formats[cur].els[sel];return {w:e.w,h:e.h};})()");
console.log('  arrow drawn into the ' + boxEl.w + 'x' + boxEl.h + ' box: ' +
            (drawn[0] ? drawn[0].dw + 'x' + drawn[0].dh : 'nothing') + ' (mask ' +
            (drawn[0] && drawn[0].img ? drawn[0].img.width + 'x' + drawn[0].img.height : '-') + ')');
check(drawn.length >= 1 && drawn[0].dw === drawn[0].dh &&
      drawn[0].dw === Math.min(boxEl.w, boxEl.h),
      'selector = up: the canvas FITS the square mask into the box, centred, no stretch (drawn ' +
      (drawn[0] ? drawn[0].dw + 'x' + drawn[0].dh : 'nothing') + ' in ' + boxEl.w + 'x' + boxEl.h + ')');
page("document.getElementById('pa').value = '0'");
log.length = 0;
page('draw()');
const stopImgs = log.filter(function (d) { return d.k === 'image'; }).length;
const stopTxt = log.filter(function (d) { return d.k === 'text'; }).map(function (d) { return d.t; }).join('');
check(stopImgs === 0 && stopTxt.indexOf('\u25B2\u25BC') >= 0,
      'selector = stop: the canvas shows the built-in BOTH glyphs, not the "up" picture - the trap the ' +
      'panel now explains: ' + JSON.stringify(stopTxt));

const panelUp = page("(function(){document.getElementById('pa').value='1'; return arrowPanel();})()");
check(/shows the <b>up<\/b> picture/.test(panelUp), 'the arrow panel names the set the canvas shows (up)');
check(/parrowthumb0/.test(panelUp) && /showArrowSet\(0\)/.test(panelUp) &&
      /picture stored &rarr; (\d+) x \1 px mask/.test(panelUp),
      'each arrow row carries a thumbnail canvas, a `show` button and the drawn (square) mask size');
const panelStop = page("(function(){document.getElementById('pa').value='0'; return arrowPanel();})()");
check(/shows the <b>both<\/b> picture/.test(panelStop) && /arrow selector says stop/.test(panelStop),
      'at stop the panel says it is showing BOTH and that the node draws no arrow there');
const shownSet = page("(function(){showArrowSet(0); return document.getElementById('pa').value;})()");
check(shownSet === '1', 'the `show` button moves the selector to that set (' + shownSet + ')');

pxCtl.fill = function (w, h) { return new Uint8ClampedArray(w * h * 4); };   /* a picture with no ink at all */
page("arrowImages[1] = new Image()");
const panelEmpty = page("arrowPanel()");
check(/NO ink/.test(panelEmpty), 'a picture whose threshold finds no ink is called out in the panel');
pxCtl.fill = null;

/* 12. V5.2: "the quality is low" + "the w/h boxes do not work". The mask must follow the arrow BOX (up to the
       node's own 512 px limit), the canvas must draw it 1:1, and the box must resize: plus the aspect lock. */
function centreBand(w, h) {                 /* middle 50 % wide, 25 % tall -> aspect ratio 2:1 */
  const d = new Uint8ClampedArray(w * h * 4);
  for (let y = Math.floor(h * 3 / 8); y < Math.ceil(h * 5 / 8); y++)
    for (let x = Math.floor(w / 4); x < Math.ceil(w * 3 / 4); x++) {
      const i = (y * w + x) * 4; d[i] = 255; d[i + 1] = 255; d[i + 2] = 255; d[i + 3] = 255;
    }
  return d;
}
pxCtl.fill = centreBlock;
const big = page("(function(){" +
  "var fi=-1, ei=-1; formats.forEach(function(f,n){ if(f&&f.els) f.els.forEach(function(x,k){ if(x.type==='arrow'&&fi<0){fi=n;ei=k;} }); });" +
  "cur=fi; sel=ei; arrowMaskPx=0;" +
  "formats.forEach(function(f){ if(f&&f.els) f.els.forEach(function(e){ if(e.type==='arrow'){ e.w=400; e.h=400; } }); });" +
  "var img=new Image(); img.naturalWidth=500; img.naturalHeight=500; img.width=500; img.height=500; arrowImages[0]=img;" +
  "document.getElementById('pmode').value='v5'; document.getElementById('pa').value='1';" +
  "var m=arrowMaskV5(img), sz=arrowSize(); return {mw:m?m.w:0, mh:m?m.h:0, szw:sz.w, szh:sz.h};})()");
console.log('  a 400x400 arrow box: arrowSize ' + big.szw + 'x' + big.szh + ', mask ' + big.mw + 'x' + big.mh + ' px');
check(big.mw === 400 && big.mh === 400 && big.szw === 400,
      'a 400x400 arrow box gets a 400x400 mask - 1:1, no longer capped at 256 and upscaled');
log.length = 0;
page('draw()');
const bigDraw = log.filter(function (d) { return d.k === 'image' && d.dw === 400 && d.dh === 400; }).length;
check(bigDraw >= 1, 'the canvas draws it 400x400 (one mask pixel = one panel pixel)');
const capMask = page("(function(){ arrowMaskPx=1024; var s=arrowSize(); arrowMaskPx=0; return s; })()");
check(capMask.w === 512 && capMask.h === 512, 'the mask budget is capped at 512 px, the node\u2019s own limit (' +
      capMask.w + ')');

pxCtl.fill = centreBand;                   /* a 2:1 arrow - a NEW Image object, the ink box is cached per image */
page("(function(){ var img=new Image(); img.naturalWidth=500; img.naturalHeight=500; img.width=500; img.height=500;" +
     "arrowImages[0]=img; })()");
page("drawProps()");
page("(function(){ var e=formats[cur].els[sel]; e.arLock=true; e.w=200; e.h=200; })()");
page("(function(){ var n=document.getElementById('pw'); n.value='300'; n.oninput.call(n); })()");
const lk = page("(function(){ var e=formats[cur].els[sel]; return {w:e.w, h:e.h, a:arrowInkAspect()}; })()");
check(Math.abs(lk.a - 2) < 0.05 && lk.w === 300 && Math.abs(lk.h - 150) <= 2,
      'the aspect lock turns w=300 into h~150 for a 2:1 picture (' + lk.w + 'x' + lk.h + ', aspect ' +
      lk.a.toFixed(3) + ')');
page("(function(){ var n=document.getElementById('ph'); n.value='100'; n.oninput.call(n); })()");
const lk2 = page("(function(){ var e=formats[cur].els[sel]; return {w:e.w, h:e.h}; })()");
check(lk2.h === 100 && Math.abs(lk2.w - 200) <= 2, 'and h=100 back into w~200 (' + lk2.w + 'x' + lk2.h + ')');
const fit = page("(function(){ var e=formats[cur].els[sel]; e.arLock=false; e.w=260; e.h=260; fitArrowBox();" +
                 "return {w:e.w, h:e.h, lock:e.arLock}; })()");
check(fit.w === 250 && Math.abs(fit.h - 126) <= 2 && fit.lock === true,
      'the `box = picture` button gives the element the picture\u2019s own size and turns the lock on (' +
      fit.w + 'x' + fit.h + ')');
/* V5.3: an upload OPENS the arrow at the picture's own size - the element box is set to the picture's ink
       size instead of staying on the 90x110 preset, so the arrow arrives at full resolution. */
const nat = page("(function(){" +
  "formats.forEach(function(f){ if(f&&f.els) f.els.forEach(function(x){ if(x.type==='arrow'){ x.w=90; x.h=110; } }); });" +
  "var e=formats[cur].els[sel]; e.w=90; e.h=110; e.arLock=false;" +
  "var img=new Image(); img.naturalWidth=500; img.naturalHeight=500; img.width=500; img.height=500; arrowImages[0]=img;" +
  "var ok=applyArrowNaturalSize();" +
  "var m=arrowMaskV5(img), sz=arrowSize();" +
  "return {ok:ok, w:e.w, h:e.h, lock:e.arLock, mw:m?m.w:0, mh:m?m.h:0, szw:sz.w, szh:sz.h};})()");
console.log('  a 500 px picture with a 250x126 ink: box ' + nat.w + 'x' + nat.h + ', mask ' + nat.mw + 'x' + nat.mh +
            ' px (arrowSize ' + nat.szw + 'x' + nat.szh + ')');
check(nat.ok === true && nat.w === 250 && Math.abs(nat.h - 126) <= 2 && nat.lock === true,
      'the upload sets the element box to the picture\u2019s own size and locks w/h (' + nat.w + 'x' + nat.h + ')');
check(nat.mw === nat.w && nat.mh === nat.h,
      'the mask is then the full picture resolution, one mask pixel = one panel pixel (' + nat.mw + 'x' + nat.mh + ')');
log.length = 0;
page('draw()');
const natDraw = log.filter(function (d) { return d.k === 'image' && d.dw === nat.w && d.dh === nat.h; }).length;
check(natDraw >= 1, 'and the canvas draws it at that size (' + nat.w + 'x' + nat.h + ')');

const panelAsp = page("(function(){ return arrowPanel(); })()");
check(/id="parlock"/.test(panelAsp) && /box = picture/.test(panelAsp) && /picture aspect 1\.9/.test(panelAsp),
      'the arrow panel carries the lock tick box, the box = picture button and the picture aspect');
check(/picture 250 x 12\d px/.test(panelAsp), 'the arrow panel names the picture\u2019s own pixel size');
check(/id="pmask"[^>]*value=""/.test(panelAsp),
      'the mask field is AUTO (empty) by default, so a stray number cannot shrink the raster');
pxCtl.fill = null;

console.log('');
console.log(pass + ' passed, ' + fail + ' failed');
process.exit(fail ? 1 : 0);
