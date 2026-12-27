// ============================================================================
//  Load/store unit: 3 load pipes, 2 store-address and 2 store-data pipes,
//  128-entry load queue, 64-entry store queue, 48 KiB 12-way write-back L1D, 16 MSHRs, DTLB
//
//  Load pipe : issue(T) - RR(T+1) - AG(T+2) - M1(T+3) - M2(T+4) - M3(T+5) -> consumer executes at T+6
//  Loads run ahead of older stores with unknown addresses; a store that later finds a
//  younger overlapping load asks the ROB to replay from that load.
//  Accesses that cross a cache line: loads run as two passes once they are the oldest instruction, stores occupy one
//  queue entry and are written in two steps.
// ============================================================================
module lsu import asura_pkg::*; (
  input  logic            clk, rst,
  input  kill_t           kill,
  input  pmp_t            pmp,
  // translation context
  input  logic            vm,
  input  logic [1:0]      prv,
  input  logic            sum, mxr, inv_tlb,
  // queue allocation (from rename)
  input  ldqid_t          ldq_head, ldq_tail,
  input  stqid_t          stq_cm, stq_tail,
  input  logic [DW-1:0]   al_v,
  input  ruop_t           al_u [DW],
  // loads (end of register read)
  input  logic [NLD-1:0]  lr_v,
  input  ld_uop_t         lr_u [NLD],
  input  xlen_t           lr_a [NLD],
  input  xlen_t           lr_x [NLD],           // scaled index (or zero)
  input  ldm_t            lr_l [NLD],           // unresolved load dependences of the address
  output wk_t             lf_wk [NLD],          // early wake-up for dependent loads (AG stage)
  output wb_t             lf_wb [NLD],          // ... and their data at the end of M2
  output logic [NLD-1:0]  ld_block,             // pipe is taken by a replay: no issue this cycle
  // stores (end of register read)
  input  logic [NST-1:0]  sr_v,
  input  sta_uop_t        sr_u [NST],
  input  xlen_t           sr_a [NST],
  output logic [NST-1:0]  st_block,
  input  logic [NST-1:0]  di_v,                 // store-data operation selected: its data is in the queue two cycles later
  input  logic [SQW-1:0]  di_ix [NST],
  input  logic [NST-1:0]  dr_v,
  input  std_uop_t        dr_u [NST],
  input  xlen_t           dr_d [NST],
  // results
  output wk_t             ld_wk [NLD],
  output logic [NLD-1:0]  ld_cancel,
  output wb_t             ld_iwb [NLD],
  output wb_t             ld_fwb [NLD],
  output done_t           ld_done [NLD],
  output done_t           sta_done [NST],
  output done_t           std_done [NST],
  output exc_t            ld_x [NLD],
  output exc_t            sta_x [NST],
  output exc_t            vio_x [NST],
  output exc_t            mr_x [NLD],           // memory-renamed load read something else: refetch
  output mrt_t            mr_t,                 // memory-renaming predictor training
  // status
  input  robid_t          rob_head,
  input  logic            rob_head_v,
  output stqid_t          stq_deq,
  output logic            st_idle,
  output logic [NSTQ-1:0] stq_av,
  // DTLB refill
  output logic            dt_req_v,
  output logic [26:0]     dt_req_vpn,
  input  logic            dt_req_rdy,
  input  logic            dt_fill_v,
  input  tlbe_t           dt_fill,
  // page-table reads
  input  logic            pt_req_v,
  input  logic [PLEN-1:0] pt_req_pa,
  output logic            pt_rsp_v,
  output logic [63:0]     pt_rsp_d,
  // L2
  output logic            rq_v,
  output logic [PLEN-1:6] rq_la,
  output logic [MSW-1:0]  rq_id,
  output logic            rq_pf,
  input  logic            rq_rdy,
  input  logic            ey_v,                 // early notice: data arrives in a few cycles
  input  logic [MSW-1:0]  ey_id,
  input  logic            rf_v,
  input  logic [MSW-1:0]  rf_id,
  input  logic [511:0]    rf_d,
  output logic            rf_rdy,
  output logic            wb_v,
  output logic [PLEN-1:6] wb_la,
  output logic [511:0]    wb_d,
  input  logic            wb_rdy,
  // uncached port
  output logic            mm_v, mm_we,
  output logic [PLEN-1:0] mm_a,
  output logic [1:0]      mm_sz,
  output logic [63:0]     mm_wd,
  input  logic            mm_ack,
  input  logic [63:0]     mm_rd,
  // FENCE.I support
  input  logic            dc_clean,
  output logic            dc_clean_done
);
  localparam int WAYS = 12;
  localparam int NDT  = 64;                      // DTLB entries
  localparam int NWB  = 8;

  // ------------------------------------------------------------------ helpers
  function automatic logic [5:0] msb64(input logic [63:0] x);
    logic [31:0] a; logic [15:0] b; logic [7:0] c; logic [3:0] d; logic [1:0] e; logic [5:0] r;
    r[5] = |x[63:32]; a = r[5] ? x[63:32] : x[31:0];
    r[4] = |a[31:16]; b = r[4] ? a[31:16] : a[15:0];
    r[3] = |b[15:8];  c = r[3] ? b[15:8]  : b[7:0];
    r[2] = |c[7:4];   d = r[2] ? c[7:4]   : c[3:0];
    r[1] = |d[3:2];   e = r[1] ? d[3:2]   : d[1:0];
    r[0] = e[1];
    return r;
  endfunction
  function automatic logic [5:0] lsb64(input logic [63:0] x);
    logic [31:0] a; logic [15:0] b; logic [7:0] c; logic [3:0] d; logic [1:0] e; logic [5:0] r;
    r[5] = ~|x[31:0]; a = r[5] ? x[63:32] : x[31:0];
    r[4] = ~|a[15:0]; b = r[4] ? a[31:16] : a[15:0];
    r[3] = ~|b[7:0];  c = r[3] ? b[15:8]  : b[7:0];
    r[2] = ~|c[3:0];  d = r[2] ? c[7:4]   : c[3:0];
    r[1] = ~|d[1:0];  e = r[1] ? d[3:2]   : d[1:0];
    r[0] = ~e[0];
    return r;
  endfunction
  // load-queue versions (NLDQ is a power of two, up to 128)
  function automatic logic [LQW-1:0] lsbl(input logic [NLDQ-1:0] x);
    logic [127:0] y; y = 128'(x);
    return y[63:0] != '0 ? LQW'(lsb64(y[63:0])) : LQW'({1'b1, lsb64(y[127:64])});
  endfunction
  function automatic logic [NLDQ-1:0] rngl(input ldqid_t h, input ldqid_t t);
    logic [NLDQ-1:0] mh, mt;
    mh = (NLDQ'(1) << h[LQW-1:0]) - NLDQ'(1); mt = (NLDQ'(1) << t[LQW-1:0]) - NLDQ'(1);
    return h == t ? '0 : h[LQW] == t[LQW] ? mt & ~mh : mt | ~mh;
  endfunction
  // occupied range [h, t) of a 64-entry circular queue
  function automatic logic [63:0] rng(input logic [6:0] h, input logic [6:0] t);
    logic [63:0] mh, mt;
    mh = (64'd1 << h[5:0]) - 64'd1; mt = (64'd1 << t[5:0]) - 64'd1;
    return h == t ? 64'd0 : h[6] == t[6] ? mt & ~mh : mt | ~mh;
  endfunction
  function automatic logic overlap(input logic [5:0] a, input logic [1:0] asz, input logic [5:0] b, input logic [1:0] bsz);
    return {1'b0, a} < {1'b0, b} + (7'd1 << bsz) && {1'b0, b} < {1'b0, a} + (7'd1 << asz);
  endfunction
  function automatic logic covers(input logic [5:0] s, input logic [1:0] ssz, input logic [5:0] l, input logic [1:0] lsz);
    return s <= l && {1'b0, l} + (7'd1 << lsz) <= {1'b0, s} + (7'd1 << ssz);
  endfunction

  // ------------------------------------------------------------------ data cache arrays
  logic [63:0]       db   [8][1024];             // [bank][{set, way}]
  logic [27:0]       dtag [64][WAYS];
  logic [WAYS-1:0]   dval [64];
  logic [WAYS-1:0]   ddty [64];
  logic [WAYS-1:0]   dmru [64];

  // miss registers
  logic [NMSHR-1:0]  ms_v, ms_sent, ms_pf;
  logic [PLEN-1:6]   ms_la [NMSHR];
  // write-back buffer
  logic [NWB-1:0]    wbb_v;
  logic [PLEN-1:6]   wbb_la [NWB];
  logic [511:0]      wbb_d  [NWB];
  logic [2:0]        wbb_h, wbb_t;

  // ------------------------------------------------------------------ load queue
  typedef enum logic [3:0] { L_IDLE, L_FLY, L_MSHR, L_TLB, L_STD, L_STC, L_HEAD, L_RTY, L_DONE, L_SPL } lst_e;
  lst_e              lq_st [NLDQ];
  ld_uop_t           lq_u  [NLDQ];
  logic [63:0]       lq_va [NLDQ];
  logic [PLEN-1:0]   lq_pa [NLDQ];
  logic [NLDQ-1:0]   lq_ex, lq_fv, lq_mm;
  stqid_t            lq_fi [NLDQ];
  logic [5:0]        lq_w  [NLDQ];
  logic [1:0][MRW-1:0] lq_mi [NLDQ];              // what the memory-renaming predictor said at rename
  logic [1:0][SQW-1:0] lq_ds [NLDQ];
  mrc_t [1:0]        lq_cf  [NLDQ];

  logic [LQW-1:0]    lh; assign lh = ldq_head[LQW-1:0];

  // ------------------------------------------------------------------ store queue
  logic [NSTQ-1:0]   sq_av, sq_dv, sq_nul, sq_amo, sq_amd, sq_lr, sq_io, sq_tw, sq_rt;
  logic [PLEN-1:0]   sq_pa [NSTQ];
  logic [63:0]       sq_va [NSTQ];
  sta_uop_t          sq_u  [NSTQ];
  logic [63:0]       sq_d  [NSTQ];
  logic [4:0]        sq_fn [NSTQ];
  preg_t             sq_pd [NSTQ];
  logic [NSTQ-1:0]   sq_pdv;
  robid_t            sq_id [NSTQ];
  logic [NSTQ-1:0]   sq_sp, sq_p2;                // crosses a line / second page still to be translated
  logic [PLEN-1:6]   sq_pb [NSTQ];                // line of the second part
  assign stq_av = sq_av;

  // ------------------------------------------------------------------ DTLB
  tlbe_t             tlb [NDT];
  logic [5:0]        tlb_rr;
  typedef struct packed { logic miss, pf, af, io; logic [PLEN-1:0] pa; } tr_t;
  function automatic tr_t xlate(input logic [63:0] va, input logic st, input tlbe_t e, input logic hit,
                                input logic vme, input logic [1:0] pv, input logic sm, input logic mx, input pmp_t pm);
    tr_t r; logic [27:0] ppn;
    r = '0; ppn = e.ppn;
    if (e.lvl != 2'd0) ppn[8:0]  = va[20:12];
    if (e.lvl == 2'd2) ppn[17:9] = va[29:21];
    r.pa = vme ? {ppn, va[11:0]} : va[PLEN-1:0];
    if (vme) begin
      if (va[63:39] != {25{va[38]}}) r.pf = 1'b1;
      else if (!hit) r.miss = 1'b1;
      else if (e.af) r.af = 1'b1;
      else if (e.pf || (pv == 2'd0 && !e.u) || (pv == 2'd1 && e.u && !sm)) r.pf = 1'b1;
      else if (st ? !(e.w && e.d) : !(e.r || (mx && e.x))) r.pf = 1'b1;
    end else if (va[63:PLEN] != '0) r.af = 1'b1;
    if (!r.miss && !r.pf && !r.af) begin
      r.io = pa_is_mmio(r.pa);
      if (!r.io && !pa_is_ram(r.pa)) r.af = 1'b1;
      if (!pmp_ok(pm, r.pa[PLEN-1:12], pv, !st, st, 1'b0)) r.af = 1'b1;
    end
    return r;
  endfunction

  // ------------------------------------------------------------------ replay scheduling (cycle T)
  typedef enum logic [1:0] { SP_NONE, SP_PTW, SP_AMO, SP_SC } sp_e;
  logic [NLDQ-1:0]   lq_act, lq_rdy; logic [63:0] sq_act;
  logic [NLD-1:0]    rq2_v;   logic [LQW-1:0] rq2_ix [NLD];
  sp_e               sp1;                         // special request in pipe 0, register-read stage
  logic              srp_v, srp2_v; logic [5:0] srp_ix, srp2_ix;
  assign lq_act = rngl(ldq_head, ldq_tail);
  assign sq_act = rng(stq_deq, stq_tail);
  always_comb for (int i = 0; i < NLDQ; i++) lq_rdy[i] = lq_st[i] == L_RTY;

  logic              amo_go, amo_busy, pt_go, pt_busy, pt_wait;
  logic [2:0]        amo_wait;
  logic [5:0]        dq;                          // store-queue head index
  assign dq = stq_deq[5:0];

  logic [NLD-1:0]    np_v; logic [LQW-1:0] np_ix [NLD]; sp_e np_sp;
  always_comb begin
    logic [NLDQ-1:0] c, hi, m;
    c = lq_rdy & lq_act;
    m = (NLDQ'(1) << ldq_head[LQW-1:0]) - NLDQ'(1); hi = '0;
    np_sp = amo_go ? (sq_fn[dq] == 5'h03 ? SP_SC : SP_AMO) : pt_go ? SP_PTW : SP_NONE;
    for (int p = 0; p < NLD; p++) begin
      hi = c & ~m;
      np_v[p] = c != '0 && !(p == 0 && np_sp != SP_NONE);
      np_ix[p] = hi != '0 ? lsbl(hi) : lsbl(c);
      if (np_v[p]) c = c & ~(NLDQ'(1) << np_ix[p]);
    end
  end
  for (genvar p = 0; p < NLD; p++) assign ld_block[p] = np_v[p] || (p == 0 && np_sp != SP_NONE);
  always_comb begin st_block = '0; st_block[0] = srp_v; end

  // ------------------------------------------------------------------ pipe registers
  logic [NLD-1:0]    ag_v, m1_v, m2_v, m3_v;
  logic [NLD-1:0]    ag_rp, m1_rp, m2_rp;
  sp_e               ag_sp, m1_sp, m2_sp, m3_sp;
  ld_uop_t           ag_u [NLD], m1_u [NLD], m2_u [NLD], m3_u [NLD];
  logic [63:0]       ag_b [NLD], ag_x [NLD], ag_va [NLD], m1_va [NLD], m2_va [NLD];
  logic [27:0]       m1_t [NLD][WAYS], m2_t [NLD][WAYS];
  logic [WAYS-1:0]   m1_vl [NLD], m2_vl [NLD];
  logic [127:0]      m1_d [NLD][WAYS], m2_d [NLD][WAYS];
  tr_t               m1_tr [NLD], m2_tr [NLD];
  logic [NLD-1:0]    m2_mis;                      // crosses a line
  logic [NLD-1:0]    m2_io_ok;
  logic [63:0]       mm_q;                        // uncached load data
  logic [NLD-1:0]    m3_fail;
  logic [127:0]      m3_d [NLD];
  logic [3:0]        m3_sh [NLD];

  // a load that crosses a line, running in two passes at the head of the machine
  logic              spl_v, spl_ph;
  logic [63:0]       spl_lo;
  logic [NLD-1:0]    m2_spl;                      // this pass belongs to it
  ldm_t              ag_l [NLD];
  logic [NLD-1:0]    ag_ok;                       // not cancelled by the load that produced the address
  always_comb for (int p = 0; p < NLD; p++) begin
    ag_va[p] = ag_b[p] + ag_x[p] + {{52{ag_u[p].imm[11]}}, ag_u[p].imm};
    ag_ok[p] = ag_v[p];
    for (int k = 0; k < NLD; k++) if (ag_l[p][k][2] && ld_cancel[k]) ag_ok[p] = 1'b0;
    // aligned 64-bit loads hand their data to a dependent load one cycle early
    lf_wk[p] = '0;
    lf_wk[p].v = ag_ok[p] && !(p == 0 && ag_sp != SP_NONE) && ag_u[p].pd_v && !ag_u[p].fp && ag_u[p].sz == 2'd3 && ag_va[p][2:0] == 3'd0
                 && !(spl_v && ag_rp[p] && ag_u[p].ldq == ldq_head);
    lf_wk[p].tag = {1'b0, ag_u[p].pd};
    lf_wk[p].ldm[p] = 3'b001;
    lf_wb[p].v = m2_v[p] && m2_u[p].pd_v && !m2_u[p].fp && m2_u[p].sz == 2'd3 && m2_va[p][2:0] == 3'd0;
    lf_wb[p].tag = m2_u[p].pd;
    lf_wb[p].data = m2_o[p] == O_FWD ? sq_d[m2_si[p]] : m2_o[p] == O_IO ? mm_q : m2_cd[p][63:0];
  end

  // M1: translation
  always_comb for (int p = 0; p < NLD; p++) begin
    tlbe_t e; logic h;
    e = '0; h = 1'b0;
    if (vm && m1_v[p]) for (int i = 0; i < NDT; i++)
      if (tlb[i].v && tlb[i].vpn[26:18] == m1_va[p][38:30] && (tlb[i].lvl == 2'd2 || tlb[i].vpn[17:9] == m1_va[p][29:21])
          && (tlb[i].lvl != 2'd0 || tlb[i].vpn[8:0] == m1_va[p][20:12])) begin e = tlb[i]; h = 1'b1; end
    m1_tr[p] = xlate(m1_va[p], 1'b0, e, h, vm && !(p == 0 && m1_sp != SP_NONE), p == 0 && m1_sp != SP_NONE ? 2'd3 : prv, sum, mxr, pmp);
  end
  for (genvar p = 0; p < NLD; p++) begin : g_lwk
    assign ld_wk[p].v   = m1_v[p] && m1_u[p].pd_v;
    assign ld_wk[p].tag = {m1_u[p].fp, m1_u[p].pd};
    always_comb begin ld_wk[p].ldm = '0; ld_wk[p].ldm[p] = 3'b010; end
  end

  // M2: hit detection, store-queue search, outcome
  typedef enum logic [3:0] { O_OK, O_FWD, O_IO, O_EXC, O_TLB, O_HEAD, O_STD, O_STC, O_MSHR, O_MISS, O_RTY, O_SPL, O_SP0 } out_e;
  out_e              m2_o [NLD];
  logic [WAYS-1:0]   m2_hw [NLD];
  logic [127:0]      m2_cd [NLD];
  logic [5:0]        m2_si [NLD];                 // matching store
  logic [MSW-1:0]    m2_mi [NLD];                 // matching miss register
  logic [NLD-1:0]    m2_ok;
  logic [NLD-1:0]    m2_ms;                       // memory-renamed: the predicted store's data is still in its queue slot
  logic [PLEN-1:6]   rfla1, rfla2; logic rfv1, rfv2;   // lines refilled in the last two cycles

  always_comb for (int p = 0; p < NLD; p++) begin
    logic [63:0] om, mt, lo; logic mh, wh, rh, sp; logic [PLEN-1:0] pa; logic [5:0] off;
    pa = m2_tr[p].pa; off = pa[5:0]; sp = p == 0 && m2_sp != SP_NONE;
    m2_cd[p] = '0; m2_si[p] = '0; m2_mi[p] = '0; om = '0; mt = '0; lo = '0; mh = 1'b0; wh = 1'b0; rh = 1'b0;
    for (int w = 0; w < WAYS; w++) begin
      m2_hw[p][w] = m2_v[p] && m2_vl[p][w] && m2_t[p][w] == pa[PLEN-1:12];
      if (m2_hw[p][w]) m2_cd[p] = m2_d[p][w];
    end
    m2_o[p] = O_OK;
    if (m2_v[p]) begin
      if (!sp) begin
        om = rng(stq_deq, m2_u[p].stq) & sq_av & ~sq_nul;
        for (int i = 0; i < NSTQ; i++)
          if (om[i]) mt[i] = sq_sp[i] ? sq_pa[i][PLEN-1:6] == pa[PLEN-1:6] || sq_pb[i] == pa[PLEN-1:6]
                                       : sq_pa[i][PLEN-1:6] == pa[PLEN-1:6] && overlap(sq_pa[i][5:0], sq_u[i].sz, off, m2_u[p].sz);
        lo = mt & ((64'd1 << m2_u[p].stq[5:0]) - 64'd1);
        m2_si[p] = lo != '0 ? msb64(lo) : msb64(mt);
      end
      for (int i = 0; i < NMSHR; i++) if (ms_v[i] && ms_la[i] == pa[PLEN-1:6]) begin mh = 1'b1; m2_mi[p] = MSW'(i); end
      for (int i = 0; i < NWB; i++) if (wbb_v[i] && wbb_la[i] == pa[PLEN-1:6]) wh = 1'b1;
      rh = (rfv1 && rfla1 == pa[PLEN-1:6]) || (rfv2 && rfla2 == pa[PLEN-1:6]);
      if (p == 0 && m2_sp == SP_SC) m2_o[p] = O_OK;
      else if (!sp && (m2_tr[p].pf || m2_tr[p].af || (m2_tr[p].io && (m2_spl[p] || (off[2:0] & 3'((4'd1 << m2_u[p].sz) - 4'd1)) != 3'd0)))) m2_o[p] = O_EXC;
      else if (!sp && m2_tr[p].miss) m2_o[p] = O_TLB;
      else if (!sp && m2_mis[p] && !m2_spl[p]) m2_o[p] = O_SPL;
      else if (!sp && m2_tr[p].io)   m2_o[p] = m2_io_ok[p] ? O_IO : O_HEAD;
      else if (mt != '0) begin
        if (!covers(sq_pa[m2_si[p]][5:0], sq_u[m2_si[p]].sz, off, m2_u[p].sz) || sq_io[m2_si[p]] || sq_sp[m2_si[p]]) m2_o[p] = O_STC;
        else if (!sq_dv[m2_si[p]]) m2_o[p] = O_STD;
        else m2_o[p] = O_FWD;
      end
      else if (m2_hw[p] != '0) m2_o[p] = O_OK;
      else if (mh) m2_o[p] = O_MSHR;
      else if (wh || rh) m2_o[p] = O_RTY;
      else m2_o[p] = O_MISS;
    end
    m2_ms[p] = (stq_tail - m2_u[p].ms) <= 7'd64;
    if (m2_v[p] && !sp && m2_u[p].mr) begin
      if (m2_o[p] == O_HEAD || m2_o[p] == O_SPL) begin m2_o[p] = O_OK; m2_ms[p] = 1'b0; end  // never touch a device for a mere check
      else if ((m2_o[p] == O_OK || m2_o[p] == O_FWD) && m2_ms[p] && !sq_dv[m2_u[p].ms[5:0]]) begin m2_o[p] = O_STD; m2_si[p] = m2_u[p].ms[5:0]; end
    end
    if (m2_v[p] && m2_spl[p] && !spl_ph && m2_o[p] == O_OK) m2_o[p] = O_SP0;                // first half done
    m2_ok[p] = m2_o[p] == O_OK || m2_o[p] == O_FWD || m2_o[p] == O_IO;
  end

  // ------------------------------------------------------------------ miss-register allocation: one per cycle
  logic              d1_miss; logic [PLEN-1:6] d1_la;
  logic              spf_v;   logic [PLEN-1:6] spf_la;          // store prefetch
  logic              hpf_v;   logic [PLEN-1:6] hpf_la;          // hardware prefetch
  logic              ma_v, ma_pf; logic [PLEN-1:6] ma_la; logic [MSW-1:0] ma_ix; logic ms_free;
  logic [NLD-1:0]    ma_ld;                                      // load p received the new register
  logic              ma_spf, ma_hpf;
  always_comb begin
    ms_free = 1'b0; ma_ix = '0;
    for (int i = NMSHR-1; i >= 0; i--) if (!ms_v[i]) begin ms_free = 1'b1; ma_ix = MSW'(i); end
    ma_v = 1'b0; ma_la = '0; ma_pf = 1'b0; ma_ld = '0; ma_spf = 1'b0; ma_hpf = 1'b0;
    if (ms_free) begin
      if (d1_miss) begin ma_v = 1'b1; ma_la = d1_la; end
      else begin
        for (int p = 0; p < NLD; p++) if (!ma_v && m2_v[p] && m2_o[p] == O_MISS && !killed(kill, m2_u[p].id)) begin ma_v = 1'b1; ma_la = m2_tr[p].pa[PLEN-1:6]; ma_ld[p] = 1'b1; end
        for (int p = 0; p < NLD; p++) if (ma_v && m2_v[p] && m2_o[p] == O_MISS && m2_tr[p].pa[PLEN-1:6] == ma_la) ma_ld[p] = 1'b1;
        if (!ma_v && spf_v) begin ma_v = 1'b1; ma_la = spf_la; ma_pf = 1'b1; ma_spf = 1'b1; end
        else if (!ma_v && hpf_v && !hp_hit && ms_cnt < 5'(NMSHR-5)) begin ma_v = 1'b1; ma_la = hpf_la; ma_pf = 1'b1; ma_hpf = 1'b1; end
      end
    end
  end

  // ------------------------------------------------------------------ store-address pipe
  logic [NST-1:0]    sa_v, s1_v, s2_v;
  sta_uop_t          sa_u [NST], s1_u [NST], s2_u [NST];
  logic [63:0]       sa_b [NST], sa_va [NST], s1_va [NST];
  tr_t               s1_tr [NST];
  logic [NST-1:0]    s1_ma, s1_ok, s1_x;
  logic [NST-1:0]    sa_2, s1_2, s1_cr;           // pass for the second page; crosses a line
  always_comb for (int p = 0; p < NST; p++) begin
    tlbe_t e; logic h; logic [2:0] am;
    sa_va[p] = sa_b[p] + {{52{sa_u[p].imm[11]}}, sa_u[p].imm};
    e = '0; h = 1'b0;
    if (vm && s1_v[p]) for (int i = 0; i < NDT; i++)
      if (tlb[i].v && tlb[i].vpn[26:18] == s1_va[p][38:30] && (tlb[i].lvl == 2'd2 || tlb[i].vpn[17:9] == s1_va[p][29:21])
          && (tlb[i].lvl != 2'd0 || tlb[i].vpn[8:0] == s1_va[p][20:12])) begin e = tlb[i]; h = 1'b1; end
    s1_tr[p] = xlate(s1_va[p], !s1_u[p].lr, e, h, vm, prv, sum, mxr, pmp);
    am = 3'((4'd1 << s1_u[p].sz) - 4'd1);
    s1_ma[p] = s1_u[p].amo && (s1_va[p][2:0] & am) != 3'd0;
    s1_cr[p] = !s1_u[p].amo && !s1_2[p] && {1'b0, s1_va[p][5:0]} + (7'd1 << s1_u[p].sz) > 7'd64;
    if (s1_tr[p].io && (s1_u[p].amo || s1_2[p] || (s1_va[p][2:0] & am) != 3'd0)) s1_tr[p].af = 1'b1;
    s1_x[p]  = s1_v[p] && (s1_ma[p] || s1_tr[p].pf || s1_tr[p].af);
    s1_ok[p] = s1_v[p] && !s1_x[p] && !s1_tr[p].miss && !(s1_cr[p] && s1_va[p][11:6] == 6'h3F);     // the next page has to be checked first
  end
  // ordering check: younger loads that already read this address (one cycle after the address became visible)
  logic [NST-1:0]    vio_v; logic [LQW-1:0] vio_ix [NST];
  always_comb for (int p = 0; p < NST; p++) begin
    logic [NLDQ-1:0] ym, vm_, hi; logic [5:0] si;
    ym = '0; vm_ = '0; si = s2_u[p].stq[5:0]; hi = '0;
    if (s2_v[p] && !s2_u[p].lr) begin
      ym = rngl(s2_u[p].ldq, ldq_tail) & lq_ex;
      for (int i = 0; i < NLDQ; i++)
        if (ym[i]) vm_[i] = (sq_sp[si] ? lq_pa[i][PLEN-1:6] == sq_pa[si][PLEN-1:6] || lq_pa[i][PLEN-1:6] == sq_pb[si] :
                             lq_pa[i][PLEN-1:6] == sq_pa[si][PLEN-1:6] && overlap(sq_pa[si][5:0], s2_u[p].sz, lq_pa[i][5:0], lq_u[i].sz))
                            && !(lq_fv[i] && stq_older(s2_u[p].stq, lq_fi[i]));
    end
    hi = vm_ & ~((NLDQ'(1) << s2_u[p].ldq[LQW-1:0]) - NLDQ'(1));
    vio_v[p]  = vm_ != '0;
    vio_ix[p] = hi != '0 ? lsbl(hi) : lsbl(vm_);
    vio_x[p] = '0;
    vio_x[p].v = vio_v[p]; vio_x[p].replay = 1'b1; vio_x[p].id = lq_u[vio_ix[p]].id;
    vio_x[p].tval = {57'b0, 7'(lq_u[vio_ix[p]].stq - s2_u[p].stq)};
    sta_done[p].v = s2_v[p] && !s2_u[p].amo; sta_done[p].id = s2_u[p].id;
    sta_x[p] = '0;
    sta_x[p].v = s1_x[p]; sta_x[p].id = s1_u[p].id; sta_x[p].tval = s1_va[p];
    sta_x[p].cause = s1_ma[p] ? (s1_u[p].lr ? 4'd4 : 4'd6) : s1_tr[p].pf ? (s1_u[p].lr ? 4'd13 : 4'd15) : (s1_u[p].lr ? 4'd5 : 4'd7);
  end

  // ------------------------------------------------------------------ store drain: committed stores -> L1D, up to two per cycle to one line
  stqid_t            dp;                           // next store to launch
  logic              rf_fire, rf_fire1;
  logic              d0_v, d1_v, d1_nop, d0_nop, d0_pair, d1_kill, d1_hit;
  logic              d1_pair, d1_wr;
  stqid_t            d1_p;
  logic [27:0]       d1_t [WAYS];
  logic [WAYS-1:0]   d1_vl, d1_hw;
  logic              dph, d1_ph, d1_sp;            // second step of a split store
  logic [7:0]        d1_m0;
  logic [5:0]        d1_o0, d1_o1; logic [1:0] d1_s1; logic [63:0] d1_d0, d1_d1;
  logic [1:0]        d2_n, d3_n;
  logic              io_st;                        // uncached store at the queue head
  logic [5:0]        dpi, dpi1;
  assign dpi = dp[5:0]; assign dpi1 = dp[5:0] + 6'd1;
  always_comb begin
    for (int w = 0; w < WAYS; w++) d1_hw[w] = d1_vl[w] && d1_t[w] == d1_la[PLEN-1:12];
    d1_hit  = d1_hw != '0;
    d1_wr   = d1_v && !d1_nop && d1_hit && !rf_fire && !rf_fire1;
    d1_kill = d1_v && !d1_nop && !d1_wr;
    d1_miss = 1'b0;
    if (d1_v && !d1_nop && !d1_hit && !rf_fire && !rf_fire1) begin
      d1_miss = 1'b1;
      for (int i = 0; i < NMSHR; i++) if (ms_v[i] && ms_la[i] == d1_la) d1_miss = 1'b0;
      for (int i = 0; i < NWB; i++) if (wbb_v[i] && wbb_la[i] == d1_la) d1_miss = 1'b0;
    end
    d0_v = dp != stq_cm && !sq_io[dpi] && !d1_kill;
    d0_nop = sq_nul[dpi];
    d0_pair = d0_v && !d0_nop && (dp + 7'd1) != stq_cm && !sq_io[dpi1] && !sq_nul[dpi1] && !sq_sp[dpi] && !sq_sp[dpi1] && sq_pa[dpi1][PLEN-1:6] == sq_pa[dpi][PLEN-1:6];
    io_st = dp != stq_cm && sq_io[dpi] && !sq_nul[dpi] && dp == stq_deq;
  end
  assign st_idle = stq_deq == stq_cm;

  // ------------------------------------------------------------------ refill
  logic [PLEN-1:6]   rf_la;
  logic [5:0]        rf_set; logic [3:0] rf_way; logic [WAYS-1:0] rf_wm;
  logic              rf_dirty, wbb_full, cl_run;
  logic [5:0]        cl_set; logic [3:0] cl_way; logic cl_push;
  assign rf_la    = ms_la[rf_id];
  assign rf_set   = rf_la[11:6];
  assign wbb_full = &wbb_v;
  assign rf_rdy   = !wbb_full && !cl_run;
  assign rf_fire  = rf_v && rf_rdy;
  always_comb begin
    rf_way = '0;
    for (int w = WAYS-1; w >= 0; w--) if (!dmru[rf_set][w]) rf_way = 4'(w);
    for (int w = WAYS-1; w >= 0; w--) if (!dval[rf_set][w]) rf_way = 4'(w);
    rf_wm = '0; rf_wm[rf_way] = 1'b1;
    rf_dirty = dval[rf_set][rf_way] && ddty[rf_set][rf_way];
  end
  assign cl_push = cl_run && !wbb_full && dval[cl_set][cl_way] && ddty[cl_set][cl_way];
  assign wb_v = wbb_v[wbb_h]; assign wb_la = wbb_la[wbb_h]; assign wb_d = wbb_d[wbb_h];

  // miss request to L2, demand first
  always_comb begin
    rq_v = 1'b0; rq_id = '0;
    for (int i = NMSHR-1; i >= 0; i--) if (ms_v[i] && !ms_sent[i] && ms_pf[i]) begin rq_v = 1'b1; rq_id = MSW'(i); end
    for (int i = NMSHR-1; i >= 0; i--) if (ms_v[i] && !ms_sent[i] && !ms_pf[i]) begin rq_v = 1'b1; rq_id = MSW'(i); end
    rq_la = ms_la[rq_id]; rq_pf = ms_pf[rq_id];
  end

  // ------------------------------------------------------------------ prefetchers
  stqid_t            pfp;                          // walks ahead of the drain pointer
  logic              pf_hit;
  assign spf_la = sq_pa[pfp[5:0]][PLEN-1:6];
  always_comb begin
    pf_hit = 1'b0;
    for (int w = 0; w < WAYS; w++) if (dval[spf_la[11:6]][w] && dtag[spf_la[11:6]][w] == spf_la[PLEN-1:12]) pf_hit = 1'b1;
    for (int i = 0; i < NMSHR; i++) if (ms_v[i] && ms_la[i] == spf_la) pf_hit = 1'b1;
    for (int i = 0; i < NWB; i++) if (wbb_v[i] && wbb_la[i] == spf_la) pf_hit = 1'b1;
    spf_v = pfp != stq_cm && !sq_io[pfp[5:0]] && !sq_nul[pfp[5:0]] && !pf_hit && !rf_fire;
  end

  // stride / stream prefetcher: watches completed demand loads, runs ahead of regular line-to-line streams
  localparam int NSTR = 8;
  typedef struct packed { logic v; logic dir; logic [1:0] conf; logic [PLEN-1:6] last, next; logic [2:0] lru; } str_t;
  str_t              st_t [NSTR];
  logic              tr_v; logic [PLEN-1:6] tr_la; logic tr_miss;
  logic [2:0]        str_rr, str_pi;
  logic              hp_hit;
  always_comb begin
    str_pi = '0; hpf_v = 1'b0; hpf_la = '0; hp_hit = 1'b0;
    for (int i = 0; i < NSTR; i++) if (st_t[i].v && st_t[i].conf >= 2'd2 && !hpf_v) begin
      // stay at most eight lines ahead, never leave the page
      if ((st_t[i].dir ? st_t[i].last - st_t[i].next : st_t[i].next - st_t[i].last) <= 34'd8 && st_t[i].next[PLEN-1:12] == st_t[i].last[PLEN-1:12]) begin
        hpf_v = 1'b1; hpf_la = st_t[i].next; str_pi = 3'(i);
      end
    end
    for (int w = 0; w < WAYS; w++) if (dval[hpf_la[11:6]][w] && dtag[hpf_la[11:6]][w] == hpf_la[PLEN-1:12]) hp_hit = 1'b1;
    for (int i = 0; i < NMSHR; i++) if (ms_v[i] && ms_la[i] == hpf_la) hp_hit = 1'b1;
    for (int i = 0; i < NWB; i++) if (wbb_v[i] && wbb_la[i] == hpf_la) hp_hit = 1'b1;
  end
  // leave some miss registers for demand misses
  logic [4:0] ms_cnt;
  assign ms_cnt = 5'($countones(ms_v));

  // ------------------------------------------------------------------ atomic unit
  logic              res_v; logic [PLEN-1:6] res_la;
  logic [63:0]       m3_old, amo_new;
  logic [127:0]      m3_x [NLD];
  logic              sc_ok;
  logic [NLD-1:0]    m3_fw, m3_ms, m3_live;       // forwarded; renamed load can be checked; predicted store still queued
  logic [SQW-1:0]    m3_fd [NLD];                 // distance to the forwarding store
  logic [63:0]       m3_sd [NLD];                 // data register of the predicted store
  mrt_t              mr_tn;
  assign amo_go = sq_amo[dq] && stq_deq != stq_tail && sq_av[dq] && (sq_amd[dq] || sq_lr[dq]) && rob_head_v && rob_head == sq_id[dq]
                  && !amo_busy && dp == stq_deq && amo_wait == 3'd0;
  assign sc_ok = res_v && res_la == sq_pa[dq][PLEN-1:6];
  assign pt_go = pt_req_v && !pt_busy && !pt_wait && !pt_rsp_v;

  // ------------------------------------------------------------------ M3: alignment, results
  always_comb for (int p = 0; p < NLD; p++) begin
    logic [63:0] v; ld_uop_t u;
    u = m3_u[p];
    m3_x[p] = m3_d[p] >> {m3_sh[p], 3'b0};
    v = m3_x[p][63:0];
    unique case (u.sz)
      2'd0: v = {{56{v[7]  && !u.uns}}, v[7:0]};
      2'd1: v = {{48{v[15] && !u.uns}}, v[15:0]};
      2'd2: v = {{32{(v[31] && !u.uns) || u.fp}}, v[31:0]};
      default: ;
    endcase
    if (p == 0 && m3_sp == SP_SC) v = {63'b0, !sc_ok};
    ld_iwb[p].v = m3_v[p] && u.pd_v && !u.fp; ld_iwb[p].tag = u.pd; ld_iwb[p].data = v;
    ld_fwb[p].v = m3_v[p] && u.pd_v && u.fp;  ld_fwb[p].tag = u.pd; ld_fwb[p].data = v;
    ld_done[p].v = m3_v[p] && !(p == 0 && m3_sp == SP_PTW); ld_done[p].id = u.id;
    ld_x[p] = '0;
    ld_x[p].v = m2_v[p] && m2_o[p] == O_EXC; ld_x[p].id = m2_u[p].id; ld_x[p].tval = m2_va[p];
    ld_x[p].cause = m2_tr[p].pf ? 4'd13 : 4'd5;
    mr_x[p] = '0;
    mr_x[p].v = m3_v[p] && u.mr && !(p == 0 && m3_sp != SP_NONE) && !(m3_ms[p] && v == m3_sd[p]);
    mr_x[p].replay = 1'b1; mr_x[p].id = u.id; mr_x[p].tval[8] = 1'b1;
  end
  // training: a load whose complete result equals the data register of the store that forwarded to it can be renamed next
  // time.  One message per cycle; reports of failures go first, or a busy neighbour could suppress them for ever.
  always_comb begin
    logic [LQW-1:0] q; logic eq; mrt_t t;
    mr_tn = '0; q = '0; eq = 1'b0; t = '0;
    for (int p = 0; p < NLD; p++) if (m3_v[p] && !(p == 0 && m3_sp != SP_NONE) && (m3_u[p].pd_v || m3_u[p].mr)) begin
      q = m3_u[p].ldq[LQW-1:0];
      t = '0; t.ix = lq_mi[q]; t.ds = m3_fd[p];
      eq = m3_fw[p] && (m3_u[p].fp ? ld_fwb[p].data : ld_iwb[p].data) == m3_d[p][63:0];
      if (m3_u[p].mr) begin t.v = mr_x[p].v; t.wrong = 1'b1; end
      else if (eq) begin t.v = !(lq_cf[q][0].c == 5'd31 && lq_ds[q][0] == m3_fd[p]); t.good = 1'b1; end
      else t.v = (lq_cf[q][0].c != '0 || lq_cf[q][1].c != '0) && (m3_fw[p] || m3_live[p]);
      if (t.v && (!mr_tn.v || (t.wrong && !mr_tn.wrong))) mr_tn = t;
    end
  end
  assign m3_old = ld_iwb[0].data;
  always_comb begin
    logic [63:0] a, b; logic lt;
    a = m3_old; b = m3_u[0].sz == 2'd2 ? {{32{sq_d[dq][31]}}, sq_d[dq][31:0]} : sq_d[dq];
    lt = sq_fn[dq][3] ? a < b : $signed(a) < $signed(b);
    unique case (sq_fn[dq])
      5'h00: amo_new = a + b;
      5'h01: amo_new = b;
      5'h04: amo_new = a ^ b;
      5'h08: amo_new = a | b;
      5'h0C: amo_new = a & b;
      5'h10, 5'h18: amo_new = lt ? a : b;
      default:      amo_new = lt ? b : a;
    endcase
  end

  // ------------------------------------------------------------------ uncached port
  typedef enum logic [1:0] { U_IDLE, U_LD, U_ST, U_GAP } ust_e;
  ust_e ust;
  assign mm_v  = ust == U_LD || ust == U_ST;
  assign mm_we = ust == U_ST;
  assign mm_a  = ust == U_ST ? sq_pa[dq] : lq_pa[lh];
  assign mm_sz = ust == U_ST ? sq_u[dq].sz : lq_u[lh].sz;
  assign mm_wd = sq_d[dq];

  // ==================================================================== sequential part
  logic dt_busy;
  always_ff @(posedge clk) begin
    // ---------------------------------------------------------------- scheduling
    rq2_v <= '0;
    for (int p = 0; p < NLD; p++) begin
      rq2_ix[p] <= np_ix[p];
      if (np_v[p] && !kill.flush) begin rq2_v[p] <= 1'b1; lq_st[np_ix[p]] <= L_FLY; end
    end
    sp1 <= np_sp;
    if (np_sp == SP_AMO || np_sp == SP_SC) amo_busy <= 1'b1;
    if (np_sp == SP_PTW) pt_busy <= 1'b1;

    // ---------------------------------------------------------------- AG
    for (int p = 0; p < NLD; p++) begin
      ag_v[p] <= 1'b0; ag_rp[p] <= 1'b0; ag_l[p] <= '0; ag_x[p] <= '0;
      if (rq2_v[p]) begin
        ag_v[p] <= lq_act[rq2_ix[p]] && !killed(kill, lq_u[rq2_ix[p]].id); ag_rp[p] <= 1'b1;
        ag_u[p] <= lq_u[rq2_ix[p]]; ag_u[p].imm <= '0;
        ag_b[p] <= spl_v && spl_ph && rq2_ix[p] == lh ? {lq_va[rq2_ix[p]][63:6] + 58'd1, 6'b0} : lq_va[rq2_ix[p]];
      end else if (lr_v[p]) begin
        ag_v[p] <= !killed(kill, lr_u[p].id);
        ag_u[p] <= lr_u[p]; ag_b[p] <= lr_a[p]; ag_x[p] <= lr_x[p];
        for (int k = 0; k < NLD; k++) ag_l[p][k] <= {lr_l[p][k][1:0], 1'b0};
      end
    end
    ag_sp <= sp1;
    if (sp1 != SP_NONE) begin
      ag_v[0] <= 1'b1; ag_rp[0] <= 1'b1;
      ag_u[0] <= '0;
      ag_u[0].sz <= sp1 == SP_PTW ? 2'd3 : sq_u[dq].sz;
      ag_u[0].pd <= sq_pd[dq]; ag_u[0].pd_v <= sp1 != SP_PTW && sq_pdv[dq]; ag_u[0].id <= sq_id[dq];
      ag_b[0] <= sp1 == SP_PTW ? {24'b0, pt_req_pa} : {24'b0, sq_pa[dq]};
    end

    // ---------------------------------------------------------------- M1
    m1_v <= '0;
    m1_sp <= ag_sp;
    for (int p = 0; p < NLD; p++) if (ag_ok[p]) begin
      logic [5:0] set; logic [2:0] b;
      set = ag_va[p][11:6]; b = ag_va[p][5:3];
      m1_v[p] <= (p == 0 && ag_sp != SP_NONE) || !killed(kill, ag_u[p].id);
      m1_rp[p] <= ag_rp[p]; m1_u[p] <= ag_u[p]; m1_va[p] <= ag_va[p];
      for (int w = 0; w < WAYS; w++) begin
        m1_t[p][w] <= dtag[set][w];
        m1_d[p][w] <= {b == 3'd7 ? 64'd0 : db[b + 3'd1][{set, 4'(w)}], db[b][{set, 4'(w)}]};
      end
      m1_vl[p] <= dval[set];
      if (!ag_rp[p]) begin lq_u[ag_u[p].ldq[LQW-1:0]] <= ag_u[p]; lq_va[ag_u[p].ldq[LQW-1:0]] <= ag_va[p]; lq_st[ag_u[p].ldq[LQW-1:0]] <= L_FLY; end
    end

    // ---------------------------------------------------------------- M2
    m2_v <= '0;
    m2_sp <= m1_sp;
    for (int p = 0; p < NLD; p++) if (m1_v[p]) begin
      m2_v[p] <= (p == 0 && m1_sp != SP_NONE) || !killed(kill, m1_u[p].id);
      m2_rp[p] <= m1_rp[p]; m2_u[p] <= m1_u[p]; m2_va[p] <= m1_va[p]; m2_t[p] <= m1_t[p]; m2_vl[p] <= m1_vl[p]; m2_d[p] <= m1_d[p];
      m2_tr[p] <= m1_tr[p];
      m2_mis[p] <= {1'b0, m1_va[p][5:0]} + (7'd1 << m1_u[p].sz) > 7'd64;
      m2_io_ok[p] <= m1_rp[p] && lq_mm[m1_u[p].ldq[LQW-1:0]];
      m2_spl[p] <= spl_v && m1_rp[p] && m1_u[p].ldq == ldq_head && !(p == 0 && m1_sp != SP_NONE);
    end

    // ---------------------------------------------------------------- M2 outcome -> load queue, M3
    m3_v <= '0; ld_cancel <= '0; m3_sp <= m2_sp; mr_t <= mr_tn;
    for (int p = 0; p < NLD; p++) if (m2_v[p]) begin
      logic [LQW-1:0] q; logic sp;
      q = m2_u[p].ldq[LQW-1:0]; sp = p == 0 && m2_sp != SP_NONE;
      m3_u[p] <= m2_u[p];
      m3_v[p] <= m2_ok[p] && (sp || !killed(kill, m2_u[p].id));
      ld_cancel[p] <= !m2_ok[p];
      m3_d[p]  <= m2_spl[p] ? {64'b0, spl_lo | (m2_cd[p][63:0] << {4'd8 - {1'b0, lq_va[lh][2:0]}, 3'b0})} : m2_o[p] == O_FWD ? {64'b0, sq_d[m2_si[p]]} : m2_o[p] == O_IO ? {64'b0, mm_q} : m2_cd[p];
      m3_sh[p] <= m2_spl[p] ? 4'd0 : m2_o[p] == O_FWD ? 4'(m2_tr[p].pa[5:0] - sq_pa[m2_si[p]][5:0]) : m2_o[p] == O_IO ? 4'd0 : {1'b0, m2_tr[p].pa[2:0]};
      m3_fw[p] <= m2_o[p] == O_FWD; m3_ms[p] <= m2_ms[p]; m3_sd[p] <= sq_d[m2_u[p].ms[5:0]];
      m3_fd[p] <= SQW'(m2_u[p].stq[SQW-1:0] - m2_si[p]);
      m3_live[p] <= (m2_u[p].stq - stq_deq) >= (SQW+1)'(lq_cf[q][0].c != '0 ? lq_ds[q][0] : lq_ds[q][1]);
      if (m2_o[p] == O_OK && m2_hw[p] != '0)
        dmru[m2_tr[p].pa[11:6]] <= (dmru[m2_tr[p].pa[11:6]] | m2_hw[p]) == '1 ? m2_hw[p] : dmru[m2_tr[p].pa[11:6]] | m2_hw[p];
      if (!sp && !killed(kill, m2_u[p].id)) begin
        lq_pa[q] <= m2_tr[p].pa;
        lq_ex[q] <= m2_ok[p];
        lq_fv[q] <= m2_o[p] == O_FWD;
        lq_fi[q] <= {m2_si[p] < m2_u[p].stq[5:0] ? m2_u[p].stq[6] : !m2_u[p].stq[6], m2_si[p]};
        if (m2_spl[p] && (m2_ok[p] || m2_o[p] == O_EXC)) spl_v <= 1'b0;
        unique case (m2_o[p])
          O_TLB:  begin lq_st[q] <= L_TLB; end
          O_HEAD: lq_st[q] <= L_HEAD;
          O_STD:  begin lq_st[q] <= L_STD; lq_w[q] <= m2_si[p]; end
          O_STC:  begin lq_st[q] <= L_STC; lq_w[q] <= m2_si[p]; end
          O_MSHR: begin lq_st[q] <= L_MSHR; lq_w[q] <= {2'b0, m2_mi[p]}; end
          O_MISS: begin lq_st[q] <= ma_ld[p] ? L_MSHR : L_RTY; lq_w[q] <= {2'b0, ma_ix}; end
          O_RTY:  lq_st[q] <= L_RTY;
          O_SPL:  lq_st[q] <= L_SPL;
          O_SP0:  begin lq_st[q] <= L_RTY; spl_ph <= 1'b1; spl_lo <= m2_cd[p][63:0] >> {m2_va[p][2:0], 3'b0}; end
          default: lq_st[q] <= L_DONE;
        endcase
      end
    end

    // ---------------------------------------------------------------- wake sleeping loads (level-sensitive)
    for (int i = 0; i < NLDQ; i++) begin
      unique case (lq_st[i])
        L_MSHR: if (!ms_v[lq_w[i][MSW-1:0]] || (ey_v && ey_id == lq_w[i][MSW-1:0])) lq_st[i] <= L_RTY;
        L_TLB:  if (dt_fill_v || (!dt_busy && !dt_req_v)) lq_st[i] <= L_RTY;
        L_STD:  if (sq_dv[lq_w[i]] || sq_nul[lq_w[i]] || (di_v[0] && di_ix[0] == lq_w[i]) || (di_v[1] && di_ix[1] == lq_w[i])) lq_st[i] <= L_RTY;
        L_STC:  if (!sq_act[lq_w[i]] || sq_nul[lq_w[i]]) lq_st[i] <= L_RTY;
        default: ;
      endcase
    end

    // ---------------------------------------------------------------- DTLB
    if (dt_req_v && dt_req_rdy) begin dt_req_v <= 1'b0; dt_busy <= 1'b1; end
    if (dt_fill_v) begin dt_busy <= 1'b0; tlb[tlb_rr] <= dt_fill; tlb_rr <= tlb_rr + 6'd1; end
    if (!dt_req_v && !dt_busy && !dt_fill_v) begin
      for (int p = NLD-1; p >= 0; p--) if (m2_v[p] && m2_o[p] == O_TLB) begin dt_req_v <= 1'b1; dt_req_vpn <= m2_va[p][38:12]; end
      for (int p = NST-1; p >= 0; p--) if (s1_v[p] && !s1_x[p] && s1_tr[p].miss) begin dt_req_v <= 1'b1; dt_req_vpn <= s1_va[p][38:12]; end
    end
    if (kill.flush) for (int i = 0; i < NDT; i++) if (tlb[i].pf || tlb[i].af) tlb[i].v <= 1'b0;
    if (inv_tlb) for (int i = 0; i < NDT; i++) tlb[i].v <= 1'b0;

    // ---------------------------------------------------------------- store address / data
    srp_v <= 1'b0; srp2_v <= srp_v; srp2_ix <= srp_ix;
    begin
      logic [63:0] c, hi;
      c = sq_rt & sq_act; hi = c & ~((64'd1 << dq) - 64'd1);
      if (c != '0 && !kill.flush) begin
        srp_v <= 1'b1; srp_ix <= hi != '0 ? lsb64(hi) : lsb64(c);
        sq_rt[hi != '0 ? lsb64(hi) : lsb64(c)] <= 1'b0;
      end
    end
    sa_v <= '0; s1_v <= '0; s2_v <= '0;
    for (int p = 0; p < NST; p++) begin
      if (p == 0 && srp2_v) begin
        sa_v[p] <= sq_act[srp2_ix] && !killed(kill, sq_u[srp2_ix].id); sa_u[p] <= sq_u[srp2_ix]; sa_u[p].imm <= '0;
        sa_2[p] <= sq_p2[srp2_ix]; sa_b[p] <= sq_p2[srp2_ix] ? {sq_va[srp2_ix][63:12] + 52'd1, 12'b0} : sq_va[srp2_ix];
      end else if (sr_v[p]) begin
        sa_v[p] <= !killed(kill, sr_u[p].id); sa_u[p] <= sr_u[p]; sa_b[p] <= sr_a[p]; sa_2[p] <= 1'b0;
      end
      if (sa_v[p]) begin
        s1_v[p] <= !killed(kill, sa_u[p].id); s1_u[p] <= sa_u[p]; s1_va[p] <= sa_va[p]; s1_2[p] <= sa_2[p];
        if (!sa_2[p]) sq_va[sa_u[p].stq[5:0]] <= sa_va[p];
        sq_u[sa_u[p].stq[5:0]] <= sa_u[p];
      end
      if (s1_v[p] && !killed(kill, s1_u[p].id)) begin
        s2_v[p] <= s1_ok[p]; s2_u[p] <= s1_u[p];
        if (s1_ok[p]) begin
          sq_av[s1_u[p].stq[5:0]] <= 1'b1; sq_io[s1_u[p].stq[5:0]] <= s1_tr[p].io;
          sq_pb[s1_u[p].stq[5:0]] <= s1_2[p] ? s1_tr[p].pa[PLEN-1:6] : s1_tr[p].pa[PLEN-1:6] + 34'd1;
        end
        if (s1_ok[p] || (!s1_x[p] && !s1_tr[p].miss)) begin
          if (!s1_2[p]) sq_pa[s1_u[p].stq[5:0]] <= s1_tr[p].pa;
          sq_sp[s1_u[p].stq[5:0]] <= s1_2[p] || s1_cr[p];
        end
        if (!s1_ok[p] && !s1_x[p] && !s1_tr[p].miss) begin sq_p2[s1_u[p].stq[5:0]] <= 1'b1; sq_tw[s1_u[p].stq[5:0]] <= 1'b1; end    // go round once more for the next page
        if (!s1_x[p] && s1_tr[p].miss) sq_tw[s1_u[p].stq[5:0]] <= 1'b1;
      end
    end
    if (dt_fill_v || (!dt_busy && !dt_req_v)) begin sq_rt <= (sq_rt | sq_tw); sq_tw <= '0;
      for (int p = 0; p < NST; p++) if (s1_v[p] && !s1_x[p] && !s1_ok[p]) sq_tw[s1_u[p].stq[5:0]] <= 1'b1;
      if ((sq_rt & sq_act) != '0 && !kill.flush) begin
        logic [63:0] c, hi; c = sq_rt & sq_act; hi = c & ~((64'd1 << dq) - 64'd1);
        sq_rt[hi != '0 ? lsb64(hi) : lsb64(c)] <= 1'b0;
      end
    end
    for (int p = 0; p < NST; p++) begin
      std_done[p] <= '0;
      if (dr_v[p] && !killed(kill, dr_u[p].id)) begin
        sq_d[dr_u[p].stq[5:0]] <= dr_d[p];
        if (sq_amo[dr_u[p].stq[5:0]]) sq_amd[dr_u[p].stq[5:0]] <= 1'b1;
        else begin sq_dv[dr_u[p].stq[5:0]] <= 1'b1; std_done[p].v <= 1'b1; std_done[p].id <= dr_u[p].id; end
      end
    end

    // ---------------------------------------------------------------- atomics finish
    if (amo_wait != 3'd0) amo_wait <= amo_wait - 3'd1;
    if (m2_v[0] && (m2_sp == SP_AMO) && !m2_ok[0]) begin amo_busy <= 1'b0; amo_wait <= 3'd7; end
    if (m3_v[0] && (m3_sp == SP_AMO || m3_sp == SP_SC)) begin
      amo_busy <= 1'b0; sq_amo[dq] <= 1'b0;
      if (m3_sp == SP_SC) begin
        res_v <= 1'b0;
        if (sc_ok) sq_dv[dq] <= 1'b1; else sq_nul[dq] <= 1'b1;
      end else if (sq_lr[dq]) begin
        res_v <= 1'b1; res_la <= sq_pa[dq][PLEN-1:6];
      end else begin sq_d[dq] <= amo_new; sq_dv[dq] <= 1'b1; end
    end
    // page-table reads
    pt_rsp_v <= 1'b0; pt_wait <= 1'b0;
    if (m2_v[0] && m2_sp == SP_PTW && !m2_ok[0]) begin pt_busy <= 1'b0; pt_wait <= 1'b1; end
    if (m3_v[0] && m3_sp == SP_PTW) begin pt_busy <= 1'b0; pt_rsp_v <= 1'b1; pt_rsp_d <= m3_x[0][63:0]; end

    // ---------------------------------------------------------------- drain pipeline
    d1_v <= 1'b0; d2_n <= '0; d3_n <= d2_n;
    if (d0_v) begin
      logic [PLEN-1:6] la; logic [3:0] n1;
      la = sq_sp[dpi] && dph ? sq_pb[dpi] : sq_pa[dpi][PLEN-1:6];
      n1 = 4'd8 - {1'b0, sq_pa[dpi][2:0]};                    // bytes of a split store that go to the first line
      d1_v <= 1'b1; d1_nop <= d0_nop; d1_pair <= d0_pair; d1_p <= dp; d1_la <= la; d1_sp <= sq_sp[dpi] && !d0_nop; d1_ph <= dph;
      d1_vl <= dval[la[11:6]];
      for (int w = 0; w < WAYS; w++) d1_t[w] <= dtag[la[11:6]][w];
      d1_o0 <= sq_sp[dpi] && dph ? 6'd0 : sq_pa[dpi][5:0]; d1_d0 <= sq_sp[dpi] && dph ? sq_d[dpi] >> {n1, 3'b0} : sq_d[dpi];
      d1_m0 <= 8'((9'd1 << ((4'd1 << sq_u[dpi].sz) - (sq_sp[dpi] && dph ? n1 : 4'd0))) - 9'd1);
      d1_o1 <= sq_pa[dpi1][5:0]; d1_s1 <= sq_u[dpi1].sz; d1_d1 <= sq_d[dpi1];
      if (sq_sp[dpi] && !d0_nop && !dph) dph <= 1'b1;
      else begin dp <= dp + (d0_pair ? 7'd2 : 7'd1); dph <= 1'b0; end
    end
    if (d1_kill) begin dp <= d1_p; dph <= d1_ph; end
    if (d1_v && (d1_nop || d1_wr)) d2_n <= d1_pair ? 2'd2 : d1_sp && !d1_ph ? 2'd0 : 2'd1;
    if (d1_wr) begin
      logic [3:0] hw; logic [127:0] wd0, wd1; logic [15:0] wm0, wm1;
      hw = '0; for (int w = 0; w < WAYS; w++) if (d1_hw[w]) hw = 4'(w);
      wd0 = {64'b0, d1_d0} << {d1_o0[2:0], 3'b0}; wm0 = {8'b0, d1_m0} << d1_o0[2:0];
      if (d1_sp && !d1_ph) wm0[15:8] = '0;
      wd1 = {64'b0, d1_d1} << {d1_o1[2:0], 3'b0}; wm1 = d1_pair ? {8'b0, 8'((9'd1 << (4'd1 << d1_s1)) - 9'd1)} << d1_o1[2:0] : 16'd0;
      for (int k = 0; k < 8; k++) begin
        if (wm0[k])   db[d1_o0[5:3]][{d1_la[11:6], hw}][k*8 +: 8] <= wd0[k*8 +: 8];
        if (wm0[k+8]) db[d1_o0[5:3] + 3'd1][{d1_la[11:6], hw}][k*8 +: 8] <= wd0[64 + k*8 +: 8];
      end
      for (int k = 0; k < 8; k++) begin
        if (wm1[k])   db[d1_o1[5:3]][{d1_la[11:6], hw}][k*8 +: 8] <= wd1[k*8 +: 8];
        if (wm1[k+8]) db[d1_o1[5:3] + 3'd1][{d1_la[11:6], hw}][k*8 +: 8] <= wd1[64 + k*8 +: 8];
      end
      ddty[d1_la[11:6]][hw] <= 1'b1;
      dmru[d1_la[11:6]] <= (dmru[d1_la[11:6]] | d1_hw) == '1 ? d1_hw : dmru[d1_la[11:6]] | d1_hw;
    end
    stq_deq <= stq_deq + {5'b0, d3_n};

    // ---------------------------------------------------------------- line-crossing load: starts when nothing older is left
    if (!spl_v && ldq_head != ldq_tail && lq_st[lh] == L_SPL && rob_head_v && rob_head == lq_u[lh].id && stq_deq == lq_u[lh].stq) begin
      spl_v <= 1'b1; spl_ph <= 1'b0; lq_st[lh] <= L_RTY;
    end
    if (kill.flush) spl_v <= 1'b0;

    // ---------------------------------------------------------------- uncached accesses
    unique case (ust)
      U_IDLE:
        if (io_st) ust <= U_ST;
        else if (ldq_head != ldq_tail && lq_st[lh] == L_HEAD && rob_head_v && rob_head == lq_u[lh].id && stq_deq == lq_u[lh].stq) ust <= U_LD;
      U_LD: if (mm_ack) begin ust <= U_GAP; mm_q <= mm_rd; lq_mm[lh] <= 1'b1; lq_st[lh] <= L_RTY; end
      U_ST: if (mm_ack) begin ust <= U_GAP; dp <= dp + 7'd1; stq_deq <= stq_deq + 7'd1; end
      default: ust <= U_IDLE;
    endcase

    // ---------------------------------------------------------------- miss registers, refill, write-back
    if (ma_v) begin ms_v[ma_ix] <= 1'b1; ms_sent[ma_ix] <= 1'b0; ms_pf[ma_ix] <= ma_pf; ms_la[ma_ix] <= ma_la; end
    if (rq_v && rq_rdy) ms_sent[rq_id] <= 1'b1;
    rf_fire1 <= rf_fire;
    rfv1 <= rf_fire; rfla1 <= rf_la; rfv2 <= rfv1; rfla2 <= rfla1;
    if (rf_fire) begin
      for (int b = 0; b < 8; b++) begin
        db[b][{rf_set, rf_way}] <= rf_d[b*64 +: 64];
        wbb_d[wbb_t][b*64 +: 64] <= db[b][{rf_set, rf_way}];
      end
      dtag[rf_set][rf_way] <= rf_la[PLEN-1:12]; dval[rf_set][rf_way] <= 1'b1; ddty[rf_set][rf_way] <= 1'b0;
      dmru[rf_set] <= (dmru[rf_set] | rf_wm) == '1 ? rf_wm : dmru[rf_set] | rf_wm;
      ms_v[rf_id] <= 1'b0;
      if (rf_dirty) begin wbb_v[wbb_t] <= 1'b1; wbb_la[wbb_t] <= {dtag[rf_set][rf_way], rf_set}; wbb_t <= wbb_t + 3'd1; end
    end
    if (wb_v && wb_rdy) begin wbb_v[wbb_h] <= 1'b0; wbb_h <= wbb_h + 3'd1; end
    // FENCE.I: write every dirty line back
    dc_clean_done <= 1'b0;
    if (dc_clean && !cl_run && !dc_clean_done) begin cl_run <= 1'b1; cl_set <= '0; cl_way <= '0; end
    if (cl_run) begin
      if (cl_push) begin
        for (int b = 0; b < 8; b++) wbb_d[wbb_t][b*64 +: 64] <= db[b][{cl_set, cl_way}];
        wbb_v[wbb_t] <= 1'b1; wbb_la[wbb_t] <= {dtag[cl_set][cl_way], cl_set}; wbb_t <= wbb_t + 3'd1; ddty[cl_set][cl_way] <= 1'b0;
      end
      if (cl_way == 4'(WAYS)) begin
        if (wbb_v == '0) begin cl_run <= 1'b0; dc_clean_done <= 1'b1; end
      end else if (!wbb_full) begin
        if (ddty[cl_set] == '0 || cl_way == 4'(WAYS-1)) begin
          cl_way <= cl_set == 6'd63 ? 4'(WAYS) : 4'd0; cl_set <= cl_set + 6'd1;
        end else cl_way <= cl_way + 4'd1;
      end
    end

    // ---------------------------------------------------------------- prefetch state
    if (pfp != stq_cm && (pf_hit || sq_io[pfp[5:0]] || sq_nul[pfp[5:0]] || (ma_spf && ma_v))) pfp <= pfp + 7'd1;
    if ((stq_cm - pfp) > (stq_cm - stq_deq)) pfp <= stq_deq;
    // train streams on demand misses and on first use of lines
    if (tr_v) begin
      logic hit; hit = 1'b0;
      for (int i = 0; i < NSTR; i++) if (st_t[i].v && !hit && st_t[i].last[PLEN-1:12] == tr_la[PLEN-1:12]) begin
        hit = 1'b1;
        if (tr_la == st_t[i].last + 34'd1 || (tr_la == st_t[i].last + 34'd2)) begin
          st_t[i].last <= tr_la; st_t[i].dir <= 1'b0;
          st_t[i].conf <= st_t[i].dir ? 2'd1 : st_t[i].conf == 2'd3 ? 2'd3 : st_t[i].conf + 2'd1;
          if (st_t[i].dir || st_t[i].conf < 2'd2 || (st_t[i].next - tr_la) > 34'd16) st_t[i].next <= tr_la + 34'd1;
        end else if (tr_la == st_t[i].last - 34'd1 || tr_la == st_t[i].last - 34'd2) begin
          st_t[i].last <= tr_la; st_t[i].dir <= 1'b1;
          st_t[i].conf <= !st_t[i].dir ? 2'd1 : st_t[i].conf == 2'd3 ? 2'd3 : st_t[i].conf + 2'd1;
          if (!st_t[i].dir || st_t[i].conf < 2'd2 || (tr_la - st_t[i].next) > 34'd16) st_t[i].next <= tr_la - 34'd1;
        end
      end
      if (!hit && tr_miss) begin
        st_t[str_rr] <= '{v: 1'b1, dir: 1'b0, conf: 2'd0, last: tr_la, next: tr_la + 34'd1, lru: 3'd0}; str_rr <= str_rr + 3'd1;
      end
    end
    if (hpf_v && (hp_hit || (ma_v && ma_hpf))) st_t[str_pi].next <= st_t[str_pi].dir ? st_t[str_pi].next - 34'd1 : st_t[str_pi].next + 34'd1;
    tr_v <= 1'b0;
    if (d1_v && !d1_nop) begin tr_v <= 1'b1; tr_la <= d1_la; tr_miss <= d1_miss; end
    for (int p = NLD-1; p >= 0; p--) if (m2_v[p] && !(p == 0 && m2_sp != SP_NONE) && (m2_o[p] == O_OK || m2_o[p] == O_MISS || m2_o[p] == O_MSHR) && !m2_tr[p].io) begin
      tr_v <= 1'b1; tr_la <= m2_tr[p].pa[PLEN-1:6]; tr_miss <= m2_o[p] == O_MISS;
    end

    // ---------------------------------------------------------------- queue allocation
    for (int i = 0; i < DW; i++) if (al_v[i]) begin
      if (al_u[i].d.fu == FU_LD) begin lq_st[al_u[i].ldq[LQW-1:0]] <= L_IDLE; lq_ex[al_u[i].ldq[LQW-1:0]] <= 1'b0; lq_mm[al_u[i].ldq[LQW-1:0]] <= 1'b0;
        lq_mi[al_u[i].ldq[LQW-1:0]] <= al_u[i].mr_ix; lq_ds[al_u[i].ldq[LQW-1:0]] <= al_u[i].mr_ds; lq_cf[al_u[i].ldq[LQW-1:0]] <= al_u[i].mr_cf; end
      if (al_u[i].d.fu == FU_ST || al_u[i].d.fu == FU_AMO) begin
        logic [5:0] q; q = al_u[i].stq[5:0];
        sq_av[q] <= 1'b0; sq_dv[q] <= 1'b0; sq_nul[q] <= al_u[i].d.fu == FU_AMO && al_u[i].d.op[4:0] == 5'h02; sq_io[q] <= 1'b0;
        sq_amo[q] <= al_u[i].d.fu == FU_AMO; sq_amd[q] <= 1'b0; sq_lr[q] <= al_u[i].d.op[4:0] == 5'h02; sq_tw[q] <= 1'b0; sq_rt[q] <= 1'b0; sq_sp[q] <= 1'b0; sq_p2[q] <= 1'b0;
        sq_fn[q] <= al_u[i].d.op[4:0]; sq_pd[q] <= al_u[i].pd; sq_pdv[q] <= al_u[i].d.ird_v; sq_id[q] <= al_u[i].id;
      end
    end

    if (rst) begin
      mr_t <= '0;
      rq2_v <= '0; sp1 <= SP_NONE; ag_v <= '0; m1_v <= '0; m2_v <= '0; m3_v <= '0; ld_cancel <= '0;
      ag_sp <= SP_NONE; m1_sp <= SP_NONE; m2_sp <= SP_NONE; m3_sp <= SP_NONE;
      sa_v <= '0; s1_v <= '0; s2_v <= '0; srp_v <= 1'b0; srp2_v <= 1'b0; amo_busy <= 1'b0; amo_wait <= '0; pt_busy <= 1'b0; pt_wait <= 1'b0; pt_rsp_v <= 1'b0;
      spl_v <= 1'b0; spl_ph <= 1'b0; dph <= 1'b0; m2_spl <= '0; sa_2 <= '0; s1_2 <= '0; sq_sp <= '0; sq_p2 <= '0;
      stq_deq <= '0; dp <= '0; pfp <= '0; d1_v <= 1'b0; d2_n <= '0; d3_n <= '0; ust <= U_IDLE; res_v <= 1'b0;
      ms_v <= '0; ms_sent <= '0; wbb_v <= '0; wbb_h <= '0; wbb_t <= '0; rf_fire1 <= 1'b0; rfv1 <= 1'b0; rfv2 <= 1'b0;
      cl_run <= 1'b0; dc_clean_done <= 1'b0; dt_req_v <= 1'b0; dt_busy <= 1'b0; tlb_rr <= '0; tr_v <= 1'b0; str_rr <= '0;
      sq_av <= '0; sq_dv <= '0; sq_nul <= '0; sq_amo <= '0; sq_tw <= '0; sq_rt <= '0; sq_io <= '0; lq_ex <= '0;
      for (int i = 0; i < 64; i++) begin dval[i] <= '0; ddty[i] <= '0; dmru[i] <= '0; end
      for (int i = 0; i < NDT; i++) tlb[i].v <= 1'b0;
      for (int i = 0; i < NLDQ; i++) lq_st[i] <= L_IDLE;
      for (int i = 0; i < NSTR; i++) st_t[i] <= '0;
    end
  end
endmodule
