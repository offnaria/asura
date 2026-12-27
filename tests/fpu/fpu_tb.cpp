// Feeds the RTL floating-point units with vectors from Berkeley TestFloat (testfloat_gen) and compares result and flags.
// usage: fpu_tb <testfloat_gen> [level]
#include "Vfpu_top.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <string>
static Vfpu_top *t; static uint64_t total = 0, bad = 0;
enum { FMA, MISC, I2F, DS };
enum { SGNJ, SGNJN, SGNJX, FMIN, FMAX, FEQ, FLT, FLE, CLASS, MVXF, F2I, F2F, OI2F, MVFX, DIV, SQRT, MADD, MSUB, NMSUB, NMADD, ADD, SUB, MUL };
struct Fn { const char *name; int unit, op, nin; int inw, outw; bool outfp; int fmt, w, uns; bool exact; };
struct Exp { uint64_t r; int f; uint64_t a, b, c; int op; };
static void tick() { t->clk = 0; t->eval(); t->clk = 1; t->eval(); }
static uint64_t box(uint64_t v, int w, bool fp) { return w == 64 ? v : fp ? v | 0xFFFFFFFF00000000ull : (uint64_t)(int64_t)(int32_t)v; }
int main(int argc, char **argv) {
  std::string gen = argv[1]; int level = argc > 2 ? atoi(argv[2]) : 1;
  t = new Vfpu_top; t->rst = 1; for (int i = 0; i < 4; i++) tick(); t->rst = 0;
  static const Fn fns[] = {
    {"f32_add", FMA, ADD, 2, 32, 32, true, 0}, {"f64_add", FMA, ADD, 2, 64, 64, true, 1}, {"f32_sub", FMA, SUB, 2, 32, 32, true, 0}, {"f64_sub", FMA, SUB, 2, 64, 64, true, 1},
    {"f32_mul", FMA, MUL, 2, 32, 32, true, 0}, {"f64_mul", FMA, MUL, 2, 64, 64, true, 1}, {"f32_mulAdd", FMA, MADD, 3, 32, 32, true, 0}, {"f64_mulAdd", FMA, MADD, 3, 64, 64, true, 1},
    {"f32_div", DS, DIV, 2, 32, 32, true, 0}, {"f64_div", DS, DIV, 2, 64, 64, true, 1}, {"f32_sqrt", DS, SQRT, 1, 32, 32, true, 0}, {"f64_sqrt", DS, SQRT, 1, 64, 64, true, 1},
    {"f32_eq", MISC, FEQ, 2, 32, 64, false, 0}, {"f64_eq", MISC, FEQ, 2, 64, 64, false, 1}, {"f32_lt", MISC, FLT, 2, 32, 64, false, 0}, {"f64_lt", MISC, FLT, 2, 64, 64, false, 1},
    {"f32_le", MISC, FLE, 2, 32, 64, false, 0}, {"f64_le", MISC, FLE, 2, 64, 64, false, 1},
    {"f32_to_i32", MISC, F2I, 1, 32, 32, false, 0, 1, 0, true}, {"f32_to_ui32", MISC, F2I, 1, 32, 32, false, 0, 1, 1, true}, {"f32_to_i64", MISC, F2I, 1, 32, 64, false, 0, 0, 0, true}, {"f32_to_ui64", MISC, F2I, 1, 32, 64, false, 0, 0, 1, true},
    {"f64_to_i32", MISC, F2I, 1, 64, 32, false, 1, 1, 0, true}, {"f64_to_ui32", MISC, F2I, 1, 64, 32, false, 1, 1, 1, true}, {"f64_to_i64", MISC, F2I, 1, 64, 64, false, 1, 0, 0, true}, {"f64_to_ui64", MISC, F2I, 1, 64, 64, false, 1, 0, 1, true},
    {"f64_to_f32", MISC, F2F, 1, 64, 32, true, 0}, {"f32_to_f64", MISC, F2F, 1, 32, 64, true, 1},
    {"i32_to_f32", I2F, OI2F, 1, 32, 32, true, 0, 1, 0}, {"ui32_to_f32", I2F, OI2F, 1, 32, 32, true, 0, 1, 1}, {"i64_to_f32", I2F, OI2F, 1, 64, 32, true, 0, 0, 0}, {"ui64_to_f32", I2F, OI2F, 1, 64, 32, true, 0, 0, 1},
    {"i32_to_f64", I2F, OI2F, 1, 32, 64, true, 1, 1, 0}, {"ui32_to_f64", I2F, OI2F, 1, 32, 64, true, 1, 1, 1}, {"i64_to_f64", I2F, OI2F, 1, 64, 64, true, 1, 0, 0}, {"ui64_to_f64", I2F, OI2F, 1, 64, 64, true, 1, 0, 1},
  };
  static const char *rms[] = {"-rnear_even", "-rminMag", "-rmin", "-rmax", "-rnear_maxMag"};
  for (const Fn &f : fns) {
    uint64_t n = 0, e = 0;
    for (int rm = 0; rm < 5; rm++) {
      if (rm && f.unit == MISC && f.op >= FEQ && f.op <= FLE) break;
      std::string cmd = gen + " -level " + std::to_string(level) + " -tininessafter " + rms[rm] + (f.exact ? " -exact " : " ") + f.name + " 2>/dev/null";
      FILE *p = popen(cmd.c_str(), "r"); char line[256]; std::deque<Exp> q; bool eof = false; int idle = 0; bool infp = f.name[0] == 'f';
      int lat = f.unit == FMA ? 3 : f.unit == I2F ? 2 : 1; std::deque<int> pipe;     // cycles in flight
      auto check = [&](uint64_t r, int fl) {
        Exp x = q.front(); q.pop_front(); n++;
        if (r != x.r || fl != x.f) { if (e++ < 3) printf("  %s rm%d op%d a=%016lx b=%016lx c=%016lx  rtl %016lx/%02x  expected %016lx/%02x\n", f.name, rm, x.op, x.a, x.b, x.c, r, fl, x.r, x.f); }
      };
      auto next = [&](Exp &x) {
        if (eof || !fgets(line, sizeof line, p)) { eof = true; return false; }
        uint64_t v[5] = {0}; char *s = line; for (int i = 0; i < f.nin + 2; i++) v[i] = strtoull(s, &s, 16);
        uint64_t in[3] = {0, 0, 0}; for (int i = 0; i < f.nin; i++) in[i] = box(v[i], f.inw, infp);
        x.op = f.op; x.r = box(v[f.nin], f.outw, f.outfp); x.f = v[f.nin + 1];
        if (f.op == MADD) {                                       // exercise all four fused operations by moving signs around
          uint64_t sg = 1ull << (f.inw - 1); int k = (n + q.size()) & 3;
          if (k == 1) { x.op = MSUB; in[2] ^= sg; } if (k == 2) { x.op = NMSUB; in[0] ^= sg; } if (k == 3) { x.op = NMADD; in[0] ^= sg; in[2] ^= sg; }
        }
        x.a = in[0]; x.b = in[1]; x.c = in[2]; return true;
      };
      t->fmt = f.fmt; t->w = f.w; t->uns = f.uns; t->rm = rm; t->sqrt = f.op == SQRT;
      if (f.unit == DS) {
        Exp x;
        while (next(x)) {
          q.push_back(x); t->a = x.a; t->b = x.b; t->op = x.op;
          while (!t->ds_ready) tick();
          t->v_ds = 1; tick(); t->v_ds = 0; t->clk = 0; t->eval(); int g = 0; while (!t->ds_v && g++ < 200) { tick(); t->clk = 0; t->eval(); }
          check(t->r_ds, t->f_ds); tick();
        }
      } else {
        while (true) {
          Exp x; bool have = next(x);
          if (have) { q.push_back(x); t->a = x.a; t->b = x.b; t->c = x.c; t->op = x.op; }
          t->v_fma = have && f.unit == FMA; t->v_misc = have && f.unit == MISC; t->v_i2f = have && f.unit == I2F;
          pipe.push_back(have); tick();
          t->clk = 0; t->v_fma = 0; t->eval();
          if ((int)pipe.size() >= lat) { if (pipe.front()) check(f.unit == FMA ? t->r_fma : f.unit == I2F ? t->r_i2f : t->r_misc, f.unit == FMA ? t->f_fma : f.unit == I2F ? t->f_i2f : t->f_misc); pipe.pop_front(); }
          if (!have && ++idle > 6) break;
        }
      }
      pclose(p);
    }
    printf("%-14s %10lu vectors  %lu wrong\n", f.name, n, e); fflush(stdout); total += n; bad += e;
  }
  printf("TOTAL %lu vectors, %lu wrong\n", total, bad);
  return bad != 0;
}
