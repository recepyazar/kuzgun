# Linux çalıştırma

Kuzgun simülasyonda OpenSBI 1.5.1 ve Linux 6.6 boot eder.  Üç çalıştırma yolu var:

| Ne | Komut satırına eklenenler | Bitiş |
|---|---|---|
| Boot testi (etkileşimsiz `/init`) | `+dtb=sw/linux/kuzgun.dtb` | kendiliğinden kapanır |
| Kullanıcı alanı stres testleri | `+dtb=build/utest/utest.dtb +load=build/utest/utest.cpio@0x8f000000` | `[utest] ALL PASS` yazar, kapanır |
| Etkileşimli kabuk | `+dtb=build/utest/kush.dtb +load=build/utest/kush.cpio@0x8f000000 +uart-rx +fast-idle` | `poweroff` ya da Ctrl-C |

## Boot testi
`sw/linux/` dizininde device tree, kernel config parçası (`tinyconfig`
üzerine uygulanır), libc kullanmayan minimal bir `/init` ve `patches/`
bulunur: upstream düzeltmesi *RISC-V: Drop invalid test from
CONFIG_AS_HAS_OPTION_ARCH*'ın backport'u (bu olmadan LLVM 18, v6.6'da
`CONFIG_RISCV_ISA_ZBB`'yi sessizce kapatır).  Derleme betiği yamayı idempotent
biçimde uygular ve Zbb etkinleşmediyse durur.
```sh
scripts/build_linux.sh <linux-6.6 src> <opensbi-1.5.1 src> build_linux/work
build/obj_2W/Vkz_soc +elf=build_linux/work/fw_payload.elf +dtb=sw/linux/kuzgun.dtb \
    +max-cycles=200000000 +progress=20000000
```
Varsayılan bellek sistemiyle (100 çevrimlik DRAM) 2W çekirdekte sonuç:
OpenSBI → Linux 6.6 → kullanıcı alanında `/init` → SBI SRST üzerinden
kapanma.  Kernel boot'u (`Linux version` → `Run /init`) 27.35 M çevrim sürer;
tüm çalıştırma 54.8 M çevrimdir, bunun 20.4 M'si WFI'da boşta geçer (çoğu
kapanmadan önceki 0.2 s'lik uyku), dolayısıyla meşgul IPC 1.14'tür (39.3 M
komut).  UART çevrim damgaları, cache istatistikleri ve top-down dökümüyle
tam log: [docs/linux_boot.log](linux_boot.log).  Konsol `hvc0`'dır (SBI);
16550 de `ttyS0` olarak algılanır ama interrupt hattı yoktur.

## Etkileşimli kabuk

Testbench terminalinizi simüle edilen UART'a bağlayabilir (`+uart-rx`);
`sw/linux/kush.c` ise harici bir initrd'den `/init` olarak çalışan, libc
kullanmayan küçük bir kabuktur, böylece kernel'i yeniden derlemek gerekmez.

```sh
scripts/build_utest.sh build/utest       # utest + kush initrds and device trees
build/obj_2W/Vkz_soc +elf=build_linux/fw_payload.elf +dtb=build/utest/kush.dtb \
    +load=build/utest/kush.cpio@0x8f000000 +max-cycles=2000000000 +uart-rx +fast-idle
```

`kuzgun#` istemini bekleyin (boot, simülasyonda birkaç dakika sürer), sonra
örneğin şunları yazın:

```text
kuzgun# uname
Linux (none) 6.6.0-dirty #3 ... riscv64
kuzgun# cat /proc/cpuinfo
kuzgun# primes 2000
kuzgun# utest
kuzgun# poweroff
```

Komutlar: `help`, `echo`, `uname`, `ls [dir]`, `cat <file>`, `primes [n]`,
`utest`, `cycles`, `poweroff`.

* `+uart-rx`: 16550 modeline standart girdiden doldurulan bir baytlık bir
  alma register'ı eklenir (Enter, CR olarak gönderilir).  OpenSBI ve `hvc0`
  konsolu bunu yoklar (poll); UART interrupt'ı yoktur.
* `+fast-idle`: çekirdek yapacak işi olmadan WFI'da beklerken CLINT'in
  `mtime`'ı `mtimecmp`'ye atlar (en fazla 1 s ileri).  Yazılım yalnızca
  zamanın daha hızlı aktığını görür; yazılan bir komut dakikalar yerine
  birkaç saniyelik gerçek zamanda yanıt verir.  Lock-step co-simulation
  etkilenmez (zaman okumaları Kuzgun'dan alınır).
* İstem görünmeden önce yazılan karakterler kaybolabilir; terminaliniz satırı
  yankılar, Linux da bir kez daha yankılar.

## Kullanıcı alanı stres testleri

`sw/linux/utest.c` kendi kendini denetler ve her test için PASS / FAIL yazar:
fork / wait4, pipe ping-pong, context switch'ler boyunca FP durumu, anonim
mmap page fault'ları, vDSO üzerinden dönen bir SIGSEGV handler'ı, paylaşımlı
bir eşlemede AMO ve LR/SC, execve, brk ve nanosleep.  `/init` olarak (utest
initrd) ya da kabuktan (`utest`) çalıştırın.

## Spike'a karşı lock-step

Yukarıdaki komut satırlarından herhangi birine `+cosim` ekleyin: testbench'e
bağlanmış Spike her komutu, trap'i, interrupt'ı ve store'u yeniden oynatır ve
çalıştırma ilk farkta durur.  Boot'un tamamı (39 M komut, 15 k trap, ~90
interrupt, 6.4 M store) ve kullanıcı alanı testleri, rastgeleleştirilmiş
bellek sistemleri altında da (`+mem-lat`, `+mem-jitter`, `+mem-stall`, ...)
Spike ile birebir aynıdır.
