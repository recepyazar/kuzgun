// Lock-step co-simulation against Spike (linked as a library).
//
// Every instruction Kuzgun commits and every trap it takes is replayed on a
// Spike hart that has its own copy of memory, and compared on the spot:
// pc, retire vs. trap, the integer / FP register written and its value,
// trap cause / epc / tval.  Things that depend on timing or on devices take
// Kuzgun's value instead of being compared:
//   * loads from MMIO (Spike's MMIO reads return 0, the destination register
//     is then overwritten with what Kuzgun loaded)
//   * reads of counters (cycle, time, mcycle, hpm*), mip / sip, marchid /
//     mimpid and the PMP registers (Kuzgun has no PMP; Spike keeps one open
//     NAPOT entry so S/U accesses are allowed as on Kuzgun)
//   * interrupts: Spike never takes one by itself (mie is cleared, or mip
//     hidden, around each step); when Kuzgun takes interrupt N, Spike gets
//     only mip[N] pending for one step and must take the same trap.
// misa writes are undone on Spike (Kuzgun's misa is read-only).
#include "cosim_spike.h"

#include <cstdio>
#include <cstring>
#include <deque>
#include <iostream>
#include <map>
#include <vector>

#include "riscv/cfg.h"
#include "riscv/mmu.h"
#include "riscv/processor.h"
#include "riscv/simif.h"

namespace {

struct Mem : simif_t {
  uint64_t dram_base = 0, brom_base = 0;
  std::vector<char> dram, brom;
  cfg_t cfg;
  std::map<size_t, processor_t *> harts;
  bool mmio_read = false;

