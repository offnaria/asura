#!/bin/bash
# the same benchmarks on the machine that runs the simulator: Embench (GCC 14 -O2 -march=native) and CoreMark (-O3)
cd $(dirname $0); EMB=${1:-../../ext/embench}; CM=${2:-../../ext/coremark}; O=../../build/native; mkdir -p $O; CC=${CC:-gcc-14}
for d in $EMB/src/*/; do n=$(basename $d)
  $CC -O2 -march=native -w -DGLOBAL_SCALE_FACTOR=1 -DWARMUP_HEAT=1 -DHAVE_BOARDSUPPORT_H -I../embench -I$EMB/support -I$d $d/*.c $EMB/support/beebsc.c harness.c -lm -o $O/$n 2>/dev/null || { echo "$n: does not build"; continue; }
  printf "%-16s " $n; taskset -c 1 $O/$n
done
