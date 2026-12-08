# Yapılandırma
Bir preset (`make sim CFG=1W|2W|4W|MIN|TINY`, `rtl/kz_pkg.sv`) tüm knob'ları belirler;
her knob ayrıca `DEFS="-DKZ_<KNOB>=<value>"` ile tek başına da ezilebilir.
Bir varyant `build/obj_<CFG>_<hash>` altına derlenir (`make simpath DEFS=...`
yolu yazdırır).  Doğruluk yapılandırmaya bağlı değildir: her varyant Spike'a
karşı aynı lock-step regresyonunu çalıştırır.

| Knob | Değerler | Anlamı |
|---|---|---|
| `FETCH_BYTES` `DEC_W` `COMMIT_W` `INT_PORTS` | preset | genişlikler |
| `NUM_PREG` `ROB_SIZE` `IQ_INT` `IQ_FP` `MEMQ_SIZE` `STQ_SIZE` `FQ_SIZE` | preset | yapı boyutları |
| `BP_DIR` | 0 TAGE-SC-L, 1 bimodal (1024 sayaç), 2 statik (geriye doğru alınır) | yön tahmincisi; 1 ve 2 TAGE-SC-L'yi kaldırır |
| `HAS_ITTAGE` | 0 / 1 | dolaylı hedef tahmincisi (0: BTB hedefi, yoksa fall-through) |
| `RAS_N` | 0 ya da ikinin kuvveti | return address stack (0: dönüşler BTB'yi kullanır) |
| `BTB_ENTRIES` | 0 ya da ikinin kuvveti (≥ 4) | fetch BTB'si (0: yok; fetch sıralı ilerler, yönlendirmeyi decode / execute yapar) |
| `TAGE_NT` `TAGE_LOGT` `TAGE_LOGB` | 1-12, log2 boyutlar | TAGE-SC-L'nin etiketli tabloları, tablo başına girdi sayısı, bimodal girdileri |
| `IC_SETS` `IC_WAYS` | 2-64 set (VIPT: index sayfa içinde), ikinin kuvveti way | I$ geometrisi (64 B satırlar) |
| `DC_SETS` `DC_WAYS` | 2-64 set, ≥ 2 way (pseudo-LRU ağacı) | D$ geometrisi |
| `ITLB_N` `DTLB_N` | ≥ 1 | TLB girdileri |
| `IC_MSHR` `DC_MSHR` `L2_MSHR` | 1-16 (I$), 2-16 | bekleyen miss'ler (≤ 16: 4 bitlik istek kimliği) |
| `HAS_L2` `L2_SETS` `L2_WAYS` | 0 / 1, ikinin kuvvetleri | L2 var mı (0: L2 mantığı yok, L1'ler doğrudan DRAM'de) ve geometrisi |
| `NUM_HARTS` | 1..16 (denenen: 1, 2, 4) | çekirdek sayısı; birden fazlası tutarlı önbellekleri (tutarlı L2, MESI L1 D$) derler, bkz. [Çok çekirdek](multicore.md) |
| `HAS_IPF` `HAS_DPF` `DC_PF_ENT` | 0 / 1, girdiler | I$ prefetcher'ı, D$ stride prefetcher'ı ve tablosu |
| `HAS_M` `HAS_A` `HAS_F` `HAS_D` `HAS_C` | 0 / 1 (D, F'yi gerektirir) | ISA uzantıları: kapalı olan derlenmez, komutları illegal trap verir; `misa` uygulanan kümeyi gösterir |
| `HAS_ZBA` `HAS_ZBB` `HAS_ZBS` | 0 / 1 | bit işleme uzantıları (üçü birden varsa `misa.B`) |
| `HAS_S` `HAS_U` | 0 / 1 (S, U'yu gerektirir) | Sv39'lu supervisor modu, user modu; CSR'lar ve `mstatus` alanları buna uyar |
| `PMP_N` | 0..16 (preset'ler: 16, MIN 8, TINY 0) | PMP girdileri; 0: PMP yok, CSR'ları 0 okunur |

## Küçük preset'ler

| Preset | İçerik | CoreMark IPC (`rv64imc` derlemesi) |
|---|---|---|
| `MIN` | Linux çalıştırabilen en küçük çekirdek: 1W genişlikleri, RV64IMAC, M/S/U + Sv39, bimodal predictor, küçük RAS / BTB, 4 KiB I$ / D$, L2 yok, prefetcher yok, FPU yok | 0.85 |
| `TINY` | RV64IMC, yalnızca M modu, statik tahmin, ROB 16, 2 KiB I$ / D$ | 0.71 |

İkisi de ISA, bench ve directed testlerde lock-step temizdir (olmayan bir
uzantıyı kullanan testler Kuzgun'da ve Spike'ta aynı şekilde trap eder).
F/D'siz çekirdekler için CoreMark `CM_FLAGS=-DHAS_FLOAT=0
MARCH=rv64imc_zicsr_zifencei scripts/build_bench.sh ...` ile derlenir.
`MIN`'de Linux için FP'siz derlenmiş bir kernel ve kullanıcı alanı gerekir.

Çalışma zamanı: `+bp-static` (`mem_cfg.bp_static`) her derlemede dallanmaları
statik olarak tahmin eder ve dolaylı tahminciyi yok sayar.

Aynı şekilde doğrulanan bellek hiyerarşisi varyantları (ISA / arch / bench /
directed / membench / fuzz, lock-step'te): 32 x 8-way L1'ler ve 4 MSHR'lı
128 x 4-way L2 ile 2W (CoreMark IPC 1.572); 16 x 1-way I$, 16 x 2-way D$,
2 / 4 girdilik TLB'ler, tek I$ MSHR'ı, iki D$ MSHR'ı, L2'siz ve
prefetcher'sız 2W (IPC 1.155); aynısı hiç branch predictor olmadan 1W'de
(IPC 0.612).

Farklı tahminci yapılandırmalarıyla 2W CoreMark (hepsi lock-step'te Spike
ile birebir aynı):

| Yapılandırma | IPC | koşullu isabet |
|---|---|---|
| varsayılan (TAGE-SC-L, ITTAGE, RAS 16, BTB 512) | 1.573 | 99.11 % |
| `TAGE_NT=4 TAGE_LOGT=9 HAS_ITTAGE=0 RAS_N=8 BTB_ENTRIES=64` | 1.397 | 98.29 % |
| `BP_DIR=1` (bimodal) | 1.368 | 92.80 % |
| `BP_DIR=2` (statik) | 1.183 | 83.71 % |
| `BP_DIR=2 HAS_ITTAGE=0 RAS_N=0 BTB_ENTRIES=0` (hiç tahminci yok) | 0.980 | 83.71 % |
