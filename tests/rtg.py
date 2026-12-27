#!/usr/bin/env python3
"""Random test generator for lock-step checking.
usage: rtg.py seed out.S [--n blocks] [--vm] [--irq] [--loop]
Programs mix ALU/bit-manipulation/mul/div/FP/memory/atomic/CSR instructions, unpredictable branches,
loops, calls, indirect jumps, accesses across lines and pages, protected memory regions, self-inflicted traps, and (optionally) Sv39 translation and timer interrupts.
--loop: longer loops full of spills and reloads, which train (and then mislead) the memory predictors."""
import random, sys
a = sys.argv; seed = int(a[1]); out = a[2]
n = int(a[a.index('--n')+1]) if '--n' in a else 30 if '--loop' in a else 60
vm = '--vm' in a; irq = '--irq' in a; loopy = '--loop' in a; nocyc = '--nocycle' in a      # --nocycle: no reads of the cycle counter (for comparisons with other simulators)
R = random.Random(seed)
L = []
def e(s): L.append('  ' + s)
def lab(s): L.append(s + ':')
XR = [5,6,7,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,28,29]
def x(): return f'x{R.choice(XR)}'
def xs(): return f'x{R.choice(XR + [0])}'
def f(): return f'f{R.randrange(32)}'
uid = [0]
def new(p):
    uid[0] += 1; return f'{p}{uid[0]}'
RM = ['', '', '', ', rne', ', rtz', ', rdn', ', rup', ', rmm', ', dyn']
profile = R.choice(['mix', 'mix', 'mem', 'mem', 'fp', 'branch', 'alu', 'atomic'])
W = {'mix': dict(alu=30, bit=12, mul=5, div=2, mem=22, fp=10, amo=2, csr=1, br=8, trap=1, cj=2),
     'mem': dict(alu=15, bit=3, mul=2, div=1, mem=60, fp=3, amo=3, csr=0.3, br=6, trap=0.5, cj=1),
     'fp': dict(alu=8, bit=2, mul=1, div=1, mem=12, fp=60, amo=0.5, csr=2, br=4, trap=0.3, cj=1),
     'branch': dict(alu=25, bit=5, mul=2, div=1, mem=12, fp=2, amo=0.3, csr=0.2, br=40, trap=0.3, cj=8),
     'alu': dict(alu=50, bit=30, mul=10, div=4, mem=4, fp=0, amo=0, csr=0.1, br=4, trap=0.1, cj=1),
     'atomic': dict(alu=15, bit=3, mul=2, div=1, mem=30, fp=2, amo=25, csr=1, br=4, trap=0.5, cj=1)}[profile]
kinds = list(W); wts = [W[k] for k in kinds]

def alu():
    r = R.random()
    if r < .4:
        op = R.choice(['add','sub','sll','slt','sltu','xor','srl','sra','or','and','addw','subw','sllw','srlw','sraw'])
        e(f'{op} {x()}, {xs()}, {xs()}')
    elif r < .75:
        op = R.choice(['addi','slti','sltiu','xori','ori','andi','addiw'])
        e(f'{op} {x()}, {xs()}, {R.choice([R.randrange(-2048,2048), R.randrange(-8,8), 0])}')
    elif r < .85: e(f'{R.choice(["slli","srli","srai"])} {x()}, {x()}, {R.randrange(64)}')
    elif r < .9: e(f'{R.choice(["slliw","srliw","sraiw"])} {x()}, {x()}, {R.randrange(32)}')
    elif r < .95: e(f'mv {x()}, {xs()}')
    elif r < .97: e(f'lui {x()}, {R.randrange(1<<20)}')
    elif r < .98: e(f'auipc {x()}, {R.randrange(1<<20)}')
    else: e(f'li {x()}, {R.choice([0,1,-1,2**63-1,-2**63,2**31-1,-2**31,R.getrandbits(64)-2**63])}')
