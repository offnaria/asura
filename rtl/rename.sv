// ============================================================================
//  Register renaming: RATs, free lists, branch checkpoints, move elimination,
//  memory renaming (a load takes over the data register of the store it is predicted to read),
//  load/store-queue id allocation, serialisation of system instructions
// ============================================================================
module rename import asura_pkg::*; (
  input  logic          clk, rst,
  input  kill_t         kill,
  input  ckpt_t         kill_ck,
  // decoded group
  input  logic [DW-1:0] rn_v,
  input  dec_t          rn_d [DW],
  input  ibe_t          rn_e [DW],
  output logic          rn_rdy,             // the whole group leaves this cycle (or the stage is empty)
  output logic [DW-1:0] rn_left,            // instructions still waiting next cycle
  // machine state
  input  logic          irq,                // an enabled interrupt is pending
  input  logic          rob_empty,
  input  logic [RBW:0]  rob_free,
  input  robid_t        rob_tail,
  input  stqid_t        stq_deq,            // oldest store still in the queue
  input  logic          ds_rdy,
  // renamed group (combinational, registered by the dispatch stage)
  output logic [DW-1:0] acc,
  output ruop_t         acc_u [DW],
  output robe_t         acc_r [DW],
  output logic [DW-1:0] acc_b0, acc_b1,     // completions still owed (main / store data)
  output exc_t          acc_x,              // oldest exception found at decode
  // memory-dependence predictor training
  input  logic          mdp_we,
  input  logic [9:0]    mdp_wa,
  input  logic [SQW-1:0] mdp_wd,
  input  mrt_t          mr_t,               // memory-renaming predictor training
  // commit
  input  logic [CW-1:0] cm_v,
  input  robe_t         cm_r [CW],
  input  logic          cm_flush,           // commit-level flush is being broadcast
  output ldqid_t        ldq_head, ldq_tail,
  output stqid_t        stq_cm, stq_tail
);
  typedef logic [31:0][PW-1:0] rat_t;
  rat_t          rat_i, rat_f, arat_i, arat_f;
  // free lists: circular queues; allocation can be rolled back by restoring the head pointer
  preg_t         fl_i [256], fl_f [256];
  logic [8:0]    hd_i, hd_f, tl_i, tl_f, ch_i, ch_f;           // speculative head, tail, committed head
  // checkpoints
  typedef struct packed { rat_t ri, rf; logic [8:0] hi, hf; ldqid_t lq; stqid_t sq; } ck_t;
  ck_t           ck [NCKPT];
  logic [CKW:0]  ck_hd, ck_tl;
  logic          ser_busy, blocked;

  // memory-dependence predictor: load PC -> distance (in stores) to the producer
  logic [SQW-1:0] mdp_dist [1024];
  logic [1:0]     mdp_conf [1024];
  logic [16:0]    mdp_clk;

  // memory renaming.  The predictor names the store (by distance) whose data register holds exactly the value the load
  // will read.  The load's destination is mapped onto that register; the load itself still executes and checks the value.
  // Two tables: indexed by the load's PC alone, and by PC and recent path; the first one that is sure decides.
  logic [SQW-1:0] mrp_ds [2][1 << MRW];
  mrc_t           mrp_cf [2][1 << MRW];
  preg_t          sm_pd [NSTQ];             // data register of every store in the queue
  logic [NSTQ-1:0] sm_fp, sm_ok;
  // Reference table: a register taken over by an in-flight load must not be released when its old name is overwritten.
  // owe: such a release was suppressed; zmb: the load was squashed afterwards, so the release is still to be done.
  logic [NMR-1:0] mt_v, mt_owe, mt_zmb, mt_fp;
  preg_t          mt_pd [NMR];
  robid_t         mt_id [NMR];

  rat_t       ai, af;
  logic [CW-1:0] fre_i, fre_f;
  preg_t      old [CW];
  logic [3:0] c_ai, c_af, c_ld, c_st, c_ck;
  logic [NMR-1:0] mt_l, mt_o;                 // table entries still in flight after this cycle's commits; suppressed releases
  logic       z_v, z_fre; logic [4:0] z_ix;

  // ------------------------------------------------------------------ group processing
  logic [DW-1:0] a_i, a_f, isld, isst, isck, mr;
  logic [4:0]    mr_ix [DW];
  preg_t         pd [DW];
  logic [3:0]    n_i [DW+1], n_f [DW+1], n_l [DW+1], n_s [DW+1], n_c [DW+1], n_r [DW+1];
  logic [8:0]    fr_i, fr_f;
  logic [LQW:0]  fr_l;
  logic [SQW:0]  fr_s;
  logic [CKW:0]  fr_c;
  rat_t          ri [DW+1], rf [DW+1];
  logic          irq_take;
  logic          ser_acc, exc_acc;

  assign fr_i = tl_i - hd_i;
  assign fr_f = tl_f - hd_f;
  assign fr_l = (LQW+1)'(NLDQ) - (ldq_tail - ldq_head);
  assign fr_s = (SQW+1)'(NSTQ) - (stq_tail - stq_deq);
  assign fr_c = (CKW+1)'(NCKPT) - (ck_tl - ck_hd);

  always_comb begin
    logic stop, first, ser, v, dexc, mvi, mvf;
    dec_t d; ibe_t e; logic [9:0] h; logic [1:0][MRW-1:0] g; logic [SQW-1:0] mds; logic mcf; preg_t mv_src; preg_t sp; logic sf, so; stqid_t sid; logic [NMR-1:0] mfr;
    stop = !ds_rdy || blocked || kill.flush || kill.mis || cm_flush || (ser_busy && !rob_empty);
    first = 1'b1; acc = '0; acc_x = '0; ser_acc = 1'b0; exc_acc = 1'b0; irq_take = 1'b0;
    n_i[0] = '0; n_f[0] = '0; n_l[0] = '0; n_s[0] = '0; n_c[0] = '0; n_r[0] = '0;
    ri[0] = rat_i; rf[0] = rat_f;
    ser = 1'b0; v = 1'b0; dexc = 1'b0; mvi = 1'b0; mvf = 1'b0; d = '0; e = '0; h = '0; g = '0; mds = '0; mcf = 1'b0; mv_src = '0;
    acc_b0 = '0; acc_b1 = '0; mr = '0; mfr = ~mt_v; sp = '0; sf = 1'b0; so = 1'b0; sid = '0;
    for (int i = 0; i < DW; i++) begin
      d = rn_d[i]; e = rn_e[i];
      v = rn_v[i];
      if (v && first && irq) begin              // turn the oldest waiting instruction into an interrupt marker
        d = '0; d.fu = FU_NONE;
        irq_take = !stop;
      end
      dexc = (v && first && irq) || e.exc != 2'd0 || d.ill || d.ecall || d.ebreak;
      if (e.exc != 2'd0) begin d.fu = FU_NONE; d.ird_v = 1'b0; d.frd_v = 1'b0; d.mv = 1'b0; d.serial = 1'b0; d.csr = 1'b0; end
      ser  = d.serial;
      isld[i] = d.fu == FU_LD;
      isst[i] = d.fu == FU_ST || d.fu == FU_AMO;
      isck[i] = d.fu == FU_BR;
      mvi = d.mv && d.ird_v;                    // integer move / zero: map rd onto the source register
      mvf = d.mv && d.frd_v;
      acc_u[i] = '0;
      acc_u[i].stq = stq_tail + (SQW+1)'(n_s[i]);
      // memory renaming: find the data register of the predicted store
      h = e.pch; g[0] = MRW'(e.pch); g[1] = e.pcm;
      mds = mr_sure(mrp_cf[0][g[0]]) ? mrp_ds[0][g[0]] : mrp_ds[1][g[1]];
      mcf = mr_sure(mrp_cf[0][g[0]]) || mr_sure(mrp_cf[1][g[1]]);
      sid = acc_u[i].stq - (SQW+1)'(mds);
      sp = sm_pd[sid[SQW-1:0]]; sf = sm_fp[sid[SQW-1:0]]; so = sm_ok[sid[SQW-1:0]];
      for (int j = 0; j < i; j++) if (isst[j] && acc_u[j].stq == sid) begin sp = acc_u[j].ps2; sf = acc_u[j].d.f2_v; so = acc_u[j].d.fu == FU_ST; end
      mr_ix[i] = '0;
      for (int k = NMR-1; k >= 0; k--) if (mfr[k]) mr_ix[i] = 5'(k);
      mr[i] = MEMREN && isld[i] && (d.ird_v || d.frd_v) && mcf && mds != '0 && so && sf == d.frd_v && mfr != '0
              && (SQW+1)'(mds) <= (acc_u[i].stq - (stq_cm + (SQW+1)'(c_st)));       // the store has not committed: its register is still allocated
      a_i[i] = d.ird_v && !mvi && !mr[i];
      a_f[i] = d.frd_v && !mvf && !mr[i];
      if (v && !stop && ser && !(first && rob_empty)) stop = 1'b1;
      if (n_i[i] + 4'd1 > 4'(fr_i > 9'd8 ? 9'd8 : fr_i) && a_i[i]) stop = 1'b1;
      if (n_f[i] + 4'd1 > 4'(fr_f > 9'd8 ? 9'd8 : fr_f) && a_f[i]) stop = 1'b1;
      if (n_l[i] + 4'd1 > 4'(fr_l > (LQW+1)'(8) ? (LQW+1)'(8) : fr_l) && isld[i]) stop = 1'b1;
      if (n_s[i] + 4'd1 > 4'(fr_s > (SQW+1)'(8) ? (SQW+1)'(8) : fr_s) && isst[i]) stop = 1'b1;
      if (n_c[i] + 4'd1 > 4'(fr_c > (CKW+1)'(8) ? (CKW+1)'(8) : fr_c) && isck[i]) stop = 1'b1;
      if (n_r[i] + 4'd1 > 4'(rob_free > (RBW+1)'(8) ? (RBW+1)'(8) : rob_free)) stop = 1'b1;
      acc[i] = v && !stop;
      // sources, seen through the older instructions of this group
      if (acc[i] && mr[i]) mfr[mr_ix[i]] = 1'b0;
      acc_u[i].d   = d;
      acc_u[i].ps1 = d.f1_v ? rf[i][d.rs1] : d.i1_v ? ri[i][d.rs1] : '0;
      acc_u[i].ps2 = d.f2_v ? rf[i][d.rs2] : d.i2_v ? ri[i][d.rs2] : '0;
      acc_u[i].ps3 = d.f3_v ? rf[i][d.rs3] : '0;
      // dependence collapsing: a single-source ALU operation fed by a two-register logic operation of the same group
      // reads that operation's sources directly and executes both in one cycle
      if (d.fu == FU_ALU && d.use_imm && !d.use_pc && d.i1_v && !d.mv)
        for (int j = 0; j < i; j++) if (acc[j] && rn_d[j].ird_v && rn_d[j].rd == d.rs1) begin
          acc_u[i].ps1 = ri[i][d.rs1]; acc_u[i].ps2 = '0; acc_u[i].pre = 3'd0;
          if (rn_d[j].fu == FU_ALU && !rn_d[j].use_imm && !rn_d[j].w && !rn_d[j].mv && rn_d[j].i1_v && rn_d[j].i2_v && pre_code(rn_d[j].op) != 3'd0) begin
            acc_u[i].ps1 = acc_u[j].ps1; acc_u[i].ps2 = acc_u[j].ps2; acc_u[i].pre = pre_code(rn_d[j].op);
          end
        end
      // indexed loads: base + scaled index computed by an older instruction of the group is folded into the address
      if (d.fu == FU_LD && d.i1_v)
        for (int j = 0; j < i; j++) if (acc[j] && rn_d[j].ird_v && rn_d[j].rd == d.rs1) begin
          acc_u[i].ps1 = ri[i][d.rs1]; acc_u[i].ps2 = '0; {acc_u[i].ix_v, acc_u[i].ix_uw, acc_u[i].ix_sh} = 4'b0;
          if (rn_d[j].fu == FU_ALU && !rn_d[j].use_imm && !rn_d[j].w && !rn_d[j].mv && rn_d[j].i1_v && rn_d[j].i2_v && ix_code(rn_d[j].op) != 4'b0) begin
            acc_u[i].ps1 = acc_u[j].ps2; acc_u[i].ps2 = acc_u[j].ps1; {acc_u[i].ix_v, acc_u[i].ix_uw, acc_u[i].ix_sh} = ix_code(rn_d[j].op);
          end
        end
      mv_src = acc_u[i].ps1;
      pd[i] = mvi || mvf ? mv_src : mr[i] ? sp : d.frd_v ? fl_f[hd_f[7:0] + 8'(n_f[i])] : d.ird_v ? fl_i[hd_i[7:0] + 8'(n_i[i])] : '0;
      acc_u[i].pd    = pd[i];
      acc_u[i].id    = rob_tail + (RBW+1)'(n_r[i]);
      acc_u[i].ldq   = ldq_tail + (LQW+1)'(n_l[i]);
      acc_u[i].ckpt  = ck_tl[CKW-1:0] + CKW'(n_c[i]);
      acc_u[i].ftq   = e.ftq; acc_u[i].pcoff = e.pcoff; acc_u[i].wide = e.wide; acc_u[i].ptk = e.ptk; acc_u[i].cft = e.cft;
      acc_u[i].mdp_v  = isld[i] && mdp_conf[h] != 2'd0 && (SQW+1)'(mdp_dist[h]) <= (acc_u[i].stq - stq_deq) && mdp_dist[h] != '0;
      acc_u[i].mdp_id = acc_u[i].stq - (SQW+1)'(mdp_dist[h]);
      acc_u[i].mr = mr[i]; acc_u[i].mr_ix = g;
      for (int k = 0; k < 2; k++) begin acc_u[i].mr_ds[k] = mrp_ds[k][g[k]]; acc_u[i].mr_cf[k] = mrp_cf[k][g[k]]; end
      if (mr[i]) begin acc_u[i].mdp_v = 1'b1; acc_u[i].mdp_id = sid; end
      if (mvi || mvf) acc_u[i].d.fu = FU_NONE;
      acc_r[i] = '{ird_v: d.ird_v, frd_v: d.frd_v, rd: d.rd, pd: pd[i], alloc: a_i[i] || a_f[i], ld: isld[i], st: isst[i], ck: isck[i],
                   cft: dexc ? CF_NONE : e.cft, known: e.known, sure: e.sure, ftq: e.ftq, pcoff: e.pcoff, wide: e.wide, ser: ser || d.csr, pch: e.pch,
                   mr: mr[i], mi: mr_ix[i]};
      acc_b0[i] = acc_u[i].d.fu != FU_NONE;
      acc_b1[i] = d.fu == FU_ST;
      if (acc[i] && dexc) begin
        acc_x.v = 1'b1; acc_x.id = acc_u[i].id; acc_x.irq = v && first && irq;
        acc_x.cause = e.exc == 2'd1 ? 4'd12 : e.exc == 2'd2 ? 4'd1 : d.ecall ? 4'd8 : d.ebreak ? 4'd3 : 4'd2;   // ecall: privilege added at commit
        acc_x.tval  = d.ill && e.exc == 2'd0 ? {32'b0, e.wide ? e.ins : {16'b0, e.ins[15:0]}}
                                                         : {63'b0, e.exc != 2'd0 && e.exc_hi};      // address-type tvals are formed at commit
        exc_acc = 1'b1; stop = 1'b1;            // nothing younger can commit: stop here
      end
      if (acc[i] && ser) begin ser_acc = 1'b1; stop = 1'b1; end
      n_i[i+1] = n_i[i] + 4'(acc[i] && a_i[i]);
      n_f[i+1] = n_f[i] + 4'(acc[i] && a_f[i]);
      n_l[i+1] = n_l[i] + 4'(acc[i] && isld[i]);
      n_s[i+1] = n_s[i] + 4'(acc[i] && isst[i]);
      n_c[i+1] = n_c[i] + 4'(acc[i] && isck[i]);
      n_r[i+1] = n_r[i] + 4'(acc[i]);
      ri[i+1] = ri[i]; rf[i+1] = rf[i];
      if (acc[i] && d.ird_v) ri[i+1][d.rd] = pd[i];
      if (acc[i] && d.frd_v) rf[i+1][d.rd] = pd[i];
      if (v) begin first = 1'b0; if (!acc[i]) stop = 1'b1; end
    end
    rn_left = rn_v & ~acc;
    rn_rdy  = rn_left == '0;
  end

  // ------------------------------------------------------------------ commit: architectural maps, register release
  always_comb begin
    logic used;
    mt_l = mt_v; mt_o = mt_owe;
    ai = arat_i; af = arat_f; fre_i = '0; fre_f = '0; used = 1'b0;
    c_ai = '0; c_af = '0; c_ld = '0; c_st = '0; c_ck = '0;
    for (int i = 0; i < CW; i++) begin
      old[i] = '0;
      if (cm_v[i] && cm_r[i].mr) mt_l[cm_r[i].mi] = 1'b0;
      if (cm_v[i]) begin
        c_ld = c_ld + 4'(cm_r[i].ld); c_st = c_st + 4'(cm_r[i].st); c_ck = c_ck + 4'(cm_r[i].ck);
        if (cm_r[i].ird_v) begin
          old[i] = ai[cm_r[i].rd];
          ai[cm_r[i].rd] = cm_r[i].pd;
          used = 1'b0;
          for (int r = 0; r < 32; r++) if (ai[r] == old[i]) used = 1'b1;    // still named by another register (after a move)?
          for (int m = 0; m < NMR; m++) if (mt_l[m] && !mt_fp[m] && mt_pd[m] == old[i]) begin mt_o[m] = !used || mt_o[m]; end
          for (int m = 0; m < NMR; m++) if (mt_l[m] && !mt_fp[m] && mt_pd[m] == old[i]) used = 1'b1;
          fre_i[i] = !used;
          c_ai = c_ai + 4'(cm_r[i].alloc);
        end
        if (cm_r[i].frd_v) begin
          old[i] = af[cm_r[i].rd];
          af[cm_r[i].rd] = cm_r[i].pd;
          used = 1'b0;
          for (int r = 0; r < 32; r++) if (af[r] == old[i]) used = 1'b1;
          for (int m = 0; m < NMR; m++) if (mt_l[m] && mt_fp[m] && mt_pd[m] == old[i]) begin mt_o[m] = !used || mt_o[m]; end
          for (int m = 0; m < NMR; m++) if (mt_l[m] && mt_fp[m] && mt_pd[m] == old[i]) used = 1'b1;
          fre_f[i] = !used;
          c_af = c_af + 4'(cm_r[i].alloc);
        end
      end
    end
    // one squashed entry per cycle: release its register unless somebody else still names it
    z_v = 1'b0; z_ix = '0; z_fre = 1'b0;
    for (int m = 0; m < NMR; m++) if (mt_v[m] && mt_zmb[m] && !z_v) begin z_v = 1'b1; z_ix = 5'(m); end
    if (z_v) begin
      z_fre = 1'b1;
      for (int r = 0; r < 32; r++) if ((mt_fp[z_ix] ? af[r] : ai[r]) == mt_pd[z_ix]) z_fre = 1'b0;
      for (int m = 0; m < NMR; m++) if (mt_l[m] && 5'(m) != z_ix && mt_fp[m] == mt_fp[z_ix] && mt_pd[m] == mt_pd[z_ix]) z_fre = 1'b0;
    end
  end

  // ------------------------------------------------------------------ state
  ck_t kc;
  assign kc = ck[kill_ck];
  always_ff @(posedge clk) begin
    logic [7:0] ti, tf; logic [8:0] ni, nf;
    if (rst) begin
      for (int r = 0; r < 32; r++) begin rat_i[r] <= PW'(r); rat_f[r] <= PW'(r); arat_i[r] <= PW'(r); arat_f[r] <= PW'(r); end
      for (int i = 0; i < 256; i++) begin fl_i[i] <= PW'(i + 32); fl_f[i] <= PW'(i + 32); end
      hd_i <= '0; ch_i <= '0; tl_i <= 9'(NIPR - 32);
      hd_f <= '0; ch_f <= '0; tl_f <= 9'(NFPR - 32);
      ck_hd <= '0; ck_tl <= '0; ser_busy <= 1'b0; blocked <= 1'b0;
      ldq_head <= '0; ldq_tail <= '0; stq_cm <= '0; stq_tail <= '0;
    end else begin
      // rename
      if (kill.flush) begin
        rat_i <= ai; rat_f <= af; hd_i <= ch_i + 9'(c_ai); hd_f <= ch_f + 9'(c_af);
        ldq_tail <= ldq_head + (LQW+1)'(c_ld); stq_tail <= stq_cm + (SQW+1)'(c_st);
        ck_tl <= ck_hd + (CKW+1)'(c_ck);
      end else if (kill.mis) begin
        rat_i <= kc.ri; rat_f <= kc.rf; hd_i <= kc.hi; hd_f <= kc.hf; ldq_tail <= kc.lq; stq_tail <= kc.sq;
        ck_tl <= ck_hd + {1'b0, kill_ck - ck_hd[CKW-1:0]} + (CKW+1)'(1);
      end else begin
        rat_i <= ri[DW]; rat_f <= rf[DW];
        hd_i <= hd_i + 9'(n_i[DW]); hd_f <= hd_f + 9'(n_f[DW]);
        ldq_tail <= ldq_tail + (LQW+1)'(n_l[DW]); stq_tail <= stq_tail + (SQW+1)'(n_s[DW]);
        ck_tl <= ck_tl + (CKW+1)'(n_c[DW]);
      end
      if (kill.flush || kill.mis) blocked <= 1'b0; else if (exc_acc) blocked <= 1'b1;
      if (kill.flush || kill.mis) ser_busy <= 1'b0; else if (ser_acc) ser_busy <= 1'b1; else if (rob_empty) ser_busy <= 1'b0;
      // commit
      arat_i <= ai; arat_f <= af;
      ch_i <= ch_i + 9'(c_ai); ch_f <= ch_f + 9'(c_af);
      ldq_head <= ldq_head + (LQW+1)'(c_ld); stq_cm <= stq_cm + (SQW+1)'(c_st); ck_hd <= ck_hd + (CKW+1)'(c_ck);
      ti = tl_i[7:0]; tf = tl_f[7:0]; ni = '0; nf = '0;
      for (int i = 0; i < CW; i++) begin
        if (fre_i[i]) begin fl_i[ti] <= old[i]; ti = ti + 8'd1; ni = ni + 9'd1; end
        if (fre_f[i]) begin fl_f[tf] <= old[i]; tf = tf + 8'd1; nf = nf + 9'd1; end
      end
      if (z_fre && !mt_fp[z_ix]) begin fl_i[ti] <= mt_pd[z_ix]; ni = ni + 9'd1; end
      if (z_fre &&  mt_fp[z_ix]) begin fl_f[tf] <= mt_pd[z_ix]; nf = nf + 9'd1; end
      tl_i <= tl_i + ni; tl_f <= tl_f + nf;
    end
    for (int i = 0; i < DW; i++) if (acc[i] && isck[i])
      ck[acc_u[i].ckpt] <= '{ri: ri[i+1], rf: rf[i+1], hi: hd_i + 9'(n_i[i+1]), hf: hd_f + 9'(n_f[i+1]),
                             lq: ldq_tail + (LQW+1)'(n_l[i+1]), sq: stq_tail + (SQW+1)'(n_s[i+1])};
  end

  // memory renaming: reference table, store map, predictor
  always_ff @(posedge clk) begin
    if (rst) begin mt_v <= '0; mt_owe <= '0; mt_zmb <= '0; for (int k = 0; k < 2; k++) for (int i = 0; i < (1 << MRW); i++) begin mrp_cf[k][i] <= '0; mrp_ds[k][i] <= '0; end end
    else begin
      mt_owe <= mt_o;
      for (int m = 0; m < NMR; m++) begin
        if (!mt_l[m]) mt_v[m] <= 1'b0;
        else if (!mt_zmb[m] && killed(kill, mt_id[m])) begin mt_zmb[m] <= mt_o[m]; mt_v[m] <= mt_o[m]; end
      end
      if (z_v) mt_v[z_ix] <= 1'b0;
      for (int i = 0; i < DW; i++) if (acc[i] && mr[i]) begin
        mt_v[mr_ix[i]] <= 1'b1; mt_owe[mr_ix[i]] <= 1'b0; mt_zmb[mr_ix[i]] <= 1'b0; mt_fp[mr_ix[i]] <= acc_r[i].frd_v; mt_pd[mr_ix[i]] <= pd[i]; mt_id[mr_ix[i]] <= acc_u[i].id;
      end
      if (mr_t.v) for (int k = 0; k < 2; k++) begin
        mrc_t q; q = mrp_cf[k][mr_t.ix[k]];
        if (!mr_t.good) begin if (mr_t.wrong && q.f != 2'd3) q.f = q.f + 2'd1; q.c = '0; end
        else if (mrp_ds[k][mr_t.ix[k]] != mr_t.ds) begin mrp_ds[k][mr_t.ix[k]] <= mr_t.ds; q.c = 5'd1; end
        // repeat offenders climb slowly: only every 4th or 16th success counts
        else if (q.c != 5'd31 && !(q.f == 2'd2 && mdp_clk[1:0] != 2'd0) && !(q.f == 2'd3 && mdp_clk[3:0] != 4'd0)) q.c = q.c + 5'd1;
        mrp_cf[k][mr_t.ix[k]] <= q;
      end
    end
    for (int i = 0; i < DW; i++) if (acc[i] && isst[i]) begin
      sm_pd[acc_u[i].stq[SQW-1:0]] <= acc_u[i].ps2; sm_fp[acc_u[i].stq[SQW-1:0]] <= acc_u[i].d.f2_v; sm_ok[acc_u[i].stq[SQW-1:0]] <= acc_u[i].d.fu == FU_ST;
    end
  end

  // memory-dependence predictor: trained by ordering violations, slowly forgets
  always_ff @(posedge clk) begin
    if (rst) begin mdp_clk <= '0; for (int i = 0; i < 1024; i++) mdp_conf[i] <= '0; end
    else begin
      mdp_clk <= mdp_clk + 17'd1;
      if (mdp_clk[6:0] == '0 && mdp_conf[mdp_clk[16:7]] != 2'd0) mdp_conf[mdp_clk[16:7]] <= mdp_conf[mdp_clk[16:7]] - 2'd1;
      if (mdp_we) begin mdp_conf[mdp_wa] <= 2'd3; mdp_dist[mdp_wa] <= mdp_wd; end
    end
  end
endmodule
