#!/usr/bin/env bash
# Memory-system sweep: run each program under several memory configurations
# and print cycles / IPC as CSV.
# usage: scripts/memsweep.sh <sim> "<cfg1>;<cfg2>;..." prog1.riscv [prog2 ...]
#   a cfg is a list of plusargs, e.g. "+mem-lat=100 +no-l2 +no-nb +no-pf"
# env: MAXCYC (default 400000000), EXTRA (extra plusargs for every run)
SIM=${1:?sim}; CFGS=${2:?configs}; shift 2
IFS=';' read -r -a C <<< "$CFGS"
echo "prog,config,cycles,instret,ipc,kernel_cycles,dram_rd,dc_ld_miss_mpki,ic_mpki,rob_mem_pct"
for p in "$@"; do
  for c in "${C[@]}"; do
    out=$(timeout 3600 "$SIM" +elf="$p" +max-cycles=${MAXCYC:-400000000} $EXTRA $c 2>&1)
    ok=$(grep -c ": PASS" <<< "$out")
    cyc=$(sed -nE 's/.*cycles=([0-9]+) instret=([0-9]+) IPC=([0-9.]+).*/\1,\2,\3/p' <<< "$out")
    dr=$(sed -nE 's/.*DRAM: reads=([0-9]+).*/\1/p' <<< "$out")
    dm=$(sed -nE 's/.*D\$: .*MPKI ([0-9.]+)\).*/\1/p' <<< "$out")
    im=$(sed -nE 's/.*I\$: .*MPKI ([0-9.]+)\).*/\1/p' <<< "$out")
    kc=$(sed -nE 's/.*kernel ([0-9]+) cycles.*/\1/p' <<< "$out" | head -1)
    rm=$(sed -nE 's/.*mem op at head=[0-9]+ \(([0-9.]+)%\).*/\1/p' <<< "$out")
    [ "$ok" = 1 ] || cyc="FAIL"
    echo "$(basename "$p" .riscv),\"$c\",$cyc,$kc,$dr,$dm,$im,$rm"
  done
done
