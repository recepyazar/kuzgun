// Kuzgun Verilator testbench: ELF loader, DRAM model, tohost handling,
// commit trace (Spike-compatible subset) and performance report.
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <string>
#include <vector>
#include <fstream>
#include <elf.h>
#include <fcntl.h>
#include <unistd.h>
#include "Vkz_soc.h"
#include "verilated.h"
#include "cosim_spike.h"
#if VM_COVERAGE
#include "verilated_cov.h"
#endif
#include "svdpi.h"

static const uint64_t DRAM_BASE = 0x80000000ull;
static uint64_t DRAM_SIZE = 256ull << 20;
static std::vector<uint8_t> dram;
static FILE *trace_fp = nullptr;
static bool uart_quiet = false;
static bool uart_rx = false;         // +uart-rx: terminal input goes to the UART receiver

static inline bool in_dram(uint64_t a) { return a >= DRAM_BASE && a < DRAM_BASE + DRAM_SIZE; }

// Boot ROM at 0x1000 (same reset vector as Spike):
//   auipc t0,0 ; addi a1,t0,32 ; csrr a0,mhartid ; ld t0,24(t0) ; jr t0 ; .dword entry ; dtb @0x1020
static const uint64_t BROM_BASE = 0x1000;
static std::vector<uint8_t> brom(0x10000, 0);
// boot ROM for one image per hart (+elf-hart=): jump to the entry of image
// mhartid (table at +64), a1 = dtb at +128
static void brom_init_harts(const std::vector<uint64_t> &entries, const std::vector<uint8_t> &dtb) {
  uint32_t code[8] = {0x00000297,    // auipc t0, 0
                      0xf1402573,    // csrr  a0, mhartid
                      0x00351313,    // slli  t1, a0, 3
                      0x00530333,    // add   t1, t1, t0
                      0x04033303,    // ld    t1, 64(t1)
                      0x08028593,    // addi  a1, t0, 128
                      0x00030067,    // jr    t1
                      0};
  memcpy(&brom[0], code, sizeof(code));
  for (size_t h = 0; h < entries.size() && h < 8; h++) memcpy(&brom[64 + 8 * h], &entries[h], 8);
  if (!dtb.empty() && dtb.size() < brom.size() - 128) memcpy(&brom[128], dtb.data(), dtb.size());
}
static void brom_init(uint64_t entry, const std::vector<uint8_t> &dtb) {
  uint32_t code[6] = {0x00000297, 0x02028593, 0xf1402573, 0x0182b283, 0x00028067, 0};
  memcpy(&brom[0], code, sizeof(code));
  memcpy(&brom[24], &entry, 8);
  if (!dtb.empty() && dtb.size() < brom.size() - 32) memcpy(&brom[32], dtb.data(), dtb.size());
}

extern "C" long long kz_mem_read(long long addr) {
  uint64_t a = (uint64_t)addr;
  uint64_t v;
  if (a >= BROM_BASE && a + 8 <= BROM_BASE + brom.size()) { memcpy(&v, &brom[a - BROM_BASE], 8); return (long long)v; }
  if (!in_dram(a) || !in_dram(a + 7)) return 0;
  memcpy(&v, &dram[a - DRAM_BASE], 8);
  return (long long)v;
}
extern "C" void kz_mem_write(long long addr, long long data, char mask) {
  uint64_t a = (uint64_t)addr;
  if (!in_dram(a) || !in_dram(a + 7)) return;
  for (int b = 0; b < 8; b++)
    if ((mask >> b) & 1) dram[a - DRAM_BASE + b] = (uint8_t)((uint64_t)data >> (8 * b));
}
static int finish_code = -1;
// memory-system statistics (ids: ST_* in rtl/kz_pkg.sv)
static uint64_t st[64];
extern "C" void kz_stat(int id, int n) { if (id >= 0 && id < 64) st[id] += (uint64_t)n; }
enum { IC_ACC, IC_MISS, IC_STALL, DC_LD, DC_LD_MISS, DC_LD_MERGE, DC_ST_MISS, DC_PTW_MISS, DC_WB,
       LSU_MSTALL, LMQ_FULL, ROB_MEM, ROB_STALL, L2_RD, L2_RD_MISS, L2_WR, L2_WR_MISS, DRAM_RD,
       DRAM_WR, PF_ISSUE, PF_USEFUL, PF_LATE, DC_MSHR_FULL, L2_RD_MERGE, IPF_ISSUE, IPF_USEFUL,
       IPF_LATE, IC_RDLOST, TD_RETIRE, TD_BS_MISP, TD_BS_FLUSH, TD_FE_ICACHE, TD_FE_ITLB, TD_FE_OTHER,
       TD_MEM_MISS, TD_MEM_TLB, TD_MEM_OTHER, TD_DIV, TD_FPU, TD_MUL, TD_CORE, TD_SERIAL, TD_TRAP,
       TD_CFLIMIT, TD_DISPATCH, TD_MEM_OPND, TD_MEM_QUEUE, TD_IDLE, LD_EARLY, BP_WAIT, BP_UQFULL };
