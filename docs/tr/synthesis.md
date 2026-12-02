# Sentez

RTL sentezlenebilir olacak şekilde yazılmıştır: her cache ve tahminci dizisi
`rtl/kz_sram.sv` içindeki SRAM sarmalayıcılarından geçer, dolayısıyla FPGA
block RAM'ine ya da ASIC SRAM makrolarına geçmek yalnızca bu modülleri
değiştirmek demektir.  Yalnızca simülasyona ait kısımlar (DRAM modeli,
plusarg'lar, DPI çağrıları) `kz_soc.sv` / `kz_dram.sv` ve testbench içindedir.

## Yosys ile alan tahmini

`syn/area.sh`, bir yapılandırmanın tek bir modülünü projeye yerel Yosys ile
(slang SystemVerilog frontend'i) bir Xilinx ailesi için sentezler ve modül
başına hücre sayılarını yazdırır.  `syn/kz_sram_syn.sv`, simülasyon SRAM
modellerini araçların block RAM çıkarabilmesi için alışılmış byte-enable
şablonuyla değiştirir.

```sh
scripts/setup_tools.sh yosys
syn/area.sh 1W kz_core            # -> build/syn_1W/kz_core.{log,stat}
DEFS="-DKZ_BP_DIR=2" syn/area.sh 1W kz_core
```

1W preset'inde ölçülmüştür (Xilinx UltraScale+, `kz_core`'un tamamı, yaklaşık
1 h 40 min ve 4.5 GB bellek):

| Kaynak | 1W `kz_core` |
|---|---|
| LUT'lar | ~213k |
| flip-flop'lar | ~86k |
| block RAM | 73 (49 RAMB18 + 24 RAMB36) |
| DSP | 33 |

En büyük bloklar (hücre): decode + TAGE-SC-L + ITTAGE 62k, ROB 58k, frontend
32k, LSU 30k, D$ 22k, FPU 22k.  Orta boy bir FPGA'ya sığan bir çekirdeğe
giden yol yapılandırma knob'larıdır (TAGE yok, FPU yok, daha küçük ROB ve
cache'ler).

## Formal

`formal/iq/iq.sby` (SymbiYosys + z3 / abc), issue queue'nun özelliklerini
(hiçbir girdi iki kez issue edilmez, issue edilen girdiler geçerli ve hazır,
girdiler korunur, en eski önce seçilir) küçük bir örnek için sınırsız olarak
ispatlar; bkz. [Doğrulama](VERIFICATION.md).

```sh
scripts/setup_tools.sh sby venv
cd formal/iq && PATH=$PWD/../../tools/install/bin:$PWD/../../tools/install/venv/bin:$PATH sby -f iq.sby prove
```
