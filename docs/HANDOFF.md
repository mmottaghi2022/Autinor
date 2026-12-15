# Hand-off — iCAN dongle, web GUI and remote access

*Written 2026-11-04, end of the session that built the web GUI, the Cloudflare
tunnel and the caching/transport fixes.*

## 1. What exists now

| piece | where | state |
|---|---|---|
| **ESP32-S3 CAN dongle** | `firmware/can_dongle/` | SLCAN over USB + over TCP 8090, WiFi bridge (TCP 8089) that forwards the iCAN ASCII protocol to the board's UART, NVS WiFi credentials, CAN sniffer |
| **Web GUI** | `tools/icangui-web.ps1` | PowerShell HTTP server on `127.0.0.1:8088`: parameters, variables, live values, CAN tabs, click-to-write popup, login page, cache-first endpoints |
| **Remote access** | `tools/start-tunnel.ps1`, `start-all.ps1`, `tunnel-watchdog.ps1`, `setup-tunnel.ps1`, `stop-gui.ps1`, `run-tunnel.cmd`, `cf-api-setup.ps1` | Cloudflare named tunnel `cognika-dongle` → `https://gui.cognika.tech` |
| **Legacy / helpers** | `tools/icangui.ps1` (WinForms), `icanwrite.ps1` (CLI write), `icanwifi.ps1`, `param_desc.ps1`, `pdftext.ps1` | working |
| **Docs** | `docs/ican-serial-protocol.md`, `docs/ican-parameter-map.md`, `docs/internet-access.md`, this file | the protocol notes are the source of truth |

Live identifiers (do not re-create, they exist):

```
Cloudflare account : cbe3f549a89f99d36d1aa9d7eabf3e6e
zone               : cognika.tech  (30857b3bd87801506b9dd4fad14be4ef)
tunnel             : cognika-dongle  48476a57-7e4f-4412-a8e2-e27aa0c8da5b
public hostname    : gui.cognika.tech  -> CNAME 48476a57-….cfargotunnel.com (proxied)
dongle on the LAN  : discovered by tools\can\dongle-ip.ps1 (never hardcoded)  iCAN :8089 (ASCII params)  SLCAN :8090 (CAN)
board identity     : ICAN-V4.29 191025
USB dongle port    : COM4 (appears only while the USB cable is plugged in)
```

## 2. How to start / stop

```powershell
# GUI on the WiFi transport, writes enabled (scheduled task, survives shell/reboot)
schtasks /run  /tn ican-gui
schtasks /end  /tn ican-gui

# GUI from a shortcut / terminal (same thing, arguments are free-form)
D:\Projects\Autinor\tools\start-wifi-gui.cmd
D:\Projects\Autinor\tools\start-wifi-gui.cmd -Auth "ican:mehdi" -ReadOnly

# everything for internet exposure (GUI + connector + watchdog), read-only by default
powershell -ExecutionPolicy Bypass -File D:\Projects\Autinor\tools\start-tunnel.ps1 -Replace

# connector alone, with the flags that work on this link
D:\Projects\Autinor\tools\run-tunnel.cmd

# stop everything
powershell -ExecutionPolicy Bypass -File D:\Projects\Autinor\tools\stop-gui.ps1
Get-Process cloudflared | Stop-Process -Force
```

One-time Cloudflare setup (already done on this machine, `%USERPROFILE%\.cloudflared\cert.pem`
exists): `tools\setup-tunnel.ps1` runs `tunnel login` → `tunnel create` → `tunnel route dns`.

## 3. Access, credentials, switches

* Local page: `http://127.0.0.1:8088/` — the `ican-gui` task runs **without** `-Auth`, so no login.
* With `-Auth user:pass`: real **login page** (`/login`) + session cookie (12 h, in memory).
  HTTP Basic is still accepted for `curl`/scripts. Bookmark login:
  `http://127.0.0.1:8088/login?u=user&p=pass` (also works through the tunnel).
* `-ReadOnly`   → `/api/write` answers `writes disabled on this link`.
  **Always use it for anything internet-facing**: the iCAN protocol has no authentication.

