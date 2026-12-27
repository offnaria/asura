#!/bin/bash
# design-space experiment: exp.sh name 'sed script for asura_pkg.sv' [other-file 'sed script']...   -> build/exp_name/Vcore
cd $(dirname $0)/..; N=$1; shift; D=build/exp_$N; rm -rf $D; mkdir -p $D/src; cp rtl/* $D/src/
[ -n "$1" ] && sed -i "$1" $D/src/asura_pkg.sv; shift
while [ -n "$1" ]; do sed -i "$2" $D/src/$1; shift 2; done
S=$D/src; RTL="$S/asura_pkg.sv $S/fpu.sv $S/decoder.sv $S/bpu.sv $S/frontend.sv $S/iq.sv $S/rename.sv $S/rob.sv $S/alu.sv $S/csr.sv $S/lsu.sv $S/mmu.sv $S/l2.sv $S/core.sv"
verilator --cc --exe --top-module core -DCOSIM -I$S --Mdir $D -O3 --x-assign fast --x-initial fast --noassert $(scripts/vflags.sh) --no-timing -Wno-fatal -Wno-lint --output-split 20000 --output-split-cfuncs 2000 \
  -CFLAGS "-std=c++17 -O2 -march=native -DSOFTFLOAT_FAST_INT64 -DLITTLEENDIAN -I../../third_party/softfloat/include -I../../sim" -LDFLAGS "../../third_party/softfloat/softfloat.a" $RTL $PWD/sim/tb.cpp > $D/v.log 2>&1 || { grep Error $D/v.log | head; exit 1; }
make -C $D -f Vcore.mk -j2 OPT_FAST="-O2" OPT_SLOW="-O0" OPT_GLOBAL="-O2" CXX="${CXX:-g++}" Vcore > $D/m.log 2>&1 || { grep error $D/m.log | head; exit 1; }
for p in ${PROGS:-cm14_8}; do printf "%-14s %-12s " $N $p; ./$D/Vcore -s -c 20000000 build/sw/$p > $D/$p.log 2>&1; grep -E "CoreMark/MHz|exit=" $D/$p.log | sed 's/.*exit=/exit=/;s/ *: / /' | tr '\n' ' '; grep -E "mispred" $D/$p.log | tail -1 | sed 's/.*(/ (/'; done
