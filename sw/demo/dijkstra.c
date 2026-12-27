// shortest paths: Dijkstra with a binary heap on a random graph
#include "demo.h"
enum { V = 600, E = 3600 };
static int head[V], nxt[E], to[E], w[E]; static int64_t dist[V];
static struct H { int64_t d; int v; } h[E + 8]; static int hn;
static void push(int64_t d, int v) { int i = hn++; while (i) { int p = (i - 1) / 2; if (h[p].d <= d) break; h[i] = h[p]; i = p; } h[i].d = d; h[i].v = v; }
static struct H pop(void) {
  struct H r = h[0], x = h[--hn]; int i = 0;
  while (2 * i + 1 < hn) { int c = 2 * i + 1; if (c + 1 < hn && h[c + 1].d < h[c].d) c++; if (h[c].d >= x.d) break; h[i] = h[c]; i = c; }
  h[i] = x; return r;
}
int main(void) {
  for (int i = 0; i < V; i++) { head[i] = -1; dist[i] = INT64_MAX; }
  for (int e = 0; e < E; e++) { int a = e < V - 1 ? e : rnd() % V, b = e < V - 1 ? e + 1 : rnd() % V; to[e] = b; w[e] = 1 + rnd() % 1000; nxt[e] = head[a]; head[a] = e; }
  tic(); dist[0] = 0; push(0, 0);
  while (hn) { struct H t = pop(); if (t.d > dist[t.v]) continue; for (int e = head[t.v]; e >= 0; e = nxt[e]) { int64_t d = t.d + w[e]; if (d < dist[to[e]]) { dist[to[e]] = d; push(d, to[e]); } } }
  int64_t far = 0, sum = 0; int fv = 0; for (int i = 0; i < V; i++) { sum += dist[i]; if (dist[i] > far) { far = dist[i]; fv = i; } }
  printf("%d vertices, %d edges\nfarthest from 0: vertex %d at distance %ld\nsum of all distances: %ld\n", V, E, fv, far, sum); toc(); return 0;
}