## 4. Bugs found and fixed this session (the useful part)

1. **Every write failed with `not a number: []`** — `/api/write` read `$matches[2]` from a
   one-group regex, so the value was always `$null`. Fixed to `$matches[1]`.
2. **Number parsing was locale-dependent** — `[double]::TryParse` without a culture rejects
   `0.019` on a comma-decimal locale. Now `NumberStyles::Float` + `InvariantCulture`, and `,`
   is accepted too.
3. **"variables load, parameters fail"** — `/api/vars` forced a live read of 320 blocks (~25 s)
   on every page load; the server handles one connection at a time, so the parameters request
   queued behind it and the tunnel answered 502. `/api/vars` now serves the snapshot unless
   `refresh=1`.
4. **Same class of bug in the page** — `loadParams()` re-issued a live read after load (+4 s of
   blockage). Removed; live values are an explicit "Reload parameters".
5. **`/api/params` and `/api/vars` no longer probe the board** when they have a snapshot —
   probing cost seconds while the link was down (2.1 s → 0.29 s measured).
6. **Idle connector socket starved the server** — no `ReceiveTimeout` in the accept loop, so a
   socket opened by cloudflared blocked every other request (21 s → 502). Now 20 s + shutdown.
7. **The firmware drops idle TCP clients (~30 s)** — `Send-Frame` now reconnects once and
   resends instead of throwing "An established connection was aborted".
8. **`TcpClient.Connect` blocked ~20 s** on an unreachable dongle — bounded to 3 s.
9. **The browser credential popup** (HTTP Basic) replaced by the login page + session cookie;
   `/api/*` answers `{"error":"not signed in"}` (200, not 401) so no dialog can appear.
10. **Tunnel flags that actually work on this link**: `--protocol http2` (UDP/7844 blocked, no
    QUIC), `--edge-ip-version 4` (broken IPv6 path reset the tunnel every ~2 min),
    `--ha-connections 1` (with 2+ the edge routed requests to half-dead connectors → 502),
    `--metrics 127.0.0.1:20241` (the `/ready` signal the watchdog uses).
11. **Cloudflare support mis-diagnosed**: they said the tunnel did not exist and deleted the
    CNAME. CLI-created tunnels with local config are not listed on *Zero Trust → Connectors*.
    The record was restored with `cloudflared tunnel route dns cognika-dongle gui.cognika.tech`.


## 5. Open items, in priority order

1. **Firmware flash (optional, robustness only).** The source already contains the WiFi-bridge
   fixes (stale-USB-owner takeover after 5 s, `# closed: take|open` diagnostics, 30 s socket
   timeouts, clean `dongle_bridge_close()`), but the binary on the dongle predates them, so a
   WiFi session that starts while the USB side owned the UART is refused outright. WiFi
   read/write works today when no USB session is active; the flash mainly removes that corner.
   Toolchain: ESP-IDF **5.4** at `C:\Users\User\esp\esp-idf`, python env
   `C:\Users\User\.espressif\python_env\idf5.4_py3.12_env`.
   `export.bat` wrongly reports "python not installed"; use instead:

   ```powershell
   $py='C:\Users\User\.espressif\python_env\idf5.4_py3.12_env\Scripts\python.exe'
   $env:IDF_PATH='C:\Users\User\esp\esp-idf'
   $line = (& $py "$env:IDF_PATH\tools\idf_tools.py" export --format key-value) -match '^PATH='
   $env:PATH = ($line -replace '^PATH=','')
   cd D:\Projects\Autinor\firmware\can_dongle
   & $py "$env:IDF_PATH\tools\idf.py" build
   & $py "$env:IDF_PATH\tools\idf.py" -p COM4 flash
   ```
   (cmake 3.30.2, ninja 1.12.1, xtensa-esp-elf 14.2.0 all resolve through that export.)

2. **Tunnel churn.** The connector still loses its HTTP/2 control stream every 1–2 minutes
   (`Connection terminated … client disconnected`); Cloudflare answers 502/530/1033 during the
   gaps. `tools\tunnel-watchdog.ps1` restarts it ~8 s after `/ready` fails. Root cause is very
   likely ISP/DPI interference with long-lived TLS to Cloudflare. Two architectural fixes if it
   matters: a small VPS running the connector (PC dials out to it), or a polling relay on the
   cPanel hosting (short requests, no long-lived session).

