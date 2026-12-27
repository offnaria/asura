#!/bin/bash
# builds a deliberately tiny and over-eager configuration (build/stress/Vcore) and runs random programs on it:
# full queues, wrong guesses and rare races then happen all the time
cd $(dirname $0)/..; PROGS=none scripts/exp.sh stress "s/MR_TH = 5'd15/MR_TH = 5'd1/; s/k.c == 5'd31/k.c >= 5'd2/; s/int NMR   = 32/int NMR   = 6/; s/int NLF   = 32/int NLF   = 8/; s/IQ_ALU = 32/IQ_ALU = 8/; s/IQ_LD  = 80/IQ_LD  = 10/; s/NLDQ  = 128/NLDQ  = 32/; s/NROB  = 256/NROB  = 64/; s/IQ_STA = 16/IQ_STA = 6/; s/IQ_STD = 16/IQ_STD = 5/; s/IQ_FP  = 24/IQ_FP  = 8/; s/NCKPT = 64/NCKPT = 16/; s/NFTQ  = 64/NFTQ  = 16/; s/NIB   = 96/NIB   = 40/" >/dev/null
for f in "" "--vm" "--irq" "--vm --irq" "--loop" "--loop --vm" "--loop --irq" "--loop --vm --irq"; do echo "== $f"; SIM=./build/exp_stress/Vcore SHOW=4 ./tests/run_random.sh ${1:-1000} ${2:-40} $f 2>&1 | tail -5; done