static void print_topdown() {
  uint64_t tot = 0;
  for (int i = TD_RETIRE; i <= TD_CFLIMIT; i++) tot += st[i];
  tot += st[TD_MEM_OPND] + st[TD_MEM_QUEUE];
  if (!tot) return;
  auto p = [&](int i) { return 100.0 * st[i] / tot; };
  double bs = p(TD_BS_MISP) + p(TD_BS_FLUSH), fe = p(TD_FE_ICACHE) + p(TD_FE_ITLB) + p(TD_FE_OTHER);
  double mem = p(TD_MEM_MISS) + p(TD_MEM_TLB) + p(TD_MEM_OTHER) + p(TD_MEM_OPND) + p(TD_MEM_QUEUE);
  double core = p(TD_DIV) + p(TD_FPU) + p(TD_MUL) + p(TD_CORE) + p(TD_SERIAL) + p(TD_TRAP) + p(TD_CFLIMIT);
  if (st[TD_IDLE]) printf("[kuzgun] idle (WFI) cycles %llu, excluded from the breakdown below\n",
                          (unsigned long long)st[TD_IDLE]);
  printf("[kuzgun] top-down (%% of commit slots): retire %.1f | bad-spec %.1f (mispredict %.1f, other flush %.1f)"
         " | frontend %.1f (I$ %.1f, ITLB %.1f, other %.1f)\n", p(TD_RETIRE), bs, p(TD_BS_MISP), p(TD_BS_FLUSH),
         fe, p(TD_FE_ICACHE), p(TD_FE_ITLB), p(TD_FE_OTHER));
  printf("[kuzgun]   memory %.1f (D$ miss %.1f, DTLB %.1f, address operands %.1f, in-order memQ %.1f, load-to-use latency %.1f) | core %.1f"
         " (ALU/branch latency %.1f, mul %.1f,"
         " div %.1f, fpu %.1f, serialising %.1f, trap %.1f, 1-branch/cycle %.1f)\n", mem, p(TD_MEM_MISS),
         p(TD_MEM_TLB), p(TD_MEM_OPND), p(TD_MEM_QUEUE), p(TD_MEM_OTHER), core, p(TD_CORE), p(TD_MUL), p(TD_DIV), p(TD_FPU), p(TD_SERIAL),
         p(TD_TRAP), p(TD_CFLIMIT));
  if (st[TD_RETIRE])
    printf("[kuzgun]   dispatched uops %llu, retired %llu (%.1f%% wrong-path)\n", (unsigned long long)st[TD_DISPATCH],
           (unsigned long long)st[TD_RETIRE], st[TD_DISPATCH] > st[TD_RETIRE] ?
           100.0 * (st[TD_DISPATCH] - st[TD_RETIRE]) / st[TD_DISPATCH] : 0.0);
}
static void print_mem_stats(uint64_t inst, uint64_t cycles) {
  auto mpki = [&](uint64_t x) { return inst ? 1000.0 * x / inst : 0.0; };
  auto pct = [](uint64_t a, uint64_t b) { return b ? 100.0 * a / b : 0.0; };
  printf("[kuzgun] I$: misses=%llu (MPKI %.2f) fetch-stall cycles=%llu (%.1f%%) | prefetch "
         "issued=%llu useful=%llu (%.1f%%) late=%llu\n", (unsigned long long)st[IC_MISS], mpki(st[IC_MISS]),
         (unsigned long long)st[IC_STALL], pct(st[IC_STALL], cycles), (unsigned long long)st[IPF_ISSUE],
         (unsigned long long)st[IPF_USEFUL], pct(st[IPF_USEFUL], st[IPF_ISSUE]), (unsigned long long)st[IPF_LATE]);
  if (st[IC_RDLOST]) printf("[kuzgun] I$: %llu fetch cycles lost to fill writes on the array port\n", (unsigned long long)st[IC_RDLOST]);
  printf("[kuzgun] D$: loads=%llu miss=%llu (%.2f%%, MPKI %.2f) merged=%llu st-miss=%llu ptw-miss=%llu "
         "writebacks=%llu mshr-full cycles=%llu\n",
         (unsigned long long)st[DC_LD], (unsigned long long)st[DC_LD_MISS], pct(st[DC_LD_MISS], st[DC_LD]),
         mpki(st[DC_LD_MISS]), (unsigned long long)st[DC_LD_MERGE], (unsigned long long)st[DC_ST_MISS],
         (unsigned long long)st[DC_PTW_MISS], (unsigned long long)st[DC_WB], (unsigned long long)st[DC_MSHR_FULL]);
  printf("[kuzgun] LSU: early-woken loads=%llu (%.1f%%)\n", (unsigned long long)st[LD_EARLY], pct(st[LD_EARLY], st[DC_LD]));
  printf("[kuzgun] predictor arrays: decode waited %llu cycles for its words, commit waited %llu cycles for the update queue\n",
         (unsigned long long)st[BP_WAIT], (unsigned long long)st[BP_UQFULL]);
  printf("[kuzgun] LSU: M-stage miss-stall cycles=%llu lmq-full cycles=%llu | ROB no-commit=%llu (%.1f%%), "
         "mem op at head=%llu (%.1f%%)\n",
         (unsigned long long)st[LSU_MSTALL], (unsigned long long)st[LMQ_FULL], (unsigned long long)st[ROB_STALL],
         pct(st[ROB_STALL], cycles), (unsigned long long)st[ROB_MEM], pct(st[ROB_MEM], cycles));
  if (st[L2_RD] || st[L2_WR])
    printf("[kuzgun] L2: reads=%llu miss=%llu (%.2f%%) merged=%llu writes=%llu write-miss=%llu\n",
           (unsigned long long)st[L2_RD], (unsigned long long)st[L2_RD_MISS], pct(st[L2_RD_MISS], st[L2_RD]),
           (unsigned long long)st[L2_RD_MERGE], (unsigned long long)st[L2_WR], (unsigned long long)st[L2_WR_MISS]);
  printf("[kuzgun] DRAM: reads=%llu writes=%llu | prefetch issued=%llu useful=%llu (%.1f%%) late=%llu\n",
         (unsigned long long)st[DRAM_RD], (unsigned long long)st[DRAM_WR], (unsigned long long)st[PF_ISSUE],
         (unsigned long long)st[PF_USEFUL], pct(st[PF_USEFUL], st[PF_ISSUE]), (unsigned long long)st[PF_LATE]);
}

