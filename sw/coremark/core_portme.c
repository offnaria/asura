#include "coremark.h"
#include "core_portme.h"
#if VALIDATION_RUN
volatile ee_s32 seed1_volatile = 0x3415, seed2_volatile = 0x3415, seed3_volatile = 0x66;
#endif
#if PERFORMANCE_RUN
volatile ee_s32 seed1_volatile = 0x0, seed2_volatile = 0x0, seed3_volatile = 0x66;
#endif
volatile ee_s32 seed4_volatile = ITERATIONS;
volatile ee_s32 seed5_volatile = 0;
ee_u32 default_num_contexts = 1;
static uint64_t t0, t1, i0, i1;
void start_time(void) { i0 = rdinstret(); t0 = rdcycle(); }
void stop_time(void)  { t1 = rdcycle(); i1 = rdinstret(); }
CORE_TICKS get_time(void) { return t1 - t0; }
/* a nominal 1 GHz clock is used to turn cycles into seconds; the metric of interest is CoreMark/MHz */
secs_ret time_in_secs(CORE_TICKS ticks) { return (secs_ret)ticks / 1e9; }
void portable_init(core_portable *p, int *argc, char *argv[]) { p->portable_id = 1; }
void portable_fini(core_portable *p) {
  p->portable_id = 0;
  uint64_t c = t1 - t0, n = i1 - i0, it = ITERATIONS;
  printf("cycles/iter   : %lu\ninsts/iter    : %lu\nIPC           : %.3f\nCoreMark/MHz  : %.3f\n", c / it, n / it, (double)n / c, 1e6 * it / c);
}
