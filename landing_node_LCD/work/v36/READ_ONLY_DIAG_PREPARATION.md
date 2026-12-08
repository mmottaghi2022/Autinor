# V3.6 — Read-only diagnosis preparation

**Scope:** investigate (1) why object #1 got `END: NAK 7` with an acknowledged BEGIN and why the real
`STORE_Begin()` reason never reached the host log, and (2) whether COM5 can be opened passively without
asserting RESET or BOOT0.
**Mode:** read-only. No serial port opened, no CAN frame, no device command, no flash, no source change.
**Date:** 2026-12-07
**Deliverable:** this file only.

---

## 1. Executive conclusion

1. **The missing error code is a host-side sampling gap, not missing information.** `STORE_Begin()` is called on
   the **first DATA frame**, not on BEGIN, and its return code is acked there as `NAK <rc>`
   (`proto.c:525-548`). The uploader receives every answer into its frame window but only *inspects* NAKs at
   every 12th DATA frame (`lcd-can-v36-upload.js:407-412`). In the 14:20 run the redirected run log contains
   **zero** `DATA:` lines - so the object went BEGIN(ack) → 271 DATA frames → END, and END then reported 7
   because `STORE_End()` returns 7 when no upload is open (`store.c:662-663`). That is exactly the pattern in
   the pasted log.
2. **"END: NAK 7" does not prove the node's END handler answered.** The END filter takes the **last** status
   0/1 frame in a 4-second window (`:426-427`), so a leftover `NAK 7` from the DATA phase is indistinguishable
   from a real `STORE_End` rc. With ~270 DATA frames owed an answer after a failed Begin
   (`proto.c:551-555`), that is a live possibility.
3. **The host-only fix is small and wire-compatible**: sample the answer to **DATA frame 0** (and print it raw),
   and abort the object instead of sending 270 more frames plus END. No firmware change, no protocol change -
   proven in §2.5.
4. **COM5 can be opened passively.** DTR is BOOT0 and is asserted (= application); RTS is RESET and is left
   de-asserted, so opening cannot *pulse* a reset. Two conditions attached (§3.5), plus one documentary
   contradiction that should be fixed.
5. **The flashed image is the verified candidate**, byte for byte (§5.1). Nothing in the source changed since
   the pre-flash verification.
6. **No firmware flash is needed for the next diagnostic step** (§2.6). One is only needed if the erase-refused
   path's silence (`store.c:595-599`) is to be broken; that is a 3-line diagnostic, not a repair.

---

## 2. Task A — the first DATA acknowledgement

### 2.1 The trace

| Stage | Firmware behavior | Host behavior | Evidence |
|---|---|---|---|
| **BEGIN** | `OP_BEGIN 0x02` parks the request (`s_pendKind/Len/Crc`, `s_pendOn = 1`) and acks at once; **no object is opened, no NAND is touched** | sends `0x2A0 [02 id len_lo len_hi crc×4]`, waits `700×(t+1)` ms per try, and accepts **any** status-0 frame on `0x2A1` as "begun" | `proto.c` BEGIN case (the index byte is only read later, `proto.c:510-520`); host `lcd-can-v36-upload.js:359-372` |
| **first DATA** | `payload[4]` is decoded as the object index (forced 0 for MAP/SET), then **`STORE_Begin()` is called here** | sends `0x2A0 [03 seq b0..b5]` in bursts of 12, and only looks at answers at burst boundaries | `proto.c:510-526`; host `:400-408` |
| **STORE_Begin result** | rc is *not* acked on the BEGIN frame. On failure the transfer state is cleared (`s_xferOn/s_xferCan/s_dataCount/s_gapGate/s_seqExpect`) and `ack(1, rc)` goes out **on this DATA frame** | burst boundary: filters `bytes[0] === 1`, takes the first, prints `DATA: <text> - retrying the object` | `proto.c:527-549`; host `:407-414` |
| **DATA ACK/NAK** | after the failure there is no transfer, so **every remaining DATA frame is answered `ack(1, 7)`** (transfer not open) | same sampling; a NAK here ends that attempt at the object | `proto.c:551-555`; host `:409-414` |
| **END** | `STORE_End()` returns **7** when `s_upOn == 0` | sends `0x2A0 [04 … sid 0]`, then takes the **last** status 0/1 frame within 4 s | `store.c:662-663`, `proto.c:696-701`; host `:419-431` |