// harts of this build (reported by kz_soc through kz_cfg_harts)
static int g_nharts = 1;
static std::vector<bool> g_hart_done;
static std::vector<uint64_t> g_hart_cyc, g_hart_inst;   // counters when the hart reported
extern "C" void kz_cfg_pmp(int n) { cosim_pmp_n = n; }
extern "C" void kz_cfg_harts(int n) {
  g_nharts = n; g_hart_done.assign(n, false); g_hart_cyc.assign(n, 0); g_hart_inst.assign(n, 0);
}
// test device write by a hart: a failure ends the run at once; a pass (or a
// reset request) ends it when every hart has passed, or at once with
// +finish-any (an operating system powers off from one hart)
static bool finish_any = false;
extern "C" void kz_finish(int hart, int code, long long cycles, long long instret) {
  if ((code & 0xffff) == 0x3333) { finish_code = (code >> 16) ? (code >> 16) : 1; return; }
  if (finish_any) { finish_code = 0; return; }
  if (hart >= 0 && hart < (int)g_hart_done.size() && !g_hart_done[hart]) {
    g_hart_done[hart] = true; g_hart_cyc[hart] = cycles; g_hart_inst[hart] = instret;
  }
  for (bool d : g_hart_done) if (!d) return;
  finish_code = 0;
}
static uint64_t g_cyc = 0;          // current cycle (for +uart-ts / +trace-cyc)
static bool cosim_on = false;       // +cosim: lock-step comparison against Spike
// ISA / privilege modes of this build (reported by kz_soc through kz_cfg_isa)
static std::string g_isa = "rv64gcb_zicntr", g_priv = "MSU";
extern "C" void kz_cfg_isa(long long misa, int zba, int zbb, int zbs) {
  uint64_t m = (uint64_t)misa;
  g_isa = "rv64i";
  for (char e : std::string("mafdc")) if (m >> (e - 'a') & 1) g_isa += e;
  if (zba && zbb && zbs) g_isa += "b";           // misa.B
  g_isa += "_zicsr_zifencei_zicntr";
  if (!(zba && zbb && zbs)) {
    if (zba) g_isa += "_zba";
    if (zbb) g_isa += "_zbb";
    if (zbs) g_isa += "_zbs";
  }
  g_priv = "M";
  if (m >> ('s' - 'a') & 1) g_priv += "S";
  if (m >> ('u' - 'a') & 1) g_priv += "U";
}
static bool trace_cyc = false;      // +trace-cyc: prefix commit-log lines with the cycle (debug only)
static bool uart_ts = false, uart_bol = true;
// non-blocking read of one byte from stdin (Enter -> CR, as a serial terminal sends)
extern "C" int kz_uart_getc() {
  if (!uart_rx) return -1;
  unsigned char c;
  if (read(0, &c, 1) != 1) return -1;
  return c == '\n' ? '\r' : c;
}
extern "C" void kz_uart_putc(char c) {
  if (uart_quiet) return;
  if (uart_ts && uart_bol) printf("[%11llu] ", (unsigned long long)g_cyc);
  fputc(c, stdout); fflush(stdout);
  uart_bol = (c == '\n');
}

