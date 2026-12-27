#!/bin/bash
# usage: run_random.sh first_seed count [extra rtg flags]     random lock-step tests, two at a time
cd $(dirname $0)/..; S=$1; N=$2; shift 2; export FL="$*" SIM KEEP; mkdir -p build/rnd
one(){ s=$1; b=build/rnd/r$s; python3 tests/rtg.py $s $b.S $FL || exit 1
  riscv64-unknown-elf-gcc -march=rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei -mabi=lp64d -mcmodel=medany -nostdlib -nostartfiles -static -Ttests/rtg.ld -Wl,--no-warn-rwx-segments $b.S -o $b.elf 2> $b.err || { echo "ASMFAIL $s"; return; }
  if ${SIM:-./build/sim/Vcore} -q -c 3000000 $b.elf > $b.log 2>&1; then echo "PASS $s $(tail -1 $b.log | sed 's/.*insts=//')"; [ -n "$KEEP" ] || rm -f $b.S $b.elf $b.err; else echo "FAIL $s $(grep -E 'MISMATCH|TIMEOUT|\*\*\*|Assert' $b.log | head -1 | cut -c1-200)"; fi; }
export -f one
seq $S $((S+N-1)) | xargs -P 2 -I{} bash -c 'one {}' > build/rnd/summary.txt
echo "pass=$(grep -c PASS build/rnd/summary.txt) fail=$(grep -c FAIL build/rnd/summary.txt)"; grep FAIL build/rnd/summary.txt | head -${SHOW:-12} | cut -c1-230
