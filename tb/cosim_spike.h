// Lock-step co-simulation against Spike (see cosim_spike.cc).
#pragma once
#include <cstdint>

bool cosim_init(const uint8_t *dram, uint64_t dram_base, uint64_t dram_size,
                const uint8_t *brom, uint64_t brom_base, uint64_t brom_size, const char *isa);
// false on a mismatch (details on stderr)
bool cosim_commit(uint64_t pc, uint32_t insn, bool rvc, bool rd_en, bool rd_fp, int rd, uint64_t wdata, int priv);
bool cosim_trap(uint64_t epc, int cause, bool irq, uint64_t tval);
void cosim_report();
