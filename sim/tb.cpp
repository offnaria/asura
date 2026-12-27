// Verilator test bench: DRAM + devices + lock-step comparison against the reference model
#include "Vcore.h"
#include "verilated.h"
#include "iss.h"
#include <chrono>
#include <deque>
#include <unordered_map>
#include <algorithm>

static Vcore *top;
static ISS *iss;
static std::vector<uint8_t> dram;
static uint64_t ram_size = 256ull << 20;
static uint64_t cycle = 0, ncommit = 0, nmis = 0, max_cycles = 200000000ull;
static uint64_t ev[32];
static uint64_t brtot = 0;
static std::vector<uint64_t> pcyc, pcnt; static bool prof = false; static uint64_t prof_last = 0;
static bool failed = false, finished = false, trace = false, quiet = false;
static int exit_code = -1;
static ElfInfo elf;
static uint64_t mtime_div = 100, mtime_v = 0, mtimecmp = ~0ull; static uint32_t msip = 0;
static uint64_t last_commit_cycle = 0;
struct Hist { uint64_t cyc, pc, val; uint32_t insn, info; };
static Hist hist[64]; static int hp = 0;
static std::string console;

static void dump_hist() {
  for (int i = 0; i < 64; i++) { Hist &h = hist[(hp + i) & 63]; if (h.pc) fprintf(stderr, "  [%lu] pc=%016lx insn=%08x %s%d=%016lx\n", h.cyc, h.pc, h.insn, h.info & 64 ? "f" : h.info & 32 ? "x" : "-", h.info & 31, h.val); }
}
static void fail(const char *msg) { if (failed) return; failed = true; fprintf(stderr, "\n*** MISMATCH at cycle %lu, instruction %lu: %s\n", cycle, ncommit, msg); }

static void check_exit() {
  if (elf.tohost && iss->c.store && iss->c.paddr == elf.tohost && iss->c.sdata) {
    uint64_t v = iss->c.sdata;
    if (v & 1) { exit_code = (int)(v >> 1); finished = true; }
    else if ((v >> 56) == 1 && (v >> 48 & 255) == 1) putchar((int)(v & 255));
  }
}

extern "C" void dpi_commit(unsigned long long pc, unsigned int info, unsigned long long val) {
  if (failed || finished) return;
  Hint h; h.valid = true; h.rd_val = val;
  iss->step(&h);
  Commit &c = iss->c;
  hist[hp] = {cycle, pc, val, c.insn, info}; hp = (hp + 1) & 63;
  if (trace) fprintf(stderr, "%lu %d %016llx %08x %s%u=%016llx\n", cycle, c.priv, pc, c.insn, info & 64 ? "f" : info & 32 ? "x" : "-", info & 31, val);
  char b[256];
  if (c.pc != pc) { snprintf(b, sizeof b, "pc: rtl %016llx ref %016lx", pc, c.pc); fail(b); }
  else if (c.trap) { snprintf(b, sizeof b, "ref took trap %lu (tval %lx) at pc %016llx, rtl retired it", c.cause, c.tval, pc); fail(b); }
  else if (c.rd_w != ((info & 0x60) != 0) || (c.rd_w && (c.rd != (int)(info & 31) || c.rd_fp != ((info >> 6) & 1) || c.rd_val != val))) {
    snprintf(b, sizeof b, "pc %016llx insn %08x: rtl %s%u=%016llx ref %s%d=%016lx", pc, c.insn, info & 64 ? "f" : info & 32 ? "x" : "none", info & 31, val, c.rd_fp ? "f" : c.rd_w ? "x" : "none", c.rd, c.rd_val);
    fail(b);
  }
  if (info & 128) brtot++;
  if (prof) { uint64_t k = (pc - RAM_BASE) >> 1; if (k < pcyc.size()) { pcyc[k] += cycle - prof_last; pcnt[k]++; } prof_last = cycle; }
  ncommit++; last_commit_cycle = cycle;
  check_exit();
}
extern "C" void dpi_trap(unsigned long long pc, unsigned long long cause, unsigned long long tval) {
  if (failed || finished) return;
  Hint h; h.valid = true; h.intr = cause >> 63; h.cause = cause & 63; h.rd_val = 0;
  iss->step(&h);
  Commit &c = iss->c;
  if (trace) fprintf(stderr, "%lu TRAP %016llx cause=%llx tval=%llx\n", cycle, pc, cause, tval);
  hist[hp] = {cycle, pc, tval, 0xFFFFFFFF, (uint32_t)(cause & 31)}; hp = (hp + 1) & 63;
  char b[256];
  if (!c.trap || c.pc != pc || c.cause != (cause & 63) || (!h.intr && c.tval != tval)) {
    snprintf(b, sizeof b, "trap: rtl pc=%016llx cause=%llx tval=%llx, ref %s pc=%016lx cause=%lx tval=%lx", pc, cause, tval, c.trap ? "trap" : "no trap", c.pc, c.cause, c.tval); fail(b);
  }
  last_commit_cycle = cycle;
}
static std::unordered_map<uint64_t, uint64_t> mispc;
extern "C" void dpi_misp(unsigned long long pc, unsigned int cft) { if (prof) mispc[pc << 4 | (cft & 7)]++; }
static uint64_t pipe_lo = 0, pipe_hi = 0; static FILE *pipe_f = nullptr;
struct PipeRec { uint64_t pc; int f, r, i, d, c; }; static std::vector<PipeRec> *pipe_v = nullptr;      // capture for the web page
extern "C" int dpi_pipe_on() { return (pipe_f || pipe_v) && cycle >= pipe_lo && cycle < pipe_hi; }
extern "C" void dpi_pipe(unsigned long long pc, int f, int r, int i, int d, int c) { if (pipe_f) fprintf(pipe_f, "%llx %d %d %d %d %d\n", pc, f, r, i, d, c); if (pipe_v) pipe_v->push_back({pc, f, r, i, d, c}); }
static bool wfi_idle = false; static uint64_t wfi_cycles = 0;
extern "C" void dpi_wfi() { wfi_idle = true; }
extern "C" void dpi_event(unsigned int k, unsigned int n) { ev[k & 31] += n; }