def bit():
    r = R.random()
    if r < .55: e(f'{R.choice("andn orn xnor min max minu maxu rol ror rolw rorw sh1add sh2add sh3add add.uw sh1add.uw sh2add.uw sh3add.uw bclr bset binv bext clmul clmulh clmulr czero.eqz czero.nez".split())} {x()}, {xs()}, {xs()}')
    elif r < .8: e(f'{R.choice("clz ctz cpop clzw ctzw cpopw sext.b sext.h zext.h orc.b rev8".split())} {x()}, {x()}')
    else:
        op = R.choice("rori bclri bseti binvi bexti slli.uw roriw".split()); e(f'{op} {x()}, {x()}, {R.randrange(32 if op.endswith("w") and op!="slli.uw" else 64)}')
def mul(): e(f'{R.choice(["mul","mulh","mulhsu","mulhu","mulw"])} {x()}, {xs()}, {xs()}')
def div():
    if R.random() < .3: e(f'andi x30, {x()}, 15'); e(f'{R.choice(["div","divu","rem","remu","divw","divuw","remw","remuw"])} {x()}, {x()}, x30')
    else: e(f'{R.choice(["div","divu","rem","remu","divw","divuw","remw","remuw"])} {x()}, {xs()}, {xs()}')
    if R.random() < .5:                          # the same operands again: the divider reuses its last result
        a, b = R.sample(XR, 2); d = R.choice([q for q in XR if q not in (a, b)])
        for o in R.choices(['div', 'rem', 'divu', 'remu', 'divw', 'remw', 'divuw', 'remuw'], [5, 5, 3, 3, 3, 3, 2, 2], k=R.randrange(2, 5)): e(f'{o} x{d}, x{a}, x{b}')
LD = {1: ['lb','lbu'], 2: ['lh','lhu'], 4: ['lw','lwu'], 8: ['ld']}; ST = {1:'sb',2:'sh',4:'sw',8:'sd'}
def one_mem(base, lim, store=None):
    sz = R.choice([1,2,4,8,8,8]); off = R.randrange(0, lim)
    if R.random() < .93: off &= ~(sz-1)
    st = R.random() < .45 if store is None else store
    if R.random() < .15 and sz >= 4:
        s = 'd' if sz == 8 else 'w'
        e(f'fs{s} {f()}, {off}({base})' if st else f'fl{s} {f()}, {off}({base})')
    else: e(f'{ST[sz]} {xs()}, {off}({base})' if st else f'{R.choice(LD[sz])} {x()}, {off}({base})')
def cross():
    # accesses that straddle a cache line or a page, mixed with ordinary ones to the same place
    if R.random() < .6: o = 64 * R.randrange(1, 60)
    else: o = 4096 * R.randrange(1, 511)
    e(f'li x30, {o}'); e(f'add x30, x30, {R.choice(["x8", "x8", "x9"])}')
    for _ in range(R.randrange(1, 5)):
        sz = R.choice([2, 4, 8, 8]); d = -R.randrange(1, sz) if R.random() < .7 else R.randrange(-12, 9)
        if R.random() < .15 and sz >= 4: s = 'd' if sz == 8 else 'w'; e(f'{R.choice(["fs", "fl"])}{s} {f()}, {d}(x30)')
        elif R.random() < .45: e(f'{ST[sz]} {xs()}, {d}(x30)')
        else: e(f'{R.choice(LD[sz])} {x()}, {d}(x30)')