The answer frame has **no object index and no sequence echo** - only `f[0] = status`, `f[1] = detail`
(`proto.c:259-268`, `:290-293`), so correlation is purely positional on the host.

### 2.2 The nine questions

1. **Response expected after BEGIN:** `status 0` (`ack(0,0)`) on `0x2A1`. The host's test is `bytes[0] === 0`
   on *any* frame in the window (`:372`) - it does not require `detail === 0`, nor that the frame answers *this*
   BEGIN.
2. **When `STORE_Begin()` is called:** on the **first DATA frame** (`proto.c:525`), not on BEGIN; the object
   index only exists in that payload (`proto.c:512-520`).
3. **Is its rc in the first DATA ack:** yes - `ack(1, rc)` at `proto.c:547`: byte0 = 1 (NAK), byte1 = rc.
4. **Which fields carry the code:** byte 0 = status (1 = NAK), byte 1 = detail. Store codes reachable from this
   path: **2** (bad kind/len, `store.c:540-541`), **9** (`alloc_run` refused, `:583-589`, or the erase refused,
   `:595-599`); 5/6/7 come from `STORE_Data`/`STORE_End`. `uid-core.js:126-133` names only 10/11/12/13 -
   **2/5/6/7/8/9 print as "NAK n" with no meaning attached**.
5. **Does the uploader receive it:** the socket reader parses every `0x2A1` frame into `frames[]`
   (`:150-171`), so it is *available*; whether it *arrived* cannot be proven from this run (no `--raw`). What is
   proven: it was **never inspected** - `tools/out/v36-upload.log` (1262 lines, 14:20:32-14:34:04) contains
   `DATA:` **0 times** and `BEGIN refused` **0 times**, while it does contain the final
   `RESULT: 1 committed, 17 failed, 18 in the pack`.
6. **Does it classify it:** only when sampled - `U.classifyAnswer` at `:411`.
7. **Does it print it:** only as that `DATA:` line (`:414`) - not in this run.
8. **Can a stale or delayed answer be taken for the current one:** **yes, three ways** -
   (a) the BEGIN test accepts any status-0 frame, including a late DATA/END ACK from the previous object;
   (b) the DATA gate takes `a[0]`, the *first* NAK in the window, whatever it answers;
   (c) the END gate takes `a[a.length-1]`, the *last* status 0/1 frame in a 4 s window, so an unconsumed
   DATA-phase `NAK 7` can be reported as the END verdict. `uid-core.js:171-173` already documents this class of
   defect for the session path ("the production tool takes the last 0x8B in the window").
   **Consequence: this run's "END: NAK 7" is ambiguous between the node's END answer and a leftover DATA NAK.**
9. **Can the uploader reach END after a failed first DATA ack:** **yes** - `:414` only acts when a NAK was
   *observed*; otherwise the frame loop runs to completion and END is sent (`:419-421`). Confirmed in this run by
   `DATA: 0` occurrences followed by three `END: NAK 7` retries.

### 2.3 What the log proves, and what it does not

* **Proven:** BEGIN was acknowledged; the object was never opened (END saw `s_upOn == 0`); nothing was
  committed; the node stayed alive and later answered APPLY with `NAK_BAD_SESSION` (the session had expired).
* **Not proven:** *which* code `STORE_Begin()` returned (2 or 9), hence whether the cause is an allocation
  refusal or an erase refusal; and that the printed `NAK 7` came from the END handler at all.