// +watchdog=N: a hart that has not finished and has neither committed nor
// trapped for N cycles ends the run as a failure (a deadlock would otherwise
// only show up as a cycle-limit TIMEOUT)
static uint64_t g_watchdog = 0;
static uint64_t g_last_act[64];
extern "C" void kz_trace_commit(int hart, long long pc, int insn, int rvc, int rd_en, int rd_fp, int rd,
                                long long wdata, int priv) {
  if (hart >= 0 && hart < 64) g_last_act[hart] = g_cyc;
  if (cosim_on && finish_code < 0 &&
      !cosim_commit(hart, (uint64_t)pc, (uint32_t)insn, rvc, rd_en, rd_fp, rd, (uint64_t)wdata, priv))
    finish_code = 99;
  if (!trace_fp) return;
  if (trace_cyc) fprintf(trace_fp, "[%llu] ", (unsigned long long)g_cyc);
  if (rvc)
    fprintf(trace_fp, "core %3d: %d 0x%016llx (0x%04x)", hart, priv, (unsigned long long)pc, insn & 0xffff);
  else
    fprintf(trace_fp, "core %3d: %d 0x%016llx (0x%08x)", hart, priv, (unsigned long long)pc, (unsigned)insn);
  if (rd_en) {
    if (rd_fp) fprintf(trace_fp, " f%-2d 0x%016llx", rd, (unsigned long long)wdata);
    else       fprintf(trace_fp, " x%-2d 0x%016llx", rd, (unsigned long long)wdata);
  }
  fprintf(trace_fp, "\n");
}
// tohost of each hart's image (+elf-hart=): a write with bit 0 set ends that
// hart's test (riscv-tests convention: 1 = pass, (n << 1) | 1 = fail n)
static std::vector<uint64_t> g_hart_tohost;
// a write of hart <hart> reaching its D$ / IO port (lock-step store checking)
extern "C" void kz_trace_store(int hart, long long addr, long long data, char mask) {
  if (g_hart_tohost.size() > 1 && hart < (int)g_hart_tohost.size() && g_hart_tohost[hart] &&
      ((uint64_t)addr & ~7ull) == (g_hart_tohost[hart] & ~7ull) && (data & 1))
    kz_finish(hart, (data >> 1) ? (int)(((data >> 1) << 16) | 0x3333) : 0x5555, 0, 0);
  if (cosim_on && finish_code < 0 && !cosim_store(hart, (uint64_t)addr, (uint64_t)data, (uint8_t)mask))
    finish_code = 99;
}
extern "C" void kz_trace_trap(int hart, long long epc, int cause, int irq, long long tval) {
  if (hart >= 0 && hart < 64) g_last_act[hart] = g_cyc;
  if (cosim_on && finish_code < 0 && !cosim_trap(hart, (uint64_t)epc, cause, irq, (uint64_t)tval))
    finish_code = 99;
  if (!trace_fp) return;
  fprintf(trace_fp, "core %3d: exception %s%d epc 0x%016llx tval 0x%016llx\n", hart, irq ? "irq " : "", cause,
          (unsigned long long)epc, (unsigned long long)tval);
}

