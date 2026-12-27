#pragma once
#include <stdint.h>
#include <stddef.h>
#include <stdarg.h>
int  printf(const char *fmt, ...);
int  ee_printf(const char *fmt, ...);
void exit(int code) __attribute__((noreturn));
void *memcpy(void *d, const void *s, size_t n);
void *memset(void *d, int c, size_t n);
void *memmove(void *d, const void *s, size_t n);
int  memcmp(const void *a, const void *b, size_t n);
size_t strlen(const char *s);
int  strcmp(const char *a, const char *b);
char *strcpy(char *d, const char *s);
static inline uint64_t rdcycle(void)   { uint64_t v; asm volatile("csrr %0, mcycle" : "=r"(v)); return v; }
static inline uint64_t rdinstret(void) { uint64_t v; asm volatile("csrr %0, minstret" : "=r"(v)); return v; }
