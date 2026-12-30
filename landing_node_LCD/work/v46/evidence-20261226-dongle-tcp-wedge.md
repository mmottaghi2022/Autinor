# V4.6 — “the dongle halts sometimes”: its single TCP client loop stops accepting (2026-12-26)

Symptom the user sees: a V4.6 batch that had worked before fails at the very first step with

    cannot reach the CAN dongle 192.168.1.52:8090 (connect ETIMEDOUT ...) - power-cycle it

and a power cycle fixes it. This note records what was measured, why the dongle ends up in that state,
and which of our tools can push it there.

## 1. Measured state (12:14 local, dongle wedged, before any power cycle)

| probe | result |
|---|---|
| `Test-Connection 192.168.1.52` | **True** (ICMP answered) |
| `arp -a 192.168.1.52` | `10-20-ba-14-da-b8 dynamic` — the AP still has the MAC |
| TCP connect 8090, 4 s budget (`%TEMP%\tcpprobe.ps1`) | **no SYN-ACK → ETIMEDOUT** (asked twice, 12:14:11 and 12:14:30) |
| GUI `/api/can/status` (8088) | `connected:true, slcanAlive:true, link:wifi, rxBytes:0, seq:0` — the GUI still holds a socket |
| GUI process | pid 2128, **started 12:09:52** (restarted after the failed batch, so the counters read zero) |

So the ESP32 is up, its WiFi is up, lwIP answers ICMP — **only the SLCAN TCP server stops accepting**.

## 2. Why: one task, one client, a blocking `send()`, `listen(srv, 1)`

`firmware/can_dongle_v1015_rawtx/main/slcan.c` (the V1015 image that is flashed):

| lines | what it does |
|---|---|
| 1061-1088 `slcan_net_task()` | `listen(srv, 1)` then `for(;;) { cl = accept(); slcan_net_client(cl); close(cl); }` |
| 1001-1059 `slcan_net_client()` | the whole session lives in this one function: `select(20 ms)` → `recv` → `handle_command()` → `send(cl, s_netOut, outLen, 0)` |
| 1045-1055 | while `s_open`, **every bus frame** is pumped and `send()`-ed to that client |
| 1036 / 1054 | `send(...)` return value is ignored; the accepted socket is **blocking**, no timeout, no keepalive, no `O_NONBLOCK` anywhere |

`accept()` therefore runs only **between** clients. With a client attached the task is inside
`slcan_net_client()`. If it stops there — the only unbounded blocking call in that loop is `send()` when
the peer is not reading (lwIP `CONFIG_LWIP_TCP_SND_BUF_DEFAULT = 5760`) — then:

1. the accept loop never runs again;
2. `listen(srv, 1)` leaves room for exactly **one** queued connection: a new client's SYN is completed by
   lwIP (its `connect()` succeeds, and the GUI reports `connected:true`), and that connection then sits
   unaccepted forever;
3. every further SYN is dropped by lwIP → `connect()` → **ETIMEDOUT**, which is exactly the message;
4. ICMP is answered by lwIP itself, which is why the dongle "answers ping but not 8090";
5. nothing on the host side can clear it: the task that could accept is the one that is stuck, and a
   reboot (power cycle) is the only thing that restarts it.

**How long it takes to fill 5760 B.** A frame line is 21 B (`t7E0` + 8 data bytes + CR). On the bench the
iCan bus produced 9-17 frames/s (`/api/cantrace` ring: seq 1272 → 1311 in 4.3 s). 5760 / 21 ≈ 274 frames →
**≈ 16-30 s of bus traffic that nobody reads** is enough.

## 3. Who does not read: the GUI server (icangui-web.ps1) holds the socket and reads on request only

| place | fact |
|---|---|
| `Can-Pump` 1479-1525 | the **only** code that reads the dongle socket ("Non-blocking, and the only reader there is") |
| call sites | `Drain-Can` / route handlers only (636, 662, 1045, 1174, 1197, 1295, 1308, 1313, 2859 …) — i.e. **only when an HTTP request arrives** |
| main loop 5732-5736 | accepts HTTP requests, `Start-Sleep -Milliseconds 25`; **no pump** |
| `Open-CanLink` 1344-1389 | sends `C`, `S<n>`, `O` → the bus is **open** → the dongle streams every frame into that socket |
| 1485-1491 | the 25 s "idle close" was removed on purpose (it wedged the dongle back then), so the link now stays open for the whole life of the server |

