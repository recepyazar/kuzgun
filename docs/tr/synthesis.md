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

## sky130 tahmini ve OpenLane

`syn/asic/sky130_synth.sh` bir konfigürasyonu projeye ait Yosys ile
sky130_fd_sc_hd standart hücrelerine eşler; SRAM sarmalayıcıları kara kutu
kalır (fiziksel akışta SRAM makrosu ya da flop olurlar) ve script
boyutlarını listeler.  PDK volare'den gelir
(`tools/install/venv/bin/volare enable --pdk sky130 --pdk-root tools/install/pdk <sürüm>`).

| Preset | Standart hücre | Hücre alanı (SRAM'ler hariç) | En büyük blok |
|---|---|---|---|
| `TINY` | ~241 bin | 2.1 mm² | ROB 58 bin hücre (16 giriş) |
| `MIN` | ~370 bin | 3.3 mm² | ROB 129 bin hücre (32 giriş) |

ROB her girişte komutun tamamını tuttuğu için çekirdeğin dörtte biri ile
üçte biri arasındadır; alan için ilk hedef odur.

Fiziksel akış için `syn/asic/elab.sh` bir konfigürasyonu, tepe modül olarak
`syn/asic/kz_core_asic.sv` (simülasyona özel çıkışları olmayan çekirdek)
ile düz Verilog'a açar; `syn/asic/openlane_config.json` OpenLane 2
konfigürasyonudur (Nix ile kurulur).  Tam bir TINY koşusu üzerinde
çalışılıyor: diziler flop iken OpenLane içindeki sentez yavaş.

## Vivado

`syn/vivado/pack.sh` kaynakları `build/kuzgun_vivado.tar.gz` içinde
toplar; Vivado'lu bir makinede `vivado -mode batch -source run.tcl -tclargs
2W xcvu9p-flga2104-2L-e 20 ["KZ_BP_DIR=1 ..."]` `kz_core`'un out-of-context
sentezini ve place & route'unu koşar, fmax'ı, en kötü yolları (birim birim
de) ve modül başına kullanımı yazar.

İlk koşu, VU9P'de (VCU118) 2W: yaklaşık 32 MHz, 271 bin LUT, 99 bin flop,
126 block RAM.  En kötü yolların hepsi decode'daki TAGE-SC-L döngüsü (fetch
queue → decode → tahmin → sonraki fetch adresi → predictor dizisi adresi,
tek çevrimde, 92 mantık seviyesi); [pipeline diyagramında](PIPELINE.md)
işaretli.  Bu tahmini iki çevrime bölmek ana kaldıraç.

## Formal

`formal/iq/iq.sby` (SymbiYosys + z3 / abc), issue queue'nun özelliklerini
(hiçbir girdi iki kez issue edilmez, issue edilen girdiler geçerli ve hazır,
girdiler korunur, en eski önce seçilir) küçük bir örnek için sınırsız olarak
ispatlar; bkz. [Doğrulama](VERIFICATION.md).

```sh
scripts/setup_tools.sh sby venv
cd formal/iq && PATH=$PWD/../../tools/install/bin:$PWD/../../tools/install/venv/bin:$PATH sby -f iq.sby prove
```
