# Internet access to the iCAN GUI (Cloudflare Tunnel)

Status: implemented 2026-11-xx, verified locally (auth gate + read-only gate).
Verified: `tools\bin\cloudflared.exe` 2026.10.7 (52.8 MB) is in place.

## Why not the cPanel hosting

`www.cognika.tech` is on Cloudflare (nameservers `fiona/shane.ns.cloudflare.com`) and
proxied to shared cPanel hosting. Shared hosting cannot host the live link:

| requirement | shared cPanel |
|---|---|
| agent holds a socket **into** the site | no inbound persistent connections |
| WebSocket upgrade for the browser | normally blocked by the Passenger/LiteSpeed proxy |
| long-poll > ~30-120 s | killed by `max_execution_time` / proxy timeout |
| background daemon for session state | processes are reaped |

What works is the opposite direction: **the workshop PC dials out**. Cloudflare terminates
TLS and (optionally) the login; nothing listens on your router.

```
Browser (anywhere)  --HTTPS-->  Cloudflare edge  <--outbound QUIC/HTTPS--  cloudflared.exe
                                                                                |
                                                                      127.0.0.1:8088
                                                                     icangui-web.ps1
                                                                                |
                                                             dongle COM port (auto) / <discovered>:8089|8090
```

## Quick tunnel (no account, try it in 2 minutes)

```powershell
# stop any local server first: it must be the protected instance that gets published
powershell -ExecutionPolicy Bypass -File tools\start-tunnel.ps1 -Quick
```

It generates a random password (`ican:xxxxxxxx`), starts the GUI with `-Auth` and
`-ReadOnly`, launches cloudflared, and prints

```
login          : ican / xxxxxxxx
mode           : READ-ONLY (no parameter writes from the internet)
PUBLIC URL     : https://something-random.trycloudflare.com
```

Open that URL from any phone/PC and log in with the printed credentials.
The URL dies when cloudflared stops, and changes on every run - fine for a test,
not for daily use.

## Named tunnel (stable hostname: gui.cognika.tech)

One-time, in this order (the first is an interactive browser login):

```powershell
cd D:\Projects\Autinor
.\tools\bin\cloudflared.exe tunnel login
.\tools\bin\cloudflared.exe tunnel create cognika-dongle
.\tools\bin\cloudflared.exe tunnel route dns cognika-dongle gui.cognika.tech
```

Then, every time you want it online:

```powershell
powershell -ExecutionPolicy Bypass -File tools\start-tunnel.ps1
```

The script writes `tools\out\cloudflared-config.yml` (ingress: `gui.cognika.tech` ->
`http://127.0.0.1:8088`, 404 for anything else), runs the tunnel, and logs to
`tools\out\cloudflared.log`. Progress and the printed password go to `tools\out\tunnel.txt`.

`tunnel route dns` creates the CNAME in Cloudflare automatically - do not add it by hand.

## Login: Cloudflare Access (recommended, free)

Zero Trust dashboard -> Access -> Applications -> Add a self-hosted application:

* Application domain: `gui.cognika.tech`
* Policy: allow, include -> **Emails -> your address** (add colleagues individually)
* Optional: one-time PIN by e-mail (no password to manage), or Google/Microsoft SSO

With Access in place nobody reaches `icangui-web.ps1` without an authenticated identity.
The `-Auth` password is the second lock, so a leaked tunnel URL alone is still useless.

## The `-Auth` and `-ReadOnly` switches

```powershell
powershell -ExecutionPolicy Bypass -File tools\icangui-web.ps1 -Auth 'user:pass' -ReadOnly -Dongle COM4 -BoardVia dongle
```

* `-Auth` - a **login page** (`/login`) with a session cookie, *not* HTTP Basic: the browser's
  own credential dialog (the "Windows popup") never appears, which was the complaint that led
  to this design. Verified flow:

  | request | answer |
  |---|---|
  | `GET /` without a session | `302 -> /login` |
  | `GET /login` | `200` form, no `WWW-Authenticate` |
  | `POST /login` wrong password | `200` + "wrong user or password" |
  | `POST /login` correct | `302 -> /` + `Set-Cookie: ican=…; HttpOnly; SameSite=Lax` (+ `Secure` behind https) |
  | `/api/*` without a session | `200 {"error":"not signed in"}` - JSON on purpose, a `401` would re-trigger the browser dialog |
  | `/logout` | clears the token, `302 -> /login` |

  Sessions last 12 h and live in memory, so restarting the server signs everybody out.
  HTTP Basic is still accepted, for `curl`/scripts.
* `-ReadOnly` - `/api/write` answers
  `{"ok":false,"error":"writes disabled on this link (started with -ReadOnly)"}`.
  The iCAN serial protocol has **no authentication**, so remote writes are the dangerous
  part; leave this on unless you are physically at the simulator.
