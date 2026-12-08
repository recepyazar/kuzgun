#!/usr/bin/env bash
# Build a static busybox for RV64 (clang + musl, no GCC cross toolchain needed)
# and pack it as an external initrd (no kernel rebuild):
#   <out>/busybox.cpio + busybox.dtb   /init = busybox init (/etc/inittab: rcS mounts
#                                      /proc /sys /tmp, shell on the console), /bin/sh = busybox
#                                      (kush and utest are included as /bin/kush, /bin/utest)
# run:   Vkz_soc +elf=<fw_payload.elf> +dtb=<out>/busybox.dtb +load=<out>/busybox.cpio@0x8f000000 +uart-rx +fast-idle
#        self-test (no input, ends the simulation; add +cosim for lock-step):
#        Vkz_soc +elf=<fw_payload.elf> +dtb=<out>/busybox_test.dtb +load=<out>/busybox_test.cpio@0x8f000000 +fast-idle
# usage: scripts/build_busybox.sh <out dir>
# Sources are downloaded once into tools/src/dl; the musl sysroot goes to
# tools/install/riscv64-musl.
set -e
OUT=$(mkdir -p "${1:?out dir}" && cd "$1" && pwd)
HERE=$(cd "$(dirname "$0")/.." && pwd)
DL=$HERE/tools/src/dl
SRC=$HERE/tools/src
SYSROOT=$HERE/tools/install/riscv64-musl
BASE=0x8f000000
J=$(nproc)
CRT_V=18.1.3 MUSL_V=1.2.5 BB_V=1.37.0
ARCH="--target=riscv64-linux-musl -march=rv64gc -mabi=lp64d"
mkdir -p "$DL" "$SYSROOT"

# fetch <file> <sha256> <url>...: first mirror that answers, checked against the hash
fetch() {
  local f=$1 sum=$2 u; shift 2
  if [ ! -f "$DL/$f" ]; then
    for u in "$@"; do
      curl -fsSL --connect-timeout 20 --retry 2 -o "$DL/$f.part" "$u" && mv "$DL/$f.part" "$DL/$f" && break
      echo "download failed: $u"
    done
  fi
  echo "$sum  $DL/$f" | sha256sum -c --quiet || { rm -f "$DL/$f"; echo "checksum mismatch: $f"; exit 1; }
}
fetch compiler-rt-$CRT_V.src.tar.xz 9a7df9300413696b0c4f7ff1e2729cb82aca375f35c05d698c44f26a4edf1c27 \
  https://github.com/llvm/llvm-project/releases/download/llvmorg-$CRT_V/compiler-rt-$CRT_V.src.tar.xz
fetch musl-$MUSL_V.tar.gz a9a118bbe84d8764da0ea0d28b3ab3fae8477fc7e4085d90102b8596fc7c75e4 \
  https://musl.libc.org/releases/musl-$MUSL_V.tar.gz \
  https://distfiles.alpinelinux.org/distfiles/v3.21/musl-$MUSL_V.tar.gz
# busybox.net is often unreachable from CI runners: Debian / Alpine carry the same tarball
fetch busybox-$BB_V.tar.bz2 3311dff32e746499f4df0d5df04d7eb396382d7e108bb9250e7b519b837043a4 \
  https://busybox.net/downloads/busybox-$BB_V.tar.bz2 \
  https://deb.debian.org/debian/pool/main/b/busybox/busybox_$BB_V.orig.tar.bz2 \
  https://distfiles.alpinelinux.org/distfiles/v3.21/busybox-$BB_V.tar.bz2

