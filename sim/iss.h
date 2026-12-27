// ASURA reference model: a compact RV64GC + Zba/Zbb/Zbc/Zbs/Zcb/Zicond instruction-set
// simulator with M/S/U privilege modes, Sv39 and Sstc.  It is used stand-alone (to vet
// software) and in lock-step with the RTL (every committed instruction is compared).
#pragma once
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>
#include <functional>
extern "C" {
#include "softfloat.h"
#include "internals.h"
#include "specialize.h"
}

static const uint64_t RAM_BASE = 0x80000000ull;

struct Commit {
  uint64_t pc = 0, npc = 0;
  uint32_t insn = 0;
  bool rvc = false;
  bool trap = false;       // this step took an exception/interrupt instead of retiring
  bool intr = false;
  uint64_t cause = 0, tval = 0;
  bool rd_w = false, rd_fp = false;
  int rd = 0;
  uint64_t rd_val = 0;
  bool load = false, store = false, mmio = false;
  uint64_t vaddr = 0, paddr = 0, sdata = 0;
  int size = 0;
  int priv = 3;
};

// what the RTL reported, used for values that are legitimately implementation-defined
struct Hint {
  bool valid = false;
  bool intr = false;
  uint64_t cause = 0;
  uint64_t rd_val = 0;
};

class ISS {
public:
  uint64_t x[32], f[32], pc;
  int priv;
  // csrs
  uint64_t mstatus, medeleg, mideleg, mie, mip, mtvec, mscratch, mepc, mcause, mtval;
  uint64_t stvec, sscratch, sepc, scause, stval, satp, stimecmp, menvcfg;
  uint64_t mcounteren, scounteren, mcycle, minstret;
  uint32_t fflags, frm;
  uint8_t pmpcfg[16]; uint64_t pmpaddr[16];        // 16 entries, 4 KiB grain
  bool res_v; uint64_t res_a;
  // memory
  std::vector<uint8_t> ram_own;
  uint8_t *ram; uint64_t ram_size;
  // device hooks
  std::function<uint64_t(uint64_t, int)> mmio_read;
  std::function<void(uint64_t, uint64_t, int)> mmio_write;
  uint64_t mtime = 0;
  uint64_t ninst = 0;
  Commit c;
  const Hint *hint = nullptr;

  explicit ISS(uint64_t size) : ram_own(size) { ram = ram_own.data(); ram_size = size; reset(RAM_BASE); }

  static constexpr uint64_t MS_SIE = 1u << 1, MS_MIE = 1u << 3, MS_SPIE = 1u << 5, MS_MPIE = 1u << 7, MS_SPP = 1u << 8,
                            MS_MPP = 3u << 11, MS_FS = 3u << 13, MS_MPRV = 1u << 17, MS_SUM = 1u << 18, MS_MXR = 1u << 19,
                            MS_TVM = 1u << 20, MS_TW = 1u << 21, MS_TSR = 1u << 22;
  static constexpr uint64_t MS_W = MS_SIE | MS_MIE | MS_SPIE | MS_MPIE | MS_SPP | MS_MPP | MS_FS | MS_MPRV | MS_SUM | MS_MXR |
                                   MS_TVM | MS_TW | MS_TSR;
  static constexpr uint64_t SS_W = MS_SIE | MS_SPIE | MS_SPP | MS_FS | MS_SUM | MS_MXR;
  static constexpr uint64_t MISA = (2ull << 62) | 0x14112F;  // IMAFDCB + S + U

  void reset(uint64_t entry) {
    memset(x, 0, sizeof x); memset(f, 0, sizeof f);
    pc = entry; priv = 3;
    mstatus = 0; medeleg = mideleg = mie = mip = mtvec = mscratch = mepc = mcause = mtval = 0;
    stvec = sscratch = sepc = scause = stval = satp = 0; stimecmp = ~0ull; menvcfg = 0;
    mcounteren = scounteren = mcycle = minstret = 0; fflags = frm = 0; res_v = false; res_a = 0;
    memset(pmpcfg, 0, sizeof pmpcfg); memset(pmpaddr, 0, sizeof pmpaddr);
    tlb_flush();
  }

  static bool is_ram(uint64_t pa, uint64_t size) { return pa >= RAM_BASE && pa < RAM_BASE + size; }
  static bool is_mmio(uint64_t pa) {
    return (pa >= 0x02000000 && pa < 0x02010000) || (pa >= 0x0C000000 && pa < 0x10000000) || (pa >= 0x10000000 && pa < 0x10001000);
  }

  // ---------------------------------------------------------------- traps
  struct Trap { uint64_t cause, tval; };
  [[noreturn]] void raise(uint64_t cause, uint64_t tval) { throw Trap{cause, tval}; }

  void take_trap(uint64_t cause, uint64_t tval, bool intr) {
    uint64_t bit = 1ull << (cause & 63);
    bool to_s = priv <= 1 && ((intr ? mideleg : medeleg) & bit);
    c.trap = true; c.intr = intr; c.cause = cause; c.tval = tval;
    if (to_s) {
      scause = cause | (intr ? 1ull << 63 : 0); sepc = pc; stval = tval;
      uint64_t ie = (mstatus >> 1) & 1;
      mstatus = (mstatus & ~(MS_SPIE | MS_SIE | MS_SPP)) | (ie ? MS_SPIE : 0) | (priv ? MS_SPP : 0);
      set_priv(1);
      pc = (stvec & ~3ull) + ((intr && (stvec & 1)) ? 4 * cause : 0);
    } else {
      mcause = cause | (intr ? 1ull << 63 : 0); mepc = pc; mtval = tval;
      uint64_t ie = (mstatus >> 3) & 1;
      mstatus = (mstatus & ~(MS_MPIE | MS_MIE | MS_MPP)) | (ie ? MS_MPIE : 0) | ((uint64_t)priv << 11);
      set_priv(3);
      pc = (mtvec & ~3ull) + ((intr && (mtvec & 1)) ? 4 * cause : 0);
    }
  }
  void set_priv(int p) { if (p != priv) { priv = p; tlb_gen(); } }

  uint64_t eff_mip() const {
    uint64_t m = mip;
    if (menvcfg >> 63) { m &= ~0x20ull; if (mtime >= stimecmp) m |= 0x20; }
    return m;
  }
  int pending_irq() const {
    uint64_t p = eff_mip() & mie;
    if (!p) return -1;
    uint64_t m = p & ~mideleg, s = p & mideleg;
    bool men = priv < 3 || (mstatus & MS_MIE);
    bool sen = priv < 1 || (priv == 1 && (mstatus & MS_SIE));
    static const int order[] = {11, 3, 7, 9, 1, 5};
    if (m && men) for (int o : order) if (m >> o & 1) return o;
    if (s && sen) for (int o : order) if (s >> o & 1) return o;
    return -1;
  }

  // ---------------------------------------------------------------- address translation
  struct TE { uint64_t tag; uint8_t *host; uint64_t pa; };
  static constexpr int TN = 1024;
  TE tlb[3][TN]; uint64_t gen = 1;
  void tlb_flush() { memset(tlb, 0, sizeof tlb); gen = 1; }
  void tlb_gen() { if (++gen >= 0xFFFF) tlb_flush(); }