  char *addr_to_mem(reg_t a) override {
    if (a >= dram_base && a < dram_base + dram.size()) return &dram[a - dram_base];
    if (a >= brom_base && a < brom_base + brom.size()) return &brom[a - brom_base];
    return nullptr;
  }
  // Kuzgun's device regions (rtl/kz_pkg.sv is_io); anything else outside
  // DRAM / boot ROM is an access fault, as on Kuzgun
  static bool is_io(reg_t a) {
    return (a >= 0x02000000 && a < 0x020c0000) || (a >= 0x0c000000 && a < 0x10000000) ||
           (a >= 0x10000000 && a < 0x10001000) || (a >= 0x00100000 && a < 0x00101000);
  }
  bool mmio_fetch(reg_t, size_t, uint8_t *) override { return false; }
  bool mmio_load(reg_t a, size_t len, uint8_t *b) override {
    if (!is_io(a)) return false;
    memset(b, 0, len);
    mmio_read = true;
    return true;
  }
  bool mmio_store(reg_t a, size_t, const uint8_t *) override { return is_io(a); }
  void proc_reset(unsigned) override {}
  const cfg_t &get_cfg() const override { return cfg; }
  const std::map<size_t, processor_t *> &get_harts() const override { return harts; }
  const char *get_symbol(uint64_t) override { return nullptr; }
};

Mem *g_mem = nullptr;
processor_t *g_p = nullptr;
reg_t g_misa = 0;
uint64_t g_ncommit = 0, g_ntrap = 0, g_nirq = 0, g_nstore = 0;

// Store checking: Spike's memory writes (per committed instruction, virtual
// address) and Kuzgun's writes as they reach the D$ / IO port (physical
// address, dword + byte mask; AMO / SC write before they commit) are matched
// in order: page offset, byte lanes and data must agree.
struct SpSt { uint64_t va, data; unsigned size; uint64_t pc; uint32_t insn; };
struct KzSt { uint64_t pa, data; uint8_t mask; };
std::deque<SpSt> g_sst;
std::deque<KzSt> g_kst;

// recent Kuzgun events, printed on a mismatch
struct Ev { bool trap; uint64_t pc; uint32_t insn; bool rd_en, rd_fp; int rd; uint64_t v; int priv; };
Ev g_hist[32];
unsigned g_hn = 0;

bool is_csr(uint32_t insn) { return (insn & 0x7f) == 0x73 && ((insn >> 12) & 7) != 0 && ((insn >> 12) & 7) != 4; }
unsigned csr_of(uint32_t insn) { return insn >> 20; }

// CSR reads whose value Kuzgun defines (timing, devices, implementation choices)
bool csr_override(unsigned c) {
  return c == 0xc00 || c == 0xc01 || (c >= 0xc03 && c <= 0xc1f) ||   // cycle, time, hpmcounter*
         c == 0xb00 || (c >= 0xb03 && c <= 0xb1f) ||                    // mcycle, mhpmcounter*
         (c >= 0x323 && c <= 0x33f) ||                                  // mhpmevent*
         c == 0x344 || c == 0x144 ||                                    // mip, sip
         (c >= 0x3a0 && c <= 0x3ef) ||                                  // pmpcfg*, pmpaddr*
         c == 0xf12 || c == 0xf13;                                      // marchid, mimpid
}
bool is_load(uint32_t insn) {
  unsigned op = insn & 0x7f;
  return op == 0x03 || op == 0x07 || op == 0x2f;
}

void open_pmp() {
  g_p->put_csr(CSR_PMPADDR0, ~(reg_t)0 >> 10);
  g_p->put_csr(CSR_PMPCFG0, PMP_NAPOT | PMP_R | PMP_W | PMP_X);
}

uint32_t expand(uint32_t insn, bool rvc) { return rvc ? (insn & 0xffff) : insn; }

void dump(const char *why) {
  state_t *s = g_p->get_state();
  fprintf(stderr, "[cosim] MISMATCH after %llu commits, %llu traps: %s\n",
          (unsigned long long)g_ncommit, (unsigned long long)g_ntrap, why);
  fprintf(stderr, "[cosim] spike: pc=0x%016llx prv=%d mcause=0x%llx mepc=0x%llx scause=0x%llx sepc=0x%llx\n",
          (unsigned long long)s->pc, (int)s->prv, (unsigned long long)s->mcause->read(),
          (unsigned long long)s->mepc->read(), (unsigned long long)s->scause->read(),
          (unsigned long long)s->sepc->read());
  fprintf(stderr, "[cosim] last Kuzgun events (oldest first):\n");
  unsigned n = g_hn < 32 ? g_hn : 32;
  for (unsigned i = g_hn - n; i < g_hn; i++) {
    const Ev &e = g_hist[i % 32];
    if (e.trap)
      fprintf(stderr, "  trap   epc=0x%016llx cause=%u%s\n", (unsigned long long)e.pc, e.insn, e.rd_en ? " (irq)" : "");
    else if (e.rd_en)
      fprintf(stderr, "  commit %d 0x%016llx (0x%08x) %c%-2d 0x%016llx\n", e.priv, (unsigned long long)e.pc, e.insn,
              e.rd_fp ? 'f' : 'x', e.rd, (unsigned long long)e.v);
    else
      fprintf(stderr, "  commit %d 0x%016llx (0x%08x)\n", e.priv, (unsigned long long)e.pc, e.insn);
  }
}

// one Spike step with interrupts kept from being taken; returns true if an
// instruction retired
bool step_noirq(uint32_t insn) {
  state_t *s = g_p->get_state();
  bool touches_ie = is_csr(insn) && (csr_of(insn) == CSR_MIE || csr_of(insn) == CSR_SIE);
  reg_t mie = s->mie->read(), mip = s->mip->read();
  if (touches_ie) s->mip->backdoor_write_with_mask(~(reg_t)0, 0);
  else g_p->put_csr(CSR_MIE, 0);
  reg_t ret0 = s->minstret->read(), pc0 = s->pc;
  s->log_reg_write.clear();
  s->log_mem_write.clear();
  g_mem->mmio_read = false;
  g_p->step(1);
  bool retired = s->minstret->read() != ret0;
  if (retired)
    for (auto &w : s->log_mem_write)
      g_sst.push_back({std::get<0>(w), std::get<1>(w), std::get<2>(w), pc0, insn});
  if (touches_ie) s->mip->backdoor_write_with_mask(~(reg_t)0, mip);
  else g_p->put_csr(CSR_MIE, mie);
  return retired;
}

// CSRs Kuzgun does not implement (illegal instruction there) while Spike has
// them: debug triggers (tselect, tdata1-3, tinfo, tcontrol)
bool csr_absent(unsigned c) { return c >= 0x7a0 && c <= 0x7a5; }

// make Spike take an illegal-instruction trap at its current pc: put an
// illegal encoding there for one step, then restore the word and tval
bool force_illegal(uint64_t tval) {
  state_t *s = g_p->get_state();
  mmu_t *mmu = g_p->get_mmu();
  reg_t pc = s->pc;
  // pc must be a physical address (M mode or bare translation)
  bool bare = s->prv == PRV_M || get_field(s->satp->read(), SATP64_MODE) == SATP_MODE_OFF;
  char *host = bare ? g_mem->addr_to_mem(pc) : nullptr;
  if (!host) return false;
  uint32_t orig, zero = 0;
  memcpy(&orig, host, 4);
  memcpy(host, &zero, 4);
  mmu->flush_icache();
  bool retired = step_noirq(0);
  memcpy(host, &orig, 4);
  mmu->flush_icache();
  g_p->put_csr(s->prv == PRV_M ? CSR_MTVAL : CSR_STVAL, tval);
  return !retired;
}

void dump(const char *why);
bool match_stores(char *why, size_t wl) {
  while (!g_sst.empty() && !g_kst.empty()) {
    SpSt e = g_sst.front();
    KzSt k = g_kst.front();
    g_sst.pop_front(); g_kst.pop_front();
    g_nstore++;
    unsigned off = e.va & 7;
    uint8_t mask = (uint8_t)(((1u << e.size) - 1) << off);
    uint64_t lanes = 0, want = 0;
    for (unsigned b = 0; b < 8; b++)
      if (mask >> b & 1) lanes |= 0xffull << (8 * b);
    want = (e.data << (8 * off)) & lanes;
    if ((e.va & 0xff8) != (k.pa & 0xff8) || mask != k.mask || (k.data & lanes) != want) {
      snprintf(why, wl, "store #%llu of 0x%llx (0x%08x): spike va=0x%llx size=%u data=0x%llx, "
               "kuzgun pa=0x%llx mask=0x%02x data=0x%016llx",
               (unsigned long long)g_nstore, (unsigned long long)e.pc, e.insn, (unsigned long long)e.va,
               e.size, (unsigned long long)e.data, (unsigned long long)k.pa, k.mask, (unsigned long long)k.data);
      return false;
    }
  }
  return true;
}

bool check_trap_state(uint64_t epc, uint64_t cause, uint64_t tval, bool irq, char *why, size_t wl) {
  state_t *s = g_p->get_state();
  bool m = s->prv == PRV_M;
  reg_t xcause = m ? s->mcause->read() : s->scause->read();
  reg_t xepc = m ? s->mepc->read() : s->sepc->read();
  reg_t xtval = m ? s->mtval->read() : s->stval->read();
  reg_t want = irq ? (cause | ((reg_t)1 << 63)) : cause;
  if (xcause != want || xepc != epc || (!irq && xtval != tval)) {
    snprintf(why, wl, "trap: kuzgun cause=0x%llx epc=0x%llx tval=0x%llx, spike %ccause=0x%llx epc=0x%llx tval=0x%llx",
             (unsigned long long)want, (unsigned long long)epc, (unsigned long long)tval, m ? 'm' : 's',
             (unsigned long long)xcause, (unsigned long long)xepc, (unsigned long long)xtval);
    return false;
  }
  return true;
}

}  // namespace