# 1. compiler-rt builtins (host clang ships none for riscv64)
RT=$SYSROOT/lib/libclang_rt.builtins-riscv64.a
if [ ! -f "$RT" ]; then
  [ -d "$SRC/compiler-rt-$CRT_V.src" ] || tar -C "$SRC" -xf "$DL/compiler-rt-$CRT_V.src.tar.xz"
  B=$SRC/compiler-rt-$CRT_V.src/lib/builtins
  T=$SRC/rt-build; rm -rf "$T"; mkdir -p "$T" "$SYSROOT/lib"
  for f in "$B"/*.c; do
    n=$(basename "$f" .c)
    case $n in *apple*|*atomic*|emutls|enable_execute_stack|gcc_personality_v0|clear_cache|os_version_check|trampoline_setup|cpu_model) continue;; esac
    clang $ARCH -O2 -fPIC -ffreestanding -nostdinc -isystem "$(clang -print-resource-dir)/include" \
      -c "$f" -o "$T/$n.o" 2>/dev/null || true
  done
  for f in "$B"/riscv/*.S; do clang $ARCH -c "$f" -o "$T/rv_$(basename "$f" .S).o"; done
  llvm-ar-18 rcs "$RT" "$T"/*.o
fi

# 2. musl
if [ ! -f "$SYSROOT/lib/libc.a" ]; then
  [ -d "$SRC/musl-$MUSL_V" ] || tar -C "$SRC" -xf "$DL/musl-$MUSL_V.tar.gz"
  ( cd "$SRC/musl-$MUSL_V" && make distclean >/dev/null 2>&1 || true
    ./configure --target=riscv64-linux-musl --prefix="$SYSROOT" --disable-shared \
      CC="clang $ARCH" AR=llvm-ar-18 RANLIB=llvm-ranlib-18 LIBCC="$RT" >/dev/null
    make -j"$J" >/dev/null && make install >/dev/null )
fi

# clang's linux driver links crtbeginT.o / crtend.o (GCC's); musl runs
# init_array itself, so empty objects do.
for o in crtbeginT crtbegin crtend; do
  [ -f "$SYSROOT/lib/$o.o" ] || echo | clang $ARCH -x c -c - -o "$SYSROOT/lib/$o.o"
done

# Linux UAPI headers: the arch-neutral ones from the host (linux-libc-dev);
# asm/ maps onto asm-generic, which is what RISC-V uses.
if [ ! -d "$SYSROOT/include/asm" ]; then
  cp -r /usr/include/linux /usr/include/asm-generic "$SYSROOT/include/"
  for d in mtd scsi; do [ -d /usr/include/$d ] && cp -r /usr/include/$d "$SYSROOT/include/"; done
  mkdir -p "$SYSROOT/include/asm"
  for f in /usr/include/asm-generic/*.h; do
    echo "#include <asm-generic/$(basename "$f")>" > "$SYSROOT/include/asm/$(basename "$f")"
  done
  echo '#include <linux/byteorder/little_endian.h>' > "$SYSROOT/include/asm/byteorder.h"
  printf '#define __ARCH_WANT_NEW_STAT\n#define __ARCH_WANT_SET_GET_RLIMIT\n#define __ARCH_WANT_SYS_CLONE3\n#include <asm-generic/unistd.h>\n' > "$SYSROOT/include/asm/unistd.h"
fi

# 3. busybox (static, defconfig minus what musl / a tiny kernel cannot do)
TC=$SRC/tc-musl; mkdir -p "$TC"
cat > "$TC/riscv64-linux-musl-gcc" <<EOF
#!/bin/sh
exec clang $ARCH --sysroot="$SYSROOT" -isystem "$SYSROOT/include" -fuse-ld=lld -rtlib=compiler-rt --unwindlib=none \
  -resource-dir="$SYSROOT" -Wno-unused-command-line-argument -Wno-ignored-optimization-argument -Wno-gnu-variable-sized-type-not-at-end -Wno-string-plus-int "\$@"
EOF
# -resource-dir makes clang look for lib/linux/libclang_rt.builtins-riscv64.a
mkdir -p "$SYSROOT/lib/linux" "$SYSROOT/lib/riscv64-unknown-linux-musl" "$SYSROOT/include"
cp -f "$RT" "$SYSROOT/lib/linux/"
cp -f "$RT" "$SYSROOT/lib/riscv64-unknown-linux-musl/libclang_rt.builtins.a"
for t in ar nm strip objcopy objdump ranlib; do ln -sf "$(command -v llvm-$t-18 || command -v llvm-$t)" "$TC/riscv64-linux-musl-$t"; done
ln -sf "$(command -v ld.lld)" "$TC/riscv64-linux-musl-ld"
chmod +x "$TC/riscv64-linux-musl-gcc"
export PATH=$TC:$PATH
BB=$SRC/busybox-$BB_V
[ -d "$BB" ] || tar -C "$SRC" -xf "$DL/busybox-$BB_V.tar.bz2"
MK="make -C $BB ARCH=riscv CROSS_COMPILE=riscv64-linux-musl- HOSTCC=gcc"
# bump when the configuration below changes (forces a rebuild)
BB_CFG_V=2
if [ ! -f "$BB/busybox" ] || [ ! -f "$BB/busybox.links" ] || [ "$(cat "$BB/.kz_cfg_v" 2>/dev/null)" != $BB_CFG_V ]; then
  $MK defconfig >/dev/null
  cfg() { sed -i "s/^\\(# \\)\\?CONFIG_$1[= ].*/$2/" "$BB/.config"; }
  cfg STATIC CONFIG_STATIC=y
  # busybox declares ptr_to_globals const and assigns it through a cast;
  # clang then reuses the old (NULL) value after the assignment (awk crashed
  # at G.x = ...).  include/libbb.h documents this switch for such toolchains.
  cfg EXTRA_CFLAGS 'CONFIG_EXTRA_CFLAGS="-DBB_GLOBAL_CONST="'
  for o in TC SHA1_HWACCEL SHA256_HWACCEL FEATURE_HAVE_RPC FEATURE_INETD_RPC NSENTER SELINUX PAM \
           FEATURE_MOUNT_NFS FEATURE_SYSLOGD_READ_BUFFER_SIZE; do cfg $o "# CONFIG_$o is not set"; done
  yes "" | $MK oldconfig >/dev/null
  $MK clean >/dev/null
  $MK -j"$J" busybox busybox.links >"$OUT/busybox_build.log" 2>&1 || { tail -30 "$OUT/busybox_build.log"; exit 1; }
  echo $BB_CFG_V > "$BB/.kz_cfg_v"
