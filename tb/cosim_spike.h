// Lock-step co-simulation against Spike (see cosim_spike.cc).
#pragma once
#include <cstdint>

bool cosim_init(const uint8_t *dram, uint64_t dram_base, uint64_t dram_size,
                const uint8_t *brom, uint64_t brom_base, uint64_t brom_size, const char *isa,
                const char *priv, int nharts);
// false on a mismatch (details on stderr)
bool cosim_commit(int hart, uint64_t pc, uint32_t insn, bool rvc, bool rd_en, bool rd_fp, int rd, uint64_t wdata, int priv);
bool cosim_trap(int hart, uint64_t epc, int cause, bool irq, uint64_t tval);
// a write reaching the D$ / IO port (dword address, byte mask), in memory order
bool cosim_store(int hart, uint64_t pa, uint64_t data, uint8_t mask);
void cosim_report();
extern uint64_t cosim_cycle;     // current cycle (the testbench sets it)
extern int cosim_pmp_n;          // PMP entries of the build (0: none, Spike's PMP kept open)