  // physical memory protection; with a 4 KiB grain the answer is the same for a whole page
  bool pmp_ok(uint64_t pa, int acc, int p) const {
    uint64_t a = pa >> 2, prev = 0;
    for (int i = 0; i < 16; i++) {
      int m = pmpcfg[i] >> 3 & 3; uint64_t top = pmpaddr[i] & ~0x3FFull; bool hit = false;
      if (m == 1) hit = a >= prev && a < top;
      if (m == 3) { uint64_t t = pmpaddr[i] | 0x1FF, k = t ^ (t + 1); hit = !((a ^ t) & ~k & ((1ull << 38) - 1)); }
      if (hit) return (p == 3 && !(pmpcfg[i] & 0x80)) || (pmpcfg[i] >> (acc == 2 ? 2 : acc) & 1);
      prev = top;
    }
    return p == 3;
  }
  // acc: 0 load, 1 store, 2 fetch.  Raises page/access faults.
  uint64_t translate(uint64_t va, int acc, uint64_t tval) {
    static const uint64_t pf[] = {13, 15, 12}, af[] = {5, 7, 1};
    int p = priv;
    if (acc != 2 && (mstatus & MS_MPRV)) p = (mstatus >> 11) & 3;
    if (p == 3 || !(satp >> 60)) {
      if (is_ram(va, ram_size) || is_mmio(va)) if (!pmp_ok(va, acc, p)) raise(af[acc], tval);
      return va;
    }
    if ((int64_t)(va << 25) >> 25 != (int64_t)va) raise(pf[acc], tval);
    uint64_t a = (satp & 0xFFFFFFFFFFFull) << 12;
    for (int lv = 2; lv >= 0; lv--) {
      uint64_t pa = a + ((va >> (12 + 9 * lv)) & 0x1FF) * 8;
      if (!is_ram(pa, ram_size) || !pmp_ok(pa, 0, 1)) raise(af[acc], tval);
      uint64_t pte; memcpy(&pte, ram + (pa - RAM_BASE), 8);
      if (!(pte & 1) || (!(pte & 2) && (pte & 4)) || (pte >> 54)) raise(pf[acc], tval);
      if (pte & 0xA) {
        // leaf
        if (lv && ((pte >> 10) & ((1ull << (9 * lv)) - 1))) raise(pf[acc], tval);
        bool u = pte & 0x10;
        if (p == 0 && !u) raise(pf[acc], tval);
        if (p == 1 && u && (acc == 2 || !(mstatus & MS_SUM))) raise(pf[acc], tval);
        if (acc == 2 && !(pte & 8)) raise(pf[acc], tval);
        if (acc == 0 && !(pte & 2) && !((mstatus & MS_MXR) && (pte & 8))) raise(pf[acc], tval);
        if (acc == 1 && !(pte & 4)) raise(pf[acc], tval);
        if (!(pte & 0x40) || (acc == 1 && !(pte & 0x80))) raise(pf[acc], tval);
        uint64_t mask = (1ull << (12 + 9 * lv)) - 1;
        uint64_t r = (((pte >> 10) << 12) & ~mask) | (va & mask);
        if (!pmp_ok(r, acc, p)) raise(af[acc], tval);
        return r;
      }
      if (pte & 0xD0) raise(pf[acc], tval);   // D/A/U reserved in non-leaf
      a = (pte >> 10) << 12;
    }
    raise(pf[acc], tval);
  }

  uint8_t *lookup(uint64_t va, int acc, uint64_t tval, uint64_t &pa) {
    TE &e = tlb[acc][(va >> 12) & (TN - 1)];
    uint64_t tag = (va >> 12 << 16) | gen;
    if (e.tag == tag) { pa = e.pa | (va & 0xFFF); return e.host + (va & 0xFFF); }
    pa = translate(va, acc, tval);
    if (is_ram(pa, ram_size)) {
      e.tag = tag; e.pa = pa & ~0xFFFull; e.host = ram + (e.pa - RAM_BASE);
      return ram + (pa - RAM_BASE);
    }
    return nullptr;
  }

  uint64_t load(uint64_t va, int sz) {
    uint64_t pa; uint8_t *h = lookup(va, 0, va, pa);
    c.load = true; c.vaddr = va; c.paddr = pa; c.size = sz;
    uint64_t v = 0;
    if ((va & 63) + sz > 64) {                    // crosses a cache line: two accesses, each with its own translation
      int n = 64 - (va & 63); uint64_t vb = va + n, pb;
      if (!h) raise(5, va);
      uint8_t *g = lookup(vb, 0, vb, pb); if (!g) raise(5, vb);
      memcpy(&v, h, n); memcpy((uint8_t *)&v + n, g, sz - n); return v;
    }
    if (h) { memcpy(&v, h, sz); return v; }
    if (!is_mmio(pa) || (va & (sz - 1))) raise(5, va);
    c.mmio = true;
    if (hint && hint->valid) return hint->rd_val & (sz == 8 ? ~0ull : (1ull << (8 * sz)) - 1);
    return mmio_read ? mmio_read(pa, sz) : 0;
  }
  void store(uint64_t va, uint64_t v, int sz) {
    uint64_t pa; uint8_t *h = lookup(va, 1, va, pa);
    c.store = true; c.vaddr = va; c.paddr = pa; c.size = sz; c.sdata = sz == 8 ? v : v & ((1ull << (8 * sz)) - 1);
    if ((va & 63) + sz > 64) {
      int n = 64 - (va & 63); uint64_t vb = va + n, pb;
      if (!h) raise(7, va);
      uint8_t *g = lookup(vb, 1, vb, pb); if (!g) raise(7, vb);
      memcpy(h, &v, n); memcpy(g, (uint8_t *)&v + n, sz - n); return;
    }
    if (h) { memcpy(h, &v, sz); return; }
    if (!is_mmio(pa) || (va & (sz - 1))) raise(7, va);
    c.mmio = true;
    if (mmio_write) mmio_write(pa, c.sdata, sz);
  }

