// Lock-step co-simulation against Spike (linked as a library).
//
// Every instruction Kuzgun commits and every trap it takes is replayed on a
// Spike hart (one per Kuzgun hart, all sharing one copy of memory), and
// compared on the spot:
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
#include <cstdlib>
#include <cstring>
#include <deque>
#include <iostream>
#include <map>
#include <string>
#include <vector>

#include "riscv/cfg.h"
#include "riscv/mmu.h"
#include "riscv/processor.h"
#include "riscv/simif.h"

uint64_t cosim_cycle = 0;   // set by the testbench every cycle (shared-memory load check)
int cosim_pmp_n = 0;        // PMP entries of the build, set before cosim_init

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

// Store checking: Spike's memory writes (per committed instruction, virtual
// address) and Kuzgun's writes as they reach the D$ / IO port (physical
// address, dword + byte mask; AMO / SC write before they commit) are matched
// in order: page offset, byte lanes and data must agree.
struct SpSt { uint64_t va, data; unsigned size; uint64_t pc; uint32_t insn; };
struct KzSt { uint64_t pa, data; uint8_t mask; uint64_t prev = 0; };   // prev: the dword before (several harts)
// recent Kuzgun events, printed on a mismatch
struct Ev { bool trap; uint64_t pc; uint32_t insn; bool rd_en, rd_fp; int rd; uint64_t v; int priv; };

// One Spike hart per Kuzgun hart (mhartid = its index), all on the same
// memory model; each keeps its own store queues, counters and history.
struct Hart {
  processor_t *p = nullptr;
  reg_t misa = 0;
  uint64_t ncommit = 0, ntrap = 0, nirq = 0, nstore = 0;
  std::deque<SpSt> sst;
  std::deque<KzSt> kst;
  Ev hist[32];
  unsigned hn = 0;
};
std::vector<Hart> g_harts;
Hart *g = nullptr;                   // the hart the current call is about

// Several harts: Spike runs them one after the other in commit order, the
// real harts interleave, so a load from shared data may legally return
// another value than Spike's.  The testbench keeps a shadow of memory built
// from the stores in the order they were performed (written into a D$ that
// holds the line with T, i.e. globally visible), with each dword's recent
// values; a load whose value differs from Spike's is accepted if it equals
// the dword's value now or within the last SH_WINDOW cycles, and Spike's
// register then takes Kuzgun's value (a value counts until the store that
// replaced it, so it is readable for SH_WINDOW cycles after being replaced).
// Anything else is a mismatch.
// (Plain loads only: AMO / LR / SC results are not reconciled yet.)
const uint8_t *g_live_dram = nullptr;   // the testbench's memory (initial values)
uint64_t g_live_base = 0, g_live_size = 0;
struct ShVal { uint64_t cyc, v; };
std::map<uint64_t, std::deque<ShVal>> g_shadow;   // dword -> recent values (newest last)
const uint64_t SH_WINDOW = 20000;
uint64_t g_nshared = 0;
uint64_t sh_initial(uint64_t a) {
  uint64_t v = 0;
  if (g_live_dram && a >= g_live_base && a + 8 <= g_live_base + g_live_size) memcpy(&v, g_live_dram + (a - g_live_base), 8);
  return v;
}
uint64_t sh_store(uint64_t pa, uint64_t data, uint8_t mask) {   // returns the dword before the store
  uint64_t a = pa & ~7ull;
  auto &q = g_shadow[a];
  uint64_t cur = q.empty() ? sh_initial(a) : q.back().v;
  uint64_t before = cur;
  if (q.empty()) q.push_back({0, cur});
  for (int b = 0; b < 8; b++)
    if (mask >> b & 1) cur = (cur & ~(0xffull << (8 * b))) | (data & (0xffull << (8 * b)));
  q.push_back({cosim_cycle, cur});
  while (q.size() > 2 && q[1].cyc + SH_WINDOW < cosim_cycle) q.pop_front();
  return before;
}
// virtual -> physical address of a data access by the current hart (bare,
// or an Sv39 walk over the shared memory model; superpages included)
bool va_to_pa(uint64_t va, uint64_t *pa) {
  state_t *s = g->p->get_state();
  bool mprv = get_field(s->mstatus->read(), MSTATUS_MPRV);
  reg_t prv = (s->prv == PRV_M && mprv) ? get_field(s->mstatus->read(), MSTATUS_MPP) : s->prv;
  reg_t satp = s->satp->read();
  if (prv == PRV_M || get_field(satp, SATP64_MODE) == SATP_MODE_OFF) { *pa = va; return true; }
  if (get_field(satp, SATP64_MODE) != SATP_MODE_SV39) return false;
  uint64_t a = (satp & SATP64_PPN) << 12;
  for (int lvl = 2; lvl >= 0; lvl--) {
    uint64_t vpn = (va >> (12 + 9 * lvl)) & 0x1ff, pte;
    char *h = g_mem->addr_to_mem(a + vpn * 8);
    if (!h) return false;
    memcpy(&pte, h, 8);
    if (!(pte & 1)) return false;
    uint64_t ppn = (pte >> 10) & ((1ull << 44) - 1);
    if (pte & 0xa) {                                   // leaf (R or X)
      uint64_t mask = (1ull << (12 + 9 * lvl)) - 1;
      *pa = ((ppn << 12) & ~mask) | (va & mask);
      return true;
    }
    a = ppn << 12;
  }
  return false;
}

