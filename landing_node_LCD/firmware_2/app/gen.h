//
//  gen.h -- how the node decides that a TARGET frame belongs to a NEWER transaction than the last one it
//  accepted. One expression, in one place, because getting it wrong does one of two expensive things:
//  it reopens an old session (a replay of an earlier transfer) or it refuses a legitimate one for ever.
//
//  The generation is a 16-bit serial number chosen by the host and PERSISTED in the settings page, so a
//  reboot does not reset the window (that was the V3.0 hole: `s_lastGen` lived in RAM, so after a power cut
//  any non-zero generation was "newer" and a two-day-old TARGET reopened a session).
//
//  V3.2: the comparison is written with UNSIGNED arithmetic only. V3.1 wrote `(int16_t)(uint16_t)(n - o) > 0`
//  ("signed difference"), which is the idiom everybody uses and which is not actually portable: converting a
//  value above 32767 to int16_t is implementation-defined in C99/C11 and may raise a signal. It happened to
//  work on GCC/ARM, but "happens to work on our compiler" is not a property to build a replay defence on.
//
//      GEN_Newer(n, o)  ==  (d != 0) && (d < 0x8000)      where d = (uint16_t)(n - o)
//
//  Unsigned subtraction wraps by definition, so `d` is the modular advance with no cast and no assumption:
//
//      accepted   d = 1     .. 32 767     the host walks forward, one transaction at a time
//      rejected   d = 0                    the same transaction - a replayed TARGET
//      rejected   d = 32 768 .. 65 535     half way or more round: ambiguous, so refused
//      wraps      o = 0xFFFF, n = 0x0001   d = 2: accepted
//      rejected   n = 0                    "never targeted"; a host must start at 1
//
//  Why not `<`: the counter wraps, and `<` would then refuse every TARGET for ever, silently, on a board
//  that cannot be re-flashed over the network. Why refuse the half-window: d = 32 768 is the same distance
//  forwards and backwards, so no answer is correct; refusing it (SES_STALE_GEN) tells a host that jumped
//  that far that it has lost track instead of guessing which way it meant to go.
//
//  V3.0 compared 8-bit generations with the signed-difference rule (window 1..127) and spent a whole TARGET
//  byte on it. Widening to 16 bits costs no frame byte at all: TARGET already had d6..d7, and `op` moved into
//  bit 7 of the session id (ids are 1..127, bit 7 is free).
//  See docs/stage3-discovery-and-generation.md §2.
//
#ifndef GEN_H
#define GEN_H

#include <stdint.h>

#define GEN_WINDOW      32767U      /* the largest advance that is unambiguous            */
#define GEN_AMBIGUOUS   32768U       /* exactly half way round: refused, never guessed at */

/* 1 when `n` is strictly newer than `o` and inside the unambiguous window. */
static inline int GEN_Newer(uint16_t n, uint16_t o)
{
    uint16_t d = (uint16_t)(n - o);          /* defined to wrap: no signed cast, no UB/IDB */

    return (int)(d != 0U && d < (uint16_t)GEN_AMBIGUOUS);
}

/* 0 is reserved for "this node has never been targeted" and can never be a transaction. */
static inline int GEN_Usable(uint16_t n)
{
    return n != 0U;
}

#endif /* GEN_H */

