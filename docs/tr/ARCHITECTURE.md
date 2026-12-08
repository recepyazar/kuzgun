# Kuzgun mikromimarisi

Kuzgun, sentezlenebilir SystemVerilog ile yazılmış ve Spike'a karşı
doğrulanmış, superscalar out-of-order (sıra dışı yürütmeli) bir RV64GCB
çekirdeğidir (RV64IMAFDC + Zicsr + Zifencei + B = Zba/Zbb/Zbs, M/S/U
yetki seviyeleri, Sv39).  Genişlikler ve yapı boyutları parametredir
(`rtl/kz_pkg.sv`, 1W / 2W / 4W ön ayarları).  Her cache ve predictor dizisi,
genel bir sarmalayıcının (`rtl/kz_sram.sv`) arkasında duran senkron bir
SRAM'dir (bkz. *SRAM dizileri*).

## Yapılandırma
Her yapı, predictor ve ISA eklentisi derleme zamanında ayarlanabilen bir
parametredir; bkz. [Yapılandırma](configuration.md).


## Pipeline'a genel bakış

(Blok diyagramı ve çevrim çevrim aşama şeması: [PIPELINE.md](PIPELINE.md).)

```
 F  fetch      I$ / BTB SRAMs read with the next fetch pc; this cycle: ITLB,
               tag compare, RVC pre-decode of one aligned FETCH_BYTES block
               -> fetch queue; the BTB word picks the next fetch pc
 D  decode     RVC expansion, RV64GCB decode, TAGE-SC-L / ITTAGE / RAS
               (authoritative prediction from array words read one cycle
               earlier; redirects fetch on disagreement)
 N  rename     speculative RAT + retirement RAT, freelist FIFO, busy table
    dispatch   ROB, int IQ, FP IQ, in-order memory queue
 I  issue      oldest-first select; early tag broadcast for 1-cycle ops
 R  regread    unified PRF read + full bypass from all writeback buses
 X  execute    ALU (every int port), BRU (port 0), MUL (3 stages), DIV (iterative),
               LSU (A: AGU/DTLB/checks, M: D$ / forwarding / IO / AMO), FPU (fpnew)
 W  writeback  one bus per functional unit -> PRF, wakeup, ROB completion
 C  commit     up to COMMIT_W per cycle; CSR / fences / xRET / traps at head
```

### Yapılandırma ön ayarları

| Parametre      | 1W | 2W (varsayılan) | 4W  |
|----------------|----|--------------|-----|
| FETCH_BYTES    | 8  | 8            | 16  |
| DEC_W          | 1  | 2            | 4   |
| COMMIT_W       | 1  | 2            | 4   |
| INT_PORTS      | 1  | 2            | 3   |
| NUM_PREG       | 96 | 128          | 192 |
| ROB_SIZE       | 32 | 64           | 128 |
| IQ_INT / IQ_FP | 8 / 8 | 16 / 12   | 32 / 16 |
| MEMQ / STQ     | 8 / 8 | 16 / 16   | 32 / 32 |
| FQ_SIZE        | 8  | 16           | 32  |

Seçim `make sim CFG=1W|2W|4W` ile yapılır.

## Temel tasarım kararları

### Birleşik fiziksel register dosyası
Tamsayı ve FP mimari registerları tek bir 64 bitlik PRF'ye rename edilir
(`x0` fiziksel register 0'a sabit bağlıdır).  Tek bir tag uzayı olduğundan,
tek bir wakeup/bypass ağı tamsayı, bellek ve FP pipeline'larının hepsine
hizmet eder; karışık int/FP komutları (`fcvt`, `fmv`, `fcmp`, FP load/store)
da buna dahildir.

### Commit'te kurtarma, erken frontend yönlendirmesi
Dallanmalar port 0'da çözülür.  Yanlış tahmin edilmiş bir dallanma
frontend'i hemen yönlendirir (bu tür dallanmaların en eskisi kazanır);
decode, dallanma ROB başına ulaşana kadar stall eder.  Orada backend flush
edilir ve rename tablosu retirement RAT'tan geri yüklenir (freelist başı,
commit edilmiş başa geri sarılır).  Bu yaklaşım rename checkpoint'lerini
tamamen ortadan kaldırır; bedeli, doğru yoldaki genç komutların rename
edilebilmesi için dallanmanın retire olmasını beklemektir.

