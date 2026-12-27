// ============================================================================
//  ASURA - an 8-wide out-of-order RV64GCB core
//  Global configuration, types and helper functions
// ============================================================================
package asura_pkg;

  // -------------------------------------------------------------- machine shape
  localparam int DW    = 8;      // decode / rename / dispatch width
  localparam int CW    = 8;      // commit width
  localparam int NALU  = 6;      // integer ALU issue ports
  localparam int NBR   = 3;      // ... of which the first NBR also resolve branches
  localparam int NLD   = 3;      // load pipes
  localparam int NST   = 2;      // store-address / store-data pipes
  localparam int NFP   = 2;      // floating-point pipes (FMA + misc each)

  localparam int NROB  = 256;
  localparam int NIPR  = 256;    // integer physical registers
  localparam int NFPR  = 192;    // floating-point physical registers
  localparam int NCKPT = 64;     // rename checkpoints (branches in flight)
  localparam logic MEMREN = 1'b1;           // memory renaming on/off
  localparam int NMR   = 32;     // in-flight memory-renamed loads
  typedef struct packed { logic [1:0] f; logic [4:0] c; } mrc_t;   // confidence: successes in a row; f: how often it has misled us
  localparam logic [4:0] MR_TH = 5'd15;     // confidence needed to rename a load; after a failure 31, then about 120, then about 500 in a row
  function automatic logic mr_sure(input mrc_t k); return k.f != 2'd0 ? k.c == 5'd31 : k.c >= MR_TH; endfunction
  localparam int MRH   = 8;      // path-history bits in the index of the second predictor table
  localparam int MRW   = 10;     // log2 entries of each table
  localparam int NLF   = 32;     // FIFO in front of the load queue
  localparam int NFTQ  = 64;     // fetch-target queue
  localparam int NIB   = 96;     // instruction buffer
  localparam int NLN   = 2;      // fetch windows (and taken branches) per cycle
  localparam int NLDQ  = 128;
  localparam int NSTQ  = 64;
  localparam int NMSHR = 16;     // L1D miss-status registers

  localparam int IQ_ALU = 32;    // entries per integer issue queue (three queues, two ports each)
  localparam int IQ_LD  = 80;    // entries of the load issue queue (three ports), fed through a 32-entry FIFO
  localparam int IQ_STA = 16;
  localparam int IQ_STD = 16;
  localparam int IQ_FP  = 24;

  // integer / fp result buses
  localparam int NIWB  = NALU + NLD + 3;   // ALUs, loads, MUL0, MUL1, misc(DIV/CSR/F2I)
  localparam int NFWB  = NFP + NLD + 1;    // FP pipes, loads, misc(FDIV/I2F)
  localparam int IWB_LD = NALU, IWB_MUL0 = NALU + NLD, IWB_MUL1 = NALU + NLD + 1, IWB_MISC = NALU + NLD + 2;
  localparam int FWB_LD = NFP,  FWB_MISC = NFP + NLD;

  // -------------------------------------------------------------- widths
  localparam int PLEN  = 40;
  localparam int PW    = 8;
  localparam int RBW   = $clog2(NROB);
  localparam int LQW   = $clog2(NLDQ);
  localparam int SQW   = $clog2(NSTQ);
  localparam int FQW   = $clog2(NFTQ);
  localparam int CKW   = $clog2(NCKPT);
  localparam int MSW   = $clog2(NMSHR);
  localparam int FHW   = 16;               // halfwords per fetch block

  typedef logic [63:0]     xlen_t;
  typedef logic [PW-1:0]   preg_t;
  typedef logic [RBW:0]    robid_t;        // {wrap, index}
  typedef logic [LQW:0]    ldqid_t;
  typedef logic [SQW:0]    stqid_t;
  typedef logic [FQW-1:0]  ftqid_t;
  typedef logic [CKW-1:0]  ckpt_t;
  typedef logic [NLD-1:0][2:0] ldm_t;      // speculative-load dependence, per load pipe: outcome known [0] in two cycles, [1] next cycle, [2] now

  function automatic logic rob_older(input robid_t a, input robid_t b);   // a strictly older than b
    return (a[RBW] ^ b[RBW]) ^ (a[RBW-1:0] < b[RBW-1:0]);
  endfunction
  function automatic logic stq_older(input stqid_t a, input stqid_t b);
    return (a[SQW] ^ b[SQW]) ^ (a[SQW-1:0] < b[SQW-1:0]);
  endfunction
  function automatic logic ldq_older(input ldqid_t a, input ldqid_t b);
    return (a[LQW] ^ b[LQW]) ^ (a[LQW-1:0] < b[LQW-1:0]);
  endfunction

  // -------------------------------------------------------------- branch history
  localparam int HLEN = 256;
  typedef logic [HLEN-1:0] hist_t;         // path history: two bits (plus a hashed footprint) per taken branch
  function automatic hist_t hist_push(input hist_t h, input logic [63:0] bpc, input logic [63:0] tgt);
    logic [15:0] fp;
    fp = bpc[16:1] ^ {tgt[9:1], 7'b0} ^ {10'b0, tgt[15:10]};
    return {h[HLEN-3:0], 2'b00} ^ {{(HLEN-16){1'b0}}, fp};
  endfunction

  // control-flow types
  typedef enum logic [2:0] { CF_NONE = 0, CF_COND = 1, CF_JAL = 2, CF_CALL = 3, CF_RET = 4, CF_IJ = 5, CF_ICALL = 6 } cft_e;

  // zero-bubble predictor payload: how a window ends
  typedef struct packed { logic tk; logic [3:0] eo; cft_e ty; logic [38:0] tgt; } ubp_t;
  // how a fetch window ends and which window follows
  typedef struct packed {
    logic        tk;           // leaves through a taken control transfer
    logic [3:0]  eo;           // window position of its last halfword
    cft_e        ty;
    logic [63:0] npc;
  } nxp_t;

  // -------------------------------------------------------------- decoded instruction
  typedef enum logic [3:0] {
    FU_NONE, FU_ALU, FU_BR, FU_MUL, FU_DIV, FU_I2F, FU_LD, FU_ST, FU_AMO, FU_SYS, FU_FMA, FU_FMISC, FU_FDIV
  } fu_e;

  typedef enum logic [5:0] {
    A_ADD, A_SUB, A_SLL, A_SLT, A_SLTU, A_XOR, A_SRL, A_SRA, A_OR, A_AND, A_ANDN, A_ORN, A_XNOR,
    A_MIN, A_MAX, A_MINU, A_MAXU, A_ROL, A_ROR, A_BCLR, A_BEXT, A_BINV, A_BSET,
    A_SH1ADD, A_SH2ADD, A_SH3ADD, A_ADDUW, A_SH1ADDUW, A_SH2ADDUW, A_SH3ADDUW, A_SLLUW,
    A_CLZ, A_CTZ, A_CPOP, A_SEXTB, A_SEXTH, A_ZEXTH, A_ORCB, A_REV8, A_CZEQ, A_CZNE, A_LUI, A_LINK
  } aluop_e;

  // logic operations that can be folded in front of a dependent single-source ALU operation (0: none)
  function automatic logic [2:0] pre_code(input logic [5:0] op);
    unique case (op)
      A_XOR: return 3'd1; A_OR: return 3'd2; A_AND: return 3'd3; A_ANDN: return 3'd4; A_ORN: return 3'd5; A_XNOR: return 3'd6;
      default: return 3'd0;
    endcase
  endfunction
  function automatic xlen_t pre_exec(input logic [2:0] c, input xlen_t a, input xlen_t b);
    unique case (c)
      3'd1: return a ^ b; 3'd2: return a | b; 3'd3: return a & b; 3'd4: return a & ~b; 3'd5: return a | ~b; 3'd6: return ~(a ^ b);
      default: return a;
    endcase
  endfunction

  // address computations that can be folded into a dependent load: {valid, zero-extend index, shift}
  function automatic logic [3:0] ix_code(input logic [5:0] op);
    unique case (op)
      A_ADD: return 4'b1000; A_SH1ADD: return 4'b1001; A_SH2ADD: return 4'b1010; A_SH3ADD: return 4'b1011;
      A_ADDUW: return 4'b1100; A_SH1ADDUW: return 4'b1101; A_SH2ADDUW: return 4'b1110; A_SH3ADDUW: return 4'b1111;
      default: return 4'b0000;
    endcase
  endfunction

  // multiply ops: [2:0]  0 MUL 1 MULH 2 MULHSU 3 MULHU 4 CLMUL 5 CLMULR 6 CLMULH
  // divide ops:   [1:0]  {rem, unsigned}
  // branch ops:   [2:0]  funct3, [3] = JALR
  // system ops:
  typedef enum logic [5:0] { S_CSRRW, S_CSRRS, S_CSRRC, S_MRET, S_SRET, S_WFI, S_FENCE, S_FENCEI, S_SFENCE } sysop_e;
  // FP misc ops
  typedef enum logic [5:0] {
    F_SGNJ, F_SGNJN, F_SGNJX, F_MIN, F_MAX, F_EQ, F_LT, F_LE, F_CLASS, F_MVXF, F_F2I, F_F2F,   // from fp registers
    F_I2F, F_MVFX,                                                                             // from int registers
    F_DIV, F_SQRT, F_MADD, F_MSUB, F_NMSUB, F_NMADD, F_ADD, F_SUB, F_MUL
  } fpop_e;

  typedef struct packed {
    fu_e         fu;
    logic [5:0]  op;
    logic        w;            // 32-bit operation
    logic        i1_v, i2_v;   // integer sources
    logic        f1_v, f2_v, f3_v;
    logic [4:0]  rs1, rs2, rs3, rd;
    logic        ird_v, frd_v;
    logic        use_imm, use_pc;
    logic [31:0] imm;
    logic [2:0]  rm;           // rounding mode / funct3
    logic        fmt;          // 1: double
    logic [1:0]  sz;           // memory access size (log2 bytes)
    logic        uns;          // unsigned load
    logic        serial;       // executes alone (ROB drained before and after)
    logic        csr;          // CSR access: executes at the head of the ROB, younger instructions may already be in flight
    logic        mv;           // register move, removable at rename
    logic        ill;
    logic        ecall, ebreak;
  } dec_t;

  // instruction buffer entry
  typedef struct packed {
    logic [31:0] ins;
    logic        wide;         // 32-bit encoding
    logic [4:0]  pcoff;        // halfword offset from the start of the fetch window (31 = -1: started in the previous window)
    ftqid_t      ftq;
    logic        ptk;          // predicted (and fetched) as taken
    logic        known;        // the branch was found in the BTB
    logic        sure;         // saturated prediction: if it is right there is nothing to learn
    cft_e        cft;
    logic [1:0]  exc;          // 0 none, 1 page fault, 2 access fault
    logic        exc_hi;       // the fault is on the second halfword
    logic [9:0]  pch;          // hashed PC for the memory-dependence predictor
    logic [MRW-1:0] pcm;       // hashed with some path history as well, for memory renaming
  } ibe_t;

  // TLB entry
  typedef struct packed {
    logic        v;
    logic [26:0] vpn;
    logic [27:0] ppn;
    logic [1:0]  lvl;          // 0: 4 KiB, 1: 2 MiB, 2: 1 GiB
    logic        r, w, x, u, d;
    logic        pf, af;       // the walk itself failed
  } tlbe_t;

  // renamed instruction
  typedef struct packed {
    dec_t        d;
    preg_t       ps1, ps2, ps3, pd;
    robid_t      id;
    ldqid_t      ldq;
    stqid_t      stq;
    ckpt_t       ckpt;
    ftqid_t      ftq;
    logic [4:0]  pcoff;
    logic        wide, ptk;
    cft_e        cft;
    logic [2:0]  pre;          // logic operation of an older instruction folded into this one
    logic        ix_v, ix_uw;  // load with a folded index: address = ps1 + (ps2 << ix_sh) + imm
    logic [1:0]  ix_sh;
    logic        mr;           // memory renaming: the result is taken from the data register of store mdp_id, the access only verifies it
    logic [1:0][MRW-1:0] mr_ix;  // ... and what the two predictor tables said (for training)
    logic [1:0][SQW-1:0] mr_ds;
    mrc_t [1:0]  mr_cf;
    logic        mdp_v;        // predicted to depend on store mdp_id
    stqid_t      mdp_id;
  } ruop_t;

  // re-order buffer payload
  typedef struct packed {
    logic        ird_v, frd_v;
    logic [4:0]  rd;
    preg_t       pd;
    logic        alloc;        // pd was taken from the free list
    logic        ld, st, ck;
    cft_e        cft;
    logic        known, sure;
    ftqid_t      ftq;
    logic [4:0]  pcoff;
    logic        wide;
    logic        ser;          // flush the pipeline after commit
    logic [9:0]  pch;
    logic        mr;           // memory-renamed load and its entry in the reference table
    logic [4:0]  mi;
  } robe_t;

  // -------------------------------------------------------------- pipeline messages
  typedef struct packed {
    logic   flush;             // everything not yet committed dies
    logic   mis;               // everything younger than id dies
    robid_t id;
  } kill_t;
  function automatic logic killed(input kill_t k, input robid_t id);
    return k.flush | (k.mis & rob_older(k.id, id));
  endfunction

  typedef logic [PW:0] ptag_t;             // {is_fp, physical register}
  typedef struct packed {
    logic  v;
    ptag_t tag;
    ldm_t  ldm;
  } wk_t;

  typedef struct packed {
    logic  v;
    preg_t tag;
    xlen_t data;
  } wb_t;

  // completion message to the ROB
  typedef struct packed {
    logic   v;
    robid_t id;
  } done_t;

  typedef struct packed {
    logic        v;
    robid_t      id;
    logic        replay;       // micro-architectural: refetch from this instruction
    logic        irq;          // interrupt marker inserted at rename
    logic [3:0]  cause;
    logic [63:0] tval;
  } exc_t;

  // memory-renaming predictor training
  typedef struct packed {
    logic           v;
    logic           good;      // the whole register value came from the store at distance ds
    logic           wrong;     // a renamed load turned out wrong
    logic [1:0][MRW-1:0] ix;
    logic [SQW-1:0] ds;
  } mrt_t;

  // redirect to the front end
  typedef struct packed {
    logic        v;
    logic [63:0] pc;
    ftqid_t      ftq;          // block that contains the redirecting instruction
    logic        br;           // caused by a branch: fix the FTQ entry and histories
    logic        taken;
    logic [3:0]  eoff;         // window position of the last halfword of the branch
    cft_e        cft;
    logic        clear;        // commit-level flush: the whole FTQ is dropped
  } redirect_t;

  // -------------------------------------------------------------- issue payloads
  typedef struct packed {
    logic [5:0]  op;
    logic        w, use_imm, use_pc;
    logic [31:0] imm;
    preg_t       pd;
    logic        pd_v;
    logic [2:0]  pre;          // collapsed pair: logic operation applied to a,b in front of the ALU (b then is the immediate)
    logic        br;           // conditional branch or JALR
    cft_e        cft;
    ckpt_t       ckpt;
    ftqid_t      ftq;
    logic [4:0]  pcoff;
    logic        wide;
    logic        ptk;
    fu_e         fu;           // ALU/BR or the unit attached to this port
    logic [2:0]  rm;
    logic        fmt;
    robid_t      id;
  } alu_uop_t;

  typedef struct packed {
    logic [11:0] imm;
    logic        ix_v, ix_uw;  // indexed addressing (folded address computation)
    logic [1:0]  ix_sh;
    logic [1:0]  sz;
    logic        uns, fp;
    preg_t       pd;
    logic        pd_v;
    ldqid_t      ldq;
    stqid_t      stq;          // first store id younger than this load
    logic        mr;           // verify against the data of store ms instead of writing a register
    stqid_t      ms;
    robid_t      id;
  } ld_uop_t;

  typedef struct packed {
    logic [11:0] imm;
    logic [1:0]  sz;
    logic        amo;          // AMO / LR / SC (natural alignment required)
    logic        lr;
    stqid_t      stq;
    ldqid_t      ldq;          // first load id younger than this store
    robid_t      id;
  } sta_uop_t;

  typedef struct packed {
    logic        fp;
    stqid_t      stq;
    robid_t      id;
  } std_uop_t;

  typedef struct packed {
    fu_e         fu;
    logic [5:0]  op;
    logic [2:0]  rm;
    logic        fmt;
    logic        w;            // int side: 32-bit
    logic        uns;
    preg_t       pd;
    logic        ird_v, frd_v;
    robid_t      id;
  } fp_uop_t;

  // -------------------------------------------------------------- physical memory map
  localparam logic [PLEN-1:0] RAM_BASE = 40'h00_8000_0000;
  localparam logic [PLEN-1:0] RAM_TOP  = 40'h00_9000_0000;     // 256 MiB
  function automatic logic pa_is_ram(input logic [PLEN-1:0] pa);
    return pa >= RAM_BASE && pa < RAM_TOP;
  endfunction
  function automatic logic pa_is_mmio(input logic [PLEN-1:0] pa);
    return (pa[PLEN-1:16] == 24'h000200) || (pa[PLEN-1:26] == 14'h0003) || (pa[PLEN-1:12] == 28'h0010000);
  endfunction

  // -------------------------------------------------------------- compressed instruction expansion
  // returns {illegal, 32-bit instruction}
  function automatic logic [32:0] rvc_expand(input logic [15:0] c);
    logic [4:0]  rdp, r1p, rd, rs2;
    logic [11:0] i6;
    logic [6:0]  uw;
    logic [7:0]  ud;
    logic [31:0] o;
    logic        ill;
    rdp = {2'b01, c[4:2]}; r1p = {2'b01, c[9:7]}; rd = c[11:7]; rs2 = c[6:2];
    i6  = {{7{c[12]}}, c[6:2]};
    uw  = {c[5], c[12:10], c[6], 2'b00};
    ud  = {c[6:5], c[12:10], 3'b000};
    o = 32'h0; ill = 1'b0;
    case ({c[1:0], c[15:13]})
      5'b00_000: begin o = {2'b00, c[10:7], c[12:11], c[5], c[6], 2'b00, 5'd2, 3'b000, rdp, 7'h13}; ill = c[12:5] == 8'h0; end
      5'b00_001: o = {4'b0, ud, r1p, 3'b011, rdp, 7'h07};
      5'b00_010: o = {5'b0, uw, r1p, 3'b010, rdp, 7'h03};
      5'b00_011: o = {4'b0, ud, r1p, 3'b011, rdp, 7'h03};
      5'b00_100: case (c[12:10])
          3'b000:  o = {10'b0, c[5], c[6], r1p, 3'b100, rdp, 7'h03};
          3'b001:  o = {10'b0, c[5], 1'b0, r1p, c[6] ? 3'b001 : 3'b101, rdp, 7'h03};
          3'b010:  o = {7'b0, rdp, r1p, 3'b000, 3'b0, c[5], c[6], 7'h23};
          3'b011:  begin o = {7'b0, rdp, r1p, 3'b001, 3'b0, c[5], 1'b0, 7'h23}; ill = c[6]; end
          default: ill = 1'b1;
        endcase
      5'b00_101: o = {4'b0, ud[7:5], rdp, r1p, 3'b011, ud[4:0], 7'h27};
      5'b00_110: o = {5'b0, uw[6:5], rdp, r1p, 3'b010, uw[4:0], 7'h23};
      5'b00_111: o = {4'b0, ud[7:5], rdp, r1p, 3'b011, ud[4:0], 7'h23};
      5'b01_000: o = {i6, rd, 3'b000, rd, 7'h13};
      5'b01_001: begin o = {i6, rd, 3'b000, rd, 7'h1B}; ill = rd == 5'd0; end
      5'b01_010: o = {i6, 5'd0, 3'b000, rd, 7'h13};
      5'b01_011: begin
          if (rd == 5'd2) o = {{3{c[12]}}, c[4:3], c[5], c[2], c[6], 4'b0, 5'd2, 3'b000, 5'd2, 7'h13};
          else            o = {{15{c[12]}}, c[6:2], rd, 7'h37};
          ill = {c[12], c[6:2]} == 6'd0;
        end
      5'b01_100: case (c[11:10])
          2'b00: o = {6'b000000, c[12], c[6:2], r1p, 3'b101, r1p, 7'h13};
          2'b01: o = {6'b010000, c[12], c[6:2], r1p, 3'b101, r1p, 7'h13};
          2'b10: o = {i6, r1p, 3'b111, r1p, 7'h13};
          default: case ({c[12], c[6:5]})
              3'b000: o = {7'h20, rdp, r1p, 3'b000, r1p, 7'h33};
              3'b001: o = {7'h00, rdp, r1p, 3'b100, r1p, 7'h33};
              3'b010: o = {7'h00, rdp, r1p, 3'b110, r1p, 7'h33};
              3'b011: o = {7'h00, rdp, r1p, 3'b111, r1p, 7'h33};
              3'b100: o = {7'h20, rdp, r1p, 3'b000, r1p, 7'h3B};
              3'b101: o = {7'h00, rdp, r1p, 3'b000, r1p, 7'h3B};
              3'b110: o = {7'h01, rdp, r1p, 3'b000, r1p, 7'h33};
              default: case (c[4:2])
                  3'd0: o = {12'h0FF, r1p, 3'b111, r1p, 7'h13};
                  3'd1: o = {12'h604, r1p, 3'b001, r1p, 7'h13};
                  3'd2: o = {7'h04, 5'd0, r1p, 3'b100, r1p, 7'h3B};
                  3'd3: o = {12'h605, r1p, 3'b001, r1p, 7'h13};
                  3'd4: o = {7'h04, 5'd0, r1p, 3'b000, r1p, 7'h3B};
                  3'd5: o = {12'hFFF, r1p, 3'b100, r1p, 7'h13};
                  default: ill = 1'b1;
                endcase
            endcase
        endcase
      5'b01_101: o = {c[12], c[8], c[10:9], c[6], c[7], c[2], c[11], c[5:3], {9{c[12]}}, 5'd0, 7'h6F};
      5'b01_110, 5'b01_111:
                 o = {{4{c[12]}}, c[6:5], c[2], 5'd0, r1p, 2'b00, c[13], c[11:10], c[4:3], c[12], 7'h63};
      5'b10_000: o = {6'b000000, c[12], c[6:2], rd, 3'b001, rd, 7'h13};
      5'b10_001: o = {3'b0, c[4:2], c[12], c[6:5], 3'b0, 5'd2, 3'b011, rd, 7'h07};
      5'b10_010: begin o = {4'b0, c[3:2], c[12], c[6:4], 2'b0, 5'd2, 3'b010, rd, 7'h03}; ill = rd == 5'd0; end
      5'b10_011: begin o = {3'b0, c[4:2], c[12], c[6:5], 3'b0, 5'd2, 3'b011, rd, 7'h03}; ill = rd == 5'd0; end
      5'b10_100: begin
          if (!c[12]) begin
            if (rs2 == 5'd0) begin o = {12'b0, rd, 3'b000, 5'd0, 7'h67}; ill = rd == 5'd0; end
            else o = {7'b0, rs2, 5'd0, 3'b000, rd, 7'h33};
          end else begin
            if (rs2 == 5'd0) o = rd == 5'd0 ? 32'h00100073 : {12'b0, rd, 3'b000, 5'd1, 7'h67};
            else o = {7'b0, rs2, rd, 3'b000, rd, 7'h33};
          end
        end
      5'b10_101: o = {3'b0, c[9:7], c[12], rs2, 5'd2, 3'b011, c[11:10], 3'b0, 7'h27};
      5'b10_110: o = {4'b0, c[8:7], c[12], rs2, 5'd2, 3'b010, c[11:9], 2'b0, 7'h23};
      5'b10_111: o = {3'b0, c[9:7], c[12], rs2, 5'd2, 3'b011, c[11:10], 3'b0, 7'h23};
      default:   ill = 1'b1;
    endcase
    return {ill, o};
  endfunction


  // -------------------------------------------------------------- physical memory protection: 16 entries, 4 KiB grain
  localparam int NPMP = 16;
  typedef struct packed {
    logic             l, x, w, r;
    logic             tor, nap;
    logic [PLEN-1:12] lo, hi;            // TOR: pages [lo, hi)   NAPOT: page hi, ignoring the bits set in lo
  } pmpe_t;
  typedef struct packed { logic anyl; pmpe_t [NPMP-1:0] e; } pmp_t;
  function automatic logic pmp_ok(input pmp_t p, input logic [PLEN-1:12] pg, input logic [1:0] prv, input logic r, input logic w, input logic x);
    logic hit, ok;
    hit = 1'b0; ok = prv == 2'd3;
    if (prv != 2'd3 || p.anyl)
      for (int i = 0; i < NPMP; i++)
        if (!hit && (p.e[i].tor ? pg >= p.e[i].lo && pg < p.e[i].hi : p.e[i].nap && ((pg ^ p.e[i].hi) & ~p.e[i].lo) == '0)) begin
          hit = 1'b1; ok = (prv == 2'd3 && !p.e[i].l) || ((!r || p.e[i].r) && (!w || p.e[i].w) && (!x || p.e[i].x));
        end
    return ok;
  endfunction
endpackage