* **Context (same run log):** the 15 objects after #2 failed with **no answer whatsoever** (`BEGIN unanswered`
  ×3 each), which is a session/loop problem independent of the store - it is not evidence about `STORE_Begin`.

### 2.4 Proposed smallest host-only correction (not implemented)

One function, `putObject()` in `tools/lcd-can-v36-upload.js`, two additions:

```js
// take a watermark immediately before the first DATA frame goes out
const fr0 = cursor();
...
if (sent === 1) {                        // the frame that opens the object on the node
  await sleep(120);                      // one answer round-trip on this lead
  const a0 = frames.filter(f => f.seq > fr0 && f.id === 0x2A1 && f.bytes[0] === 1);
  if (a0.length) {
    const c0 = U.classifyAnswer(a0[0].bytes);
    say('    DATA#0 <- 0x2A1 ' + p_hex(a0[0].bytes) + '  seq ' + a0[0].seq +
        '  +' + (a0[0].at - tFirst) + ' ms  ' + c0.text +
        '  (STORE_Begin rc=' + a0[0].bytes[1] + ')');
    nak = c0.text + ' on the first DATA frame';
    break;                               // no END: the node already dropped the transfer
  }
}
```

plus printing the **first** answer of each phase unconditionally (not only under `--raw`). Nothing else changes:
same frames, same order, same retries.

### 2.5 Why this is wire-compatible, and why no firmware change is needed

* It reads frames the node **already sends** (`ack(1, rc)`, `proto.c:547`); it adds no request and changes no
  field or sequence.
* The only behavioural change is **not sending** the remaining DATA frames and the END for an object whose Begin
  already failed. The node cleared its transfer state at `proto.c:542-548`, and
  `if (!STORE_Busy()) { ack(1, 7); return; }` (`:551-555`) means those frames can only produce NAK 7 - so
  suppressing them removes ~270 pointless NAKs per failed object, which is strictly better for the lead and for
  the 31-slot receive ring.
* It cannot leave a transfer open: `xfer_owner_ok()` passes when `s_xferOn == 0` (`proto.c:502-506`), so the next
  BEGIN is not blocked by ownership.
* **Verdict: wire-compatible, firmware-compatible, host-only.** Recommended; it edits a production tool, so it
  waits for authorisation.

### 2.6 Is another flash necessary?

**No, for the next step.** Everything needed to name the Begin failure is already printed on the node's UART:
this image is `-DDIAG_TRACE=1` and `STORE_Begin` already prints

```
store: no free run of N block(s) - the stored pack is untouched
```

when `alloc_run` refuses (`store.c:586-588`). **The one silent path is the erase refusal** (`:595-599`), which
returns 9 without any message. A 3-line `UART_Debug` there would close it - that needs a flash, so it belongs to
a second iteration, and only if the console shows neither that message nor a boot banner.

---

## 3. Task B — COM5 safety

### 3.1 The exact call chains (read, not executed)

| purpose | entry point | helpers it pulls in | opens |
|---|---|---|---|
| console capture (40 s, boot trace) | `tools/capture-boot.ps1` (wrapped by `capture-boot.cmd`) | none - `System.IO.Ports.SerialPort` directly; kills `Programmer20-8-1400` first (`:17-21`); ends with `Read-Host` (`:66`) | `COM5`, default **115200**, 8N1 |
| console listen (N s, optional send) | `tools/com-listen.ps1` | none - same class | `COM5`, default **115200**, 8N1; `-Send` writes bytes (`:44-51`) |
| programming / boot-after-flash | `tools/lcd-flash-stm32flash.ps1` | `stm32flash` (115200 **8E1**), then a `SerialPort` re-open to boot the app (`:126-133`) | the PROGRAM lead at `$AppBaud` (921600 here) |
| D2XX arming | `tools/ftdi-boot.ps1` | `. tools\ftdi-dll.ps1` → `ftd2xx.dll` (`FT_SetDtr/FT_ClrDtr/FT_SetRts/FT_ClrRts`) | the FTDI device, not a COM port |
| CAN upload over the dongle | `work/can-upload-com.ps1` | none | **COM4**, the SLCAN dongle (`:1-3,14`), DTR/RTS `$false` - unrelated to the node's PROGRAM header |

