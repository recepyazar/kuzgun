# Kuzgun pipeline'ı

Hangi blok hangi çevrimde çalışıyor.  RTL'den (`kz_frontend`, `kz_decode`,
`kz_core`, `kz_lsu`, `kz_dcache`, `kz_l2`) çıkarılmıştır; varsayılan
konfigürasyon 2W'dir, 1W/4W farkları sondadır.  Yapıların kendileri için
[ARCHITECTURE.md](ARCHITECTURE.md) sayfasına bakın.

## Blok diyagramı

![Kuzgun blok diyagramı](img/pipeline_block.svg)

Her sütun bir pipeline aşaması ve bir saat çevrimidir (çevrim numaraları
boş pipeline'daki bir ALU işlemi içindir).  Sütunlar arasındaki koyu
çubuklar pipeline register'larıdır: çevrimin sonunda ne saklandığı her
çubuğun üstünde yazılıdır.  Bloklar çalıştıkları çevrimin sütunundadır;
şeritler in-order frontend, out-of-order backend ve bellek hiyerarşisidir
(çok çevrimli, sabit sütunu yok).

- **Kırmızı kesikli:** fetch'i yönlendiren (redirect) üç yol:
  - `dec_redirect`: decode, BTB'nin yolu ile çelişiyor.  Kalın çizgi
    FPGA'daki (VU9P, 31 ns) kritik yoldur: fetch queue → decode →
    TAGE-SC-L kararı → sonraki fetch adresi → predictor dizisi adresi, tek
    çevrimde.
  - `bk_redirect`: dallanma X'te port 0 üzerinde çözümlendi.
  - `fe_redirect`: commit; trap / CSR / fence / xRET için.
- **Turuncu:** tek çevrim içinde kapanan, bu yüzden saati belirleyen
  döngüler: BTB hedefi → sonraki PC, wakeup → select ve writeback
  bus'larından register okuma aşamasına bypass.
- **Yeşil noktalı:** commit'ten çıkan güncellemeler:
  - port B üzerinden predictor eğitimi, U'da yazılır;
  - STQ'dan D$'a store boşaltma (drain).

Diyagram `docs/img_src/pipeline_svg.py` ile üretilir.

## Çevrim çizelgesi

En iyi durum, boş pipeline.  Her sütun bir çevrimdir; her girdi komutun o
çevrimde bulunduğu aşamadır.  `·` IQ'da beklenen bir çevrimi, `bkl` ise
yanlış tahmin (mispredict) flush'ına kadar decode'un bloke olduğunu gösterir.

```
instruction                            c0   c1   c2   c3   c4   c5   c6   c7   c8   c9   c10  c11  c12  c13  c14  c15  c16  c17  c18  c19  c20  c21
add x5,x1,x2   ALU op                  F0   F    D    N    I    R    X    C
sub x6,x5,x3   dependent ALU           F0   F    D    N    ·    I    R    X    C
ld  x7,0(x3)   load hit                F0   F    D    N    I    R    A    M    C
add x8,x7,x1   load consumer                F0   F    D    N    ·    ·    I    R    X    C
ld  x9,0(x4)   load miss -> L2 hit (~) F0   F    D    N    I    R    A    M    arb  P0   L2   L2   L2   L2   L2   L2   L2   L2   L2   fill WB   C
beq (wrong)    mispredicted branch     F0   F    D    N    I    R    X->  C/fl
target         correct path                                          F0   F    bkl  D    N    I    R    X    C
```

- **ALU → bağımlı ALU, 1 çevrim.**
  - ALU ve BRU hedef tag'lerini issue çevriminde yayınlar (broadcast).
  - Bağımlı işlem bir sonraki çevrimde issue edilir ve değeri R'de X
    aşamasının bypass'ından alır.
- **Load-to-use, 3 çevrim.**
  - D$ dizi okuması R'de sanal indeksle başlar.
  - A, tag karşılaştırmasını ve STQ byte forwarding'ini yapar; veri hazırsa
    tüketiciyi uyandırır (erken load wakeup).
  - M her zaman bir sonraki çevrimde writeback yapar, bu yüzden replay
    gerekmez.
- **Mispredict, X'ten doğru yolun X'ine yaklaşık 7 çevrim.**
  - Fetch X'te yönlendirilir (`bk_redirect`, `kz_core.sv:299`).
  - Decode, dallanma ROB'un başına ulaşana kadar bekler; ardından commit
    yalnızca backend'i flush eder (`kz_core.sv:608`), çünkü frontend zaten
    doğru yoldadır.
  - Flush'tan bir çevrim sonra spekülatif predictor geçmişi commit edilmiş
    kopyadan geri yüklenir (`flush_d`, `ready` düşük).  Checkpoint yoktur.
- **L2'de hit olan load miss, yaklaşık 13 ek çevrim (yaklaşık değer).**
  - A miss'i tespit eder; M bir MSHR ayırır ya da mevcut olanla birleştirir
    ve load'u LMQ'ya park eder.
  - L2, isteği kabul ettikten 10 çevrim sonra yanıt verir; satır fill
    bus'ında görünür ve LMQ dword'ü geri yazar.
  - Bu arada sonraki load'lar yürütülmeye devam eder.
  - Çizelgedeki arbiter ve fill bus çevrimleri simülasyonda çevrim çevrim
    doğrulanmamıştır.

## Aşamalar

| Aşama | Çevrim (ALU işlemi) | Kullanılan bloklar / diziler | Çevrim sonunda latch'lenenler |
|---|---|---|---|
| **F0** | c0 | Next-PC mux'ı (`fpc_d`: commit / X / decode redirect'i, BTB hedefi, sonraki blok) I$ tag, I$ veri bankı ve BTB SRAM adreslerini sürer; I$ valid flop'ları örneklenir | SRAM çıkış register'ları, `fpc` |
| **F** | c1 | ITLB (8 girdili CAM), I$ tag karşılaştırma + way seçimi (ya da fill buffer / fill bus), RVC ön çözümleme (predecode), BTB'den sonraki pc; I$ miss'inde bir MSHR (8) + next-line prefetch.  Dallanmalar için TAGE-SC-L / ITTAGE port A okuması burada başlar | Fetch queue girdileri (16), predictor kelimeleri |
| **D** | c2 | RVC açma + decode ×DEC_W; bir önceki çevrimde okunan kelimelerden TAGE-SC-L / ITTAGE / RAS kararı (`p_ok`); BTB yoluyla çelişirse `dec_redirect` + FQ flush'ı; spekülatif geçmiş ilerler | Decode register'ı (`dr_uop` ×DEC_W) |
| **N** | c3 | Rename (spekülatif RAT, freelist FIFO'su, busy tablosu), kaynak kontrolü (ROB / PRF / IQ / memQ alanı), dispatch; kabul edilen önek kombinasyonel olarak işlenir | ROB girdisi, Int/FP IQ ya da memQ girdisi, yeni RAT |
| **I** | c4 | IQ wakeup + en-eski-önce seçim (port 0: ALU/BRU/MUL/DIV, port 1+: ALU); memQ sırayla issue eder; ALU/BRU için erken tag yayını | R aşaması register'ı (`rv`/`ru`) |
| **R** | c5 | Birleşik PRF okuması + her WB bus'ından bypass; load'lar için D$ dizi okuması (VA [11:3], `dc_rq_r`) | X aşaması operandları |
| **X** | c6 | ALU (B dahil, 1 çevrim), BRU (çözümleme → `bk_redirect`, BTB güncellemesi), MUL 3 aşama (wakeup 2 çevrim erken), DIV / FPU değişken; sonuç WB bus'ında → PRF yazımı, ROB done | PRF, ROB done biti |
| **A** | load: c6 | AGU, hizalama, DTLB / PTW, izin kontrolü; D$ yanıtı + tag karşılaştırma; STQ byte forwarding; store'lar STQ'ya yazılır ve burada tamamlanır; veri hazırsa tüketici wakeup'ı | Birleştirilmiş dword (M register'ı) |
| **M** | load: c7 | Load writeback; R aşamasındaki okuma arbitrasyonu kaybettiyse yeniden okuma; miss → MSHR ayır / eşleştir ve LMQ'ya park et; ROB başında IO, LR/SC, AMO | PRF, LMQ girdisi |
| **L2 / DRAM** | miss: c8+ | Arbiter (I$ / D$) → L2 P0 (kabul, tag okuma) → P1 (karşılaştırma, MSHR, tag yazma, DRAM FIFO'su) → P2 (veri); hit kabulden itibaren +10, DRAM +`mem-lat` | D$ MSHR buffer'ı → fill bus → yerleştirme |
| **C** | c7 | ≤COMMIT_W retire, en fazla bir kontrol akışı işlemi; retirement RAT, freelist; başta CSR / fence / xRET / trap; mispredict → backend flush'ı; commit edilmiş store'lar STQ'dan D$'a boşaltılır | Retirement RAT, commit edilmiş predictor geçmişi |
| **U** | C+1 | TAGE / SC / ITTAGE güncellemesi: C'de port B üzerinden commit edilmiş geçmişle okuma, U'da yazma (arka arkaya gelen güncellemeler arasında forwarding); useful bitleri, use-alt, SC bias, loop predictor | Predictor dizileri |

## Konfigürasyonlar

Aşama sırası ve gecikmeler üç presette de aynıdır; yalnızca genişlikler ve
boyutlar değişir (`rtl/kz_pkg.sv`).

| Parametre | 1W | **2W** | 4W |
|---|---|---|---|
| FETCH_BYTES | 8 | **8** | 16 |
| DEC_W / COMMIT_W | 1 / 1 | **2 / 2** | 4 / 4 |
| INT_PORTS | 1 | **2** | 3 |
| NUM_PREG | 96 | **128** | 192 |
| ROB_SIZE | 32 | **64** | 128 |
| IQ_INT / IQ_FP | 8 / 8 | **16 / 12** | 32 / 16 |
| MEMQ / STQ | 8 / 8 | **16 / 16** | 32 / 32 |
| FQ_SIZE | 8 | **16** | 32 |
| CoreMark IPC | 0.94 | **1.57** | 2.01 |