// ------------------------------------------------------------------ DRAM: fixed latency + one line per `gap` cycles
struct Rd { uint64_t due; uint8_t id; uint8_t d[64]; };
static std::deque<Rd> rdq; static int dram_lat = 160, dram_gap = 2; static uint64_t next_slot = 0;
static uint64_t dram_rd = 0, dram_wr = 0;
static void dram_eval() {
  // sample requests (values set up before the rising edge)
  if (top->mq_v && top->mq_rdy) {
    uint64_t a = ((uint64_t)top->mq_la << 6) - RAM_BASE;
    if (a + 64 <= ram_size) {
      if (top->mq_we) { memcpy(&dram[a], &top->mq_d, 64); dram_wr++; }
      else { Rd r; r.due = std::max(cycle + dram_lat, next_slot); r.id = top->mq_id; memcpy(r.d, &dram[a], 64); rdq.push_back(r); dram_rd++; next_slot = r.due + dram_gap; }
    } else if (!top->mq_we) { Rd r; r.due = cycle + dram_lat; r.id = top->mq_id; memset(r.d, 0, 64); rdq.push_back(r); }
  }
}
static void dram_drive() {
  top->mr_v = 0;
  if (!rdq.empty() && rdq.front().due <= cycle) { top->mr_v = 1; top->mr_id = rdq.front().id; memcpy(&top->mr_d, rdq.front().d, 64); rdq.pop_front(); }
  top->mq_rdy = 1;
}

// ------------------------------------------------------------------ devices
static int mm_cnt = 0;
static void dev_drive() {
  top->mm_ack = 0;
  if (!top->mm_v) { mm_cnt = 0; return; }
  if (++mm_cnt < 8) return;
  mm_cnt = 0; top->mm_ack = 1;
  uint64_t a = top->mm_a, d = top->mm_wd, r = 0;
  if (top->mm_we) {
    static bool dlab = false;
    if (a == 0x10000003) dlab = d >> 7 & 1;
    else if (a == 0x10000000) { if (!dlab) { char ch = (char)d; if (!quiet) { putchar(ch); fflush(stdout); } console += ch; } }
    else if (a == 0x10000F00) { exit_code = (uint32_t)d == 0x5555 ? 0 : (int)(uint32_t)d; finished = true; }
    else if (a == 0x02000000) msip = d & 1;
    else if (a == 0x02004000) mtimecmp = d;
    else if (a == 0x0200BFF8) mtime_v = d;
  } else {
    if (a == 0x10000005) r = 0x60;
    else if (a == 0x02000000) r = msip;
    else if (a == 0x02004000) r = mtimecmp;
    else if (a == 0x0200BFF8) r = mtime_v;
  }
  top->mm_rd = r;
}

