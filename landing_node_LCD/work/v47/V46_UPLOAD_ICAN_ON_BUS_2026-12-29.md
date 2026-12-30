# V4.6 BROADCAST batch: refuse when the iCAN controller is on the bus (2026-12-29)

## Symptom

`CREP map: NOT verified - exit 1 · no session ACCEPT from 50FF6C067587545010401867`, log:

```
 1 ms  SID trio -> 50FF6C067587545010401867 sid=1
205 ms  SID trio -> 56FF70067586534959411167 sid=2
281 ms  SID trio -> 39FF6B063139583344501243 sid=3
362 ms  WAKE: broadcast to 3 node(s) at 100 kbit/s
LINK 500 kbit/s … (rate confirmed)
1066 ms  OP_BATCH PING round=1  -> every node answers at 500 kbit/s - 3 node(s) on the bus
1617 ms  TARGET_SID -> 50FF6C… sid=1 ses=1 gen=1636     (then 1637, 1638)
10639 ms FAILED: no session ACCEPT from 50FF6C…
```

Everything up to the batch PING works (3 SIDs assigned, 3 batch answers at 500 kbit/s) and then the
one frame that opens the session is simply never answered.

## Cause: the iCAN controller was on the bus

The controller (iCan board) is a second box on the vertical pair and keeps **transmitting at
100 kbit/s** (0x010 floor / arrow / lantern, 0x023 door command, 0x02C / 0x02D landing-call LEDs,
0x024 / 0x031 car-panel LEDs) while the `'P'` wake moves the **nodes** to 500 kbit/s.  Every one of
those frames is a bus error inside the programming window, so the `TARGET_SID` answer is lost —
exactly the "session ACCEPT never comes" signature.  A V4.6 BROADCAST batch needs a **dedicated
bus**; with the controller powered it cannot work, and nothing in software can silence it (it is its
own board on the same pair).

## Fix — `tools\lcd-can-v46-upload.js`

* `onLine`: counts the **controller → node** ids (`CTL_IDS` = 0x010, 0x023, 0x024, 0x02C, 0x02D,
  0x031) into `ctlSeen`.  0x01D / 0x01E (door inputs) and 0x020 / 0x021 (car buttons) are
  **node-originated** (`ICAN_SendDoor`, `ICAN_SendButtonI`) and are deliberately **not** used, so a
  pressed car button can never look like the controller.  0x010 may also come from a car-display
  node, so it only counts when it **repeats** (≥ 2 in the scan).
* `doctorPreflight()` (already asks the doctor floor by floor at 100 kbit/s before the first upload
  frame): clears `ctlSeen`, and when controller frames were seen it **throws**:

  ```
  ERROR: the iCAN CONTROLLER is on this bus (0x010 x4, 0x023 x5, 0x02C x1, …  at 100 kbit/s) - a V4.6
  BROADCAST batch needs a DEDICATED bus: … Power the controller OFF (or unplug its CAN pair), then
  start again. Nothing was written to any node.
  ```

  `main()`'s catch prints it, closes the journal as failed and closes the attempt counter
  (`attOnWire` is false - no BEGIN2 was sent), so the next run is not blocked by "attempt counter
  status allocating".  Exit 1.
* The existing V4.6g check in the same function (a node older than V4.5 → refused) is unchanged and
  now runs after this one.

## Not the cause / what does not help

* The GUI's own links are not the problem: the board link is the dongle's **UART bridge (8089)** and
  the CAN link is its **SLCAN server (8090)**; the uploader takes the single SLCAN client and the
  shared upload lock (`Set-UploadLock`) keeps every other tool and the GUI's polls off the bus while
  a batch runs.  There is no port 8080 anywhere in the project (8088 = GUI, 8089 = UART bridge,
  8090 = SLCAN, 8092 = upload server).
* Disconnecting the **board link** (8089) would only stop the GUI from reading the iCAN's UART — the
  controller keeps transmitting on the CAN pair regardless.

## Verified

* `node --check tools\lcd-can-v46-upload.js` → OK.
* The controller ids the check keys on are the ones the doctor's watch always lists while the iCAN
  is powered: `0x010 x4 0x023 x5 0x0E0 x5 0x02C..0x037 x1 0x024 x1 0x031 x1 …` (watch reports of
  15:14 / 15:23 / 15:31 in this session).
* Live re-test pending: the dongle's SLCAN 8090 stopped answering again at 16:08
  (`socket: 192.168.1.52:8090 did not answer within 4 s`) → power-cycle the dongle, then run the
  CREP map upload **with the controller powered** → it must refuse with the message above; power the
  controller off and run again → the batch should open its session normally.
