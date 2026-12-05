# Bir komutun yolculuğu

Bu sayfa komutları pipeline'da aşama aşama izler: her blok ne yapar, neyi
okur ve yazar, çevrimin sonunda ne saklanır ve bir aşama ne zaman beklemek
zorunda kalır.  [Pipeline diyagramını](PIPELINE.md) (her sütun bir çevrim)
ve [mimari](ARCHITECTURE.md) sayfasını (yapılar ve boyutları) tamamlar.
Rakamlar varsayılan 2-wide konfigürasyon içindir.

## Örnek

```asm
loop:  ld    a5, 0(a0)       # bir eleman oku
       add   a6, a6, a5      # topla: load'un değerine ihtiyaç duyar
       sd    a6, 8(a0)       # ara toplamı yaz
       addi  a0, a0, 16      # sonraki eleman
       bne   a0, a1, loop    # döngü branch'i, sona kadar alınır
```

Dört türde beş komut: bir load, ona bağlı bir ALU işlemi, bir store, bağımsız
bir ALU işlemi ve bir koşullu branch.  En iyi durumda ilk `ld` c0
çevriminde fetch'e girer ve c7'de commit olur; `add` `ld`'den üç çevrim sonra
issue edilir (load-to-use), geri kalan her şey onların arkasından akar.

## Aşama aşama

### F0: sonraki PC (çevrim c0)

*Blok:* `rtl/kz_frontend.sv` içindeki sonraki-PC çoklayıcısı.

Çoklayıcı bir sonraki fetch bloğunun adresini öncelik sırasıyla seçer:
commit'ten gelen yönlendirme (trap, CSR, fence, xRET), execute'tan gelen
yönlendirme (yanlış tahmin edilmiş branch), decode'dan gelen yönlendirme
(decode'un tahmini BTB'ninkiyle çelişiyor), BTB'nin tahmin ettiği hedef ya da
yalnızca sıradaki hizalı blok.  Bu adres doğrudan I$ tag'lerinin, I$ veri
bankasının ve BTB'nin SRAM adres portlarına gider; böylece sözcükleri
sonraki çevrimin başında hazırdır.

*Saklanan:* fetch PC'si (`fpc`) ve SRAM çıkış register'ları.

*Örnekte:* döngü oturduğunda BTB `bne`'yi öğrenmiştir; onu içeren blok fetch
edilirken BTB hedefi (`loop`) aynı çevrimde sonraki fetch adresi olur, yani
alınan bir branch boşluk (bubble) yaratmaz.

### F: fetch (çevrim c1)

*Bloklar:* `rtl/kz_frontend.sv` içinde I$ (16 KiB, 4 yollu), ITLB (8 giriş),
BTB (512 giriş), RVC ön decoder'ı, fetch queue.

ITLB fetch PC'sini çevirir; I$ dört tag'i fiziksel adresle karşılaştırıp
yolu seçer.  Ön decoder 8 byte'lık bloğu komutlara ayırır (2 byte'lık
sıkıştırılmış ya da 4 byte'lık normal; iki bloğa taşan 4 byte'lık komut
dahil).  F0'da okunan BTB sözcüğü bu bloğun alınacak tahmin edilen
slot'larını verir; fetch ofsetinden sonraki ilki sonraki fetch'i yönlendirir.
Bir branch için TAGE-SC-L ve ITTAGE'in "port A" dizi okumaları burada
başlar, böylece sözcükleri decode'a hazır olur.

*Saklanan:* fetch queue'ya (16 giriş) en fazla dört komut; her biri PC'si,
ham bitleri, BTB isabeti / yolu ve tahmin edilen hedefiyle.

*Bekler:* I$ miss olursa (satır gelene kadar fetch durur; aynı anda sekiz
dolum ve bir sonraki-satır prefetcher'ı olabilir), ITLB miss olursa (sayfa
tablosu yürüyücüsü D$ üzerinden çalışır) ya da fetch queue'da yer yoksa.

### D: decode ve tahmin (çevrim c2)

*Bloklar:* `kz_decode.sv` içinde RVC genişletici ve decoder ×2
(`kz_rvc_expand.sv`, `kz_decoder.sv`), TAGE-SC-L (`kz_tage_sc_l.sv`),
ITTAGE (`kz_ittage.sv`), RAS.

