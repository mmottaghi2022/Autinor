//
//  gui-font-test.js -- headless check of Lcd_node_gui/index.html's font model.
//
//  The page is a single HTML file with one inline <script>; there is no test runner in this project and no
//  jsdom, so this harness stubs just enough of the DOM (elements, a 2-D canvas context, Image, setTimeout)
//  to evaluate that script in Node and call the font functions directly.
//
//      node landing_node_LCD\tools\gui-font-test.js [project.json]
//
//  It answers the three questions that matter for the per-element-font change:
//    1. does one element's font ever change another element's font?      (fontTable must not mutate fonts)
//    2. does an element keep the height it asked for?                    (no 300 -> 128 shrinking)
//    3. does the pack actually carry a separate FNT1 per distinct font?  (slot per element in LYT1)
//
'use strict';
const fs = require('fs');
const path = require('path');

const here = __dirname;
const page = path.resolve(here, '..', 'Lcd_node_gui', 'index.html');
const projFile = process.argv[2] ||
  path.resolve(here, '..', '..', 'packs', 'lcd-node-project.json');

// ---------------------------------------------------------------- DOM stubs ---
const ctxStub = {
  font: '', fillStyle: '', strokeStyle: '', textBaseline: '', lineWidth: 1,
  fillRect() {}, clearRect() {}, strokeRect() {}, fillText() {}, beginPath() {},
  moveTo() {}, lineTo() {}, stroke() {}, arc() {}, fill() {}, save() {}, restore() {},
  drawImage() {}, translate() {}, scale() {},
  measureText(t) {
    const m = String(this.font).match(/(\d+)px/);
    const px = m ? parseInt(m[1], 10) : 16;
    return { width: String(t).length * px * 0.6, actualBoundingBoxAscent: px * 0.78,
             actualBoundingBoxDescent: px * 0.22 };
  },
  getImageData(x, y, w, h) {
    const d = new Uint8ClampedArray(w * h * 4);
    /* There is no text rasteriser in Node, so every glyph would come out empty and the rendered PNG
       would be blank. Paint an "H" into each cell instead: the shapes are placeholders, but the cell
       WIDTH and HEIGHT and the position are real, which is what the render is used for here. */
    const bar = Math.max(1, Math.round(w * 0.18));
    for (let j = 0; j < h; j++) {
      for (let i = 0; i < w; i++) {
        const on = (i < bar) || (i >= w - bar) || (j > h * 0.45 && j < h * 0.55);
        if (on) d[(j * w + i) * 4 + 3] = 255;
      }
    }
    return { data: d, width: w, height: h };
  }
};

class FakeEl {
  constructor(tag) {
    this.tagName = tag; this.children = []; this.style = {}; this.dataset = {};
    this.value = ''; this.checked = false; this.width = 0; this.height = 0;
    this.options = { length: 0 }; this.selectedIndex = 0;
    this.classList = { add() {}, remove() {} };
    this._html = ''; this._text = '';
  }
  get innerHTML() { return this._html; }
  set innerHTML(v) { this._html = String(v); this.children = []; }
  get textContent() { return this._text; }
  set textContent(v) { this._text = String(v); }
  appendChild(c) { this.children.push(c); return c; }
  addEventListener() {}
  removeEventListener() {}
  getBoundingClientRect() { return { left: 0, top: 0, width: 854, height: 480 }; }
  getContext() { return ctxStub; }
  click() {}
  set src(v) { this._src = v; }
  get src() { return this._src; }
}

const byId = {};
const documentStub = {
  getElementById(id) { if (!byId[id]) byId[id] = new FakeEl('div'); return byId[id]; },
  createElement(tag) { return new FakeEl(tag); },
  addEventListener() {}
};
byId.pcrep = new FakeEl('select'); byId.pcrep.value = '37';
byId.pa = new FakeEl('select'); byId.pa.value = '0';
byId.fmt = new FakeEl('select'); byId.fmt.value = '0';

const windowStub = { addEventListener() {}, prompt() { return '5'; } };
class ImageStub {
  constructor() { this.complete = true; this.naturalWidth = 1; this.naturalHeight = 1; }
  addEventListener() {}                    /* buildPack() waits on 'load' only when a picture is decoding */
}
class FileReaderStub { readAsText() {} }

