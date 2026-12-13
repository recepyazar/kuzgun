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

### Caravel top

`rtl/kz_caravel.sv`, Caravel kullanıcı alanı için çip top'udur
(`user_project_wrapper` portları): bir çekirdek (çip için TINY), 0x8000_0000'da
çip içi program / veri SRAM'i ve 0x1000'de bir satırlık boot RAM; ikisini de
yönetim SoC'si Wishbone üzerinden yazar, sonra `CTRL.run`'ı kurar.  Bir satır
denetleyicisi I$ / D$ dolum ve geri yazmalarını sekiz 64 bitlik vuruşla
yapar; CLINT; GPIO 16 (TX) / 17 (RX) üzerinde 16 baytlık TX FIFO'lu 16550
alt kümesi bir UART (FIFO doluyken THR yazması bekler, yoklama yapmayan
`printf` karakter kaybetmez), 16x örneklemeli RX ve `meip` üzerinde kesme;
sifive,test0 bitirici bir durum register'ı ve pin olarak.

| Wishbone adresi | Register |
|---|---|
| 0x3000_0000 + n | program SRAM'i |
| 0x3010_0000 + n | boot RAM (64 bayt) |
| 0x3020_0000 | CTRL: bit 0 run (çekirdek reset'ten çıkar) |
| 0x3020_0004 | STATUS: bit 0 bitti, bitiricinin word'ü |
| 0x3020_0008 | RTC_DIV: `mtime` tick'i başına cycle |

`make sim-caravel CFG=TINY` onu `tb/kz_caravel_sim.sv` altında derler; bu
sarmalayıcının portları `kz_soc` ile aynıdır, yani bilinen testbench ve
plusarg'lar çalışır: sarmalayıcı yönetim SoC'sini oynar (boot ROM'u ve
programı Wishbone ile kopyalar, sonra run'ı kurar), UART TX pinini konsola
çözer ve RX pinini `+uart-rx`'ten sürer.  TINY'de ISA testleri (82 OK,
kalanı A / S modu ister), CoreMark, Dhrystone ve diğer benchmark'lar Spike
ile lock-step'te koşar; bir UART yankı testi girdisini RX pini ve kesmesiyle
alır.

Program belleği PDK'nın OpenRAM makrosundan,
`sky130_sram_2kbyte_1rw1r_32x512_8` (512 x 32 bit, 0.28 mm²), 64 bitlik word
başına yan yana iki tane ile kurulur (`rtl/sim/` makronun portları ve
zamanlamasıyla bir Verilator modeli tutar: girişler saat kenarında
kaydedilir, veri yalnızca sonraki cycle'da geçerlidir).  Çip 16 KiB alır,
sekiz makro (~10 mm²'lik kullanıcı alanının ~2.3 mm²'si); cache'ler flop
kalır, çünkü 16 satırlık dizileri hiçbir makroya uymaz.  Çip programları
`-Os`, sıkıştırılmış bölümler (`sw/common/chip.ld`) ve 2 KiB stack
(`STKSHIFT=11`) ile derlenir: CoreMark (11.2 KiB), median, multiply, towers
ve vvadd sığar ve 16 KiB'lık derlemede lock-step'te geçer (`make sim-caravel
CFG=TINY DEFS=-DKZ_CV_MEM_KB=16`, nightly işi `caravel`); CoreMark iki
iterasyonu 1.21 M cycle'da bitirir (1.65 CoreMark/MHz).  Varsayılan
simülasyon belleği 256 KiB'tır, bilinen test programları için (runtime'ın
varsayılan stack'i 128 KiB).

### Yerleşimden önce timing

`syn/asic/caravel_synth.sh [CFG] [periyot ns]` `kz_caravel`'i sentezler
(Yosys, gecikme hedefi periyot olan ABC, cache'ler flop, SRAM makroları
liberty timing'leriyle kara kutu) ve OpenROAD'u koşturur: `repair_design
-buffer_gain` (buffer'lama ve boyutlandırma; henüz yerleşim yok, yani kablo
gecikmesi yok) ve STA, yollarda hiyerarşik net isimleriyle.  TINY, 16 KiB:
sentezden sonra 3.0 mm² hücre, buffer'lardan sonra ~3.9 mm² (makrolarla 6.2
mm²).  25 ns'de en kötü yol 26.1 ns (-1.3 ns, kablosuz ~38 MHz): LSU'nun A
aşamasındaki adres toplayıcısı (`u_lsu.au`, rs1 + imm) aynı cycle içinde
D$ okuma isteğini, onun bankasını ve bir store'un yanında yazıp yazmayacağı
kararını besler, D$ veri bankası flop'larında (`u_dc.g_bank.u_data.mem`) ve
LSU'nun M aşaması register'larında biter; en kötü 40 uç noktanın hepsi
orada.  Yerleşim ve yönlendirme kablo gecikmesi ekler, yani çip saati daha
düşük olacak; sıradaki adım fiziksel akış.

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