* Both are off by default, so local use is unchanged.

## Security model

1. TLS everywhere (Cloudflare edge); cloudflared dials out, no inbound ports.
2. Cloudflare Access identity check in front of everything.
3. `-Auth` second factor at the application level.
4. `-ReadOnly` removes the write path unless explicitly enabled.
5. Revocation: stop cloudflared (or close its window) - the hostname goes dead instantly.
   Also delete the tunnel (`cloudflared tunnel delete cognika-dongle`) or the Access policy.
6. Never point a tunnel at a real lift with writes enabled. Read-only at most.

## Troubleshooting

| symptom | cause / fix |
|---|---|
| browser shows Cloudflare 1033 | tunnel process not running - check `tools\out\cloudflared.log` |
| 502 from the edge | local GUI not up: `netstat -ano | findstr :8088` |
| endless 401 | wrong `-Auth`; the password is printed in `tools\out\tunnel.txt` |
| `tunnel list` says not logged in | run `cloudflared tunnel login` again (browser) |
| quick tunnel URL never appears | it takes ~5-10 s; the script waits 30 s, then prints the log path |
| page loads but no data | dongle offline: `W?` on COM4, or the WiFi link dropped |
| `writes disabled` in the popup | expected with `-ReadOnly`; restart the server without it |

## Network findings at this site (measured 2026-11-04)

```
UDP Connectivity  region1.v2.argotunnel.com  FAIL  QUIC connection failed
TCP Connectivity  region1.v2.argotunnel.com  PASS  HTTP/2 connection successful
WARNING: Allow outbound QUIC traffic on port 7844 or use HTTP2.
```

* Outbound **UDP/7844 is blocked** here, so the default `--protocol auto` spends ~30 s
  retrying QUIC and never registers the tunnel (the public URL answers **HTTP 530**,
  Cloudflare error 1033 "origin unreachable").
  `start-tunnel.ps1` therefore defaults to **`-Protocol http2`** (TCP/443). If your firewall
  ever allows QUIC you can pass `-Protocol quic` for a little more throughput.
* The account-less **quick tunnel** (`-Quick`) depends on `api.trycloudflare.com`; in one
  attempt it returned `context deadline exceeded`, leaving no URL. Treat `-Quick` as a
  convenience only - the **named tunnel on `gui.cognika.tech` is the reliable path** and does
  not touch that API.
* Diagnostic: `HTTP 530` from the edge = connector not registered; check
  `tools\out\cloudflared.log` for `Registered tunnel connection` (TCP/http2) before blaming
  the local server.

## Root cause of "variables load, parameters fail" (fixed)

Not the network — **the page and the server were blocking each other**:

1. `/api/vars` forced a **live read of 320 blocks (~25 s)** whenever its buffer had been loaded
   from the snapshot file, i.e. on *every* page load. That call held the single-threaded HTTP
   server for 25 s.
2. `/api/params`, requested at the same moment, queued behind it, the tunnel gave up and answered
   **502**, and the page reported `read failed`. Variables appeared because their request was the
   one holding the server.
3. On top of that, `loadParams()` re-issued a live read (`refresh=1`) right after load, costing
   another ~4 s of blockage every time a page was opened.

Fixes (verified 2026-11-04):

| change | before | after |
|---|---|---|
| `/api/vars` serves the snapshot unless `refresh=1` | ~25 s live read on page load | **0.065 s** |
| `loadParams()` no longer auto-refreshes | extra ~4 s block per page load | **0.358 s** |
| `/api/status` | — | **0.040 s** |
| page `j()` retries 6 × 2 s | one 530 → `read failed` | `link lost - retry N/5`, then succeeds |

Live values are now an explicit action: the **Reload parameters / Reload variables** buttons pass
`refresh=1`. That is the only path that talks to the board, and it takes the seconds it takes.

Measured after the fix, through the public tunnel:

```
tunnel login try 1 -> 530
tunnel login try 2 -> 530
tunnel login try 3 -> 302      (retries absorbed the gaps)
tunnel GET /       -> 200 bytes=16121
```

## Residual: the link still blips

The connector still gets occasional `Connection terminated` events (HTTP/2 to the edge, since
UDP/7844 is blocked here). They last a few seconds and are now absorbed by the page's retries.
Note that earlier measurements of "16 registered / 17 terminated" were inflated by the test
scripts themselves restarting `cloudflared` between probes.

## Fallback when the tunnel hostname fails: the cPanel proxy

Measured 2026-11-05: `https://gui.cognika.tech` alternates between working and **Cloudflare
error 1033** ("configured as a Cloudflare Tunnel, unable to resolve it") because the HTTP/2
connector on this link is torn down every ~40 s (`UDP/7844` blocked, see the network findings
above). For that reason a small reverse proxy is published from the hosting account:

