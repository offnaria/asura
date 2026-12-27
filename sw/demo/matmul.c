// dense matrix product in double precision, blocked by hand-written unrolling left to the compiler
#include "demo.h"
enum { N = 40 }; static double a[N][N], b[N][N], c[N][N];
int main(void) {
  for (int i = 0; i < N; i++) for (int j = 0; j < N; j++) { a[i][j] = (i * 7 + j) % 11; b[i][j] = (i + j * 5) % 13; }
  tic(); for (int i = 0; i < N; i++) for (int k = 0; k < N; k++) { double x = a[i][k]; for (int j = 0; j < N; j++) c[i][j] += x * b[k][j]; }
  uint64_t cy = rdcycle() - t_c; double tr = 0; for (int i = 0; i < N; i++) tr += c[i][i];
  printf("%d x %d matrices, trace of the product %.1f\n%.2f floating-point operations per cycle\n", N, N, tr, 2.0 * N * N * N / (double)cy); toc(); return 0;
}