### Wakeup ve bypass
Tek çevrimlik işlemler (ALU/BRU) hedef tag'lerini issue çevriminde yayınlar;
böylece bağımlı işlem bir sonraki çevrimde issue edilir ve değeri R
aşamasında X aşaması veri yolundan alır.  Çarpıcı, sonucundan iki çevrim
önce yayın yapar.  Bir load, verisi LSU A aşamasında hazırsa tüketicilerini
oradan uyandırır (bkz. *Bellek*): M aşamasının sonraki çevrimde onu geri
yazacağı garanti olduğundan wakeup erkendir ama asla spekülatif değildir.
Iskalayan load'lar ve diğer değişken gecikmeli birimler (bölücü, FPU, CSR
okumaları) PRF'ye yazdıkları anda yayın yapar.  Bir replay mekanizması yoktur
ve gerekmez.

### Bellek
* Sıralı (in-order) bellek kuyruğu: load'lar adresi bilinmeyen eski
  store'ları asla geçmez, bu yüzden bellek sırası ihlali tespitine gerek
  yoktur.
* Bayt düzeyinde store-to-load forwarding yapan store kuyruğu (her bayt için
  en genç yazıcı, D$ verisiyle birleştirilir).
* IO (cache'lenmeyen) load'ları, LR/SC ve AMO'lar, tüm eski store'lar
  boşaltıldıktan sonra ROB başında spekülatif olmadan yürütülür; böyle bir
  işlem sürerken kesmeler bekletilir.
* Load pipeline'ı R -> A -> M: D$ dizi okuması R'de sanal indeksle başlar
  ([11:3] bitleri 4 KiB'lık sayfanın içindedir); A'da yanıt çevrilmiş
  adresle karşılaştırılır ve store kuyruğu forwarding'iyle birleştirilir;
  verisi hazır olan bir load A'da tüketicilerini uyandırır ve M'de geri
  yazar (load-to-use: tüketici, load'dan 3 çevrim sonra issue edilir).  R
  aşamasındaki okuması arbitrasyonu kaybeden bir load, diziyi A'da veya M'de
  yeniden okur.
* Bloklamayan (non-blocking) D$ (bkz. *Bellek hiyerarşisi*); paylaşılan Sv39
  page-table walker D$ üzerinden okur (kirli PTE yazmalarıyla tutarlıdır).
  A/D bitleri Svade'yi izler (A=0 olduğunda ya da store'da D=0 olduğunda
  page fault).
* `fence.i` D$'ı geri yazar ve I$'ı geçersiz kılar.

## Bellek hiyerarşisi

```
  I$ 16 KiB 4-way, 8 fills in flight          D$ 16 KiB 4-way, 16 MSHRs
     + next-line prefetcher \                          /    + stride prefetcher
                      \---- arbiter (round robin) ----/
                                     |
                     L2 256 KiB 8-way, 16 MSHRs, 10-cycle hit
                                     |
                DRAM model: +mem-lat (default 100) cycles, 64 B / +mem-ii (4) cycles
```

**Satır portu** (`line_req_t` / `line_rsp_t`): `gnt` yüksek olduğunda bir
istek kabul edilir; okumalar istek kimliğiyle etiketlenmiş tek bir yanıt
döndürür, yazmalar posted'dır (yanıt beklenmez).  Her seviye istekleri kabul
sırasıyla uygular; kirli bir kurban (victim) satırın writeback'ini aynı
satırın sonraki bir okumasının önünde tutan da budur.

**I$** (`kz_frontend.sv`): 16 KiB 4-way, sanal indeksli / fiziksel tag'li
(indeks sayfanın içindedir).  Tag SRAM'i ve veri bankları (satırın her
fetch bloğu için bir bank, dört way yan yana) *bir sonraki* fetch pc ile,
yani redirect / sonraki blok / BTB hedefi çoklayıcısının çıkışıyla okunur;
böylece `fpc`'deki bloğun kelimeleri, onu getiren çevrimin başında hazırdır
ve alınan (taken) bir dallanma hiç bubble'a mal olmaz.  ITLB'nin fiziksel
adresine karşı tag karşılaştırması, way seçimi ve RVC ön çözümü fetch
çevriminde yapılır.  Valid bitleri flop'tur ve okumayla birlikte örneklenir.
Fetch sıralıdır, bu yüzden eksik bir satır fetch'i her zaman durdurur; önemli
olan I$'ın arka planda ne yaptığıdır.  Aynı anda sekiz satır dolumu sürebilir:
yanlış yolda başlamış bir dolum devam eder ve satırını yerleştirir, ama artık
doğru yolun ıskasını bekletmez.  Gelen bir satır, vardığı çevrimde fetch'e
iletilir ve sonra fetch'in de okuduğu tek satırlık bir dolum tamponunda
bekler; tampon dizilere (tag + tüm banklar, bir çevrim) fetch'in zaten
durduğu bir çevrimde veya sonraki satır geldiğinde yazılır (bu durumda fetch
o çevrimin okumasını kaybedebilir: istatistiklerde *fetch cycles lost to fill
writes*: Dhrystone'da çevrimlerin %0.04'ü, Linux boot'unun meşgul
çevrimlerinin %0.5'i).  Etiketli (tagged) bir next-line prefetcher her talep
ıskasında sayfanın sonraki iki satırını, prefetch edilmiş bir satırdan ilk
fetch'te ise iki ilerideki satırı ister; varlık kontrolü tag'lerin ikinci
bir kopyasını okuduğundan dizi portunu asla fetch'ten almaz.  Prefetch'ler
talep ıskaları için bir dolum yuvasını boş bırakır.  `fence.i` diziyi
geçersiz kılar ve sürmekte olan dolumları yerleştirilmeyecek şekilde
işaretler.

(Daha önceki fetch-directed bir prefetcher, ikinci bir BTB ve ITLB okuma
portu gerektiriyordu ve Linux boot'unda yalnızca %0.4 kazanç sağlıyordu;
SRAM dönüşümüyle birlikte kaldırıldı.)

**D$** (`kz_dcache.sv`): 16 KiB 4-way, 64 B satırlar, write-back ve
write-allocate, tree-PLRU, VIPT açısından güvenli indeks.  Tek portlu
SRAM'ler: tag'ler (artı store tag kontrolleri ve prefetch varlık kontrolleri
için ikinci bir tag kopyası) ve satırın her dword'ü için bir tane olmak üzere
sekiz veri bankı, tüm way'ler yan yana.  Çevrim başına sabit öncelikle tek
bir dizi işlemi: satır yerleştirme, fence.i writeback okuması, page-walker
okuması, load yeniden okuması, çok uzun beklemiş bir store, R aşaması load
okuması, store yazması.  Bir store yazması, farklı bir bank kullanan
herhangi bir okumayla yan yana da gidebilir: way'i, isabetlerle doldurulan 2
girdili bir way cache'ten gelir, bu yüzden tag okumasına gerek duymaz.  Bir
ıska bir MSHR ayırır ya da satırı zaten getirmekte olan MSHR ile eşleşir
(ikincil ıska).  Satır MSHR tamponuna döner, dolum veri yolunda yayınlanır ve
çevrim başına bir satır olarak yerleştirilir; kurban yerleştirme anında
seçilir ve kirli bir kurban önce (bir ek çevrimle) yeni okumalara karşı
önceliği olan 2 girdili bir writeback tamponuna okunur.  Bir load, dolmuş bir
MSHR'de duran ya da o çevrimde dolum veri yolunda gelen bir satıra da isabet
eder.

**Bloklamayan load'lar** (`kz_lsu.sv`): ıskalayan sade, cache'lenebilir bir
load M aşamasından çıkar ve MSHR kimliği ile store-forwarding anlık
görüntüsüyle (snapshot) birlikte load miss kuyruğunda (LMQ, MEMQ/2 girdi)
park eder.  Arkasındaki load'lar yürütülmeye devam eder (hit-under-miss,
miss-under-miss).  Park etmiş bir load dword'ünü dolum veri yolundan alır,
üzerine snapshot'ı birleştirir (snapshot, STQ'da hâlâ bulunan tüm eski
store'ları tutar; zaten boşaltılmış eski store'lar satırın içindedir) ve M
aşamasına karşı önceliği olan bellek writeback portundan geri yazar.  Park
etmiş load'lar çeviri ve izin kontrollerini zaten geçmiştir, bu yüzden hata
(fault) üretemezler; bir pipeline flush'ı, MSHR'leri işini bitirirken onları
basitçe düşürür.  LR/SC/AMO ve IO erişimleri hâlâ ROB başında yürütülür ve
asla park etmez.

