# Dongle gateway — one place for every board exchange, with self-repair (2026-12-29)

## The failure that started it

While testing the identification API (11:19) the GUI stopped talking to the board:

```
/api/connect → "wifi link: ... Unable to write data ... existing connection was forcibly closed"
ping 192.168.1.52  OK        tcp 8090 open     tcp 8089: accepts, then 0 bytes and RST on write
```

The dongle's Wi-Fi bridge (`firmware\can_dongle_v2\main\wifi_bridge.c`, `serve_client`) serves **one
client at a time** (backlog 1) and closes the client if it cannot take the UART
(`# closed: take ...` / `# closed: open ...`).  Two things went wrong together:

1. the dongle's bridge got wedged — it accepted the socket, sent nothing and reset on the first
   write; the reset button on the dongle did not clear it, a **power cycle** did;
2. the GUI kept the dead socket object in `$script:Board`: `Get-BoardLink` returns true whenever
   `$script:Board` is set, so every route kept writing into a dead socket with no way back — the GUI
   looked dead until it was restarted.

Also: opening **TCP 8090 and closing it without `C\r`** leaves the dongle holding the CAN channel
(it is the documented way to wedge it — never do that from a probe).

## The gateway

All board traffic already went through one pair of functions — `Send-Frame` / `Read-Frame` — they
are now the gateway and watch the link:

* **`Repair-BoardLink`** (new): throttled to one attempt every 3 s — `Close-Board` (which now also
  `Shutdown(Both)`s the TCP client so the dongle sees the client leave) then `Get-BoardLink` again
  (USB dongle bridge if Windows sees it, otherwise the dongle's Wi-Fi 8089).
* **`Send-Frame`**: the write is in a `try`; on an error it sets `$script:BoardErr`, calls
  `Repair-BoardLink` and sends **the same frame once more** on the new link (2 attempts).
* **`Read-Frame`**: a read timeout is normal (the UART is quiet), anything else ("forcibly closed",
  "aborted", "reset") marks the socket dead → `Repair-BoardLink` at once.
* `$script:BoardLastOk` = time of the last successful write, `$script:BoardRepairs` = how many times
  the gateway reopened the link; `/api/status` reports them as `linkOk`, `linkAgeMs`, `linkRepairs`.

So a dongle reset / Wi-Fi drop now heals on the next exchange instead of needing a GUI restart —
and if the dongle itself is wedged (no answer after the reopen) the routes degrade to
"no board link" until a power cycle brings it back.

## Measured

* 11:34, after the dongle power cycle: `8089 identify → ICAN-V4.29 191025` (19 B), GUI reconnected.
* identification end-to-end (11:35): board serial `123456` → invalid → `needs_form` → `POST
  /api/ident/save` with `C09948` + form + `write_board:true` → serial written to 0x3E0
  (`/api/serial` reads `C09948`), record in SQLite, `/api/ident` now `valid:true, known:true`,
  `/api/connect` `needs_identification:false`.
* `/api/ident/list` returned `[]` before the record existed and PowerShell turned the empty JSON
  array into `$null` (reported as "the SQLite list failed") — the helper now returns
  `{ok, boards:[...]}`.
