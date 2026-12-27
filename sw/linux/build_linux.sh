#!/bin/bash
# Builds BusyBox, Linux 6.12.10 (with an initramfs) and OpenSBI 1.6 into one ELF image: build/linux.elf
# needs: scripts/fetch_ext.sh linux, riscv64-linux-gnu-gcc, dtc
cd $(dirname $0); HERE=$(pwd); ROOT=$(cd ../..; pwd); EXT=$ROOT/ext; X=riscv64-linux-gnu-; J=-j$(nproc); mkdir -p $ROOT/build
[ -x $EXT/busybox/busybox ] || { cp busybox.config $EXT/busybox/.config; make -s -C $EXT/busybox $J ARCH=riscv CROSS_COMPILE=$X busybox || exit 1; }
sed "s#@EXT@#$EXT#; s#@HERE@#$HERE#" initramfs.list > $ROOT/build/initramfs.list
sed "s#@ROOT@#$ROOT#" kernel.config > $EXT/linux/.config
make -s -C $EXT/linux ARCH=riscv CROSS_COMPILE=$X olddefconfig && make -s -C $EXT/linux $J ARCH=riscv CROSS_COMPILE=$X Image || exit 1
dtc -q -O dtb -o $ROOT/build/asura.dtb asura.dts
make -s -C $EXT/opensbi $J PLATFORM=generic CROSS_COMPILE=$X FW_PAYLOAD=y FW_PAYLOAD_PATH=$EXT/linux/arch/riscv/boot/Image FW_FDT_PATH=$ROOT/build/asura.dtb FW_TEXT_START=0x80000000 FW_JUMP=n FW_DYNAMIC=n || exit 1
cp $EXT/opensbi/build/platform/generic/firmware/fw_payload.elf $ROOT/build/linux.elf && echo "built build/linux.elf"