fi
cp "$BB/busybox" "$OUT/busybox"
"$BB/busybox" --list-full >/dev/null 2>&1 || true

# 4. /init and the cpios (busybox init, applet symlinks, kush, utest):
#    busybox.cpio       interactive shell on the console
#    busybox_test.cpio  runs sw/linux/bb_selftest.sh, prints BBTEST: PASS/FAIL, powers off
#    busybox_plic.cpio  interactive shell on ttyS0 (16550 with interrupts through the
#                       PLIC; DTB from sw/linux/kuzgun_plic.dts)
CF="--target=riscv64-unknown-linux-gnu -march=rv64gc_zba_zbb_zbs -mabi=lp64d -O2 -static -nostdlib -ffreestanding -fno-stack-protector -fno-builtin -fuse-ld=lld"
for p in kush utest; do clang $CF "$HERE/sw/linux/$p.c" -o "$OUT/$p"; done
# applet list: busybox.links from the build
for v in busybox busybox_test busybox_plic; do
python3 - "$OUT/$v.cpio" "$OUT" "$BB/busybox.links" "$v" "$HERE/sw/linux/bb_selftest.sh" <<'PY'
import sys, os
out, d, links, variant, selftest = sys.argv[1:6]
ino = [0]
def ent(name, mode, data=b"", rdev=(0, 0)):
    ino[0] += 1
    nm = name.encode() + b"\0"
    h = "070701" + "".join("%08x" % v for v in (
        ino[0], mode, 0, 0, 1, 0, len(data), 0, 0, rdev[0], rdev[1], len(nm), 0))
    b = h.encode() + nm
    b += b"\0" * (-len(b) % 4)
    return b + data + b"\0" * (-len(data) % 4)