**Prefetcher** (`kz_dpf.sv`): A aşamasından çıkan her load/store adresiyle
eğitilen, 16 girdili, PC ile indekslenen bir stride tablosu.  Stride iki kez
doğrulandıktan sonra her erişim, erişimin `+pf-dist` adımdan (varsayılan 8;
satırdan küçük stride'larda bir adım bir satırdır, aksi halde stride'ın
kendisidir) daha az ilerisinde olduğu sürece akış başına bir prefetch
işaretçisini ilerletir.  Prefetch'ler 4 KiB'lık sayfanın içinde kalır, son
iki boş MSHR'yi asla kullanmaz ve satır mevcutsa ya da zaten getiriliyorsa
düşürülür.

**L2** (`kz_l2.sv`): birleşik, non-inclusive, write-back, tree-PLRU, istek
birleştirmeli 16 MSHR.  Çoğu L2'de olduğu gibi tek portlu tag ve veri
SRAM'lerine seri olarak erişilir: istekler ve DRAM'den dönen satırların
yerleştirilmesi sırayla P0 (kabul, tag okuma), P1 (karşılaştırma; isabet,
birleştirme, ıska ya da kurban kararı; tag yazma; MSHR ayırma; DRAM FIFO'suna
ekleme) ve P2'den (tek veri erişimi: bir isabeti ya da kurbanı okuma veya bir
satır yazma; kirli bir kurban bir okuma ve ardından bir yazma alır) geçer.
P1'deki bir tag yazması tag portunu aldığından o çevrimde hiçbir istek
giremez.  L1 writeback'leri tam satırdır, bu yüzden bir yazma ıskası veri
getirmeden ayırma yapar.  İsabetler kabulden 10 çevrim sonra döner (pipeline
bundan kısadır); ıskalar, writeback'leri de taşıyan sıralı bir istek FIFO'su
üzerinden kabulden 4 çevrim sonra DRAM'e ulaşır.  Writeback'lerin yuvası
P1'de ayrılır ve kurban okunduğunda doldurulur, böylece bir kurban her zaman
kendi satırının sonraki bir okumasından önce DRAM'e ulaşır.  Dolmuş bir MSHR,
yerleştirmesi P1'i geçer geçmez tamponundan yanıt verir.  Bir satır, okuma
ıskası beklerken bir L1 writeback'iyle ayrılmışsa dizideki daha yeni kopya
kazanır.