So: **as soon as no browser page is polling the 8088 server while the GUI is running, the dongle's send
buffer fills and the dongle wedges.** That is the "sometimes": it depends on whether a page is open and
polling, not on the batch.

Timeline on this bench:

| local time | event |
|---|---|
| 11:33:38 | last read of the link — `/api/agent/can/recv` (apply probe) |
| 11:34 ± 30 s | buffer full → dongle blocked in `send()`, accept loop stopped |
| 12:07:48 | user starts the V4.6 batch → uploader dial → **ETIMEDOUT** (batch `20261226T083748`, phase `new`) |
| 12:09:52 | GUI restarted (pid 2128) → its connect lands in the 1-connection backlog (`connected:true`) → page says "the dongle did not answer … power-cycle it" |
| 12:14:11 / 12:14:30 | ping OK, ARP OK, SYN unanswered |

Note the 8092 upload server *does* hand the link over (`GuiRelease` → `/api/can/close?hold=N`,
`lcd-v36-upload-server.ps1:107-114`), but that only closes the GUI's socket — it cannot unblock a dongle
that is already stuck (the stuck task is the one that would have to run the FIN handling).

## 4. Second hazard in our own tooling (fixed today)

`tools/lcd-can-doctor.js` ended with

    sock.write('C\r'); await sleep(80); sock.end(); process.exit(0);

i.e. the process exits while the socket is still open (no FIN wait) — the same "RST after end()" pattern
that the `icangui-web.ps1 /api/can/close` comment (measured 2026-12-02) blames for wedging the dongle. It
now closes like the other tools:

    closeLink(): write 'C' → 150 ms → end() (FIN) → wait for the dongle's own FIN (2 s cap) → only then
                drop the handle

Validated against a fake SLCAN server on 127.0.0.1:18090 (`%TEMP%\fakeslcan.js`):

    +981ms  rx "C\r"
    +1114ms rx "S3\r"
    +1248ms rx "O\r"
    ...frames...
    +3399ms rx "C\r"           <- channel closed first
    +3555ms client FIN (end)   <- FIN only after the close channel
    +3559ms socket closed

## 5. Fixes

**A. Dongle firmware — the real fix** (`firmware/can_dongle_v1015_rawtx/main/slcan.c`; needs a rebuild and
a USB flash — this bench has no dongle COM port, only COM1 and COM5):

1. after `accept()`, put the accepted socket in non-blocking mode
   (`fcntl(cl, F_SETFL, fcntl(cl, F_GETFL, 0) | O_NONBLOCK)`), or set `SO_SNDTIMEO` if
   `CONFIG_LWIP_SO_SNDTIMEO` is on;
2. `int n = send(cl, s_netOut, outLen, 0); if (n < 0) { if (errno == EAGAIN || errno == EWOULDBLOCK)
   { ++s_diagDrop; } else break; }` — a client that is not reading loses frames (the stream is live
   anyway) instead of stalling the accept loop, and a broken connection ends the session;
3. optional: `SO_KEEPALIVE` so a client that vanished without FIN is dropped;
4. optional: leave the client loop after N seconds in which nothing could be sent.

**B. Host side without a dongle reflash (mitigation only)**

- done 2026-12-26 in `D:\Projects\Autinor\tools\icangui-web.ps1`, main loop (≈5736): the idle branch now
  calls `Can-Pump 200` while `$script:CanStream` is open, so the dongle's socket is drained even when no
  page is polling. It never *opens* a link there and `Can-Pump` still returns early while
  `CanBusyUntil` is set (`/api/can/close?hold=N`), so the 8092 server's hand-over is unchanged.
  (PowerShell parse check: 0 errors. Not yet re-tested on a live dongle — the dongle is wedged.)
- until that server is restarted: stop the GUI (`stop-gui.ps1`) while a V4.6 batch runs, or keep a page
  open that polls it;
- the doctor/identify/uploaders read continuously and close politely, so they do not cause this.

**C. Proof experiment (30 s after a power cycle; wedges the dongle once, so it needs a second power cycle)**

1. power-cycle the dongle; `node tools/lcd-can-doctor.js --watch 3` → nodes answer (sanity);
2. `GET /api/agent/can/open?kbps=100` on 8088 → link open (bus open, frames streaming);
3. do **nothing** for 45 s (no page poll);
4. `%TEMP%\tcpprobe.ps1` → expected **ETIMEDOUT** (the doctor and the uploader too);
5. power-cycle again, repeat with `/api/agent/can/recv?ms=0` every 2 s for 45 s → everything still
   answers. Control and treatment differ in exactly one thing: whether the socket is read.

