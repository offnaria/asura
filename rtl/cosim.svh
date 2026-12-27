  // Simulation only: report every retired instruction and trap to the C++ checker
  import "DPI-C" function void dpi_commit(input longint unsigned pc, input int unsigned rdinfo, input longint unsigned val);
  import "DPI-C" function void dpi_trap(input longint unsigned pc, input longint unsigned cause, input longint unsigned tval);
  import "DPI-C" function void dpi_event(input int unsigned kind, input int unsigned n);
  import "DPI-C" function void dpi_misp(input longint unsigned pc, input int unsigned cft);
  always @(posedge clk) if (!rst) begin
    if (kill.mis && !kill.flush) dpi_misp(u_fe.fq_pc_m[rd.ftq] + {59'b0, rd.eoff, 1'b0}, {28'b0, rd.taken, rd.cft});
    for (int i = 0; i < CW; i++) if (cm_v[i])
      dpi_commit(u_fe.fq_pc_m[cm_r[i].ftq] + {{58{cm_r[i].pcoff == 5'd31}}, cm_r[i].pcoff, 1'b0},
                 {24'b0, cm_r[i].cft != CF_NONE, cm_r[i].frd_v, cm_r[i].ird_v, cm_r[i].rd},
                 cm_r[i].frd_v ? fprf[cm_r[i].pd] : iprf[cm_r[i].pd]);
    if (trap_v) dpi_trap(trap_pc, dbg_cause, trap_tval);
    // performance events
    if (kill.mis && !kill.flush) dpi_event(0, 1);
    if (cf.v) dpi_event(1, 1);
    if (mdp_we) dpi_event(2, 1);
    for (int i = 0; i < CW; i++) if (cm_v[i] && cm_r[i].mr) dpi_event(26, 1);
    if (|{u_lsu.mr_x[0].v, u_lsu.mr_x[1].v, u_lsu.mr_x[2].v}) dpi_event(27, 1);
    if (rn_v == '0) dpi_event(3, 1);
    else if (acc == '0) begin
      dpi_event(4, 1);
      if (!ds_rdy) dpi_event(5, 1);
      else if (rob_free < 9'd8) dpi_event(6, 1);
      else dpi_event(7, 1);
    end
    if (|u_lsu.m2_v) for (int p = 0; p < NLD; p++) if (u_lsu.m2_v[p]) begin
      dpi_event(8, 1);
      if (u_lsu.m2_o[p] == 4'd9) dpi_event(9, 1);
      if (!u_lsu.m2_ok[p]) dpi_event(10, 1);
      if (u_lsu.m2_o[p] == 4'd1) dpi_event(11, 1);
      if (u_lsu.m2_o[p] == 4'd6 || u_lsu.m2_o[p] == 4'd7) dpi_event(12, 1);
    end
    if (u_fe.f3_redir) dpi_event(13, 1);
    if (u_fe.f2_redir) dpi_event(14, 1);
    dpi_event(15, 32'($countones(acc)));
    if (acc == '0 && rn_v != '0 && ds_rdy) begin
      if (u_rn.ser_busy || (rn_d[0].serial && rn_v[0]) || u_rn.blocked) dpi_event(18, 1);
      else if (u_rn.fr_i < 9'd1) dpi_event(19, 1); else if (u_rn.fr_f < 9'd1) dpi_event(20, 1);
      else if (u_rn.fr_l == '0) dpi_event(21, 1); else if (u_rn.fr_s == '0) dpi_event(22, 1); else if (u_rn.fr_c == '0) dpi_event(23, 1); else if (rob_free == '0) dpi_event(24, 1); else dpi_event(25, 1);
    end
    dpi_event(16, rn_left == '0 ? 32'(DW - $countones(rn_v)) : 0);      // slots lost: nothing to rename
    dpi_event(17, 32'($countones(rn_left)));                               // slots lost: back end full
  end
  // hang diagnosis: print the interesting state once
  int stuck;
  always @(posedge clk) begin
    if (rst || cm_any || trap_v || u_csr.st == 3'd1) stuck <= 0; else stuck <= stuck + 1;
    if (stuck == 6000) begin
      $display("HANG t: rob head=%0d tail=%0d b0=%b b1=%b xr.v=%b id=%0d cause=%0d replay=%b", rob_head, rob_tail, u_rob.b0[rob_head[RBW-1:0]], u_rob.b1[rob_head[RBW-1:0]], u_rob.xr.v, u_rob.xr.id, u_rob.xr.cause, u_rob.xr.replay);
      $display("  head ftq=%0d pcoff=%0d ld=%b st=%b ser=%b  priv=%0d vm_i=%b vm_d=%b", u_rob.rh.ftq, u_rob.rh.pcoff, u_rob.rh.ld, u_rob.rh.st, u_rob.rh.ser, priv, vm_i, vm_d);
      $display("  fe: f1v=%b f2v=%b f3v=%b f0pc=%h f1pc=%h f2pc=%h halt=%b wic=%b wtlb=%b itreq=%b itbusy=%b msv=%b sent=%b ibcnt=%0d fq=%0d/%0d", u_fe.f1_v, u_fe.f2_v, u_fe.f3_v, u_fe.f0_r.pc[0], u_fe.f1_pc[0], u_fe.f2_pc[0], u_fe.halt, u_fe.wait_ic, u_fe.wait_tlb, u_fe.it_req_v, u_fe.it_busy, u_fe.ms_v, u_fe.ms_sent, u_fe.ib_cnt, u_fe.fq_head, u_fe.fq_tail);
      $display("  rn_v=%b acc=%b blocked=%b ser_busy=%b ds_v=%b free i=%0d f=%0d l=%0d s=%0d c=%0d", rn_v, acc, u_rn.blocked, u_rn.ser_busy, ds_v, u_rn.fr_i, u_rn.fr_f, u_rn.fr_l, u_rn.fr_s, u_rn.fr_c);
      $display("  lsu: stq deq=%0d cm=%0d tail=%0d dp=%0d  ldq %0d..%0d st=%0d ust=%0d ms=%b sent=%b wbb=%b dtreq=%b dtbusy=%b", stq_deq, stq_cm, stq_tail, u_lsu.dp, ldq_head, ldq_tail, u_lsu.lq_st[ldq_head[LQW-1:0]], u_lsu.ust, u_lsu.ms_v, u_lsu.ms_sent, u_lsu.wbb_v, u_lsu.dt_req_v, u_lsu.dt_busy);
      $display("  mmu st=%0d lv=%0d vpn=%h pt_req=%b pa=%h ptbusy=%b  l2 ms=%b fb=%b mqn=%0d csr st=%0d", u_mmu.st, u_mmu.lv, u_mmu.vpn, pt_req_v, pt_req_pa, u_lsu.pt_busy, u_l2.ms_v, u_l2.fb_v, u_l2.mq_n, u_csr.st);
    end
  end
  // WFI: let the test bench fast-forward time
  import "DPI-C" function void dpi_wfi();
  always @(posedge clk) if (!rst && u_csr.st == 3'd1 && u_csr.u.d.op == S_WFI && !u_csr.ill) dpi_wfi();
  // per-instruction pipeline timing (enabled from the test bench with -pipe)
  import "DPI-C" function int dpi_pipe_on();
  import "DPI-C" function void dpi_pipe(input longint unsigned pc, input int f, input int r, input int i, input int d, input int c);
  int cyc; int t_f [NFTQ], t_r [NROB], t_i [NROB], t_d [NROB], t_ff [NROB]; logic pon;
  always @(posedge clk) begin
    cyc <= rst ? 0 : cyc + 1; pon <= dpi_pipe_on() != 0;
    if (pon) begin
      for (int l = 0; l < NLN; l++) if (u_fe.fq_alloc[l]) t_f[u_fe.fq_ix[l]] = cyc;
      for (int i = 0; i < DW; i++) if (acc[i]) begin t_r[al_id[i][RBW-1:0]] = cyc; t_ff[al_id[i][RBW-1:0]] = t_f[acc_r[i].ftq]; t_i[al_id[i][RBW-1:0]] = 0; t_d[al_id[i][RBW-1:0]] = cyc; end
      for (int p = 0; p < NALU; p++) if (ai_v[p]) t_i[ai_d[p].id[RBW-1:0]] = cyc;
      for (int p = 0; p < NLD; p++) if (li_v[p]) begin t_i[li_d[p].id[RBW-1:0]] = cyc; end
      for (int p = 0; p < NST; p++) begin if (si_v[p]) t_i[si_d[p].id[RBW-1:0]] = cyc; if (ti_v[p]) t_i[ti_d[p].id[RBW-1:0]] = cyc; end
      for (int p = 0; p < NFP; p++) if (fi_v[p]) t_i[fi_d[p].id[RBW-1:0]] = cyc;
      for (int k = 0; k < ND; k++) if (dn0[k].v) t_d[dn0[k].id[RBW-1:0]] = cyc;
      for (int k = 0; k < NST; k++) if (dn1[k].v && t_d[dn1[k].id[RBW-1:0]] < cyc) t_d[dn1[k].id[RBW-1:0]] = cyc;
      for (int i = 0; i < CW; i++) if (cm_v[i]) begin
        automatic logic [RBW-1:0] k = RBW'(rob_head + (RBW+1)'(i));
        dpi_pipe(u_fe.fq_pc_m[cm_r[i].ftq] + {{58{cm_r[i].pcoff == 5'd31}}, cm_r[i].pcoff, 1'b0}, t_ff[k], t_r[k], t_i[k], t_d[k], cyc);
      end
    end
  end