Her slot sıkıştırılmış bir komutu 32 bitlik haline genişletir ve bir *uop*'a
çevirir: fonksiyonel birim, işlem, kaynak ve hedef register'lar, immediate ve
bayraklar (illegal komut, fetch'ten gelen hata).  Çevrim başına en fazla bir
kontrol akışı komutu predictor portunu kullanır:

- **koşullu branch** (`bne`): TAGE-SC-L, F'de okunan sözcüklerden alınır /
  alınmaz kararını verir;
- **return** (`ret`): hedefi RAS verir;
- **dolaylı atlama ya da çağrı** (`jalr`): hedefi ITTAGE verir, yedeği BTB;
- **call**: dönüş adresi RAS'a itilir.

Bu karar BTB'nin fetch'i yönlendirdiği yoldan farklıysa decode fetch
queue'yu boşaltır ve F0'ı yönlendirir (`dec_redirect`).  Spekülatif branch
geçmişi tahmin edilen sonuçla ilerler.

*Saklanan:* decode register'ı (`dr_uop`, iki uop).

*Not:* FPGA'daki kritik yol bu aşamadadır (VU9P'de 31 ns): fetch queue →
decode → TAGE-SC-L kararı → sonraki fetch adresi → predictor dizisi adresi,
hepsi tek çevrimde.

### N: rename ve dispatch (çevrim c3)

*Bloklar:* `kz_core.sv` içinde rename (`kz_rename.sv`), ROB, tam sayı ve FP
issue queue'ları, bellek kuyruğu.

Rename mimari register'ları birleşik fiziksel register dosyasına (128 giriş,
tam sayı ve FP birlikte) eşler: her kaynak spekülatif eşleme tablosunu (RAT)
okur; her hedef free list'ten yeni bir fiziksel register alır ve önceki
eşlemeyi (`old_pdst`) hatırlar; bu register komut commit olunca serbest
kalır.  Aynı gruptaki bağımlılıklar (ikinci slot'un birincinin yazdığını
okuması) doğrudan çözülür.  Busy tablosu değeri henüz yazılmamış
register'ları işaretler.

