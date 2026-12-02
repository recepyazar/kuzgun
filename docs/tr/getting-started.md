# Başlarken

## Gereksinimler
* Verilator ≥ 5.0 (5.028 ile test edildi)
* RISC-V hedefli clang/lld (LLVM 18 ile test edildi); GCC RISC-V araç
  zincirine gerek yok
* Co-simulation için Spike (riscv-isa-sim, `--isa=rv64gcb_zicntr` ile
  çalıştırılır), device tree'ler için dtc
* riscv-tests, CoreMark, OpenSBI ve Linux kaynakları (ayrıca klonlanır)

Verilator ve Spike `scripts/setup_tools.sh` ile proje içine derlenebilir
(Verilator v5.028 ve sabitlenmiş bir Spike commit'i, `tools/install/` altına
kurulur ve git tarafından yok sayılır; g++, autoconf, flex, bison ve
help2man gerekir). Makefile ve `scripts/cosim_all.sh` bunları `$PATH`'teki
sürümlere tercih eder.

## Hızlı başlangıç
```sh
make sim                 # 2-wide build -> build/obj_2W/Vkz_soc
make sim CFG=4W          # 4-wide build
make bp                  # standalone TAGE-SC-L harness
make bp_ref              # reference CBP-2016 TAGE-SC-L driver

# riscv-tests (clang-built)
scripts/build_isa_tests.sh <riscv-tests> build/isa
scripts/run_isa.sh build/obj_2W/Vkz_soc build/isa '*-p-*'

# co-simulation against Spike
scripts/cosim_all.sh build/obj_2W/Vkz_soc build/isa '*'

# benchmarks + CoreMark
scripts/build_bench.sh <riscv-tests> build/bench <coremark>
MARCH=rv64gc_zba_zbb_zbs scripts/build_bench.sh <riscv-tests> build/bench_b <coremark>
build/obj_2W/Vkz_soc +elf=build/bench/coremark.riscv

# co-simulate a benchmark (counter reads differ by nature and are skipped)
build/obj_2W/Vkz_soc +elf=build/bench_b/coremark.riscv +trace=k.trace
spike --isa=rv64gcb_zicntr -l --log-commits build/bench_b/coremark.riscv 2> s.log
python3 scripts/cosim_diff.py k.trace s.log --skip-counters

# memory-hierarchy microbenchmarks and sweeps
scripts/build_membench.sh build/membench
scripts/memsweep.sh build/obj_2W/Vkz_soc "+no-l2 +no-nb +no-pf;+pf-dist=8" build/membench/*.riscv

# full regression for one configuration
scripts/regress.sh 2W
```

## Dizin yapısı
```
rtl/            core RTL (kz_*.sv), L2, DRAM model
tb/             Verilator testbenches (SoC, standalone predictor)
third_party/    CVFPU (fpnew) + needed common_cells
scripts/        build/run/regression/co-simulation scripts
sw/             bare-metal runtime (UART printf), CoreMark port, memory
                microbenchmarks (sw/membench), Linux bits
tools/bp_ref/   reference TAGE-SC-L driver and trace converter
docs/           documentation site sources (en/, tr/)
```

Sonraki adımlar: [Linux'u çalıştırmak](linux.md), [yapılandırmayı değiştirmek](configuration.md) ya da [doğrulama akışını çalıştırmak](VERIFICATION.md).
