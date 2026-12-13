# Çok çekirdek

Kuzgun, belleği **tutarlı önbellekler** üzerinden paylaşan birden çok
çekirdekli (hart) bir SoC olarak derlenebilir: her çekirdeğin kendi L1 I$ ve
D$'ı vardır, L1 veri önbellekleri MESI protokolünü izler, paylaşımlı ve
kapsayıcı bir L2 kesin bir dizinle onları tutarlı tutar.  İki hart
simülasyonda SMP Linux açar.

```sh
make sim CFG=2W DEFS="-DKZ_NUM_HARTS=2"     # ya da 4; NUM_HARTS = 1 tek çekirdekli SoC'dir
```

`NUM_HARTS = 1`'de hiçbir şey değişmez: tutarlılık mantığı yalnızca
`NUM_HARTS > 1` için üretilir ve tek çekirdekli SoC cycle cycle aynı kalır.

## SoC

| Parça | Birden çok hart'la |
|---|---|
| Çekirdekler | `NUM_HARTS` adet `kz_core`; `mhartid` = çekirdek numarası |
| L1 → L2 | her D$ beş kanalla (A–E) tutarlı L2'ye (`kz_l2c`); her I$ küçük bir adaptörle `Get` okuması yapar |
| CLINT | hart başına: `msip` 0x0 + 4h'de, `mtimecmp` 0x4000 + 8h'de, tek paylaşımlı `mtime` |
| IO | aynı anda tek erişim, hart'lar round-robin sırayla |
| Açılış | bütün hart'lar boot ROM'da başlar; tek imaj (OpenSBI, Linux) ya da hart başına bir imaj (`+elf-hart=`) |

## Tutarlılık protokolü

