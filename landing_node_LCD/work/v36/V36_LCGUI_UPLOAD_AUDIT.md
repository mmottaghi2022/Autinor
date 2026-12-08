# `/lcdui` upload path — inspection against V3.6

**Scope:** inspection of `Lcd_node_gui/index.html` (the `/lcdui` page) and the `/panel/lcd` route in
`tools/icangui-web.ps1`, to answer one question: *is the existing upload method correct for the new firmware?*

**Answer: no. It is correct for V2.x only.** On V3.6 every CAN upload is refused at the first frame, and the page
reports the refusal as a rate problem. Nothing was changed by this inspection; the serial path is untouched and
remains the working way to put a pack on a node today.

---

## 1. What the page does today

`sendVia()` (`index.html:2417-2500`):

```js
const canKbps = document.getElementById('viaKbps').value || '500';
const url = '/panel/lcd?via=' + via + (via === 'uart' ? '&port=' + port
                                                     : '&kbps=' + canKbps);
fetch(url, { method:'POST', headers:{'Content-Type':'text/plain'}, body: btoa(bin) })
```

So one button, one route, two carriers. The pack is built in the browser (`buildPack()`), base64-POSTed, and the
route blocks for the whole transfer while the page polls `/panel/lcd/log`.

## 2. What the server does with a CAN upload

`icangui-web.ps1:3401-3419`:

```powershell
$js = Join-Path $script:NodeDir 'tools\lcd-upload.js'
…
$ch = Start-Process node … -ArgumentList @($js, $tmp, '--host', $script:NetIp, '--port', '8090', "--kbps=$canKbps")
```

`tools/lcd-upload.js` is the **V2** sender. Its frames are:

| step | frame it sends | what V3.6 does with it |
|---|---|---|
| PING | `0x01` | answers IDENT ✔ |
| BEGIN | `0x02`, object kind + length + CRC | **`NAK 10` (NAK_NO_SESSION)** — `proto.c:443`: *"an upload may only start on a node that was individually selected and whose full 96-bit UID was confirmed… a V2.56 host sees NAK 10 here; it must target first."* |
| DATA | `0x03` | `NAK 10` (`proto.c:492`, session required over CAN) |
| END | `0x04`, `f[6] = 0` (or `--sid` if passed) | would be `NAK 11` even if a session existed |
| APPLY | `0x05`, `f[7] = 0` | would be `NAK 11` |

**There is no TARGET (`0x0B`), no `UID_LO` (`0x0C`), no `UID_HI` (`0x0D`) anywhere in the route or the tool**, and the
route passes no session id. Nothing in this path can open the V3 session, so nothing in it can ever commit an
object on V3.6.

## 3. The four defects, precisely

| # | defect | evidence | consequence |
|---|---|---|---|
| D1 | **no session handshake** — the sender goes straight to BEGIN | route runs `lcd-upload.js` only; that tool has no `0x0B/0x0C/0x0D` frames | `NAK 10` on the first BEGIN; nothing moves |
| D2 | **no UID targeting** — BEGIN is a broadcast | `lcd-upload.js` never sends a tag | a V3 node cannot be selected, so even a future session would have no target |
| D3 | **END/APPLY carry no session id** | route passes no `--sid`; `lcd-upload.js` defaults `sid = 0` | `NAK 11` (`proto.c:674`, `:725`) |
| D4 | **the error message blames the rate** | `icangui-web.ps1:3435-3438`: *"check that the node is built for this rate…"* | operator chases 100 k vs 500 k while the real cause is a missing session — exactly the kind of misdiagnosis this project keeps paying for |

D4 is the one that wastes bench time: the page knows the tool's exit code, not the node's NAK, so it cannot say
"the node refused with NAK 10".

## 4. What stays correct

* the **rate selector** (`viaKbps`) and the server's persistence of it (`CanKbps` + `tools/out/can-kbps.txt`) — the
  route even writes it back so later polls use the same rate;
* the **busy lease** (`CanBusyUntil`, `icangui-web.ps1:3416`) which keeps polling routes off the dongle during a
  transfer, and the size-aware wait (`:3423`);
* the **serial path** (`?via=uart` → `lcd-upload-uart.ps1`), which is a point-to-point programming link and is
  **not** affected by any session gate: `OP_BEGIN` requires a session on every carrier, but on UART
  `f[6] = 0` is tolerated for END/APPLY and the session is opened by the tool itself.
* the **pack format** (PK02) and the browser-side builder.

## 5. Verdict

| carrier | correct for V3.6? |
|---|---|
| `?via=uart` (serial, COM5) | **yes** — a physical programming link, no floor/tag/session gate on the data frames |
| `?via=can` (dongle, SLCAN) | **no** — V2 broadcast upload; refused with `NAK 10`, and the page reports it as a rate problem |

**Recommendation followed in this work:** leave both existing paths exactly as they are (the serial path is the
field recovery route and must not be disturbed), and add a **separate window** for the new firmware that speaks
the V3 session protocol — same page, different panel, different routes, different sender.

---

## 6. The separate window (delivered alongside this report)

