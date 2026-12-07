# Sonuçlar

Tüm sayılar simülasyonda (Verilator) ölçülmüştür; buradaki hiçbir değer henüz silikondan ya da FPGA'dan gelmiyor.


## Doğruluk (üç konfigürasyonun hepsinde)
| Test seti | Sonuç |
|---|---|
| riscv-tests rv64ui/um/ua/uf/ud/uc/uzba/uzbb/uzbs/mi/si, fiziksel + sanal (323 test) | 318'i Spike ile commit commit birebir aynı; 5 zararsız fark (`marchid`=0, Spike'ta 5; `lrsc` p/v'de Spike'ta sahte bir SC başarısızlığı; `misa` salt okunur, Spike ise `ma_fetch`'in C'yi temizlemesine izin veriyor; PMP yok, `pmpaddr` PMP gerektiriyor) |
| riscv-arch-test 3.10.0, rv64i_m I/M/A/C/F/D/B/Zifencei/privilege (221 test, `scripts/build_arch_tests.py`) | 221'inin tamamı Spike ile commit commit birebir aynı, imzalar (signature) dahil |
| riscv-tests benchmark'ları + CoreMark | hepsi geçiyor (CoreMark CRC'leri referans değerlerle eşleşiyor; CoreMark'ın kendi "Errors detected" satırı yalnızca resmi koşular için konan ≥10 s kuralını yansıtıyor) |
| riscv-tests benchmark'ları + CoreMark (`rv64gc` ve `rv64gc_zba_zbb_zbs` derlemeleri) ve bellek mikrobenchmark'ları | hepsi geçiyor; commit logları ilk komuttan son komuta kadar Spike ile aynı (`+cosim-counters` ile koşuldu) |
| Tüm opsiyonel özellikler kapalıyken ISA testleri (`+no-l2 +no-nb +no-pf +no-inb +no-ldwake +bp-1rd`) | aynı sonuç (önceki 302 testlik sette ölçüldü) |
| OpenSBI 1.5.1 + Linux 6.6 (`CONFIG_RISCV_ISA_ZBB=y`) | kullanıcı alanındaki `/init`'e kadar boot ediyor, SBI SRST ile kapanıyor; `/proc/cpuinfo` `zba_zbb_zbs` gösteriyor ve çekirdeğin Zbb string rutinleri çekirdek (core) üzerinde çalışıyor |

