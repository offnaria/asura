#!/bin/bash
# builds official riscv-tests ELF files
ROOT=$(cd $(dirname $0)/../..; pwd); OUT=$ROOT/build/rvtests; mkdir -p $OUT
cd $ROOT/ext/riscv-tests/isa
GCC=riscv64-unknown-elf-gcc
OPTS="-static -mcmodel=medany -fvisibility=hidden -nostdlib -nostartfiles"
build(){ # group march envs
  local d=$1 march=$2; shift 2
  local tests=$(sed -n '/_sc_tests *=/,/^$/p' $d/Makefrag | sed 's/.*=//' | tr -d '\\' | tr -s ' \t\n' ' ')
  for t in $tests; do for e in "$@"; do
    if [ $e = p ]; then $GCC -march=$march -mabi=lp64 $OPTS -I../env/p -Imacros/scalar -T../env/p/link.ld $d/$t.S -o $OUT/$d-p-$t 2>/tmp/err.txt || { echo "FAIL $d-p-$t"; head -3 /tmp/err.txt; }
    else $GCC -march=$march -mabi=lp64 $OPTS -DENTROPY=0x$(echo $t | md5sum | cut -c 1-7) -std=gnu99 -O2 -I../env/v -isystem /usr/lib/picolibc/riscv64-unknown-elf/include -Imacros/scalar -T../env/v/link.ld ../env/v/entry.S ../env/v/*.c $d/$t.S -o $OUT/$d-v-$t 2>/tmp/err.txt || { echo "FAIL $d-v-$t"; head -3 /tmp/err.txt; }; fi
  done; done
}
M=rv64gc_zba_zbb_zbs_zbc_zicond_zcb_zicsr_zifencei
build rv64ui $M p v
build rv64um $M p v
build rv64ua $M p v
build rv64uc $M p v
build rv64uf $M p v
build rv64ud $M p v
build rv64uzba $M p v
build rv64uzbb $M p v
build rv64uzbs $M p v
build rv64uzbc $M p v
build rv64uzicond $M p v
build rv64uzcb $M p v
build rv64mi $M p
build rv64si $M p
