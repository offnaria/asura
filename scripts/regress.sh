#!/bin/bash
# the whole verification suite; about an hour on two cores
cd $(dirname $0)/..; N=${1:-250}
echo "### official riscv-tests"; scripts/run_tests.sh | head -2
echo "### random programs, normal configuration"; k=1000000
for f in "" "--vm" "--irq" "--vm --irq" "--loop" "--loop --vm" "--loop --irq" "--loop --vm --irq"; do printf "%-22s" "[$f]"; ./tests/run_random.sh $k $N $f | tail -3; k=$((k+10000)); done
echo "### random programs, stress configuration"; scripts/stress.sh 2000000 $((N*2/5))
echo "### random power-on state"; scripts/xinit.sh | tail -2
[ -f build/linux.elf ] && { echo "### Linux boot"; ./build/sim/Vcore -s -c 60000000 build/linux.elf > build/linux_boot.log 2>&1; grep -E "exit=|MISMATCH|powering off" build/linux_boot.log; }
echo "### benchmarks"; ./build/sim/Vcore build/sw/cm14_40 2>&1 | grep -E "CoreMark/MHz|exit="; scripts/bench.sh | tail -1
