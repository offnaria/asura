// ============================================================================
//  Re-order buffer: in-order commit of up to CW instructions per cycle,
//  precise exceptions, commit-level flushes
// ============================================================================
module rob import asura_pkg::*; #(parameter int ND = 20, parameter int NX = 9) (
  input  logic          clk, rst,
  input  kill_t         kill,
  // allocation
  input  logic [DW-1:0] al_v,
  input  robid_t        al_id [DW],
  input  robe_t         al_r  [DW],
  input  logic [DW-1:0] al_b0, al_b1,
  input  exc_t          al_x,
  output robid_t        tail,
  output logic [RBW:0]  free,
  output logic          empty,
  // completion
  input  done_t         dn0 [ND],
  input  done_t         dn1 [NST],
  input  done_t         ff_w [NFP+1],
  input  logic [4:0]    ff_d [NFP+1],
  input  logic [NBR-1:0] br_v,
  input  robid_t        br_id [NBR],
  input  logic [NBR-1:0] br_tk, br_mis,
  input  exc_t          ex [NX],
  input  done_t         nofl,              // this CSR access changed nothing that younger instructions depend on
  // commit
  output logic [CW-1:0] cm_v,
  output robe_t         cm_r [CW],
  output robid_t        head,
  output logic          head_v,
  output logic [3:0]    cm_n,
  output logic [4:0]    cm_ff,
  output logic          cm_fpd,
  output logic          cm_any,
  output ftqid_t        cm_ftq,
  output logic [CW-1:0] cb_v,
  output ftqid_t        cb_ftq [CW],
  output logic [3:0]    cb_eo [CW],
  output cft_e          cb_ty [CW],
  // traps and flushes
  output ftqid_t        x_ftq,
  input  logic [63:0]   x_pcb,
  output logic          trap_v, trap_irq,
  output logic [3:0]    trap_cause,
  output logic [63:0]   trap_tval, trap_pc,
  input  logic          irq_v,
  input  logic [63:0]   trap_vec,
  input  logic          sys_npc_v,
  input  logic [63:0]   sys_npc,
  input  logic          st_idle,
  output redirect_t     cf,
  output logic          pf_flush,          // re-walk page tables before reporting a page fault
  output logic          mdp_we,
  output logic [9:0]    mdp_wa,
  output logic [SQW-1:0] mdp_wd
);
  robe_t              ent [NROB];
  logic [NROB-1:0]    b0, b1, tk, ms, nf;
  logic [4:0]         ffl [NROB];
  exc_t               xr, xn;
  logic [RBW:0]       cnt;
  logic               pf_retry, fl_v, fl_trap, fl_ser;
  logic [63:0]        hpc, fl_pc;
  robe_t              rh;

  assign cnt    = tail - head;
  assign free   = (RBW+1)'(NROB) - cnt;
  assign empty  = cnt == '0;
  assign head_v = cnt != '0 && !cf.v;
  assign rh     = ent[head[RBW-1:0]];
  assign x_ftq  = rh.ftq;
  assign hpc    = x_pcb + {{58{rh.pcoff == 5'd31}}, rh.pcoff, 1'b0};

  always_comb begin
    logic stop; robid_t id; robe_t r;
    stop = cf.v; cm_n = '0; cm_ff = '0; cm_fpd = 1'b0; cm_any = 1'b0; cm_ftq = rh.ftq; fl_ser = 1'b0; id = '0; r = '0;
    for (int i = 0; i < CW; i++) begin
      id = head + (RBW+1)'(i);
      r = ent[id[RBW-1:0]];
      cm_r[i] = r;
      cm_v[i] = !stop && cnt > (RBW+1)'(i) && !b0[id[RBW-1:0]] && !b1[id[RBW-1:0]] && !(xr.v && xr.id == id);
      cb_v[i] = cm_v[i] && r.cft != CF_NONE && (r.cft != CF_COND || r.known || tk[id[RBW-1:0]]) && (!r.sure || ms[id[RBW-1:0]]);
      cb_ftq[i] = r.ftq; cb_eo[i] = 4'(r.pcoff + 5'(r.wide)); cb_ty[i] = r.cft;
      if (cm_v[i]) begin
        cm_n = cm_n + 4'd1; cm_any = 1'b1; cm_ftq = r.ftq;
        cm_ff = cm_ff | ffl[id[RBW-1:0]];
        if (r.frd_v || ffl[id[RBW-1:0]] != 5'd0) cm_fpd = 1'b1;
        if (r.ser && !nf[id[RBW-1:0]]) fl_ser = 1'b1;
      end
      if (!cm_v[i] || (r.ser && !nf[id[RBW-1:0]])) stop = 1'b1;
    end
    // exceptional events at the head
    trap_v = 1'b0; trap_irq = 1'b0; fl_trap = 1'b0; pf_flush = 1'b0; mdp_we = 1'b0;
    trap_cause = xr.cause; trap_tval = xr.tval; trap_pc = hpc;
    mdp_wa = rh.pch; mdp_wd = xr.tval[SQW-1:0];
    if (xr.cause == 4'd12 || xr.cause == 4'd1) trap_tval = hpc + {62'b0, xr.tval[0], 1'b0};
    if (xr.cause == 4'd3) trap_tval = hpc;
    fl_v = fl_ser;
    fl_pc = sys_npc_v ? sys_npc : hpc + (rh.wide ? 64'd4 : 64'd2);
    if (!cf.v && cnt != '0 && xr.v && xr.id == head) begin
      if (xr.irq) begin
        fl_v = 1'b1; trap_v = irq_v; trap_irq = 1'b1; trap_tval = '0;
        fl_pc = irq_v ? trap_vec : hpc;
      end else if (xr.replay) begin
        fl_v = 1'b1; fl_pc = hpc; mdp_we = rh.ld && !xr.tval[8];        // tval[8]: failed memory renaming, trained elsewhere
      end else if ((xr.cause == 4'd12 || xr.cause == 4'd13 || xr.cause == 4'd15) && !pf_retry) begin
        if (st_idle) begin fl_v = 1'b1; fl_pc = hpc; pf_flush = 1'b1; end
      end else begin
        fl_v = 1'b1; trap_v = 1'b1; fl_pc = trap_vec;
      end
    end
  end

  // oldest exception record
  always_comb begin
    xn = xr;
    if (xr.v && killed(kill, xr.id)) xn.v = 1'b0;
    if (al_x.v && (!xn.v || rob_older(al_x.id, xn.id))) xn = al_x;
    for (int k = 0; k < NX; k++)
      if (ex[k].v && !killed(kill, ex[k].id) && (!xn.v || rob_older(ex[k].id, xn.id))) xn = ex[k];
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      head <= '0; tail <= '0; xr <= '0; pf_retry <= 1'b0; cf <= '0;
    end else begin
      xr <= xn;
      if (cf.v) xr.v <= 1'b0;
      head <= head + (RBW+1)'(cm_n);
      if (cf.v) tail <= head;
      else if (kill.mis) tail <= kill.id + (RBW+1)'(1);
      else tail <= tail + (RBW+1)'($countones(al_v));
      cf <= '0;
      cf.v <= fl_v; cf.pc <= fl_pc; cf.ftq <= rh.ftq; cf.clear <= 1'b1;
      if (cm_any || trap_v) pf_retry <= 1'b0; else if (pf_flush) pf_retry <= 1'b1;
    end
    for (int k = 0; k < ND; k++) if (dn0[k].v) b0[dn0[k].id[RBW-1:0]] <= 1'b0;
    for (int k = 0; k < NST; k++) if (dn1[k].v) b1[dn1[k].id[RBW-1:0]] <= 1'b0;
    for (int k = 0; k <= NFP; k++) if (ff_w[k].v) ffl[ff_w[k].id[RBW-1:0]] <= ff_d[k];
    for (int k = 0; k < NBR; k++) if (br_v[k]) begin tk[br_id[k][RBW-1:0]] <= br_tk[k]; ms[br_id[k][RBW-1:0]] <= br_mis[k]; end
    if (nofl.v) nf[nofl.id[RBW-1:0]] <= 1'b1;
    for (int i = 0; i < DW; i++) if (al_v[i]) begin
      ent[al_id[i][RBW-1:0]] <= al_r[i];
      b0[al_id[i][RBW-1:0]] <= al_b0[i]; b1[al_id[i][RBW-1:0]] <= al_b1[i];
      nf[al_id[i][RBW-1:0]] <= 1'b0; tk[al_id[i][RBW-1:0]] <= 1'b0; ms[al_id[i][RBW-1:0]] <= 1'b0; ffl[al_id[i][RBW-1:0]] <= '0;
    end
  end
endmodule