**Çalışma zamanı ayarları** (simülatör plusarg'ları, gerçek bir çekirdekteki
chicken bit'ler gibi): `+mem-lat=N`, `+mem-ii=N`, `+no-l2` (L1'ler doğrudan
DRAM ile konuşur), `+no-nb` (bloklayan load'lar), `+no-pf`, `+pf-dist=N`,
`+no-inb` (bloklayan I$: aynı anda tek dolum, I-prefetch yok), `+no-ipf`
(I-prefetch yok), `+no-ldwake` (load tüketicilerini yalnızca writeback'te
uyandır), `+bp-1rd` (tek okuma portlu predictor dizileri, aşağıya bakın).
Testbench her çalıştırmanın sonunda cache, MSHR, LMQ, L2, DRAM ve prefetch
istatistiklerini yazdırır.

### Yetki seviyeleri
M/S/U, `medeleg`/`mideleg`, vektörlü/doğrudan `xtvec`, `mstatus` (MPRV, SUM,
MXR, TVM, TW, TSR, FS), sayaçlar (`cycle`, CLINT `mtime`'dan `time`,
`instret`), `PMP_N` girdili PMP (preset'ler: 16, MIN 8, TINY 0; OFF / TOR /
NA4 / NAPOT, kilit biti, 4 byte granülerlik; Spike gibi reset: firmware
yeniden programlayana kadar 0. girdi her şeye izin verir); fetch'ler, load /
store'lar ve sayfa tablosu okumaları kontrol edilir, ihlal access fault
verir.

CSR komutları ROB başında yürütülür.  Bir CSR yazması, genç komutları yalnızca
onların davranışını değiştirebiliyorsa flush eder: `satp`, `frm`/`fcsr` ve
VS, MPP, FS, XS, MPRV, SUM, MXR, TVM, TW, TSR, UXL/SXL veya SBE/MBE'yi
değiştiren `mstatus`/`sstatus` yazmaları.  Kesme etkinleştirmeleri,
scratch/epc/cause/tval/tvec, delegasyon, sayaçlar ve `fflags` commit'te
etkili olur ve flush yapmaz; bilinmeyen CSR'ler flush eder.
(`+csr-flush-all` her yazmada flush eder.)

WFI, `mip & mie` içinde bir kesme bekleyene kadar (global etkinleştirmelerden
bağımsız olarak) ya da 64 K çevrim geçene kadar ROB başında bekler; bekleyen
bir kesme WFI retire olduktan sonra alınır, bu yüzden `xepc` onun ötesini
gösterir.

## Dallanma tahmini

İki seviye:

1. **Fetch (BTB)**: 512 girdi, 2-way, hizalı fetch bloğuyla indekslenir.
   Her way bir dallanma (halfword yuvası) tutar, böylece bir bloğun iki
   dallanması bir arada bulunabilir; fetch ofsetinde ya da sonrasında alınacağı
   (taken) tahmin edilen en erken yuva, sonraki fetch adresini aynı çevrimde
   yönlendirir (sıfır bubble).  Tag, yuva ve hedef, sonraki fetch pc ile
   okunan bir 1R1W SRAM'dedir (I$ gibi); valid bitleri, 2 bitlik sayaçlar,
   koşullu bayrağı ve LRU flop'tur.  Fetch anındaki isabet ve way bilgisi
   komutla birlikte taşınır (fetch kuyruğu -> uop), bu yüzden eğitim SRAM'e
   yalnızca yeni girdi ayırmak ya da hedef değiştirmek için yazar ve asla
   ikinci bir okuma portuna ihtiyaç duymaz.
2. **Decode (yetkili)**: çevrim başına en fazla bir kontrol akışı komutu
   predictor portunu kullanır.
   * **TAGE-SC-L** (`rtl/kz_tage_sc_l.sv`), Seznec'in CBP-2016 predictor'ı
     örnek alınarak: bimodal (8K) + 2K girdili 12 etiketli tablo, geçmiş
     uzunlukları 6 .. 2000 bit; dallanma başına yön ve PC bitlerini karıştıran
     2 geçmiş biti (dolaylı atlamalar için 3), 27 bitlik yol geçmişi; TICK
     güdümlü sıfırlamalı 1 bitlik useful sayaçları; provider'ın üstünde en
     fazla iki girdi ayırma, yalnızca zayıf girdilerin yerine (OPTREMP);
     yeni ayrılmış girdide alternatifi kullanma (use-alt-on-newly-allocated)
     tablosu.  İstatistiksel düzeltici (SC): 3 bias tablosu, global
     (geriye-alınan) / yol / yerel GEHL bileşenleri, PC başına uyarlanabilir
     eşik, FirstH/SecondH seçici.  Döngü predictor'ı: 32 girdi, spekülatif
     iterasyon sayaçları.
   * **ITTAGE** (`rtl/kz_ittage.sv`): dolaylı atlamalar ve dolaylı çağrılar
     için hedef-yol geçmişli 4 etiketli tablo; BTB'ye geri düşer.
   * **RAS**: dönüşler için 16 girdi.

   Decode tahmini BTB'nin yönlendirdiği yoldan farklıysa fetch kuyruğu flush
   edilir ve fetch decode hedefinden yeniden başlar.

### Checkpoint'siz predictor durumu
Her predictor tüm geçmişlerin (global/yol/yerel geçmiş, katlanmış geçmişler,
SC geçmişleri, döngü iterasyon sayaçları, RAS) bir *spekülatif* ve bir
*commit edilmiş* kopyasını tutar.  Decode spekülatif kopyayı tahmin edilen
sonuçlarla, commit ise commit edilmiş kopyayı gerçek sonuçlarla ilerletir;
herhangi bir flush bir çevrim sonra commit edilmiş -> spekülatif kopyalaması
yapar.  Eğitim, tabloları commit'te commit edilmiş geçmişle yeniden okur; bu,
tam olarak dallanmanın tahmin anında gördüğü geçmiştir.

### Predictor dizileri
TAGE etiketli tabloları (`{tag, ctr}`), bimodal tablo (kelime başına dört
sayaç), dokuz SC GEHL tablosu ve ITTAGE tabloları (`{tag, target, ctr}`) iki
okuma ve bir yazma portlu SRAM'lerdir (`kz_sram_2r1w`, yazmayı paylaşan iki
1R1W kopya).  TAGE useful bitleri tablo başına bir 1R1W dizidir ve yalnızca
güncellemeler için okunur (bkz. *Güncelleme*).  Küçük SC bias / eşik
tabloları, döngü predictor'ı ve geçmişler flop'ta kalır.  Diziler reset
tutulurken çevrim başına bir satır olarak ilklendirilir (testbench reset'i
4096 çevrim tutar).