bool cosim_init(const uint8_t *dram, uint64_t dram_base, uint64_t dram_size,
                const uint8_t *brom, uint64_t brom_base, uint64_t brom_size, const char *isa,
                const char *priv) {
  g_mem = new Mem;
  g_mem->dram_base = dram_base;
  g_mem->brom_base = brom_base;
  g_mem->dram.assign((const char *)dram, (const char *)dram + dram_size);
  g_mem->brom.assign((const char *)brom, (const char *)brom + brom_size);
  g_mem->cfg.isa = isa;
  g_mem->cfg.priv = priv;
  g_mem->cfg.trigger_count = 0;
  g_mem->cfg.wfi_as_nop = true;     // Kuzgun's WFI commits once it stops waiting
  g_mem->cfg.mem_layout = {mem_cfg_t(dram_base, dram_size)};
  g_p = new processor_t(isa, priv, &g_mem->cfg, g_mem, 0, false, fopen("/dev/null", "w"), std::cerr);
  g_mem->harts[0] = g_p;
  g_p->set_max_vaddr_bits(strchr(priv, 'S') ? 39 : 0);   // Kuzgun: Sv39 with S mode, else no MMU
  g_p->enable_log_commits();
  g_p->reset();
  g_misa = g_p->get_state()->misa->read();
  open_pmp();
  return true;
}