// could a load of <size> bytes at pa have returned v?
bool sh_load_ok(uint64_t pa, unsigned size, uint64_t v) {
  uint64_t a = pa & ~7ull;
  unsigned off = pa & 7;
  auto it = g_shadow.find(a);
  std::vector<uint64_t> cand;
  if (it == g_shadow.end()) cand.push_back(sh_initial(a));
  else {
    // a value was readable until the store that replaced it: accept it if
    // that store is recent (or it is still the current value)
    auto &q = it->second;
    for (size_t i = 0; i < q.size(); i++)
      if (i + 1 == q.size() || q[i + 1].cyc + SH_WINDOW >= cosim_cycle) cand.push_back(q[i].v);
  }
  for (uint64_t d : cand) {
    uint64_t x = size >= 8 ? d : (d >> (8 * off)) & ((1ull << (8 * size)) - 1);
    uint64_t sx = size >= 8 ? x : (uint64_t)((int64_t)(x << (64 - 8 * size)) >> (64 - 8 * size));
    uint64_t nb = size == 4 ? (x | 0xffffffff00000000ull) : x;     // NaN-boxed flw
    if (v == x || v == sx || v == nb) return true;
  }
  return false;
}

bool is_csr(uint32_t insn) { return (insn & 0x7f) == 0x73 && ((insn >> 12) & 7) != 0 && ((insn >> 12) & 7) != 4; }
unsigned csr_of(uint32_t insn) { return insn >> 20; }

// CSR reads whose value Kuzgun defines (timing, devices, implementation choices)
bool csr_override(unsigned c) {
  return c == 0xc00 || c == 0xc01 || (c >= 0xc03 && c <= 0xc1f) ||   // cycle, time, hpmcounter*
         c == 0xb00 || (c >= 0xb03 && c <= 0xb1f) ||                    // mcycle, mhpmcounter*
         (c >= 0x323 && c <= 0x33f) ||                                  // mhpmevent*
         c == 0x344 || c == 0x144 ||                                    // mip, sip
         (cosim_pmp_n == 0 && c >= 0x3a0 && c <= 0x3ef) ||              // pmpcfg*, pmpaddr* (no PMP)
         c == 0xf12 || c == 0xf13;                                      // marchid, mimpid
}
bool is_load(uint32_t insn) {
  if ((insn & 3) != 3) {                  // RVC: c.fld / c.lw / c.ld, c.fldsp / c.lwsp / c.ldsp
    unsigned q = insn & 3, f3 = (insn >> 13) & 7;
    return (q == 0 || q == 2) && f3 >= 1 && f3 <= 3;
  }
  unsigned op = insn & 0x7f;
  return op == 0x03 || op == 0x07 || op == 0x2f;
}

void open_pmp() {
  if (cosim_pmp_n > 0) return;          // a real PMP: compared, not opened
  g->p->put_csr(CSR_PMPADDR0, ~(reg_t)0 >> 10);
  g->p->put_csr(CSR_PMPCFG0, PMP_NAPOT | PMP_R | PMP_W | PMP_X);
}

