#!/bin/bash
# writes the page's demo programs as assembly text (GCC output without debugging directives): web/make_programs.sh <out dir>
cd $(dirname $0)/../sw; O=$1; mkdir -p $O; T=$(mktemp -d); MARCH=rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei
CC=${RVCC:-riscv64-linux-gnu-gcc-14}; F="-S -fno-pic -no-pie -fno-stack-protector -march=$MARCH -mabi=lp64d -mcmodel=medany -ffreestanding -fno-builtin-printf -fno-asynchronous-unwind-tables -Icommon"
clean() { grep -v -E '^\s*(\.(cfi_|type|size|file|ident|attribute|option|local)|$)' | sed -E 's/^\s+/ /; s/\t/ /g; s/\s+#.*NOLINT.*$//'; }
{ echo "# ASURA demo page: start-up code and a small C runtime (printf, exit), GCC -O3"; grep -v '^#' common/crt0.S | clean; } > $O/crt0.txt
$CC $F -O3 -funroll-loops common/rt.c -o $T/rt.s; { echo "# ASURA demo page: runtime (printf, exit), written by GCC -O3 from sw/common/rt.c"; clean < $T/rt.s; } > $O/rt.txt
for p in pi mandel queens dijkstra sort matmul; do $CC $F -O3 -funroll-loops -Wno-builtin-declaration-mismatch demo/$p.c -o $T/$p.s; { echo "# ASURA demo page: written by GCC -O3 from sw/demo/$p.c"; clean < $T/$p.s; } > $O/$p.txt; done
i=0; { echo "# ASURA demo page: CoreMark (EEMBC, Apache License 2.0), 3 iterations, written by GCC -O3 -funroll-all-loops -finline-limit=1000"
for c in core_list_join core_main core_matrix core_state core_util core_portme; do $CC $F -DITERATIONS=3 '-DFLAGS_STR="-O3 -funroll-all-loops -finline-limit=1000"' -Icoremark -O3 -funroll-all-loops -finline-limit=1000 coremark/$c.c -o $T/$c.s; echo "#file $c"; clean < $T/$c.s; done; } > $O/coremark.txt
rm -r $T; ls -l $O | awk '{print $5,$9}'
