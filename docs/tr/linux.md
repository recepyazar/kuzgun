# Linux çalıştırma

Kuzgun simülasyonda OpenSBI 1.5.1 ve Linux 6.6 boot eder.  Dört çalıştırma yolu var:

| Ne | Komut satırına eklenenler | Bitiş |
|---|---|---|
| Boot testi (etkileşimsiz `/init`) | `+dtb=sw/linux/kuzgun.dtb` | kendiliğinden kapanır |
| Kullanıcı alanı stres testleri | `+dtb=build/utest/utest.dtb +load=build/utest/utest.cpio@0x8f000000` | `[utest] ALL PASS` yazar, kapanır |
| busybox kabuğu | `+dtb=build/busybox/busybox.dtb +load=build/busybox/busybox.cpio@0x8f000000 +uart-rx +fast-idle` | `poweroff` |
| `ttyS0` üzerinde busybox kabuğu (UART kesmeleri PLIC üzerinden) | `+dtb=build/busybox/busybox_plic.dtb +load=build/busybox/busybox_plic.cpio@0x8f000000 +uart-rx +fast-idle` | `poweroff` |
| busybox self-test | `+dtb=build/busybox/busybox_test.dtb +load=build/busybox/busybox_test.cpio@0x8f000000 +fast-idle` | `BBTEST: PASS` yazar, kapanır |
| Küçük kabuk (kush) | `+dtb=build/utest/kush.dtb +load=build/utest/kush.cpio@0x8f000000 +uart-rx +fast-idle` | `poweroff` ya da Ctrl-C |

Kernel ve OpenSBI kaynakları `scripts/ci/fetch_sources.sh` içinde sabitlenmiştir:

```sh
scripts/ci/fetch_sources.sh linux                                  # Linux 6.6, OpenSBI 1.5.1 -> tools/src
scripts/build_linux.sh tools/src/linux tools/src/opensbi build_linux   # -> build_linux/fw_payload.elf
```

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
kapanma.  Kernel boot'u (`Linux version` → `Run /init`) 27.40 M çevrim sürer;
tüm çalıştırma 54.8 M çevrimdir, bunun 20.4 M'si WFI'da boşta geçer (çoğu
kapanmadan önceki 0.2 s'lik uyku), dolayısıyla meşgul IPC 1.14'tür (39.3 M
komut).  UART çevrim damgaları, cache istatistikleri ve top-down dökümüyle
tam log: [docs/linux_boot.log](linux_boot.log).  Konsol `hvc0`'dır (SBI);
16550 de `ttyS0` olarak algılanır.  `sw/linux/kuzgun_plic.dts` (ve
`kuzgun_smp2_plic.dts` / `kuzgun_smp4_plic.dts`) ile device tree PLIC'i ve
UART'ın kesme hattını tanımlar; konsol kesmeyle çalışan `ttyS0` olur
(`busybox_plic` initrd'si kabuğunu orada açar).

## busybox

`scripts/build_busybox.sh`, clang, musl 1.2.5 ve compiler-rt ile statik bir
busybox 1.37 derler (GCC çapraz araç zinciri gerekmez; kaynaklar bir kez
indirilir ve SHA-256 ile doğrulanır) ve iki harici initrd hazırlar, böylece
kernel'i yeniden derlemek gerekmez:

* `busybox.cpio`: busybox `init` `/proc`, `/sys` ve RAM üzerinde `/tmp`
  bağlar ve `hvc0` üzerinde bir login kabuğu başlatır; `kush` ve `utest` de
  `/bin` altındadır;
* `busybox_test.cpio`: kabuk yerine `sw/linux/bb_selftest.sh`'yi çalıştırır
  (pipe'lar, gzip, tar, awk, md5sum, sinyaller, arka plan işleri ve
  `utest`), `BBTEST: PASS` ya da `FAIL` yazar ve kapanır.  Gece CI'ı bunu
  Spike'a karşı lock-step koşar.

```sh
scripts/build_busybox.sh build/busybox
build/obj_2W/Vkz_soc +elf=build_linux/fw_payload.elf +dtb=build/busybox/busybox.dtb \
    +load=build/busybox/busybox.cpio@0x8f000000 +max-cycles=3000000000 +uart-rx +fast-idle
```

```text
kuzgun:~# uname -a
kuzgun:~# cat /proc/cpuinfo
kuzgun:~# echo merhaba > /tmp/x; ls -l /tmp
kuzgun:~# ps; free
kuzgun:~# poweroff
```

busybox `-DBB_GLOBAL_CONST=` ile derlenir (busybox'ın `include/libbb.h`
dosyasında belgelenmiş): clang ile busybox'ın const `ptr_to_globals` hilesi,
awk'ın atamadan sonra eski NULL pointer'ı kullanmasına yol açıyordu.

## Küçük kabuk (kush)

Testbench terminalinizi simüle edilen UART'a bağlayabilir (`+uart-rx`);
`sw/linux/kush.c` ise harici bir initrd'den `/init` olarak çalışan, libc
kullanmayan küçük bir kabuktur; busybox derlenmediğinde işe yarar.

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

Komutlar: `help`, `echo` (`>` / `>>` ile), `pwd`, `cd`, `ls [dir]`,
`cat`, `mkdir`, `rmdir`, `rm`, `touch`, `mv`, `cp`, `uname`, `primes [n]`,
`utest`, `cycles`, `poweroff`.

* `+uart-rx`: 16550 modeline standart girdiden doldurulan bir baytlık bir
  alma register'ı eklenir (Enter, CR olarak gönderilir).  OpenSBI ve `hvc0`
  konsolu bunu yoklar (poll); PLIC'li device tree'lerde `ttyS0` sürücüsü onu
  alma kesmesiyle alır.  Bir sürücü okumadan gelen karakterler birbirinin
  üzerine yazılır (tek baytlık register).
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
