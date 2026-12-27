// small RV64IMAFDC + Zba/Zbb/Zbc/Zbs/Zicond disassembler (compressed instructions are expanded first)
#pragma once
#include <cstdint>
#include <cstdio>
#include <cstring>
static const char *XN[] = {"zero","ra","sp","gp","tp","t0","t1","t2","s0","s1","a0","a1","a2","a3","a4","a5","a6","a7","s2","s3","s4","s5","s6","s7","s8","s9","s10","s11","t3","t4","t5","t6"};
static const char *FN[] = {"ft0","ft1","ft2","ft3","ft4","ft5","ft6","ft7","fs0","fs1","fa0","fa1","fa2","fa3","fa4","fa5","fa6","fa7","fs2","fs3","fs4","fs5","fs6","fs7","fs8","fs9","fs10","fs11","ft8","ft9","ft10","ft11"};
static void disasm(uint32_t w, uint64_t pc, char *b, size_t n) {
  uint32_t op = w & 127, rd = w >> 7 & 31, f3 = w >> 12 & 7, r1 = w >> 15 & 31, r2 = w >> 20 & 31, f7 = w >> 25, r3 = w >> 27; int64_t im = (int32_t)w >> 20;
  int64_t bi = (int32_t)((uint32_t)((int32_t)w >> 31) << 12 | (w << 4 & 0x800) | (w >> 20 & 0x7E0) | (w >> 7 & 0x1E)), ji = (int32_t)((uint32_t)((int32_t)w >> 31) << 20 | (w & 0xFF000) | (w >> 9 & 0x800) | (w >> 20 & 0x7FE)), si = (int32_t)((uint32_t)((int32_t)w >> 25) << 5 | rd);
  const char *D = XN[rd], *A = XN[r1], *B = XN[r2];
  auto P = [&](const char *f, auto... a) { snprintf(b, n, f, a...); };
  P(".word 0x%08x", w);
  switch (op) {
    case 0x37: P("lui %s,0x%x", D, w >> 12); break;
    case 0x17: P("auipc %s,0x%x", D, w >> 12); break;
    case 0x6F: if (rd) P("jal %s,%llx", D, (unsigned long long)(pc + ji)); else P("j %llx", (unsigned long long)(pc + ji)); break;
    case 0x67: if (!rd && r1 == 1 && !im) P("ret"); else if (!rd) P("jr %lld(%s)", (long long)im, A); else P("jalr %s,%lld(%s)", D, (long long)im, A); break;
    case 0x63: { static const char *N[] = {"beq","bne","?","?","blt","bge","bltu","bgeu"}; if (!r2 && f3 < 2) P("%sz %s,%llx", N[f3], A, (unsigned long long)(pc + bi)); else P("%s %s,%s,%llx", N[f3], A, B, (unsigned long long)(pc + bi)); break; }
    case 0x03: { static const char *N[] = {"lb","lh","lw","ld","lbu","lhu","lwu","?"}; P("%s %s,%lld(%s)", N[f3], D, (long long)im, A); break; }
    case 0x23: { static const char *N[] = {"sb","sh","sw","sd","?","?","?","?"}; P("%s %s,%lld(%s)", N[f3], B, (long long)si, A); break; }
    case 0x07: P("%s %s,%lld(%s)", f3 == 2 ? "flw" : "fld", FN[rd], (long long)im, A); break;
    case 0x27: P("%s %s,%lld(%s)", f3 == 2 ? "fsw" : "fsd", FN[r2], (long long)si, A); break;
    case 0x13: {
      uint32_t s = w >> 20 & 63, t = w >> 26;
      if (f3 == 0) { if (!rd && !r1) P("nop"); else if (!r1) P("li %s,%lld", D, (long long)im); else if (!im) P("mv %s,%s", D, A); else P("addi %s,%s,%lld", D, A, (long long)im); }
      else if (f3 == 1) { if (t == 0x18) { static const char *N[] = {"clz","ctz","cpop","?","sext.b","sext.h"}; P("%s %s,%s", (s & 7) < 6 ? N[s & 7] : "?", D, A); } else P("%s %s,%s,%u", t == 0 ? "slli" : t == 0x0A ? "bseti" : t == 0x12 ? "bclri" : t == 0x1A ? "binvi" : "?", D, A, s); }
      else if (f3 == 5) { if (t == 0x1A) P("rev8 %s,%s", D, A); else if (t == 0x0A) P("orc.b %s,%s", D, A); else P("%s %s,%s,%u", t == 0 ? "srli" : t == 0x10 ? "srai" : t == 0x18 ? "rori" : t == 0x12 ? "bexti" : "?", D, A, s); }
      else { static const char *N[] = {"","","slti","sltiu","xori","","ori","andi"}; if (f3 == 7 && im == 255) P("zext.b %s,%s", D, A); else if (f3 == 4 && im == -1) P("not %s,%s", D, A); else if (f3 == 3 && im == 1) P("seqz %s,%s", D, A); else P("%s %s,%s,%lld", N[f3], D, A, (long long)im); }
      break; }
    case 0x1B: { uint32_t s = r2; if (f3 == 0) { if (!im) P("sext.w %s,%s", D, A); else P("addiw %s,%s,%lld", D, A, (long long)im); } else if (f3 == 1) { if (w >> 26 == 2) P("slli.uw %s,%s,%u", D, A, w >> 20 & 63); else if (f7 == 0x30) P("%s %s,%s", s == 0 ? "clzw" : s == 1 ? "ctzw" : "cpopw", D, A); else P("slliw %s,%s,%u", D, A, s); } else P("%s %s,%s,%u", f7 == 0 ? "srliw" : f7 == 0x20 ? "sraiw" : "roriw", D, A, s); break; }
    case 0x33: case 0x3B: {
      const char *N = "?"; uint32_t k = f7 << 3 | f3; bool wd = op == 0x3B;
      switch (k) {
        case 0: N = "add"; break; case 1: N = "sll"; break; case 2: N = "slt"; break; case 3: N = "sltu"; break; case 4: N = "xor"; break; case 5: N = "srl"; break; case 6: N = "or"; break; case 7: N = "and"; break;
        case 0x100: N = "sub"; break; case 0x105: N = "sra"; break; case 0x104: N = "xnor"; break; case 0x106: N = "orn"; break; case 0x107: N = "andn"; break;
        case 8: N = "mul"; break; case 9: N = "mulh"; break; case 10: N = "mulhsu"; break; case 11: N = "mulhu"; break; case 12: N = "div"; break; case 13: N = "divu"; break; case 14: N = "rem"; break; case 15: N = "remu"; break;
        case 0x82: N = "sh1add"; break; case 0x84: N = "sh2add"; break; case 0x86: N = "sh3add"; break; case 0x2C: N = "min"; break; case 0x2D: N = "minu"; break; case 0x2E: N = "max"; break; case 0x2F: N = "maxu"; break;
        case 0x181: N = "rol"; break; case 0x185: N = "ror"; break; case 0x29: N = "clmul"; break; case 0x2A: N = "clmulr"; break; case 0x2B: N = "clmulh"; break;
        case 0xA1: N = "bset"; break; case 0x121: N = "bclr"; break; case 0x1A1: N = "binv"; break; case 0x125: N = "bext"; break; case 0x3D: N = "czero.eqz"; break; case 0x3F: N = "czero.nez"; break;
        case 0x20: N = wd ? "add.u" : "pack"; break; case 0x24: N = "zext.h"; break;
      }
      if (k == 0x24) P("zext.h %s,%s", D, A); else if (k == 0x20 && wd && !r2) P("zext.w %s,%s", D, A);
      else if (k == 0 && !wd && !r1) P("mv %s,%s", D, B); else if (k == 0x100 && !r1) P("neg%s %s,%s", wd ? "w" : "", D, B); else if (k == 3 && !r1) P("snez %s,%s", D, B);
      else P("%s%s %s,%s,%s", N, wd ? (k == 0x82 || k == 0x84 || k == 0x86 ? ".uw" : "w") : "", D, A, B);
      break; }
    case 0x2F: { static const char *N[32] = {"amoadd","amoswap","lr","sc","amoxor",0,0,0,"amoor",0,0,0,"amoand",0,0,0,"amomin",0,0,0,"amomax",0,0,0,"amominu",0,0,0,"amomaxu"}; const char *s = f3 == 2 ? "w" : "d"; uint32_t k = w >> 27; if (k == 2) P("lr.%s %s,(%s)", s, D, A); else P("%s.%s %s,%s,(%s)", N[k] ? N[k] : "?", s, D, B, A); break; }
    case 0x43: case 0x47: case 0x4B: case 0x4F: { static const char *N[] = {"fmadd","fmsub","fnmsub","fnmadd"}; P("%s.%c %s,%s,%s,%s", N[(op - 0x43) / 4], f7 & 1 ? 'd' : 's', FN[rd], FN[r1], FN[r2], FN[r3]); break; }
    case 0x53: {
      char s = f7 & 1 ? 'd' : 's'; uint32_t k = f7 >> 2; const char *a = FN[r1], *c = FN[r2], *d = FN[rd]; static const char *I[] = {"w","wu","l","lu"};
      switch (k) {
        case 0: P("fadd.%c %s,%s,%s", s, d, a, c); break; case 1: P("fsub.%c %s,%s,%s", s, d, a, c); break; case 2: P("fmul.%c %s,%s,%s", s, d, a, c); break; case 3: P("fdiv.%c %s,%s,%s", s, d, a, c); break; case 11: P("fsqrt.%c %s,%s", s, d, a); break;
        case 4: if (r1 == r2 && f3 == 0) P("fmv.%c %s,%s", s, d, a); else P("fsgnj%s.%c %s,%s,%s", f3 == 0 ? "" : f3 == 1 ? "n" : "x", s, d, a, c); break; case 5: P("f%s.%c %s,%s,%s", f3 ? "max" : "min", s, d, a, c); break;
        case 8: P("fcvt.%s %s,%s", s == 's' ? "s.d" : "d.s", d, a); break; case 20: P("f%s.%c %s,%s,%s", f3 == 2 ? "eq" : f3 == 1 ? "lt" : "le", s, D, a, c); break;
        case 24: P("fcvt.%s.%c %s,%s", I[r2 & 3], s, D, a); break; case 26: P("fcvt.%c.%s %s,%s", s, I[r2 & 3], d, A); break;
        case 28: P("%s.%s%c %s,%s", f3 ? "fclass" : "fmv", f3 ? "" : "x.", s == 'd' ? 'd' : f3 ? 's' : 'w', D, a); break; case 30: P("fmv.%c.x %s,%s", s == 'd' ? 'd' : 'w', d, A); break;
      }
      break; }
    case 0x0F: P(f3 ? "fence.i" : "fence"); break;
    case 0x73: { static const char *N[] = {"","csrrw","csrrs","csrrc","","csrrwi","csrrsi","csrrci"}; if (f3 == 0) P(w >> 20 == 0 ? "ecall" : w >> 20 == 1 ? "ebreak" : w >> 20 == 0x302 ? "mret" : w >> 20 == 0x102 ? "sret" : w >> 20 == 0x105 ? "wfi" : "sfence.vma"); else if (f3 == 2 && !r1) P("csrr %s,0x%x", D, w >> 20); else if (f3 < 4) P("%s %s,0x%x,%s", N[f3], D, w >> 20, A); else P("%s %s,0x%x,%u", N[f3], D, w >> 20, r1); break; }
  }
}
