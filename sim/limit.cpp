// Dataflow-limit model on the reference trace: what IPC could an ideal machine reach with given latencies/widths?
#include "iss.h"
#include <map>
#include <unordered_map>
struct Cfg { const char *nm; int width, window, load, mul, alu_ports, ld_ports, taken, fwd; bool mvelim; int fuse; int ldld; int ld64; int blocks = 0; int fwdl = 0; };   // fuse: 0 none, 2/3 = max register sources of a collapsed ALU pair
int main(int argc, char **argv) {
  uint64_t skip = argc > 2 ? strtoull(argv[2], 0, 0) : 0, len = argc > 3 ? strtoull(argv[3], 0, 0) : 2000000;
  bool prof = argc > 4; std::vector<uint64_t> pcyc(1 << 20, 0), pcnt(1 << 20, 0);
  Cfg cfgs[] = {
    {"one aligned 32B block/cycle (now)",   8, 256, 4, 3, 6, 3, 9, 5, true, 2, 3, 4, 1},
    {"one unaligned 32B window/cycle",      8, 256, 4, 3, 6, 3, 9, 5, true, 2, 3, 4, 3},
    {"two blocks/cycle",                    8, 256, 4, 3, 6, 3, 9, 5, true, 2, 3, 4, 2},
    {"one block + memory renaming",         8, 256, 4, 3, 6, 3, 9, 1, true, 2, 3, 4, 1},
    {"two blocks + memory renaming",        8, 256, 4, 3, 6, 3, 9, 1, true, 2, 3, 4, 2},
  };
  for (auto &g : cfgs) {
    ISS s(64 << 20); ElfInfo e = load_elf(argv[1], s.ram, s.ram_size); if (!e.ok) return 1; s.reset(e.entry);
    s.mmio_read = [](uint64_t, int) -> uint64_t { return 0x60; };
    for (uint64_t i = 0; i < skip; i++) s.step();
    std::vector<uint64_t> rx(64, 0), rx8(64, 0); struct P { bool ok = false; uint32_t s1 = 0, s2 = 0; uint64_t r1 = 0, r2 = 0, n = 0; bool imm = false; } prod[32]; std::unordered_map<uint64_t, uint64_t> mem;    // ready times
    std::vector<uint64_t> ret(g.window, 0); std::unordered_map<uint64_t, int> aluu, ldu; uint64_t fc = 0; int fn = 0, ft = 0; uint64_t blk = ~0ull; int nb = 0; uint64_t fbc = 0; uint64_t wstart = 0; uint64_t lastret = 0, n = 0; int retn = 0;
    for (; n < len; n++) {
      s.step(); Commit &c = s.c; if (c.trap) continue;
      uint32_t in = c.rvc ? ISS::rvc_expand(c.insn) : c.insn; uint32_t op = in & 0x7F, rs1 = in >> 15 & 31, rs2 = in >> 20 & 31, f7 = in >> 25, f3 = in >> 12 & 7;
      // fetch slot
      if (fn == g.width) { fc++; fn = 0; ft = 0; }
      uint64_t w = ret[n % g.window]; if (w > fc) { fc = w; fn = 0; ft = 0; }
      if (g.blocks) {          // front end delivers fetch blocks into a buffer, rename takes `width` per cycle
        uint64_t last = c.pc + (c.rvc ? 0 : 2); bool nw = false;
        if (g.blocks == 3) nw = blk == ~0ull || last >= wstart + 32 || last < wstart; else nw = blk == ~0ull || (last >> 5) != blk;
        if (nw) { if (blk == ~0ull || ++nb >= (g.blocks == 2 ? 2 : 1)) { fbc++; nb = 0; } blk = last >> 5; wstart = c.pc; if (fbc + 24 < fc) fbc = fc - 24; }
        if (fbc > fc) { fc = fbc; fn = 0; }
      }
      fn++; uint64_t disp = fc + 1;
      uint64_t rdy = disp; auto src = [&](uint32_t r) { if (r) rdy = std::max(rdy, rx[r]); };
      bool ld = op == 3 || op == 7, st = op == 0x23 || op == 0x27;
      bool u1 = op != 0x37 && op != 0x17 && op != 0x6F, u2 = op == 0x33 || op == 0x3B || op == 0x63;
      auto simple1 = [&](bool &imm) { imm = op == 0x13 || op == 0x1B; uint32_t fk = f7 << 3 | f3;   // cheap first operations
        if (op == 0x33) return fk == 4 || fk == 6 || fk == 7 || fk == (0x20 << 3 | 7) || fk == (0x20 << 3 | 6) || fk == (0x20 << 3 | 4) || fk == (7 << 3 | 5) || fk == (7 << 3 | 7);
        if (op == 0x13) return f3 == 4 || f3 == 6 || f3 == 7 || (f3 == 5 && (in >> 26) == 0) || (f3 == 1 && (in >> 26) == 0);
        if (op == 0x1B) return f3 == 5 && f7 == 0; return false; };
      auto simple2 = [&]() { uint32_t fk = f7 << 3 | f3;
        if (op == 0x33) return fk == 0 || fk == 4 || fk == 6 || fk == 7 || fk == (0x20 << 3) || fk == (0x20 << 3 | 7) || fk == (0x20 << 3 | 6) || fk == (0x20 << 3 | 4);
        if (op == 0x13) return f3 == 4 || f3 == 6 || f3 == 7 || f3 == 0 || (f3 == 5 && (in >> 26) == 0x12);
        if (op == 0x3B) return fk == (4 << 3 | 4) || fk == 0; return false; };
      bool im1 = false; bool s1ok = simple1(im1); uint64_t raw1 = std::max(disp, rs1 ? rx[rs1] : 0), raw2 = std::max(disp, u2 && rs2 ? rx[rs2] : 0);
      if (g.fuse && simple2()) {
        // try to look through the producer of the later-arriving operand
        uint32_t late = (u2 && rs2 && rx[rs2] > (rs1 ? rx[rs1] : 0)) ? rs2 : rs1, oth = late == rs1 ? (u2 ? rs2 : 0) : rs1;
        P &q = prod[late]; bool imm2 = op == 0x13;
        int nsrc = (q.s1 ? 1 : 0) + (q.s2 ? 1 : 0) + (oth ? 1 : 0);
        if (late && q.ok && n - q.n < 8 && nsrc <= g.fuse && !(q.imm && imm2)) { rdy = std::max({disp, q.r1, q.r2, oth ? rx[oth] : 0}); }
        else { src(rs1); if (u2) src(rs2); }
      } else if (ld && g.ldld < g.load) { if (rs1) rdy = std::max(rdy, rx8[rs1] ? rx8[rs1] : rx[rs1]); }
      else { if (u1) src(rs1); if (u2) src(rs2); }
      bool mv = g.mvelim && ((op == 0x13 && f3 == 0 && (in >> 20) == 0) || (op == 0x33 && f7 == 0 && f3 == 0 && (rs1 == 0 || rs2 == 0)));
      uint64_t t = rdy, lat = 1;
      if (mv || (op == 0x6F && !c.rd_w)) { lat = 0; }
      else if (ld) { while (ldu[t] >= g.ld_ports) t++; ldu[t]++; lat = (op == 3 && f3 == 3) ? g.ld64 : g.load; uint64_t k = c.paddr >> 3; auto it = mem.find(k); if (it != mem.end() && it->second > t) lat = std::max<uint64_t>(it->second - t + g.fwd - 1, g.load); else if (it != mem.end() && it->second + 60 > t && g.fwd < g.load) lat = g.fwd; }
      else if (st) { uint64_t d = std::max(disp, rs2 && op == 0x23 ? rx[rs2] : 0); mem[c.paddr >> 3] = std::max(d, t) + 1; lat = 1; t = std::max(t, d); }
      else { while (aluu[t] >= g.alu_ports) t++; aluu[t]++; if ((op == 0x33 || op == 0x3B) && f7 == 1) lat = f3 < 4 ? g.mul : 12; }
      uint64_t done = t + lat;
      if (c.rd_w && !c.rd_fp) { rx[c.rd] = done; rx8[c.rd] = (ld && op == 3 && f3 == 3) ? done - (g.ld64 - g.ldld) : 0; P &q = prod[c.rd]; q.ok = s1ok; q.s1 = rs1; q.s2 = u2 ? rs2 : 0; q.r1 = raw1; q.r2 = raw2; q.n = n; q.imm = im1; } uint64_t lr0 = lastret;
      if (done > lastret) { lastret = done; retn = 1; } else if (++retn > g.width) { lastret++; retn = 1; }
      ret[n % g.window] = lastret; if (prof && &g == &cfgs[0]) { uint64_t k = (c.pc - RAM_BASE) >> 1; if (k < pcyc.size()) { pcyc[k] += lastret - lr0; pcnt[k]++; } }
      bool taken = c.npc != c.pc + (c.rvc ? 2 : 4);
      if (g.blocks) { if (taken) blk = ~0ull - 1; } else if (taken && ++ft >= g.taken) { fc++; fn = 0; ft = 0; }
      if ((n & 0xFFFF) == 0) { if (aluu.size() > 200000) { aluu.clear(); ldu.clear(); } if (mem.size() > 300000) mem.clear(); }
    }
    printf("%-44s IPC %.2f\n", g.nm, (double)n / lastret); fflush(stdout);
    if (prof && &g == &cfgs[0]) { FILE *f = fopen("/tmp/lprof.txt", "w"); for (size_t i = 0; i < pcyc.size(); i++) if (pcnt[i]) fprintf(f, "%lx %lu %lu\n", RAM_BASE + 2 * i, pcnt[i], pcyc[i]); fclose(f); return 0; }
  }
}
