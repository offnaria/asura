#!/bin/bash
# compiles the Verilated core to WebAssembly: web/build_web.sh  -> build/web/asura.{js,wasm}     (needs Verilator and Emscripten)
cd $(dirname $0)/..; D=build/web; mkdir -p $D/sf; S=rtl; SF=third_party/softfloat/source
VR=$(verilator --getenv VERILATOR_ROOT)
mkdir -p $D/sf; RTL="$S/asura_pkg.sv $S/fpu.sv $S/decoder.sv $S/bpu.sv $S/frontend.sv $S/iq.sv $S/rename.sv $S/rob.sv $S/alu.sv $S/csr.sv $S/lsu.sv $S/mmu.sv $S/l2.sv $S/core.sv"
verilator --cc --top-module core -DCOSIM -I$S --Mdir $D -O3 --x-assign fast --x-initial fast --noassert $(scripts/vflags.sh) --no-timing -Wno-fatal -Wno-lint --output-split 20000 --output-split-cfuncs 2000 $RTL > $D/v.log 2>&1 || exit 1
F="-O2 -msimd128 -std=c++17 -DVL_IGNORE_UNKNOWN_ARCH -DVM_COVERAGE=0 -DVM_SC=0 -DVM_TRACE=0 -DSOFTFLOAT_FAST_INT64 -DLITTLEENDIAN -I$D -I$VR/include -I$VR/include/vltstd -Ithird_party/softfloat/include -Isim -Wno-everything -fexceptions -include cstdint"
# SoftFloat with the RISC-V specialisation
ls $SF/*.c $SF/RISCV/*.c | xargs -P 2 -I{} sh -c 'o='$D'/sf/$(basename {} .c).o; [ -f $o ] || emcc -O2 -w -DSOFTFLOAT_FAST_INT64 -DLITTLEENDIAN -DSOFTFLOAT_ROUND_ODD -DINLINE_LEVEL=5 -DSOFTFLOAT_FAST_DIV32TO16 -DSOFTFLOAT_FAST_DIV64TO32 -I'$SF'/RISCV -I'$SF'/include -Ithird_party/softfloat/include -c {} -o $o' 2> $D/sf.log
ls $D/Vcore*.cpp $VR/include/verilated.cpp $VR/include/verilated_dpi.cpp $VR/include/verilated_threads.cpp web/web_api.cpp | xargs -P 2 -I{} sh -c 'em++ '"$F"' -c {} -o '$D'/$(basename {} .cpp).o' 2> $D/cc.log; grep -E "error" $D/cc.log | head
emcc -O2 -c web/stubs.c -o $D/stubs.o
em++ -O2 -fexceptions $D/*.o $D/sf/*.o -o $D/asura.js -s ALLOW_MEMORY_GROWTH=1 -s INITIAL_MEMORY=134217728 -s MODULARIZE=1 -s EXPORT_NAME=Asura -s ENVIRONMENT=worker,node -s EXPORTED_RUNTIME_METHODS=cwrap -s FILESYSTEM=0 2> $D/ld.log; grep -E "error" $D/ld.log | head
ls -la $D/asura.js $D/asura.wasm
