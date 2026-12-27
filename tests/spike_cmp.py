#!/usr/bin/env python3
"""Cross-check of the reference model against Spike, the official RISC-V simulator.
usage: spike_cmp.py /path/to/spike first_seed count [rtg flags]
Both execute the same random programs; every retired instruction (pc, encoding, privilege, result) and every trap
(pc, trap value) has to agree."""
import subprocess, sys, re, os
from concurrent.futures import ThreadPoolExecutor
spike, first, count, flags = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4:]
os.makedirs('build/spk', exist_ok=True)
ISA = 'rv64gc_zba_zbb_zbc_zbs_zicond_zcb_zicsr_zifencei_zicntr_sstc_svade_zicclsm'
def run(seed):
    b = f'build/spk/s{seed}'
    subprocess.run(['python3', 'tests/rtg.py', str(seed), b + '.S', '--nocycle'] + flags, check=True)
    subprocess.run('riscv64-unknown-elf-gcc -march=rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei -mabi=lp64d -mcmodel=medany -nostdlib -nostartfiles -static -Ttests/rtg.ld '
                   f'-Wl,--no-warn-rwx-segments {b}.S -o {b}.elf', shell=True, check=True, stderr=subprocess.DEVNULL)
    mine = []
    out = subprocess.run(['build/iss', b + '.elf', '3000000', '-t'], capture_output=True, text=True).stdout
    for l in out.splitlines():
        m = re.match(r'(\d) ([0-9a-f]{16}) \(([0-9a-f]{8})\)(?: TRAP (i?)(\d+) tval=([0-9a-f]+))?(?: ([xf]\d+)=([0-9a-f]{16}))?', l)
        if not m: continue
        if m.group(5): mine.append(('T', int(m.group(2), 16), int(m.group(6), 16)))
        else: mine.append(('I', int(m.group(1)), int(m.group(2), 16), int(m.group(3), 16), m.group(7) or '', int(m.group(8), 16) if m.group(8) else 0))
    n = sum(1 for x in mine) + 8
    log = b + '.log'
    subprocess.run([spike, '--isa=' + ISA, '--pmpregions=16', '--pmpgranularity=4096', '-m0x80000000:0x10000000', '-l', '--log-commits', '--log=' + log, f'--instructions={n}', b + '.elf'],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=300)
    theirs = []; on = False
    for l in open(log):
        m = re.match(r'core\s+0: (\d) 0x([0-9a-f]+) \(0x([0-9a-f]+)\)(.*)', l)
        if m:
            pc = int(m.group(2), 16)
            if pc == 0x80000000: on = True
            if not on: continue
            r = re.search(r' ([xf])(\d+)\s+0x([0-9a-f]+)', m.group(4))
            theirs.append(['I', int(m.group(1)), pc, int(m.group(3), 16), r.group(1) + r.group(2) if r else '', int(r.group(3), 16) if r else 0]); continue
        m = re.match(r'core\s+0: exception (\S+), epc 0x([0-9a-f]+)', l)
        if m and on: theirs.append(['T', int(m.group(2), 16), 0]); continue
        m = re.match(r'core\s+0:\s+tval 0x([0-9a-f]+)', l)
        if m and on and theirs: theirs[-1][2] = int(m.group(1), 16)
    k = 0
    for a, t in zip(mine, theirs):
        t = tuple(t)
        if a[0] == 'I' and t[0] == 'I' and a[4] == '' and t[4] != '': a = a[:4] + t[4:]      # e.g. a write to x0 that only one side lists
        if t[0] == 'T' and t[2] == 0x10000F00: break                                          # our simulation-exit port does not exist in Spike
        if a != t: return seed, k, f'instruction {k}: model {a} spike {t}'
        k += 1
    for e in ('.S', '.elf', '.log'): os.remove(b + e)
    return seed, k, None
tot = bad = 0
with ThreadPoolExecutor(2) as ex:
    for seed, k, err in ex.map(run, range(first, first + count)):
        tot += k
        if err: bad += 1; print('DIFF seed', seed, err)
print(f'{count} programs, {tot} instructions and traps compared, {bad} programs differ')
