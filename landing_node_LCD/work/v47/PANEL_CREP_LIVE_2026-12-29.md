# Lift panel — CREP (floor labels) read from the board on every connect (2026-12-29)

The lift panel (`/panel`) has a **Floor labels (CREP)** box: what the landing / car display shows per
floor, from `CREP_n` at `0x00100 + 4*n` (iCan.vpc).  Question asked: does it refresh on the iCAN
connect and say when it was read?

## Before (the bug)

`Get-CrepRows` took `$script:ParamsBuf` — and **`/api/connect` sets that to `$null`** — so after a
connect it fell through to `Load-Cache $script:ParamsCache` (`tools\out\ican-params.cache.bin`, the
file of the last FULL parameter read, minutes or hours old).  The floor count (`Get-FloorCount`,
`NBNIV`) had the same fallback.  So right after a connect the panel showed **stale labels**, and
nothing on the page said how old they were.

## Now

* `$script:CrepBuf / CrepWhen / CrepSrc` + **`Update-CrepFromBoard`**: reads 9 blocks —
  `0x000` (`NBNIV`, the floor count) and `0x100,0x110,…,0x170` (`CREP_0..CREP_31`) — into a 0x400-byte
  buffer (absolute addressing, as the defs use), then stamps `CrepWhen` and `CrepSrc = 'board'`.
* **`/api/connect`** calls it on every successful link (so every connect/reconnect re-reads the
  table).  The answer now carries `crep_read` (true/false) and `crep_when`.
* `Get-CrepRows` **and** `Get-FloorCount` prefer `$script:CrepBuf` → `ParamsBuf` → the cache file, so
  the panel shows **what is on the node now**.
* `GET /panel/state` carries `crepWhen` and `crepSrc` (`board` | `written`).
* `/api/write`: a successful `CREP_n` write patches `CrepBuf` with the ACKed byte(s) and sets
  `CrepWhen` + `CrepSrc = 'written'` — the panel shows the new label at once and says it came from
  the write.
* The panel page has a new line under the heading (`#crepWhen`):
  `on the node: read 2026-12-29 15:17:23 - CREP_0..31 at 0x00100+4n`
  (or `(after the last label write)`, or `CREP table not read from the board yet - connect the iCAN
  first`).

## Measured (2026-12-29 15:17, board C09948)

* `GET /api/connect?via=auto` → `{"ok":true,…,"crep_read":true,"crep_when":"2026-12-29 15:17:23"}`
* `GET /panel/state` → `crepWhen "2026-12-29 15:17:23"`, `crepSrc "board"`, `floors 13`:
  `CREP_0 code 21 [-1]`, `CREP_1 0 [0]`, `CREP_2 1 [1]` … `CREP_12 11 [11]` — the board really holds a
  13-level `-1 … 11` label table (LCD font table: 21 = `-1`, 0..19 = the digits).
* `GET /panel` → the page carries `id="crepWhen"`; PS parse 0 errors, all page scripts `node --check`
  OK (`PanelHtml` 16 416 chars, JS 10 959).
