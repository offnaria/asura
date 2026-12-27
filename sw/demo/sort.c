// quicksort of pseudo-random numbers, then a check
#include "demo.h"
enum { N = 3000 }; static int a[N];
static void qs(int *l, int *r) {
  while (r - l > 12) { int p = l[(r - l) / 2], *i = l, *j = r - 1; for (;;) { while (*i < p) i++; while (p < *j) j--; if (i >= j) break; int t = *i; *i++ = *j; *j-- = t; } if (i - l < r - i) { qs(l, i); l = i; } else { qs(i, r); r = i; } }
  for (int *i = l + 1; i < r; i++) { int v = *i, *j = i; while (j > l && j[-1] > v) { *j = j[-1]; j--; } *j = v; }
}
int main(void) {
  for (int i = 0; i < N; i++) a[i] = rnd() % 1000000;
  tic(); qs(a, a + N); toc(); int ok = 1; for (int i = 1; i < N; i++) ok &= a[i - 1] <= a[i];
  printf("%d numbers sorted: %s\nsmallest %d, median %d, largest %d\n", N, ok ? "yes" : "NO", a[0], a[N / 2], a[N - 1]); return !ok;
}
