#!/bin/bash
# usage: tests/fpu/run.sh <path to testfloat_gen built with the RISC-V specialisation of SoftFloat> [level]
cd $(dirname $0)/../..; D=build/fpu; mkdir -p $D
verilator --cc --exe --top-module fpu_top --Mdir $D -O3 $(scripts/vflags.sh) --no-timing -Wno-fatal -Wno-lint -CFLAGS "-O2 -std=c++17" rtl/asura_pkg.sv rtl/fpu.sv tests/fpu/fpu_top.sv $PWD/tests/fpu/fpu_tb.cpp > $D/v.log 2>&1 || { grep Error $D/v.log | head; exit 1; }
make -C $D -f Vfpu_top.mk -j2 OPT_FAST="-O2 -march=native" OPT_GLOBAL="-O2" CXX="${CXX:-g++}" > $D/m.log 2>&1 || { grep error $D/m.log | head; exit 1; }
$D/Vfpu_top ${1:-ext/testfloat/build/asura/testfloat_gen} ${2:-1}