Dispatch uop'u ROB'a (64 giriş, program sırasıyla) ve bir kuyruğa yazar:
tam sayı IQ (ALU, branch, çarpma, bölme), FP IQ (FPU) ya da sıralı bellek
kuyruğu (load ve store'lar).  CSR komutları, fence'ler, `ecall` / `ebreak` ve
xRET yalnızca ROB'a girer: ROB'un başında çalışırlar.  Decode slot'ları
sırayla, sığdığı kadar kabul edilir.

*Bekler:* ROB, free list ya da hedef kuyruk doluysa.

*Örnekte:* `ld` ve `add` aynı çevrimde rename edilir; `add`'in kaynağı `a5`,
`ld`'nin az önce aldığı fiziksel register'a eşlenir ve busy işaretlenir.

### I: issue (çevrim c4)

*Bloklar:* issue queue'lar (`kz_iq.sv`), bellek kuyruğu (`kz_lsu.sv`).

Her IQ girişi wakeup bus'larını izler; bütün kaynakları hazır olunca bir
port ister ve seçim mantığı her port için en eski hazır girişi seçer.  Tam
sayı port 0 ALU, branch, çarpma ve bölme çalıştırır, port 1 yalnızca ALU; FP
IQ'nun bir portu vardır.  Bellek kuyruğu, operandlar hazır olunca çevrim
başına bir komutla program sırasıyla issue eder.

**Wakeup**, bir tüketicinin ne kadar erken issue edilebileceğini belirler:

| Üretici | Tag'ini yayınladığı an | Tüketicinin issue edildiği an |
|---|---|---|
| ALU, branch | kendi issue çevriminde | bir sonraki çevrim (1 çevrim gecikme) |
| çarpma | sonucundan 2 çevrim önce | sonuçla art arda |
| load (hit) | A aşamasından, veri hazır olduğunda | load'dan 3 çevrim sonra |
| bölme, FPU, load miss, CSR okuması | register dosyasına yazarken | bir sonraki çevrim |

*Saklanan:* her portun R aşaması register'ı (`rv` / `ru`).

*Örnekte:* `ld` c4'te bellek kuyruğundan issue edilir; `add` load A
aşamasından yayın yapana kadar bekler (çevrim çizelgesinde `·`), sonra issue
edilir.

### R: register okuma (çevrim c5)

*Bloklar:* fiziksel register dosyası ve bypass ağı (`kz_core.sv`), D$ dizi
okuması (`kz_dcache.sv`).

Her operand register dosyasından ya da, bu çevrimde bir writeback bus'ı onu
taşıyorsa, o bus'tan gelir (her birimden tam bypass).  Bir load için D$ tag
ve veri dizileri bu çevrimde sanal adresin [11:3] bitleriyle okunur: index
4 KiB'lık sayfanın içinde kaldığı için henüz adres çevirisine gerek yoktur.

*Saklanan:* X / A için operandlar.

### X / A: execute ve adres (çevrim c6)

*Bloklar:* `kz_exu.sv` / `kz_fpu.sv` içinde ALU (Zba / Zbb / Zbs ile),
branch birimi, çarpıcı (3 aşama), bölücü (iteratif), FPU (CVFPU);
`kz_lsu.sv` içinde LSU A aşaması; DTLB ve sayfa tablosu yürüyücüsü.

- **ALU işlemleri** (`addi`, `add`) sonucu bir çevrimde üretir ve writeback
  bus'ına koyar; register dosyası çevrimin sonunda yazılır, ROB girişi
  tamamlandı olarak işaretlenir.
- **Branch'ler** (`bne`) sonucu ve hedefi hesaplar.  Yanlış tahmin fetch'i
  hemen yönlendirir (`bk_redirect`); aşağıda *Yanlış tahmin*'e bakın.  BTB
  güncellenir.
- **Load'lar** (`ld`) adresi oluşturur, DTLB'de çevirir, izinleri denetler,
  R'de okunan D$ tag'lerini karşılaştırır ve hâlâ store kuyruğunda duran eski
  store'lardan byte'ları birleştirir (forwarding, byte byte, en genç store
  kazanır).  Veri hazırsa load tüketicilerini uyandırır.
- **Store'lar** (`sd`) adresi hesaplar, çevirir ve adresle veriyi store
  kuyruğuna yazar.  Pipeline için store burada biter; belleğe yazma commit'ten
  sonra olur.

### M: bellek (çevrim c7)

*Blok:* LSU M aşaması (`kz_lsu.sv`).

Hit olan bir load burada writeback yapar (garanti; böylece A'daki erken
wakeup hiçbir zaman geri alınmaz).  Miss olan bir load D$'ta bir MSHR ayırır
(ya da o satırı zaten getiren MSHR'a katılır) ve load miss kuyruğunda
bekler; arkasındaki load'lar devam eder.  IO erişimleri, LR / SC ve AMO'lar
burada çalışır, ama yalnızca ROB'daki en eski komut olduklarında.

### C: commit (c7'den itibaren)

*Blok:* `kz_core.sv` içinde commit mantığı, `kz_csr.sv` içinde CSR dosyası.

Tamamlanan komutlar ROB'dan program sırasıyla çevrim başına en fazla iki
tane çıkar (çevrim başına en fazla bir kontrol akışı komutu).  Commit:

- emeklilik (retirement) eşleme tablosunu günceller ve `old_pdst`
  register'larını serbest bırakır;
- ROB girişinde kayıtlı istisnaları (page fault, illegal komut, hizalanmamış
  hedef...) ve kesmeleri komut sınırlarında alır: `xepc`, `xcause`, `xtval`
  yazılır ve fetch trap vektöründen yeniden başlar;
- CSR komutlarını, fence'leri, `ecall`'ı, xRET'i ve WFI'yı ROB başında
  çalıştırır;
- commit edilmiş store'ların store kuyruğundan D$'a sırayla boşalmasını
  sağlar.

*Örnekte:* `sd` commit olur, sonra store kuyruğu girişi D$'a yazar (ya da başka
bir veri bankası kullanan bir load'a eşlik eder).

### U: predictor güncellemesi (commit + 1)

Commit olan her branch kendi predictor'larını eğitir: TAGE-SC-L, SC ve
ITTAGE tabloları commit edilmiş geçmişle (branch'in tahmin anında gördüğü
geçmişin tam aynısı) yeniden okunur ve sonraki çevrimde yazılır.

## Özel yollar

**Load miss.**  MSHR satır isteğini hakem üzerinden L2'ye (16 MSHR, 10
çevrimlik hit) ya da oradan DRAM'e (varsayılan 100 çevrim) gönderir.  Satır
dolum bus'ında geri gelir; bekleyen load kendi dword'ünü alır, A'da aldığı
store-forwarding görüntüsünü üstüne birleştirir ve bellek writeback portunda
writeback yapar.  Satır D$'a yerleştirilir (kirli bir kurban önce writeback
tamponuna gider).  Bu sırada genç ve bağımsız load'lar hit olmaya devam eder.

