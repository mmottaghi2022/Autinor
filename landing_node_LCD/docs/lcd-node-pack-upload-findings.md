# LCD node — pack upload and flash path: what was actually wrong

Written after the session that ended with `map=4 ready=1` on the glass. Every point below was reproduced on
the bench, and each one had been blamed on something else before.

## 1. The D2XX flasher's write frame was missing the length byte

The vendor programmer (`Programmer 1400-08-20\Programmer20-8-1400.exe`) turned out to be a **.NET 2.0 WinForms
app over FTDI D2XX, not native code** — decompiled with `ilspycmd` to
`tools\out\vendor\Programmer20-8-1400.decompiled.cs`. Its `STM32.stm32_write_memory` sends:

```
0x31 0xCE                         -> ACK
addr (4, MSB first) + XOR(addr)   -> ACK
(N-1 + pad)                       <-- ONE length byte, no complement, pad = N % 4
data (N) + 0xFF x pad
cks = (N-1+pad) XOR data XOR (0xFF x pad)
                                  -> ACK
```

`ftdi-flash.ps1` used to send the data with a data-only XOR and no length byte, which is why every attempt
ended in `block 0 ... at data: NAK`. With the vendor frame the very first rule ACKs:

```
  block 0 with checksum rule "xor" -> at data: ACK (cks 0xDB)
  131/131 blocks written ; verify matches ; GO 0x08000000
```

## 2. Erase: the completion ACK has to be polled, and 0x92 is the erase that works

`STM32.stm32_wait_erase` sleeps 500 ms per try and re-reads, up to 500 + 4000 ms for an F1 mass erase; after
`0x92` it sleeps 1000 ms first. A single long `FT_Read` was both too short for a slow erase and long enough to
swallow the *next* command's answer. `ftdi-flash.ps1` now has `WaitAck` and uses it for `0x92` and `0x43`
(plus the page-erase form `0x43` + `(pages-1)` + page ids + XOR as a third fallback).

## 3. After a flash the node sits in the ROM loader

`FT_Close()` glitches the modem lines, so the MCU comes out of a flash **in the ST loader** and answers
nothing — that is the "no answer to PING" after every flash. `ftdi-boot.ps1 -Mode app` (BOOT0 low, RESET pulse)
puts it back into the application. `tools\out\boot-then-upload.ps1` does flash → boot → upload in that order.

## 4. The painter was killing the upload

`proto.c` marks `g_scene.dirty` on **every** commit, and `main.c` painted inline. `LAYOUT_Render()` blocks for
seconds on the bit-banged 8080 bus, and while it runs `PROTO_Poll()` is never called — so the frames the host was
already streaming were lost:

| symptom | real cause |
|---|---|
| `END -> no reply` on MAP1/SET1 | the commit also reloads fonts+layouts and marks the scene dirty *before* it acks; the first paint after a commit outlasted the 3 s END window |
| `NAK 7` (transfer not open) | the next object's first DATA frame was dropped during a paint, so `STORE_Begin()` never ran |
| `NAK 3` (sequence mismatch) | the once-a-second `V2.1 alive` beacon blocks 1.13 ms for 13 bytes; a 0xA5 frame is 0.78 ms and the STM32F1 USART has **no FIFO** |

Fix: `PROTO_Quiet(ms)` (exported from `proto.c`, based on `s_lastByte`) gates both the paint (200 ms) and the
beacon (150 ms). The uploader also waits up to 20 s for the first PING, because `PROTO_Init()` runs *after* the
boot beacon — the node needs ~14 s from reset before it parses frames at all.

## 5. Where the numbers now stand

```
STORE dir A=Y(119) B=Y(120) live=B cnt=15 cm=-- seq=0 map=4 ready=1
render: design=2 count=5 bg=0 fit=255 extent=855x460 fonts=111
  el 0 type=5 (rect) box=1,403 850x9   ... loop: paint ok
IDENT now: version=2.2 fonts=3 objects=0x07 map=4 rows mode=2
```

A pack upload is 14 objects / 2 375 frames / ~47 s at 115 200, with per-object retries.

## 6. Still open

* Does the rect (`el 0`, 850x9 at y=403) actually show the colour it is given? Its fill path is the last thing
  nobody has confirmed on the glass.
* `panel.png` from `lcd-grab.ps1` is still not trustworthy (white bar, blue reads white) — treat a grab as a
  hint, not as evidence.
* `ftdi-arm-now.ps1` and `lcd-boot-listen.ps1` still carry the older RTS/RESET-believed mapping in their
  comments; `ftdi-boot.ps1`/`lcd-ping.ps1`/`lcd-upload-uart.ps1` have the measured one.