struct ElfInfo { uint64_t entry = 0, tohost = 0, fromhost = 0; bool ok = false; };

static ElfInfo load_elf(const char *path) {
  ElfInfo info;
  std::ifstream f(path, std::ios::binary);
  if (!f) { fprintf(stderr, "cannot open %s\n", path); return info; }
  std::vector<char> buf((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
  if (buf.size() < sizeof(Elf64_Ehdr)) return info;
  auto *eh = (Elf64_Ehdr *)buf.data();
  if (memcmp(eh->e_ident, ELFMAG, SELFMAG) != 0 || eh->e_ident[EI_CLASS] != ELFCLASS64) {
    fprintf(stderr, "not an ELF64 file\n"); return info;
  }
  info.entry = eh->e_entry;
  for (int i = 0; i < eh->e_phnum; i++) {
    auto *ph = (Elf64_Phdr *)(buf.data() + eh->e_phoff + i * eh->e_phentsize);
    if (ph->p_type != PT_LOAD) continue;
    uint64_t pa = ph->p_paddr;
    if (!in_dram(pa) || !in_dram(pa + ph->p_memsz - 1)) {
      fprintf(stderr, "segment 0x%llx outside DRAM\n", (unsigned long long)pa); continue;
    }
    memset(&dram[pa - DRAM_BASE], 0, ph->p_memsz);
    memcpy(&dram[pa - DRAM_BASE], buf.data() + ph->p_offset, ph->p_filesz);
  }
  // symbols
  auto *sh = (Elf64_Shdr *)(buf.data() + eh->e_shoff);
  for (int i = 0; i < eh->e_shnum; i++) {
    if (sh[i].sh_type != SHT_SYMTAB) continue;
    auto *syms = (Elf64_Sym *)(buf.data() + sh[i].sh_offset);
    const char *strtab = buf.data() + sh[sh[i].sh_link].sh_offset;
    size_t n = sh[i].sh_size / sizeof(Elf64_Sym);
    for (size_t k = 0; k < n; k++) {
      const char *nm = strtab + syms[k].st_name;
      if (!strcmp(nm, "tohost"))   info.tohost = syms[k].st_value;
      if (!strcmp(nm, "fromhost")) info.fromhost = syms[k].st_value;
    }
  }
  info.ok = true;
  return info;
}

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  const char *elf = nullptr;
  std::vector<const char *> elf_harts;   // +elf-hart=<file>, once per hart (one image each)
  const char *trace = nullptr;
  const char *dtb_path = nullptr;
  std::vector<std::string> loads;            // +load=<file>@<addr>: raw file into DRAM (e.g. an initrd)
  const char *cosim_isa = nullptr;            // +cosim-isa=<Spike ISA string> (default: from the build)
  const char *cov_path = "coverage.dat";   // +cov=<file> (coverage builds: make cov)
  uint64_t max_cycles = 20000000;
  bool quiet = false;
  uint64_t progress = 0;
  for (int i = 1; i < argc; i++) {
    std::string a = argv[i];
    if (a.rfind("+elf=", 0) == 0) elf = argv[i] + 5;
    else if (a.rfind("+elf-hart=", 0) == 0) elf_harts.push_back(argv[i] + 10);   // image of hart 0, 1, ...
    else if (a.rfind("+trace=", 0) == 0) trace = argv[i] + 7;
    else if (a.rfind("+dtb=", 0) == 0) dtb_path = argv[i] + 5;
    else if (a.rfind("+max-cycles=", 0) == 0) max_cycles = strtoull(argv[i] + 12, nullptr, 0);
    else if (a == "+quiet") quiet = true;
    else if (a == "+uart-quiet") uart_quiet = true;
    else if (a == "+uart-rx") uart_rx = true;
    else if (a == "+uart-ts") uart_ts = true;
    else if (a == "+trace-cyc") trace_cyc = true;
    else if (a == "+cosim") cosim_on = true;
    else if (a == "+finish-any") finish_any = true;
    else if (a.rfind("+load=", 0) == 0) loads.push_back(argv[i] + 6);
    else if (a.rfind("+cosim-isa=", 0) == 0) cosim_isa = argv[i] + 11;
    else if (a.rfind("+cov=", 0) == 0) cov_path = argv[i] + 5;
    else if (a.rfind("+progress=", 0) == 0) progress = strtoull(argv[i] + 10, nullptr, 0);
    else if (a.rfind("+watchdog=", 0) == 0) g_watchdog = strtoull(argv[i] + 10, nullptr, 0);
  }
  if (uart_rx) fcntl(0, F_SETFL, fcntl(0, F_GETFL) | O_NONBLOCK);
  if (!elf && !elf_harts.empty()) elf = elf_harts[0];
  if (!elf) { fprintf(stderr, "usage: %s +elf=<file> [+trace=<file>] [+max-cycles=N]\n", argv[0]); return 2; }
  dram.assign(DRAM_SIZE, 0);
  ElfInfo info = load_elf(elf);
  if (!info.ok) return 2;
  std::vector<uint64_t> hart_entries;
  for (size_t h = 0; h < elf_harts.size(); h++) {
    ElfInfo hi = h == 0 ? info : load_elf(elf_harts[h]);
    if (!hi.ok) return 2;
    hart_entries.push_back(hi.entry);
    g_hart_tohost.push_back(hi.tohost);
  }
  std::vector<uint8_t> dtb;
  if (dtb_path) {
    std::ifstream df(dtb_path, std::ios::binary);
    dtb.assign((std::istreambuf_iterator<char>(df)), std::istreambuf_iterator<char>());
    if (dtb.empty()) { fprintf(stderr, "cannot read dtb %s\n", dtb_path); return 2; }
  }
  for (const std::string &l : loads) {
    size_t at = l.rfind('@');
    if (at == std::string::npos) { fprintf(stderr, "+load needs <file>@<addr>\n"); return 2; }
    uint64_t addr = strtoull(l.c_str() + at + 1, nullptr, 0);
    std::ifstream lf(l.substr(0, at), std::ios::binary);
    std::vector<char> d((std::istreambuf_iterator<char>(lf)), std::istreambuf_iterator<char>());
    if (d.empty() || !in_dram(addr) || !in_dram(addr + d.size() - 1)) {
      fprintf(stderr, "cannot load %s at 0x%llx\n", l.c_str(), (unsigned long long)addr); return 2;
    }
    memcpy(&dram[addr - DRAM_BASE], d.data(), d.size());
  }
  if (hart_entries.empty()) brom_init(info.entry, dtb);
  else brom_init_harts(hart_entries, dtb);
  if (trace) trace_fp = fopen(trace, "w");

  auto *top = new Vkz_soc;
  top->clk = 0; top->rst_n = 0;
  top->eval();                         // initial blocks: kz_cfg_isa() reports the build's ISA
  if (cosim_on) {
    std::string isa = cosim_isa ? cosim_isa : g_isa;
    fprintf(stderr, "[cosim] Spike ISA %s, privilege %s\n", isa.c_str(), g_priv.c_str());
    cosim_init(dram.data(), DRAM_BASE, DRAM_SIZE, brom.data(), BROM_BASE, brom.size(), isa.c_str(), g_priv.c_str(),
               g_nharts);
  }
  // hold reset for 4096 cycles: the branch predictor initialises its SRAM
  // arrays (one row per cycle) while reset is asserted
  for (int i = 0; i < 2 * 4096; i++) { top->clk = !top->clk; top->eval(); }
  top->rst_n = 1;

  int rc = -1;
  uint64_t cyc = 0;
  for (; cyc < max_cycles; cyc++) {
    g_cyc = cyc;
    cosim_cycle = cyc;
    top->clk = 1; top->eval();
    if (g_hart_tohost.size() <= 1 && top->dbg_st_valid && info.tohost &&
        (top->dbg_st_addr & ~7ull) == (info.tohost & ~7ull)) {
      uint64_t v = top->dbg_st_data;
      if (v & 1) { rc = (int)(v >> 1); break; }
    }
    top->clk = 0; top->eval();
    if (finish_code >= 0) { rc = finish_code; break; }
    if (g_watchdog && (cyc & 0xffff) == 0)
      for (int h = 0; h < g_nharts && h < 64; h++)
        if (!(h < (int)g_hart_done.size() && g_hart_done[h]) && cyc - g_last_act[h] > g_watchdog) {
          fprintf(stderr, "[kuzgun] DEADLOCK: hart %d made no commit for %llu cycles (cycle %llu)\n", h,
                  (unsigned long long)(cyc - g_last_act[h]), (unsigned long long)cyc);
          finish_code = 98;
        }
    if (finish_code >= 0) { rc = finish_code; break; }
    if (progress && (cyc % progress) == 0 && cyc)
      fprintf(stderr, "[kuzgun] %llu Mcycles, instret=%llu\n", (unsigned long long)(cyc / 1000000),
              (unsigned long long)top->perf_instret);
  }
  if (trace_fp) fclose(trace_fp);
  if (cosim_on && rc != 99) cosim_report();

  uint64_t cycles = top->perf_cycles, inst = top->perf_instret;
  uint64_t br = top->perf_cond_br, brm = top->perf_cond_misp;
  uint64_t jr = top->perf_jalr, jrm = top->perf_jalr_misp;
  if (!quiet || rc != 0) {
    printf("[kuzgun] %s: %s", elf, rc == 0 ? "PASS" : (rc < 0 ? "TIMEOUT" : "FAIL"));
    if (rc > 0) printf(" (test %d)", rc);
    printf("\n");
  }
  if (!quiet) {
    printf("[kuzgun] cycles=%llu instret=%llu IPC=%.3f\n", (unsigned long long)cycles,
           (unsigned long long)inst, cycles ? (double)inst / cycles : 0.0);
    bool any_done = false;
    for (bool d : g_hart_done) any_done |= d;
    if (g_nharts > 1 && any_done) {
      // per hart, counted until it reported to the test device; the other
      // statistics below are hart 0 (branches) or summed over all harts
      uint64_t si = 0, mc = 0;
      for (int h = 0; h < g_nharts; h++) {
        if (!g_hart_done[h]) { printf("[kuzgun]   hart %d: did not finish\n", h); continue; }
        printf("[kuzgun]   hart %d: cycles=%llu instret=%llu IPC=%.3f\n", h, (unsigned long long)g_hart_cyc[h],
               (unsigned long long)g_hart_inst[h], g_hart_cyc[h] ? (double)g_hart_inst[h] / g_hart_cyc[h] : 0.0);
        si += g_hart_inst[h]; mc = std::max(mc, g_hart_cyc[h]);
      }
      printf("[kuzgun]   all harts: instret=%llu in %llu cycles, throughput IPC=%.3f\n", (unsigned long long)si,
             (unsigned long long)mc, mc ? (double)si / mc : 0.0);
    }
    printf("[kuzgun] cond branches=%llu mispredicts=%llu accuracy=%.3f%% MPKI=%.3f\n",
           (unsigned long long)br, (unsigned long long)brm, br ? 100.0 * (br - brm) / br : 100.0,
           inst ? 1000.0 * brm / inst : 0.0);
    printf("[kuzgun] indirect/ret=%llu mispredicts=%llu decode-redirects=%llu\n",
           (unsigned long long)jr, (unsigned long long)jrm, (unsigned long long)top->perf_dec_redirect);
    if (g_nharts == 1) {   // (the RAS counters are summed over harts, jr / jrm are hart 0's)
      uint64_t rt = st[51], rtm = st[52], ij = jr - rt, ijm = jrm - rtm;   // ST_RET, ST_RET_MISP
      printf("[kuzgun]   returns (RAS)=%llu mispredicts=%llu accuracy=%.3f%% | other indirect (ITTAGE / BTB)=%llu mispredicts=%llu accuracy=%.3f%%\n",
             (unsigned long long)rt, (unsigned long long)rtm, rt ? 100.0 * (rt - rtm) / rt : 100.0,
             (unsigned long long)ij, (unsigned long long)ijm, ij ? 100.0 * (ij - ijm) / ij : 100.0);
    }
    print_mem_stats(inst, cycles);
    print_topdown();
  }
#if VM_COVERAGE
  Verilated::threadContextp()->coveragep()->write(cov_path);
#else
  (void)cov_path;
#endif
  delete top;
  return rc == 0 ? 0 : 1;
}
