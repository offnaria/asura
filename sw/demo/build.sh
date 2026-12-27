#!/bin/bash
# builds the demo programs of the web page into build/demo
cd $(dirname $0)/..; O=../build/demo; mkdir -p $O; MARCH=rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei
CC=${RVCC:-riscv64-linux-gnu-gcc-14}; F="-fno-pic -no-pie -fno-stack-protector -Wl,--build-id=none -Wl,--no-warn-rwx-segments -march=$MARCH -mabi=lp64d -mcmodel=medany -ffreestanding -fno-builtin-printf -nostdlib -static -Icommon -Tcommon/link.ld common/crt0.S"
for p in pi mandel queens dijkstra sort matmul; do $CC $F -O3 -funroll-loops -Wno-builtin-declaration-mismatch demo/$p.c common/rt.c -o $O/$p.elf -lgcc && riscv64-linux-gnu-strip $O/$p.elf || echo "FAIL $p"; done
CM="coremark/core_list_join.c coremark/core_main.c coremark/core_matrix.c coremark/core_state.c coremark/core_util.c coremark/core_portme.c"
$CC $F -DITERATIONS=3 '-DFLAGS_STR="-O3 -funroll-all-loops -finline-limit=1000"' -Icoremark -O3 -funroll-all-loops -finline-limit=1000 $CM common/rt.c -o $O/coremark.elf -lgcc && riscv64-linux-gnu-strip $O/coremark.elf
ls -la $O | awk '{print $5,$9}'
