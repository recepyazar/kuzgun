# Başvuru

## Simülatör seçenekleri
```
+elf=<file>          program to load (entry reached via the boot ROM at 0x1000)
+dtb=<file>          device tree placed at 0x1020 (a1 at entry)
+trace=<file>        Spike-compatible commit log
+max-cycles=<N>      simulation limit
+progress=<N>        print progress every N cycles
+uart-quiet          suppress UART output
+mem-lat=<N>         DRAM latency in cycles (default 100)
+mem-ii=<N>          cycles per 64 B DRAM transfer (default 4, i.e. 16 B/cycle)
+no-l2 +no-nb +no-pf disable the L2 / non-blocking loads / D$ prefetcher
+pf-dist=<N>         prefetch distance (default 8 lines)
+no-inb +no-ipf      blocking I$ (one fill, no I-prefetch) / no I-prefetch
+no-ldwake           wake load consumers at writeback only (no early wakeup)
+bp-1rd              predictor arrays with one read port shared by prediction and update
+bp-static           static branch prediction (backward taken) and no indirect predictor
+cosim-counters      cycle/mcycle read as instret (Spike behaviour) for co-simulation
+uart-ts             prefix every UART output line with the current cycle
+csr-flush-all       flush the pipeline on every CSR write (original behaviour)
+mem-jitter=<N>      verification: 0..N extra cycles per DRAM read (in order)
+mem-stall=<P>       verification: DRAM refuses a request with probability P/128
+stress-seed=<S>     seed of the two above
+trace-cyc           prefix commit-log lines with the cycle (debugging)
+cov=<file>          coverage output of a `make cov` build (default coverage.dat)
+cosim               lock-step co-simulation against Spike (stops at the first difference)
+cosim-isa=<isa>     Spike ISA string for +cosim (default rv64gcb_zicntr)
+load=<file>@<addr>  copy a raw file into DRAM (e.g. an initrd, see scripts/build_utest.sh)
```

## SoC bellek haritası
| Bölge | Taban adres | Boyut |
|---|---|---|
| Boot ROM | 0x0000_1000 | 60 KiB |
| Test sonlandırıcı (sifive,test0) | 0x0010_0000 | 4 KiB |
| CLINT | 0x0200_0000 | 768 KiB |
| PLIC (hart başına M ve S bağlamı, 7 kaynak: 1 = UART) | 0x0C00_0000 | 64 MiB |
| UART 16550 | 0x1000_0000 | 4 KiB |
| DRAM | 0x8000_0000 | 256 MiB (model) |

## Lisans notları
Kuzgun RTL'i özgün bir çalışmadır.  `third_party/cvfpu` upstream
lisanslarını korur (Solderpad 0.51 / Apache-2.0, bkz. oradaki
`README.license.md`); içine alınmış (vendored) OpenC910/OpenE906 birimleri
kendi lisanslarına tabidir.  `tools/bp_ref/cbp2016_tage_sc_l.h`, CBP-2025
çerçevesinden alınmış André Seznec'in CBP-2016 tahmincisidir.
