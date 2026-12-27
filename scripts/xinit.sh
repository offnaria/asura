#!/bin/bash
# every flip-flop and memory starts with random contents instead of zero: proves that reset initialises all that matters
cd $(dirname $0)/..; D=build/xinit; S=rtl; mkdir -p $D
RTL="$S/asura_pkg.sv $S/fpu.sv $S/decoder.sv $S/bpu.sv $S/frontend.sv $S/iq.sv $S/rename.sv $S/rob.sv $S/alu.sv $S/csr.sv $S/lsu.sv $S/mmu.sv $S/l2.sv $S/core.sv"
verilator --cc --exe --top-module core -DCOSIM -I$S --Mdir $D -O3 --x-assign unique --x-initial unique --noassert $(scripts/vflags.sh) --no-timing -Wno-fatal -Wno-lint --output-split 20000 --output-split-cfuncs 2000 \
  -CFLAGS "-std=c++17 -O2 -march=native -DSOFTFLOAT_FAST_INT64 -DLITTLEENDIAN -I../../third_party/softfloat/include -I../../sim" -LDFLAGS "../../third_party/softfloat/softfloat.a" $RTL $PWD/sim/tb.cpp > $D/v.log 2>&1 || { grep Error $D/v.log | head; exit 1; }
make -C $D -f Vcore.mk -j2 OPT_FAST="-O2" OPT_SLOW="-O0" OPT_GLOBAL="-O2" CXX="${CXX:-g++}" Vcore > $D/m.log 2>&1 || { grep error $D/m.log | head; exit 1; }
p=0; f=0
for s in 1 2 3 4 5; do for t in rv64ui-v-add rv64ua-p-lrsc rv64ud-v-fmadd rv64si-p-dirty rv64ui-v-ma_data rv64mi-p-pmpaddr rv64uc-v-rvc rv64ui-p-fence_i; do
  if ./$D/Vcore -q -c 300000 +verilator+rand+reset+2 +verilator+seed+$((s*7919)) build/rvtests/$t > /tmp/xi.log 2>&1; then p=$((p+1)); else f=$((f+1)); echo "FAIL seed $s $t: $(grep -E 'MISM|TIMEOUT|\*\*\*' /tmp/xi.log | head -1 | cut -c1-150)"; fi; done; done
echo "random power-on state: pass=$p fail=$f"