  // ---------------------------------------------------------------- CSRs
  bool csr_rd(int n, uint64_t &v) {
    bool fs = mstatus & MS_FS;
    if (((n >> 8) & 3) > priv) return false;
    switch (n) {
      case 0x001: if (!fs) return false; v = fflags; return true;
      case 0x002: if (!fs) return false; v = frm; return true;
      case 0x003: if (!fs) return false; v = fflags | frm << 5; return true;
      case 0xC00: case 0xC01: case 0xC02: {
        int b = n & 3;
        if (priv < 3 && !(mcounteren >> b & 1)) return false;
        if (priv < 1 && !(scounteren >> b & 1)) return false;
        v = b == 0 ? mcycle : b == 1 ? mtime : minstret;
        if (b != 2 && hint && hint->valid) v = hint->rd_val;
        return true;
      }
      case 0x100: v = mstatus & (SS_W); v |= 2ull << 32; if ((mstatus & MS_FS) == MS_FS) v |= 1ull << 63; return true;
      case 0x104: v = mie & mideleg; return true;
      case 0x105: v = stvec; return true;
      case 0x106: v = scounteren; return true;
      case 0x10A: v = 0; return true;
      case 0x140: v = sscratch; return true;
      case 0x141: v = sepc; return true;
      case 0x142: v = scause; return true;
      case 0x143: v = stval; return true;
      case 0x144: v = eff_mip() & mideleg; if (hint && hint->valid) v = hint->rd_val; return true;
      case 0x14D:
        if (priv < 3 && (!(menvcfg >> 63) || !(mcounteren & 2))) return false;
        v = stimecmp; return true;
      case 0x180: if (priv == 1 && (mstatus & MS_TVM)) return false; v = satp; return true;
      case 0xF11: v = 0; return true;
      case 0xF12: v = 0; return true;
      case 0xF13: v = 1; return true;
      case 0xF14: v = 0; return true;
      case 0xF15: v = 0; return true;
      case 0x300: v = mstatus | (0xAull << 32); if ((mstatus & MS_FS) == MS_FS) v |= 1ull << 63; return true;
      case 0x301: v = MISA; return true;
      case 0x302: v = medeleg; return true;
      case 0x303: v = mideleg; return true;
      case 0x304: v = mie; return true;
      case 0x305: v = mtvec; return true;
      case 0x306: v = mcounteren; return true;
      case 0x30A: v = menvcfg; return true;
      case 0x320: v = 0; return true;
      case 0x340: v = mscratch; return true;
      case 0x341: v = mepc; return true;
      case 0x342: v = mcause; return true;
      case 0x343: v = mtval; return true;
      case 0x344: v = eff_mip(); if (hint && hint->valid) v = hint->rd_val; return true;
      case 0xB00: v = mcycle; if (hint && hint->valid) v = hint->rd_val; return true;
      case 0xB02: v = minstret; return true;
      case 0x7A0: case 0x7A1: case 0x7A2: case 0x7A3: v = 0; return true;
    }
    if (n == 0x3A0 || n == 0x3A2) { memcpy(&v, pmpcfg + (n == 0x3A2 ? 8 : 0), 8); return true; }
    if (n >= 0x3B0 && n <= 0x3BF) { v = pmpcfg[n - 0x3B0] & 0x10 ? pmpaddr[n - 0x3B0] | 0x1FF : pmpaddr[n - 0x3B0] & ~0x3FFull; return true; }
    if (n >= 0x3A0 && n <= 0x3EF && !(n < 0x3B0 && (n & 1))) { v = 0; return true; }   // entries 16-63 do not exist
    if ((n >= 0xB03 && n <= 0xB1F) || (n >= 0x323 && n <= 0x33F)) { v = 0; return true; }
    if (n >= 0xC03 && n <= 0xC1F) { if (priv < 3) return false; v = 0; return true; }
    return false;
  }
  void csr_wr(int n, uint64_t v) {
    if (n == 0x3A0 || n == 0x3A2) {
      for (int i = 0; i < 8; i++) {
        int k = i + (n == 0x3A2 ? 8 : 0); uint8_t b = v >> (8 * i) & 0x9F;
        if (pmpcfg[k] & 0x80) continue;                                    // locked
        if (!(b & 1)) b &= ~2;                                            // write without read is reserved
        if ((b >> 3 & 3) == 2) b |= 8;                                    // four-byte regions are below the grain: becomes NAPOT
        pmpcfg[k] = b;
      }
      tlb_gen(); return;
    }
    if (n >= 0x3B0 && n <= 0x3BF) {
      int k = n - 0x3B0;
      if (!(pmpcfg[k] & 0x80) && !(k < 15 && (pmpcfg[k + 1] & 0x80) && (pmpcfg[k + 1] >> 3 & 3) == 1)) pmpaddr[k] = v & ((1ull << 38) - 1);
      tlb_gen(); return;
    }
    switch (n) {
      case 0x001: fflags = v & 31; mstatus |= MS_FS; break;
      case 0x002: frm = v & 7; mstatus |= MS_FS; break;
      case 0x003: fflags = v & 31; frm = v >> 5 & 7; mstatus |= MS_FS; break;
      case 0x100: v = (mstatus & ~SS_W) | (v & SS_W); goto wr_mstatus;
      case 0x104: mie = (mie & ~mideleg) | (v & mideleg); break;
      case 0x105: stvec = v & ~2ull; break;
      case 0x106: scounteren = v & 7; break;
      case 0x140: sscratch = v; break;
      case 0x141: sepc = v & ~1ull; break;
      case 0x142: scause = v; break;
      case 0x143: stval = v; break;
      case 0x144: mip = (mip & ~(mideleg & 2)) | (v & mideleg & 2); break;
      case 0x14D: stimecmp = v; break;
      case 0x180: if ((v >> 60) == 0 || (v >> 60) == 8) { satp = v & 0xF0000FFFFFFFFFFFull; tlb_gen(); } break;
      case 0x300: wr_mstatus: {
        uint64_t nv = v & MS_W;
        if (((nv >> 11) & 3) == 2) nv &= ~MS_MPP;
        if ((nv ^ mstatus) & (MS_MPRV | MS_SUM | MS_MXR | MS_MPP)) tlb_gen();
        mstatus = nv; break;
      }
      case 0x302: medeleg = v & 0xB3FF; break;
      case 0x303: mideleg = v & 0x222; break;
      case 0x304: mie = v & 0xAAA; break;
      case 0x305: mtvec = v & ~2ull; break;
      case 0x306: mcounteren = v & 7; break;
      case 0x30A: menvcfg = v & (1ull << 63); break;
      case 0x340: mscratch = v; break;
      case 0x341: mepc = v & ~1ull; break;
      case 0x342: mcause = v; break;
      case 0x343: mtval = v; break;
      case 0x344: mip = (mip & ~0x222ull) | (v & 0x222); break;
      case 0xB00: mcycle = v; break;
      case 0xB02: minstret = v; instret_written = true; break;
    }
  }
  bool instret_written = false;

  // ---------------------------------------------------------------- helpers
  static int64_t sx(uint64_t v, int b) { return (int64_t)(v << (64 - b)) >> (64 - b); }
  static uint64_t clmul_lo(uint64_t a, uint64_t b) { uint64_t r = 0; for (int i = 0; i < 64; i++) if (b >> i & 1) r ^= a << i; return r; }
  static uint64_t clmul_hi(uint64_t a, uint64_t b) { uint64_t r = 0; for (int i = 1; i < 64; i++) if (b >> i & 1) r ^= a >> (64 - i); return r; }
  static uint64_t clmul_r(uint64_t a, uint64_t b) { uint64_t r = 0; for (int i = 0; i < 64; i++) if (b >> i & 1) r ^= a >> (63 - i); return r; }

