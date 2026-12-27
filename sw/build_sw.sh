#!/bin/bash
# usage: build_sw.sh  -> builds all bare-metal programs into ../build/sw
cd $(dirname $0); OUT=../build/sw; mkdir -p $OUT
MARCH=rv64gc_zba_zbb_zbs_zicond
PICO=/usr/lib/picolibc/riscv64-unknown-elf/include
GCC="riscv64-unknown-elf-gcc -march=$MARCH -mabi=lp64d -mcmodel=medany -ffreestanding -fno-builtin-printf -nostdlib -static -Wl,--no-warn-rwx-segments -Icommon -Tcommon/link.ld common/crt0.S"
CMSRC="coremark/core_list_join.c coremark/core_main.c coremark/core_matrix.c coremark/core_state.c coremark/core_util.c coremark/core_portme.c"
cm(){ # name iterations flags...
  local n=$1 it=$2; shift 2
  $GCC -DITERATIONS=$it "-DFLAGS_STR=\"$*\"" -Icoremark "$@" $CMSRC common/rt.c -lgcc -o $OUT/$n || echo "FAIL $n"
}
cm coremark_o2 10 -O2
cm coremark 10 -O3 -funroll-all-loops -finline-limit=1000 -ftree-dominator-opts -fgcse-las -fgcse-sm -falign-functions=32 -falign-jumps=32 -falign-loops=32
# GCC 14 generates better Zicond/bit-manipulation code
GCC14="riscv64-linux-gnu-gcc-14 -fno-pic -no-pie -fno-stack-protector -Wl,--build-id=none -Wl,--no-warn-rwx-segments -march=$MARCH -mabi=lp64d -mcmodel=medany -ffreestanding -fno-builtin-printf -nostdlib -static -Wl,--no-warn-rwx-segments -Icommon -Tcommon/link.ld common/crt0.S"
cm14(){ local n=$1 it=$2; shift 2; $GCC14 -DITERATIONS=$it "-DFLAGS_STR=\"$*\"" -Icoremark "$@" $CMSRC common/rt.c -o $OUT/$n || echo "FAIL $n"; }
for it in 8 40; do cm14 cm14_$it $it -O3 -funroll-all-loops -finline-limit=1000; done
# Embench-IoT 2.0 (not bundled: point EMBENCH at a checkout)
EMB=${EMBENCH:-../ext/embench}
if [ -d $EMB/src ]; then for d in $EMB/src/*/; do n=$(basename $d)
  $GCC14 -O2 -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -isystem $PICO -DGLOBAL_SCALE_FACTOR=1 -DWARMUP_HEAT=1 -DHAVE_BOARDSUPPORT_H -Iembench -I$EMB/support -I$d $d/*.c $EMB/support/main.c $EMB/support/beebsc.c embench/board.c common/rt.c  -lgcc -o $OUT/emb_$n 2> /tmp/emb_$n.err || { echo "FAIL emb_$n"; grep -E "error|undefined" /tmp/emb_$n.err | head -3; }
done; fi
