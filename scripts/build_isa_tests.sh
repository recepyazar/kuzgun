#!/usr/bin/env bash
# Build riscv-tests ISA suites (p = physical, v = virtual memory) with clang/lld.
# usage: scripts/build_isa_tests.sh <riscv-tests dir> <out dir>
# env:   MARCH / MABI (default rv64gc_zba_zbb_zbs / lp64d), P_SUITES / V_SUITES
#        (suite lists), e.g. for the MIN / TINY presets:
#        MARCH=rv64imac MABI=lp64 P_SUITES="rv64ui rv64um rv64ua rv64uc rv64mi rv64si" \
#        V_SUITES="rv64ui rv64um rv64ua rv64uc" scripts/build_isa_tests.sh <rt> build/isa_imac
set -e
RT=${1:?riscv-tests dir}
OUT=${2:?out dir}
mkdir -p "$OUT"
CC="clang --target=riscv64-unknown-elf -march=${MARCH:-rv64gc_zba_zbb_zbs} -mabi=${MABI:-lp64d} -mcmodel=medany -mno-relax"
CFLAGS="-static -nostdlib -nostartfiles -fuse-ld=lld -Wno-unused-command-line-argument"

# env/p declares `.weak stvec_handler; .weak mtvec_handler`; tests that
# define a handler make it `.global` afterwards, which GNU as accepts and the
# LLVM assembler rejects ("changed binding").  Such tests are built against a
# copy of env/p without the weak declaration(s) of the handler(s) they define
# (tried in turn: stvec, mtvec, both).
mkdir -p "$OUT/.env"; cp "$RT"/env/encoding.h "$OUT/.env/"
for v in s m sm; do
  rm -rf "$OUT/.env/p_$v"; cp -r "$RT"/env/p "$OUT/.env/p_$v"
  for h in $(echo $v | grep -o .); do sed -i "/\.weak ${h}tvec_handler;/d" "$OUT/.env/p_$v/riscv_test.h"; done
done

build_p() {   # suite name
  local s=$1
  for src in "$RT"/isa/$s/*.S; do
    local t=$(basename "$src" .S) ok=0
    for envp in "$RT"/env/p "$OUT"/.env/p_s "$OUT"/.env/p_m "$OUT"/.env/p_sm; do
      if $CC $CFLAGS -I"$envp" -I"$RT"/isa/macros/scalar -T"$RT"/env/p/link.ld \
           "$src" -o "$OUT/$s-p-$t" 2>/dev/null; then ok=1; break; fi
    done
    [ $ok = 1 ] || echo "build fail: $s-p-$t"
  done
}
build_v() {
  local s=$1
  for src in "$RT"/isa/$s/*.S; do
    local t=$(basename "$src" .S)
    # -msmall-data-limit=0: no .sdata/.sbss, which lld would place in the
    # test's data page; the vm env compares that page against the original
    # image and would see the kernel's own variables there
    $CC $CFLAGS -O2 -ffreestanding -msmall-data-limit=0 -I"$(dirname "$0")/../sw/include" -DENTROPY=0x$(echo -n $t | md5sum | cut -c1-7) -I"$RT"/env/v -I"$RT"/isa/macros/scalar \
      -T"$RT"/env/v/link.ld "$RT"/env/v/entry.S "$RT"/env/v/*.c "$src" \
      -o "$OUT/$s-v-$t" 2>/dev/null || echo "build fail: $s-v-$t"
  done
}
for s in ${P_SUITES-rv64ui rv64um rv64ua rv64uf rv64ud rv64uc rv64uzba rv64uzbb rv64uzbs rv64mi rv64si}; do build_p $s; done
for s in ${V_SUITES-rv64ui rv64um rv64ua rv64uf rv64ud rv64uc rv64uzba rv64uzbb rv64uzbs}; do build_v $s; done
ls "$OUT" | wc -l