  void wx(int rd, uint64_t v) { if (rd) { x[rd] = v; c.rd_w = true; c.rd_fp = false; c.rd = rd; c.rd_val = v; } }
  void wf(int rd, uint64_t v) { f[rd] = v; c.rd_w = true; c.rd_fp = true; c.rd = rd; c.rd_val = v; mstatus |= MS_FS; }
  void wfs(int rd, float32_t v) { wf(rd, 0xFFFFFFFF00000000ull | v.v); }
  void wfd(int rd, float64_t v) { wf(rd, v.v); }
  float32_t fs(int r) { uint64_t v = f[r]; float32_t t; t.v = (v >> 32) == 0xFFFFFFFF ? (uint32_t)v : 0x7FC00000; return t; }
  float64_t fd(int r) { float64_t t; t.v = f[r]; return t; }
  void set_flags() { if (softfloat_exceptionFlags) { fflags |= softfloat_exceptionFlags; mstatus |= MS_FS; softfloat_exceptionFlags = 0; } }

  static uint32_t rvc_expand(uint16_t c);   // returns 0 for illegal

  static uint32_t fclass32(uint32_t v) {
    uint32_t e = v >> 23 & 255, m = v & 0x7FFFFF, s = v >> 31;
    if (e == 255) return m ? (m >> 22 ? 1 << 9 : 1 << 8) : (s ? 1 << 0 : 1 << 7);
    if (e == 0) return m ? (s ? 1 << 2 : 1 << 5) : (s ? 1 << 3 : 1 << 4);
    return s ? 1 << 1 : 1 << 6;
  }
  static uint32_t fclass64(uint64_t v) {
    uint64_t e = v >> 52 & 2047, m = v & 0xFFFFFFFFFFFFFull, s = v >> 63;
    if (e == 2047) return m ? (m >> 51 ? 1 << 9 : 1 << 8) : (s ? 1 << 0 : 1 << 7);
    if (e == 0) return m ? (s ? 1 << 2 : 1 << 5) : (s ? 1 << 3 : 1 << 4);
    return s ? 1 << 1 : 1 << 6;
  }

  // ---------------------------------------------------------------- one step
  // returns false when nothing can be decoded (never happens in practice)
  void step(const Hint *h = nullptr) {
    hint = h;
    c = Commit();
    c.pc = pc; c.priv = priv;
    if (h) { if (h->valid && h->intr) { take_trap(h->cause, 0, true); c.npc = pc; return; } }
    else {
      int irq = pending_irq();
      if (irq >= 0) { take_trap(irq, 0, true); c.npc = pc; return; }
    }
    instret_written = false;
    try {
      exec();
      if (!instret_written) minstret++;
      ninst++;
    } catch (Trap &t) {
      bool l = c.load, s = c.store; (void)l; (void)s;
      Commit k; k.pc = c.pc; k.insn = c.insn; k.rvc = c.rvc; k.priv = c.priv; c = k;
      softfloat_exceptionFlags = 0;
      take_trap(t.cause, t.tval, false);
    }
    mcycle++;
    c.npc = pc;
  }

  void exec();
};

// ------------------------------------------------------------------ RVC expansion
inline uint32_t ISS::rvc_expand(uint16_t c) {
  auto b = [&](int hi, int lo) -> uint32_t { return (c >> lo) & ((1u << (hi - lo + 1)) - 1); };
  auto I = [](uint32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) { return (imm & 0xFFF) << 20 | rs1 << 15 | f3 << 12 | rd << 7 | op; };
  auto S = [](uint32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op) { return (imm >> 5 & 0x7F) << 25 | rs2 << 20 | rs1 << 15 | f3 << 12 | (imm & 31) << 7 | op; };
  auto R = [](uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) { return f7 << 25 | rs2 << 20 | rs1 << 15 | f3 << 12 | rd << 7 | op; };
  uint32_t f3 = b(15, 13), rdp = b(4, 2) + 8, rs1p = b(9, 7) + 8, rd = b(11, 7), rs2 = b(6, 2);
  int32_t imm6 = (int32_t)((b(12, 12) << 5 | b(6, 2)) << 26) >> 26;
  switch (c & 3) {
    case 0: {
      uint32_t uw = b(5, 5) << 6 | b(12, 10) << 3 | b(6, 6) << 2, ud = b(6, 5) << 6 | b(12, 10) << 3;
      switch (f3) {
        case 0: { uint32_t im = b(10, 7) << 6 | b(12, 11) << 4 | b(5, 5) << 3 | b(6, 6) << 2; return im ? I(im, 2, 0, rdp, 0x13) : 0; }
        case 1: return I(ud, rs1p, 3, rdp, 0x07);
        case 2: return I(uw, rs1p, 2, rdp, 0x03);
        case 3: return I(ud, rs1p, 3, rdp, 0x03);
        case 4: {
          uint32_t u2 = b(5, 5) << 1 | b(6, 6), u1 = b(5, 5) << 1;
          switch (b(12, 10)) {
            case 0: return I(u2, rs1p, 4, rdp, 0x03);
            case 1: return b(6, 6) ? I(u1, rs1p, 1, rdp, 0x03) : I(u1, rs1p, 5, rdp, 0x03);
            case 2: return S(u2, rdp, rs1p, 0, 0x23);
            case 3: return b(6, 6) ? 0 : S(u1, rdp, rs1p, 1, 0x23);
          }
          return 0;
        }
        case 5: return S(ud, rdp, rs1p, 3, 0x27);
        case 6: return S(uw, rdp, rs1p, 2, 0x23);
        case 7: return S(ud, rdp, rs1p, 3, 0x23);
      }
      return 0;
    }
    case 1:
      switch (f3) {
        case 0: return I(imm6, rd, 0, rd, 0x13);
        case 1: return rd ? I(imm6, rd, 0, rd, 0x1B) : 0;
        case 2: return I(imm6, 0, 0, rd, 0x13);
        case 3:
          if (rd == 2) {
            int32_t im = (int32_t)((b(12, 12) << 9 | b(4, 3) << 7 | b(5, 5) << 6 | b(2, 2) << 5 | b(6, 6) << 4) << 22) >> 22;
            return im ? I(im, 2, 0, 2, 0x13) : 0;
          }
          return imm6 ? ((uint32_t)imm6 << 12 | rd << 7 | 0x37) : 0;
        case 4: {
          uint32_t sh = b(12, 12) << 5 | b(6, 2);
          switch (b(11, 10)) {
            case 0: return I(sh, rs1p, 5, rs1p, 0x13);
            case 1: return I(0x400 | sh, rs1p, 5, rs1p, 0x13);
            case 2: return I(imm6, rs1p, 7, rs1p, 0x13);
            case 3:
              if (!b(12, 12)) switch (b(6, 5)) {
                case 0: return R(0x20, rdp, rs1p, 0, rs1p, 0x33);
                case 1: return R(0, rdp, rs1p, 4, rs1p, 0x33);
                case 2: return R(0, rdp, rs1p, 6, rs1p, 0x33);
                case 3: return R(0, rdp, rs1p, 7, rs1p, 0x33);
              }
              else switch (b(6, 5)) {
                case 0: return R(0x20, rdp, rs1p, 0, rs1p, 0x3B);
                case 1: return R(0, rdp, rs1p, 0, rs1p, 0x3B);
                case 2: return R(1, rdp, rs1p, 0, rs1p, 0x33);
                case 3:
                  switch (b(4, 2)) {
                    case 0: return I(255, rs1p, 7, rs1p, 0x13);
                    case 1: return I(0x604, rs1p, 1, rs1p, 0x13);
                    case 2: return R(4, 0, rs1p, 4, rs1p, 0x3B);
                    case 3: return I(0x605, rs1p, 1, rs1p, 0x13);
                    case 4: return R(4, 0, rs1p, 0, rs1p, 0x3B);
                    case 5: return I(0xFFF, rs1p, 4, rs1p, 0x13);
                  }
                  return 0;
              }
          }
          return 0;
        }
        case 5: {
          uint32_t im = b(12, 12) << 11 | b(8, 8) << 10 | b(10, 9) << 8 | b(6, 6) << 7 | b(7, 7) << 6 | b(2, 2) << 5 | b(11, 11) << 4 | b(5, 3) << 1;
          im = (uint32_t)((int32_t)(im << 20) >> 20);
          return (im >> 20 & 1) << 31 | (im >> 1 & 0x3FF) << 21 | (im >> 11 & 1) << 20 | (im >> 12 & 0xFF) << 12 | 0x6F;
        }
        default: {
          uint32_t im = b(12, 12) << 8 | b(6, 5) << 6 | b(2, 2) << 5 | b(11, 10) << 3 | b(4, 3) << 1;
          im = (uint32_t)((int32_t)(im << 23) >> 23);
          return (im >> 12 & 1) << 31 | (im >> 5 & 0x3F) << 25 | rs1p << 15 | (f3 == 7 ? 1u : 0u) << 12 | (im >> 1 & 15) << 8 | (im >> 11 & 1) << 7 | 0x63;
        }
      }
    case 2: {
      uint32_t sh = b(12, 12) << 5 | b(6, 2), uw = b(3, 2) << 6 | b(12, 12) << 5 | b(6, 4) << 2, ud = b(4, 2) << 6 | b(12, 12) << 5 | b(6, 5) << 3;
      switch (f3) {
        case 0: return I(sh, rd, 1, rd, 0x13);
        case 1: return I(ud, 2, 3, rd, 0x07);
        case 2: return rd ? I(uw, 2, 2, rd, 0x03) : 0;
        case 3: return rd ? I(ud, 2, 3, rd, 0x03) : 0;
        case 4:
          if (!b(12, 12)) { if (!rs2) return rd ? I(0, rd, 0, 0, 0x67) : 0; return R(0, rs2, 0, 0, rd, 0x33); }
          if (!rs2) return rd ? I(0, rd, 0, 1, 0x67) : 0x00100073;
          return R(0, rs2, rd, 0, rd, 0x33);
        case 5: return S(b(9, 7) << 6 | b(12, 10) << 3, rs2, 2, 3, 0x27);
        case 6: return S(b(8, 7) << 6 | b(12, 9) << 2, rs2, 2, 2, 0x23);
        case 7: return S(b(9, 7) << 6 | b(12, 10) << 3, rs2, 2, 3, 0x23);
      }
      return 0;
    }
  }
  return 0;
}