3. **Cloudflare Access is not configured.** Add a Zero Trust self-hosted application for
   `gui.cognika.tech` with an e-mail policy; the `-Auth` password is then only the second lock.

4. **Rotate the cPanel/FTP password.** It sits in `cognika\cognika.txt` (git-ignored) and was
   pasted into a chat; nothing in the solution uses that account.

5. **DNS negative cache.** The router at `192.168.1.1` cached NXDOMAIN for `gui.cognika.tech`
   while the record was missing; `ipconfig /flushdns` does not clear it. Either reboot the
   router, set the PC's DNS to `1.1.1.1`, or wait ~30 min.

6. **CAN capture not automated yet.** The dongle sniffs fine over WiFi (339+ frames, 16 IDs
   seen: `0x010`, `0x01F`, `0x023`, `0x024`–`0x037` heartbeats, `0x03D` changing, `0x0B0`,
   `0x0E0` = the iCAN parameter block base). Next step: timestamped CSV capture, per-ID
   period/change analysis, then correlate `0x03D` with lift actions.

## 6. Verification checklist (60 seconds)

```powershell
# 1. is the GUI up, and on which transport?
curl.exe -s -u ican:mehdi http://127.0.0.1:8088/api/status
#    want "port":"<dongle-ip>:8089 (wifi)"  and  "identity":"ICAN-V4.29 191025"

# 2. fast, from cache (must be well under a second)
curl.exe -s -o NUL -w "%{http_code} %{time_total}s`n" -u ican:mehdi http://127.0.0.1:8088/api/params
curl.exe -s -o NUL -w "%{http_code} %{time_total}s`n" -u ican:mehdi http://127.0.0.1:8088/api/vars

# 3. live read from the board (~3 s, only when asked)
curl.exe -s -u ican:mehdi "http://127.0.0.1:8088/api/params?refresh=1" | Select-String ZARDE

# 4. a write: expect {"sent":4,...,"ok":true,"bytes":4}
curl.exe -s -u ican:mehdi "http://127.0.0.1:8088/api/write?name=ZARDE&value=0.019"

