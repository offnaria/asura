# Bare-metal start-up code for the ASURA SoC (M-mode, FP on, single hart)
    .section .text.init
    .globl _start
_start:
    li   t0, 0x6000
    csrs mstatus, t0            # FS = dirty
    csrw fcsr, zero
    la   t0, trap_entry
    csrw mtvec, t0
    .option push
    .option norelax
    la   gp, __global_pointer$
    .option pop
    la   sp, __stack_top
    la   t0, __bss_start
    la   t1, __bss_end
1:  bgeu t0, t1, 2f
    sd   zero, 0(t0)
    addi t0, t0, 8
    j    1b
2:  li   a0, 0
    li   a1, 0
    call main
    call exit
3:  j 3b

    .align 2
trap_entry:
    csrr a0, mcause
    csrr a1, mepc
    csrr a2, mtval
    call unexpected_trap
4:  j 4b
