# Kuzgun doğrulaması

Çekirdeğin nasıl denetlendiği, her yöntemin ne bulduğu ve henüz neyin
kapsanmadığı.  Komutlar README'de (*Verification*); bu dosya gerekçeleri ve
coverage boşluklarını kayda geçirir.

## Yöntemler

| Yöntem | Araç | Denetlenen |
|---|---|---|
| Yönlendirilmiş ISA testleri | riscv-tests (323, `scripts/build_isa_tests.sh`) | komut başına davranış, trap'ler, CSR'lar, Sv39 |
| Mimari uyumluluk | riscv-arch-test 3.10.0 (221, `scripts/build_arch_tests.py`) | ISA köşe değerleri; imza çekirdek üzerinden geri okunur |
| Rastgele programlar | riscv-dv pygen (`scripts/riscv_dv.py`) | rastgele M-mode komut karışımları, geçersiz komutlar, FP, AMO |
| Çevrimdışı co-simulation | `scripts/cosim_all.sh` + `cosim_diff.py` | çalıştırma sonrasında commit log'unun Spike ile karşılaştırılması |
| Lock-step co-simulation | `+cosim` (`tb/cosim_spike.cc`) | her commit, trap ve store anında Spike ile karşılaştırılır; interrupt'ları ve cihazları ele aldığı için Linux da denetlenir |
| Zamanlama stresi | `+mem-lat/+mem-ii/+mem-jitter/+mem-stall`, chicken bit'ler (`scripts/stress.sh`) | aynı programlar birçok bellek sistemi altında; mimari düzeyde her fark bir hatadır |
| Reset / başlangıç durumu | `make xrand` (X'ler her seed için rastgele) | yazılmadan önce okunan diziler ya da flop'lar |
| Coverage | `make cov` + `scripts/coverage.sh` | hiç çalıştırılmamış RTL satırları / toggle'lar |
| Sistem | OpenSBI + Linux boot (lock-step'te de, stres altında da) | her şey bir arada |
| Fuzzing | `scripts/fuzz.sh` + `fuzz_gen.py`, lock-step'te | Sv39 ve sık timer interrupt'ları ile M/S/U'da uzun rastgele programlar; aliasing yapan bellek işlemleri, AMO, LR/SC, FP, trap'ler; rastgele bellek sistemleri altında |
| Assertion'lar | `KZ_ASSERT` (varsayılan derleme, simülasyon süresinin ~%11'i) | iç değişmezler: free list / RAT, MSHR tekilliği, kuyruk sınırları, kilitli işlem sıralaması |
| Formal | SymbiYosys + z3 / abc (`formal/iq/iq.sby`) | issue queue: hiçbir girdi iki port'tan issue edilmez, issue edilen girdiler geçerli / hazır / izinli, girdiler korunur, en eski önce seçilir; N=4, 2 port için sınırsız olarak (k-induction) ispatlandı; bir mutasyon (select maskesi kaldırılmış) 2. adımda başarısız olur. Gerçek boyutlar (N=16 / 32) kapanmıyor: model her girdi için uop'un tamamını tutuyor (~90 k flop); z3 ve abc pdr'ın süresi doldu (select mantığı her N için aynı döngülerdir) |

Lock-step co-simulation, MMIO load'ları ile sayaç, `mip`/`sip`, PMP
register'ları ve `marchid`/`mimpid` okumalarında Kuzgun'un değerini alır;
interrupt'lar Spike'a yalnızca Kuzgun onları aldığında verilir.  Yasal
gerçekleme farkları: `misa` salt okunur (Spike'ın yazmaları geri alınır),
`PMP_N = 0`'da Spike açık bir PMP girdisi tutar ve PMP register'ları Kuzgun'un
değerini alır (PMP'li preset'lerde Spike'ın da aynı sayıda girdisi vardır ve
karşılaştırılır), debug trigger'ları yok (erişimler iki
tarafta da trap'e düşer), `medeleg[0]`.

## Bulunan hatalar

| Hata | Bulan | Düzeltme |
|---|---|---|
| ITTAGE başlangıç taraması reset altında hiç çalışmıyordu (silikonda tablolar başlatılmamış kalır) | `make xrand`: CoreMark çevrim sayısı X seed'ine bağlıydı | 3ede9b2 |
| ROB başındaki AMO / IO işlemi, tamamlanma ile commit arasında interrupt ile kesilebiliyordu: iki kez çalıştırılıyordu | `+mem-lat=300 +mem-ii=16 +bp-1rd` altında lock-step Linux boot'u | eb92c3d, test `sw/directed/amo_irq.S` |
| 22 `-v-` ISA testi Spike'ta da Kuzgun'da da başarısızdı (lld, kernel `.sbss`'ini test veri sayfasına yerleştirmişti) ve o noktadan sonrasını denetlemiyordu; 21 rv64mi/si testi hiç derlenmemişti (LLVM weak/global) | co-sim çıktısını okumak (`spike-fail`) | de956c1 |

Lock-step sonuçları (2W): ISA 320 (+3 tasarım gereği başarısız), arch-test
221, bench 10, riscv-dv 200, directed 3, 2000 fuzz programı (iki üreteç
düzeltmesinden sonra), varsayılan ve dört stresli bellek sistemiyle Linux
boot'u.  1W ve 4W: ISA, arch-test, bench ve AMO testi.  Lock-step modeli
ayağa kaldırılırken bulunan ve orada ele alınan yasal farklar: trap / xRET
sonrası SC (Kuzgun rezervasyonu düşürür), eşlenmemiş bellekten PTE okumaları
(access fault), fence.i olmadan kendini değiştiren kod (iki davranış da
yasal; üreteçler bundan kaçınır).

## Coverage boşlukları (ISA + arch-test + bench + membench üzerinde satır coverage'ı)

Hiçbir testin ulaşmadığı yollar (2W, 2026-11-15'te ölçüldü):

* interrupt'lar: machine / supervisor yazılım (MSIP, SSIP) ve harici
  interrupt'lar, öncelik sıraları (`kz_csr`)
* `mstatus.TW` set iken S/U modunda WFI (geçersiz komut) (`kz_core`)
* page-table walk: DRAM dışında PTE adresi (access fault), hizasız
  superpage / ayrılmış bitler (page fault) (`kz_ptw`); TLB'de 1 GiB sayfalar
  (`kz_tlb`)
* komut page fault'ları: U'nun S sayfasından fetch yapması ve tersi,
  geçersiz sanal adres (`kz_frontend`)
* `mstatus.MXR` ile load izni (`kz_lsu`)
* dirty satırların L2 victim writeback'i (`kz_l2`); Linux boot'u writeback
  yapıyor ama coverage çalıştırmasında yer almıyor

pygen (riscv-dv'nin Python üreteci) S/U-mode, page-table ya da interrupt
programları üretemiyor (takılıp kalıyorlar), bu yüzden bunlar için
yönlendirilmiş testler gerekiyor.  Bunlar için yazılan yönlendirilmiş testler
(`sw/directed`, `+cosim` altında çalıştırılır):

* `vm_faults.S`: 1 GiB sayfa, hizasız superpage, bellek dışında PTE, MXR'lı
  ve MXR'sız yalnızca-execute sayfa, ayrılmış PTE bitleri, S'nin U
  sayfasından ve U'nun S sayfasından fetch yapması; Spike ile birebir aynı 18
  trap
* `irq_wfi.S`: MSIP, MSIP + MTIP önceliği, S'ye delege edilen SSIP, S'de TW
  ile WFI ve U'da WFI; Spike ile birebir aynı 16 trap (11 interrupt)
* `amo_irq.S`: her mtime tick'inde gelen timer interrupt'ı altında AMO'lar
  (yukarıdaki hata)

Gözlem (hata değil): M modu `msip`'i CLINT üzerinden temizleyip `mret`
çalıştırdıktan sonra, store CLINT'e ulaşana kadar (posted IO store) aynı MSIP
birkaç kez daha alınır; spesifikasyon buna izin verir.

## Sürekli entegrasyon (CI)

GitHub Actions aynı script'leri koşar (`scripts/ci/`); her iş yerelde de
`scripts/ci/run.sh <iş>` ile çalışır.

* **Her push / pull request** (`.github/workflows/ci.yml`, ~1 saat): 2W
  modeli, lock-step ISA (TESTFAIL'e izin verilmez;
  `ma_data` p/v N/A),
  directed testler, bench ve 30 fuzz seed'i.
* **Her gece** (`.github/workflows/nightly.yml`, Türkiye saatiyle 00:00):
  her biri en fazla 6 saatlik ~30 iş; seed'ler tarihten türetilir, yani her
  gece yeni programlar denenir:
  * 1W, 2W ve 4W'da lock-step ISA + arch-test + bench + directed; 2W'da
    membench
  * 5'er saatlik 6 fuzz ve 3 bellek-sistemi stres parçası, 1 X-randomize
    stres parçası
  * konfigürasyon matrisi (`scripts/cfg/phase2.lst` + `phase3.lst`), iş
    başına bir konfigürasyon; varsayılan ISA testlerinin (rv64gc + Zba/Zbb/Zbs
    için derlenmiş) yanında rv64imac için derlenmiş hallerini de koşar
    (`build/isa_imac`, yalnızca fiziksel bellek testleri), böylece F / D / B'siz
    konfigürasyonlar çalıştırabildikleri kod üzerinde denenir
  * kaynaktan derlenen Linux (Linux 6.6 + OpenSBI 1.5.1, önbellekli), boot,
    kullanıcı alanı testleri ve busybox self-test'i
    (`sw/linux/bb_selftest.sh`), hepsi lock-step
* **Hatalar** `nightly` etiketli bir issue açar (açık olan varsa ona yorum
  ekler): başarısız kontroller, seed'ler ve tekrar üretme yolu; loglar ve
  başarısız programlar run'ın artifact'larında 14 gün kalır.

Sabitlenmiş kaynaklar: `scripts/ci/fetch_sources.sh` (riscv-tests,
riscv-arch-test 3.10.0, CoreMark, Linux, OpenSBI), `scripts/setup_tools.sh`
(Verilator, Spike).  CI, C++ modelini `-march=native` yerine
`HOST_MARCH=x86-64-v2` ile derler.

## Komutlar
```sh
scripts/stress.sh build/obj_2W/Vkz_soc 300 1          # random config stress -> build/stress/
make xrand && XRAND=1 scripts/stress.sh build/xr_2W/Vkz_soc 300 1
python3 scripts/build_arch_tests.py <riscv-arch-test 3.x> build/arch
tools/install/venv/bin/python3 scripts/riscv_dv.py <riscv-dv> build/dv 100 1   # needs pyvsc
make cov && scripts/coverage.sh build/cov_2W/Vkz_soc build/cov build/isa build/arch/elf
scripts/lockstep_all.sh build/obj_2W/Vkz_soc build/isa  # lock-step co-sim per test
scripts/fuzz.sh build/obj_2W/Vkz_soc 100 1             # lock-step fuzzing -> build/fuzz/
scripts/build_utest.sh build/utest   # Linux user-space tests as an initrd
build/obj_2W/Vkz_soc +elf=<fw_payload.elf> +dtb=build/utest/utest.dtb +load=build/utest/utest.cpio@0x8f000000 +cosim
(cd formal/iq && PATH=$PWD/../../tools/install/bin:$PWD/../../tools/install/venv/bin:$PATH sby -f iq.sby prove)
build/obj_2W/Vkz_soc +elf=<fw_payload.elf> +dtb=sw/linux/kuzgun.dtb +max-cycles=200000000 +cosim
```
