#!/bin/bash
# usage: build_sim.sh [O0|O1|O2|O3]   -> build/sim/Vcore
cd $(dirname $0)/..; OPT=${1:-O1}; shift
RTL="rtl/asura_pkg.sv rtl/fpu.sv rtl/decoder.sv rtl/bpu.sv rtl/frontend.sv rtl/iq.sv rtl/rename.sv rtl/rob.sv rtl/alu.sv rtl/csr.sv rtl/lsu.sv rtl/mmu.sv rtl/l2.sv rtl/core.sv"
mkdir -p build/sim; make -s third_party/softfloat/softfloat.a || exit 1
which ccache > /dev/null 2>&1 && CXX="ccache g++" || CXX=g++
verilator --cc --exe --top-module core -DCOSIM -Irtl --Mdir build/sim -O3 --x-assign fast --x-initial fast --noassert $(scripts/vflags.sh) --no-timing \
  -Wall -Wno-fatal -Wno-UNUSED -Wno-UNDRIVEN -Wno-DECLFILENAME -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-BLKSEQ -Wno-IMPORTSTAR -Wno-UNOPTFLAT -Wno-VARHIDDEN -Wno-PINCONNECTEMPTY -Wno-GENUNNAMED -Wno-ASCRANGE \
  --output-split 20000 --output-split-cfuncs 2000 \
  -CFLAGS "-std=c++17 -$OPT -march=native -DSOFTFLOAT_FAST_INT64 -DLITTLEENDIAN -I../../third_party/softfloat/include -I../../sim" \
  -LDFLAGS "../../third_party/softfloat/softfloat.a" "$@" $RTL $PWD/sim/tb.cpp > build/verilator.log 2>&1
rc=$?; grep -E "^%(Error|Warning)" build/verilator.log | sort | uniq -c | sort -rn | head -${LINES_MAX:-40} | cut -c1-260
[ $rc -ne 0 ] && exit $rc
make -C build/sim -f Vcore.mk -j2 OPT_FAST="-$OPT" OPT_SLOW="-O0" OPT_GLOBAL="-O2" CXX="$CXX" Vcore > build/make.log 2>&1 || { grep -E "error|Error" build/make.log | head -20; exit 1; }
echo "built build/sim/Vcore ($OPT)"
