// Runs one Embench program many times on the host and reports core clock cycles per run.
// The core clock is calibrated next to every sample with a chain of dependent 3-cycle multiplications.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <x86intrin.h>
#include "support.h"
void initialise_board(void) {} void start_trigger(void) {} void stop_trigger(void) {}
static double core_per_tsc(void) {
  uint64_t x = 3, t0 = _rdtsc();
  for (int i = 0; i < 20000; i++) __asm__ volatile("imul %0,%0\n imul %0,%0\n imul %0,%0\n imul %0,%0\n imul %0,%0\n imul %0,%0\n imul %0,%0\n imul %0,%0\n" : "+r"(x));
  return 20000.0 * 8 * 3 / (double)(_rdtsc() - t0);
}
static int cmp(const void *a, const void *b) { double x = *(double *)a, y = *(double *)b; return x < y ? -1 : x > y; }
int main(void) {
  enum { N = 400 }; static double c[N]; volatile int r; int ok = 1;
  initialise_benchmark(); warm_caches(1);
  for (int i = 0; i < N; i++) { double f = core_per_tsc(); unsigned a; uint64_t t0 = __rdtscp(&a); r = benchmark(); uint64_t t1 = __rdtscp(&a); double g = core_per_tsc(); c[i] = (t1 - t0) * (f > g ? f : g); ok &= verify_benchmark(r); }
  qsort(c, N, sizeof *c, cmp);
  printf("min %.0f  p10 %.0f  median %.0f  ok %d\n", c[0], c[N/10], c[N/2], ok); return 0;
}
