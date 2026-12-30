/*
 *  harness.c -- runs the REAL firmware_4/app/store.c against the in-RAM NAND model.
 *
 *  This is not a model of the store: it links the patched store.c, crc32.c and the two stubs and calls the
 *  public API. Results are left in sim_results[] so a debugger can read them without any I/O:
 *
 *      sim_results[0] = number of values that follow, then (id, value) pairs.
 *  sim_main() then falls into an infinite loop, so a stop on sim_done() means "all tests ran".
 *
 *  Expected values are in the comment beside each rec() call.
 */
#include "store.h"
#include "crc32.h"
#include <string.h>

extern volatile uint32_t sim_fail_erase_block, sim_fail_program_page, sim_fail_all_erase;
extern volatile uint32_t sim_erases, sim_programs;
extern const uint8_t *sim_page(uint32_t page);

volatile uint32_t sim_results[64];
volatile uint32_t sim_nresults;
volatile uint32_t sim_done;

static uint8_t img_a[1700], img_b[1700], rd[1700];

static void rec(uint32_t id, uint32_t v)
{
    if (sim_nresults + 2u < 64u) { sim_results[sim_nresults++] = id; sim_results[sim_nresults++] = v; }
}

/* V3.6 R6: STORE_Begin() only PLANS (validate + alloc_run); the blocks a plan owns are erased by
   STORE_Tick(), one per call, and the firmware calls it once per pass of its loop (PROTO_PollCan(),
   after the frame drain). This harness is that loop, so it must tick as well: without a tick the
   upload stays in UP_PREP, STORE_Data() refuses a second page (rc 6) and STORE_End() refuses to
   commit (rc 6). One tick per data frame models "one block erased per loop pass". */
static int upload(uint8_t kind, uint8_t idx, const uint8_t *d, uint32_t len)
{
    uint32_t off;
    int rc = STORE_Begin(kind, idx, len, CRC32_Calc(d, len));

    if (rc) return rc;
    for (off = 0; off < len; off += 6u)
    {
        uint16_t n = (uint16_t)((len - off > 6u) ? 6u : (len - off));
        rc = STORE_Tick();                    /* V3.6 R6: the loop's prep step */
        if (rc == 9) return 9;
        rc = STORE_Data(d + off, n);
        if (rc) return rc;
    }
    while (STORE_Tick() == 1) { }             /* finish the plan, then commit */
    return STORE_End();
}

void sim_main(void)
{
    uint32_t i;
    int rc;

    sim_nresults = 0;
    for (i = 0; i < sizeof(img_a); i++) { img_a[i] = (uint8_t)(i * 31u + 7u); img_b[i] = (uint8_t)(i * 17u + 3u); }

    /* --- 1. blank device ------------------------------------------------------------- */
    rc = STORE_Init();                      rec(1, (uint32_t)rc);              /* want 0 */
    rec(2, STORE_ObjLen(STORE_FONT, 1));                                      /* want 0 */

    /* --- 2. write font slot 1 (object #1 of the failing pack) ------------------------- */
    rc = upload(STORE_FONT, 1, img_a, 1625); rec(3, (uint32_t)rc);            /* want 0 */
    rec(4, STORE_ObjLen(STORE_FONT, 1));                                      /* want 1625 */
    memset(rd, 0, sizeof(rd));
    rec(5, (uint32_t)STORE_ObjRead(STORE_FONT, 1, 0, rd, 1625));              /* want 0 */
    rec(6, (uint32_t)memcmp(rd, img_a, 1625));                                /* want 0 */
    rec(7, (uint32_t)memcmp(sim_page(128), img_a, 1625));                     /* want 0: it landed at 128 */

    /* --- 3. replace it: the new version must be served, the old bytes must survive ----- */
    rc = upload(STORE_FONT, 1, img_b, 1625); rec(8, (uint32_t)rc);            /* want 0 */
    memset(rd, 0, sizeof(rd));
    STORE_ObjRead(STORE_FONT, 1, 0, rd, 1625);
    rec(9, (uint32_t)memcmp(rd, img_b, 1625));                                /* want 0: new version */
    rec(10, (uint32_t)memcmp(sim_page(128), img_a, 1625));                    /* want 0: OLD bytes untouched */

    /* --- 4. a failed upload changes nothing ----------------------------------------- */
    /* V3.6 R6: STORE_Begin() only plans now, so it answers 0 here and the injected erase failure
       surfaces in STORE_Tick() as 9 (upload abandoned, nothing committed, nothing lost). */
    sim_fail_all_erase = 1;
    rc = STORE_Begin(STORE_BG, 0, 900, CRC32_Calc(img_a, 900));
    if (rc == 0) { do { rc = STORE_Tick(); } while (rc == 1); }               /* the erase is here */
    rec(11, (uint32_t)rc);                                                    /* want 9 */
    sim_fail_all_erase = 0;
    rec(12, STORE_ObjLen(STORE_BG, 0));                                       /* want 0 */
    memset(rd, 0, sizeof(rd));
    STORE_ObjRead(STORE_FONT, 1, 0, rd, 1625);
    rec(13, (uint32_t)memcmp(rd, img_b, 1625));                               /* want 0: font intact */

    /* --- 5. a CRC mismatch is refused, and again nothing changes --------------------- */
    rc = STORE_Begin(STORE_MAP, 0, 300, 0xDEADBEEFu);  rec(14, (uint32_t)rc); /* want 0 */
    while (STORE_Tick() == 1) { }                                             /* V3.6 R6: run the plan */
    for (i = 0; i < 300; i += 6) STORE_Data(img_a + i, 6);
    rec(15, (uint32_t)STORE_End());                                           /* want 5 */
    rec(16, STORE_ObjLen(STORE_MAP, 0));                                      /* want 0 */

    /* --- 6. abort after BEGIN: nothing committed, nothing lost ----------------------- */
    rc = STORE_Begin(STORE_ARROW, 0, 120, CRC32_Calc(img_a, 120)); rec(17, (uint32_t)rc); /* want 0 */
    STORE_Abort();
    rec(18, STORE_ObjLen(STORE_ARROW, 0));                                    /* want 0 */
    memset(rd, 0, sizeof(rd));
    STORE_ObjRead(STORE_FONT, 1, 0, rd, 1625);
    rec(19, (uint32_t)memcmp(rd, img_b, 1625));                               /* want 0: font intact */
    rec(20, sim_erases);                                                      /* op log: erases */
    rec(21, sim_programs);                                                    /* op log: programs */

    sim_done = 1;
    for (;;)
        ;                                     /* gdb: break here, then `x/48dw &sim_results` */
}

/* ---------------- minimal startup so the image is runnable under an emulator ---------------- */
extern uint32_t _estack, _sidata, _sdata, _edata, _sbss, _ebss;

void Reset_Handler(void)
{
    uint32_t *s = &_sidata, *d = &_sdata;

    while (d < &_edata) *d++ = *s++;
    for (d = &_sbss; d < &_ebss; d++) *d = 0;
    sim_main();
    for (;;)
        ;
}

__attribute__((section(".isr_vector"), used))
const void *sim_vectors[2] = { (const void *)&_estack, (const void *)Reset_Handler };
