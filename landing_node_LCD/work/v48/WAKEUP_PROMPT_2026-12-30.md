You are picking up the Autinor "LCD node" project in d:\Projects\Autinor\landing_node_LCD
(workspace root) with the sister repo dir D:\Projects\Autinor.

V5.0 MILESTONE — two jobs, in this order (the operator named them):

  1) SIZING AND RENDER — draw only the glyph: correct spacing between two digits, no box behind the
     number, arrows without a frame.
  2) DATA ACK BYTE LENGTH — the accepted-frame count is ONE byte today (`accepted & 0xFF`), so a gate
     above 256 frames is unverifiable and the uploader clamps at 4x (256).  Make it unambiguous past
     256 (16-bit count) -> bigger gates -> faster transfer.

FIRST read, in this order:
  1. work\v48\V50_FIRMWARE_MILESTONE.md      (the milestone: design, files, tests T1..T12)
  2. work\v47\GLYPH_RENDER_V46_REPORT.md      (how glyphs/arrows are rendered today, with file:line)
  3. work\v47\HANDOFF_WAKEUP_2026-12-28.md    (§ "JOB 1" — the ACK-byte job as first written)
  4. work\v47\WAKEUP_PROMPT_2026-12-28.md     (the must-keep-working list)
Treat every claim as unverified until you see it in a file or a fresh log — the user insists on proof
from files/logs, no hand-waving.

Facts to start from (verified 2026-12-30):
  * font cell: ONE cw x ch per slot (`font.c:56-83`, `app.h:1112`), advance `(cw + spacing) * scale`
    (`layout.c:441-452`); `spacing` lives only in LYT2 (p[16]); text with `bg != 255` gets a filled
    box behind it (`layout.c:428-439`); `ARR1` is stretched into the element box (`layout.c:531-553`);
    the designer makes `cellW = widest glyph ink + 2` and centres the ink in it (`index.html:366-372,
    420-433`) — that is the wrong digit spacing; its PNG threshold `alpha>100 && lum>40` turns a light
    background into ink (the arrow "box") (`index.html:1976-1995`).
  * DATA progress ACK = `ack_for(OP_DATA, 0, (STORE_Uploaded()/6) & 0xFF)` (`proto.c:939-946`) every
    `DATA_ACK_EVERY 64`; the ACK identity block is `[op, floor, tag]` in d2..d7 (`ack_for`,
    `proto.c:502-526`, block filled at `:507-512`) -> d3 can carry the count's HIGH byte for DATA ACKs
    only; old hosts read `detail` and ignore d3 (`tools/v46-core.js:130-135`). The HIGH byte must come
    from `STORE_Uploaded()/6` (`uint32_t`) - `s_seqExpect` is masked to 8 bits (`proto.c:939`). The two
    call sites are the periodic ACK (`:945`) and the duplicate ACK (`:913`, `want` at `:892`).

Must keep working: V4.4 sequential upload (tools\lcd-can-v44-upload.js), the answer slots
(RESP_SLOT_MS 3, slotted_send()/ack_for()), the attempt counter (tools\v44-attempt.js), the V4.6c
rate fix s_rates[0] = { 36, 6, 1, 100 } (do NOT revert), the V4.6g uploader pre-flight and the
dedicated-bus check (work\v47\V46_UPLOAD_ICAN_ON_BUS_2026-12-29.md).

Before changing anything, re-run the host tests: work\v36\host\v46-batch.test.js, v46-core,
v46-journal, v44-attempt, v44-batch-plan, v44-core, v44-server-mock (v44-gui-model L12 is a known
pre-existing failure).

After the firmware change rebuild the image per firmware_4\VERSION.md (size + SHA-256 there) and
flash the bench node.
