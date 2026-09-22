// Run André Seznec's CBP-2016 64KB TAGE-SC-L (as distributed with the
// CBP-2025 framework) on a branch trace, CBP style (predict, then update
// immediately with the resolved outcome).
// Trace format (text, one branch per line):  <pc hex> <type> <taken 0/1> <next_pc hex>
//   type: 1 = conditional, 0 = direct uncond/call, 2 = indirect/return
#include <cstdint>
#include <cstdio>
typedef uint64_t UINT64;
#include "cbp2016_tage_sc_l.h"

int main(int argc, char **argv) {
  if (argc < 2) { fprintf(stderr, "usage: %s <trace>\n", argv[0]); return 2; }
  FILE *f = fopen(argv[1], "r");
  if (!f) { perror(argv[1]); return 2; }
  static CBP2016_TAGE_SC_L bp;
  bp.setup();
  unsigned long long pc, npc;
  int type, taken;
  uint64_t seq = 0, cond = 0, misp = 0, all = 0;
  while (fscanf(f, "%llx %d %d %llx", &pc, &type, &taken, &npc) == 4) {
    seq++; all++;
    if (type == 1) {
      bool pred = bp.predict(seq, 0, pc);
      bp.history_update(seq, 0, pc, 1, pred, taken, npc);
      bp.update(seq, 0, pc, taken, pred, npc);
      cond++;
      if (pred != (bool)taken) misp++;
    } else {
      bp.TrackOtherInst(pc, type, true, true, npc);
    }
  }
  printf("ref-tage-sc-l-64KB: branches=%llu cond=%llu mispredicts=%llu accuracy=%.3f%%\n",
         (unsigned long long)all, (unsigned long long)cond, (unsigned long long)misp,
         cond ? 100.0 * (cond - misp) / cond : 100.0);
  return 0;
}