bool cosim_commit(uint64_t pc, uint32_t insn, bool rvc, bool rd_en, bool rd_fp, int rd, uint64_t wdata, int priv) {
  char why[512];
  state_t *s = g_p->get_state();
  insn = expand(insn, rvc);
  g_hist[g_hn++ % 32] = {false, pc, insn, rd_en, rd_fp, rd, wdata, priv};
  g_ncommit++;
  if (s->pc != pc) {
    snprintf(why, sizeof why, "pc: kuzgun 0x%llx, spike 0x%llx", (unsigned long long)pc, (unsigned long long)s->pc);
    dump(why); return false;
  }
  if (s->prv != (reg_t)priv) {
    snprintf(why, sizeof why, "privilege at 0x%llx: kuzgun %d, spike %d", (unsigned long long)pc, priv, (int)s->prv);
    dump(why); return false;
  }
  if (!step_noirq(insn)) {
    snprintf(why, sizeof why, "kuzgun retired 0x%llx (0x%08x), spike took a trap", (unsigned long long)pc, insn);
    dump(why); return false;
  }
  bool csr = is_csr(insn);
  // values defined by Kuzgun
  bool take = (csr && csr_override(csr_of(insn))) || (g_mem->mmio_read && is_load(insn));
  if (take && rd_en && rd != 0) {
    if (rd_fp) { freg_t f; f.v[0] = wdata; f.v[1] = ~(uint64_t)0; s->FPR.write(rd, f); }
    else s->XPR.write(rd, wdata);
  }
  if (csr && csr_of(insn) == CSR_MISA) g_p->put_csr(CSR_MISA, g_misa);
  // Kuzgun drops the LR reservation on every trap and xRET (allowed: an SC
  // may fail for such reasons); Spike keeps it, so drop it there too
  if (insn == 0x30200073 || insn == 0x10200073) g_p->get_mmu()->yield_load_reservation();
  if (csr && csr_of(insn) >= 0x3a0 && csr_of(insn) <= 0x3ef) open_pmp();
  if (!match_stores(why, sizeof why)) { dump(why); return false; }
  if (take) return true;
  // WARL bits where the two implementations legally differ: medeleg[0]
  // (instruction-misaligned, cannot occur with C; Spike hardwires it to 0)
  if (csr && csr_of(insn) == CSR_MEDELEG && rd_en && !rd_fp && rd != 0) {
    reg_t sv = s->XPR[rd];
    if ((sv ^ wdata) == 1) { s->XPR.write(rd, wdata); return true; }
  }
  // register write
  bool s_wr = false, s_fp = false;
  int s_rd = 0;
  uint64_t s_v = 0;
  for (auto &w : s->log_reg_write) {
    int type = w.first & 0xf, r = w.first >> 4;
    if (type == 0 && r != 0) { s_wr = true; s_fp = false; s_rd = r; s_v = w.second.v[0]; }
    if (type == 1) { s_wr = true; s_fp = true; s_rd = r; s_v = w.second.v[0]; }
  }
  bool k_wr = rd_en && (rd_fp || rd != 0);
  if (k_wr != s_wr || (k_wr && (rd_fp != s_fp || rd != s_rd || wdata != s_v))) {
    snprintf(why, sizeof why, "0x%llx (0x%08x): kuzgun %s%c%d=0x%llx, spike %s%c%d=0x%llx",
             (unsigned long long)pc, insn, k_wr ? "" : "no write ", rd_fp ? 'f' : 'x', rd,
             (unsigned long long)wdata, s_wr ? "" : "no write ", s_fp ? 'f' : 'x', s_rd,
             (unsigned long long)s_v);
    dump(why); return false;
  }
  return true;
}