# 5. tunnel health
curl.exe -s http://127.0.0.1:20241/ready                          # want readyConnections >= 1
curl.exe -s https://gui.cognika.tech/ -o NUL -w "%{http_code}`n"  # 302 = up
```

## 7. Traps that cost hours this session (read before debugging)

* **Restarting the server does not reload the browser tab.** The page keeps running its old
  JavaScript; always hard-reload (`Ctrl+F5`) or open `/?v=<n>` after a change.
* **`taskkill /FI "WINDOWTITLE eq *icangui-web*"` finds nothing** — the servers start minimised,
  the window title is just *Windows PowerShell*. Use `tools\stop-gui.ps1` (matches the command
  line).
* **A form POST is not retried by the page**, which is why the login form now submits through
  `fetch()` with six attempts; a Cloudflare 502 mid-sign-in used to look like a dead site.
* **`/api/*` answers 200 with `{"error":…}`** on purpose — a 401 would bring the browser's
  credential dialog back.
* **Live reads are expensive** (several seconds, and they block the single-threaded server).
  Never call `refresh=1` from a page-load path.
* **`cloudflared` needs `--protocol http2` here**; with the default it spends 30 s failing QUIC
  dials and the URL answers 530 the whole time.
* **Long detached PowerShell jobs started from an automation shell can be reaped.** Start
  anything long-lived with `schtasks /run /tn ican-gui` (the GUI) or in a normal terminal
  (cloudflared).
* **The board's UART must stay wired** (dongle pads **21/22 = GPIO13/14** + GND). It is the
  dongle→board link for *both* transports; the USB cable only replaces the PC→dongle leg.
* **The dongle is USB-powered.** Unplugging USB to test the WiFi transport needs 5 V from
  somewhere else, or the dongle simply disappears.

## 8. File map added this session

```
tools/icangui-web.ps1        the web GUI (page + /api/*), login page, cache-first endpoints
tools/icanwrite.ps1          CLI parameter write (proves the frame format without the GUI)
tools/icanwifi.ps1           dongle WiFi provisioning from the command line
tools/start-wifi-gui.cmd     start the GUI on the WiFi transport (no click needed)
tools/start-gui.ps1/.cmd     start the GUI (local, desktop shortcut target)
tools/stop-gui.ps1           stop every GUI instance by command line
tools/start-tunnel.ps1       publish the GUI through Cloudflare (-Quick for a throwaway URL)
tools/setup-tunnel.ps1       one-time: login, create tunnel, route DNS
tools/start-all.ps1          GUI + connector + watchdog in one command
tools/tunnel-watchdog.ps1    restarts the connector when /ready fails
tools/run-tunnel.cmd         connector with the proven flags (double-clickable)
tools/cf-api-setup.ps1       headless alternative using a scoped Cloudflare API token
tools/build-firmware.cmd     ESP-IDF build wrapper for the dongle
docs/internet-access.md      tunnel: architecture, security model, measurements, root causes
docs/HANDOFF.md              this document
```

### Protocol facts worth keeping in one place

* Frame to the board: `02 38 30 AH AL D CS 03` — i.e. `'8' '0'` + 4 hex address + 2 hex data +
  checksum `(addr + data) & 0xFF`; reply `02 30 03` (`'0'`) = byte stored, silence = rejected.
* Block read: `'3' + 5-hex-address` → 32 hex chars (16 bytes) + `03`.
* Identity: `'5' '0'` → `ICAN-V4.29 191025`.
* Parameter area `0x00000–0x007FF` (writable), variables `0x00800–0x01BFF`.
* Over CAN the same ASCII protocol is tunnelled in 6-byte chunks via `0xF0` → `0x0F8`
  (`docs/ican-serial-protocol.md` §14.1); that is how VisuPC reaches the controller.

## 9. Session 2026-11-05: why the remote page stayed empty (and what fixed it)

The tunnel on this link is not merely slow, it **loses bodies and drops requests**; three
independent faults were measured and fixed (details and numbers in `docs/internet-access.md`,
§"Fallback when the tunnel hostname fails"):

| symptom the user saw | cause | fix |
|---|---|---|
| `Connect lost` in the status line | the 18 KB parameter read started on a *cold* tunnel: ~20 s, often killed with cloudflared's 16-byte `error code: 502` | page pings `/api/health` until the tunnel answers before the first big read; retries 12× (8× for params); `/api/health` pings every 6 s keep the stream warm |
| LCD menu tab stayed empty | `/api/menu` is 90 240 bytes and arrived **truncated at 4 733** while the HTTP/2 stream died, so `JSON.parse` threw | `Send-Http` gzips >2 KB when `Accept-Encoding: gzip` (90 240 → **16 685** on the wire) |
| tables sometimes empty / stale | origin read failed for a moment | proxy v1.6 retries 3× (30/25/25 s), otherwise answers the last good copy labelled `X-Proxy-Stale` / `"stale":true,"staleAge"`; the page then says *CACHED copy N s old* and re-reads once |
| intermittent `error code: 502` while `/ready` said 200 | `--ha-connections 4`: /ready answers 200 as long as *one* stream lives, so requests kept going to dead ones | watchdog now runs **one** connector (`--ha-connections 1 --retries 10`), waits 12 s, and only restarts after asking the public hostname (`/ready` also reported 0 while requests still worked — a restart then only added a cold start) |

New switch: `icangui-web.ps1 -WebMode` (auto-detected from `X-Forwarded-*` / `CF-Connecting-IP` /
`CF-Ray`) — gzip, warm-up, patience, and `window.ICAN_WEB=1` injected into the page. The page
itself is unchanged for the local case, and the base URL never moved.

Also: the search box now carries `autocomplete="off"` + `data-lpignore`/`data-1p-ignore` and is
cleared twice after load, because Chrome's password manager was typing the site login into
"filter name or address".

