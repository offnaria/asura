// A small RISC-V assembler for the demo page: assembly text in, ELF image out.
// RV64GC + Zba Zbb Zbc Zbs Zicond Zicsr, the usual pseudo-instructions, the GNU directives that GCC prints,
// automatic use of the 16-bit encodings, and a fixed memory layout like sw/common/link.ld.
//
//   Asm.build([{name, text}, ...], {far})  ->  {elf, errors: [{unit, line, text}], symbols}
//
// far: calls take 8 bytes (auipc + jalr), exactly as GNU as writes them; web/asm_check.js uses it to compare byte by byte.
const Asm = (() => {
  const BASE = 0x80000000, X = { fp: 8 }, F = {};
  'zero ra sp gp tp t0 t1 t2 s0 s1 a0 a1 a2 a3 a4 a5 a6 a7 s2 s3 s4 s5 s6 s7 s8 s9 s10 s11 t3 t4 t5 t6'.split(' ').forEach((n, i) => { X[n] = X['x' + i] = i; });
  'ft0 ft1 ft2 ft3 ft4 ft5 ft6 ft7 fs0 fs1 fa0 fa1 fa2 fa3 fa4 fa5 fa6 fa7 fs2 fs3 fs4 fs5 fs6 fs7 fs8 fs9 fs10 fs11 ft8 ft9 ft10 ft11'.split(' ').forEach((n, i) => { F[n] = F['f' + i] = i; });
  const table = (s, n = 1) => Object.fromEntries(s.trim().split(/\s+/).map(e => { const p = e.split(':'); return [p[0], p.slice(1).map(v => parseInt(v, 16))]; }));

  // name:opcode:funct3:funct7
  const R = table(`add:33:0:0 sub:33:0:20 sll:33:1:0 slt:33:2:0 sltu:33:3:0 xor:33:4:0 srl:33:5:0 sra:33:5:20 or:33:6:0 and:33:7:0
    addw:3b:0:0 subw:3b:0:20 sllw:3b:1:0 srlw:3b:5:0 sraw:3b:5:20 mul:33:0:1 mulh:33:1:1 mulhsu:33:2:1 mulhu:33:3:1 div:33:4:1 divu:33:5:1 rem:33:6:1 remu:33:7:1
    mulw:3b:0:1 divw:3b:4:1 divuw:3b:5:1 remw:3b:6:1 remuw:3b:7:1 sh1add:33:2:10 sh2add:33:4:10 sh3add:33:6:10 add.uw:3b:0:4 sh1add.uw:3b:2:10 sh2add.uw:3b:4:10 sh3add.uw:3b:6:10
    andn:33:7:20 orn:33:6:20 xnor:33:4:20 max:33:6:5 maxu:33:7:5 min:33:4:5 minu:33:5:5 rol:33:1:30 ror:33:5:30 rolw:3b:1:30 rorw:3b:5:30
    bclr:33:1:24 bext:33:5:24 binv:33:1:34 bset:33:1:14 clmul:33:1:5 clmulr:33:2:5 clmulh:33:3:5 czero.eqz:33:5:7 czero.nez:33:7:7`);
  // name:opcode:funct3
  const I = table('addi:13:0 slti:13:2 sltiu:13:3 xori:13:4 ori:13:6 andi:13:7 addiw:1b:0');
  const LOAD = table('lb:3:0 lh:3:1 lw:3:2 ld:3:3 lbu:3:4 lhu:3:5 lwu:3:6 flw:7:2 fld:7:3'), STORE = table('sb:23:0 sh:23:1 sw:23:2 sd:23:3 fsw:27:2 fsd:27:3');
  const BR = table('beq:63:0 bne:63:1 blt:63:4 bge:63:5 bltu:63:6 bgeu:63:7');
  // shifts by a constant, name:opcode:funct3:top bits:largest amount
  const SH = table('slli:13:1:0:3f srli:13:5:0:3f srai:13:5:400:3f slliw:1b:1:0:1f srliw:1b:5:0:1f sraiw:1b:5:400:1f slli.uw:1b:1:80:3f rori:13:5:600:3f roriw:1b:5:600:1f bclri:13:1:480:3f bexti:13:5:480:3f binvi:13:1:680:3f bseti:13:1:280:3f');
  // one source, name:opcode:funct3:imm12
  const U1 = table('clz:13:1:600 ctz:13:1:601 cpop:13:1:602 sext.b:13:1:604 sext.h:13:1:605 clzw:1b:1:600 ctzw:1b:1:601 cpopw:1b:1:602 orc.b:13:5:287 rev8:13:5:6b8 zext.h:3b:4:80');
  const CSRI = table('csrrw:1 csrrs:2 csrrc:3 csrrwi:5 csrrsi:6 csrrci:7');
  const CSR = table(`fflags:1 frm:2 fcsr:3 cycle:c00 time:c01 instret:c02 sstatus:100 sie:104 stvec:105 scounteren:106 sscratch:140 sepc:141 scause:142 stval:143 sip:144 stimecmp:14d satp:180
    mstatus:300 misa:301 medeleg:302 mideleg:303 mie:304 mtvec:305 mcounteren:306 menvcfg:30a mscratch:340 mepc:341 mcause:342 mtval:343 mip:344 mcycle:b00 minstret:b02 mvendorid:f11 marchid:f12 mimpid:f13 mhartid:f14 pmpcfg0:3a0 pmpaddr0:3b0`);
  const PLAIN = { ecall: 0x73, ebreak: 0x100073, mret: 0x30200073, sret: 0x10200073, wfi: 0x10500073, 'fence.i': 0x100f, 'sfence.vma': 0x12000073 };
  const AMO = table('lr:2 sc:3 amoswap:1 amoadd:0 amoxor:4 amoand:c amoor:8 amomin:10 amomax:14 amominu:18 amomaxu:1c');
  // floating point, two sources: funct7 (single):rm (absent = rounding mode operand)
  const FP2 = table('fadd:0 fsub:4 fmul:8 fdiv:c fsgnj:10:0 fsgnjn:10:1 fsgnjx:10:2 fmin:14:0 fmax:14:1'), FCMP = table('feq:50:2 flt:50:1 fle:50:0'), FMA = table('fmadd:43 fmsub:47 fnmsub:4b fnmadd:4f');
  const RM = { rne: 0, rtz: 1, rdn: 2, rup: 3, rmm: 4, dyn: 7 }, IW = { w: 0, wu: 1, l: 2, lu: 3 };

  class Bad extends Error {}
  const bad = m => { throw new Bad(m); };
  const s12 = v => (v << 20) >> 20, fits = (v, n) => v >= -(2 ** (n - 1)) && v < 2 ** (n - 1), low3 = r => r >= 8 && r <= 15;

  // ---- 32-bit encodings
  const encR = (o, f3, f7, rd, a, b) => (f7 << 25 | b << 20 | a << 15 | f3 << 12 | rd << 7 | o) >>> 0, encI = (o, f3, rd, a, i) => ((i & 0xfff) << 20 | a << 15 | f3 << 12 | rd << 7 | o) >>> 0;
  const encS = (o, f3, a, b, i) => ((i >> 5 & 0x7f) << 25 | b << 20 | a << 15 | f3 << 12 | (i & 0x1f) << 7 | o) >>> 0;
  const encB = (f3, a, b, i) => ((i >> 12 & 1) << 31 | (i >> 5 & 0x3f) << 25 | b << 20 | a << 15 | f3 << 12 | (i >> 1 & 0xf) << 8 | (i >> 11 & 1) << 7 | 0x63) >>> 0;
  const encJ = (rd, i) => ((i >> 20 & 1) << 31 | (i >> 1 & 0x3ff) << 21 | (i >> 11 & 1) << 20 | (i >> 12 & 0xff) << 12 | rd << 7 | 0x6f) >>> 0;
  const encU = (o, rd, v) => ((v & 0xfffff) << 12 | rd << 7 | o) >>> 0;

  // ---- 16-bit form of an operation, or 0
  const c6 = (f, q, r, i) => f << 13 | (i >> 5 & 1) << 12 | r << 7 | (i & 0x1f) << 2 | q;
  function small(o) {
    const { m, rd, a, b, i } = o;
    switch (m) {
      case 'addi':
        if (low3(rd) && a === 2 && i > 0 && i < 1024 && !(i & 3)) return (i >> 4 & 3) << 11 | (i >> 6 & 0xf) << 7 | (i >> 2 & 1) << 6 | (i >> 3 & 1) << 5 | (rd - 8) << 2;
        if (rd === 0 && a === 0 && i === 0) return 1;
        if (rd && rd === a && i && fits(i, 6)) return c6(0, 1, rd, i);
        if (rd === 2 && a === 2 && i && !(i & 15) && fits(i, 10)) return 0x6101 | (i >> 9 & 1) << 12 | (i >> 4 & 1) << 6 | (i >> 6 & 1) << 5 | (i >> 7 & 3) << 3 | (i >> 5 & 1) << 2;
        if (rd && a === 0 && fits(i, 6)) return c6(2, 1, rd, i);
        return rd && a && i === 0 ? 0x8002 | rd << 7 | a << 2 : 0;
      case 'addiw': return rd && rd === a && fits(i, 6) ? c6(1, 1, rd, i) : 0;
      case 'lui': { const v = (i << 12) >> 12; return rd && rd !== 2 && v && fits(v, 6) ? c6(3, 1, rd, v) : 0; }
      case 'slli': return rd && rd === a && i ? c6(0, 2, rd, i) : 0;
      case 'srli': case 'srai': return low3(rd) && rd === a && i ? 0x8001 | (m === 'srai') << 10 | (i >> 5 & 1) << 12 | (rd - 8) << 7 | (i & 31) << 2 : 0;
      case 'andi': return low3(rd) && rd === a && fits(i, 6) ? 0x8801 | (i >> 5 & 1) << 12 | (rd - 8) << 7 | (i & 31) << 2 : 0;
      case 'add': return !rd ? 0 : a === rd && b ? 0x9002 | rd << 7 | b << 2 : b === rd && a ? 0x9002 | rd << 7 | a << 2 : !a && b ? 0x8002 | rd << 7 | b << 2 : 0;
      case 'sub': case 'subw': case 'xor': case 'or': case 'and': case 'addw': {
        let [p, q] = [a, b]; if (p !== rd && m !== 'sub' && m !== 'subw') [p, q] = [q, p];
        return p === rd && low3(rd) && low3(q) ? 0x8c01 | { sub: 0, xor: 1, or: 2, and: 3, subw: 0, addw: 1 }[m] << 5 | (m === 'subw' || m === 'addw') << 12 | (rd - 8) << 7 | (q - 8) << 2 : 0;
      }
      case 'lw': case 'ld': case 'fld': {
        const w = m === 'lw', n = w ? 4 : 8, f = { fld: 1, lw: 2, ld: 3 }[m]; if (i < 0 || i % n) return 0;
        if (a === 2 && (rd || m === 'fld') && i < 64 * n) return f << 13 | (i >> 5 & 1) << 12 | rd << 7 | (w ? (i >> 2 & 7) << 4 | (i >> 6 & 3) << 2 : (i >> 3 & 3) << 5 | (i >> 6 & 7) << 2) | 2;
        return low3(a) && low3(rd) && i < 32 * n ? f << 13 | (i >> 3 & 7) << 10 | (a - 8) << 7 | (w ? (i >> 2 & 1) << 6 | (i >> 6 & 1) << 5 : (i >> 6 & 3) << 5) | (rd - 8) << 2 : 0;
      }
      case 'sw': case 'sd': case 'fsd': {
        const w = m === 'sw', n = w ? 4 : 8, f = { fsd: 5, sw: 6, sd: 7 }[m]; if (i < 0 || i % n) return 0;
        if (a === 2 && i < 64 * n) return f << 13 | (w ? (i >> 2 & 15) << 9 | (i >> 6 & 3) << 7 : (i >> 3 & 7) << 10 | (i >> 6 & 7) << 7) | b << 2 | 2;
        return low3(a) && low3(b) && i < 32 * n ? f << 13 | (i >> 3 & 7) << 10 | (a - 8) << 7 | (w ? (i >> 2 & 1) << 6 | (i >> 6 & 1) << 5 : (i >> 6 & 3) << 5) | (b - 8) << 2 : 0;
      }
      case 'jalr': return i || !a ? 0 : rd === 0 ? 0x8002 | a << 7 : rd === 1 ? 0x9002 | a << 7 : 0;
      case 'ebreak': return 0x9002;
      case 'beq': case 'bne': return (b ? a ? 0 : low3(b) : low3(a)) && fits(i, 9) ? (m === 'beq' ? 0xc001 : 0xe001) | (i >> 8 & 1) << 12 | (i >> 3 & 3) << 10 | ((b || a) - 8) << 7 | (i >> 6 & 3) << 5 | (i >> 1 & 3) << 3 | (i >> 5 & 1) << 2 : 0;
      case 'jal': return rd === 0 && fits(i, 12) ? 0xa001 | (i >> 11 & 1) << 12 | (i >> 4 & 1) << 11 | (i >> 8 & 3) << 9 | (i >> 10 & 1) << 8 | (i >> 6 & 1) << 7 | (i >> 7 & 1) << 6 | (i >> 1 & 7) << 3 | (i >> 5 & 1) << 2 : 0;
    }
    return 0;
  }
  // ---- 32-bit form
  function big(o) {
    const { m, rd, a, b, i } = o; let t;
    if (o.w !== undefined) return o.w >>> 0;
    if ((t = R[m])) return encR(t[0], t[1], t[2], rd, a, b);
    if ((t = I[m] || LOAD[m])) return encI(t[0], t[1], rd, a, i);
    if ((t = STORE[m])) return encS(t[0], t[1], a, b, i);
    if ((t = SH[m])) return encI(t[0], t[1], rd, a, t[2] | i);
    if ((t = BR[m])) return encB(t[1], a, b, i);
    if (m === 'jal') return encJ(rd, i);
    if (m === 'jalr') return encI(0x67, 0, rd, a, i);
    if (m === 'lui') return encU(0x37, rd, i);
    if (m === 'auipc') return encU(0x17, rd, i);
    return PLAIN[m];
  }

  // ---- expressions: numbers, characters, symbols, + - * / << >> & | ^ ~ ( )
  function tokens(s) {
    const t = [], re = /\s*(?:(0[xX][0-9a-fA-F]+|0[bB][01]+|\d+(?![\w$.]))|'(\\?.)'|([\w.$\x01@]+)|(<<|>>|[-+*/&|^~()]))/y; let m; re.lastIndex = 0;
    while (re.lastIndex < s.length) { const at = re.lastIndex; m = re.exec(s); if (!m) { if (!s.slice(at).trim()) break; bad(`「${s.trim()}」を読めません`); } t.push(m[1] ? { n: BigInt(m[1]) } : m[2] ? { n: BigInt(m[2].length > 1 ? { n: 10, t: 9, 0: 0, r: 13 }[m[2][1]] ?? m[2].charCodeAt(1) : m[2].charCodeAt(0)) } : m[3] ? { s: m[3] } : { o: m[4] }); }
    return t;
  }
  function value(expr, sym) {              // BigInt
    const t = tokens(expr); let p = 0; const o = () => t[p] && t[p].o;
    const prim = () => { const k = t[p++]; if (!k) bad(`「${expr.trim()}」が途中で終わっています`); if (k.n !== undefined) return k.n; if (k.s) return sym(k.s); if (k.o === '-') return -prim(); if (k.o === '+') return prim(); if (k.o === '~') return ~prim(); if (k.o === '(') { const v = or(); if (o() !== ')') bad('「)」が足りません'); p++; return v; } bad(`「${expr.trim()}」を読めません`); };
    const lvl = (ops, next) => () => { let v = next(); while (ops[o()]) { const f = ops[t[p++].o]; v = f(v, next()); } return v; };
    const mul = lvl({ '*': (x, y) => x * y, '/': (x, y) => x / y }, prim), sum = lvl({ '+': (x, y) => x + y, '-': (x, y) => x - y }, mul), sh = lvl({ '<<': (x, y) => x << y, '>>': (x, y) => x >> y }, sum), and = lvl({ '&': (x, y) => x & y }, sh), or = lvl({ '|': (x, y) => x | y, '^': (x, y) => x ^ y }, and);
    const v = or(); if (p < t.length) bad(`「${expr.trim()}」を読めません`); return v;
  }
  const constant = e => value(e, s => bad(s in X || s in F ? `ここには数が必要ですが、レジスタ「${s}」が書かれています` : `「${s}」は数ではありません`));
  const int = (e, lo, hi) => { const v = Number(constant(e)); if (v < lo || v > hi) bad(`${v}は範囲外です（${lo}〜${hi}）`); return v; };

  // ---- one source line to operations
  const xr = s => s in X ? X[s] : bad(`「${s}」というレジスタはありません`), fr = s => s in F ? F[s] : bad(`「${s}」という浮動小数点レジスタはありません`);
  const isNum = s => /^[-+~(]*\s*(\d|')/.test(s);
  function li(rd, v, out, inner) {
    v = BigInt.asIntN(64, v); const lo = BigInt.asIntN(12, v), up = v - lo;
    if (v < -(1n << 31n) || v >= 1n << 31n) { let sh = 12n; const u = BigInt.asIntN(64, up); while (!(u >> sh & 1n)) sh++; li(rd, u >> sh, out, true); out.push({ m: 'slli', rd, a: rd, i: Number(sh) }); if (lo) out.push({ m: 'addi', rd, a: rd, i: Number(lo) }); return; }
    if (up) out.push({ m: 'lui', rd, i: Number(BigInt.asUintN(20, up >> 12n)) });
    if (lo || !up) out.push({ m: up || inner ? 'addiw' : 'addi', rd, a: up ? rd : 0, i: Number(lo) });
  }
  function mem(s) { const m = /^(.*)\(\s*([\w]+)\s*\)$/.exec(s); if (!m) return null; return { a: xr(m[2]), i: m[1].trim() ? int(m[1], -2048, 2047) : 0 }; }
  function expand(m, g) {
    const out = [], n = g.length, need = (...k) => { if (!k.includes(n)) bad(`「${m}」のオペランドの数が合いません`); }, put = (m, f) => out.push({ m, ...f }); let t, q;
    const addr = (rd, s) => { const h = { m: 'auipc', rd, hi: s }; out.push(h); return { base: h, lo: s }; };
    if ((t = R[m])) { need(3); if (isNum(g[2]) && ({ add: 1, and: 1, or: 1, xor: 1, sll: 1, srl: 1, sra: 1, addw: 1, slt: 1, sltu: 1, sllw: 1, srlw: 1, sraw: 1 })[m]) return expand({ sltu: 'sltiu', addw: 'addiw', sllw: 'slliw', srlw: 'srliw', sraw: 'sraiw' }[m] || m + 'i', g); put(m, { rd: xr(g[0]), a: xr(g[1]), b: xr(g[2]) }); }
    else if (I[m]) { need(3); put(m, { rd: xr(g[0]), a: xr(g[1]), i: int(g[2], -2048, 2047) }); }
    else if ((t = SH[m])) { need(3); put(m, { rd: xr(g[0]), a: xr(g[1]), i: int(g[2], 0, t[3]) }); }
    else if ((t = U1[m])) { need(2); put(m, { w: encI(t[0], t[1], xr(g[0]), xr(g[1]), t[2]) }); }
    else if (LOAD[m]) { const f = m[0] === 'f', rd = f ? fr(g[0]) : xr(g[0]); if ((q = mem(g[1] || ''))) { need(2); put(m, { rd, ...q }); } else { need(f ? 3 : 2); const r = f ? xr(g[2]) : rd; put(m, { rd, a: r, ...addr(r, g[1]) }); } }
    else if (STORE[m]) { need(2, 3); const b = m[0] === 'f' ? fr(g[0]) : xr(g[0]); if ((q = mem(g[1]))) put(m, { b, ...q }); else { need(3); const r = xr(g[2]); put(m, { b, a: r, ...addr(r, g[1]) }); } }
    else if (BR[m]) { need(3); put(m, { a: xr(g[0]), b: xr(g[1]), to: g[2] }); }
    else if ((t = { bgt: 'blt', ble: 'bge', bgtu: 'bltu', bleu: 'bgeu' }[m])) { need(3); put(t, { a: xr(g[1]), b: xr(g[0]), to: g[2] }); }
    else if ((t = { beqz: 'beq', bnez: 'bne', bltz: 'blt', bgez: 'bge' }[m])) { need(2); put(t, { a: xr(g[0]), b: 0, to: g[1] }); }
    else if ((t = { bgtz: 'blt', blez: 'bge' }[m])) { need(2); put(t, { a: 0, b: xr(g[0]), to: g[1] }); }
    else switch (m) {
      case 'li': need(2); li(xr(g[0]), constant(g[1]), out); break;
      case 'la': case 'lla': { need(2); const rd = xr(g[0]); put('addi', { rd, a: rd, ...addr(rd, g[1]) }); break; }
      case 'lui': case 'auipc': need(2); put(m, { rd: xr(g[0]), i: int(g[1], -524288, 1048575) }); break;
      case 'mv': case 'move': need(2); put('addi', { rd: xr(g[0]), a: xr(g[1]), i: 0 }); break;
      case 'nop': need(0); put('addi', { rd: 0, a: 0, i: 0 }); break;
      case 'not': need(2); put('xori', { rd: xr(g[0]), a: xr(g[1]), i: -1 }); break;
      case 'neg': need(2); put('sub', { rd: xr(g[0]), a: 0, b: xr(g[1]) }); break;
      case 'negw': need(2); put('subw', { rd: xr(g[0]), a: 0, b: xr(g[1]) }); break;
      case 'sext.w': need(2); put('addiw', { rd: xr(g[0]), a: xr(g[1]), i: 0 }); break;
      case 'zext.b': need(2); put('andi', { rd: xr(g[0]), a: xr(g[1]), i: 255 }); break;
      case 'zext.w': need(2); put('add.uw', { rd: xr(g[0]), a: xr(g[1]), b: 0 }); break;
      case 'seqz': need(2); put('sltiu', { rd: xr(g[0]), a: xr(g[1]), i: 1 }); break;
      case 'snez': need(2); put('sltu', { rd: xr(g[0]), a: 0, b: xr(g[1]) }); break;
      case 'sltz': need(2); put('slt', { rd: xr(g[0]), a: xr(g[1]), b: 0 }); break;
      case 'sgtz': need(2); put('slt', { rd: xr(g[0]), a: 0, b: xr(g[1]) }); break;
      case 'sgt': need(3); put('slt', { rd: xr(g[0]), a: xr(g[2]), b: xr(g[1]) }); break;
      case 'sgtu': need(3); put('sltu', { rd: xr(g[0]), a: xr(g[2]), b: xr(g[1]) }); break;
      case 'j': need(1); put('jal', { rd: 0, to: g[0] }); break;
      case 'jal': need(1, 2); put('jal', n > 1 ? { rd: xr(g[0]), to: g[1] } : { rd: 1, to: g[0] }); break;
      case 'call': need(1); put('jal', { rd: 1, to: g[0], via: 1 }); break;
      case 'tail': need(1); put('jal', { rd: 0, to: g[0], via: 6 }); break;
      case 'jr': need(1); put('jalr', { rd: 0, ...(mem(g[0]) || { a: xr(g[0]), i: 0 }) }); break;
      case 'ret': need(0); put('jalr', { rd: 0, a: 1, i: 0 }); break;
      case 'jalr': need(1, 2, 3); if (n === 1) put(m, { rd: 1, ...(mem(g[0]) || { a: xr(g[0]), i: 0 }) }); else if (n === 2) put(m, { rd: xr(g[0]), ...(mem(g[1]) || { a: xr(g[1]), i: 0 }) }); else put(m, { rd: xr(g[0]), a: xr(g[1]), i: int(g[2], -2048, 2047) }); break;
      case 'fence': need(0, 2); { const f = s => [...s].reduce((v, c) => v | ({ i: 8, o: 4, r: 2, w: 1 }[c] || bad('fenceにはi、o、r、wを書きます')), 0); put(m, { w: 0xf | (n ? f(g[0]) << 24 | f(g[1]) << 20 : 0xff00000) }); } break;
      case 'csrr': return expand('csrrs', [g[0], g[1], 'zero']);
      case 'csrw': case 'csrs': case 'csrc': return expand(isNum(g[1] || '') ? 'csrr' + m[3] + 'i' : 'csrr' + m[3], ['zero', ...g]);
      case 'csrwi': case 'csrsi': case 'csrci': return expand('csrr' + m[3] + 'i', ['zero', ...g]);
      case 'rdcycle': case 'rdtime': case 'rdinstret': return expand('csrrs', [g[0], m.slice(2), 'zero']);
      default: if (m in PLAIN) { put(m, {}); break; } more(m, g, need, put, bad);
    }
    return out;
  }
  function more(m, g, need, put) {
    let t; const dot = m.split('.'), f = dot[1] === 's' ? 0 : dot[1] === 'd' ? 1 : -1, base = dot[0], n = g.length, rm = k => n > k ? RM[g[k]] ?? bad(`丸め方「${g[k]}」はありません`) : 7, w = v => put(m, { w: v });
    if ((t = CSRI[m])) { need(3); const c = g[1] in CSR ? CSR[g[1]][0] : int(g[1], 0, 4095); return w(encI(0x73, t[0], xr(g[0]), t[0] > 4 ? int(g[2], 0, 31) : xr(g[2]), c)); }
    if ((t = AMO[base]) && (f === 1 || dot[1] === 'w')) {
      const lr = base === 'lr'; need(lr ? 2 : 3); const a = /^\(?\s*(\w+)\s*\)?$/.exec(g[n - 1].replace(/^0\s*\(/, '(')) || bad('番地は「(レジスタ)」の形で書いてください'), q = { aq: 2, rl: 1, aqrl: 3 }[dot[2]] || (dot[2] ? bad(`「${m}」という命令はありません`) : 0);
      return w(encR(0x2f, f === 1 ? 3 : 2, t[0] << 2 | q, xr(g[0]), xr(a[1]), lr ? 0 : xr(g[1])));
    }
    if (f >= 0 && dot.length === 2) {
      if ((t = FP2[base])) { need(3, t.length > 1 ? 3 : 4); return w(encR(0x53, t.length > 1 ? t[1] : rm(3), t[0] | f, fr(g[0]), fr(g[1]), fr(g[2]))); }
      if ((t = FCMP[base])) { need(3); return w(encR(0x53, t[1], t[0] | f, xr(g[0]), fr(g[1]), fr(g[2]))); }
      if ((t = { fgt: 'flt', fge: 'fle' }[base])) return more(t + '.' + dot[1], [g[0], g[2], g[1]], need, put);
      if ((t = FMA[base])) { need(4, 5); return w(encR(t[0], rm(4), fr(g[3]) << 2 | f, fr(g[0]), fr(g[1]), fr(g[2]))); }
      if ((t = { fmv: 0, fneg: 1, fabs: 2 }[base]) !== undefined) { need(2); return w(encR(0x53, t, 0x10 | f, fr(g[0]), fr(g[1]), fr(g[1]))); }
      if (base === 'fsqrt') { need(2, 3); return w(encR(0x53, rm(2), 0x2c | f, fr(g[0]), fr(g[1]), 0)); }
      if (base === 'fclass') { need(2); return w(encR(0x53, 1, 0x70 | f, xr(g[0]), fr(g[1]), 0)); }
    }
    if (base === 'fmv' && dot.length === 3) { need(2); const k = { w: 0, s: 0, d: 1 }; if (dot[1] === 'x' && dot[2] in k) return w(encR(0x53, 0, 0x70 | k[dot[2]], xr(g[0]), fr(g[1]), 0)); if (dot[2] === 'x' && dot[1] in k) return w(encR(0x53, 0, 0x78 | k[dot[1]], fr(g[0]), xr(g[1]), 0)); }
    if (base === 'fcvt' && dot.length === 3) {
      need(2, 3); const k = { s: 0, d: 1 }, [, d, s] = dot;
      if (d in IW && s in k) return w(encR(0x53, rm(2), 0x60 | k[s], xr(g[0]), fr(g[1]), IW[d]));
      if (s in IW && d in k) return w(encR(0x53, d === 'd' && IW[s] < 2 ? 0 : rm(2), 0x68 | k[d], fr(g[0]), xr(g[1]), IW[s]));
      if (d === 's' && s === 'd') return w(encR(0x53, rm(2), 0x20, fr(g[0]), fr(g[1]), 1)); if (d === 'd' && s === 's') return w(encR(0x53, 0, 0x21, fr(g[0]), fr(g[1]), 0));
    }
    bad(`「${m}」という命令はありません`);
  }

  // ---- text
  const ORDER = ['.text.init', '.text', '.rodata', '.data', '.sdata', '.bss'];
  const kind = s => s.startsWith('.text.init') ? '.text.init' : s.startsWith('.text') ? '.text' : /^\.s?rodata/.test(s) ? '.rodata' : s.startsWith('.sdata') ? '.sdata' : s.startsWith('.data') ? '.data' : /^\.s?bss/.test(s) ? '.bss' : null;
  function strip(l) { let q = 0; for (let i = 0; i < l.length; i++) { const c = l[i]; if (c === '\\' && q) i++; else if (c === '"') q = !q; else if (!q && (c === '#' || (c === '/' && l[i + 1] === '/'))) return l.slice(0, i); } return l; }
  function split(s) { const r = []; let d = 0, q = 0, k = ''; for (let i = 0; i < s.length; i++) { const c = s[i]; if (q && c === '\\') { k += c + s[++i]; continue; } if (c === '"') q = !q; if (!q) { if (c === '(') d++; if (c === ')') d--; if (c === ',' && !d) { r.push(k.trim()); k = ''; continue; } } k += c; } if (k.trim() || r.length) r.push(k.trim()); return r; }
  function text(s) { const m = /^"([\s\S]*)"$/.exec(s) || bad('文字列は「"」で囲んでください'), out = [], e = new TextEncoder(); m[1].replace(/\\([0-7]{1,3}|x[0-9a-fA-F]+|.)|[^\\]+/g, (a, k) => { if (k === undefined) out.push(...e.encode(a)); else if (/^[0-7]/.test(k)) out.push(parseInt(k, 8) & 255); else if (k[0] === 'x' && k.length > 1) out.push(parseInt(k.slice(1), 16) & 255); else out.push({ n: 10, t: 9, r: 13, b: 8, f: 12, a: 7, v: 11 }[k] ?? k.charCodeAt(0)); return ''; }); return out; }
  const WIDTH = { '.byte': 1, '.half': 2, '.short': 2, '.2byte': 2, '.word': 4, '.long': 4, '.4byte': 4, '.dword': 8, '.quad': 8, '.8byte': 8 };
  const IGNORE = /^\.(cfi_\w+|type|size|file|ident|attribute|weak|local|loc|addrsig\w*|p2alignl|hidden)$/;

  function build(units, opt = {}) {
    const S = Object.fromEntries(ORDER.map(k => [k, []])), glob = {}, errors = []; let auto = 0;
    units.forEach((u, un) => {
      const own = {}, num = {}; let sec = S['.text'], rvc = true; u.own = own; u.exp = [];
      const fix = e => e.replace(/(^|[^\w.$])(\d+)([bf])(?![\w.$])/g, (a, p, n, d) => { const c = num[n] || 0; if (d === 'b' && !c) bad(`「${n}b」より前にラベル「${n}:」がありません`); return `${p}\x01${n}@${c + (d === 'f')}`; });
      const def = (n, v) => { if (own[n]) bad(`ラベル「${n}」が二度書かれています`); own[n] = v; }, here = () => { const l = { k: 'l' }; sec.push(l); return l; };
      u.text.split('\n').forEach((raw, ln) => {
        try {
          let s = strip(raw).trim(), m; const at = { un, ln: ln + 1 };
          while ((m = /^([\w.$]+)\s*:\s*/.exec(s))) { if (/^\d+$/.test(m[1])) { num[m[1]] = (num[m[1]] || 0) + 1; own[`\x01${m[1]}@${num[m[1]]}`] = here(); } else def(m[1], here()); s = s.slice(m[0].length); }
          if (!s) return; m = /^(\S+)\s*([\s\S]*)$/.exec(s); const op = m[1].toLowerCase(), g = split(m[2]);
          if (op[0] === '.') {
            if (op in WIDTH) { for (const e of g) sec.push({ k: 'v', w: WIDTH[op], e: fix(e), at }); }
            else if (op === '.string' || op === '.asciz' || op === '.ascii') for (const e of g) sec.push({ k: 'b', b: op === '.ascii' ? text(e) : [...text(e), 0] });
            else if (op === '.zero' || op === '.space' || op === '.skip') sec.push({ k: 'z', n: int(g[0], 0, 1 << 24) });
            else if (op === '.align' || op === '.p2align') sec.push({ k: 'a', n: 1 << int(g[0], 0, 12) }); else if (op === '.balign') sec.push({ k: 'a', n: int(g[0], 1, 4096) });
            else if (op === '.text' || op === '.data' || op === '.bss' || op === '.rodata') sec = S[op];
            else if (op === '.section') { const k = kind(g[0]); if (k) sec = S[k]; else sec = []; }
            else if (op === '.globl' || op === '.global') for (const n of g) u.exp.push([n, at]);
            else if (op === '.set' || op === '.equ') { const n = g[0]; let e = g[1]; if (/(^|[^\w.$])\.(?![\w.$])/.test(e)) { const l = `\x01.@${++auto}`; own[l] = here(); e = e.replace(/(^|[^\w.$])\.(?![\w.$])/g, `$1${l}`); } own[n] = { k: 'e', e, u }; }
            else if (op === '.comm') { const a = g[2] ? int(g[2], 1, 4096) : 8; S['.bss'].push({ k: 'a', n: a }); const l = { k: 'l' }; S['.bss'].push(l, { k: 'z', n: int(g[1], 0, 1 << 24) }); def(g[0], l); u.exp.push([g[0], at]); }
            else if (op === '.option') { if (g[0] === 'norvc') rvc = false; if (g[0] === 'rvc') rvc = true; }
            else if (!IGNORE.test(op)) bad(`「${op}」という指示は使えません`);
            return;
          }
          for (const o of expand(op, g)) { o.k = 'i'; o.at = at; o.c = rvc; if (o.to) o.to = fix(o.to); sec.push(o); }
        } catch (e) { if (!(e instanceof Bad)) throw e; errors.push({ unit: u.name, line: ln + 1, text: e.message }); }
      });
      for (const [n, at] of u.exp) if (own[n] && glob[n] !== own[n]) { if (glob[n]) errors.push({ unit: u.name, line: at.ln, text: `「${n}」がほかの場所でも定義されています` }); glob[n] = own[n]; }
    });
    for (const n of ['__bss_start', '__bss_end', '__global_pointer$', '__stack_top']) glob[n] = { k: 'l' };
    if (errors.length) return { errors };

    // symbols may be missing: check once, before the layout
    const find = (un, n) => units[un].own[n] || glob[n], look = un => function sym(n) { const s = find(un, n); if (!s) bad(`「${n}」が見つかりません`); return s.k === 'e' ? value(s.e, look(units.indexOf(s.u))) : BigInt(s.pc); };
    const target = (o, e) => Number(value(e, look(o.at.un)));
    // choose sizes: start with the shortest form that the operands allow, then lengthen whatever does not reach
    for (const k of ORDER) for (const o of S[k]) if (o.k === 'i') o.n = o.to !== undefined ? (o.via && opt.far ? 8 : o.c && small({ ...o, i: 0 }) ? 2 : 4) : o.lo !== undefined || o.hi !== undefined || o.w !== undefined || !o.c || !small(o) ? 4 : 2;
    let end = 0; const place = () => {
      let pc = BASE; const up = n => { pc = Math.ceil(pc / n) * n; };
      ORDER.forEach(k => {
        if (k === '.rodata' || k === '.data') up(64); if (k === '.sdata') glob['__global_pointer$'].pc = pc + 0x800; if (k === '.bss') { up(64); end = pc; glob.__bss_start.pc = pc; }
        for (const o of S[k]) { if (o.k === 'a') { o.pc = pc; up(o.n); o.pad = pc - o.pc; } else { o.pc = pc; pc += o.k === 'i' ? o.n : o.k === 'v' ? o.w : o.k === 'b' ? o.b.length : o.k === 'z' ? o.n : 0; } }
      });
      up(64); glob.__bss_end.pc = pc; up(4096); glob.__stack_top.pc = pc + 0x100000;
    };
    const fail = (o, e) => { if (!(e instanceof Bad)) throw e; if (errors.length < 20) errors.push({ unit: units[o.at.un].name, line: o.at.ln, text: e.message }); };
    for (let again = true; again;) {
      again = false; place();
      for (const k of ORDER) for (const o of S[k]) if (o.k === 'i' && o.to !== undefined && o.n < 6) try {
        const d = target(o, o.to) - o.pc, want = o.n === 2 && small({ ...o, i: d }) ? 2 : fits(d, o.m === 'jal' ? 21 : 13) ? Math.max(o.n, 4) : o.m !== 'jal' && o.c && small({ ...o, i: 0 }) ? 6 : 8; if (want > o.n) { o.n = want; again = true; }
      } catch (e) { fail(o, e); }
      if (errors.length) return { errors };
    }
    // write the bytes
    const img = new Uint8Array(end - BASE), dv = new DataView(img.buffer), hi = d => (d + 0x800) >> 12;
    for (const k of ORDER) for (const o of S[k]) try {
      const p = o.pc - BASE;
      if (k === '.bss') { if (o.k === 'i' || o.k === 'v' || o.k === 'b') bad('.bssには値を書けません'); continue; }
      if (o.k === 'b') img.set(o.b, p);
      else if (o.k === 'v') { const v = value(o.e, look(o.at.un)); for (let j = 0; j < o.w; j++) img[p + j] = Number(v >> BigInt(8 * j) & 255n); }
      else if (o.k === 'a' && k.startsWith('.text')) { let q = p; const e = p + o.pad; if ((e - q) & 2) { dv.setUint16(q, 1, true); q += 2; } for (; q < e; q += 4) dv.setUint32(q, 0x13, true); }
      else if (o.k === 'i') {
        if (o.hi !== undefined) { o.d = target(o, o.hi) - o.pc; o.i = hi(o.d); } if (o.lo !== undefined) o.i = s12(o.base.d ?? 0);
        if (o.to !== undefined) o.i = target(o, o.to) - o.pc;
        if (o.n === 2) dv.setUint16(p, small(o), true);
        else if (o.n === 4) dv.setUint32(p, big(o), true);
        else if (o.m === 'jal') { const r = o.via || (o.rd || 6); dv.setUint32(p, encU(0x17, r, hi(o.i)), true); dv.setUint32(p + 4, encI(0x67, 0, o.rd, r, o.i), true); }
        else {                                // out of reach: the opposite branch over a jump
          const l = o.n - 4; if (!fits(o.i - l, 21)) bad('分岐先が遠すぎます');
          if (l === 2) dv.setUint16(p, small({ ...o, m: o.m === 'beq' ? 'bne' : 'beq', i: 6 }), true); else dv.setUint32(p, encB(BR[o.m][1] ^ 1, o.a, o.b, 8), true);
          dv.setUint32(p + l, encJ(0, o.i - l), true);
        }
      }
    } catch (e) { fail(o, e); }
    if (errors.length) return { errors };

    // one loadable segment, entry at its start
    const elf = new Uint8Array(128 + img.length), h = new DataView(elf.buffer), w64 = (p, v) => h.setBigUint64(p, BigInt(v), true), mem1 = glob.__bss_end.pc - BASE;
    elf.set([0x7f, 0x45, 0x4c, 0x46, 2, 1, 1]); h.setUint16(16, 2, true); h.setUint16(18, 243, true); h.setUint32(20, 1, true); w64(24, BASE); w64(32, 64); h.setUint32(48, 5, true); h.setUint16(52, 64, true); h.setUint16(54, 56, true); h.setUint16(56, 1, true); h.setUint16(58, 64, true);
    h.setUint32(64, 1, true); h.setUint32(68, 7, true); w64(72, 128); w64(80, BASE); w64(88, BASE); w64(96, img.length); w64(104, mem1); w64(112, 64); elf.set(img, 128);
    return { elf: elf.buffer, errors, symbols: Object.fromEntries(Object.entries(glob).filter(e => e[1].k === 'l').map(e => [e[0], e[1].pc])) };
  }
  return { build };
})();
if (typeof module !== 'undefined') module.exports = Asm;
