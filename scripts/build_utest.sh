#!/usr/bin/env bash
# Build the Linux user-space programs as external initrds (no kernel rebuild:
# the kernel unpacks the external initrd over its built-in one):
#   <out>/utest.cpio + utest.dtb   /init = sw/linux/utest.c (self-checking
#                                  stress tests, powers off at the end)
#   <out>/kush.cpio  + kush.dtb    /init = sw/linux/kush.c (tiny interactive
#                                  shell), /utest included
#   <out>/par.cpio + par.dtb, par_smp2.dtb, par_smp4.dtb
#                                  /init = sw/linux/par.c (parallel speed-up
#                                  of 1, 2, 4 processes; SMP kernel for smp*)
# run:   Vkz_soc +elf=<fw_payload.elf> +dtb=<out>/utest.dtb +load=<out>/utest.cpio@0x8f000000 [+cosim]
#        Vkz_soc +elf=<fw_payload.elf> +dtb=<out>/kush.dtb +load=<out>/kush.cpio@0x8f000000 +uart-rx
# usage: scripts/build_utest.sh <out dir>
set -e
OUT=$(mkdir -p "${1:?out dir}" && cd "$1" && pwd)
HERE=$(cd "$(dirname "$0")/.." && pwd)
BASE=0x8f000000
for p in utest kush par; do
  clang --target=riscv64-unknown-linux-gnu -march=rv64gc_zba_zbb_zbs -mabi=lp64d -O2 -static -nostdlib \
    -ffreestanding -fno-stack-protector -fno-builtin -fuse-ld=lld "$HERE/sw/linux/$p.c" -o "$OUT/$p"
done
# newc cpio: <archive> <init program> [<extra name>=<file> ...]
mkcpio() {
python3 - "$@" <<'PY'
import sys
def ent(name, mode, data=b"", rdev=(0, 0)):
    nm = name.encode() + b"\0"
    h = "070701" + "".join("%08x" % v for v in (
        0, mode, 0, 0, 1, 0, len(data), 0, 0, rdev[0], rdev[1], len(nm), 0))
    b = h.encode() + nm
    b += b"\0" * (-len(b) % 4)
    b += data + b"\0" * (-len(data) % 4)
    return b
arc = (ent("dev", 0o040755) + ent("dev/console", 0o020600, rdev=(5, 1)) + ent("proc", 0o040755) +
       ent("init", 0o100755, open(sys.argv[2], "rb").read()))
for extra in sys.argv[3:]:
    name, path = extra.split("=", 1)
    arc += ent(name, 0o100755, open(path, "rb").read())
arc += ent("TRAILER!!!", 0)
open(sys.argv[1], "wb").write(arc)
PY
}
mkcpio "$OUT/utest.cpio" "$OUT/utest"
mkcpio "$OUT/kush.cpio" "$OUT/kush" "utest=$OUT/utest"
mkcpio "$OUT/par.cpio" "$OUT/par"
# device tree with the initrd range in /chosen
for v in utest:utest:kuzgun kush:kush:kuzgun par:par:kuzgun par:par_smp2:kuzgun_smp2 par:par_smp4:kuzgun_smp4; do
  IFS=: read -r p d t <<< "$v"
  SZ=$(stat -c %s "$OUT/$p.cpio")
  END=$(printf "0x%x" $((BASE + SZ)))
  sed "s#bootargs = \"\\([^\"]*\\)\";#bootargs = \"\\1 rdinit=/init\";\n    linux,initrd-start = <0x0 $BASE>;\n    linux,initrd-end = <0x0 $END>;#" \
    "$HERE/sw/linux/$t.dts" > "$OUT/$d.dts"
  dtc -q -I dts -O dtb -o "$OUT/$d.dtb" "$OUT/$d.dts"
  echo "$d: initrd $SZ bytes at $BASE"
done
