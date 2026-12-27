// Mandelbrot set in double precision
#include "demo.h"
int main(void) {
  tic(); static char ln[56];
  for (int y = 0; y < 18; y++) {
    for (int x = 0; x < 48; x++) {
      double cr = x * (3.0 / 48) - 2.15, ci = y * (2.3 / 17) - 1.15, a = 0, b = 0; int k = 0;
      for (; k < 60; k++) { double p = a * a, q = b * b; if (p + q > 4) break; b = 2 * a * b + ci; a = p - q + cr; }
      ln[x] = " .:-=+*#%@"[k == 60 ? 9 : k > 24 ? 8 : k > 14 ? 7 : k > 10 ? 6 : k > 7 ? 5 : k > 5 ? 4 : k > 4 ? 3 : k > 3 ? 2 : k > 2 ? 1 : 0];
    }
    ln[48] = 0; printf("%s\n", ln);
  }
  toc(); return 0;
}
