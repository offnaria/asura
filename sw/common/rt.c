// tiny C runtime: UART console, exit port, printf, string functions
#include "rt.h"
#define UART (*(volatile uint8_t *)0x10000000)
#define EXITP (*(volatile uint32_t *)0x10000F00)
void exit(int code) { EXITP = (uint32_t)code; asm volatile("fence"); for (;;) asm volatile("wfi"); }
static void putch(int c) { UART = (uint8_t)c; }
void unexpected_trap(uint64_t cause, uint64_t epc, uint64_t tval) {
  printf("TRAP cause=%lx epc=%lx tval=%lx\n", cause, epc, tval); exit(99);
}
static void putnum(uint64_t v, int base, int width, int pad, int neg) {
  char b[24]; int n = 0;
  do { int d = v % base; b[n++] = d < 10 ? '0' + d : 'a' + d - 10; v /= base; } while (v);
  if (neg) { if (pad == '0') { putch('-'); width--; } else b[n++] = '-'; }
  while (width-- > n) putch(pad);
  while (n) putch(b[--n]);
}
static void putfix(double v, int prec) {
  if (v < 0) { putch('-'); v = -v; }
  double r = 0.5; for (int i = 0; i < prec; i++) r /= 10; v += r;
  uint64_t ip = (uint64_t)v; putnum(ip, 10, 0, ' ', 0);
  if (prec) { putch('.'); v -= ip; while (prec--) { v *= 10; int d = (int)v; putch('0' + d); v -= d; } }
}
static int vprintf_(const char *f, va_list ap) {
  for (; *f; f++) {
    if (*f != '%') { putch(*f); continue; }
    int pad = ' ', width = 0, lng = 0, prec = 6; f++;
    if (*f == '-') f++;
    if (*f == '0') { pad = '0'; f++; }
    while (*f >= '0' && *f <= '9') width = width * 10 + *f++ - '0';
    if (*f == '.') { f++; prec = 0; while (*f >= '0' && *f <= '9') prec = prec * 10 + *f++ - '0'; }
    while (*f == 'l' || *f == 'z') { lng++; f++; }
    switch (*f) {
      case 'd': case 'i': { int64_t v = lng ? va_arg(ap, int64_t) : va_arg(ap, int); putnum(v < 0 ? -(uint64_t)v : v, 10, width, pad, v < 0); break; }
      case 'u': putnum(lng ? va_arg(ap, uint64_t) : va_arg(ap, unsigned), 10, width, pad, 0); break;
      case 'x': case 'X': putnum(lng ? va_arg(ap, uint64_t) : va_arg(ap, unsigned), 16, width, pad, 0); break;
      case 'p': putnum(va_arg(ap, uint64_t), 16, width, pad, 0); break;
      case 'c': putch(va_arg(ap, int)); break;
      case 's': { const char *s = va_arg(ap, const char *); int n = strlen(s); while (width-- > n) putch(' '); while (*s) putch(*s++); break; }
      case 'f': putfix(va_arg(ap, double), prec); break;
      case '%': putch('%'); break;
      default: putch('%'); putch(*f);
    }
  }
  return 0;
}
int printf(const char *f, ...)    { va_list a; va_start(a, f); int r = vprintf_(f, a); va_end(a); return r; }
int ee_printf(const char *f, ...) { va_list a; va_start(a, f); int r = vprintf_(f, a); va_end(a); return r; }
int puts(const char *s) { return printf("%s\n", s); }
int putchar(int c) { putch(c); return c; }
#pragma GCC optimize ("no-tree-loop-distribute-patterns")
void *memcpy(void *d, const void *s, size_t n) {
  unsigned char *p = d; const unsigned char *q = s;
  if ((((uintptr_t)p ^ (uintptr_t)q) & 7) == 0) {
    while (n && ((uintptr_t)p & 7)) { *p++ = *q++; n--; }
    while (n >= 32) { uint64_t *a = (uint64_t *)p; const uint64_t *b = (const uint64_t *)q; uint64_t w0 = b[0], w1 = b[1], w2 = b[2], w3 = b[3]; a[0] = w0; a[1] = w1; a[2] = w2; a[3] = w3; p += 32; q += 32; n -= 32; }
    while (n >= 8) { *(uint64_t *)p = *(const uint64_t *)q; p += 8; q += 8; n -= 8; }
  }
  while (n--) *p++ = *q++;
  return d;
}
void *memmove(void *d, const void *s, size_t n) {
  unsigned char *p = d; const unsigned char *q = s;
  if (p <= q || p >= q + n) return memcpy(d, s, n);
  while (n--) p[n] = q[n];
  return d;
}
void *memset(void *d, int c, size_t n) {
  unsigned char *p = d; uint64_t w = 0x0101010101010101ull * (unsigned char)c;
  while (n && ((uintptr_t)p & 7)) { *p++ = c; n--; }
  while (n >= 8) { *(uint64_t *)p = w; p += 8; n -= 8; }
  while (n--) *p++ = c;
  return d;
}
int memcmp(const void *a, const void *b, size_t n) { const unsigned char *p = a, *q = b; while (n--) { if (*p != *q) return *p - *q; p++; q++; } return 0; }
size_t strlen(const char *s) { const char *p = s; while (*p) p++; return p - s; }
int strcmp(const char *a, const char *b) { while (*a && *a == *b) a++, b++; return *(const unsigned char *)a - *(const unsigned char *)b; }
char *strcpy(char *d, const char *s) { char *r = d; while ((*d++ = *s++)); return r; }
