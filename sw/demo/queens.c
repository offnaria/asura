// N queens with bit masks
#include "demo.h"
static int go(uint32_t all, uint32_t c, uint32_t l, uint32_t r) {
  if (c == all) return 1;
  int n = 0;
  for (uint32_t p = all & ~(c | l | r); p; ) { uint32_t b = p & -p; p ^= b; n += go(all, c | b, (l | b) << 1, (r | b) >> 1); }
  return n;
}
int main(void) { tic(); for (int n = 4; n <= 8; n++) printf("%d queens: %3d solutions\n", n, go((1u << n) - 1, 0, 0, 0)); toc(); return 0; }