def mem():
    if R.random() < .12: return cross()
    r = R.random()
    if r < .35:                                  # small window: lots of forwarding and conflicts
        for _ in range(R.randrange(1, 6)): one_mem('x8', R.choice([16, 32, 64, 256]))
    elif r < .7:                                 # data-dependent address
        m = R.choice([0x38, 0x78, 0x1f8, 0x7f8])
        e(f'andi x30, {x()}, {m}')
        if R.random() < .25: e(f'{R.choice(["mul","div"])} x31, {x()}, {x()}'); e('and x31, x31, x0'); e('add x30, x30, x31')    # late address
        e(f'add x30, x30, x{R.choice([8,8,9])}')
        for _ in range(R.randrange(1, 5)):
            if R.random() < .5: one_mem('x30', R.choice([8, 16, 64]))
            else: one_mem('x8', R.choice([64, 256, 1024]))
    elif r < .85:                                # wide range: cache misses and evictions
        e(f'li x30, {R.choice([0x7fff8, 0xfff8, 0x3f000, 0x1fff8])}'); e(f'and x30, x30, {x()}'); e('add x30, x30, x9')
        for _ in range(R.randrange(1, 4)): one_mem('x30', R.choice([8, 64, 2040]))
    elif r < .92:                                # store then immediate narrow/wide reload
        o = R.randrange(0, 256) & ~7; e(f'sd {x()}, {o}(x8)'); e(f'{R.choice(["sb","sh","sw"])} {x()}, {o + R.choice([0,4])}(x8)'); e(f'ld {x()}, {o}(x8)')
    else:
        b = R.choice(['x8', 'x9']); st = R.random() < .5; o = R.randrange(0, 1024) & ~7
        for k in range(R.randrange(4, 12)): e(f'{"sd" if st else "ld"} {x()}, {o + 8*k}({b})')
def fp():
    s = R.choice(['s', 'd']); r = R.random(); rm = R.choice(RM)
    if r < .3: e(f'{R.choice(["fadd","fsub","fmul"])}.{s} {f()}, {f()}, {f()}{rm}')
    elif r < .5: e(f'{R.choice(["fmadd","fmsub","fnmadd","fnmsub"])}.{s} {f()}, {f()}, {f()}, {f()}{rm}')
    elif r < .55: e(f'fdiv.{s} {f()}, {f()}, {f()}{rm}')
    elif r < .58: e(f'fsqrt.{s} {f()}, {f()}{rm}')
    elif r < .68: e(f'{R.choice(["fsgnj","fsgnjn","fsgnjx","fmin","fmax"])}.{s} {f()}, {f()}, {f()}')
    elif r < .75: e(f'{R.choice(["feq","flt","fle"])}.{s} {x()}, {f()}, {f()}')
    elif r < .78: e(f'fclass.{s} {x()}, {f()}')
    elif r < .84: e(f'fcvt.{R.choice(["w","wu","l","lu"])}.{s} {x()}, {f()}{rm}')
    elif r < .9:  e(f'fcvt.{s}.{R.choice(["w","wu","l","lu"])} {f()}, {xs()}{rm if s=="s" else ""}')
    elif r < .93: e('fcvt.s.d ' + f'{f()}, {f()}{rm}')
    elif r < .95: e(f'fcvt.d.s {f()}, {f()}')
    elif r < .97: e(f'fmv.{"d" if s=="d" else "w"}.x {f()}, {x()}')
    elif r < .985: e(f'fmv.x.{"d" if s=="d" else "w"} {x()}, {f()}')
    else: e(f'fmv.d {f()}, {f()}')
def amo():
    w = R.choice(['w', 'd']); m = 0x38 if w == 'd' else 0x3c
    e(f'andi x30, {x()}, {m}'); e('add x30, x30, x8')
    aq = R.choice(['', '.aq', '.rl', '.aqrl'])
    if R.random() < .75: e(f'amo{R.choice("add swap xor or and min max minu maxu".split())}.{w}{aq} {R.choice([x(), "x0"])}, {xs()}, (x30)')
    else:
        e(f'lr.{w}{aq} {x()}, (x30)')
        if R.random() < .3: alu()
        if R.random() < .2: e(f'sd {x()}, 0(x8)')
        e(f'sc.{w}{aq} {x()}, {x()}, (x30)')
    if R.random() < .5: one_mem('x8', 64)
