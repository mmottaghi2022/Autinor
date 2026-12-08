/*
 *  semihost.c -- run a HOST-SIDE TEST on QEMU's mps2-an385 and return its exit code.
 *
 *  This machine has no x86 C compiler, but it has arm-none-eabi-gcc and qemu-system-arm, so the plain
 *  host tests (printf + return code, nothing else) are executed on the Cortex-M3 the firmware targets.
 *  Nothing here is part of the firmware: it is the smallest possible "operating system" for a test -
 *  a vector table, a reset handler that copies .data and clears .bss, SYS_WRITE0 for stdout and
 *  SYS_EXIT_EXTENDED so that the test's return value becomes QEMU's exit status.
 *
 *      qemu-system-arm -M mps2-an385 -semihosting-config enable=on,target=native -kernel test.elf
 *
 *  Exit status: the test's own return value (0 = pass). 99 = the core faulted, which for a pure integer
 *  test means the test itself is broken (a wild pointer, a stack overflow) - not a firmware result.
 */

#include <stdint.h>
#include <string.h>

extern uint32_t _estack, _sidata, _sdata, _edata, _sbss, _ebss;
extern int main(void);

static int semihost(int op, void *arg)
{
    register int r0 __asm__("r0") = op;
    register void *r1 __asm__("r1") = arg;
    __asm__ volatile ("bkpt 0xAB" : "+r"(r0) : "r"(r1) : "memory");
    return r0;
}

#define SYS_WRITE0   0x04
#define SYS_EXIT_EXT 0x20

void _exit(int rc);

/* newlib reaches this through printf -> _write_r -> _write */
int _write(int fd, const char *buf, int len)
{
    static char line[512];

    (void)fd;
    if (len <= 0)
        return 0;
    if (len > (int)sizeof line - 1)
        len = (int)sizeof line - 1;
    memcpy(line, buf, (size_t)len);
    line[len] = 0;
    semihost(SYS_WRITE0, line);
    return len;
}

/* QEMU's target=native maps the subcode of ADP_Stopped_ApplicationExit onto its own exit status. */
void _exit(int rc)
{
    struct { uint32_t reason, subcode; } blk;

    blk.reason  = 0x20026u;
    blk.subcode = (uint32_t)rc;
    semihost(SYS_EXIT_EXT, &blk);
    for (;;) { }
}

int _getpid(void) { return 1; }
int _kill(int pid, int sig) { (void)pid; (void)sig; return -1; }

/* A bump allocator: printf may allocate a stdio buffer once. */
static char     heap[64 * 1024];
static unsigned heapUsed;

void *_sbrk(int incr)
{
    unsigned want = (unsigned)incr;
    void *p;

    if (heapUsed + want > sizeof heap)
        return (void *)-1;
    p = &heap[heapUsed];
    heapUsed += want;
    return p;
}

void FAULT_Handler(void)
{
    static const char msg[] = "  FAULT: the core took an exception - the test itself is broken\n";
    semihost(SYS_WRITE0, (void *)msg);
    _exit(99);
    for (;;) { }
}

void Reset_Handler(void)
{
    uint32_t *src = &_sidata, *dst;
    int rc;

    for (dst = &_sdata; dst < &_edata; )
        *dst++ = *src++;
    for (dst = &_sbss; dst < &_ebss; )
        *dst++ = 0;

    rc = main();
    _exit(rc);
    for (;;) { }
}

/* 16 entries: SP, reset, and every exception pointed at the fault reporter. */
__attribute__((section(".isr_vector"), used))
static const void *const vectors[16] = {
    (const void *)&_estack, (const void *)Reset_Handler,
    (const void *)FAULT_Handler, (const void *)FAULT_Handler,
    (const void *)FAULT_Handler, (const void *)FAULT_Handler,
    (const void *)FAULT_Handler, (const void *)FAULT_Handler,
    (const void *)FAULT_Handler, (const void *)FAULT_Handler,
    (const void *)FAULT_Handler, (const void *)FAULT_Handler,
    (const void *)FAULT_Handler, (const void *)FAULT_Handler,
    (const void *)FAULT_Handler, (const void *)FAULT_Handler
};