rd = lambda f: open(os.path.join(d, f), "rb").read()
arc = b""
for dn in ("dev", "proc", "sys", "tmp", "root", "etc", "bin", "sbin", "usr", "usr/bin", "usr/sbin"):
    arc += ent(dn, 0o041777 if dn == "tmp" else 0o040755)
arc += ent("dev/console", 0o020600, rdev=(5, 1))
arc += ent("dev/null", 0o020666, rdev=(1, 3))
arc += ent("dev/zero", 0o020666, rdev=(1, 5))
arc += ent("dev/hvc0", 0o020620, rdev=(229, 0))   # SBI console: the shell's controlling tty
arc += ent("dev/ttyS0", 0o020620, rdev=(4, 64))   # 16550 (busybox_plic: the shell's tty)
arc += ent("init", 0o120777, b"bin/busybox")
arc += ent("bin/busybox", 0o100755, rd("busybox"))
arc += ent("bin/kush", 0o100755, rd("kush"))
arc += ent("bin/utest", 0o100755, rd("utest"))
arc += ent("etc/passwd", 0o100644, b"root:x:0:0:root:/root:/bin/sh\n")
arc += ent("etc/group", 0o100644, b"root:x:0:\n")
arc += ent("etc/hostname", 0o100644, b"kuzgun\n")
# the kernel has no #! script support (tinyconfig), so rcS runs through sh
arc += ent("etc/inittab", 0o100644,
           b"::sysinit:/bin/sh /etc/init.d/rcS\n" +
           (b"::sysinit:/bin/sh /etc/selftest.sh\n" if variant == "busybox_test" else
            b"ttyS0::respawn:-/bin/sh\n" if variant == "busybox_plic" else
            b"hvc0::respawn:-/bin/sh\n") +
           b"::shutdown:/bin/umount -a -r\n")
arc += ent("etc/selftest.sh", 0o100755, open(selftest, "rb").read())
arc += ent("etc/init.d", 0o040755)
arc += ent("etc/init.d/rcS", 0o100755,
           b"#!/bin/sh\nmount -t proc proc /proc\nmount -t sysfs sysfs /sys 2>/dev/null   # no sysfs in the tinyconfig kernel\n"
           b"mount -t ramfs ramfs /tmp\nhostname kuzgun\n"
           b"echo; echo 'busybox on Kuzgun. Try: ls /bin, cat /proc/cpuinfo, ps, top, vi, kush, utest, poweroff'; echo\n")
arc += ent("etc/profile", 0o100644, b"export PS1='kuzgun:\\w# '\nalias ll='ls -l'\n")
seen = {"bin/busybox"}
for l in open(links).read().split():
    p = l.lstrip("/")
    if p in seen: continue
    seen.add(p)
    tgt = os.path.relpath("/bin/busybox", os.path.dirname("/" + p)).encode()
    arc += ent(p, 0o120777, tgt)
arc += ent("TRAILER!!!", 0)
open(out, "wb").write(arc)
print(variant, "applets:", len(seen) - 1)
PY
SZ=$(stat -c %s "$OUT/$v.cpio")
END=$(printf "0x%x" $((BASE + SZ)))
sed "s#bootargs = \"\\([^\"]*\\)\";#bootargs = \"\\1 rdinit=/init\";\n    linux,initrd-start = <0x0 $BASE>;\n    linux,initrd-end = <0x0 $END>;#" \
  "$HERE/sw/linux/$([ $v = busybox_plic ] && echo kuzgun_plic || echo kuzgun).dts" > "$OUT/$v.dts"
dtc -q -I dts -O dtb -o "$OUT/$v.dtb" "$OUT/$v.dts"
echo "$v: initrd $SZ bytes at $BASE"
done
