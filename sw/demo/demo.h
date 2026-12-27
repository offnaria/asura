#pragma once
#include "rt.h"
static uint64_t t_c, t_i;
static inline void tic(void) { t_i = rdinstret(); t_c = rdcycle(); }
static inline void toc(void) { uint64_t c = rdcycle() - t_c, i = rdinstret() - t_i; printf("\n%lu instructions in %lu cycles, IPC %.2f\n", i, c, (double)i / (double)c); }
static uint32_t rs = 2463534242u;
static inline uint32_t rnd(void) { rs ^= rs << 13; rs ^= rs >> 17; rs ^= rs << 5; return rs; }
