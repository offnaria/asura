// Embench glue: measure cycles and instructions of the timed region
#include "rt.h"
static uint64_t c0, i0, c1, i1;
void initialise_board(void) {}
void start_trigger(void) { asm volatile("fence"); i0 = rdinstret(); c0 = rdcycle(); }
void stop_trigger(void)  { c1 = rdcycle(); i1 = rdinstret(); printf("RESULT cycles=%lu insts=%lu\n", c1 - c0, i1 - i0); }
int __assert_func(const char *f, int l, const char *fn, const char *e) { printf("assert %s:%d\n", f, l); exit(98); }
void __assert_no_args(void) { exit(97); }
void __assert_fail(const char *e, const char *f, unsigned l, const char *fn) { printf("assert %s:%d\n", f, l); exit(96); }
const char _ctype_[257] = {0,32,32,32,32,32,32,32,32,32,40,40,40,40,40,32,32,32,32,32,32,32,32,32,32,32,32,32,32,32,32,32,32,-120,16,16,16,16,16,16,16,16,16,16,16,16,16,16,16,4,4,4,4,4,4,4,4,4,4,16,16,16,16,16,16,16,65,65,65,65,65,65,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,16,16,16,16,16,16,66,66,66,66,66,66,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,16,16,16,16,32,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0};
// slre needs one more string function than sw/common/rt.c offers
#include <stddef.h>
char *strchr(const char *s, int c) { for (;; s++) { if (*s == (char)c) return (char *)s; if (!*s) return NULL; } }