So **COM4 = dongle**, **COM5 = the node's PROGRAM/console lead** (`capture-boot.ps1:2`, `com-listen.ps1:15`).

### 3.2 Every DTR / RTS operation and its physical consequence

| operation | where | line state | physical consequence |
|---|---|---|---|
| `DtrEnable = $true` **before** `Open()` | `com-listen.ps1:33`, `capture-boot.ps1:27` | DTR pin **LOW** | BOOT0 **LOW** → the **application** boots at the next reset (intended) |
| `RtsEnable = $false` **before** `Open()` | `com-listen.ps1:34`, `capture-boot.ps1:28` | RTS pin **HIGH** | RESET **not** asserted → **no reset is generated**. If a previous tool left RESET asserted, this *releases* it and the node **starts** |
| `Handshake = None` | `com-listen.ps1:29` (`capture-boot` uses the `SerialPort` default, also None) | no flow-control lines driven | CTS/DSR never used |
| `RtsEnable = $true` for 80 ms | `lcd-flash-stm32flash.ps1:132` | RESET **LOW** pulse | **deliberate reset** - the only place in the tree that pulses RESET, to boot the app after stm32flash |
| `FT_ClrDtr` | `ftdi-boot.ps1:75` (`-Mode loader`) | DTR **HIGH** | BOOT0 **HIGH** → ROM loader at the next reset (D2XX, not a COM port) |
| `FT_SetDtr` / `FT_SetRts` | `ftdi-boot.ps1` app mode | DTR LOW, RTS pulse | BOOT0 LOW / RESET pulse - the vendor's sequence |

**No CBUS bit-bang is involved anywhere.** No script in this tree drives the FTDI CBUS lines; arming is DTR/RTS
only, so CBUS bit-banging is required neither for programming nor for a passive console capture.

### 3.3 The documentary contradiction (reported, not silently resolved)

* `tools/ftdi-boot.ps1:16-18` states: *"DTR asserted (pin LOW) = BOOT0 **HIGH** = ST ROM loader"*.
* Its own code and its second comment block (`:65-73`) state the opposite - *"DTR ASSERTED (pin LOW) = BOOT0
  **LOW** = application"* - and `-Mode loader` **releases** DTR.
* `docs/lcd-node-usb-and-boot-trace.md:53-58` (schematic-derived) agrees with the second reading:
  `SetDTR(true) -> BOOT0 low -> application`.
* `tools/lcd-flash-stm32flash.ps1:116-124` is **bench-proven** (2026-11-28) and agrees: "open the COM port with
  DtrEnable = $true (BOOT0 LOW), pulse RtsEnable (RESET) for 80 ms"; it also records that closing the port
  afterwards does not stop the app, because BOOT0 is only sampled at reset.
* `tools/com-listen.ps1:7-9` contradicts **its own code** ("DTR and RTS are left DEASSERTED") while `:30-34`
  explains the correct mapping and the code asserts DTR.

**Reading adopted** (bench-proven source + schematic note, and the only reading the code implements):
**DTR = BOOT0, asserted = LOW = application; RTS = RESET, asserted = LOW = reset.** The earlier verbal note
"RTS = BOOT0 must stay low" is wrong and is corrected here.

### 3.4 What opening the port cannot do

`SerialPort.Open()` applies the property values; it does not toggle a line. Neither console script ever asserts
RTS, so **opening COM5 cannot generate a RESET pulse**. It also cannot move a node *out of* the ROM loader
(BOOT0 is sampled only at reset), so a silent console means "in the loader" or "wrong baud", never "dead board".

### 3.5 Verdict

