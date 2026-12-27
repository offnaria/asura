#include <stdint.h>
#include <stdio.h>
#include <time.h>
int main(void) { struct timespec a, b; double best = 0; for (int k = 0; k < 40; k++) { uint64_t x = 3; clock_gettime(CLOCK_MONOTONIC, &a);
  for (int i = 0; i < 1000000; i++) __asm__ volatile("imul %0,%0\n imul %0,%0\n imul %0,%0\n imul %0,%0\n" : "+r"(x));
  clock_gettime(CLOCK_MONOTONIC, &b); double f = 12e6 / ((b.tv_sec - a.tv_sec) * 1e9 + (b.tv_nsec - a.tv_nsec)) * 1e3; if (f > best) best = f; } printf("%.0f\n", best); return 0; }