def csr():
    r = R.random()
    if r < .25: e(f'csrr {x()}, fflags')
    elif r < .4: e(f'csrwi frm, {R.randrange(5)}')
    elif r < .5: e(f'csrrw {x()}, fcsr, x0')
    elif r < .6: e(f'csrr {x()}, {"fcsr" if nocyc else "instret"}')
    elif r < .7 and not vm: e(f'csrrw {x()}, sscratch, {x()}')
    elif r < .8: e('fence')
    elif r < .85: e('fence.i')
    elif r < .95: e(f'csrrs {x()}, fcsr, x0')
    else: e(f'csrr {x()}, {"fcsr" if nocyc else "cycle"}')
def cond(t):
    r = R.random()
    if r < .7: e(f'{R.choice(["beq","bne","blt","bge","bltu","bgeu"])} {xs()}, {xs()}, {t}')
    else: e(f'andi x30, {x()}, {R.choice([1,2,3,4,8])}'); e(f'{R.choice(["beqz","bnez"])} x30, {t}')
def br():
    r = R.random()
    if r < .75:
        t = new('L'); cond(t)
        for _ in range(R.randrange(0, 6)): simple()
        if R.random() < .3:
            u = new('L'); e(f'j {u}'); lab(t)
            for _ in range(R.randrange(0, 4)): simple()
            lab(u)
        else: lab(t)
    elif r < .9: e(f'call fn{R.randrange(6)}')
    else:
        k = R.choice([2, 4, 8]); t = new('T'); d = new('L')
        e(f'andi x30, {x()}, {k-1}'); e(f'la x31, {t}'); e('sh3add x30, x30, x31'); e('ld x30, 0(x30)'); e('jr x30')
        L.append(f'  .section .data\n  .balign 8\n{t}:' + ''.join(f'\n  .dword {t}_{i}' for i in range(k)) + '\n  .text')
        for i in range(k):
            lab(f'{t}_{i}')
            for _ in range(R.randrange(0, 3)): simple()
            if R.random() < .8: e(f'j {d}')
        lab(d)
def trap():
    r = R.random()
    if r < .3: e('ecall')
    elif r < .5: e('.word 0xffffffff')
    elif r < .6: e('.half 0x0000')
    elif r < .8: e(f'{R.choice(["ld","lw","lh"])} {x()}, {R.choice([63, 61+0, 127, 191])}(x8)')      # may cross a line
    elif r < .9: e(f'sd {x()}, {R.choice([60, 125, 190])}(x8)')
    elif vm: e(f'li x30, {R.choice([0x7000000000, 0x4000000000, 0x5000000000])}'); e(f'{R.choice(["ld","sd"])} {x()}, 0(x30)')
    else: e('li x30, 0x50000000'); e(f'{R.choice(["ld","sd"])} {x()}, 0(x30)')
def cj():
    for _ in range(R.randrange(1, 4)):
        t = new('L'); e(f'j {t}')
        if R.random() < .5: e('.half 0x0001')
        lab(t)