Protokol `plans/tr/coherence_spec.md`'de (yerel) yazılı; RTL yazılmadan önce
soyut bir modelde kanıtlandı ([formal model](#dogrulama)).

- **Durumlar**: L1 D$'ta MESI (`valid` + `perm_t` (E/M) + `dirty` (M)).
  İzinler TileLink adlarıyla: N (yok), B (branch, paylaşımlı), T (trunk,
  özel).
- **Kanallar** (TileLink-C tarzı, valid / ready, `kz_pkg` `coh_*_t`):

  | Kanal | Yön | Mesajlar |
  |---|---|---|
  | A | L1 → L2 | `AcquireBlock` NtoB (okuma), NtoT (yazma), `AcquirePerm` BtoT (yükseltme), `Get` (I$) |
  | B | L2 → L1 | `Probe` toB (düşürme), toN (geçersiz kılma) |
  | C | L1 → L2 | `ProbeAck` / `ProbeAckData`, `Release` / `ReleaseData` |
  | D | L2 → L1 | `Grant` / `GrantData`, `AccessAckData`, `ReleaseAck` |
  | E | L1 → L2 | `GrantAck` |

- **Öncelik** E > D > C > B > A: bir kanal yalnızca daha öncelikli kanalları
  bekleyebilir; takılan bir istek probe cevabını hiç engellemez (deadlock yok).
- L2'de **satır başına tek işlem**; işlem `GrantAck` ile biter, böylece aynı
  satır için bir probe ile bir grant yolda çaprazlaşmaz.

### L2 (`kz_l2c`)

Satır başına kesin bir dizini (`sharers` bit vektörü, `owner`) olan kapsayıcı
bir LLC.  Sekiz işlem slotu farklı satırlarda aynı anda çalışır:

1. lookup; miss'te bir kurban way (başka bir slotun ayırdığı asla değil)
2. L1 kopyaları olan kurban: hepsine `Probe toN` (geri geçersiz kılma),
   kirliyse geri yazma
3. DRAM okuması (id = slot, birden çok bekleyebilir)
4. isteğin gerektirdiği probe'lar: okuma → sahibe `toB`; yazma / yükseltme →
   diğer bütün kopyalara `toN`
5. `Grant` / `GrantData` (kopyası hâlâ geçerli olan yükseltme veri almaz) ya
   da I$ `Get`'i için `AccessAckData`
6. `GrantAck` (sink = slot) slotu boşaltır

### D$ (`kz_dcache`, tutarlı mod)

- load'lar S/E/M'de hit; store'lar yalnızca T'li satırlara yazar; way cache
  (store'lar onun üzerinden yazar) yalnızca T'li satırları öğrenir ve bir
  probe'un aldığı satırı unutur
- S satıra store bir **BtoT** MSHR'ı açar (kopya kalır; üzerine gelen bir
  probe toN yükseltmeyi "kaybolmuş" işaretler, grant o zaman veriyle gelir)
- eviction'lar `Release` (temiz) ya da `ReleaseData` (kirli) gönderir; satır
  `ReleaseAck`'e kadar yeni MSHR alamaz
- bir **probe birimi** B'ye cevap verir: satır getiriliyor ya da bırakılıyorsa
  kopya yok, değilse tag kontrolü ve kirli satır için bütün satırın okunması;
  o çalışırken store'lar ve install'lar bekler
- store için alınan bir satır 16 cycle ya da store yazana kadar tutulur ve
  way cache'te store'un tag kontrolü önce gelir: yoksa bir store ile satırını
  yoklayan bir hart livelock'a girer
- `fence.i` D$ geri yazması gerektirmez: I$ `Get`'i sahibi probe eder

### Atomikler

LR / SC / AMO önce satırlarını bir **sahiplik isteğiyle** (byte'sız bir store)
T yapar.  AMO ve SC ardından satırı yazmalarına kadar D$'ta **kilitler**: o
satıra gelen probe'lar bekler ve satır kurban olmaz, böylece okuma ile yazma
arasına hiçbir şey giremez.  LR'ın kilidi **sürelidir** (64 cycle), böylece kısa
bir LR/SC döngüsünün SC'si başarılı olur (ilerleme garantisi); o satır için
bekleyen bir probe varken yeni kilit verilmez (bir LR spin döngüsü satırı
tutamaz).  T'yi kaybeden ya da çıkarılan bir satır LR rezervasyonunu siler.

## Doğrulama

| Seviye | Ne |
|---|---|
| Formal | `formal/coherence`: MESI + dizin + kanallar; SWMR, veri değeri, kapsayıcılık, sınırlı tamamlanma, I$ `Get`, LR/SC 2 ve 3 çekirdek için kanıtlı (PDR); iki satırlı model sınırlı (derinlik 40) |
| L2 unit | `tb/coh/tb_l2c.sv`: küçük bir L2'de çakışan satırlarda rastgele trafik üreten sahte L1'ler; 2 / 3 / 4 hart; L2 mutantları yakalanıyor |
| Directed | `sw/mh`: özel bellek + IPI halkası + zamanlayıcılar (`mh_basic`), paylaşımlı sayaç / false sharing / çapraz okuma (`mh_share`), hart'lar arası kod değişikliği (`mh_smc`), atomikler (`mh_amo`) |
| Rastgele | `sw/mh/stress.c` (okuma-okuma tutarlılığı, son değerler), `scripts/fuzz_mh.sh` (her hart'ta aynı anda bir rastgele program) |
| Lock-step | çekirdek başına bir Spike hart'ı, paylaşımlı bellek modeli üstünde; paylaşımlı veriden load'lar store'ların gerçekleşme sırasıyla tutulan bir bellek gölgesine göre kontrol edilir; bir AMO'nun eski değeri, kendi store'undan hemen önce bellekte duran değer olmalıdır (atomiklik) |
| Linux | iki hart'ta SMP Linux 6.6 + OpenSBI 1.5.1, bütün boot lock-step'te (8.6 M + 43.6 M commit, 8.8 M store) |

Bunların hepsi gece CI'ında koşar (`mh 2/4`, `fuzz-mh`, `linux-smp-boot`).

## Sonuçlar

Hart başına bir program kopyasıyla (paylaşımlı veri yok) hart başına IPC:

| | 1 hart | 2 hart | 4 hart |
|---|---|---|---|
| CoreMark | 1.573 | 1.568 | 1.566 |
| STREAM (3 × 256 KiB) | 0.862 | 0.723 | 0.405 |

CoreMark L1'lere sığar ve doğrusal ölçeklenir; STREAM L2 / DRAM yolunu (4
cycle'da 64 B) paylaşır ve dört hart'ta onu doyurur.

Paylaşımlı veri (`sw/mh/share.c`, tutarlı build'de hart başına bir kopya; en
yavaş hart, her hart'ın işlem başına cycle'ı):

| | 1 hart | 2 hart | 4 hart |
|---|---|---|---|
| tek word üzerinde `amoadd.d` | 4.0 | 30.0 | 60.0 |
| spinlock (amoswap, test-and-test-and-set) + paylaşımlı sayaç | 25.0 | 67.0 | 154.1 |
| false sharing: kendi dword'ü, bütün hart'lar tek satırda | 5.0 | 7.4 | 14.9 |
| aynısı, hart başına bir satır | 5.0 | 5.0 | 5.0 |
| salt okunan paylaşımlı dizi toplamı (eleman başına) | 2.01 | 3.02 | 2.05 |
| ping-pong hart 0 ↔ hart 1 (bir tur) | – | 89.0 | 75.4 |

Bir satır bir L1'den diğerine yaklaşık 45 cycle'da geçer (Acquire, L2
lookup, probe, ProbeAckData, Grant); bir ping-pong turu bu geçişlerden iki
tane artı satırı okuyup şimdi yazan hart'ın yükseltmesidir (BtoT).  Bu
sayılardan iki D$ düzeltmesi çıktı: bir AMO'nun sahiplik isteği ve o store
için yeni alınmış bir satıra yapılan store artık hart'ın kendi load
okumalarından önce gider (bir AMO, işini yapabilmeden önce satırını yaklaşık
üç kez kaybediyordu: iki hart'ta 197.7 → 30.0 cycle, dörtte 395.5 → 60.0;
ping-pong 96.7 → 89.0).  Migratory sharing (bir satır hart'lar arasında
sırayla okunup yazılıyorsa Get'e T ile cevap vermek) denendi ve bırakıldı:
spinlock %7 iyileşti, ama bir bayrağı yoklayan hart'lar satırı yazmadan
birbirinden aldı ve ping-pong %24 yavaşladı.

SMP Linux altında paralel süreçler (`sw/linux/par.c`,
`scripts/build_utest.sh` derler: P süreç aynı CPU yoğun işi koşar, her biri
özel veri üzerinde 1.6 M cycle; duvar saati `CLOCK_MONOTONIC`'ten, verim tek
sürece göre):

| kernel | P = 1 | P = 2 | P = 4 |
|---|---|---|---|
| 1 hart | 16.0 ms (1.00×) | 30.9 ms (1.03×) | 59.6 ms (1.07×) |
| 2 hart | 16.3 ms (1.00×) | 18.0 ms (1.82×) | 39.6 ms (1.64×) |
| 4 hart | 16.3 ms (1.00×) | 17.6 ms (1.85×) | 20.3 ms (3.20×) |

İdeal hızlanmanın kalanı fork / exit / wait'e, zamanlayıcının çocukları
yerleştirmesine ve zaman dilimlerine gider (iki hart'ta dört süreç eşit
bitmez).  Kernel boot'un kendisi seridir ve hart arttıkça yavaşlar (ikincil
CPU'ların açılması, kernel verisinde coherence miss'leri): kullanıcı alanı
tek hart'ta 31 M, ikide 44 M, dörtte 61 M cycle'da.

İki hart'ta SMP Linux: OpenSBI bir boot hart'ı seçer, Linux diğerini SBI HSM
ile başlatır (`smp: Brought up 1 node, 2 CPUs` 22 M cycle'da), kullanıcı alanı
44 M'de, kapanış 68 M cycle'da.  Bütün boot lock-step'te koşar: iki hart'ın her
commit'i Spike ile aynıdır (300 load / atomik diğer hart'ın sırasını gördü ve
paylaşımlı bellek kontrolünce kabul edildi).  busybox self-test'i ve kullanıcı
alanı testleri (`utest`) de iki CPU'da geçer (144 M cycle).

busybox self-test'i ve `utest` dört hart'ta da lock-step'te geçer (167 M
commit).  Sekiz hart (`NUM_HARTS=8`) directed testleri, coherence stresini
ve paylaşımlı veri çekirdeklerini lock-step'te koşar.

Dört hart'ta kernel bütün CPU'ları 39 M cycle'da açar (`smp: Brought up 1
node, 4 CPUs`), kullanıcı alanına 61 M'de varır ve 85 M cycle'da kapanır
(`sw/linux/kuzgun_smp4.dts`); bu da lock-step'te: dört hart'ın 72.7 M
commit'i ve 12.8 M store Spike ile aynı (440 load diğer bir hart'ın
sırasını gördü).

## Sınırlar

- L2 veri dizisi (256 KiB) ve tag'ler 1R1W SRAM (`kz_sram_dp`); valid
  bitleri ve küçük dizin durumu (dirty, paylaşanlar, sahip) flop; L2 tek
  bankalı
- PLIC'in hart başına bir M ve bir S bağlamı var (UART alma ve gönderme
  kesmeleri; UART'ı PLIC'te olan iki hart'lı SMP Linux lock-step'te boot
  eder, `sw/linux/kuzgun_smp2_plic.dts`), ama şimdilik tek cihaz var
- çok hart'lı derlemeler şimdilik yalnızca simülasyon için (ASIC top tek
  çekirdekli)
