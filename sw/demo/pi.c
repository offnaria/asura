// digits of pi with the spigot algorithm (integer division all the way)
#include "demo.h"
enum { DIG = 160, LEN = DIG * 14 / 4 + 1 };
static int32_t f[LEN + 1]; static char out[DIG + 8]; static int n;
int main(void) {
  tic();
  int c = LEN - 1, d = 0, e = 0;
  for (int i = 0; i < LEN; i++) f[i] = 2000;
  for (; c > 14; c -= 14, e = d % 10000) {
    int b = c; d = 0;
    for (;;) { d += f[b] * 10000; int g = 2 * b - 1; f[b] = d % g; d /= g; if (!--b) break; d *= b; }
    int v = e + d / 10000; for (int k = 1000; k; k /= 10) out[n++] = '0' + v / k % 10;
  }
  printf("pi = %c.", out[0]); for (int i = 1; i < n; i++) { if (i % 50 == 1) printf("\n  "); printf("%c", out[i]); }
  toc(); return 0;
}