| piece | file | notes |
|---|---|---|
| sender | `tools/lcd-can-v36-upload.js` | TARGET → `8B 01` → `UID_LO` → `UID_HI` → `8B 00` → BEGIN/DATA/END(`sid`) → APPLY(`sid`); frames come from `tools/uid-core.js` (the tested module) |
| routes | `icangui-web.ps1` — `/api/v36/…` | a **new** block; `/panel/lcd` is not touched |
| panel | `index.html` — "CAN upload (V3.6, UID session)" | a **new** section; `sendVia()` and the serial controls are untouched |
| offline proof | `work/v36/host/v36-upload.test.js` + `mock-node.js` | a mock V3.6 node over a real TCP socket: proves the session gate, the accept, a committed object, `NAK 10` without a session, and `8B 02` for a wrong UID |


---

## 7. Delivery — the separate window (built, offline-proven)

### 7.1 What was added (nothing existing was modified except one appended block)

| file | size | what |
|---|---|---|
| `tools/lcd-can-v36-upload.js` | **new** | the V3 sender: TARGET → `8B 01` → `UID_LO` → `UID_HI` → `8B 00` → BEGIN/BEGIN2 → DATA → END(`sid`) → APPLY(`sid`); frames built by `tools/uid-core.js` |
| `tools/lcd-v36-upload-server.ps1` | **new**, 7 168 B, 0 parse errors | backend on **port 8092**: `POST /probe`, `POST /upload`, `GET /log`; CORS `*`; runs only the new sender |
| `Lcd_node_gui/index.html` | 138 203 → **143 554 B** | **one appended block** at the end of the page: a `<section id="v36up">` panel + 3 KB of script. `sendVia()`, the serial path, `/panel/lcd` and `icangui-web.ps1` are **untouched** |
| `work/v36/host/mock-node.js` | new | a V3.6 node emulated over SLCAN/TCP |
| `work/v36/host/v36-upload.test.js` | new | 22 assertions against that mock |
| `work/v36/host/runonce.js` | new | one end-to-end run with live output |

Why a separate *server* as well as a separate window: the main GUI is a 306 KB production file that is running
while you work at the bench. A syntax error inserted into it would take the whole GUI down. This way the new
path cannot break the old one, and the page simply shows "the V3.6 upload server is not running" if you have not
started it.

### 7.2 How to use it

```powershell
# 1. once, in a second terminal (leave it running)
powershell -ExecutionPolicy Bypass -File tools\lcd-v36-upload-server.ps1

# 2. in the GUI: close the CAN link (the dongle serves one client), then open /lcdui
#    scroll to "CAN upload — V3.6 (UID session)"
#    UID  : from the node console boot line   id: uid=<24 hex>
#    SID  : 1        GEN: blank (auto)       kbit/s: 500
# 3. "1 · check session"   -> the verdict is spelled out:
#        session OPEN (8B 00) | NAK 10 no session | 8B 02 not this board
#        | SES_NET (wrong rate) | 8B 03 stale generation | no node answered
# 4. "2 · send the designer's pack"  -> sends the pack the designer has already built
```

The two buttons are deliberately separate: the session verdict must be readable **before** anything is written.

### 7.3 Offline evidence

```
runonce.js (one object, real TCP, mock node)
  bus S6 (500 kbit/s) on 127.0.0.1:58427
  IDENT: model 1, version byte 0x06 (V3 line)
  TARGET: 8B 01 SES_UID - the tag hit, the node wants its 96 bits
  UID confirm: 8B 00 SES_ACCEPT - session open
  obj 4  10 B  SET1
    10 B committed (END ACK)
  APPLY: ACK (layout 1 active)
  RESULT: 1 committed, 0 failed, 1 in the pack
  [child exit 0]   [mock] objects=1 applied=1 open=true naks=[]

v36-upload.test.js: 22 passed, 0 failed
  A  happy path: session + 2 objects + APPLY, no NAK
  B  a node that never accepts -> exit 3, nothing written
  C  a wrong UID -> 8B 02 SES_UID_BAD, nothing written
  D  a V2 node      -> NAK 1 surfaced, exit 3
  E  silence        -> "no IDENT", exit 3
  F  --dry          -> parses the pack, opens no socket
  G  a 10-byte UID  -> exit 4 with the reason
```

### 7.4 A real defect found while building this (and fixed in the A1 tool)

`net.Socket` emits **`'connect'`**, not `'open'` (`'open'` is an fs-stream event). `tools/lcd-can-ident.js` was
waiting on `'open'`, so **the moment it actually tried to connect it hung for ever with no output** — which is
exactly what the discovery run showed earlier that day ("empty output, no error"). Both files now wait on
`'connect'`:

* `tools/lcd-can-ident.js:343-346` — fixed, with the reason in a comment;
* `tools/lcd-can-v36-upload.js` — correct from the start.

This is a one-line change to the A1 tool beyond the integration report, and it is worth knowing before A5: had
the handshake been attempted with the old code, it would have hung instead of reporting anything.

### 7.5 What is **not** proven

Nothing here has spoken to a node. The sender, the server and the window are proven against the mock only,
because A5/A6 are not authorised. The first real run is A5, with the 500 k image and the dongle free.

