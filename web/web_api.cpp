// Browser front end of the simulator: the same Verilated RTL and the same lock-step checker as the command-line test
// bench, driven through a handful of exported functions.
#define ASURA_WEB
#include "../sim/tb.cpp"
#include "disasm.h"
#include <emscripten.h>
#define API extern "C" EMSCRIPTEN_KEEPALIVE
static VerilatedContext *ctx = nullptr;
static std::vector<PipeRec> pv; static std::vector<int> packed; static size_t con_sent = 0; static std::string tmp;
API uint8_t *asura_buf(int n) { static std::vector<uint8_t> b; b.assign(n, 0); return b.data(); }     // the page copies an ELF file here
API int asura_load(const uint8_t *file, int len) {
  delete top; delete iss; delete ctx;
  ctx = new VerilatedContext; ram_size = 16u << 20;
  iss = new ISS(ram_size); elf = parse_elf(std::vector<uint8_t>(file, file + len), iss->ram, ram_size); if (!elf.ok) { top = nullptr; return 1; }
  dram.assign(iss->ram, iss->ram + ram_size); iss->reset(elf.entry);
  cycle = ncommit = nmis = 0; memset(ev, 0, sizeof ev); brtot = 0; failed = finished = false; quiet = true; exit_code = -1;
  mtime_v = 0; mtimecmp = ~0ull; msip = 0; last_commit_cycle = 0; console.clear(); con_sent = 0; rdq.clear(); next_slot = 0; dram_rd = dram_wr = 0; wfi_idle = false; mm_cnt = 0;
  pv.clear(); pipe_v = &pv; pipe_lo = pipe_hi = 0;
  top = new Vcore(ctx); top->meip = top->seip = 0; top->rst = 1;
  for (int i = 0; i < 8; i++) { top->clk = 0; top->mr_v = 0; top->mm_ack = 0; top->mq_rdy = 0; top->eval(); top->clk = 1; top->eval(); }
  top->rst = 0; return elf.entry == RAM_BASE ? 0 : 2;
}
// record the pipeline timing of everything that commits in cycles [lo, lo+len)
API void asura_capture(double lo, double len) { pv.clear(); pipe_lo = (uint64_t)lo; pipe_hi = pipe_lo + (uint64_t)len; }
API int asura_run(int n) {                 // 0 running, 1 finished, 2 mismatch or hang
  while (n-- > 0 && !failed && !finished) {
    top->clk = 0; dram_drive(); dev_drive();
    if (wfi_idle) { mtime_v++; last_commit_cycle = cycle; wfi_idle = false; } else if (cycle % mtime_div == 0) mtime_v++;
    top->mtime = mtime_v; top->mtip = mtime_v >= mtimecmp; top->msip = msip; iss->mtime = mtime_v;
    top->eval(); dram_eval(); top->clk = 1; top->eval(); cycle++;
    if (cycle - last_commit_cycle > 20000) fail("no instruction retired for 20000 cycles");
  }
  return failed ? 2 : finished ? 1 : 0;
}
API double asura_stat(int k) {
  switch (k) { case 0: return cycle; case 1: return ncommit; case 2: return brtot; case 3: return ev[0]; case 4: return exit_code; case 5: return ev[26]; case 6: return ev[11]; case 7: return ev[9]; case 8: return ev[15]; }
  return 0;
}
API const char *asura_console() { tmp = console.substr(con_sent); con_sent = console.size(); return tmp.c_str(); }
API int asura_pipe_n() { return (int)pv.size(); }
API int *asura_pipe() {                     // {pc, fetch, rename, issue, done, commit} per instruction
  packed.clear(); for (auto &p : pv) { packed.push_back((int)(uint32_t)p.pc); packed.push_back(p.f); packed.push_back(p.r); packed.push_back(p.i); packed.push_back(p.d); packed.push_back(p.c); }
  return packed.data();
}
API const char *asura_disasm(double pc) {
  uint64_t a = (uint64_t)pc - RAM_BASE; if (a + 4 > ram_size) return "?";
  uint32_t w; memcpy(&w, iss->ram + a, 4); bool c = (w & 3) != 3; if (c) w = ISS::rvc_expand(w & 0xFFFF);
  static char b[96]; disasm(w, (uint64_t)pc, b, sizeof b); return b;
}