`ma_data` (p/v) uygulanamaz (N/A): Kuzgun hizasız (misaligned) load ve
store'larda trap üretir; spesifikasyon buna izin verir (Linux için OpenSBI
bunları emüle eder) ve Spike da aynı şekilde trap üretir. Test ise donanım
desteği varsayar. Uygulanamayan testler gerekçeleriyle
`scripts/na_tests.txt`'de listelenir; `lockstep_all.sh` bunları TESTFAIL
yerine N/A olarak raporlar.
`rv64mi-p-breakpoint` derlenmiyor (debug trigger'ları).

## Doğrulama kampanyaları (2W)
Her şey Spike'a karşı commit commit kontrol edilir; zamanlama ayarları
mimari sonucu değiştirmez, dolayısıyla her fark bir hatadır (bug).

| Kampanya | Koşu | Sonuç |
|---|---|---|
| `scripts/stress.sh`: her seed için rastgele bir test (ISA / bench / membench) ve rastgele bir bellek sistemi (`+mem-lat` 1..300, `+mem-ii` 1..16, `+mem-jitter` 0..200, `+mem-stall` 0..110/128, chicken bit'ler, `+pf-dist`) | 300 | 300 aynı |
| aynısı, arch-test ve X-rastgeleleştirilmiş derleme eklenerek (`make xrand`, reset'in kurmadığı durum her seed'de farklı) | 400 | 400 aynı |
| `make xrand`, birkaç X seed'iyle CoreMark | | ITTAGE başlatma taramasının (init sweep) reset altında çalışmadığını buldu (düzeltildi): çevrim sayıları artık seed'den bağımsız |
| `scripts/riscv_dv.py`: riscv-dv (pygen) rastgele programları, M modu | 200 | çevrimdışı diff'te 198 aynı (2'si: riscv-dv `misa`'ya yazıyor, Spike B'yi düşürüyor, Kuzgun'un `misa`'sı salt okunur); lock-step'te 200 temiz |
| Lock-step ko-simülasyon (`+cosim`, `scripts/lockstep_all.sh`): ISA / arch-test / bench / riscv-dv | 754 | uyuşmazlık yok (`pmpaddr` ikisinde de başarısız: henüz PMP yok; `ma_data` p/v N/A) |
| Lock-step Linux boot (OpenSBI + Linux 6.6, `/init`'e ve kapanışa kadar), varsayılan bellek sistemi | 1 | 39.26 M komut, 15 726 trap (86 kesme), 6.43 M store, komut komut Spike ile aynı |
| Rastgele bellek sistemleri altında lock-step Linux boot (`+mem-lat` / `+mem-ii` / jitter / stall'lar / `+no-l2` / `+bp-1rd`) | 4 | bellek güncellemesi ile commit'i arasında bir kesme geldiğinde iki kez uygulanan bir AMO buldu (düzeltildi); düzeltmeden sonra 4'ü de aynı (her birinde 88-104 kesme) |
| `scripts/fuzz.sh` + `fuzz_gen.py`: rastgele programlar (M / S / U, Sv39, her 1-20 tick'te timer kesmesi, aynı adrese düşen (aliasing) load / store / AMO / LR-SC, FP, M, B, dallanmalar, döngüler, dolaylı atlamalar, CSR'ler, fence'ler, trap'ler) rastgele bellek sistemleri altında, lock-step | 2000 | ilk 1000: 970 aynı, 30'u üreteç hatasıydı (düzeltildi, bu seed'ler artık geçiyor); ikinci 1000: hepsi aynı (11.3 M komut, 318 k trap, 159 k kesme; 221 M / 99 M+VM / 325 S / 355 U programı) |
| Assertion'lar (`KZ_ASSERT`, `make sim`'de açık): free-list korunumu ve committed-RAT tekliği, tekrarlanan D$ / L2 MSHR satırı yok, fill'ler yalnızca bekleyen MSHR'lere, STQ sayaçları, ROB sayacı, tamamlanmış bir AMO / IO işlemi beklerken bellek yazımı yok | yukarıdakilerin hepsi + 300 fuzz seed'i + stres altında bir lock-step Linux boot | hiçbiri tetiklenmedi |
| `sw/directed/amo_irq.S` (her mtime tick'inde timer kesmesi altında bir AMO döngüsü) | | düzeltilmemiş çekirdekte her konfigürasyonda başarısız, düzeltmeden sonra geçiyor; lock-step'te 3 336 kesme Spike ile aynı |

**Lock-step ko-simülasyon** (`tb/cosim_spike.cc`, `+cosim`): Spike
testbench'e bağlanır ve Kuzgun'un her commit'ini ve trap'ini kendi bellek
kopyası üzerinde yeniden oynatır; pc, ayrıcalık seviyesi, retire mi trap mi,
register yazımı ve trap cause / epc / tval anında karşılaştırılır; D$ / IO
portuna ulaşan her yazım (STQ boşaltma, AMO / SC) Spike'ın store'larıyla
sırasıyla eşleştirilir (sayfa ofseti, byte şeritleri, veri).  MMIO load'ları
ile sayaç, `mip` / `sip`, PMP register'ları ve `marchid` / `mimpid`
okumalarında Kuzgun'un değerleri alınır; Spike kendiliğinden hiçbir kesme
almaz, Kuzgun'un aldığı kesmeyi alır ve aynı trap'e girmek zorundadır.
Yasal gerçekleme farkları açıkça ele alınır: `misa` yazımları Spike'ta geri
alınır, Spike bir açık PMP girdisi tutar, Kuzgun'da olmayan debug-trigger
CSR'lerine erişimler Spike'ta da trap üretir, `medeleg[0]` farklı olabilir.
Çevrimdışı log diff'inden farklı olarak bu yöntem kesmeleri ve cihaz
girdisini de kapsar, böylece tüm Linux boot'u kontrol edilir.

pygen burada riscv-dv'nin üretebileceklerini sınırlıyor: yönlendirilmiş
(directed) komut akışları yok, alt programlar yok, yalnızca M modunda boot
(bunların her biri Python üretecinde takılıyor ya da başarısız oluyor),
program başına ~2000 komut.

## Performans (IPC, varsayılan bellek sistemi: 100 çevrimlik DRAM, L2, non-blocking I$ ve D$, prefetcher'lar)

![1W, 2W ve 4W için bench başına IPC](img/ipc.svg)

| Benchmark | 1W | 2W | 4W |
|---|---|---|---|
| CoreMark   | 0.94 | 1.57 | 2.01 |
| Dhrystone  | 0.95 | 1.65 | 1.75 |
| multiply   | 0.94 | 1.77 | 2.54 |
| qsort      | 0.78 | 1.19 | 1.42 |
| spmv       | 0.68 | 0.91 | 0.95 |
| median     | 0.64 | 0.85 | 0.92 |

2W CoreMark, `rv64gc` ile ≈ 3.86 CoreMark/MHz, **`rv64gcb` ile ≈ 4.17
CoreMark/MHz** (çevrim sayısı `rdcycle`'dan, 3 iterasyon).  Bu tablonun
önceki sürümüne göre kazanç (2W CoreMark'ta 1.46) erken load wakeup'tan
geliyor; SRAM dönüşümünün kendisi IPC açısından nötr (bkz. *SRAM dizileri*).

## SRAM dizileri
Her cache ve predictor dizisi, `rtl/kz_sram.sv` içindeki üç genel sarmalayıcının
(`kz_sram_sp` 1RW, `kz_sram_dp` 1R1W, `kz_sram_2r1w` = iki 1R1W kopyası)
arkasında duran senkron bir SRAM'dir (okuma verisi adresten bir çevrim
sonra gelir); dolayısıyla FPGA block RAM'ini ya da ASIC makrolarını
hedeflemek yalnızca bu modülleri değiştirmek demektir.  Valid / dirty /
replacement bitleri ve flash clear gerektiren her şey dizilerin yanında
flop'larda kalır.  Pipeline'lar bunların etrafında şöyle düzenlendi:

* **I$ + BTB**: *bir sonraki* fetch pc'siyle (redirect / sonraki blok /
  BTB hedefi mux'ı) okunur, böylece alınan (taken) bir dallanma yine de
  balon (bubble) maliyeti getirmez; fetch bloğu başına bir veri bankı; dönen
  satırlar, dizi portu boşalana kadar tek satırlık bir fill buffer'da
  (fetch onu da okur) bekler.  BTB hit/way bilgisi komutla birlikte taşınır,
  bu yüzden BTB eğitimi okuma gerektirmez.
* **D$**: 1RW tag'ler (+ store kontrolleri / prefetch için bir tag kopyası),
  sekiz dword bankı; load diziyi R'de sanal indeksle okur, A'da karşılaştırır
  ve forward eder, **tüketicilerini A'da uyandırır** ve M'de writeback yapar;
  store'lar küçük bir way cache kullanarak başka bir bankın okumasıyla
  birlikte issue edilir.
* **L2**: seri tag-sonra-veri pipeline'ı (P0 kabul + tag okuma, P1 karar,
  P2 veri erişimi).
* **TAGE-SC-L / ITTAGE**: decode bir sonraki dallanmayı bir çevrim önceden
  belirler (fetch queue'dan ve ona giren girdilerden) ve diziler bir sonraki
  çevrimin spekülatif geçmişiyle (history) okunur; commit ikinci bir okuma
  portu üzerinden yeniden okur ve bir çevrim sonra günceller.  Diziler reset
  tutulurken başlatılır.

Dönüşümün maliyeti (2W, IPC ya da kernel çevrimleri; "yalnızca D$" yalnızca
D$'ın SRAM'de olduğu önceki commit'tir):

| | Yalnızca D$ | Tüm diziler SRAM'de | + tek predictor okuma portu (`+bp-1rd`) |
|---|---|---|---|
| CoreMark | 1.572 | 1.573 | 1.555 |
| Dhrystone | 1.654 | 1.653 | 1.547 |
| qsort | 1.192 | 1.191 | 1.188 |
| median | 0.852 | 0.846 | 0.836 |
| spmv | 0.910 | 0.910 | 0.910 |
| memcpy / rsort | 1.496 / 1.069 | 1.497 / 1.069 | – / 1.067 |
| ardışık toplam 2 MiB (kernel) | 921.6 K | 934.9 K* | |
| pointer chase 2 MiB (kernel) | 3.637 M | 3.670 M | |
| Linux kernel boot | 27.24 M | 27.35 M | |
| 5000 × `getppid()` | 1.125 M | 1.126 M | |

\* DRAM'e bağlı kernel'ler %1–1.5 kaybediyor: DRAM'den gelen bir satır artık
MSHR'si yanıt vermeden önce L2 pipeline'ından (tag okuma, karar) geçiyor;
bu, flop tabanlı L2'ye göre bir çevrim fazla.  Tek predictor okuma portuyla,
dallanma yoğun döngüler çevrim başına neredeyse iki okumaya (tahmin +
commit anında yeniden okuma) ihtiyaç duyar ve decode'u durdurur (Dhrystone
−%6.4); predictor dizilerinin iki okuma portu olmasının nedeni budur.
Pipeline'daki dallanma doğruluğu değişmedi (CoreMark %99.110, flop
tablolarla %99.089).

## Bellek hiyerarşisi
**Neden gerekliydi.**  Orijinal bellek sistemiyle (blocking D$, L2 yok)
veri üzerinde gezinen kodun IPC'si DRAM gecikmesi arttıkça çöküyor (2W):

| IPC | 14 çevrim | 100 çevrim | 200 çevrim |
|---|---|---|---|
| CoreMark | 1.46 | 1.44 | 1.42 |
| qsort    | 1.13 | 1.02 | 0.92 |
| rsort    | 1.04 | 0.76 | 0.58 |
| memcpy   | 1.16 | 0.75 | 0.49 |
| vvadd    | 0.92 | 0.45 | 0.28 |
| spmv     | 0.89 | 0.35 | 0.20 |

CoreMark ve Dhrystone cache'e sığıyor (CoreMark toplamda 205 DRAM okuması
yapıyor), bu yüzden neredeyse hiç etkilenmiyorlar.

**Ablasyon** (2W, 100 çevrimlik DRAM, 16 B/çevrim).  Orijinal bellek
sistemine (blocking I$ ve D$, L2 yok, prefetch yok) göre hızlanma; *kernel*
satırları yalnızca `sw/membench/membench.c`'nin ölçülen döngüsünü, diğerleri
programın tamamını ölçer.  L2, NB (non-blocking load'lar) ve PF (D$
prefetcher'ı) birer birer, sonra üçü birlikte, en son da üstüne next-line
prefetcher'ıyla birlikte non-blocking I$ açılır:

| Program | Metrik | L2 | NB | PF | D tarafı (üçü birlikte) | + I$ | IPC önce → sonra |
|---|---|---|---|---|---|---|---|
| CoreMark   | program | 1.00× | 1.00× | 1.00× | 1.00× | 1.01× | 1.44 → 1.46 |
| Dhrystone  | program | 1.00× | 1.00× | 1.00× | 1.00× | 1.02× | 1.39 → 1.42 |
| memcpy     | program | 1.33× | 1.10× | 1.60× | 1.62× | **1.63×** | 0.75 → 1.23 |
| rsort      | program | 1.21× | 1.01× | 1.12× | 1.33× | **1.33×** | 0.78 → 1.04 |
| spmv       | program | 1.30× | 1.13× | 1.58× | 1.99× | **2.01×** | 0.43 → 0.86 |
| vvadd      | program | 0.97× | 1.02× | 1.49× | 1.49× | **1.73×** | 0.49 → 0.84 |
| median     | program | 0.97× | 1.00× | 1.27× | 1.28× | **1.41×** | 0.58 → 0.82 |
| towers     | program | 0.99× | 1.00× | 1.02× | 1.02× | **1.14×** | 0.72 → 0.82 |
| qsort      | program | 1.00× | 1.00× | 1.10× | 1.10× | 1.11× | 1.02 → 1.13 |
| multiply   | program | 0.99× | 1.00× | 1.04× | 1.04× | 1.09× | 1.61 → 1.76 |
| stream triad, 96 KiB (L2'ye sığıyor) | kernel | 3.05× | 1.62× | 4.05× | 4.28× | **4.29×** | |
| stream triad, 3 MiB   | kernel | 0.96× | 1.66× | 4.24× | 4.36× | **4.36×** | |
| ardışık toplam, 2 MiB | kernel | 0.95× | 1.98× | 7.38× | 7.69× | **7.69×** | |
| pointer chase, 128 KiB | kernel | 6.62× | 1.00× | 1.00× | 6.62× | **6.62×** | |
| pointer chase, 2 MiB   | kernel | 0.95× | 1.00× | 1.00× | 0.95× | 0.95× | |
| rastgele güncelleme (GUPS), 2 MiB | kernel | 1.00× | 1.34× | 1.73× | 1.82× | **1.82×** | |

* **D$ prefetcher'ı**, diziler üzerinde gezinen her şey için tek başına en
  büyük kazanç; **non-blocking load'lar** bağımsız rastgele miss'lerde (GUPS)
  ve prefetcher yetişemediğinde önemli; **L2** çalışma kümesi 256 KiB'a
  sığdığında kazandırıyor, ona sığmayan saf DRAM gecikmesi zincirlerinde
  (2 MiB pointer chase) ise ~%5 maliyet getiriyor (tag araması).
* **Non-blocking I$**, komut miss'lerinin koşunun görünür bir payını
  oluşturduğu yerlerde önemli: soğuk kod miss'lerinin baskın olduğu kısa
  programlar (vvadd, median, towers) ve Linux.
* **Linux** (2W).  Boot sabit süreli beklemeler içeriyor (timer'lar,
  `/init`'teki 0.2 s'lik sleep), bu yüzden toplam çevrim sayısı bir
  performans ölçüsü değil; koşular bunun yerine UART kilometre taşları
  arasında ölçülüyor (`+uart-ts`):

  | Konfigürasyon | Kernel boot (`Linux version` → `Run /init`) | 5000 × `getppid()` |
  |---|---|---|
  | orijinal bellek sistemi, her CSR yazımında flush | 52.06 M çevrim | 1.435 M |
  | L2 + non-blocking D$ + D-prefetch, blocking I$ (`+no-inb`) | 28.01 M | 1.174 M |
  | + non-blocking I$, I-prefetch yok (`+no-ipf`) | 27.89 M | 1.171 M |
  | + next-line I-prefetch | 27.46 M | 1.171 M |
  | (ardından: seçici CSR flush'ı, SRAM D$, erken load wakeup) | 27.24 M | 1.125 M |
  | tüm diziler SRAM'de (**güncel varsayılan**) | **27.35 M** | **1.126 M** |
  | her CSR yazımında flush (`+csr-flush-all`, flop diziler) | 27.71 M | 1.419 M |

  Kernel boot, orijinal bellek sistemine göre **1.90× daha hızlı**.
  Non-blocking I$ + next-line prefetch %2.0 kazandırıyor; bunun çoğu
  prefetcher'dan, geri kalanı ise yanlış yoldaki bir fill hâlâ sürerken
  doğru yolun miss'ini başlatabilmekten geliyor.
* Bir **fetch-directed I-prefetcher** (BTB'nin tahmin ettiği yolu fetch'in
  512 B'a kadar önünden izleyen bir run-ahead işaretçisi) denendi: Linux I$
  miss'lerini dörtte bir azalttı ama kernel boot süresini yalnızca %0.4
  kısalttı, buna karşın DRAM okumalarını %5 artırdı (kalan fetch stall'ları
  çoğunlukla backend stall'larıyla örtüşüyor ya da yanlış yollarda oluyor).
  İkinci bir BTB ve ITLB okuma portu gerektirdiği için BTB SRAM'e taşınınca
  kaldırıldı.
* `scripts/memsweep.sh` bu tabloları yeniden üretir; her koşu I$/D$/L2/
  DRAM/prefetch istatistiklerini basar.

## Çevrimler nereye gidiyor (top-down commit-slot muhasebesi)
Simülatör her çevrimde `COMMIT_W` commit slot'unu ya retire olan bir komuta
ya da retire olmayan en eski slot'un takılma nedenine (flush sonrası yanlış
spekülasyon, frontend, bellek, yürütme gecikmesi, serileştirici işlem, ...)
yazar.  Boşta geçen çevrimler (bir kesme bekleyen WFI) ayrıca raporlanır.
2W, varsayılan konfigürasyon, commit slot'larının yüzdesi:

| İş yükü | Retire | Yanlış spek. | Frontend | Bellek: D$ miss | Bellek: load-to-use | Core: ALU/dallanma gecikmesi | Core: diğer |
|---|---|---|---|---|---|---|---|
| CoreMark  | 78.7 | 0.9  | 0.1 | 0.2  | 9.9  | 7.6  | 2.5 (çevrim başına 1 dallanma kuralı 1.5) |
| Dhrystone | 82.7 | 0.7  | 0.3 | 0.5  | 12.0 | 1.8  | 2.0 (div 1.6) |
| memcpy    | 74.9 | 0.6  | 0.2 | 0.7  | 22.6 | 0.2  | 0.8 (div 0.8) |
| qsort     | 59.6 | 15.0 | 0.1 | 0.6  | 8.6  | 13.6 | 2.5 (sıralı memQ 1.8) |
| median    | 42.3 | 15.5 | 2.5 | 4.0  | 13.1 | 13.8 | 8.8 (div 6.7) |
| spmv      | 45.5 | 4.6  | 0.4 | 25.7 | 4.9  | 3.1  | 15.5 (FPU 13.4) |
| Linux boot (meşgul çevrimler) | 57.1 | 2.2 | 1.2 | 6.5 | 21.7 | 5.4 | 5.9 (div 3.0) |

(Sıralı memQ, DTLB ve serileştirici işlemler gibi daha küçük kategoriler
simülatör tarafından basılıyor ama burada gösterilmiyor.)  Bunun sonucunda
yapılanlar:

* **CSR yazımları artık gerekmedikçe pipeline'ı flush etmiyor.**  İlk Linux
  dökümü tüm slot'ların %7.3'ünü dallanma dışı flush'lardan sonraki yeniden
  dolumlara yazıyordu ve dispatch edilen uop'ların %20'si çöpe gidiyordu:
  her CSR yazımı flush yapıyordu ve Linux sürekli olarak `sstatus.SIE`'ye
  (kesme izni, her spinlock'un etrafında) ve `sscratch`'e (her trap'te)
  yazıyor.  Artık yalnızca `satp`, `frm`/`fcsr` ve daha genç komutların
  bağlı olduğu bir biti (SUM, MXR, MPRV, MPP, FS, TVM, TW, TSR, ...)
  değiştiren `mstatus`/`sstatus` yazımları flush yapıyor; diğer flush'lardan
  kaynaklanan yeniden dolumlar %1.5'e, bir syscall gidiş-dönüşü 284'ten 234
  çevrime düştü (`+csr-flush-all` eski davranışı geri getirir).
* **WFI bir kesme bekliyor** (`mip & mie`'de bekleyen bir kesme ya da 64 K
  çevrimlik zaman aşımı); NOP gibi retire olmuyor, böylece Linux'un idle
  döngüsü artık dönüp durmuyor ve çevrimleri boşta (idle) olarak
  raporlanıyor.
* **Load'lar tüketicilerini erken uyandırıyor.**  Load-to-use en büyük
  kalemdi (bağımlı işlem load'dan 4 çevrim sonra issue ediliyordu).  D$
  okuması artık operand okuma aşamasında sanal indeksle başlıyor ve verisi
  A aşamasında hazır olan bir load tüketicilerini orada uyandırıyor; M
  aşamasındaki writeback garanti olduğundan bağımlı işlem load'dan 3 çevrim
  sonra issue ediliyor ve hiçbir şey replay edilmiyor.  CoreMark 1.457 →
  1.573 IPC (`+no-ldwake` bunu kapatır); load-to-use hâlâ retire dışındaki
  en büyük kalem.

## B eklentisinin getirdiği hızlanma (2W, aynı kaynaklar, `-march=rv64gc` → `rv64gc_zba_zbb_zbs`)
| Benchmark | Komut | Çevrim | Hızlanma |
|---|---|---|---|
| CoreMark | 1 258 171 → 1 138 326 | 861 250 → 801 293 | **1.075** |
| rsort    | 365 780 → 316 602 | 363 214 → 343 298 | 1.058 |
| spmv     | 73 626 → 63 170 | 84 306 → 79 853 | 1.056 |
| median   | 11 544 → 11 520 | 13 500 → 13 281 | 1.016 |
| dhrystone, memcpy, multiply, qsort, towers | ≤ %0.4 daha az | – | 1.000–1.002 |
| vvadd    | 7 377 → 7 359 | 8 105 → 8 219 | 0.986 (kod yerleşimi) |

## Referansa göre dallanma tahmini doğruluğu
Aynı dallanma izleri (trace) üzerinde koşullu dallanma doğruluğu.
*Referans*, André Seznec'in CBP-2016 64 KB TAGE-SC-L'sidir (CBP-2025 ile
dağıtıldığı haliyle), anında güncelleme (immediate update) ile koşuldu.
*RTL ideal*, aynı anında güncelleme ayarında `kz_tage_sc_l.sv`'dir
(`make bp`), *Pipeline* ise tam 2W çekirdektir.

| İş yükü | Referans | RTL ideal | Pipeline (2W) |
|---|---|---|---|
| CoreMark (189K dallanma) | 99.063 % | **99.107 %** | 99.110 % |
| Dhrystone | 99.865 % | 99.865 % | 99.856 % |
| median    | 89.015 % | 89.205 % | 88.88 % |
| spmv      | 85.091 % | 85.394 % | 85.49 % |
| qsort (rastgele veri) | 84.126 % | 84.079 % | 84.04 % |
| Linux boot (4.1M dallanma) | – | – | 99.28 % |

Return'ler (RAS, 16 giriş) ve diğer dolaylı atlamalar (ITTAGE, yedeği BTB),
2W pipeline:

| İş yükü | Return | Return doğruluğu | Diğer dolaylı | Doğruluk |
|---|---|---|---|---|
| CoreMark | 4 540 | %99.98 | 18 920 | %99.35 |
| Dhrystone | 5 163 | %99.98 | 5 172 | %98.47 |
| Linux boot | 525 595 | %98.01 | 297 282 | %97.47 |

Linux boot'unda return'ler daha zor; büyük olasılıkla trap'ler ve bağlam
değişimleri RAS'ın dayandığı call / return eşleşmesini bozuyor (ayrıca
ölçülmedi); benchmark'lar yalnızca birer return kaçırıyor.