uint32_t expand(uint32_t insn, bool rvc) { return rvc ? (insn & 0xffff) : insn; }

void dump(const char *why) {
  state_t *s = g->p->get_state();
  std::string who = g_harts.size() > 1 ? " on hart " + std::to_string(g - g_harts.data()) : "";
  fprintf(stderr, "[cosim] MISMATCH%s after %llu commits, %llu traps: %s\n", who.c_str(),
          (unsigned long long)g->ncommit, (unsigned long long)g->ntrap, why);
  fprintf(stderr, "[cosim] spike: pc=0x%016llx prv=%d mcause=0x%llx mepc=0x%llx scause=0x%llx sepc=0x%llx\n",
          (unsigned long long)s->pc, (int)s->prv, (unsigned long long)s->mcause->read(),
          (unsigned long long)s->mepc->read(), (unsigned long long)s->scause->read(),
          (unsigned long long)s->sepc->read());
  fprintf(stderr, "[cosim] last Kuzgun events (oldest first):\n");
  unsigned n = g->hn < 32 ? g->hn : 32;
  for (unsigned i = g->hn - n; i < g->hn; i++) {
    const Ev &e = g->hist[i % 32];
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
  state_t *s = g->p->get_state();
  bool touches_ie = is_csr(insn) && (csr_of(insn) == CSR_MIE || csr_of(insn) == CSR_SIE);
  reg_t mie = s->mie->read(), mip = s->mip->read();
  if (touches_ie) s->mip->backdoor_write_with_mask(~(reg_t)0, 0);
  else g->p->put_csr(CSR_MIE, 0);
  reg_t ret0 = s->minstret->read(), pc0 = s->pc;
  s->log_reg_write.clear();
  s->log_mem_write.clear();
  s->log_mem_read.clear();
  g_mem->mmio_read = false;
  g->p->step(1);
  bool retired = s->minstret->read() != ret0;
  if (retired)
    for (auto &w : s->log_mem_write)
      g->sst.push_back({std::get<0>(w), std::get<1>(w), std::get<2>(w), pc0, insn});
  if (touches_ie) s->mip->backdoor_write_with_mask(~(reg_t)0, mip);
  else g->p->put_csr(CSR_MIE, mie);
  return retired;
}

// CSRs Kuzgun does not implement (illegal instruction there) while Spike has
// them: debug triggers (tselect, tdata1-3, tinfo, tcontrol)
bool csr_absent(unsigned c) { return c >= 0x7a0 && c <= 0x7a5; }

// make Spike take an illegal-instruction trap at its current pc: put an
// illegal encoding there for one step, then restore the word and tval
bool force_illegal(uint64_t tval) {
  state_t *s = g->p->get_state();
  mmu_t *mmu = g->p->get_mmu();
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
  g->p->put_csr(s->prv == PRV_M ? CSR_MTVAL : CSR_STVAL, tval);
  return !retired;
}

void dump(const char *why);
bool match_stores(char *why, size_t wl) {
  while (!g->sst.empty() && !g->kst.empty()) {
    SpSt e = g->sst.front();
    KzSt k = g->kst.front();
    g->sst.pop_front(); g->kst.pop_front();
    g->nstore++;
    unsigned off = e.va & 7;
    uint8_t mask = (uint8_t)(((1u << e.size) - 1) << off);
    uint64_t lanes = 0, want = 0;
    for (unsigned b = 0; b < 8; b++)
      if (mask >> b & 1) lanes |= 0xffull << (8 * b);
    want = (e.data << (8 * off)) & lanes;
    if ((e.va & 0xff8) != (k.pa & 0xff8) || mask != k.mask || (k.data & lanes) != want) {
      snprintf(why, wl, "store #%llu of 0x%llx (0x%08x): spike va=0x%llx size=%u data=0x%llx, "
               "kuzgun pa=0x%llx mask=0x%02x data=0x%016llx",
               (unsigned long long)g->nstore, (unsigned long long)e.pc, e.insn, (unsigned long long)e.va,
               e.size, (unsigned long long)e.data, (unsigned long long)k.pa, k.mask, (unsigned long long)k.data);
      return false;
    }
  }
  return true;
}

bool check_trap_state(uint64_t epc, uint64_t cause, uint64_t tval, bool irq, char *why, size_t wl) {
  state_t *s = g->p->get_state();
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

// Several harts: an AMO / SC may legally see another order than Spike's
// sequential model.  Called after Spike stepped the instruction; returns true
// if it reconciled Spike with Kuzgun (registers, memory, pending store),
// false if there was nothing to do.  An AMO's old value must be one the
// dword held recently (shadow memory); its store data come from Kuzgun's own
// store (already in the store queue: AMOs write before they commit).  An SC
// that succeeded on one side and failed on the other is made to match
// Kuzgun (reservations legally differ).
struct AtomPre { bool v = false; uint64_t addr = 0, va = 0, rs2 = 0, mem = 0; unsigned size = 0; };   // addr: physical
AtomPre atom_pre(uint32_t insn) {
  AtomPre a;
  if ((insn & 0x7f) != 0x2f || g_harts.size() < 2) return a;
  unsigned f5 = insn >> 27, w = (insn >> 12) & 7;
  if (f5 == 2 || (w != 2 && w != 3)) return a;            // LR: a load
  state_t *s = g->p->get_state();
  uint64_t pa = 0;
  if (!va_to_pa(s->XPR[(insn >> 15) & 31], &pa)) return a;
  a.addr = pa; a.va = s->XPR[(insn >> 15) & 31]; a.rs2 = s->XPR[(insn >> 20) & 31]; a.size = w == 3 ? 8 : 4;
  char *h = g_mem->addr_to_mem(a.addr);
  if (!h) return a;
  memcpy(&a.mem, h, a.size);
  a.v = true;
  return a;
}
bool atom_fix(const AtomPre &a, uint32_t insn, bool rd_en, int rd, uint64_t wdata, bool *bad) {
  *bad = false;
  if (!a.v || !rd_en || rd == 0) return false;
  state_t *s = g->p->get_state();
  char *h = g_mem->addr_to_mem(a.addr);
  uint64_t sv = s->XPR[rd];
  auto sext = [&](uint64_t v) { return a.size == 4 ? (uint64_t)(int64_t)(int32_t)v : v; };
  unsigned f5 = insn >> 27;
  if (f5 == 3) {                                         // SC
    bool sok = sv == 0, kok = wdata == 0;
    if (sok == kok) return false;
    if (sok) {                                           // undo Spike's store
      memcpy(h, &a.mem, a.size);
      if (!g->sst.empty()) g->sst.pop_back();
    } else {                                             // do it on Spike
      memcpy(h, &a.rs2, a.size);
      g->sst.push_back({a.va, a.rs2 & (a.size == 4 ? 0xffffffffull : ~0ull), a.size, s->pc, insn});
    }
    s->XPR.write(rd, wdata);
    return true;
  }
  // AMO: atomic, so Kuzgun's old value must be exactly what memory held
  // right before Kuzgun's own store of this AMO
  size_t i = g->sst.size() - 1;                          // this AMO's store on both sides
  if (g->sst.empty() || g->kst.size() <= i) { *bad = true; return false; }
  const KzSt &k = g->kst[i];
  uint64_t was = sext((k.prev >> (8 * (a.addr & 7))) & (a.size == 4 ? 0xffffffffull : ~0ull));
  if (was != wdata) { *bad = true; return false; }
  if (sext(sv) == wdata) return false;
  uint64_t nv = (k.data >> (8 * (a.addr & 7))) & (a.size == 4 ? 0xffffffffull : ~0ull);
  g->sst.back().data = nv;
  memcpy(h, &nv, a.size);
  s->XPR.write(rd, wdata);
  return true;
}

}  // namespace

bool cosim_init(const uint8_t *dram, uint64_t dram_base, uint64_t dram_size,
                const uint8_t *brom, uint64_t brom_base, uint64_t brom_size, const char *isa,
                const char *priv, int nharts) {
  g_live_dram = dram; g_live_base = dram_base; g_live_size = dram_size;
  g_mem = new Mem;
  g_mem->dram_base = dram_base;
  g_mem->brom_base = brom_base;
  g_mem->dram.assign((const char *)dram, (const char *)dram + dram_size);
  g_mem->brom.assign((const char *)brom, (const char *)brom + brom_size);
  g_mem->cfg.isa = isa;
  g_mem->cfg.priv = priv;
  g_mem->cfg.trigger_count = 0;
  if (cosim_pmp_n > 0) g_mem->cfg.pmpregions = cosim_pmp_n;
  g_mem->cfg.wfi_as_nop = true;     // Kuzgun's WFI commits once it stops waiting
  g_mem->cfg.mem_layout = {mem_cfg_t(dram_base, dram_size)};
  g_harts.resize(nharts);
  for (int h = 0; h < nharts; h++) {
    g = &g_harts[h];
    g->p = new processor_t(isa, priv, &g_mem->cfg, g_mem, h, false, fopen("/dev/null", "w"), std::cerr);
    g_mem->harts[h] = g->p;
    g->p->set_max_vaddr_bits(strchr(priv, 'S') ? 39 : 0);   // Kuzgun: Sv39 with S mode, else no MMU
    g->p->enable_log_commits();
    g->p->reset();
    g->misa = g->p->get_state()->misa->read();
    open_pmp();
  }
  return true;
}

bool cosim_commit(int hart, uint64_t pc, uint32_t insn, bool rvc, bool rd_en, bool rd_fp, int rd, uint64_t wdata, int priv) {
  char why[512];
  g = &g_harts[hart];
  state_t *s = g->p->get_state();
  insn = expand(insn, rvc);
  g->hist[g->hn++ % 32] = {false, pc, insn, rd_en, rd_fp, rd, wdata, priv};
  g->ncommit++;
  if (s->pc != pc) {
    snprintf(why, sizeof why, "pc: kuzgun 0x%llx, spike 0x%llx", (unsigned long long)pc, (unsigned long long)s->pc);
    dump(why); return false;
  }
  if (s->prv != (reg_t)priv) {
    snprintf(why, sizeof why, "privilege at 0x%llx: kuzgun %d, spike %d", (unsigned long long)pc, priv, (int)s->prv);
    dump(why); return false;
  }
  AtomPre ap = atom_pre(insn);
  if (!step_noirq(insn)) {
    snprintf(why, sizeof why, "kuzgun retired 0x%llx (0x%08x), spike took a trap", (unsigned long long)pc, insn);
    dump(why); return false;
  }
  bool abad = false;
  bool afix = atom_fix(ap, insn, rd_en, rd, wdata, &abad);
  if (abad) {
    snprintf(why, sizeof why, "0x%llx (0x%08x): kuzgun's atomic old value 0x%llx was not held by 0x%llx recently",
             (unsigned long long)pc, insn, (unsigned long long)wdata, (unsigned long long)ap.addr);
    dump(why); return false;
  }
  if (afix) {
    g_nshared++;
    if (!match_stores(why, sizeof why)) { dump(why); return false; }
    return true;
  }
  bool csr = is_csr(insn);
  // values defined by Kuzgun
  bool take = (csr && csr_override(csr_of(insn))) || (g_mem->mmio_read && is_load(insn));
  if (take && rd_en && rd != 0) {
    if (rd_fp) { freg_t f; f.v[0] = wdata; f.v[1] = ~(uint64_t)0; s->FPR.write(rd, f); }
    else s->XPR.write(rd, wdata);
  }
  if (csr && csr_of(insn) == CSR_MISA) g->p->put_csr(CSR_MISA, g->misa);
  // Kuzgun drops the LR reservation on every trap and xRET (allowed: an SC
  // may fail for such reasons); Spike keeps it, so drop it there too
  if (insn == 0x30200073 || insn == 0x10200073) g->p->get_mmu()->yield_load_reservation();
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
  // several harts: a plain load from shared data may see another order
  if (g_harts.size() > 1 && k_wr && s_wr && rd_fp == s_fp && rd == s_rd && wdata != s_v &&
      s->log_mem_read.size() == 1 && s->log_mem_write.empty()) {
    reg_t va = std::get<0>(s->log_mem_read[0]);
    unsigned sz = std::get<2>(s->log_mem_read[0]);
    uint64_t pa = 0;
    bool bare = va_to_pa(va, &pa);
    if (bare && !sh_load_ok(pa, sz, wdata) && getenv("KZ_SH_DEBUG")) {
      auto it = g_shadow.find(pa & ~7ull);
      fprintf(stderr, "[cosim] shared load va=0x%llx size=%u at cycle %llu; history:", (unsigned long long)va, sz,
              (unsigned long long)cosim_cycle);
      if (it != g_shadow.end()) for (auto &e : it->second) fprintf(stderr, " (%llu: 0x%llx)", (unsigned long long)e.cyc, (unsigned long long)e.v);
      fprintf(stderr, "\n");
    }
    if (bare && sh_load_ok(pa, sz, wdata)) {
      if (rd_fp) { freg_t f; f.v[0] = wdata; f.v[1] = ~(uint64_t)0; s->FPR.write(rd, f); }
      else s->XPR.write(rd, wdata);
      g_nshared++;
      return true;
    }
  }
  if (k_wr != s_wr || (k_wr && (rd_fp != s_fp || rd != s_rd || wdata != s_v))) {
    snprintf(why, sizeof why, "0x%llx (0x%08x): kuzgun %s%c%d=0x%llx, spike %s%c%d=0x%llx",
             (unsigned long long)pc, insn, k_wr ? "" : "no write ", rd_fp ? 'f' : 'x', rd,
             (unsigned long long)wdata, s_wr ? "" : "no write ", s_fp ? 'f' : 'x', s_rd,
             (unsigned long long)s_v);
    dump(why); return false;
  }
  return true;
}

bool cosim_trap(int hart, uint64_t epc, int cause, bool irq, uint64_t tval) {
  char why[512];
  g = &g_harts[hart];
  state_t *s = g->p->get_state();
  g->hist[g->hn++ % 32] = {true, epc, (uint32_t)cause, irq, false, 0, tval, 0};
  g->ntrap++;
  if (s->pc != epc) {
    snprintf(why, sizeof why, "trap epc: kuzgun 0x%llx, spike pc 0x%llx", (unsigned long long)epc,
             (unsigned long long)s->pc);
    dump(why); return false;
  }
  reg_t ret0 = s->minstret->read();
  if (irq) {
    g->nirq++;
    reg_t mip = s->mip->read();
    s->mip->backdoor_write_with_mask(~(reg_t)0, (reg_t)1 << cause);
    s->log_reg_write.clear();
    g->p->step(1);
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
  g->p->get_mmu()->yield_load_reservation();
  return true;
}

bool cosim_store(int hart, uint64_t pa, uint64_t data, uint8_t mask) {
  char why[512];
  g = &g_harts[hart];
  uint64_t prev = g_harts.size() > 1 ? sh_store(pa, data, mask) : 0;
  g->kst.push_back({pa, data, mask, prev});
  if (g->kst.size() > 64) {
    snprintf(why, sizeof why, "kuzgun wrote memory (pa=0x%llx mask=0x%02x data=0x%016llx) with no matching "
             "store on spike", (unsigned long long)g->kst.front().pa, g->kst.front().mask,
             (unsigned long long)g->kst.front().data);
    dump(why); return false;
  }
  if (!match_stores(why, sizeof why)) { dump(why); return false; }
  return true;
}

void cosim_report() {
  if (g_harts.size() > 1)
    fprintf(stderr, "[cosim] shared-memory loads that took another hart's order: %llu\n", (unsigned long long)g_nshared);
  for (size_t h = 0; h < g_harts.size(); h++) {
    g = &g_harts[h];
    std::string who = g_harts.size() > 1 ? " hart " + std::to_string(h) : "";
    fprintf(stderr, "[cosim]%s lock-step: %llu commits, %llu traps (%llu interrupts), %llu stores matched Spike\n",
            who.c_str(), (unsigned long long)g->ncommit, (unsigned long long)g->ntrap,
            (unsigned long long)g->nirq, (unsigned long long)g->nstore);
    if (!g->kst.empty() || g->sst.size() > 0)
      fprintf(stderr, "[cosim]%s at exit: %zu kuzgun / %zu spike stores not yet matched (in flight)\n",
              who.c_str(), g->kst.size(), g->sst.size());
  }
}