def simple(): R.choices([alu, bit, mul, mem, fp], [40, 15, 5, 25, 15 if W['fp'] else 0])[0]()
def spill_loop():
    # registers are stored to fixed slots, overwritten, and reloaded; now and then the slot, the width or the path changes
    c = R.choice(['x26', 'x27']); t = new('B'); base = R.choice(['x8', 'x9'])
    slots = [8 * k for k in R.sample(range(0, 200), R.randrange(2, 7))]; fps = [R.random() < .2 for _ in slots]; szs = [R.choice([8, 8, 8, 4, 4, 2, 1]) for _ in slots]
    late = R.random() < .3
    e(f'li {c}, {R.choice([10, 14, 20, 40, 60])}'); lab(t)
    for _ in range(R.randrange(3, 10)):
        r = R.random(); k = R.randrange(len(slots)); o = slots[k]; sz = szs[k]
        if r < .30:                              # spill, clobber, reload
            v = x()
            if fps[k]: g = f(); e(f'fsd {g}, {o}({base})')
            else: e(f'{ST[sz]} {v}, {o}({base})')
            for _ in range(R.randrange(0, 4)): simple() if R.random() < .4 else alu()
            if R.random() < .6 and not fps[k]: e(f'addi {v}, {xs()}, {R.randrange(-9, 9)}')
            if R.random() < .3:
                u = new('L'); cond(u)
                for _ in range(R.randrange(1, 4)): alu()
                lab(u)
            if fps[k]: e(f'fld {f()}, {o}({base})')
            else: e(f'{LD[sz][0]} {x()}, {o}({base})')
        elif r < .55:
            if fps[k]: e(f'fld {f()}, {o}({base})')
            else: e(f'{R.choice(LD[sz])} {x()}, {o}({base})')
        elif r < .7:
            if fps[k]: e(f'fsd {f()}, {o}({base})')
            else: e(f'{ST[sz]} {xs()}, {o}({base})')
        elif r < .78:                            # sometimes another store lands on the slot
            e(f'andi x30, {x()}, 8'); e(f'add x30, x30, {base}'); e(f'{ST[R.choice([1, 4, 8])]} {x()}, {o & ~7}(x30)')
        elif r < .86: e(f'mv {x()}, {x()}')
        elif r < .93: br()
        else: simple()
    if late: e(f'{R.choice(["mul", "div"])} x31, {x()}, {x()}'); e('andi x31, x31, 0'); e(f'add {base}, {base}, x31')
    e(f'addi {c}, {c}, -1'); d = new('X'); e(f'beqz {c}, {d}'); e(f'j {t}'); lab(d)
fn = dict(alu=alu, bit=bit, mul=mul, div=div, mem=mem, fp=fp, amo=amo, csr=csr, br=br, trap=trap, cj=cj)
def block():
    if loopy and R.random() < .7: return spill_loop()
    k = R.random()
    if k < .3:                                   # loop
        c = R.choice(['x26', 'x27']); t = new('B'); e(f'li {c}, {R.choice([2, 3, 5, 10, 30])}'); lab(t)
        for _ in range(R.randrange(2, 14)): fn[R.choices(kinds, wts)[0]]()
        e(f'addi {c}, {c}, -1'); d = new('X'); e(f'beqz {c}, {d}'); e(f'j {t}'); lab(d)
    else:
        for _ in range(R.randrange(3, 16)): fn[R.choices(kinds, wts)[0]]()

print_sp = [0, 0x8000000000000000, 0x3FF0000000000000, 0xBFF0000000000000, 0x7FF0000000000000, 0xFFF0000000000000, 0x7FF8000000000000, 0x7FF0000000000001,
            1, 0x000FFFFFFFFFFFFF, 0x0010000000000000, 0x7FEFFFFFFFFFFFFF, 0xFFFFFFFF3F800000, 0xFFFFFFFF7F800000, 0xFFFFFFFF7FC00000, 0xFFFFFFFF7F800001,
            0xFFFFFFFF00000001, 0xFFFFFFFF007FFFFF, 0xFFFFFFFF00800000, 0xFFFFFFFF7F7FFFFF, 0xFFFFFFFF80000000, 0xFFFFFFFFBF800000]
def fval():
    r = R.random()
    if r < .4: return R.choice(print_sp)
    if r < .7: return (R.getrandbits(1) << 63) | ((1023 + R.randrange(-60, 60)) << 52) | R.getrandbits(52)
    if r < .95: return 0xFFFFFFFF00000000 | (R.getrandbits(1) << 31) | ((127 + R.randrange(-30, 30)) << 23) | R.getrandbits(23)
    return R.getrandbits(64)