* **Tahmin (port A).**  Decode, bir çevrim önceden, sonra bakmayı beklediği
  kontrol akışı komutunu belirler: şimdi aldığı yuvalardan sonra gelen
  gruptaki ilk dallanma / atlama; bunun için fetch kuyruğuna ve bu çevrimde
  kuyruğa giren girdilere bakar (küçük bir ham bit kontrolü; tam decode bir
  çevrim sonra yapılır).  Diziler bu pc ve *sonraki çevrimin* spekülatif
  geçmişiyle (bu çevrimin güncellemesinden sonraki geçmiş) okunur ve kelimeler
  decode onları kullanana kadar tutulur.  Global GEHL tablosu, yalnızca
  TAGE-tahmini indeks bitinde farklılaşan iki sayacı tek kelimede tutar,
  böylece TAGE sonucu bilinmeden önce okunabilir.  Decode yalnızca tutulan
  kelimeler kendi pc'sine aitse ilerler (`p_ok`); tahmin yanlışsa doğru
  kelimeler okunurken bir çevrim bekler.  Pratikte tahmin her zaman doğrudur
  (benchmark'larda 0 bekleme çevrimi).
* **Güncelleme (port B).**  Commit'te indeksler ve tag'ler commit edilmiş
  geçmişten hesaplanır ve tablolar okunur; sonraki çevrim (U aşaması) referans
  güncellemeyi hesaplar ve değişen kelimeleri yazar, yazmalarını aynı
  satırların arka arkaya gelen bir güncellemesine forward eder.  Useful
  bitleri, güncelleme okumasıyla aynı çevrimde ve aynı indekste (aynı
  forwarding ile) okunur ve provider'ın biti U'da yazılır.  Global u
  sıfırlaması her çevrimde on iki useful dizisinin hepsinin bir satırını
  temizler; U aşamasında useful yazması olan çevrimlerde duraklar.  Bu tarama
  sürerken henüz temizlenmemiş satırlar 0 okunur, böylece sıfırlama hemen
  etkili olur (tarama sırasında böyle bir satırda set edilen useful biti
  kaybolur).  Flop tarafındaki eğitim (use-alt, SC bias / eşikler, döngü
  predictor'ı) da U'da gerçekleşir.
* `+bp-1rd` her iki okumayı da port A'ya verir (tek kopyalı 1R1W dizi):
  commit edilen dallanmalar, decode'un ihtiyaç duymadığı bir okuma çevrimi
  için 8 girdili bir kuyrukta bekler (ya da kuyruk yarı dolu olduğunda
  okumayı alır) ve kuyruk commit'e geri basınç uygular.  Dallanma yoğun
  döngüler çevrim başına ikiye yakın okuma gerektirir, bu yüzden bunun bedeli
  %8'e varan IPC kaybıdır (bkz. README) - ikinci okuma portunun nedeni de
  budur.
* Bir flush'tan sonra spekülatif durum, eskisi gibi bir çevrim sonra geri
  yüklenir; o anda hâlâ kuyrukta ya da U'da olan güncellemeler spekülatif
  döngü iterasyon sayaçlarını da günceller ve koşullu bir dallanma onları
  bekler.

İdeal güncellemeli harness (`make bp`: okuma, tahmin + commit, güncelleme,
her seferinde tek dallanma) ile tam pipeline neredeyse aynı doğruluğu verir
(CoreMark: %99.107'ye karşı %99.083).

## SRAM dizileri

Tüm diziler `rtl/kz_sram.sv` içindeki iki genel sarmalayıcıdan geçer; bu
yüzden FPGA block RAM'ine ya da ASIC makrolarına (OpenRAM, bir foundry
derleyicisi) geçmek yalnızca bu modülleri değiştirmek demektir:

* `kz_sram_sp` - tek port (1RW): bir okuma veriyi sonraki çevrimde döndürür;
  bir yazma `wmask` ile seçilen dilimleri günceller.
* `kz_sram_dp` - bir okuma + bir yazma portu (1R1W), read-first.
* `kz_sram_2r1w` - iki okuma portu + bir yazma portu; yazmayı paylaşan iki
  `kz_sram_dp` kopyasından kurulur.

Hiçbir dizi reset'lenmez; valid bitleri, yer değiştirme durumu ve flash clear
(toplu silme) gerektiren her şey dizinin yanında flop'larda kalır.

| Dizi | Satır x bit | Tür | Çevrim başına erişimler |
|---|---|---|---|
| I$ tag'leri (+ prefetch kontrolü için kopya) | 64 x 176 (x2) | 1RW | fetch okuması veya dolum yazması |
| I$ verisi, 64/FETCH_BYTES bank | her biri 64 x (4 x FETCH_BYTES x 8) | 1RW | fetch bir bankı okur; dolum hepsini yazar |
| BTB tag/yuva/hedef | 256 x 2 way (her biri ~86 bit) | 1R1W | fetch okuması + eğitim yazması |
| D$ tag'leri (+ store / prefetch kontrolleri için kopya) | 64 x 176 (x2) | 1RW | tek işlem (bkz. D$) |
| D$ verisi, 8 bank | her biri 64 x 256 | 1RW | bank başına tek işlem |
| L2 tag'leri | 512 x 328 | 1RW | P0 okuması veya P1 yazması |
| L2 verisi | 4096 x 512 | 1RW | P2 okuması veya yazması |
| TAGE etiketli tabloları (12) | her biri 2048 x 17 | 2R1W | tahmin okuması, güncelleme okuması, güncelleme yazması |
| TAGE bimodal | 2048 x 8 (4 sayaç) | 2R1W | aynı |
| TAGE useful bitleri (12) | her biri 2048 x 1 | 1R1W | güncelleme okuması, güncelleme yazması veya reset taraması |
| SC GEHL tabloları (9) | 512..1024 x 6 veya 12 | 2R1W | aynı |
| ITTAGE tabloları (4) | her biri 256 x 77 | 2R1W | aynı |
| ROB uop yükü, DEC_W banka | her biri ROB_SIZE/DEC_W x 139 (2W) | 1R1W | allocation yazması + head okuması (bir sonraki head ile adreslenir; okunan satıra aynı cycle'daki yazma bypass edilir) |

TLB'ler (8 girdili tam ilişkili CAM'ler), döngü predictor'ı, RAS,
kuyruklar ve ROB'un completion'da yazılan alanları flop'tur.

## B eklentisi (Zba + Zbb + Zbs)

Tüm B komutları tek çevrimliktir ve `kz_alu` içinde yer alır; böylece her
tamsayı portu bunları yürütür ve ADD ile aynı erken wakeup'ı kullanırlar.  ALU
opcode'u 6 bit genişliğindedir (`kz_pkg.sv` içinde `ALU_*`); ek uop biti
`zext_a` rs1'i 32 bitten sıfır-genişletir, bu da ayrı opcode'lar olmadan
`add.uw`, `sh[123]add.uw` ve `slli.uw` sağlar.  `*W` biçimleri 64 bitlik veri
yolunu yeniden kullanır ve bit 31'den işaret-genişletir (`clzw`/`ctzw`
kullanılmayan yarıyı birlerle doldurur, böylece 64 bitlik sayım doğru olur).
`misa` B'yi bildirir (`0x8000_0000_0014_112F`) ve device tree `zba`, `zbb` ve
`zbs`'yi duyurur; Linux bunları Zbb string-function alternatifleri üzerinden
kullanır (`CONFIG_RISCV_ISA_ZBB`).

## Doğrulama

* `scripts/cosim_all.sh`: her testi Kuzgun'da ve Spike'ta
  (`--isa=rv64gcb_zicntr`) çalıştırır ve commit loglarını (pc, komut bitleri,
  her x/f register yazması) karşılaştırır.  Kuzgun `+cosim-counters` ile
  çalışır (yalnızca simülasyon: `cycle`/`mcycle`, Spike'ın yaptığı gibi
  `instret` olarak okunur); böylece kendi süresini ölçüp sonucu yazdıran
  benchmark'lar ilk komuttan son komuta kadar bit düzeyinde aynı çıkar.
  Bunun yerine `cosim_diff.py --skip-counters` sayaç değerlerini yok
  sayabilir.
* Top-down commit-yuvası muhasebesi (her çalıştırmadan sonra yazdırılır): her
  çevrimin `COMMIT_W` yuvası, retire'a ya da retire olmayan en eski yuvanın
  stall nedenine yazılır (flush sonrası yeniden doldurma, I$/ITLB/diğer
  frontend, D$ ıskası, DTLB, load-to-use, memQ sırası, mul/div/FPU/ALU
  gecikmesi, serileştiren işlemler, trap'ler, çevrim başına tek dallanma
  commit kuralı); WFI boşta bekleme ayrı tutulur.
* `+uart-ts` her UART satırını çevrim sayısıyla damgalar; Linux'u kilometre
  taşları arasında zamanlamak için kullanılır (boot sabit süreli beklemeler
  içerir).
* `sw/membench` + `scripts/memsweep.sh`: bellek hiyerarşisi mikrobenchmark'ları
  (streaming, pointer chasing, rastgele güncellemeler; her biri kendi
  sonucunu kontrol eder) ve çalışma zamanı bellek ayarları üzerinde
  yapılandırma taramaları.
* `scripts/regress.sh <CFG>`: ISA testleri + ko-simülasyon + benchmark'lar.
* `tools/bp_ref`: referans CBP-2016 64KB TAGE-SC-L sürücüsü;
  `tools/bp_ref/trace2br.py` commit loglarından dallanma izleri çıkarır;
  `make bp` RTL predictor'ı doğrudan karşılaştırma için ideal güncellemeli
  bir harness içinde derler.

## Bilinen sınırlamalar

* SRAM sarmalayıcıları davranışsal modellerdir; zamanlama kapanışı (timing
  closure) için bilerek tek çevrimlik bırakılan kritik döngüler üzerinde hâlâ
  çalışmak gerekir (I$/BTB kelimelerinden SRAM adresine geri dönen sonraki
  fetch pc; tutulan kelimelerden decode anında yapılan TAGE-SC-L
  değerlendirmesi).
* Tek bellek portu (A/M üzerinden çevrim başına bir load veya store), tek
  dallanma birimi.
* DRAM modelinin gecikmesi ve bant genişliği sabittir (bank, satır veya
  refresh yok).
* Hizalanmamış load/store'lar trap'e düşer (OpenSBI bunları Linux için
  emüle eder).
* Debug modu yok, Sstc/Svnapot/Svpbmt/Zbc/Zbkb/V yok.  PMP bir fetch'i pc'sinde
  (2 byte) kontrol eder; izinleri farklı bir bölgeye taşan fetch bloğu
  bölünmez.
