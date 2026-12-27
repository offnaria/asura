#!/bin/bash
# downloads third-party sources into ext/ : fetch_ext.sh [tests] [embench] [testfloat] [spike] [linux]
cd $(dirname $0)/..; mkdir -p ext; cd ext
get(){ [ -d $1 ] || { echo "fetching $1"; curl -sfL https://codeload.github.com/$2/tar.gz/$3 | tar xz && mv $(basename $2)-${3##*/}* $1 2>/dev/null || mv $(basename $2)-* $1; }; }
for w in ${@:-tests embench testfloat}; do case $w in
  tests)     get riscv-tests riscv-software-src/riscv-tests refs/heads/master; get riscv-test-env riscv/riscv-test-env refs/heads/master; rm -rf riscv-tests/env; cp -r riscv-test-env riscv-tests/env ;;
  embench)   get embench embench/embench-iot refs/heads/master; get coremark eembc/coremark refs/heads/main ;;
  testfloat) get testfloat ucb-bar/berkeley-testfloat-3 refs/heads/master; get softfloat ucb-bar/berkeley-softfloat-3 refs/heads/master
             mkdir -p softfloat/build/asura testfloat/build/asura; sed 's/^SPECIALIZE_TYPE.*/SPECIALIZE_TYPE ?= RISCV/' softfloat/build/Linux-x86_64-GCC/Makefile > softfloat/build/asura/Makefile; cp softfloat/build/Linux-x86_64-GCC/platform.h softfloat/build/asura/
             make -s -C softfloat/build/asura -j$(nproc); cp testfloat/build/Linux-x86_64-GCC/* testfloat/build/asura/
             make -s -C testfloat/build/asura -j$(nproc) testfloat_gen SOFTFLOAT_DIR=../../../softfloat PLATFORM=asura ;;
  spike)     get spike riscv-software-src/riscv-isa-sim refs/heads/master ;;
  linux)     get linux gregkh/linux refs/tags/v6.12.10; get opensbi riscv-software-src/opensbi refs/tags/v1.6; get busybox mirror/busybox refs/tags/1_36_1 ;;
esac; done