L.append(f'# seed {seed} profile {profile} vm={vm} irq={irq}\n  .text\n  .globl _start\n_start:')
e('la x30, trap_entry'); e('csrw mtvec, x30'); e('li x30, 0x6000'); e('csrs mstatus, x30'); e('la x30, tsave'); e('csrw mscratch, x30'); e('li x30, 7'); e('csrw mcounteren, x30')
# physical memory protection: a few restricted regions inside the data area, everything else open
if vm or R.random() < .8:
    cf = [0] * 16; k = 0
    e('csrw pmpcfg0, x0'); e('csrw pmpaddr0, x0'); e('csrw pmpaddr1, x0'); e('csrw pmpaddr2, x0')
    for _ in range(R.randrange(0, 4)):
        perm = R.choice([0, 1, 1, 3, 4, 5, 7]) | (0x80 if R.random() < .3 else 0); pg = R.randrange(1, 510)
        if R.random() < .6:
            e(f'la x30, data + {4096 * pg}'); e('srli x30, x30, 2')
            if R.random() < .4: e(f'ori x30, x30, {R.choice([0x1ff, 0x155])}')
            else: e('li x31, -0x401'); e('and x30, x30, x31'); e('li x31, 0x3ff'); e('or x30, x30, x31'); e(f'li x31, 0x200'); e('xor x30, x30, x31') if R.random() < .5 else None
            e(f'csrw pmpaddr{k}, x30'); cf[k] = perm | 0x18; k += 1
        else:
            e(f'la x30, data + {4096 * pg}'); e('srli x30, x30, 2'); e(f'csrw pmpaddr{k}, x30'); k += 1
            e(f'li x31, {0x400 * R.randrange(0, 9)}'); e('add x30, x30, x31'); e(f'csrw pmpaddr{k}, x30'); cf[k] = perm | 8; k += 1
    e('li x30, -1'); e('csrw pmpaddr15, x30'); cf[15] = 0x1F
    e(f'li x30, {sum(c << (8*i) for i, c in enumerate(cf[8:])) - (1 << 64 if cf[15] & 0x80 else 0)}'); e('csrw pmpcfg2, x30')
    v = sum(c << (8*i) for i, c in enumerate(cf[:8])); e(f'li x30, {v - (1 << 64) if v >> 63 else v}'); e('csrw pmpcfg0, x30')
    e('sfence.vma'); e('csrr x30, pmpcfg0'); e('csrr x30, pmpaddr0'); e('csrr x30, pmpaddr1'); e('csrr x30, pmpaddr2')
    if not vm and R.random() < .3: e(f'li x30, {R.choice([0x20000, 0x20800])}'); e('li x31, 0x1800'); e('csrc mstatus, x31'); e('csrs mstatus, x30')     # MPRV: data accesses with U or S rights
if vm:
    # root[2] -> 1 GiB identity page for the text (S) ; VA 0x40000000 -> 4 KiB pages of the data area (through l2/l1 tables); one 2 MiB page at 0x60000000
    e('la x5, pt_root'); e('li x6, 0x20000000 | 0xCF'); e('sd x6, 16(x5)')
    e('la x7, pt_l1'); e('srli x6, x7, 2'); e('ori x6, x6, 1'); e('sd x6, 8(x5)')
    e('la x10, pt_l0'); e('srli x6, x10, 2'); e('ori x6, x6, 1'); e('sd x6, 0(x7)')
    e('la x11, data'); e('srli x11, x11, 2'); e('ori x11, x11, 0xC7'); e('li x12, 512'); lab('ptl'); e('sd x11, 0(x10)'); e('addi x10, x10, 8'); e('addi x11, x11, 0x400'); e('addi x12, x12, -1'); e('bnez x12, ptl')
    e('li x6, (0x88000000 >> 2) | 0xC7'); e('li x5, 0x800'); e('add x7, x7, x5'); e('sd x6, 0(x7)')
    for _ in range(R.randrange(4)):               # holes: some data pages fault
        e(f'la x10, pt_l0 + {8 * R.randrange(16, 512)}'); e(f'li x6, {R.choice([0, 0])}'); e('sd x6, 0(x10)')
    e('la x5, pt_root'); e('srli x5, x5, 12'); e('li x6, 8 << 60'); e('or x5, x5, x6'); e('csrw satp, x5'); e('sfence.vma')
    e('li x8, 0x40000000'); e(f'li x9, {R.choice([0x40000000, 0x40010000, 0x60000000])}'); e('li x30, 0x1800'); e('csrc mstatus, x30'); e('li x30, 0x800'); e('csrs mstatus, x30')
    e('la x30, body'); e('csrw mepc, x30')
