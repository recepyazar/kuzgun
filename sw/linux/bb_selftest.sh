# busybox self-test: run by init in the busybox_test initrd
# (scripts/build_busybox.sh) instead of an interactive shell; prints one line
# per check, then "BBTEST: PASS" / "BBTEST: FAIL" and powers off.
# Exercises fork / exec / pipes / signals / timers / page faults / ramfs
# through ordinary user programs; meant to be run under +cosim as well.
fail=0; n=0
t() {   # <expected output> <command...>
  n=$((n + 1)); exp=$1; shift
  got=$("$@" 2>&1)
  if [ "$got" = "$exp" ]; then echo "ok   $*"; else echo "FAIL $*: got '$got' want '$exp'"; fail=$((fail + 1)); fi
}
cd /tmp
seq 1 2000 > big
t "merhaba" sh -c 'echo merhaba > a; cat a'
t "a b c" sh -c 'printf "c\nb\na\n" | sort | xargs'
t "6765" sh -c 'a=0; b=1; i=0; while [ $i -lt 20 ]; do c=$((a + b)); a=$b; b=$c; i=$((i + 1)); done; echo $a'
t "2001000" awk '{ s += $1 } END { print s }' big
t "ea4d0a24dabcaa11f9aa979b872d162b  big" md5sum big
t "ok" sh -c 'gzip -c big > big.gz && gunzip -c big.gz | cmp - big && echo ok'
t "ok" sh -c 'tar cf t.tar big a && mkdir x && tar xf t.tar -C x && cmp x/big big && echo ok'
t "ok" sh -c 'mkdir -p d/e/f && touch d/e/f/x && find d -name x | grep -q e/f/x && rm -r d && echo ok'
t "HELLO kuzgun" sh -c 'echo hello raven | sed s/raven/kuzgun/ | tr a-z A-Z | sed s/KUZGUN/kuzgun/'
t "1000" sh -c 'seq 1 1000 | cat | cat | cat | wc -l'
t "262144" sh -c 'dd if=/dev/zero of=z bs=1024 count=256 2>/dev/null; wc -c < z'
t "ok" sh -c '(sleep 1; echo x > bg) & wait; [ -f bg ] && echo ok'
t "143" sh -c 'exec 2>/dev/null; sleep 10 & kill -TERM $!; wait $!; echo $?'
t "kuzgun" hostname
t "riscv64" uname -m
grep -q '^isa.*rv64imafdc' /proc/cpuinfo && echo "ok   /proc/cpuinfo" || { echo "FAIL /proc/cpuinfo"; fail=$((fail + 1)); }
n=$((n + 1))
/bin/utest > ut.log 2>&1
cat ut.log
grep -q 'ALL PASS' ut.log || fail=$((fail + 1))
n=$((n + 1))
if [ $fail = 0 ]; then echo "BBTEST: PASS ($n checks)"; else echo "BBTEST: FAIL ($fail of $n checks)"; fi
poweroff -f