// ------------------------------------------------------------- the page's JS ---
const html = fs.readFileSync(page, 'utf8');
const a = html.indexOf('<script>') + '<script>'.length;
// V5.0: the FIRST </script> after it - the page carries a second <script> block (the V4.6 update section),
// and slicing to the last one put HTML between the two blocks into `new Function(...)`.
const b = html.indexOf('</script>', a);
if (a < 8 || b < a) { console.error('could not find the inline <script> in ' + page); process.exit(2); }
const src = html.slice(a, b);

const api = new Function('document', 'window', 'Image', 'FileReader', 'setTimeout', src + `
return {
  FONT_SLOTS, FONT_PX_MAX, FONT_CELL_H_MAX, SYS_FONT,
  fontTable, rasterFor, fontSpec, charset, fontObject, layoutObject, checkDesigns,
  migrateProject, project, presets, buildPack,
  drawProps, draw, setSystemFonts, familyName, FONT_BASE,
  getFontFamilies: function () { return FONTLIST.slice(); },
  setSel: function (n) { sel = n; },
  getFormats: function () { return formats; },
  setFormats: function (f) { formats = f; },
  getMAP: function () { return MAP; },
  setMAP: function (m) { MAP = m; },
  getPack: function () { return pack; }
};`)(documentStub, windowStub, ImageStub, FileReaderStub, function (fn) { fn(); });