else: e('la x8, data'); e(f'la x9, data + {R.choice([0, 0x1000, 0x10000, 0x40000])}')
if irq: e('li x30, 0x80'); e('csrs mie, x30'); e('li x30, 0x02004000'); e('li x31, 20'); e('sd x31, 0(x30)'); e('li x30, 0x88' if not vm else 'li x30, 0x80'); e('csrs mstatus, x30')
e('la x30, fpinit')
for i in range(32): e(f'fld f{i}, {8*i}(x30)')
for r in XR: e(f'li x{r}, {R.choice([R.getrandbits(64) - 2**63, R.getrandbits(32), R.randrange(-64, 64)])}')
if vm: e('mret')
lab('body')
for _ in range(n): block()
e('li x30, 0x10000F00'); e('j finish')
for i in range(6):
    lab(f'fn{i}')
    if i and R.random() < .5:
        e(f'mv x{3 if i%2 else 4}, x1'); e(f'call fn{0}'); e(f'mv x1, x{3 if i%2 else 4}')
    for _ in range(R.randrange(1, 8)): simple()
    e('ret')
L.append('''
  .balign 4
finish:
  li x5, 0x1234; la x30, fin; csrw mtvec, x30     # from S-mode this traps as an illegal instruction: the handler finishes
  .balign 4
fin: la x30, tsave; li x5, 0x10000F00; sw x0, 0(x5); fence; 1: j 1b
  .balign 4
trap_entry:
  csrrw x31, mscratch, x31       # note: x31 is a scratch register of the generator
  sd x5, 0(x31); sd x6, 8(x31); sd x7, 16(x31)
  csrr x5, mcause
  bltz x5, 5f
  csrr x6, mepc
  csrr x7, mtval
  li x30, 2; bne x5, x30, 2f
  li x30, 0x1234; ld x7, 0(x31); beq x7, x30, fin2
2: li x30, 12; beq x5, x30, fin2
  li x30, 1; beq x5, x30, fin2
  lhu x7, 0(x6); andi x7, x7, 3; li x30, 3; addi x6, x6, 2; bne x7, x30, 3f; addi x6, x6, 2
3: csrw mepc, x6
4: ld x5, 0(x31); ld x6, 8(x31); ld x7, 16(x31)
  csrrw x31, mscratch, x31
  mret
# the time to the next interrupt varies, so that even an instruction that needs long page-table walks finishes some day
5: ld x7, 24(x31); addi x7, x7, 1; sd x7, 24(x31); andi x7, x7, 7
  li x5, 0x0200BFF8; ld x6, 0(x5); addi x6, x6, %d; add x6, x6, x7; li x5, 0x02004000; sd x6, 0(x5); fence; j 4b
fin2: li x5, 0x10000F00; sw x0, 0(x5); fence; 1: j 1b
  .data
  .balign 8
tsave: .fill 8, 8, 0
fpinit:''' % R.choice([2, 5, 9, 20]))
for i in range(32): L.append(f'  .dword {fval():#x}')
L.append('  .balign 4096\npt_root: .fill 512, 8, 0\npt_l1: .fill 512, 8, 0\npt_l0: .fill 512, 8, 0\n  .balign 4096\ndata:')
for i in range(256): L.append(f'  .dword {fval() if R.random() < .3 else R.getrandbits(64):#x}')
L.append('  .fill 0x200000, 1, 0x5a')
open(out, 'w').write('\n'.join(L) + '\n')