**Store.**  Adres ve veri A'da store kuyruğuna girer; arkadan gelen load'lar
oradan byte alır (forwarding).  Commit'ten sonra store D$'a sırayla yazar;
store miss'i de load gibi bir MSHR ayırır.  `fence` store kuyruğu boşalana
kadar bekler.

**Yanlış tahmin.**  Branch X'te çözülür ve fetch'i hemen yönlendirir; böylece
branch hâlâ ROB'dayken doğru yol fetch edilir.  Decode, branch ROB'un başına
gelene kadar bekler; commit o zaman backend'i boşaltır ve emeklilik eşleme
tablosunu spekülatif olana kopyalar, spekülatif predictor geçmişi de commit
edilmiş kopyadan geri yüklenir.  En iyi durumda X'ten doğru yolun X'ine
yaklaşık 7 çevrim, artı branch'in eski komutları bekleme süresi.
Checkpoint yoktur.

**İstisnalar ve kesmeler.**  Bir istisna tespit edildiğinde ROB girişine
kaydedilir ve ancak o komut ROB'un başına gelince alınır; bu yüzden kesindir
(precise).  Kesmeler commit'te komutlar arasında alınır.  Atomik işlemler ve
IO erişimleri başladıktan sonra kesilemez.

**CSR, fence.i, satp.**  ROB başında çalışırlar; genç komutların davranışını
değiştirebilecek bir CSR yazması (`satp`, `frm`, bazı `mstatus` bitleri)
onları boşaltır.  `fence.i` D$'ı geri yazar ve I$'ı geçersiz kılar.

## Blok başvurusu

| Blok | Dosya | Aşama | Görevi |
|---|---|---|---|
| Sonraki-PC çoklayıcısı, I$, ITLB, BTB, ön decode, fetch queue | `kz_frontend.sv` | F0, F | blok fetch etmek, alınan branch'leri erken tahmin etmek |
| RVC genişletici, decoder | `kz_rvc_expand.sv`, `kz_decoder.sv` | D | komut → uop, illegal komut denetimi |
| TAGE-SC-L, ITTAGE, bimodal, RAS | `kz_tage_sc_l.sv`, `kz_ittage.sv`, `kz_bimodal.sv`, `kz_decode.sv` | F (okuma), D (karar), U (eğitim) | branch yönü, dolaylı hedefler, return'ler |
| Rename | `kz_rename.sv` | N | RAT, free list, busy tablosu |
| ROB, commit, trap'ler, bypass, PRF | `kz_core.sv`, `kz_rob.sv` | N, R, C | program sırası, kesin durum |
| Issue queue'lar | `kz_iq.sv` | I | wakeup, en-eski-önce seçim |
| ALU, branch, MUL, DIV | `kz_exu.sv` | X | tam sayı işlemleri |
| FPU | `kz_fpu.sv`, `third_party/cvfpu` | X+ | kayan nokta |
| LSU | `kz_lsu.sv` | I, A, M | bellek kuyruğu, store kuyruğu, forwarding, load miss kuyruğu, atomikler |
| D$, DTLB, sayfa tablosu yürüyücüsü | `kz_dcache.sv`, `kz_tlb.sv`, `kz_ptw.sv` | R, A, M | veri önbelleği, adres çevirisi |
| D$ prefetcher'ı | `kz_dpf.sv` | A | stride prefetch |
| CSR dosyası | `kz_csr.sv` | C | yetki seviyeleri, trap'ler, sayaçlar |
| L2, hakem, DRAM modeli | `kz_l2.sv`, `kz_memsys.sv`, `kz_dram.sv` | — | paylaşılan önbellek ve bellek |
| SoC: CLINT, UART, boot ROM | `kz_soc.sv` | — | timer, konsol, chicken bit'ler |
