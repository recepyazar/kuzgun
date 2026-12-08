# Kuzgun

Kuzgun, SystemVerilog ile yazılmış superscalar bir **out-of-order RV64GCB
RISC-V çekirdeğidir**.  M/S/U yetki seviyelerini ve Sv39 sanal belleği
destekler, simülasyonda **Linux boot eder** (OpenSBI 1.5.1 + Linux 6.6).  RTL
yaklaşık 8k satır sade SystemVerilog'dur ve yalnızca Verilator ile simüle
edilir.

![Kuzgun genel bakış: fetch, decode ve tahmin, rename, issue, execute, commit; L1, L2, DRAM](img/overview.svg)

!!! note "Durum"
    Kuzgun simülasyonda (Verilator) çalışır.  Alan tahmini için sentezlendi,
    ancak henüz bir FPGA'da ya da silikonda çalıştırılmadı.

## Öne çıkanlar

- **Out-of-order çekirdek**, genişlikler preset olarak (1, 2 ve 4 wide):
  birleşik int/FP fiziksel register dosyası, erken wakeup, replay'siz 3
  çevrimlik load-to-use, tam bypass ağı.
- **Dallanma tahmini**: referans kalitesinde bir TAGE-SC-L yön tahmincisi,
  bir ITTAGE dolaylı (indirect) tahminci, RAS ve BTB; hepsi çıkarılabilir.
- **Bellek hiyerarşisi**: prefetcher'lı, non-blocking L1 I$ / D$ ve paylaşımlı
  bir L2; her cache ve tahminci dizisi senkron bir SRAM sarmalayıcısı
  (wrapper) üzerinde.
- **Çok çekirdek**: tutarlı önbellekli 2–4 çekirdek (MESI L1'ler, dizinli
  kapsayıcı L2, atomikler), iki hart'ta SMP Linux; bkz.
  [Çok çekirdek](multicore.md).
- **Yapılandırılabilir**: her yapı, tahminci ve ISA eklentisi (M, A, F, D, C,
  Zba, Zbb, Zbs, S/U modları) bir derleme ayarıdır (knob); bkz.
  [Yapılandırma](configuration.md).
- **Sıkı doğrulanmış**: Spike'a karşı lock-step co-simulation (Linux boot'un
  tamamı dahil), riscv-tests, riscv-arch-test, riscv-dv, rastgeleleştirilmiş
  bellek sistemi stres testleri, fuzzing, assertion'lar ve issue queue'nun
  formal ispatı; bkz. [Doğrulama](VERIFICATION.md).

| CoreMark IPC (simülasyon) | 1W | 2W | 4W |
|---|---|---|---|
| varsayılan bellek sistemi (100 çevrimlik DRAM, L2, prefetcher'lar) | 0.94 | 1.57 | 2.01 |

Daha fazla sayı için [Sonuçlar](results.md).

## Buradan nereye

| Şunu yapmak istiyorum... | Sayfa |
|---|---|
| simülatörü derleyip program çalıştırmak | [Başlarken](getting-started.md) |
| Linux boot etmek ya da içinde komut yazmak | [Linux çalıştırma](linux.md) |
| mikromimariyi anlamak | [Mimari](ARCHITECTURE.md), [Pipeline](PIPELINE.md), [Bir komutun yolculuğu](walkthrough.md) |
| daha küçük ya da farklı bir çekirdek derlemek | [Yapılandırma](configuration.md) |
| nasıl test edildiğini görmek | [Doğrulama](VERIFICATION.md) |
| alan tahmini yapmak / sentezlemek | [Sentez](synthesis.md) |
| bir simülatör seçeneğine ya da bellek haritasına bakmak | [Başvuru](reference.md) |