> ## `SAFE TO OPEN COM5 PASSIVELY`
>
> Four preconditions:
>
> 1. **Baud must be 921600** (`firmware_4/app/uart.h:26`). Both capture scripts default to **115200**, which is
>    neither the application rate nor the ROM loader's (115200 **8E1**); at 115200 the capture is garbage and
>    invites the conclusion "the node is dead".
> 2. **Do not use `-Send`** in `com-listen.ps1` - that writes bytes to the node.
> 3. **No upload may be in progress** while the port is opened: if a previous tool left RESET asserted, opening
>    releases it and the node restarts.
> 4. **Do not run `capture-boot.ps1` unattended** - it kills `Programmer20-8-1400` (`:17-21`) and blocks on
>    `Read-Host` (`:66`).
>
> Residual assumption: that COM5 really is the node's lead. Two independent scripts say so and none contradicts
> it, but no document maps a port *number* to a device. **Confirm in Device Manager first** - if COM5 were the
> dongle's ESP32 auto-reset bridge, asserting DTR there could reset the dongle, which is the failure mode
> `lcd-can-v36-upload.js:130-135` exists to avoid.

---

## 4. Task C — the proposed diagnostic sequence, with authorization gates

Nothing below has been executed. Each gate is separate on purpose.

| # | step | transmits | writes NAND | authorization |
|---|---|---|---|---|
| C1 | host-only logging correction of §2.4 | nothing | no | **needs approval** (edits a production tool) |
| C2 | physical check of the COM5 lead: Device Manager description + PROGRAM header pin 4 (BOOT0) / pin 5 (RESET) | nothing | no | **needs approval** (physical access) |
| C3 | passive Q capture on COM5 @ 921600 | nothing | no | **needs separate explicit approval** (opens a serial port) |
| C4 | `--only-index 1` | CAN | yes, if it commits | **needs separate explicit approval** |
| C5 | `--only-index 2` | CAN | yes | **needs separate explicit approval** |
| C6 | `--only-index 3` | CAN | yes | **needs separate explicit approval** |

### 4.1 The Q capture: what each field can and cannot establish

Expected shape (`Q` → `STORE_DbgPrint`):

```
store: A=<ok?> seq=<n>  B=<ok?> seq=<n>  cnt=<n> cm=<code> seq=<n> next=<page> lim=<32768> map=<rows> ready=<0|1>
```

