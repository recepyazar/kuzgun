#!/usr/bin/env bash
# Build the Linux user-space stress test as an external initrd:
#   <out>/utest          static /init (sw/linux/utest.c)
#   <out>/utest.cpio     newc archive with /init, /dev/console, /proc
#   <out>/utest.dtb      kuzgun.dts with /chosen linux,initrd-start/end
# run: Vkz_soc +elf=<fw_payload.elf> +dtb=<out>/utest.dtb +load=<out>/utest.cpio@0x8f000000 [+cosim]
# usage: scripts/build_utest.sh <out dir>
set -e
OUT=$(mkdir -p "${1:?out dir}" && cd "$1" && pwd)
HERE=$(cd "$(dirname "$0")/.." && pwd)
BASE=0x8f000000
clang --target=riscv64-unknown-linux-gnu -march=rv64gc_zba_zbb_zbs -mabi=lp64d -O2 -static -nostdlib \
  -ffreestanding -fno-stack-protector -fno-builtin -fuse-ld=lld "$HERE/sw/linux/utest.c" -o "$OUT/utest"
python3 - "$OUT/utest" "$OUT/utest.cpio" <<'PY'
import os, sys
def ent(name, mode, data=b"", rdev=(0, 0)):
    nm = name.encode() + b"\0"
    h = "070701" + "".join("%08x" % v for v in (
        0, mode, 0, 0, 1, 0, len(data), 0, 0, rdev[0], rdev[1], len(nm), 0))
    b = h.encode() + nm
    b += b"\0" * (-len(b) % 4)
    b += data + b"\0" * (-len(data) % 4)
    return b
init = open(sys.argv[1], "rb").read()
arc = (ent("dev", 0o040755) + ent("dev/console", 0o020600, rdev=(5, 1)) + ent("proc", 0o040755) +
       ent("init", 0o100755, init) + ent("TRAILER!!!", 0))
open(sys.argv[2], "wb").write(arc)
PY
SZ=$(stat -c %s "$OUT/utest.cpio")
END=$(printf "0x%x" $((BASE + SZ)))
sed "s#bootargs = \"\\([^\"]*\\)\";#bootargs = \"\\1 rdinit=/init\";\n    linux,initrd-start = <0x0 $BASE>;\n    linux,initrd-end = <0x0 $END>;#" \
  "$HERE/sw/linux/kuzgun.dts" > "$OUT/utest.dts"
dtc -q -I dts -O dtb -o "$OUT/utest.dtb" "$OUT/utest.dts"
grep -A4 "chosen" "$OUT/utest.dts" | head -5
echo "initrd $SZ bytes at $BASE"