// ------------------------------------------------------------------ execution
inline void ISS::exec() {
  uint64_t pa; uint32_t in;
  uint8_t *hp = lookup(pc, 2, pc, pa);
  if (!hp) raise(1, pc);
  uint16_t lo; memcpy(&lo, hp, 2);
  uint32_t raw = lo;
  int len = 2;
  if ((lo & 3) == 3) {
    uint16_t hi;
    if ((pc & 0xFFF) == 0xFFE) {
      uint64_t p2; uint8_t *h2 = lookup(pc + 2, 2, pc + 2, p2);
      if (!h2) raise(1, pc + 2);
      memcpy(&hi, h2, 2);
    } else memcpy(&hi, hp + 2, 2);
    raw |= (uint32_t)hi << 16; len = 4; in = raw;
  } else in = rvc_expand(lo);
  c.insn = raw; c.rvc = len == 2;
  if (!in) raise(2, raw);
#define ILL raise(2, raw)
  uint64_t npc = pc + len;
  uint32_t op = in & 0x7F, rd = in >> 7 & 31, f3 = in >> 12 & 7, rs1 = in >> 15 & 31, rs2 = in >> 20 & 31, f7 = in >> 25;
  uint64_t a = x[rs1], b = x[rs2];
  int64_t immI = (int32_t)in >> 20, immS = (int64_t)(int32_t)(((int32_t)in >> 25 << 5) | (int32_t)rd);
  switch (op) {
    case 0x37: wx(rd, (int64_t)(int32_t)(in & 0xFFFFF000)); break;
    case 0x17: wx(rd, pc + (int64_t)(int32_t)(in & 0xFFFFF000)); break;
    case 0x6F: {
      int64_t im = ((int64_t)(int32_t)in >> 31 << 20) | (in & 0xFF000) | (in >> 20 & 1) << 11 | (in >> 21 & 0x3FF) << 1;
      wx(rd, npc); npc = pc + im; break;
    }
    case 0x67: { if (f3) ILL; uint64_t t = (a + immI) & ~1ull; wx(rd, npc); npc = t; break; }
    case 0x63: {
      int64_t im = ((int64_t)(int32_t)in >> 31 << 12) | (in >> 7 & 1) << 11 | (in >> 25 & 0x3F) << 5 | (in >> 8 & 15) << 1;
      bool t;
      switch (f3) {
        case 0: t = a == b; break; case 1: t = a != b; break;
        case 4: t = (int64_t)a < (int64_t)b; break; case 5: t = (int64_t)a >= (int64_t)b; break;
        case 6: t = a < b; break; case 7: t = a >= b; break;
        default: ILL;
      }
      if (t) npc = pc + im;
      break;
    }
    case 0x03: {
      if (f3 == 7) ILL;
      int sz = 1 << (f3 & 3);
      uint64_t v = load(a + immI, sz);
      wx(rd, f3 & 4 ? v : (uint64_t)sx(v, 8 * sz)); break;
    }
    case 0x23: if (f3 > 3) ILL; store(a + immS, b, 1 << f3); break;
    case 0x13: {
      uint32_t sh = in >> 20 & 63, f6 = in >> 26; uint64_t r;
      switch (f3) {
        case 0: r = a + immI; break;
        case 2: r = (int64_t)a < immI; break;
        case 3: r = a < (uint64_t)immI; break;
        case 4: r = a ^ immI; break;
        case 6: r = a | immI; break;
        case 7: r = a & immI; break;
        case 1:
          if (f6 == 0) r = a << sh;
          else if (f6 == 0x0A) r = a | 1ull << sh;
          else if (f6 == 0x12) r = a & ~(1ull << sh);
          else if (f6 == 0x1A) r = a ^ 1ull << sh;
          else switch (in >> 20) {
            case 0x600: r = a ? __builtin_clzll(a) : 64; break;
            case 0x601: r = a ? __builtin_ctzll(a) : 64; break;
            case 0x602: r = __builtin_popcountll(a); break;
            case 0x604: r = sx(a, 8); break;
            case 0x605: r = sx(a, 16); break;
            default: ILL;
          }
          break;
        default:
          if (f6 == 0) r = a >> sh;
          else if (f6 == 0x10) r = (int64_t)a >> sh;
          else if (f6 == 0x12) r = a >> sh & 1;
          else if (f6 == 0x18) r = a >> sh | a << (-sh & 63);
          else if (in >> 20 == 0x287) { r = 0; for (int i = 0; i < 8; i++) if (a >> (8 * i) & 255) r |= 255ull << (8 * i); }
          else if (in >> 20 == 0x6B8) r = __builtin_bswap64(a);
          else ILL;
      }
      wx(rd, r); break;
    }
    case 0x1B: {
      uint32_t sh = in >> 20 & 31; uint32_t w = a; uint64_t r;
      if (f3 == 0) r = (int32_t)(a + immI);
      else if (f3 == 1) {
        if (f7 == 0) r = (int32_t)(w << sh);
        else if (in >> 26 == 2) r = (uint64_t)w << (in >> 20 & 63);
        else switch (in >> 20) {
          case 0x600: r = w ? __builtin_clz(w) : 32; break;
          case 0x601: r = w ? __builtin_ctz(w) : 32; break;
          case 0x602: r = __builtin_popcount(w); break;
          default: ILL;
        }
      } else if (f3 == 5) {
        if (f7 == 0) r = (int32_t)(w >> sh);
        else if (f7 == 0x20) r = (int32_t)w >> sh;
        else if (f7 == 0x30) r = (int32_t)(w >> sh | w << (-sh & 31));
        else ILL;
      } else ILL;
      wx(rd, r); break;
    }
    case 0x33: {
      uint64_t r;
#define K(f7, f3) ((f7) << 3 | (f3))
      switch (K(f7, f3)) {
        case K(0, 0): r = a + b; break; case K(0x20, 0): r = a - b; break;
        case K(0, 1): r = a << (b & 63); break; case K(0, 2): r = (int64_t)a < (int64_t)b; break;
        case K(0, 3): r = a < b; break; case K(0, 4): r = a ^ b; break;
        case K(0, 5): r = a >> (b & 63); break; case K(0x20, 5): r = (int64_t)a >> (b & 63); break;
        case K(0, 6): r = a | b; break; case K(0, 7): r = a & b; break;
        case K(0x20, 7): r = a & ~b; break; case K(0x20, 6): r = a | ~b; break; case K(0x20, 4): r = ~(a ^ b); break;
        case K(1, 0): r = a * b; break;
        case K(1, 1): r = ((__int128)(int64_t)a * (int64_t)b) >> 64; break;
        case K(1, 2): r = ((__int128)(int64_t)a * (unsigned __int128)b) >> 64; break;
        case K(1, 3): r = ((unsigned __int128)a * b) >> 64; break;
        case K(1, 4): r = !b ? ~0ull : (a == 1ull << 63 && b == ~0ull) ? a : (uint64_t)((int64_t)a / (int64_t)b); break;
        case K(1, 5): r = !b ? ~0ull : a / b; break;
        case K(1, 6): r = !b ? a : (a == 1ull << 63 && b == ~0ull) ? 0 : (uint64_t)((int64_t)a % (int64_t)b); break;
        case K(1, 7): r = !b ? a : a % b; break;
        case K(5, 1): r = clmul_lo(a, b); break; case K(5, 2): r = clmul_r(a, b); break; case K(5, 3): r = clmul_hi(a, b); break;
        case K(5, 4): r = (int64_t)a < (int64_t)b ? a : b; break; case K(5, 5): r = a < b ? a : b; break;
        case K(5, 6): r = (int64_t)a > (int64_t)b ? a : b; break; case K(5, 7): r = a > b ? a : b; break;
        case K(7, 5): r = b ? a : 0; break; case K(7, 7): r = b ? 0 : a; break;
        case K(0x10, 2): r = b + (a << 1); break; case K(0x10, 4): r = b + (a << 2); break; case K(0x10, 6): r = b + (a << 3); break;
        case K(0x30, 1): r = a << (b & 63) | a >> (-b & 63); break; case K(0x30, 5): r = a >> (b & 63) | a << (-b & 63); break;
        case K(0x24, 1): r = a & ~(1ull << (b & 63)); break; case K(0x24, 5): r = a >> (b & 63) & 1; break;
        case K(0x34, 1): r = a ^ 1ull << (b & 63); break; case K(0x14, 1): r = a | 1ull << (b & 63); break;
        default: ILL;
      }
      wx(rd, r); break;
    }
    case 0x3B: {
      uint64_t r; uint32_t wa = a, wb = b; int32_t sa = a, sb = b;
      switch (K(f7, f3)) {
        case K(0, 0): r = (int32_t)(wa + wb); break; case K(0x20, 0): r = (int32_t)(wa - wb); break;
        case K(0, 1): r = (int32_t)(wa << (wb & 31)); break; case K(0, 5): r = (int32_t)(wa >> (wb & 31)); break;
        case K(0x20, 5): r = sa >> (wb & 31); break;
        case K(1, 0): r = (int32_t)(wa * wb); break;
        case K(1, 4): r = !wb ? ~0ull : (sa == INT32_MIN && sb == -1) ? (int64_t)sa : (int64_t)(sa / sb); break;
        case K(1, 5): r = !wb ? ~0ull : (int64_t)(int32_t)(wa / wb); break;
        case K(1, 6): r = !wb ? (int64_t)sa : (sa == INT32_MIN && sb == -1) ? 0 : (int64_t)(sa % sb); break;
        case K(1, 7): r = !wb ? (int64_t)sa : (int64_t)(int32_t)(wa % wb); break;
        case K(4, 0): r = b + (uint64_t)wa; break;
        case K(4, 4): if (rs2) ILL; r = a & 0xFFFF; break;
        case K(0x10, 2): r = b + ((uint64_t)wa << 1); break; case K(0x10, 4): r = b + ((uint64_t)wa << 2); break;
        case K(0x10, 6): r = b + ((uint64_t)wa << 3); break;
        case K(0x30, 1): r = (int32_t)(wa << (wb & 31) | wa >> (-wb & 31)); break;
        case K(0x30, 5): r = (int32_t)(wa >> (wb & 31) | wa << (-wb & 31)); break;
        default: ILL;
      }
      wx(rd, r); break;
    }
    case 0x0F:
      if (f3 == 1) { /* fence.i */ }
      else if (f3 != 0) ILL;
      break;
    case 0x2F: {
      if (f3 != 2 && f3 != 3) ILL;
      int sz = 1 << f3; uint32_t fn = f7 >> 2;
      if (fn == 2) {
        if (rs2) ILL;
        if (a & (sz - 1)) raise(4, a);
        uint64_t v = load(a, sz); if (c.mmio) raise(5, a);
        res_v = true; res_a = c.paddr & ~63ull; wx(rd, sx(v, 8 * sz)); break;
      }
      if (fn == 3) {
        if (a & (sz - 1)) raise(6, a);
        uint64_t p; uint8_t *h = lookup(a, 1, a, p); if (!h) raise(7, a);
        bool ok = res_v && res_a == (p & ~63ull);
        if (hint && hint->valid && hint->rd_val != 0) ok = false;
        res_v = false;
        if (ok) store(a, b, sz);
        wx(rd, !ok); break;
      }
      switch (fn) { case 0: case 1: case 4: case 8: case 12: case 16: case 20: case 24: case 28: break; default: ILL; }
      if (a & (sz - 1)) raise(6, a);
      uint64_t p; uint8_t *h = lookup(a, 1, a, p); if (!h) raise(7, a);
      uint64_t v = 0; memcpy(&v, h, sz); v = sx(v, 8 * sz);
      uint64_t bb = sz == 4 ? (uint64_t)sx(b, 32) : b, r;
      uint64_t uv = sz == 4 ? (uint32_t)v : v, ub = sz == 4 ? (uint32_t)b : b;
      switch (fn) {
        case 0: r = v + bb; break; case 1: r = bb; break; case 4: r = v ^ bb; break; case 8: r = v | bb; break; case 12: r = v & bb; break;
        case 16: r = (int64_t)v < (int64_t)bb ? v : bb; break; case 20: r = (int64_t)v > (int64_t)bb ? v : bb; break;
        case 24: r = uv < ub ? v : bb; break; default: r = uv > ub ? v : bb; break;
      }
      store(a, r, sz); wx(rd, v); break;
    }
    case 0x73: {
      if (f3 == 0) {
        if (rd) ILL;
        if (f7 == 0x09) {
          if (priv == 0 || (priv == 1 && (mstatus & MS_TVM))) ILL;
          tlb_gen(); break;
        }
        if (rs1) ILL;
        switch (in >> 20) {
          case 0: raise(8 + priv, 0);
          case 1: raise(3, pc);
          case 0x102: {
            if (priv == 0 || (priv == 1 && (mstatus & MS_TSR))) ILL;
            int np = (mstatus & MS_SPP) ? 1 : 0;
            mstatus = (mstatus & ~(MS_SIE | MS_SPP)) | ((mstatus & MS_SPIE) ? MS_SIE : 0) | MS_SPIE;
            if (np != 3) mstatus &= ~MS_MPRV;
            npc = sepc; tlb_gen(); set_priv(np); break;
          }
          case 0x302: {
            if (priv != 3) ILL;
            int np = (mstatus >> 11) & 3;
            mstatus = (mstatus & ~(MS_MIE | MS_MPP)) | ((mstatus & MS_MPIE) ? MS_MIE : 0) | MS_MPIE;
            if (np != 3) mstatus &= ~MS_MPRV;
            npc = mepc; tlb_gen(); set_priv(np); break;
          }
          case 0x105: if (priv == 0 || (priv == 1 && (mstatus & MS_TW))) ILL; break;
          default: ILL;
        }
        break;
      }
      if (f3 == 4) ILL;
      int n = in >> 20; uint64_t src = f3 & 4 ? rs1 : a, old = 0;
      bool wr = (f3 & 3) == 1 || rs1 != 0;
      if (wr && (n >> 10) == 3) ILL;
      if (!csr_rd(n, old)) ILL;
      uint64_t base = old;
      if (n == 0x344) base = mip | ((menvcfg >> 63) ? 0 : 0);
      if (wr) csr_wr(n, (f3 & 3) == 1 ? src : (f3 & 3) == 2 ? base | src : base & ~src);
      wx(rd, old); break;
    }
    case 0x07: case 0x27: case 0x43: case 0x47: case 0x4B: case 0x4F: case 0x53: {
      if (!(mstatus & MS_FS)) ILL;
      if (op == 0x07) {
        if (f3 == 2) { uint64_t v = load(a + immI, 4); wf(rd, 0xFFFFFFFF00000000ull | v); }
        else if (f3 == 3) { uint64_t v = load(a + immI, 8); wf(rd, v); }
        else ILL;
        break;
      }
      if (op == 0x27) { if (f3 == 2) store(a + immS, f[rs2], 4); else if (f3 == 3) store(a + immS, f[rs2], 8); else ILL; break; }
      uint32_t rm = f3 == 7 ? frm : f3, fmt = f7 & 3;
      if (fmt > 1) ILL;
      auto need_rm = [&]() { if (rm > 4) ILL; softfloat_roundingMode = rm; };
      softfloat_exceptionFlags = 0;
      if (op != 0x53) {
        need_rm(); uint32_t rs3 = in >> 27;
        bool np = op == 0x4B || op == 0x4F, nc = op == 0x47 || op == 0x4F;   // negate product / addend
        if (fmt == 0) { float32_t p = fs(rs1), q = fs(rs2), r = fs(rs3); if (np) p.v ^= 1u << 31; if (nc) r.v ^= 1u << 31; float32_t t = f32_mulAdd(p, q, r); set_flags(); wfs(rd, t); }
        else { float64_t p = fd(rs1), q = fd(rs2), r = fd(rs3); if (np) p.v ^= 1ull << 63; if (nc) r.v ^= 1ull << 63; float64_t t = f64_mulAdd(p, q, r); set_flags(); wfd(rd, t); }
        break;
      }
      bool D = fmt == 1;
      switch (f7 >> 2) {
        case 0: need_rm(); if (D) { auto t = f64_add(fd(rs1), fd(rs2)); set_flags(); wfd(rd, t); } else { auto t = f32_add(fs(rs1), fs(rs2)); set_flags(); wfs(rd, t); } break;
        case 1: need_rm(); if (D) { auto t = f64_sub(fd(rs1), fd(rs2)); set_flags(); wfd(rd, t); } else { auto t = f32_sub(fs(rs1), fs(rs2)); set_flags(); wfs(rd, t); } break;
        case 2: need_rm(); if (D) { auto t = f64_mul(fd(rs1), fd(rs2)); set_flags(); wfd(rd, t); } else { auto t = f32_mul(fs(rs1), fs(rs2)); set_flags(); wfs(rd, t); } break;
        case 3: need_rm(); if (D) { auto t = f64_div(fd(rs1), fd(rs2)); set_flags(); wfd(rd, t); } else { auto t = f32_div(fs(rs1), fs(rs2)); set_flags(); wfs(rd, t); } break;
        case 11: need_rm(); if (rs2) ILL; if (D) { auto t = f64_sqrt(fd(rs1)); set_flags(); wfd(rd, t); } else { auto t = f32_sqrt(fs(rs1)); set_flags(); wfs(rd, t); } break;
        case 4:
          if (f3 > 2) ILL;
          if (D) { uint64_t p = f[rs1], q = f[rs2], s = f3 == 0 ? q : f3 == 1 ? ~q : p ^ q; wf(rd, (p & ~(1ull << 63)) | (s & 1ull << 63)); }
          else { uint32_t p = fs(rs1).v, q = fs(rs2).v, s = f3 == 0 ? q : f3 == 1 ? ~q : p ^ q; float32_t t; t.v = (p & 0x7FFFFFFF) | (s & 0x80000000); wfs(rd, t); }
          break;
        case 5: {
          if (f3 > 1) ILL;
          if (D) {
            float64_t p = fd(rs1), q = fd(rs2), t; bool pn = (p.v << 1) > (0x7FFull << 53), qn = (q.v << 1) > (0x7FFull << 53);
            bool lt = f64_lt_quiet(p, q) || (f64_eq(p, q) && (p.v >> 63));
            if (pn && qn) t.v = 0x7FF8000000000000ull; else if (pn) t = q; else if (qn) t = p; else t = (lt ^ (f3 == 1)) ? p : q;
            if (f64_isSignalingNaN(p) || f64_isSignalingNaN(q)) softfloat_exceptionFlags |= softfloat_flag_invalid;
            set_flags(); wfd(rd, t);
          } else {
            float32_t p = fs(rs1), q = fs(rs2), t; bool pn = (p.v << 1) > (0xFFu << 24), qn = (q.v << 1) > (0xFFu << 24);
            bool lt = f32_lt_quiet(p, q) || (f32_eq(p, q) && (p.v >> 31));
            if (pn && qn) t.v = 0x7FC00000; else if (pn) t = q; else if (qn) t = p; else t = (lt ^ (f3 == 1)) ? p : q;
            if (f32_isSignalingNaN(p) || f32_isSignalingNaN(q)) softfloat_exceptionFlags |= softfloat_flag_invalid;
            set_flags(); wfs(rd, t);
          }
          break;
        }
        case 8:
          need_rm();
          if (!D && rs2 == 1) { auto t = f64_to_f32(fd(rs1)); set_flags(); wfs(rd, t); }
          else if (D && rs2 == 0) { auto t = f32_to_f64(fs(rs1)); set_flags(); wfd(rd, t); }
          else ILL;
          break;
        case 20: {
          bool r;
          if (D) { auto p = fd(rs1), q = fd(rs2); if (f3 == 2) r = f64_eq(p, q); else if (f3 == 1) r = f64_lt(p, q); else if (f3 == 0) r = f64_le(p, q); else ILL; }
          else { auto p = fs(rs1), q = fs(rs2); if (f3 == 2) r = f32_eq(p, q); else if (f3 == 1) r = f32_lt(p, q); else if (f3 == 0) r = f32_le(p, q); else ILL; }
          set_flags(); wx(rd, r); break;
        }
        case 24: {
          need_rm(); uint64_t r; if (rs2 > 3) ILL;
          if (D) { auto p = fd(rs1); r = rs2 == 0 ? (int64_t)(int32_t)f64_to_i32(p, rm, true) : rs2 == 1 ? (int64_t)(int32_t)f64_to_ui32(p, rm, true) : rs2 == 2 ? f64_to_i64(p, rm, true) : f64_to_ui64(p, rm, true); }
          else { auto p = fs(rs1); r = rs2 == 0 ? (int64_t)(int32_t)f32_to_i32(p, rm, true) : rs2 == 1 ? (int64_t)(int32_t)f32_to_ui32(p, rm, true) : rs2 == 2 ? f32_to_i64(p, rm, true) : f32_to_ui64(p, rm, true); }
          set_flags(); wx(rd, r); break;
        }
        case 26: {
          need_rm(); if (rs2 > 3) ILL;
          if (D) { auto t = rs2 == 0 ? i32_to_f64((int32_t)a) : rs2 == 1 ? ui32_to_f64((uint32_t)a) : rs2 == 2 ? i64_to_f64(a) : ui64_to_f64(a); set_flags(); wfd(rd, t); }
          else { auto t = rs2 == 0 ? i32_to_f32((int32_t)a) : rs2 == 1 ? ui32_to_f32((uint32_t)a) : rs2 == 2 ? i64_to_f32(a) : ui64_to_f32(a); set_flags(); wfs(rd, t); }
          break;
        }
        case 28:
          if (rs2) ILL;
          if (f3 == 0) wx(rd, D ? f[rs1] : (uint64_t)(int64_t)(int32_t)f[rs1]);
          else if (f3 == 1) wx(rd, D ? fclass64(f[rs1]) : fclass32(fs(rs1).v));
          else ILL;
          break;
        case 30: if (rs2 || f3) ILL; wf(rd, D ? a : 0xFFFFFFFF00000000ull | (uint32_t)a); break;
        default: ILL;
      }
      break;
    }
    default: ILL;
  }
  pc = npc;
}