| field | CAN establish | CANNOT establish |
|---|---|---|
| `A=` / `B=` (+ their `seq`) | which generations still validate and which is newer - the only view of **both** copies | what any entry points at |
| `cnt` | how many live entries the selected copy holds (1 after this run, if only #2 committed) | *which* objects, or which slot |
| `cm` | the last `dir_commit()` result: 0 ok, 1 erase refused, 2 write refused, 3 read-back refused, 4 read-back differs (`store.c:63-70`) - the only per-operation code the node reports | anything about `STORE_Begin`: Begin never commits, so it never touches `cm` |
| `seq` | whether a commit happened since the previous Q (it increments once per success) | when, or on behalf of which object |
| `next` | the allocation hint = `startPage + pages` of the last commit. **128 = no commit since boot**; 129 = one 1-page object committed at page 128 | where the *next* object will land (the allocator may wrap) |
| `lim` | the fence (32768), a constant sanity check | anything dynamic |
| `map` | how many MAP1 rows parsed out of NAND | why a parse failed |
| `ready` | `dir_find(FONT,0) && mapCount`. **0 is expected here**: object #1 *is* font slot 0 and it failed | whether the rest of the pack is fine |

Not printed in this build - and exactly what the next firmware iteration would add: `s_upOn` (is a transfer open
now), `s_oldOk` plus the protected-range count (which generation is still reserved), and a per-object listing.

### 4.2 Why the three single-object runs must stay separate

* `--only-index 1` (1 625 B, FNT1) - reproduces the original failure. Its value is the **console**, not the CAN
  result: it prints either the allocator message (`store.c:586-588`) or nothing (erase refusal, `:595-599`).
* `--only-index 2` (688 B, FNT1) - the object that commits. Confirms the transaction path after the flash and
  gives a reference `Q` (`cnt` +1, `seq` +1, `next` = 129).
* `--only-index 3` (31 849 B, FNT2) - the first object after a successful commit. It answers the other open
  question: whether the "BEGIN unanswered" deafness follows **the first commit** (reload/repaint stall) or is
  object-specific. If #3 commits, the earlier deafness was a session/timeout artefact of the 18-object run.

Running them in one go would destroy that separation: only the first failure in a run is clean.

---

## 5. Task D — candidate integrity (files only)

### 5.1 Hashes

| file | SHA-256 | note |
|---|---|---|
| `firmware_4/app/store.c` | `6F9B5BE4CB0D100C96BA0A77C9ECF236FCDB27D777F07DBAD4EC60A887CC41F8` | **identical to the hash recorded in `NAND_PRE_FLASH_VERIFICATION.md`**; 1 269 lines, 49 265 B, mtime 13:50 |
| `firmware_4/app/store.h` | `1CFD9A8474F80ADAB68893C216EC4B06821EAB0B9F775F7EE67C5301E0BB46B9` | unchanged, mtime 2026-11-25 |
| `work/v36/store.c.orig` | `7E139F29C69D619E99B8D3F3B5BEAE75301C190CFB7E38F4749A2262F11BC4F7` | pre-patch baseline, unchanged |
| `work/v36/store_repair.diff` | `7A4F00771C5DA476E35B73954320C5F42824706BE6FBD4B561E3DBE08A36CEE1` | matches the report; written 13:58, after the source's 13:50 |
| `firmware_4/app/out/lcdnode.elf` | `C0A309532564897074708FA7E1D1F40096F88E400C2E506FC94033A69B7562F6` | **byte-identical** to `work/v36/lcdnode-after-patch.elf` |
| `firmware_4/app/out/lcdnode.map` | `64598CC4BF1E59814B92A373902CADE6A528D974373E0FE3B731E9613E2D6FD5` | byte-identical to `work/v36/map-after-patch.map` |
| `firmware_4/out/lcdnode-full-v3.6.bin` | `15617C8E25837E289F0B0AD21EAC4FDD03ECD45503F90788130396A247564850` | 62 224 B, mtime 13:53:44 |

### 5.2 The image that was actually flashed

`firmware\uploads\lcdnode-full-v3.6.bin` (62 224 B, mtime **14:18:41**) hashes to
`15617C8E25837E289F0B0AD21EAC4FDD03ECD45503F90788130396A247564850` - **exactly the verified candidate**, not the
pre-patch rollback (that one is `C347E08A…`, also present as `B-500k-diag-full.bin`). The firmware on the node is
therefore the one the verification report covers, byte for byte, and nothing was rebuilt afterwards
(`app/out/lcdnode.elf` still equals the copy preserved at 13:53).

### 5.3 Nothing changed since the verification

* No file under `firmware_4/` was modified after the report's mtime (14:04:56) - checked recursively.
* `firmware/` (V2.56 tree): **no source changed**; its newest file is the *upload staging copy* of the V3.6 image
  at 14:18 in `firmware/uploads/` - a new artefact, not a modification. Noted only because it sits inside a
  baseline tree.
* `firmware_2/`, `firmware_3/`, `docs/`, `Lcd_node_gui/`: newest writes 2026-11-29, 2026-12-02, 2026-11-25 and
  11:17 - all predate this session's work.
* `tools/`: the only new writes are `tools/out/v36-upload.log` (the 14:20 run) and `tools/out/v36-gen.txt`; the
  production scripts are untouched.
* The host tests were deliberately **not re-run** (it would only re-derive the same numbers from unchanged
  files). Their sources predate both the 13:53 build and the 14:04 report: `store_model.js` 13:50:32,
  `store_preflash.test.js` 13:51:53, `store_repair.test.js` 12:57:18.

---

## 6. Paths, line references and unresolved questions

### 6.1 Everything this report cites

```
firmware_4/app/proto.c:259-293      send_frame()/ack() - status byte 0, detail byte 1, no index, no seq
firmware_4/app/proto.c:502-506      ownership gate (passes when no transfer is open)
firmware_4/app/proto.c:510-526      first DATA: objIdx = payload[4]; STORE_Begin() at :525
firmware_4/app/proto.c:527-549      Begin failure: clears transfer state, ack(1, rc) at :547
firmware_4/app/proto.c:551-555      no transfer -> ack(1, 7) for every further DATA frame
firmware_4/app/proto.c:570-594      sequence / gap gate
firmware_4/app/proto.c:674-701      END session check, STORE_SetExpectedCrc, STORE_End, ack(1, rc) at :699
firmware_4/app/proto.c:702-714      ACK first, s_reloadPending/g_lastCommitMs, ack(0,0) at :714
firmware_4/app/store.c:63-70        s_dbgCmCode meaning (0 ok, 1 erase, 2 write, 3 read-back, 4 differs)
firmware_4/app/store.c:536-541      STORE_Begin: bad kind/len -> 2
firmware_4/app/store.c:583-589      alloc_run refused -> 9, WITH a console message
firmware_4/app/store.c:595-599      erase refused -> 9, NO console message   <-- the silent path
firmware_4/app/store.c:662-663      STORE_End: !s_upOn -> 7
firmware_4/app/uart.h:25-27         UART_BAUD = 921600
tools/lcd-can-v36-upload.js:150-171 frame reader -> frames[] with a monotonic seq
tools/lcd-can-v36-upload.js:359-372 BEGIN send + "any status 0 = begun"
tools/lcd-can-v36-upload.js:400-414 DATA bursts, NAK sampling every 12 frames, the "DATA:" line
tools/lcd-can-v36-upload.js:419-431 END send, last status 0/1 within 4 s wins
tools/uid-core.js:118-139           classifyAnswer (only 10/11/12/13 are named)
tools/uid-core.js:171-190           matchAnswer + the documented "last frame in window" defect
tools/com-listen.ps1:7-9,28-37      DTR/RTS handling and the self-contradicting header comment
tools/capture-boot.ps1:17-21,25-29  process kill, DTR asserted, RTS de-asserted, default 115200
tools/lcd-flash-stm32flash.ps1:112-133  bench-proven DTR=BOOT0 / RTS=RESET sequence
tools/ftdi-boot.ps1:9-21,63-75      vendor sequence + the contradictory polarity comment block
docs/lcd-node-usb-and-boot-trace.md:46-63   schematic-derived arming description
work/can-upload-com.ps1:1-14,77-87  COM4 = dongle, DTR/RTS false
tools/out/v36-upload.log            1262 lines, 14:20:32-14:34:04, "DATA:" 0x, "BEGIN refused" 0x
```

### 6.2 Unresolved questions (each needs hardware, i.e. a later authorised step)

1. **Which code did `STORE_Begin()` return for #1** - 2 (impossible here: kind and length are valid) or 9, and if
   9 whether `alloc_run` refused or the erase did. Only the node's console can answer (§2.6).
2. **Did the node reset during the run?** A boot banner would prove it; no capture existed. It would explain the
   15 "BEGIN unanswered" and the lost session.
3. **Was the printed `NAK 7` the END answer or a leftover DATA NAK?** Resolvable only by sampling DATA frame 0
   (§2.4) or by dumping frames with `--raw`.
4. **Is COM5 physically the node's PROGRAM lead?** Two scripts say so; no document maps a port number to a
   device. Device Manager settles it.
5. **Does the deafness follow the first successful commit?** A clean `--only-index 2` followed by
   `--only-index 3` separates "reload/repaint stall" from "object-specific".
6. **Why did the earlier run reach 14/22 while this one reached 1/18?** Not established. Same pack, different
   store build, and a dongle with a documented history of needing a power cycle.

*End of report.*