// ------------------------------------------------------------------- helpers ---
let fails = 0;
function check(ok, what, detail) {
  console.log((ok ? '  ok   ' : '  FAIL ') + what + (detail ? '   ' + detail : ''));
  if (!ok) fails++;
}
function snapshotFonts(formats) {
  const snap = [];
  formats.forEach(function (f, i) {
    if (!f || !f.els) return;
    f.els.forEach(function (e, k) { snap.push(i + '.' + k + ':' + e.fontFamily + '|' + e.fontBold + '|' + e.fontPx); });
  });
  return snap.join(' ');
}
function shortFam(fam) { return String(fam).split(',')[0].replace(/"/g, ''); }

console.log('== page: ' + page);
console.log('   FONT_SLOTS ' + api.FONT_SLOTS + ', max height ' + api.FONT_PX_MAX + ' px, cell max ' + api.FONT_CELL_H_MAX);

// ------------------------------------------------------- baseline: presets ----
console.log('\n== 1. the built-in presets, as the page starts ==');
let tbl = api.fontTable();
tbl.forEach(function (f) {
  console.log('   slot ' + f.slot + ': ' + (f.bold ? 'bold ' : '') + shortFam(f.family) + ' ' + f.px +
              ' px -> raster ' + f.cellW + 'x' + f.cellH + ' x' + f.scale + ' = ' + (f.cellH * f.scale) +
              ' px on the glass, ' + f.els.length + ' element(s)');
});
check(tbl.length <= api.FONT_SLOTS - 1, 'presets fit the node\'s ' + (api.FONT_SLOTS - 1) + ' element fonts',
      'using ' + tbl.length);
const badPresets = api.checkDesigns(tbl);
check(badPresets.length === 0, 'presets pass the firmware limits', badPresets.join('; '));

// ------------------------------------------------ the operator's real project ---
console.log('\n== 2. ' + path.basename(projFile) + ' (legacy v2 project) ==');
const p = JSON.parse(fs.readFileSync(projFile, 'utf8'));
const info = api.migrateProject(p);
api.setFormats(p.formats);
if (p.map) api.setMAP(p.map);
console.log('   migrated ' + info.migrated + ' element font(s)' +
            (info.dropped.length ? ', heights capped: ' + info.dropped.join(', ') : ''));

const before = snapshotFonts(api.getFormats());
tbl = api.fontTable();
const after = snapshotFonts(api.getFormats());
check(before === after, 'fontTable() does not change any element\'s font or height');
api.checkDesigns(tbl);                       // also stamps _slot
check(snapshotFonts(api.getFormats()) === before, 'checkDesigns() does not change any element either');

tbl.forEach(function (f) {
  console.log('   slot ' + f.slot + ': ' + (f.bold ? 'bold ' : '') + shortFam(f.family) +
              ' ' + f.px + ' px -> raster ' + f.cellW + 'x' + f.cellH + ' x' + f.scale +
              ' = ' + (f.cellH * f.scale) + ' px, ' + f.els.length + ' element(s)');
});

const floorEl = p.formats[0].els.filter(function (e) { return e.type === 'floor'; })[0];
check(!!floorEl && floorEl.fontPx >= 250,
      'the 300 px floor of design 0 keeps its height (no longer cut to a 128 px raster)',
      floorEl ? floorEl.fontPx + ' px' : 'no floor element');
const floorFont = tbl.filter(function (f) { return f.slot === floorEl._slot; })[0];
check(!!floorFont && floorFont.cellH * floorFont.scale >= 250,
      'that floor is drawn at its own size on the node, not 128 px',
      floorFont ? floorFont.cellH * floorFont.scale + ' px' : 'no font');
const footerEl = p.formats[0].els.filter(function (e) { return e.type === 'text'; })[0];
check(!!footerEl && footerEl._slot !== floorEl._slot,
      'the footer text is NOT in the floor\'s font slot',
      footerEl ? 'floor slot ' + floorEl._slot + ', footer slot ' + footerEl._slot : '');

// --------------------------------------------- complaint 1: one element only ---
console.log('\n== 3. changing ONE element\'s font must change only that element ==');
const f0 = p.formats[0].els;
const target = f0.filter(function (e) { return e.type === 'text'; })[0];
function others() {
  return f0.filter(function (e) { return e !== target; })
           .map(function (e) { return e.fontFamily + '|' + e.fontBold + '|' + e.fontPx; }).join(' ');
}
const othersBefore = others();
const keepFam = target.fontFamily, keepPx = target.fontPx;
target.fontFamily = 'Georgia,serif';
target.fontPx = 64;
tbl = api.fontTable();
check(othersBefore === others(), 'the other elements kept their own font');
console.log('   after the edit there are ' + tbl.length + ' element fonts:');
tbl.forEach(function (f) {
  console.log('     slot ' + f.slot + ': ' + (f.bold ? 'bold ' : '') + shortFam(f.family) +
              ' ' + f.px + ' px, ' + f.els.length + ' element(s)');
});
// put it back: the pack built below must be the operator's own design, not this test edit
target.fontFamily = keepFam;
target.fontPx = keepPx;
tbl = api.fontTable();
check(api.checkDesigns().length === 0, 'the project is still valid after the round trip');

// ------------------------------------------------ the pack that is uploaded ---
console.log('\n== 4. the pack: one FNT1 per font, slot per element in LYT1 ==');
api.buildPack();
const pack = api.getPack();
check(!!pack, 'a pack was built', pack ? pack.length + ' B' : 'null');
const outPath = process.argv[3];
if (pack && outPath) {
  fs.writeFileSync(outPath, Buffer.from(pack.buffer, pack.byteOffset, pack.byteLength));
  console.log('   pack written to ' + outPath);
}
if (pack) {
  const dv = new DataView(pack.buffer, pack.byteOffset, pack.byteLength);
  const n = dv.getUint8(4);
  let q = 5, fonts = 0, layouts = 0;
  const fnts = [];
  for (let i = 0; i < n; i++) {
    const len = dv.getUint32(q + 1, true);
    const s0 = q + 5;
    const magic = String.fromCharCode(pack[s0], pack[s0 + 1], pack[s0 + 2], pack[s0 + 3]);
    if (magic === 'FNT1' || magic === 'FNT2' || magic === 'FNT3') {
      fonts++;
      const v3 = (magic === 'FNT3');                  /* V5.0: FNT2 + count x u8 advance */
      const v2 = (magic === 'FNT2' || v3);
      const slot = dv.getUint8(s0 + 4);
      const cw = v2 ? dv.getUint16(s0 + 5, true) : dv.getUint8(s0 + 5);
      const ch = v2 ? dv.getUint16(s0 + 7, true) : dv.getUint8(s0 + 6);
      const cnt = dv.getUint16(s0 + (v2 ? 10 : 8), true);
      fnts.push(magic + ' slot ' + slot + ' ' + cw + 'x' + ch + ' (' + cnt + ' glyphs, ' + len + ' B)');
      const need = (v2 ? 12 : 10) + cnt + (v3 ? cnt : 0) + cnt * Math.ceil(cw / 8) * ch;
      check(need === len, magic + ' slot ' + slot + ' length matches its cell', need + ' vs ' + len);
      if (v3) {
        /* the advance table: one byte per glyph, 1..cw, and the cell must fit a byte (cw <= 255) */
        let bad = 0;
        for (let k = 0; k < cnt; k++) {
          const a = dv.getUint8(s0 + 12 + cnt + k);
          if (a < 1 || a > cw) bad++;
        }
        check(cw <= 255 && bad === 0, 'FNT3 slot ' + slot + ': every advance is 1..cw (' + cw + '), cell fits a byte',
              bad + ' bad of ' + cnt);
      }
    } else if (magic === 'LYT1' || magic === 'LYT2') {
      layouts++;
      const v2 = (magic === 'LYT2'), rec = v2 ? 18 : 16;
      const cnt = dv.getUint8(s0 + 6);
      for (let k = 0; k < cnt; k++) {
        const t = dv.getUint8(s0 + 7 + k * rec);
        const font = dv.getUint8(s0 + 7 + k * rec + 9);
        const size = dv.getUint8(s0 + 7 + k * rec + 14) | (v2 ? (dv.getUint8(s0 + 7 + k * rec + 17) << 8) : 0);
        if (t === 1 || t === 2 || t === 7) {
          check(font >= 1 && font <= api.FONT_SLOTS - 1,
                magic + ' design ' + dv.getUint8(s0 + 4) + ' element ' + k + ' (type ' + t + ') has an element font slot',
                'font ' + font + ', size ' + size + ' px');
        }
      }
    }
    q = s0 + len;
  }
  console.log('   ' + n + ' objects: ' + fonts + ' FNT (' + fnts.join(', ') + '), ' + layouts + ' layout(s)');
  check(fonts === Math.min(tbl.length, api.FONT_SLOTS - 1) + 1, 'one FNT per used font plus the menu font',
        fonts + ' of ' + (tbl.length + 1));
}

// ------------------------------------------------- the panels the user sees ---
console.log('\n== 5. the Element card and the Fonts card ==');
const els0 = p.formats[0].els;
const floorIdx = els0.indexOf(floorEl);
api.setSel(floorIdx);
api.drawProps();
const propHtml = byId.props ? byId.props.innerHTML : '';
check(propHtml.indexOf('id="pfam"') >= 0, 'the Element card has a per-element font family select');
check(propHtml.indexOf('id="pfontpx"') >= 0, 'the Element card has a per-element height field');
check(propHtml.indexOf('id="pbold"') >= 0, 'the Element card has a per-element bold switch');
const hintM = propHtml.match(/node: slot (\d+), raster (\d+)x(\d+) px, drawn x(\d+) = (\d+) px tall/);
check(!!hintM, 'the card states what the node will draw', hintM ? hintM[0] : propHtml.slice(0, 120));
// (the old "no stale 300 px" check was written when a height was silently cut to a 128 px raster; the height
// the element asks for is honoured now, so 300 px in the card is correct - the hint above already checks it)

// a non-text element must NOT offer font controls
const rectIdx = els0.findIndex(function (e) { return e.type === 'rect'; });
api.setSel(rectIdx >= 0 ? rectIdx : 0);
api.drawProps();
const rectHtml = byId.props ? byId.props.innerHTML : '';
check(rectIdx < 0 || rectHtml.indexOf('id="pfam"') < 0, 'a rect element offers no font controls');

// V5.0: the "Fonts" card is gone (the Element card names slot, raster and height of the selected element),
// and the family <select> is meant to be the WINDOWS font list, not a shortlist.
const fams0 = api.getFontFamilies();
check(fams0.length >= 13, 'the font list starts from the built-in families', fams0.length + ' families');
const added = api.setSystemFonts(['Arial', 'Zebra Neue', 'arial', 'Segoe UI', 'Tahoma']);
check(added === 2, 'setSystemFonts() adds the installed families once each (built-in names are not repeated)',
      'added ' + added);
const fams1 = api.getFontFamilies();
check(fams1.indexOf('"Zebra Neue",sans-serif') >= 0, 'an installed family is offered to the element font select');
check(fams1.indexOf('"Arial",sans-serif') >= 0, 'Arial is offered');
check(fams1.filter(function (f) { return api.familyName(f) === 'tahoma'; }).length === 1, 'Tahoma is not listed twice');
check(api.familyName('"Arial Black",Impact,sans-serif') === 'arial black', 'familyName() reads the bare family name');
check(fams1.length === fams0.length + 2, 'the list only grew by the two new families', fams1.length + ' vs ' + fams0.length);

// ------------------------------------------------------------------ verdict ---
console.log('\n' + (fails ? 'FAILED: ' + fails + ' check(s)' : 'all checks passed'));
process.exit(fails ? 1 : 0);
