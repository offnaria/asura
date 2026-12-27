// stand-alone runner for the reference model:  iss prog.elf [max_insts] [-t]
#include "iss.h"
#include <chrono>
int main(int argc, char **argv) {
  uint64_t max = 200000000ull; bool trace = false; const char *path = nullptr; uint64_t mb = 256;
  std::vector<std::pair<std::string, uint64_t>> blobs;
  for (int i = 1; i < argc; i++) {
    if (!strcmp(argv[i], "-t")) trace = true;
    else if (!strcmp(argv[i], "-m")) mb = strtoull(argv[++i], 0, 0);
    else if (!strcmp(argv[i], "-b")) { std::string f = argv[++i]; uint64_t a = strtoull(argv[++i], 0, 0); blobs.push_back({f, a}); }
    else if (!path) path = argv[i];
    else max = strtoull(argv[i], 0, 0);
  }
  if (!path) return 2;
  ISS s(mb << 20);
  ElfInfo e = load_elf(path, s.ram, s.ram_size);
  if (!e.ok) return 2;
  for (auto &b : blobs) { FILE *f = fopen(b.first.c_str(), "rb"); if (!f) return 2; size_t n = fread(s.ram + b.second - RAM_BASE, 1, s.ram_size - (b.second - RAM_BASE), f); fclose(f); fprintf(stderr, "loaded %zu bytes at %lx\n", n, b.second); }
  s.reset(e.entry);
  uint64_t mtimecmp = ~0ull; uint32_t msip = 0;
  int code = -1;
  s.mmio_read = [&](uint64_t pa, int) -> uint64_t {
    if (pa == 0x0200BFF8) return s.mtime;
    if (pa == 0x02004000) return mtimecmp;
    if (pa == 0x02000000) return msip;
    if (pa == 0x10000005) return 0x60;
    return 0;
  };
  s.mmio_write = [&](uint64_t pa, uint64_t v, int) {
    if (pa == 0x02004000) mtimecmp = v;
    if (pa == 0x02000000) msip = v & 1;
    static bool dlab = false;
    if (pa == 0x10000003) dlab = v >> 7 & 1;
    if (pa == 0x10000000 && !dlab) { putchar((int)(v & 255)); fflush(stdout); }
    if (pa == 0x10000F00) code = v == 0x5555 ? 0 : (int)v;               // simulator exit port / test finisher
  };
  auto t0 = std::chrono::steady_clock::now();
  uint64_t n = 0;
  for (; n < max; n++) {
    if ((n & 63) == 0) {
      s.mtime++;
      s.mip = (s.mip & ~0x88ull) | (s.mtime >= mtimecmp ? 0x80 : 0) | (msip ? 8 : 0);
    }
    s.step();
    if (trace) {
      printf("%d %016lx (%08x)", s.c.priv, s.c.pc, s.c.insn);
      if (s.c.trap) printf(" TRAP %s%lu tval=%lx", s.c.intr ? "i" : "", s.c.cause, s.c.tval);
      if (s.c.rd_w) printf(" %c%d=%016lx", s.c.rd_fp ? 'f' : 'x', s.c.rd, s.c.rd_val);
      if (s.c.store) printf(" [%lx]<=%lx/%d", s.c.paddr, s.c.sdata, s.c.size);
      printf("\n");
    }
    if (e.tohost && s.c.store && s.c.paddr == e.tohost && s.c.sdata) {
      uint64_t v = s.c.sdata;
      if (v & 1) { code = (int)(v >> 1); break; }
      if ((v >> 56) == 1 && (v >> 48 & 255) == 1) putchar((int)(v & 255));
      else if (v >> 48 == 0) {   // syscall proxy: write(2)
        uint64_t *m = (uint64_t *)(s.ram + v - RAM_BASE);
        if (m[0] == 64) fwrite(s.ram + m[2] - RAM_BASE, 1, m[3], stdout);
      }
      memset(s.ram + e.tohost - RAM_BASE, 0, 8);
      if (e.fromhost) { uint64_t one = 1; memcpy(s.ram + e.fromhost - RAM_BASE, &one, 8); }
    }
    if (code >= 0) break;
  }
  double dt = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
  fflush(stdout);
  fprintf(stderr, "%s: exit=%d insts=%lu %.1f MIPS\n", path, code, s.ninst, n / dt / 1e6);
  return code == 0 ? 0 : 1;
}