// ------------------------------------------------------------------ ELF64 loader
struct ElfInfo { uint64_t entry = 0, tohost = 0, fromhost = 0, end = 0; bool ok = false; };
inline ElfInfo parse_elf(const std::vector<uint8_t> &d, uint8_t *ram, uint64_t ram_size) {
  ElfInfo r; size_t n = d.size();
  if (n < 64 || memcmp(d.data(), "\177ELF\2", 5)) { fprintf(stderr, "not an ELF64 file\n"); return r; }
  auto g = [&](uint64_t o, int s) { uint64_t v = 0; if (o + s <= n) memcpy(&v, &d[o], s); return v; };
  r.entry = g(24, 8);
  uint64_t ph = g(32, 8), sh = g(40, 8); int pn = g(56, 2), sn = g(60, 2);
  for (int i = 0; i < pn; i++) {
    uint64_t p = ph + 56 * i; if (g(p, 4) != 1) continue;
    uint64_t off = g(p + 8, 8), pa = g(p + 24, 8), fsz = g(p + 32, 8), msz = g(p + 40, 8);
    if (pa < RAM_BASE || pa + msz > RAM_BASE + ram_size) { fprintf(stderr, "segment %lx+%lx outside RAM\n", pa, msz); return r; }
    if (off + fsz > n || fsz > msz) { fprintf(stderr, "truncated file\n"); return r; }
    memcpy(ram + pa - RAM_BASE, d.data() + off, fsz); memset(ram + pa - RAM_BASE + fsz, 0, msz - fsz);
    if (pa + msz > r.end) r.end = pa + msz;
  }
  for (int i = 0; i < sn; i++) {
    uint64_t s = sh + 64 * i; if (g(s + 4, 4) != 2) continue;
    uint64_t off = g(s + 24, 8), sz = g(s + 32, 8), lk = g(s + 40, 4), stro = g(sh + 64 * lk + 24, 8);
    for (uint64_t k = 0; k < sz / 24; k++) {
      uint64_t so = stro + g(off + 24 * k, 4); if (so + 9 > n) continue; const char *nm = (const char *)&d[so]; uint64_t v = g(off + 24 * k + 8, 8);
      if (!strcmp(nm, "tohost")) r.tohost = v; else if (!strcmp(nm, "fromhost")) r.fromhost = v;
    }
  }
  r.ok = true; return r;
}
inline ElfInfo load_elf(const char *path, uint8_t *ram, uint64_t ram_size) {
  FILE *fp = fopen(path, "rb"); if (!fp) { fprintf(stderr, "cannot open %s\n", path); return ElfInfo(); }
  fseek(fp, 0, SEEK_END); long n = ftell(fp); fseek(fp, 0, SEEK_SET);
  std::vector<uint8_t> d(n); bool ok = fread(d.data(), 1, n, fp) == (size_t)n; fclose(fp);
  return ok ? parse_elf(d, ram, ram_size) : ElfInfo();
}