#ifndef ASURA_WEB
int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  const char *path = nullptr; std::vector<std::pair<std::string, uint64_t>> blobs; bool stats = false; uint64_t progress = 0;
  for (int i = 1; i < argc; i++) {
    std::string a = argv[i];
    if (a == "-t") trace = true; else if (a == "-q") quiet = true; else if (a == "-s") stats = true;
    else if (a == "-pipe") { pipe_lo = strtoull(argv[++i], 0, 0); pipe_hi = pipe_lo + strtoull(argv[++i], 0, 0); pipe_f = fopen("/tmp/pipe.txt", "w"); }
    else if (a == "-prof") { prof = true; pcyc.assign(1 << 20, 0); pcnt.assign(1 << 20, 0); }
    else if (a == "-c") max_cycles = strtoull(argv[++i], 0, 0);
    else if (a == "-lat") dram_lat = atoi(argv[++i]);
    else if (a == "-div") mtime_div = atoi(argv[++i]);
    else if (a == "-p") progress = strtoull(argv[++i], 0, 0);
    else if (a == "-b") { std::string f = argv[++i]; blobs.push_back({f, strtoull(argv[++i], 0, 0)}); }
    else path = argv[i];
  }
  if (!path) { fprintf(stderr, "usage: Vcore [-t] [-q] [-s] [-c maxcycles] prog.elf\n"); return 2; }
  iss = new ISS(ram_size); dram.assign(ram_size, 0);
  elf = load_elf(path, iss->ram, ram_size); if (!elf.ok) return 2;
  for (auto &b : blobs) { FILE *f = fopen(b.first.c_str(), "rb"); if (!f) { fprintf(stderr, "cannot open %s\n", b.first.c_str()); return 2; } size_t n = fread(iss->ram + b.second - RAM_BASE, 1, ram_size - (b.second - RAM_BASE), f); fclose(f); (void)n; }
  memcpy(dram.data(), iss->ram, ram_size);
  iss->reset(elf.entry);
  top = new Vcore;
  top->clk = 0; top->rst = 1; top->mtip = top->msip = top->meip = top->seip = 0; top->mtime = 0; top->mr_v = 0; top->mq_rdy = 1; top->mm_ack = 0;
  for (int i = 0; i < 8; i++) { top->clk = 0; top->eval(); top->clk = 1; top->eval(); }
  top->rst = 0;
  auto t0 = std::chrono::steady_clock::now();
  while (!failed && !finished && cycle < max_cycles) {
    top->clk = 0; dram_drive(); dev_drive();
    if (wfi_idle) { mtime_v++; wfi_cycles++; last_commit_cycle = cycle; wfi_idle = false; }     // idle: time runs mtime_div times faster
    else if (cycle % mtime_div == 0) mtime_v++;
    top->mtime = mtime_v; top->mtip = mtime_v >= mtimecmp; top->msip = msip; iss->mtime = mtime_v;
    top->eval();
    dram_eval();
    top->clk = 1; top->eval();
    cycle++;
    if (cycle - last_commit_cycle > 20000) { fprintf(stderr, "\n*** no instruction retired for 20000 cycles (cycle %lu, last pc ...)\n", cycle); failed = true; }
    if (progress && cycle % progress == 0) fprintf(stderr, "[%lu cycles, %lu insts, pc %lx, %.0f s]\n", cycle, ncommit, iss->pc, std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count());
  }
  double dt = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
  top->final(); fflush(stdout);
  if (pipe_f) fclose(pipe_f);
  if (failed) { dump_hist(); fprintf(stderr, "%s: FAILED\n", path); return 1; }
  if (!finished) { fprintf(stderr, "%s: TIMEOUT after %lu cycles (%lu insts)\n", path, cycle, ncommit); return 1; }
  fprintf(stderr, "%s: exit=%d cycles=%lu insts=%lu IPC=%.3f  (%.1f kHz)\n", path, exit_code, cycle, ncommit, (double)ncommit / cycle, cycle / dt / 1e3);
  if (stats) {
    static const char *nm[] = {"branch mispredicts", "commit flushes", "memory-order replays", "cycles: rename empty", "cycles: rename stalled", "  .. issue queues full", "  .. ROB full", "  .. other resource",
      "load pipe passes", "  L1D misses", "  failed passes", "  store forwards", "  blocked by store", "F3 redirects", "F2 overrides", "uops renamed", "slots lost: front end", "slots lost: back end", "  stall: serialising", "  stall: int registers", "  stall: fp registers", "  stall: load queue", "  stall: store queue", "  stall: checkpoints", "  stall: ROB", "  stall: other", "loads renamed to a store", "  .. wrong guesses"};
    for (int i = 0; i < 28; i++) fprintf(stderr, "  %-24s %12lu  (%.2f /ki)\n", nm[i], ev[i], 1e3 * ev[i] / ncommit);
    fprintf(stderr, "  %-24s %12lu  (%.2f%% mispredicted)\n", "control transfers", brtot, 100.0 * ev[0] / (brtot ? brtot : 1));
    fprintf(stderr, "  %-24s %12lu reads, %lu writes\n", "DRAM lines", dram_rd, dram_wr);
  }
  if (prof) { FILE *f = fopen("/tmp/prof.txt", "w"); for (size_t i = 0; i < pcyc.size(); i++) if (pcnt[i]) fprintf(f, "%lx %lu %lu\n", RAM_BASE + 2 * i, pcnt[i], pcyc[i]); fclose(f);
    std::vector<std::pair<uint64_t, uint64_t>> v; for (auto &m : mispc) v.push_back({m.second, m.first}); std::sort(v.rbegin(), v.rend());
    f = fopen("/tmp/misp.txt", "w"); for (auto &m : v) fprintf(f, "%lu %lx %lu\n", m.first, m.second >> 4, m.second & 7); fclose(f); }
  return exit_code == 0 ? 0 : 1;
}
#endif
