# V3.6 R6 — combined receive-service timing

Phase C of the brief: NAND erase and CAN TX are **not** evaluated separately here. Every figure
is labelled **[S]** source · **[C]** calculated · **[E]** estimate · **[U]** needs the bench.

## 1. Frame duration (re-derived, not assumed)

Standard 11-bit-ID data frame, DLC 8 — the only frame shape this protocol uses:

```
SOF1 + ID11 + RTR1 + IDE1 + r0 1 + DLC4 + data64 + CRC15 + CRCdel1 + ACK1 + ACKdel1 + EOF7 + IFS3
                                                                           = 111 bits [C]
worst-case bit stuffing (+1 after every 4 identical bits)                  = 130 bits [C]
```

| rate | nominal | worst |
|---|---|---|
| **500 kbit/s** | **222 µs** | **260 µs** |
| **100 kbit/s** | **1.11 ms** | **1.30 ms** |

Ring capacity is 31 usable slots (`ican_ring.h:58`), plus the 3-deep hardware FIFO0 which is
*not* classified and is therefore counted only as reserve:

| rate | ring window (31 × nominal) | worst (31 × 260/1300 µs) | + FIFO0 reserve |
|---|---|---|---|
| 500 kbit/s | **6.89 ms** | **8.06 ms** | +0.78 ms |
| 100 kbit/s | 34.4 ms | 40.3 ms | +3.9 ms |

The brief's table (1.11/1.30 ms, 31 slots, 40.3/8.1 ms) **verifies**: the only correction is
that 6.89 ms is the nominal 500 kbit/s window; 8.06 ms is the worst case.

## 2. What can happen between two ring drains (one pass)

| element | 500 kbit/s | 100 kbit/s | source |
|---|---|---|---|
| drain ≤31 frames, handler cost 3-10 µs each | 0.10-0.31 ms | same (CPU-bound) | [C] from `handle_frame` |
| ≤2 progress acks × the **new** mailbox budget | **0.52 ms** | 2.60 ms | `ican.c:703-710` [C] |
| **one** `STORE_Tick()` erase | **1.67-3.50 ms** | same | `nand.c:335` [C] |
| `session_tick` + `discovery_tick` + ring bookkeeping | <0.05 ms | same | [S] |
| `read_tick` (6 chunks) if a READ was armed *before* the upload | ≤0.60 ms | same | [C] `proto.c:306-355` |
| `USB_Poll` + `UIO_Poll` | ≈0.20 ms | same | [E] |
| RX ISR steals (16 frames × ~10 µs) | ≈0.16 ms | same | [E] |
| **worst single pass** | **≈5.3 ms** | ≈6.6 ms | [C] |
| **typical pass** (one erase + nothing else) | **≈3.6 ms** | ≈4.0 ms | [C] |

A READ cannot *start* during an upload (`proto.c:767` refuses when `s_xferOn`), so the
`read_tick` row is only reachable for a read armed before the first DATA.

## 3. The bound and its margin

| | 500 kbit/s | 100 kbit/s |
|---|---|---|
| worst pass | 5.3 ms | 6.6 ms |
| ring window, nominal | 6.89 ms | 34.4 ms |
| **margin, nominal** | **1.6 ms (23 %)** | 27.8 ms |
| ring window, worst case | 8.06 ms | 40.3 ms |
| **margin, worst case** | **2.8 ms (34 %)** | 33.7 ms |
| + FIFO0 reserve | +0.78 ms | +3.9 ms |

**Bound: at 500 kbit/s no pass can keep the ring unserviced for more than ≈5.3 ms, against a
6.89 ms nominal window — a 23 % margin in the pessimistic case and 34 % on the worst-case frame
length.** The dominant term is the single erase (3.5 ms of the 5.3); everything else, including
the *new* TX bound, is under 0.6 ms.

Before R6 the same pass contained ten erases (26.3 ms) and up to 8.8 ms of TX spin: 35 ms
against 6.9 ms, i.e. the ring cycled five times over while the node was deaf.

## 4. What is *not* proven

* Every duration above is **derived from source** (loop iterations, bit counts) — **none is
  measured [U]**. The erase in particular is a blind delay (`nand.c:57-59`: R/B does not read
  back), so its real duration depends on the fitted part, which is **not identified** by the
  firmware (`nand.c:120`).
* The margin assumes the defined envelope: **one upload in progress, no other node streaming
  DATA at the same time**. A second host flooding `0x2A0` DATA would consume ring slots
  regardless of the node's scheduling, and no bound can cover that.
* The 0.2 ms USB/UIO and 10 µs ISR figures are estimates, not measurements.
* **Measurement required:** `eraseMaxUs`, `drainMaxUs` and `ringHighWater` on the bench (see the
  implementation report §5). Until then this is a documented *calculated* bound, not a measured
  one — the brief's acceptance requirement is met in the "documented safe bound" sense, and the
  exact measurement is named rather than implied.

## 5. Why a cache is still not needed

The investigation documents concluded architecture A (no cache) is sufficient *if* the pass is
bounded. R6 makes that true by construction: the only unbounded term was the erase loop, and it
is now one block per pass. The 15 spare ring slots absorb the remaining 5.3 ms with room to
spare; a cache would only hide a future unbounded path, which is exactly what R6 removed.
