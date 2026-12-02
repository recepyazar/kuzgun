#!/usr/bin/env bash
# Fetch the pinned third-party test sources into tools/src (shallow clones).
# usage: scripts/ci/fetch_sources.sh [tests] [linux]   (default: tests)
#   tests: riscv-tests (+ env), riscv-arch-test 3.10.0, CoreMark
#   linux: Linux 6.6 and OpenSBI 1.5.1 (for scripts/build_linux.sh)
set -euo pipefail
HERE=$(cd "$(dirname "$0")/../.." && pwd)
SRC=$HERE/tools/src
mkdir -p "$SRC"

pin() {   # <repo> <commit or tag> <dir>: shallow fetch of exactly that revision
  local repo=$1 rev=$2 dir=$SRC/$3
  if [ -d "$dir/.git" ] && [ "$(git -C "$dir" rev-parse HEAD)" = "$(git -C "$dir" rev-parse "$rev^{commit}" 2>/dev/null)" ]; then
    return
  fi
  rm -rf "$dir"; mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" remote add origin "$repo"
  git -C "$dir" fetch -q --depth 1 origin "$rev"
  git -C "$dir" checkout -q --detach FETCH_HEAD
}

for what in "${@:-tests}"; do
  case $what in
    tests)
      pin https://github.com/riscv-software-src/riscv-tests 3df703cd52d5f0d8224e3c50bf03c6cb70efff98 riscv-tests
      if [ ! -f "$SRC/riscv-tests/env/encoding.h" ]; then   # the env submodule
        pin https://github.com/riscv/riscv-test-env 6de71edb142be36319e380ce782c3d1830c65d68 riscv-tests-env
        rm -rf "$SRC/riscv-tests/env"; cp -r "$SRC/riscv-tests-env" "$SRC/riscv-tests/env"
      fi
      pin https://github.com/riscv-non-isa/riscv-arch-test fc32e41d49480fd99ba0a192dfff9c3319b44873 riscv-arch-test
      pin https://github.com/eembc/coremark 1f483d5b8316753a742cbf5590caf5bd0a4e4777 coremark
      ;;
    linux)
      pin https://github.com/torvalds/linux refs/tags/v6.6 linux
      pin https://github.com/riscv-software-src/opensbi refs/tags/v1.5.1 opensbi
      ;;
    *) echo "unknown: $what"; exit 1 ;;
  esac
done
