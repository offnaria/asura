// Compares the page's assembler with GNU as + ld, byte by byte:  node web/asm_check.js            the page's demo programs (after web/make_page.sh)
//                                                                node web/asm_check.js --every    random operands for every instruction
const Asm = require('./asm.js'), fs = require('fs'), cp = require('child_process'), T = fs.mkdtempSync('/tmp/asmchk'), root = __dirname + '/..';
const sh = c => cp.execSync(c, { stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 1 << 28 }), PRE = process.env.CROSS || 'riscv64-linux-gnu-', MARCH = 'rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei';
// same section order for both sides: no string merging, one text section per file
const plain = s => s.replace(/^\s*\.section\s+\.s?rodata.*$/gm, '\t.section .rodata,"a",@progbits').replace(/^\s*\.section\s+\.text\.(startup|unlikely|exit).*$/gm, '\t.text').replace(/^\s*\.section\s+\.sdata.*$/gm, '\t.data').replace(/^\s*\.section\s+\.sbss.*$/gm, '\t.bss').replace(/^\s*(\.section \.rodata,.*|\.data|\.bss)$/gm, '\t$1\n\t.align 3');
function gnu(units) {
  const o = units.map((u, i) => { fs.writeFileSync(`${T}/${i}.s`, u.text); sh(`${PRE}as -march=${MARCH} -mabi=lp64d -mno-relax ${T}/${i}.s -o ${T}/${i}.o`); return `${T}/${i}.o`; });
  sh(`${PRE}ld --no-relax --no-warn-rwx-segments -T ${root}/sw/common/link.ld ${o.join(' ')} -o ${T}/a.elf`); sh(`${PRE}objcopy -O binary ${T}/a.elf ${T}/a.bin`); return new Uint8Array(fs.readFileSync(`${T}/a.bin`));
}
function compare(name, units) {
  const r = Asm.build(units, { far: true }); if (r.errors.length) { console.log(name, 'errors:', r.errors.slice(0, 8).map(e => `${e.unit}:${e.line} ${e.text}`)); return false; }
  const a = new Uint8Array(r.elf).slice(128), b = gnu(units); let i = 0; const n = Math.min(a.length, b.length); while (i < n && a[i] === b[i]) i++;
  if (i < n || Math.abs(a.length - b.length) > 63) { const q = i & ~1; console.log(`${name}: differs at +0x${q.toString(16)} (sizes ${a.length} ${b.length})`); fs.writeFileSync(`${T}/m.bin`, a); for (const f of ['m', 'a']) console.log(sh(`${PRE}objdump -D -b binary -m riscv:rv64 --adjust-vma=0x80000000 --start-address=0x${(0x80000000 + Math.max(0, q - 6)).toString(16)} --stop-address=0x${(0x80000000 + q + 14).toString(16)} ${T}/${f}.bin`).toString().split('\n').slice(7).join('\n')); return false; }
  console.log(`${name}: identical, ${n} bytes`); return true;
}
let ok = true;
if (process.argv[2] === '--every') {
  const x = 'zero ra sp gp tp t0 t1 t2 s0 s1 a0 a1 a2 a3 a4 a5 a6 a7 s2 s3 s4 s5 s6 s7 s8 s9 s10 s11 t3 t4 t5 t6'.split(' '), f = 'ft0 ft1 ft2 ft3 ft4 ft5 ft6 ft7 fs0 fs1 fa0 fa1 fa2 fa3 fa4 fa5 fa6 fa7 fs2 fs3 fs4 fs5 fs6 fs7 fs8 fs9 fs10 fs11 ft8 ft9 ft10 ft11'.split(' ');
  let s = 12345; const rnd = n => (s = (s * 1103515245 + 12345) % 2147483648, Math.floor(s / 2147483648 * n)), few = a => rnd(3) ? a[8 + rnd(8)] : a[rnd(32)];
  let last = 'a0'; const X = () => (last = rnd(4) ? few(x) : last), F = () => few(f), imm = () => [rnd(4096) - 2048, rnd(64) - 32, rnd(16) * 16 - 128, rnd(128) * 8, 0][rnd(5)], sh6 = () => rnd(64), sh5 = () => rnd(32), pick = a => a[rnd(a.length)];
  const L = [], each = (names, make) => { for (const n of names.split(' ')) for (let i = 0; i < 60; i++) L.push('\t' + n + ' ' + make()); }, same = () => { const r = X(); return `${r}, ${rnd(2) ? r : X()}`; };
  each('add sub sll slt sltu xor srl sra or and addw subw sllw srlw sraw mul mulh mulhsu mulhu div divu rem remu mulw divw divuw remw remuw sh1add sh2add sh3add add.uw sh1add.uw sh2add.uw sh3add.uw andn orn xnor max maxu min minu rol ror rolw rorw bclr bext binv bset clmul clmulr clmulh czero.eqz czero.nez sgt sgtu', () => `${same()}, ${X()}`);
  each('addi slti sltiu xori ori andi addiw', () => `${same()}, ${imm()}`); each('slli srli srai slli.uw rori bclri bexti binvi bseti', () => `${same()}, ${sh6()}`); each('slliw srliw sraiw roriw', () => `${same()}, ${sh5()}`);
  each('clz ctz cpop sext.b sext.h clzw ctzw cpopw orc.b rev8 zext.h mv not neg negw sext.w zext.b zext.w seqz snez sltz sgtz', same);
  each('lb lh lw ld lbu lhu lwu sb sh sw sd', () => `${X()}, ${imm()}(${rnd(3) ? X() : 'sp'})`); each('flw fld fsw fsd', () => `${F()}, ${imm()}(${rnd(3) ? X() : 'sp'})`);
  each('li', () => `${X()}, ${pick([imm(), rnd(2 ** 31) - 2 ** 30, (rnd(64) - 32) * 4096, (BigInt(rnd(2 ** 31)) << 20n) - BigInt(rnd(2 ** 31)) + 5000000000000n, 0x7ffff800, -2147483648, '0x8000000000000000', '-9223372036854775808', '0xfffffffffffff', '-0x123456789abc'])}`); each('lui auipc', () => `${X()}, ${rnd(1048576)}`);
  each('jr', X); each('jalr', () => pick([X(), `${imm() || 4}(${X()})`, `${X()}, ${imm() || 4}(${X()})`, `${X()}, ${X()}, ${imm() || 4}`]));   // GNU as keeps "jalr 0(rs)" long
  for (const t of ['s', 'd']) {
    each(`fadd.${t} fsub.${t} fmul.${t} fdiv.${t}`, () => `${F()}, ${F()}, ${F()}${pick(['', '', ', rtz', ', rup'])}`); each(`fsgnj.${t} fsgnjn.${t} fsgnjx.${t} fmin.${t} fmax.${t}`, () => `${F()}, ${F()}, ${F()}`); each(`feq.${t} flt.${t} fle.${t} fgt.${t} fge.${t}`, () => `${X()}, ${F()}, ${F()}`);
    each(`fmadd.${t} fmsub.${t} fnmadd.${t} fnmsub.${t}`, () => `${F()}, ${F()}, ${F()}, ${F()}${pick(['', ', rdn'])}`); each(`fmv.${t} fneg.${t} fabs.${t}`, () => `${F()}, ${F()}`); each(`fsqrt.${t}`, () => `${F()}, ${F()}`); each(`fclass.${t}`, () => `${X()}, ${F()}`);
    each(`fcvt.w.${t} fcvt.wu.${t} fcvt.l.${t} fcvt.lu.${t}`, () => `${X()}, ${F()}${pick(['', ', rtz'])}`); each(`fcvt.${t}.w fcvt.${t}.wu fcvt.${t}.l fcvt.${t}.lu`, () => `${F()}, ${X()}`);
  }
  each('fcvt.s.d fcvt.d.s', () => `${F()}, ${F()}`); each('fmv.x.w fmv.x.d', () => `${X()}, ${F()}`); each('fmv.w.x fmv.d.x', () => `${F()}, ${X()}`);
  for (const w of ['w', 'd']) { each(`lr.${w} lr.${w}.aq lr.${w}.aqrl`, () => `${X()}, (${X()})`); each(['sc', 'amoswap', 'amoadd', 'amoxor', 'amoand', 'amoor', 'amomin', 'amomax', 'amominu', 'amomaxu'].map(n => `${n}.${w} ${n}.${w}.aqrl`).join(' '), () => `${X()}, ${X()}, (${X()})`); }
  each('csrrw csrrs csrrc', () => `${X()}, ${pick(['mstatus', 'fcsr', 'mcycle', 'sepc', '0x7c0'])}, ${X()}`); each('csrrwi csrrsi csrrci', () => `${X()}, ${pick(['mie', 'frm', 'satp'])}, ${sh5()}`); each('csrr', () => `${X()}, ${pick(['mcycle', 'mhartid', 'instret'])}`); each('csrw csrs csrc', () => `mtvec, ${X()}`); each('csrwi csrsi csrci', () => `fflags, ${sh5()}`); each('rdcycle rdtime rdinstret', X);
  L.push('\tecall', '\tebreak', '\tmret', '\tsret', '\twfi', '\tfence', '\tfence.i', '\tfence rw, w', '\tfence iorw, r', '\tnop', '\tret', '\tsfence.vma');
  // branches and jumps at every distance around the limits of the short forms
  for (let i = 0; i < 900; i++) { L.push(`b${i}:`); L.push('\t' + pick([`beqz ${X()}, b${rnd(900)}`, `bnez ${X()}, b${Math.min(899, i + rnd(90))}`, `beq ${X()}, zero, b${Math.max(0, i - rnd(90))}`, `bltu ${X()}, ${X()}, b${rnd(900)}`, `ble ${X()}, ${X()}, b${rnd(900)}`, `bgez ${X()}, b${rnd(900)}`, `j b${rnd(900)}`, `j b${Math.min(899, i + rnd(300))}`, `jal b${rnd(900)}`, `call b${rnd(900)}`, `tail b${rnd(900)}`, `la ${X().replace('zero', 't1')}, b${rnd(900)}`, `addi ${X()}, ${X()}, 1`, `ld ${X().replace('zero', 't1')}, b${rnd(900)}`, `sd a1, b${rnd(900)}, t0`, `fld ${F()}, b${rnd(900)}, ${X().replace('zero', 't1')}`, `1: bnez ${X()}, 1b`, `bnez a0, 1f\n1:\tnop`])); }
  L.push('\t.align 4', '\tnop', '\t.data', '\t.align 3', 'd0: .word 1, -2, 0x7fffffff, d1 - d0', '\t.half 5, \'A\'', '\t.byte 1, 2, 3', '\t.align 3', 'd1: .dword d0 + 8, b0, (3 + 4) * 5 << 2', '\t.string "a\\n\\"q\\" \\101 \\x41 , # not a comment"  # a comment', '\t.asciz "日本語"', '\t.bss', '\t.align 4', 'z0: .zero 100', '\t.set z1, z0 + 8', '\t.text', '\tla a0, z1', '\t.align 4');
  ok = compare('every instruction', [{ name: 'every', text: '\t.text\n\t.globl _start\n_start:\n' + L.join('\n') + '\n' }]); console.log(L.length, 'lines');
} else {                                  // the page's own programs, as web/make_page.sh wrote them
  const D = root + '/build/page/demo/', rd = n => plain(fs.readFileSync(D + n + '.txt', 'utf8'));
  for (const p of fs.readdirSync(D).map(f => f.replace('.txt', '')).filter(p => p !== 'crt0' && p !== 'rt'))
    ok = compare(p, [{ name: 'crt0', text: rd('crt0') + '\n\t.align 2\n' }, ...rd(p).split(/^(?=#file )/m).map((text, k) => ({ name: p + k, text })), { name: 'rt', text: rd('rt') }]) && ok;
}
fs.rmSync(T, { recursive: true }); process.exit(ok ? 0 : 1);