bool cosim_trap(uint64_t epc, int cause, bool irq, uint64_t tval) {
  char why[512];
  state_t *s = g_p->get_state();
  g_hist[g_hn++ % 32] = {true, epc, (uint32_t)cause, irq, false, 0, tval, 0};
  g_ntrap++;
  if (s->pc != epc) {
    snprintf(why, sizeof why, "trap epc: kuzgun 0x%llx, spike pc 0x%llx", (unsigned long long)epc,
             (unsigned long long)s->pc);
    dump(why); return false;
  }
  reg_t ret0 = s->minstret->read();
  if (irq) {
    g_nirq++;
    reg_t mip = s->mip->read();
    s->mip->backdoor_write_with_mask(~(reg_t)0, (reg_t)1 << cause);
    s->log_reg_write.clear();
    g_p->step(1);
    s->mip->backdoor_write_with_mask(~(reg_t)0, mip);
    if (s->minstret->read() != ret0) {
      snprintf(why, sizeof why, "kuzgun took interrupt %d at 0x%llx, spike executed the instruction instead",
               cause, (unsigned long long)epc);
      dump(why); return false;
    }
  } else {
    // the trapping instruction (an access to a CSR Kuzgun lacks: Spike
    // has to trap as well)
    bool absent = cause == CAUSE_ILLEGAL_INSTRUCTION && is_csr((uint32_t)tval) && csr_absent(csr_of((uint32_t)tval));
    if (absent) {
      if (!force_illegal(tval)) {
        snprintf(why, sizeof why, "could not force the illegal-instruction trap at 0x%llx", (unsigned long long)epc);
        dump(why); return false;
      }
    } else if (step_noirq(0)) {
      snprintf(why, sizeof why, "kuzgun trapped at 0x%llx (cause %d), spike retired the instruction",
               (unsigned long long)epc, cause);
      dump(why); return false;
    }
  }
  if (!check_trap_state(epc, (uint64_t)cause, tval, irq, why, sizeof why)) { dump(why); return false; }
  g_p->get_mmu()->yield_load_reservation();
  return true;
}

bool cosim_store(uint64_t pa, uint64_t data, uint8_t mask) {
  char why[512];
  g_kst.push_back({pa, data, mask});
  if (g_kst.size() > 64) {
    snprintf(why, sizeof why, "kuzgun wrote memory (pa=0x%llx mask=0x%02x data=0x%016llx) with no matching "
             "store on spike", (unsigned long long)g_kst.front().pa, g_kst.front().mask,
             (unsigned long long)g_kst.front().data);
    dump(why); return false;
  }
  if (!match_stores(why, sizeof why)) { dump(why); return false; }
  return true;
}

void cosim_report() {
  fprintf(stderr, "[cosim] lock-step: %llu commits, %llu traps (%llu interrupts), %llu stores matched Spike\n",
          (unsigned long long)g_ncommit, (unsigned long long)g_ntrap, (unsigned long long)g_nirq,
          (unsigned long long)g_nstore);
  if (!g_kst.empty() || g_sst.size() > 0)
    fprintf(stderr, "[cosim] at exit: %zu kuzgun / %zu spike stores not yet matched (in flight)\n",
            g_kst.size(), g_sst.size());
}
