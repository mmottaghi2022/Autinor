//
//  store.h -- the persistent side of the node: objects in NAND, described by a directory.
//
//  This is the ONE place content lives. proto.c writes through it, font/layout/map read from it, and
//  the menu edits a few fields. Nothing else touches NAND.
//
//  Power-cut safety: an upload writes into freshly allocated pages and keeps the old objects, then
//  STORE_End writes a new directory with a higher sequence number into the *other* directory block.
//  A cut at any point leaves the previous directory intact and readable.
//
#ifndef STORE_H
#define STORE_H

#include "app.h"

/* object kinds (the pack's object ids, §4 of docs\lcd-node-protocol.md) */
#define STORE_FONT          1      /* + slot   0..2   */
#define STORE_LAYOUT        2      /* + design 0..3   */
#define STORE_MAP           3
#define STORE_SET           4
#define STORE_ARROW         5      /* + arrow  0..2   */
#define STORE_BG            6      /* + design 0..3   */

/* ---- lifecycle ---------------------------------------------------------- */
int      STORE_Init(void);                       /* NAND up, directory parsed, map loaded  */
int      STORE_IsReady(void);                    /* a map + font 0 + the active design     */
uint8_t  STORE_ObjectMask(void);                 /* bit0 fonts, bit1 layout, bit2 map      */
void     STORE_DbgPrint(void);                   /* one diagnostic line on the debug UART  */

/* ---- upload session (proto.c drives this) ------------------------------- */
int      STORE_Begin(uint8_t kind, uint8_t index, uint32_t len, uint32_t crc);
/* For uploads whose CRC-32 cannot travel in BEGIN (OP_BEGIN2: the 8-byte frame carries kind + u32 length
   only). Call it right before STORE_End; it is ignored when no upload is open. */
void     STORE_SetExpectedCrc(uint32_t crc);
int      STORE_Data(const uint8_t *buf, uint16_t len);
/* V3.6 R6: advance an upload's preparation by AT MOST ONE NAND block erase.
 *
 * STORE_Begin() only plans (validate + alloc_run); it no longer erases. The blocks the plan owns are
 * erased here, one per call, so no frame handler can block the CAN receive path for more than one
 * erase. Called from exactly one place - PROTO_PollCan(), after the frame drain - so every loop that
 * can receive a frame also advances the plan (main, menu and demo alike).
 *
 * 1 = one block erased, 0 = nothing to do (idle, or the plan is complete),
 * 9 = the erase failed and the upload was abandoned (nothing committed, nothing lost). */
int      STORE_Tick(void);
int      STORE_End(void);                        /* commit: write the new directory        */
void     STORE_Abort(void);
int      STORE_Wipe(void);                       /* V2.51: drop every object (recovery)     */
uint32_t STORE_Uploaded(void);                   /* V2.55: bytes of the open object accepted */
uint8_t  STORE_UploadOpen(void);                  /* V2.55: is an object being received?      */
uint8_t  STORE_Busy(void);
/* V2.8: 2 KB render scratch (the upload buffer), NULL while an upload is open - see store.c */
uint8_t *STORE_RenderScratch(void);

/* ---- reading (the renderer) --------------------------------------------- */
uint32_t STORE_ObjLen(uint8_t kind, uint8_t index);
int      STORE_ObjRead(uint8_t kind, uint8_t index, uint32_t off, uint8_t *buf, uint16_t len);
/* stream an object straight into the panel (backgrounds) */
int      STORE_ObjToLCD(uint8_t kind, uint8_t index, uint32_t off, uint32_t len);

/* V2.28: the boot audit. Reads the first bytes of every object the renderer needs (fonts 0-8, layouts 0-3,
   MAP1, SET1, arrows 0-2, BGD1 0-3) and prints what is really there. Until now the firmware started blind:
   "content: ok" only meant a map and font 0 existed, so a picture slot holding FAT debris looked exactly
   like a design with no picture, and the panel was simply black (or a flat colour). Two short lines at
   boot now say which component is missing or has the wrong magic. */
void     STORE_PackCheck(void);
/* V2.28: bit0..3 = BGD1 slot 0..3 is a picture the renderer can paint. IDENT puts these in bits 3..6 of its
   object-mask byte, so a host can ask "does design 0 have a picture?" over the protocol instead of guessing
   from a console line. */
uint8_t  STORE_PicMask(void);

/* ---- the CREP map, kept in RAM and persisted as the MAP1 object --------- */
uint8_t  STORE_MapCount(void);
int      STORE_MapGet(uint8_t row, uint8_t *crep, uint8_t *design, char *text, uint8_t maxLen);
int      STORE_MapSet(uint8_t row, uint8_t crep, uint8_t design, const char *text);
int      STORE_MapFind(uint8_t crep, uint8_t *design, const char **text);
int      STORE_MapSave(void);                    /* fold the RAM map back into a MAP1 object */

#endif /* STORE_H */
