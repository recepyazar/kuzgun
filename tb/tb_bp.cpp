// Standalone harness for the RTL TAGE-SC-L (kz_tage_sc_l): drives a branch
// trace CBP-style (predict, then update immediately with the outcome), i.e.
// the predictor algorithm without pipeline effects.  Per branch: one cycle
// to read the arrays, one to predict + commit, one for the update stage.
#include <cstdio>
#include <cstdint>
#include "Vkz_tage_sc_l.h"
#include "verilated.h"

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  if (argc < 2) { fprintf(stderr, "usage: %s <branch trace>\n", argv[0]); return 2; }
  FILE *f = fopen(argv[1], "r");
  if (!f) { perror(argv[1]); return 2; }
  auto *m = new Vkz_tage_sc_l;
  m->clk = 0; m->rst_n = 0; m->shared_rd = 0; m->eval();
  for (int i = 0; i < 2 * 4096; i++) { m->clk = !m->clk; m->eval(); }   // array init under reset
  m->rst_n = 1; m->eval();
  auto tick = [&]() { m->clk = 1; m->eval(); m->clk = 0; m->eval(); };
  unsigned long long pc, npc;
  int type, taken;
  uint64_t cond = 0, misp = 0, src[5] = {0}, srcm[5] = {0};
  while (fscanf(f, "%llx %d %d %llx", &pc, &type, &taken, &npc) == 4) {
    m->p_pc = pc; m->s_pc = pc; m->c_pc = pc;
    m->s_valid = 0; m->c_valid = 0; m->flush = 0;
    m->r_valid = 1; m->r_pc = pc;
    tick();                                   // array read
    m->r_valid = 0;
    m->eval();
    if (!m->p_ok) { fprintf(stderr, "prediction words not ready\n"); return 1; }
    bool pred = m->p_taken;
    int s = m->p_src;
    if (type == 1) {
      cond++;
      src[s]++;
      if (pred != (bool)taken) { misp++; srcm[s]++; }
    }
    m->s_valid = 1; m->s_type = type; m->s_taken = (type == 1) ? taken : 1; m->s_target = npc;
    m->c_valid = 1; m->c_type = type; m->c_taken = (type == 1) ? taken : 1; m->c_target = npc;
    tick();                                   // predict + commit (update read)
    m->s_valid = 0; m->c_valid = 0;
    tick();                                   // update stage writes
  }
  printf("rtl-tage-sc-l(ideal): cond=%llu mispredicts=%llu accuracy=%.3f%%\n",
         (unsigned long long)cond, (unsigned long long)misp, cond ? 100.0 * (cond - misp) / cond : 100.0);
  const char *nm[5] = {"bimodal", "tage", "tage-alt", "loop", "sc"};
  for (int i = 0; i < 5; i++)
    if (src[i]) printf("   provider %-9s: %8llu predictions, %6llu mispredicts (%.2f%%)\n", nm[i],
                       (unsigned long long)src[i], (unsigned long long)srcm[i], 100.0 * srcm[i] / src[i]);
  delete m;
  return 0;
}