```
https://www.cognika.tech/gui/...   ->  public_html/gui/index.php  ->  https://gui.cognika.tech  ->  127.0.0.1:8088
```

Sources are kept in `cognika\cpanel\gui\` (`index.php`, `config.php`, `.htaccess`) and are
uploaded to `public_html/gui/`. `index.php` forwards the method, body, cookies and headers and
rewrites the GUI's absolute paths (`/api/…`, `/login`, `/logout`) so they stay under `/gui/`.
`/gui/__ping` reports whether the target answers, which separates "cPanel is fine, the tunnel
is down" from a proxy problem.

Verified: `GET https://www.cognika.tech/gui/api/status` → **200**, `/gui/__ping` → `ok:true`
with the board identity. Keep the connector healthy with
`tools\tunnel-watchdog.ps1 -HaConnections 4`.

### Why the page said "link lost" and the LCD menu stayed empty (proxy v1.3)

Measured 2026-11-05 from the workshop PC — the uplink is not just slow, it breaks bodies:

| test | result |
|---|---|
| TCP `1.1.1.1:443`, ICMP (80 ms), DF-ping 1472 B | fine — no MTU black hole, no loss |
| `https://www.cloudflare.com/cdn-cgi/trace` | timed out after 10 s |
| `GET /api/status`, straight to the tunnel | **502** from the edge after 18 s, 200 a second later |
| `GET /api/menu` (90 240 B), straight to the tunnel | **HTTP 200 carrying 4 733 of 90 240 bytes** |

So while the HTTP/2 stream dies the edge can answer 200 with a **truncated body**. The page
asked for `/api/menu`, received half a JSON document, `JSON.parse` threw, and the LCD tab
stayed empty — the same gap showed up as *link lost* in the status line.

A second, separate effect: the tunnel is **cold** until something uses it. The first request
after ~30 s of silence costs **~20 s**, and often dies with cloudflared's 16-byte plain-text
`error code: 502`; the request right after it answers in **~1 s**. Measured on `/api/params`:
`502` at 9.2 s, then `200` at 3.7 s; `200` at 21.6 s, then `200` at 1.3 s. Because the page's
first job after loading is reading the 18 KB parameter table, that cold start looked exactly
like "the page loads but no data arrives".

Three changes remove the failure mode:

- `icangui-web.ps1` gzips every answer over 2 KB when the caller sent `Accept-Encoding: gzip`:
  `/api/menu` leaves the PC as **16 685 instead of 90 240 bytes**.
- **Web mode** (`window.ICAN_WEB`, injected by the server when the request carries
  `X-Forwarded-*` / `CF-Connecting-IP` / `CF-Ray`, or forced with `-WebMode`): the page pings
  `/api/health` until the tunnel answers **before** asking for the parameter table, retries 12×
  instead of 6× (8× for the parameter page), and keeps pinging `/api/health` every 6 s so the
  stream never goes cold — an idle stream costs ~20 s on the next click. `/api/health` is tiny
  and touches no serial traffic.
- The proxy (v1.9) retries a failed GET **once** with 10 s per attempt — measured, the hosting
  kills PHP at ~20-25 s and Cloudflare then shows its own error page, so long retries are worse
  than none. Warm endpoints answer in 1-3 s. When both attempts fail it answers from its **last
  good copy** (`X-Proxy-Stale: 1`, plus `"stale":true,"staleAge":N` in the JSON, HTML cached only
  180 s, JSON 900 s) so the table fills and says *CACHED copy N s old* instead of staying empty.
  `/api/health` is never cached — the page uses it to decide whether the tunnel is really up.
  `Content-Encoding` is dropped because cURL has already decoded the body, and the cache key
  carries the proxy version so a deploy never serves the previous build's page.
- The watchdog now keeps **one** connector (`--ha-connections 1 --retries 10`), waits **12 s**
  (4 failed `/ready` checks 3 s apart) before restarting it, and — before restarting — asks the
  public hostname (`/api/health`) once: `/ready` reported 0 while the hostname still answered 200
  in the same second, and killing a working connector only added a cold start. With 4 connectors
  `/ready` answered 200 while individual streams were already dead — that is where the plain-text
  `error code: 502` came from: a healthy-looking tunnel that silently lost requests.

Verified through `https://www.cognika.tech/gui/`: `/gui/api/health` →
`{"ok":true,"gzip":true,"web":true,...}`, and the page carries `window.ICAN_WEB=1` with every
`'/api/…'` rewritten to `'/gui/api/…'`.



```powershell
powershell -ExecutionPolicy Bypass -File tools\stop-gui.ps1   # stop icangui-web.ps1 instances
Get-Process cloudflared | Stop-Process -Force                 # kill the tunnel
```

`taskkill /FI "WINDOWTITLE eq *icangui-web*"` does **not** work: the servers start minimised,
so their window title is just *Windows PowerShell*. Match on the command line instead.

