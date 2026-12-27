// ============================================================================
//  ASURA core top level: glues the front end, rename, the issue queues, the
//  execution pipes, the load/store unit, the MMU and the L2 cache together
//
//   F0 F1 F2 F3 | DEC | REN | DIS | ISS | RR | EX ...            mispredict loop: 10 cycles
// ============================================================================
module core import asura_pkg::*; (
  input  logic            clk, rst,
  // memory side of the L2
  output logic            mq_v, mq_we,
  output logic [PLEN-1:6] mq_la,
  output logic [4:0]      mq_id,
  output logic [511:0]    mq_d,
  input  logic            mq_rdy,
  input  logic            mr_v,
  input  logic [4:0]      mr_id,
  input  logic [511:0]    mr_d,
  // uncached bus
  output logic            mm_v, mm_we,
  output logic [PLEN-1:0] mm_a,
  output logic [1:0]      mm_sz,
  output logic [63:0]     mm_wd,
  input  logic            mm_ack,
  input  logic [63:0]     mm_rd,
  // interrupts, time
  input  logic            mtip, msip, meip, seip,
  input  logic [63:0]     mtime
);
  // ------------------------------------------------------------------ global control
  kill_t       kill;  ckpt_t kill_ck;
  redirect_t   rd, cf;
  logic [1:0]  priv, dpriv; logic vm_i, vm_d, sum, mxr, fs_off; logic [2:0] frm; logic [43:0] satp_ppn;
  logic        inv_ic, inv_tlb_c, inv_tlb, pf_flush, pf_flush_q;
  logic        irq_v;
  pmp_t        pmp;
  always_ff @(posedge clk) pf_flush_q <= pf_flush && !rst;
  assign inv_tlb = inv_tlb_c || pf_flush_q;

  // ------------------------------------------------------------------ front end
  logic [DW-1:0] ib_v; ibe_t ib_d [DW]; logic ib_rdy;
  ftqid_t      fq_ra [NBR+1]; logic [63:0] fq_pc [NBR+1], fq_npc [NBR+1];
  logic        cm_any; ftqid_t cm_ftq; logic [CW-1:0] cb_v; ftqid_t cb_ftq [CW]; logic [3:0] cb_eo [CW]; cft_e cb_ty [CW];
  logic        it_req_v, it_req_rdy, it_fill_v, dt_req_v, dt_req_rdy, dt_fill_v; logic [26:0] it_req_vpn, dt_req_vpn; tlbe_t tfill;
  logic        ic_req_v, ic_req_id, ic_req_rdy, ic_rsp_v, ic_rsp_id; logic [PLEN-1:6] ic_req_la; logic [511:0] ic_rsp_data;
  frontend u_fe (.clk, .rst, .rd, .priv, .vm(vm_i), .pmp, .inv_ic, .inv_tlb, .ib_v, .ib_d, .ib_rdy, .fq_ra, .fq_pc, .fq_npc,
                 .cm_v(cm_any), .cm_ftq, .cb_v, .cb_ftq, .cb_eo, .cb_ty, .it_req_v, .it_req_vpn, .it_req_rdy, .it_fill_v, .it_fill(tfill),
                 .ic_req_v, .ic_req_la, .ic_req_id, .ic_req_rdy, .ic_rsp_v, .ic_rsp_id, .ic_rsp_data);

  // ------------------------------------------------------------------ decode
  dec_t        dec [DW];
  for (genvar i = 0; i < DW; i++) begin : g_dec
    decoder u_dec (.raw(ib_d[i].ins), .wide(ib_d[i].wide), .fs_off, .frm, .d(dec[i]));
  end
  logic [DW-1:0] rn_v, rn_left; dec_t rn_d [DW]; ibe_t rn_e [DW]; logic rn_rdy;
  assign ib_rdy = rn_rdy && !kill.flush && !kill.mis;
  always_ff @(posedge clk) begin
    if (rst || kill.flush || kill.mis) rn_v <= '0;
    else if (rn_rdy) begin
      rn_v <= ib_v;
      for (int i = 0; i < DW; i++) if (ib_v[i]) begin rn_d[i] <= dec[i]; rn_e[i] <= ib_d[i]; end
    end else rn_v <= rn_left;
  end

  // ------------------------------------------------------------------ rename
  logic [DW-1:0] acc, acc_b0, acc_b1; ruop_t acc_u [DW]; robe_t acc_r [DW]; exc_t acc_x;
  logic        rob_empty; logic [RBW:0] rob_free; robid_t rob_tail, rob_head; logic rob_head_v;
  logic        ds_rdy; stqid_t stq_deq, stq_cm, stq_tail; ldqid_t ldq_head, ldq_tail;
  logic [CW-1:0] cm_v; robe_t cm_r [CW];
  logic        mdp_we; logic [9:0] mdp_wa; logic [SQW-1:0] mdp_wd; mrt_t mr_t;
  rename u_rn (.clk, .rst, .kill, .kill_ck, .rn_v, .rn_d, .rn_e, .rn_rdy, .rn_left, .irq(irq_v), .rob_empty, .rob_free, .rob_tail, .stq_deq, .ds_rdy,
               .acc, .acc_u, .acc_r, .acc_b0, .acc_b1, .acc_x, .mdp_we, .mdp_wa, .mdp_wd, .mr_t, .cm_v, .cm_r, .cm_flush(cf.v),
               .ldq_head, .ldq_tail, .stq_cm, .stq_tail);

  // ------------------------------------------------------------------ dispatch stage
  logic [DW-1:0] ds_v, ds_go; ruop_t ds_u [DW];
  assign ds_rdy = (ds_v & ~ds_go) == '0;
  always_ff @(posedge clk) begin
    for (int i = 0; i < DW; i++) begin
      if (ds_rdy) begin ds_v[i] <= acc[i]; if (acc[i]) ds_u[i] <= acc_u[i]; end
      else ds_v[i] <= ds_v[i] && !ds_go[i] && !killed(kill, ds_u[i].id);
    end
    if (rst || kill.flush) ds_v <= '0;
  end

  // ------------------------------------------------------------------ wake-up buses, result buses, ready table
  wk_t         iwk [NIWB], fwk [NFWB], awk [NIWB+NFWB];
  wb_t         iwb [NIWB], fwb [NFWB];
  logic [NLD-1:0] ld_cancel;
  always_comb begin
    for (int i = 0; i < NIWB; i++) awk[i] = iwk[i];
    for (int i = 0; i < NFWB; i++) awk[NIWB+i] = fwk[i];
  end
  logic [511:0] rdyT; logic [511:0] ldT1 [NLD], ldT2 [NLD];       // ldT1/2: outcome of the producing load known next cycle / now
  always_ff @(posedge clk) begin
    if (rst) begin rdyT <= '1; for (int p = 0; p < NLD; p++) begin ldT1[p] <= '0; ldT2[p] <= '0; end end
    else begin
      logic [511:0] r;
      r = rdyT;
      for (int p = 0; p < NLD; p++) begin
        if (ld_cancel[p]) r &= ~ldT2[p];
        ldT2[p] <= ldT1[p]; ldT1[p] <= '0;
      end
      for (int w = 0; w < NIWB+NFWB; w++) if (awk[w].v) begin
        r[awk[w].tag] = 1'b1;
        for (int p = 0; p < NLD; p++) begin ldT1[p][awk[w].tag] <= awk[w].ldm[p][1]; ldT2[p][awk[w].tag] <= awk[w].ldm[p][2]; end
      end
      for (int i = 0; i < DW; i++) if (acc[i] && acc_r[i].alloc) begin
        r[{acc_r[i].frd_v, acc_r[i].pd}] = 1'b0;
        for (int p = 0; p < NLD; p++) begin ldT1[p][{acc_r[i].frd_v, acc_r[i].pd}] <= 1'b0; ldT2[p][{acc_r[i].frd_v, acc_r[i].pd}] <= 1'b0; end
      end
      rdyT <= r;
    end
  end

  ptag_t       dt_s [DW][3]; logic [2:0] dt_r [DW]; ldm_t dt_l [DW][3];
  always_comb for (int i = 0; i < DW; i++) begin
    dt_s[i][0] = {ds_u[i].d.f1_v, ds_u[i].ps1};
    dt_s[i][1] = {ds_u[i].d.f2_v, ds_u[i].ps2};
    dt_s[i][2] = {ds_u[i].d.f3_v, ds_u[i].ps3};
    for (int s = 0; s < 3; s++) begin
      dt_r[i][s] = rdyT[dt_s[i][s]]; dt_l[i][s] = '0;
      for (int p = 0; p < NLD; p++) begin
        if (ldT2[p][dt_s[i][s]] && ld_cancel[p]) dt_r[i][s] = 1'b0;
        dt_l[i][s][p][2] = ldT1[p][dt_s[i][s]];
      end
    end
  end

  // ------------------------------------------------------------------ steering: consecutive instructions of a class go to
  // different queues (round robin), skipping queues that are full or out of write ports this cycle
  localparam int NAQ = 3;                                         // integer queue q feeds ports q (ALU, branch) and q+3 (ALU, multiply or divide)
  localparam int NQ = NAQ + 1 + 2*NST + NFP;
  localparam int Q_LD = NAQ, Q_STA = NAQ + 1, Q_STD = NAQ + 1 + NST, Q_FP = NAQ + 1 + 2*NST;
  localparam int QE = 4;                                          // write ports of the integer and load queues; the others have two
  logic [6:0]  qfree [NQ];
  logic [QE-1:0] qv [NQ]; logic [2:0] qi [NQ][QE];
  logic        sys_v, sys_rdy; ruop_t sys_u; done_t sy_nofl;
  logic [1:0]  ra, ra_n; logic rs, rs_n, rf, rf_n;                // next queue per class
  always_ff @(posedge clk) if (rst) begin ra <= '0; rs <= 1'b0; rf <= 1'b0; end else begin ra <= ra_n; rs <= rs_n; rf <= rf_n; end
  function automatic logic [1:0] inc3(input logic [1:0] v); return v == 2'd2 ? 2'd0 : v + 2'd1; endfunction
  // Loads enter their queue through a FIFO that is bypassed while empty: a long chain of waiting loads fills the queue
  // without stopping the dispatch of everything behind it.
  ruop_t       lf_q [NLF]; logic [5:0] lf_h, lf_t, lf_n;
  logic [3:0]  lp_n; logic [2:0] lp_i [DW];                       // loads dispatched this cycle
  ruop_t       lc_u [QE]; logic [QE-1:0] lc_v; logic [2:0] lc_n;  // loads moving into the issue queue
  assign lf_n = lf_t - lf_h;
  always_comb begin
    lc_n = '0;
    for (int e = 0; e < QE; e++) begin
      lc_u[e] = lf_n != '0 ? lf_q[$clog2(NLF)'(lf_h + 6'(e))] : ds_u[lp_i[e]];
      lc_v[e] = 6'(e) < (lf_n != '0 ? lf_n : {2'b0, lp_n}) && 7'(e) < qfree[Q_LD];
      if (lc_v[e]) lc_n = lc_n + 3'd1;
    end
  end
  always_ff @(posedge clk) begin
    logic [5:0] h, t, o;
    h = lf_h + (lf_n != '0 ? {3'b0, lc_n} : 6'd0); t = lf_t;
    if (kill.mis) for (int i = NLF-1; i >= 0; i--) begin
      o = lf_h + 6'(i);
      if (6'(i) < lf_n && killed(kill, lf_q[o[$clog2(NLF)-1:0]].id)) t = o;       // killed loads are the youngest ones
    end
    if (kill.mis && (t - lf_h) < (h - lf_h)) t = h;
    for (int k = 0; k < DW; k++) if (4'(k) < lp_n && (lf_n != '0 || 4'(k) >= {1'b0, lc_n})) begin lf_q[t[$clog2(NLF)-1:0]] <= ds_u[lp_i[k]]; t = t + 6'd1; end
    lf_h <= rst || kill.flush ? '0 : h; lf_t <= rst || kill.flush ? '0 : t;
  end
  always_comb begin
    logic [2:0] n [NQ]; logic [NQ-1:0] room; logic [NAQ-1:0] cap; logic [1:0] a; logic s, f, ok; ruop_t u; logic nd2; logic [3:0] b, b2;
    for (int q = 0; q < NQ; q++) begin n[q] = '0; qv[q] = '0; for (int e = 0; e < QE; e++) qi[q][e] = '0; room[q] = qfree[q] != 7'd0; end
    ds_go = '0; sys_v = 1'b0; sys_u = ds_u[0]; ra_n = ra; rs_n = rs; rf_n = rf;
    cap = '0; a = '0; s = 1'b0; f = 1'b0; ok = 1'b0; nd2 = 1'b0; b = '0; b2 = '0; u = '0; lp_n = '0;
    for (int i = 0; i < DW; i++) lp_i[i] = '0;
    for (int i = 0; i < DW; i++) if (ds_v[i]) begin
      u = ds_u[i]; ok = 1'b0; nd2 = 1'b0; b = '0; b2 = '0;
      unique case (u.d.fu)
        FU_ALU, FU_BR, FU_MUL, FU_DIV, FU_I2F: begin
          cap = u.d.fu == FU_MUL ? 3'b011 : u.d.fu == FU_DIV || u.d.fu == FU_I2F ? 3'b100 : 3'b111;
          a = ra_n;
          for (int k = 0; k < NAQ; k++) begin if (!ok && cap[a] && room[a]) begin ok = 1'b1; b = 4'(a); end if (!ok) a = inc3(a); end
          if (ok) ra_n = inc3(b[1:0]);
        end
        FU_LD: if ({2'b0, lp_n} < 6'(NLF) - lf_n) begin ds_go[i] = 1'b1; lp_i[lp_n[2:0]] = 3'(i); if (!killed(kill, u.id)) lp_n = lp_n + 4'd1; end
        FU_ST, FU_AMO: begin
          s = rs_n; nd2 = !(u.d.fu == FU_AMO && u.d.op[4:0] == 5'h02);          // LR carries no data
          for (int k = 0; k < NST; k++) begin if (!ok && room[Q_STA+s] && (room[Q_STD+s] || !nd2)) begin ok = 1'b1; b = 4'(Q_STA) + 4'(s); b2 = 4'(Q_STD) + 4'(s); end if (!ok) s = !s; end
          if (ok) rs_n = !s;
        end
        FU_FMA, FU_FMISC, FU_FDIV: begin
          f = rf_n;
          if (u.d.fu == FU_FDIV) f = 1'b0; else if (u.d.ird_v) f = 1'b1;
          if (room[Q_FP+f]) ok = 1'b1;
          else if (u.d.fu != FU_FDIV && !u.d.ird_v && room[Q_FP+!f]) begin ok = 1'b1; f = !f; end
          b = 4'(Q_FP) + 4'(f); if (ok) rf_n = !f;
        end
        FU_SYS: if (sys_rdy && !sys_v) begin ds_go[i] = 1'b1; sys_v = !killed(kill, u.id); sys_u = u; end
        default: ds_go[i] = 1'b1;
      endcase
      if (ok) begin
        ds_go[i] = 1'b1;
        qv[b][n[b][1:0]] = !killed(kill, u.id); qi[b][n[b][1:0]] = 3'(i); n[b] = n[b] + 3'd1;
        room[b] = n[b] < (b < 4'(Q_LD) ? 3'(QE) : 3'd2) && qfree[b] > 7'(n[b]);
        if (nd2) begin qv[b2][n[b2][1:0]] = !killed(kill, u.id); qi[b2][n[b2][1:0]] = 3'(i); n[b2] = n[b2] + 3'd1; room[b2] = n[b2] < 3'd2 && qfree[b2] > 7'(n[b2]); end
      end
    end
  end

  // ------------------------------------------------------------------ operand read with bypass
  xlen_t       iprf [NIPR], fprf [NFPR];
  function automatic xlen_t bypi(input preg_t t, input xlen_t v, input wb_t w [NIWB]);
    xlen_t r; r = v;
    for (int i = 0; i < NIWB; i++) if (w[i].v && w[i].tag == t) r = w[i].data;
    return r;
  endfunction
  function automatic xlen_t bypf(input preg_t t, input xlen_t v, input wb_t w [NFWB]);
    xlen_t r; r = v;
    for (int i = 0; i < NFWB; i++) if (w[i].v && w[i].tag == t) r = w[i].data;
    return r;
  endfunction
  always_ff @(posedge clk) begin
    if (rst) begin for (int i = 0; i < NIPR; i++) iprf[i] <= '0; for (int i = 0; i < NFPR; i++) fprf[i] <= '0; end
    else begin
      for (int i = 0; i < NIWB; i++) if (iwb[i].v) iprf[iwb[i].tag] <= iwb[i].data;
      for (int i = 0; i < NFWB; i++) if (fwb[i].v) fprf[fwb[i].tag] <= fwb[i].data;
    end
  end
  function automatic logic lcan(input ldm_t l, input logic [NLD-1:0] c);
    logic r; r = 1'b0;
    for (int p = 0; p < NLD; p++) r |= l[p][2] & c[p];
    return r;
  endfunction

  // ------------------------------------------------------------------ completion
  localparam int ND = NALU + NBR + NLD + NST + 3 + NFP + 1;
  done_t       dn0 [ND], dn1 [NST]; done_t ff_w [NFP+1]; logic [4:0] ff_d [NFP+1];
  localparam int NX = 2*NLD + 2*NST + 1;
  exc_t        ex [NX];

  // ================================================================== integer pipes
  logic [NALU-1:0] ai_v, ar_v, ax_v; alu_uop_t ai_d [NALU], ar_u [NALU], ax_u [NALU];
  ptag_t       ar_s [NALU][2]; ldm_t ar_l [NALU];
  xlen_t       ax_a [NALU], ax_b [NALU], ax_p [NALU], ax_pc [NBR], ax_np [NBR];
  xlen_t       ax_r [NALU];
  logic [NALU-1:0] ar_ok;
  logic        div_rdy, div_free;
  logic        mdu_v [2];
  robid_t      ai_id [NALU]; ptag_t ai_s [NALU][2]; ldm_t ai_l [NALU];
  for (genvar q = 0; q < NAQ; q++) begin : g_aq
    alu_uop_t      e_d [QE], o_d [2]; robid_t e_id [QE], o_id [2]; ptag_t e_s [QE][2], o_s [2][2]; logic [1:0] e_r [QE]; ldm_t e_l [QE][2], o_l [2]; logic [1:0] e_c [QE], o_v;
    logic [SQW-1:0] e_wi [QE]; logic [$clog2(IQ_ALU+1)-1:0] fr; logic [3:0] cok [2];
    always_comb for (int e = 0; e < QE; e++) begin
      ruop_t u; u = ds_u[qi[q][e]];
      e_d[e] = '{pre: u.pre, op: u.d.op, w: u.d.w, use_imm: u.d.use_imm, use_pc: u.d.use_pc, imm: u.d.imm, pd: u.pd, pd_v: u.d.ird_v || u.d.frd_v,
                 br: u.d.fu == FU_BR, cft: u.cft, ckpt: u.ckpt, ftq: u.ftq, pcoff: u.pcoff, wide: u.wide, ptk: u.ptk, fu: u.d.fu, rm: u.d.rm == 3'd7 ? frm : u.d.rm,
                 fmt: u.d.fmt, id: u.id};
      if (u.d.fu == FU_I2F) e_d[e].use_imm = u.d.uns;           // the I2F unit reuses this bit as "unsigned"
      // class 0 fits both ports, 1 needs the port with the PC (branches), 2 the one with the multiplier / converter, 3 is the divider
      e_c[e] = u.d.fu == FU_BR || (u.d.fu == FU_ALU && u.d.use_pc) ? 2'd1 : u.d.fu == FU_DIV ? 2'd3 : u.d.fu == FU_ALU ? 2'd0 : 2'd2;
      e_id[e] = u.id; e_wi[e] = '0;
      for (int s = 0; s < 2; s++) begin e_s[e][s] = dt_s[qi[q][e]][s]; e_r[e][s] = dt_r[qi[q][e]][s]; e_l[e][s] = dt_l[qi[q][e]][s]; end
    end
    assign cok[0] = 4'b0011; assign cok[1] = {q == 2 && div_free, 3'b101};
    iq #(.N(IQ_ALU), .NS(2), .NE(QE), .NP(2), .NW(NIWB), .T(alu_uop_t)) u_iq (.clk, .rst, .kill, .enq_v(qv[q]), .enq_d(e_d), .enq_id(e_id), .enq_ps(e_s), .enq_rd(e_r),
      .enq_lm(e_l), .enq_cls(e_c), .enq_wv('0), .enq_wi(e_wi), .st_av('0), .free(fr), .wk(iwk), .ld_cancel,
      .cls_ok(cok), .iss_v(o_v), .iss_d(o_d), .iss_id(o_id), .iss_ps(o_s), .iss_lm(o_l));
    assign qfree[q] = 7'(fr);
    for (genvar k = 0; k < 2; k++) begin : g_o
      assign ai_v[q+3*k] = o_v[k]; assign ai_d[q+3*k] = o_d[k]; assign ai_id[q+3*k] = o_id[k]; assign ai_s[q+3*k] = o_s[k]; assign ai_l[q+3*k] = o_l[k];
    end
  end
  for (genvar p = 0; p < NALU; p++) begin : g_alu
    assign iwk[p].v = ai_v[p] && (ai_d[p].fu == FU_ALU || ai_d[p].fu == FU_BR) && ai_d[p].pd_v;
    assign iwk[p].tag = {1'b0, ai_d[p].pd}; assign iwk[p].ldm = ai_l[p];
    // register read
    always_ff @(posedge clk) begin
      ar_v[p] <= ai_v[p] && !killed(kill, ai_id[p]) && !rst;
      if (ai_v[p]) begin ar_u[p] <= ai_d[p]; ar_s[p] <= ai_s[p]; ar_l[p] <= ai_l[p]; end
    end
    assign ar_ok[p] = ar_v[p] && !lcan(ar_l[p], ld_cancel) && !killed(kill, ar_u[p].id);
    xlen_t pcx;
    if (p < NBR) begin : g_pc
      assign fq_ra[p] = ar_u[p].ftq;
      assign pcx = fq_pc[p] + {{58{ar_u[p].pcoff == 5'd31}}, ar_u[p].pcoff, 1'b0};
      always_ff @(posedge clk) if (ar_v[p]) begin ax_pc[p] <= pcx; ax_np[p] <= fq_npc[p]; end
    end else assign pcx = '0;
    always_ff @(posedge clk) begin
      ax_v[p] <= ar_ok[p] && !rst;
      if (ar_v[p]) begin
        ax_u[p] <= ar_u[p];
        ax_a[p] <= ar_u[p].use_pc ? pcx : bypi(ar_s[p][0][PW-1:0], iprf[ar_s[p][0][PW-1:0]], iwb);
        ax_p[p] <= bypi(ar_s[p][1][PW-1:0], iprf[ar_s[p][1][PW-1:0]], iwb);
        ax_b[p] <= ar_u[p].use_imm && ar_u[p].fu != FU_I2F ? {{32{ar_u[p].imm[31]}}, ar_u[p].imm} : bypi(ar_s[p][1][PW-1:0], iprf[ar_s[p][1][PW-1:0]], iwb);
      end
    end
    // execute
    xlen_t r, link;
    if (p < NBR) assign link = ax_pc[p] + (ax_u[p].wide ? 64'd4 : 64'd2); else assign link = '0;
    alu u_alu (.op(ax_u[p].br ? A_LINK : ax_u[p].op), .w(ax_u[p].w), .a(pre_exec(ax_u[p].pre, ax_a[p], ax_p[p])), .b(ax_b[p]), .link, .r);
    assign ax_r[p] = r;
    assign iwb[p].v = ax_v[p] && ax_u[p].pd_v && (ax_u[p].fu == FU_ALU || ax_u[p].fu == FU_BR);
    assign iwb[p].tag = ax_u[p].pd; assign iwb[p].data = r;
    assign dn0[p].v = ax_v[p] && ax_u[p].fu == FU_ALU; assign dn0[p].id = ax_u[p].id;
  end

  // ------------------------------------------------------------------ branch resolution
  typedef struct packed { robid_t id; ckpt_t ck; ftqid_t ftq; logic [3:0] eo; cft_e cft; logic mis, tk; logic [63:0] npc; } brq_t;
  logic [NBR-1:0] bq_v, bq_tk, bq_ms; brq_t bq [NBR]; robid_t bq_id [NBR];
  always_ff @(posedge clk) for (int p = 0; p < NBR; p++) begin
    logic tk, lt, ltu, eq; logic [63:0] tgt, npc;
    bq_v[p] <= ax_v[p] && ax_u[p].br && !killed(kill, ax_u[p].id) && !rst;
    if (ax_v[p] && ax_u[p].br) begin
      eq = ax_a[p] == ax_b[p]; lt = $signed(ax_a[p]) < $signed(ax_b[p]); ltu = ax_a[p] < ax_b[p];
      unique case (ax_u[p].op[3:0])
        4'd0: tk = eq; 4'd1: tk = !eq; 4'd4: tk = lt; 4'd5: tk = !lt; 4'd6: tk = ltu; 4'd7: tk = !ltu;
        default: tk = 1'b1;
      endcase
      tgt = ax_u[p].op[3] ? (ax_a[p] + ax_b[p]) & ~64'd1 : ax_pc[p] + {{32{ax_u[p].imm[31]}}, ax_u[p].imm};
      npc = tk ? tgt : ax_pc[p] + (ax_u[p].wide ? 64'd4 : 64'd2);
      bq[p] <= '{id: ax_u[p].id, ck: ax_u[p].ckpt, ftq: ax_u[p].ftq, eo: 4'(ax_u[p].pcoff + 5'(ax_u[p].wide)), cft: ax_u[p].cft,
                 mis: ax_u[p].op[3] ? !(ax_u[p].ptk && ax_np[p] == tgt) : tk != ax_u[p].ptk, tk: tk, npc: npc};
    end
  end
  always_comb begin
    logic m; logic [1:0] k;
    m = 1'b0; k = '0;
    for (int p = 0; p < NBR; p++) begin
      bq_tk[p] = bq[p].tk || bq[p].mis; bq_ms[p] = bq[p].mis; bq_id[p] = bq[p].id;      // branches worth learning from
      if (bq_v[p] && bq[p].mis && (!m || rob_older(bq[p].id, bq[k].id))) begin m = 1'b1; k = 2'(p); end
      dn0[NALU+p].v = bq_v[p]; dn0[NALU+p].id = bq[p].id;
    end
    kill.flush = cf.v; kill.mis = m; kill.id = bq[k].id; kill_ck = bq[k].ck;
    if (cf.v) rd = cf;
    else rd = '{v: m, pc: bq[k].npc, ftq: bq[k].ftq, br: 1'b1, taken: bq[k].tk, eoff: bq[k].eo, cft: bq[k].cft, clear: 1'b0};
  end

  // ------------------------------------------------------------------ multipliers (ports 3 and 4)
  for (genvar m = 0; m < 2; m++) begin : g_mul
    localparam int P = 3 + m;
    logic [1:0] mv; preg_t mp [2]; logic [1:0] mpv; robid_t mi [2]; xlen_t r; logic st;
    assign st = ax_v[P] && ax_u[P].fu == FU_MUL;
    mul u_mul (.clk, .v(st), .op(ax_u[P].op[2:0]), .w(ax_u[P].w), .a(ax_a[P]), .b(ax_b[P]), .r);
    always_ff @(posedge clk) begin
      mv[0] <= st && !killed(kill, ax_u[P].id) && !rst; mv[1] <= mv[0] && !killed(kill, mi[0]) && !rst;
      mp[0] <= ax_u[P].pd; mpv[0] <= ax_u[P].pd_v; mi[0] <= ax_u[P].id; mp[1] <= mp[0]; mpv[1] <= mpv[0]; mi[1] <= mi[0];
    end
    assign iwk[IWB_MUL0+m] = '{v: st && ax_u[P].pd_v, tag: {1'b0, ax_u[P].pd}, ldm: '0};
    assign iwb[IWB_MUL0+m] = '{v: mv[1] && mpv[1], tag: mp[1], data: r};
    assign dn0[NALU+NBR+NLD+NST+m] = '{v: mv[1], id: mi[1]};
  end

  // ------------------------------------------------------------------ divider and integer-to-FP (port 5)
  logic        dv_o, dv_pdv, dv_ack; xlen_t dv_r; robid_t dv_id; preg_t dv_pd;
  assign div_free = div_rdy && !(ar_v[5] && ar_u[5].fu == FU_DIV) && !(ax_v[5] && ax_u[5].fu == FU_DIV);
  div u_div (.clk, .rst, .kill, .v(ax_v[5] && ax_u[5].fu == FU_DIV), .op(ax_u[5].op[1:0]), .w(ax_u[5].w), .a(ax_a[5]), .b(ax_b[5]), .id(ax_u[5].id),
             .pd(ax_u[5].pd), .pd_v(ax_u[5].pd_v), .ready(div_rdy), .o_v(dv_o), .o_r(dv_r), .o_id(dv_id), .o_pd(dv_pd), .o_pd_v(dv_pdv), .o_ack(dv_ack));
  logic        i2f_st; logic [1:0] i2v; preg_t i2p [2]; robid_t i2i [2]; xlen_t i2r; logic [4:0] i2f;
  assign i2f_st = ax_v[5] && ax_u[5].fu == FU_I2F;
  fp_i2f u_i2f (.clk, .v(i2f_st), .op(ax_u[5].op), .fmt(ax_u[5].fmt), .w(ax_u[5].w), .uns(ax_u[5].use_imm), .rm(ax_u[5].rm), .a(ax_a[5]), .r(i2r), .fl(i2f));
  always_ff @(posedge clk) begin
    i2v[0] <= i2f_st && !killed(kill, ax_u[5].id) && !rst; i2v[1] <= i2v[0] && !killed(kill, i2i[0]) && !rst;
    i2p[0] <= ax_u[5].pd; i2p[1] <= i2p[0]; i2i[0] <= ax_u[5].id; i2i[1] <= i2i[0];
  end

  // ================================================================== floating-point pipes
  logic [NFP-1:0] fi_v, fr_v, fx_v, fr_ok; fp_uop_t fi_d [NFP], fr_u [NFP], fx_u [NFP];
  ptag_t       fr_s [NFP][3]; ldm_t fr_l [NFP]; xlen_t fx_a [NFP], fx_b [NFP], fx_c [NFP];
  logic        fdv_rdy, fdv_free, fdv_o, fdv_ack; xlen_t fdv_r; logic [4:0] fdv_f; robid_t fdv_id; preg_t fdv_pd;
  logic        mi_wk, mi_res; preg_t mi_wp, mi_rp; xlen_t mi_rd; robid_t mi_ri;    // int results leaving the last FP pipe
  for (genvar p = 0; p < NFP; p++) begin : g_fp
    fp_uop_t       e_d [2]; robid_t e_id [2]; ptag_t e_s [2][3]; logic [2:0] e_r [2]; ldm_t e_l [2][3]; logic [1:0] e_c [2]; logic [SQW-1:0] e_wi [2];
    robid_t        i_id; ptag_t i_s [3]; ldm_t i_l; logic [$clog2(IQ_FP+1)-1:0] fr;
    logic [0:0] o_v; fp_uop_t o_d [1]; robid_t o_id [1]; ptag_t o_s [1][3]; ldm_t o_l [1]; logic [3:0] cok [1];
    assign fi_v[p] = o_v[0]; assign fi_d[p] = o_d[0]; assign i_id = o_id[0]; assign i_s = o_s[0]; assign i_l = o_l[0];
    assign cok[0] = {1'b1, p == 0 ? fdv_free : 1'b0, !fma_h[1], 1'b1};
    logic [1:0]    fma_h;                                    // FMA issued one / two cycles ago
    always_comb for (int e = 0; e < 2; e++) begin
      ruop_t u; u = ds_u[qi[Q_FP+p][e]];
      e_d[e] = '{fu: u.d.fu, op: u.d.op, rm: u.d.rm == 3'd7 ? frm : u.d.rm, fmt: u.d.fmt, w: u.d.w, uns: u.d.uns, pd: u.pd, ird_v: u.d.ird_v, frd_v: u.d.frd_v, id: u.id};
      e_id[e] = u.id; e_c[e] = u.d.fu == FU_FMISC ? 2'd1 : u.d.fu == FU_FDIV ? 2'd2 : 2'd0; e_wi[e] = '0;
      for (int s = 0; s < 3; s++) begin e_s[e][s] = dt_s[qi[Q_FP+p][e]][s]; e_r[e][s] = dt_r[qi[Q_FP+p][e]][s]; e_l[e][s] = dt_l[qi[Q_FP+p][e]][s]; end
    end
    iq #(.N(IQ_FP), .NS(3), .NE(2), .NW(NFWB), .T(fp_uop_t)) u_iq (.clk, .rst, .kill, .enq_v(qv[Q_FP+p][1:0]), .enq_d(e_d), .enq_id(e_id), .enq_ps(e_s), .enq_rd(e_r),
      .enq_lm(e_l), .enq_cls(e_c), .enq_wv(2'b0), .enq_wi(e_wi), .st_av('0), .free(fr), .wk(fwk), .ld_cancel,
      .cls_ok(cok), .iss_v(o_v), .iss_d(o_d), .iss_id(o_id), .iss_ps(o_s), .iss_lm(o_l));
    assign qfree[Q_FP+p] = 7'(fr);
    always_ff @(posedge clk) begin
      fma_h <= rst ? 2'b0 : {fma_h[0], fi_v[p] && fi_d[p].fu == FU_FMA};
      fr_v[p] <= fi_v[p] && !killed(kill, i_id) && !rst;
      if (fi_v[p]) begin fr_u[p] <= fi_d[p]; fr_s[p] <= i_s; fr_l[p] <= i_l; end
      fx_v[p] <= fr_ok[p] && !rst;
      if (fr_v[p]) begin
        fx_u[p] <= fr_u[p];
        fx_a[p] <= bypf(fr_s[p][0][PW-1:0], fprf[fr_s[p][0][PW-1:0]], fwb);
        fx_b[p] <= bypf(fr_s[p][1][PW-1:0], fprf[fr_s[p][1][PW-1:0]], fwb);
        fx_c[p] <= bypf(fr_s[p][2][PW-1:0], fprf[fr_s[p][2][PW-1:0]], fwb);
      end
    end
    assign fr_ok[p] = fr_v[p] && !lcan(fr_l[p], ld_cancel) && !killed(kill, fr_u[p].id);
    // FMA: four stages
    logic [2:0] av; preg_t ap [3]; robid_t aid [3]; xlen_t ar; logic [4:0] af; logic a_st;
    assign a_st = fx_v[p] && fx_u[p].fu == FU_FMA;
    fp_fma u_fma (.clk, .v(a_st), .op(fx_u[p].op), .fmt(fx_u[p].fmt), .rm(fx_u[p].rm), .a(fx_a[p]), .b(fx_b[p]), .c(fx_c[p]), .r(ar), .fl(af));
    // misc: two stages
    logic mv; fp_uop_t mu; xlen_t mr; logic [4:0] mf; logic m_st;
    assign m_st = fx_v[p] && fx_u[p].fu == FU_FMISC;
    fp_misc u_misc (.clk, .v(m_st), .op(fx_u[p].op), .fmt(fx_u[p].fmt), .w(fx_u[p].w), .uns(fx_u[p].uns), .rm(fx_u[p].rm), .a(fx_a[p]), .b(fx_b[p]), .r(mr), .fl(mf));
    always_ff @(posedge clk) begin
      av[0] <= a_st && !killed(kill, fx_u[p].id) && !rst;
      for (int k = 1; k < 3; k++) begin av[k] <= av[k-1] && !killed(kill, aid[k-1]) && !rst; ap[k] <= ap[k-1]; aid[k] <= aid[k-1]; end
      ap[0] <= fx_u[p].pd; aid[0] <= fx_u[p].id;
      mv <= m_st && !killed(kill, fx_u[p].id) && !rst; if (m_st) mu <= fx_u[p];
    end
    assign fwk[p].v   = av[0] || (fr_ok[p] && fr_u[p].fu == FU_FMISC && fr_u[p].frd_v);
    assign fwk[p].tag = {1'b1, av[0] ? ap[0] : fr_u[p].pd}; assign fwk[p].ldm = '0;
    assign fwb[p].v   = av[2] || (mv && mu.frd_v);
    assign fwb[p].tag = av[2] ? ap[2] : mu.pd; assign fwb[p].data = av[2] ? ar : mr;
    assign dn0[NALU+NBR+NLD+NST+3+p] = '{v: av[2] || mv, id: av[2] ? aid[2] : mu.id};
    assign ff_w[p] = '{v: av[2] || mv, id: av[2] ? aid[2] : mu.id}; assign ff_d[p] = av[2] ? af : mf;
    if (p == NFP-1) begin : g_i
      assign mi_wk = fr_ok[p] && fr_u[p].fu == FU_FMISC && fr_u[p].ird_v; assign mi_wp = fr_u[p].pd;
      assign mi_res = mv && mu.ird_v; assign mi_rp = mu.pd; assign mi_rd = mr; assign mi_ri = mu.id;
    end
  end
  assign fdv_free = fdv_rdy && !(fr_v[0] && fr_u[0].fu == FU_FDIV) && !(fx_v[0] && fx_u[0].fu == FU_FDIV);
  fp_divsqrt u_fdv (.clk, .rst, .kill, .v(fx_v[0] && fx_u[0].fu == FU_FDIV), .sqrt(fx_u[0].op == F_SQRT), .fmt(fx_u[0].fmt), .rm(fx_u[0].rm), .a(fx_a[0]), .b(fx_b[0]),
                    .id(fx_u[0].id), .pd(fx_u[0].pd), .ready(fdv_rdy), .o_v(fdv_o), .o_r(fdv_r), .o_f(fdv_f), .o_id(fdv_id), .o_pd(fdv_pd), .o_ack(fdv_ack));
  // shared FP result port: fixed-latency I2F first, FDIV fills the gaps
  assign fdv_ack = fdv_o && !i2f_st && !i2v[1];
  assign fwk[FWB_MISC] = i2f_st ? '{v: 1'b1, tag: {1'b1, ax_u[5].pd}, ldm: '0} : '{v: fdv_ack, tag: {1'b1, fdv_pd}, ldm: '0};
  assign fwb[FWB_MISC] = i2v[1] ? '{v: 1'b1, tag: i2p[1], data: i2r} : '{v: fdv_ack, tag: fdv_pd, data: fdv_r};
  assign dn0[NALU+NBR+NLD+NST+3+NFP] = i2v[1] ? '{v: 1'b1, id: i2i[1]} : '{v: fdv_ack, id: fdv_id};
  assign ff_w[NFP] = dn0[NALU+NBR+NLD+NST+3+NFP]; assign ff_d[NFP] = i2v[1] ? i2f : fdv_f;

  // ------------------------------------------------------------------ system unit and the shared integer result port
  logic        sy_o, sy_pdv, sy_ack, npc_v; xlen_t sy_r; preg_t sy_pd; robid_t sy_id; exc_t sy_x; logic [63:0] sys_npc;
  preg_t       sys_ps; logic misc_gap;
  assign misc_gap = !mi_wk && !mi_res;
  assign dv_ack = dv_o && misc_gap;
  assign sy_ack = sy_o && misc_gap && !dv_o;
  assign iwk[IWB_MISC] = mi_wk ? '{v: 1'b1, tag: {1'b0, mi_wp}, ldm: '0} : dv_ack ? '{v: dv_pdv, tag: {1'b0, dv_pd}, ldm: '0} : '{v: sy_ack && sy_pdv, tag: {1'b0, sy_pd}, ldm: '0};
  assign iwb[IWB_MISC] = mi_res ? '{v: 1'b1, tag: mi_rp, data: mi_rd} : dv_ack ? '{v: dv_pdv, tag: dv_pd, data: dv_r} : '{v: sy_ack && sy_pdv, tag: sy_pd, data: sy_r};
  assign dn0[NALU+NBR+NLD+NST+2] = dv_ack ? '{v: 1'b1, id: dv_id} : '{v: sy_ack, id: sy_id};

  // ================================================================== loads and stores
  logic [NLD-1:0] li_v, lr_v, ld_block, lr_ok; ld_uop_t li_d [NLD], lr_u [NLD]; preg_t lr_s [NLD], lr_sx [NLD]; ldm_t lr_l [NLD]; xlen_t lr_a [NLD], lr_x [NLD];
  logic [NST-1:0] si_v, sr_v, st_block, sr_ok, ti_v, tr_v, tr_ok; sta_uop_t si_d [NST], sr_u [NST]; preg_t sr_s [NST]; ldm_t sr_l [NST], tr_l [NST]; xlen_t sr_a [NST];
  std_uop_t    ti_d [NST], tr_u [NST]; logic [SQW-1:0] ti_ix [NST]; ptag_t tr_s [NST]; xlen_t tr_a [NST];
  logic [NSTQ-1:0] stq_av; logic st_idle;
  wk_t         ld_wk [NLD], lf_wk [NLD]; wb_t lf_wb [NLD]; wk_t lwk [NIWB+NLD]; wb_t ld_iwb [NLD], ld_fwb [NLD]; done_t ld_done [NLD], sta_done [NST]; exc_t ld_x [NLD], sta_x [NST], vio_x [NST], mr_x [NLD];
  // load queues also listen to the early wake-ups of 64-bit loads (pointer chasing: three-cycle load-to-load latency)
  always_comb begin
    for (int i = 0; i < NIWB; i++) lwk[i] = iwk[i];
    for (int i = 0; i < NLD; i++) lwk[NIWB+i] = lf_wk[i];
  end
  robid_t      li_id [NLD]; ptag_t li_s [NLD][2]; ldm_t li_l [NLD];
  if (1) begin : g_lq
    ld_uop_t       e_d [QE]; robid_t e_id [QE]; ptag_t e_s [QE][2]; logic [1:0] e_r [QE]; ldm_t e_l [QE][2]; logic [1:0] e_c [QE]; logic [SQW-1:0] e_wi [QE]; logic [QE-1:0] e_wv, e_v;
    logic [$clog2(IQ_LD+1)-1:0] fr; logic [3:0] cok [NLD];
    always_comb for (int e = 0; e < QE; e++) begin
      ruop_t u; ptag_t t; u = lc_u[e];
      e_d[e] = '{ix_v: u.ix_v, ix_uw: u.ix_uw, ix_sh: u.ix_sh, imm: u.d.imm[11:0], sz: u.d.sz, uns: u.d.uns, fp: u.d.frd_v, pd: u.pd, pd_v: (u.d.ird_v || u.d.frd_v) && !u.mr, ldq: u.ldq, stq: u.stq,
                 mr: u.mr, ms: u.mdp_id, id: u.id};
      e_id[e] = u.id; e_c[e] = 2'd0; e_wv[e] = u.mdp_v; e_wi[e] = u.mdp_id[SQW-1:0];
      e_v[e] = lc_v[e] && !killed(kill, u.id);
      for (int s = 0; s < 2; s++) begin
        t = {1'b0, s == 0 ? u.ps1 : u.ps2};
        e_s[e][s] = t; e_r[e][s] = rdyT[t]; e_l[e][s] = '0;
        for (int p = 0; p < NLD; p++) begin
          if (ldT2[p][t] && ld_cancel[p]) e_r[e][s] = 1'b0;
          e_l[e][s][p][2] = ldT1[p][t];
        end
      end
    end
    always_comb for (int p = 0; p < NLD; p++) cok[p] = {4{!ld_block[p]}};
    iq #(.N(IQ_LD), .NS(2), .NE(QE), .NP(NLD), .NW(NIWB+NLD), .T(ld_uop_t)) u_iq (.clk, .rst, .kill, .enq_v(e_v), .enq_d(e_d), .enq_id(e_id), .enq_ps(e_s), .enq_rd(e_r),
      .enq_lm(e_l), .enq_cls(e_c), .enq_wv(e_wv), .enq_wi(e_wi), .st_av(stq_av), .free(fr), .wk(lwk), .ld_cancel,
      .cls_ok(cok), .iss_v(li_v), .iss_d(li_d), .iss_id(li_id), .iss_ps(li_s), .iss_lm(li_l));
    assign qfree[Q_LD] = 7'(fr);
  end
  for (genvar p = 0; p < NLD; p++) begin : g_ld
    always_ff @(posedge clk) begin
      lr_v[p] <= li_v[p] && !killed(kill, li_id[p]) && !rst;
      if (li_v[p]) begin lr_u[p] <= li_d[p]; lr_s[p] <= li_s[p][0][PW-1:0]; lr_sx[p] <= li_s[p][1][PW-1:0]; lr_l[p] <= li_l[p]; end
    end
    assign lr_ok[p] = lr_v[p] && !lcan(lr_l[p], ld_cancel);
    always_comb begin
      lr_a[p] = bypi(lr_s[p], iprf[lr_s[p]], iwb);
      lr_x[p] = lr_u[p].ix_v ? bypi(lr_sx[p], iprf[lr_sx[p]], iwb) : '0;
      for (int k = 0; k < NLD; k++) if (lf_wb[k].v) begin
        if (lf_wb[k].tag == lr_s[p]) lr_a[p] = lf_wb[k].data;
        if (lf_wb[k].tag == lr_sx[p] && lr_u[p].ix_v) lr_x[p] = lf_wb[k].data;
      end
      if (lr_u[p].ix_uw) lr_x[p][63:32] = '0;
      lr_x[p] = lr_x[p] << lr_u[p].ix_sh;
    end
    assign iwk[IWB_LD+p] = '{v: ld_wk[p].v && !ld_wk[p].tag[PW], tag: ld_wk[p].tag, ldm: ld_wk[p].ldm};
    assign fwk[FWB_LD+p] = '{v: ld_wk[p].v && ld_wk[p].tag[PW], tag: ld_wk[p].tag, ldm: ld_wk[p].ldm};
    assign iwb[IWB_LD+p] = ld_iwb[p]; assign fwb[FWB_LD+p] = ld_fwb[p];
    assign dn0[NALU+NBR+p] = ld_done[p];
    assign ex[p] = ld_x[p];
  end
  for (genvar p = 0; p < NST; p++) begin : g_st
    sta_uop_t      e_d [2]; robid_t e_id [2]; ptag_t e_s [2][1]; logic [0:0] e_r [2]; ldm_t e_l [2][1]; logic [1:0] e_c [2]; logic [SQW-1:0] e_wi [2];
    std_uop_t      f_d [2]; robid_t f_id [2]; ptag_t f_s [2][1]; logic [0:0] f_r [2]; ldm_t f_l [2][1];
    robid_t        i_id [1], j_id [1]; ptag_t i_s [1][1], j_s [1][1]; ldm_t i_l [1], j_l [1]; logic [0:0] i_v, j_v; sta_uop_t i_d [1]; std_uop_t j_d [1]; logic [3:0] cok [1], cok1 [1];
    assign si_v[p] = i_v[0]; assign si_d[p] = i_d[0]; assign ti_v[p] = j_v[0]; assign ti_d[p] = j_d[0]; assign cok[0] = {4{!st_block[p]}}; assign cok1[0] = 4'hF;
    logic [$clog2(IQ_STA+1)-1:0] fr; logic [$clog2(IQ_STD+1)-1:0] gr;
    always_comb for (int e = 0; e < 2; e++) begin
      ruop_t u; u = ds_u[qi[Q_STA+p][e]];
      e_d[e] = '{imm: u.d.imm[11:0], sz: u.d.sz, amo: u.d.fu == FU_AMO, lr: u.d.fu == FU_AMO && u.d.op[4:0] == 5'h02, stq: u.stq, ldq: u.ldq, id: u.id};
      e_id[e] = u.id; e_c[e] = 2'd0; e_wi[e] = '0;
      e_s[e][0] = dt_s[qi[Q_STA+p][e]][0]; e_r[e][0] = dt_r[qi[Q_STA+p][e]][0]; e_l[e][0] = dt_l[qi[Q_STA+p][e]][0];
      u = ds_u[qi[Q_STD+p][e]];
      f_d[e] = '{fp: u.d.f2_v, stq: u.stq, id: u.id};
      f_id[e] = u.id;
      f_s[e][0] = dt_s[qi[Q_STD+p][e]][1]; f_r[e][0] = dt_r[qi[Q_STD+p][e]][1]; f_l[e][0] = dt_l[qi[Q_STD+p][e]][1];
    end
    iq #(.N(IQ_STA), .NS(1), .NE(2), .NW(NIWB), .T(sta_uop_t)) u_iqa (.clk, .rst, .kill, .enq_v(qv[Q_STA+p][1:0]), .enq_d(e_d), .enq_id(e_id), .enq_ps(e_s), .enq_rd(e_r),
      .enq_lm(e_l), .enq_cls(e_c), .enq_wv(2'b0), .enq_wi(e_wi), .st_av('0), .free(fr), .wk(iwk), .ld_cancel,
      .cls_ok(cok), .iss_v(i_v), .iss_d(i_d), .iss_id(i_id), .iss_ps(i_s), .iss_lm(i_l));
    iq #(.N(IQ_STD), .NS(1), .NE(2), .NW(NIWB+NFWB), .T(std_uop_t)) u_iqd (.clk, .rst, .kill, .enq_v(qv[Q_STD+p][1:0]), .enq_d(f_d), .enq_id(f_id), .enq_ps(f_s), .enq_rd(f_r),
      .enq_lm(f_l), .enq_cls(e_c), .enq_wv(2'b0), .enq_wi(e_wi), .st_av('0), .free(gr), .wk(awk), .ld_cancel,
      .cls_ok(cok1), .iss_v(j_v), .iss_d(j_d), .iss_id(j_id), .iss_ps(j_s), .iss_lm(j_l));
    assign qfree[Q_STA+p] = 7'(fr); assign qfree[Q_STD+p] = 7'(gr);
    always_ff @(posedge clk) begin
      sr_v[p] <= si_v[p] && !killed(kill, i_id[0]) && !rst;
      if (si_v[p]) begin sr_u[p] <= si_d[p]; sr_s[p] <= i_s[0][0][PW-1:0]; sr_l[p] <= i_l[0]; end
      tr_v[p] <= ti_v[p] && !killed(kill, j_id[0]) && !rst;
      if (ti_v[p]) begin tr_u[p] <= ti_d[p]; tr_s[p] <= j_s[0][0]; tr_l[p] <= j_l[0]; end
    end
    assign sr_ok[p] = sr_v[p] && !lcan(sr_l[p], ld_cancel);
    assign sr_a[p]  = bypi(sr_s[p], iprf[sr_s[p]], iwb);
    assign ti_ix[p] = ti_d[p].stq[SQW-1:0];
    assign tr_ok[p] = tr_v[p] && !lcan(tr_l[p], ld_cancel);
    assign tr_a[p]  = tr_u[p].fp ? bypf(tr_s[p][PW-1:0], fprf[tr_s[p][PW-1:0]], fwb) : bypi(tr_s[p][PW-1:0], iprf[tr_s[p][PW-1:0]], iwb);
    assign dn0[NALU+NBR+NLD+p] = sta_done[p];
    assign ex[NLD+p] = sta_x[p]; assign ex[NLD+NST+p] = vio_x[p];
  end
  assign ex[NX-1] = sy_x;
  for (genvar p = 0; p < NLD; p++) assign ex[NLD+2*NST+p] = mr_x[p];

  logic        pt_req_v, pt_rsp_v; logic [PLEN-1:0] pt_req_pa; logic [63:0] pt_rsp_d;
  logic        rq_v, rq_pf, rq_rdy, ey_v, rf_v, rf_rdy, wb_v, wb_rdy; logic [PLEN-1:6] rq_la, wb_la; logic [MSW-1:0] rq_id, ey_id, rf_id; logic [511:0] rf_d, wb_d;
  logic        dc_clean, dc_clean_done;
  lsu u_lsu (.clk, .rst, .kill, .pmp, .vm(vm_d), .prv(dpriv), .sum, .mxr, .inv_tlb, .ldq_head, .ldq_tail, .stq_cm, .stq_tail, .al_v(acc), .al_u(acc_u),
             .lr_v(lr_ok), .lr_u, .lr_a, .lr_x, .lr_l, .lf_wk, .lf_wb, .ld_block, .sr_v(sr_ok), .sr_u, .sr_a, .st_block, .di_v(ti_v), .di_ix(ti_ix), .dr_v(tr_ok), .dr_u(tr_u), .dr_d(tr_a),
             .ld_wk, .ld_cancel, .ld_iwb, .ld_fwb, .ld_done, .sta_done, .std_done(dn1), .ld_x, .sta_x, .vio_x, .mr_x, .mr_t, .rob_head, .rob_head_v, .stq_deq, .st_idle, .stq_av,
             .dt_req_v, .dt_req_vpn, .dt_req_rdy, .dt_fill_v, .dt_fill(tfill), .pt_req_v, .pt_req_pa, .pt_rsp_v, .pt_rsp_d,
             .rq_v, .rq_la, .rq_id, .rq_pf, .rq_rdy, .ey_v, .ey_id, .rf_v, .rf_id, .rf_d, .rf_rdy, .wb_v, .wb_la, .wb_d, .wb_rdy,
             .mm_v, .mm_we, .mm_a, .mm_sz, .mm_wd, .mm_ack, .mm_rd, .dc_clean, .dc_clean_done);
  mmu u_mmu (.pmp, .clk, .rst, .inv(inv_tlb), .root(satp_ppn), .it_req_v, .it_req_vpn, .it_req_rdy, .it_fill_v, .dt_req_v, .dt_req_vpn, .dt_req_rdy, .dt_fill_v,
             .fill(tfill), .pt_req_v, .pt_req_pa, .pt_rsp_v, .pt_rsp_d);
  l2 u_l2 (.clk, .rst, .d_v(rq_v), .d_la(rq_la), .d_id(rq_id), .d_rdy(rq_rdy), .ey_v, .ey_id, .dr_v(rf_v), .dr_id(rf_id), .dr_d(rf_d), .dr_rdy(rf_rdy),
           .wb_v, .wb_la, .wb_d, .wb_rdy, .i_v(ic_req_v), .i_la(ic_req_la), .i_id(ic_req_id), .i_rdy(ic_req_rdy), .ir_v(ic_rsp_v), .ir_id(ic_rsp_id), .ir_d(ic_rsp_data),
           .mq_v, .mq_we, .mq_la, .mq_id, .mq_d, .mq_rdy, .mr_v, .mr_id, .mr_d);

  // ================================================================== commit
  logic [3:0]  cm_n; logic [4:0] cm_ff; logic cm_fpd;
  logic        trap_v, trap_irq; logic [3:0] trap_cause; logic [63:0] trap_tval, trap_pc, trap_vec, dbg_cause;
  robid_t      al_id [DW];
  always_comb for (int i = 0; i < DW; i++) al_id[i] = acc_u[i].id;
  rob #(.ND(ND), .NX(NX)) u_rob (.clk, .rst, .kill, .al_v(acc), .al_id, .al_r(acc_r), .al_b0(acc_b0), .al_b1(acc_b1), .al_x(acc_x), .tail(rob_tail), .free(rob_free), .empty(rob_empty),
             .dn0, .dn1, .ff_w, .ff_d, .br_v(bq_v), .br_id(bq_id), .br_tk(bq_tk), .br_mis(bq_ms), .ex, .nofl(sy_nofl), .cm_v, .cm_r, .head(rob_head), .head_v(rob_head_v), .cm_n, .cm_ff, .cm_fpd, .cm_any, .cm_ftq,
             .cb_v, .cb_ftq, .cb_eo, .cb_ty, .x_ftq(fq_ra[NBR]), .x_pcb(fq_pc[NBR]), .trap_v, .trap_irq, .trap_cause, .trap_tval, .trap_pc, .irq_v, .trap_vec,
             .sys_npc_v(npc_v), .sys_npc, .st_idle, .cf, .pf_flush, .mdp_we, .mdp_wa, .mdp_wd);
  csr u_csr (.clk, .rst, .pmp, .sys_v, .sys_u, .sys_ps, .sys_a(iprf[sys_ps]), .o_v(sy_o), .o_r(sy_r), .o_pd(sy_pd), .o_pd_v(sy_pdv), .o_id(sy_id), .o_ack(sy_ack), .o_x(sy_x), .o_nofl(sy_nofl), .sys_rdy, .rob_head, .rob_head_v, .kill,
             .npc_v, .npc(sys_npc), .st_idle, .dc_clean, .dc_clean_done, .inv_ic, .inv_tlb(inv_tlb_c), .flush(cf.v), .trap_v, .trap_irq, .trap_cause, .trap_tval, .trap_pc,
             .trap_vec, .irq_v, .cm_n, .cm_ff, .cm_fpd, .mtip, .msip, .meip, .seip, .mtime, .priv, .dpriv, .vm_i, .vm_d, .sum, .mxr, .fs_off, .frm, .satp_ppn,
             .dbg_trap_cause(dbg_cause));

`ifdef COSIM
  `include "cosim.svh"
`endif
endmodule
