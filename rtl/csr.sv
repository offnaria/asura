// ============================================================================
//  Control and status registers, trap entry/return, and the sequencer for
//  system instructions (which execute once they are the oldest instruction)
// ============================================================================
module csr import asura_pkg::*; (
  input  logic          clk, rst,
  // system instruction issued to the sequencer
  input  logic          sys_v,
  input  ruop_t         sys_u,
  output preg_t         sys_ps,
  input  xlen_t         sys_a,
  output logic          o_v,
  output xlen_t         o_r,
  output preg_t         o_pd,
  output logic          o_pd_v,
  output robid_t        o_id,
  input  logic          o_ack,
  output exc_t          o_x,
  output done_t         o_nofl,            // no pipeline flush needed after this access
  output pmp_t          pmp,
  output logic          sys_rdy,           // sequencer can take the next instruction
  input  robid_t        rob_head,
  input  logic          rob_head_v,
  input  kill_t         kill,
  output logic          npc_v,
  output logic [63:0]   npc,
  // side effects outside the CSR file
  input  logic          st_idle,
  output logic          dc_clean,
  input  logic          dc_clean_done,
  output logic          inv_ic, inv_tlb,
  // trap interface (at commit)
  input  logic          flush,
  input  logic          trap_v, trap_irq,
  input  logic [3:0]    trap_cause,
  input  logic [63:0]   trap_tval, trap_pc,
  output logic [63:0]   trap_vec,
  output logic          irq_v,
  // commit counters
  input  logic [3:0]    cm_n,
  input  logic [4:0]    cm_ff,
  input  logic          cm_fpd,
  // interrupts and time
  input  logic          mtip, msip, meip, seip,
  input  logic [63:0]   mtime,
  // machine state
  output logic [1:0]    priv, dpriv,
  output logic          vm_i, vm_d, sum, mxr, fs_off,
  output logic [2:0]    frm,
  output logic [43:0]   satp_ppn,
  output logic [63:0]   dbg_trap_cause      // for lock-step checking
);
  logic sie, mie_, spie, mpie, spp, mprv, sum_r, mxr_r, tvm, tw, tsr;
  logic [1:0]  mpp, fs;
  logic [63:0] medeleg, mideleg, mie, mtvec, mscratch, mepc, mcause, mtval;
  logic [63:0] stvec, sscratch, sepc, scause, stval, stimecmp, mcycle, minstret;
  logic [2:0]  mcen, scen;
  logic        satp_m, stce, ssip, stip, seip_s, stip_t;
  logic [43:0] ppn;
  logic [4:0]  ff;
  logic        skip_inc;

  assign fs_off = fs == 2'd0;
  assign dpriv  = mprv ? mpp : priv;
  assign vm_i   = satp_m && priv != 2'd3;
  assign vm_d   = satp_m && dpriv != 2'd3;
  assign sum = sum_r; assign mxr = mxr_r; assign satp_ppn = ppn;

  // ------------------------------------------------------------------ interrupts
  logic [11:0] mip, pend, pm, ps;
  logic [3:0]  irq_c;
  // physical memory protection registers
  logic [7:0]  pcfg [NPMP];
  logic [37:0] paddr [NPMP];
  always_comb begin
    mip = '0;
    mip[1] = ssip; mip[3] = msip; mip[5] = stce ? stip_t : stip; mip[7] = mtip; mip[9] = seip_s | seip; mip[11] = meip;
    pend = mip & mie[11:0];
    pm = (priv != 2'd3 || mie_) ? pend & ~mideleg[11:0] : '0;
    ps = (priv == 2'd0 || (priv == 2'd1 && sie)) ? pend & mideleg[11:0] : '0;
    irq_v = |{pm, ps};
    irq_c = 4'd0;
    if (ps[5]) irq_c = 4'd5;
    if (ps[1]) irq_c = 4'd1;
    if (ps[9]) irq_c = 4'd9;
    if (pm[5]) irq_c = 4'd5;
    if (pm[1]) irq_c = 4'd1;
    if (pm[9]) irq_c = 4'd9;
    if (pm[7]) irq_c = 4'd7;
    if (pm[3]) irq_c = 4'd3;
    if (pm[11]) irq_c = 4'd11;
  end

  logic [3:0] tc; logic to_s;
  always_comb begin
    tc = trap_irq ? irq_c : trap_cause == 4'd8 ? {2'b10, priv} : trap_cause;
    to_s = priv != 2'd3 && (trap_irq ? mideleg[tc] : medeleg[tc]);
    trap_vec = to_s ? {stvec[63:2], 2'b0} : {mtvec[63:2], 2'b0};
    if (trap_irq && (to_s ? stvec[0] : mtvec[0])) trap_vec = trap_vec + {58'b0, tc, 2'b0};
    dbg_trap_cause = {trap_irq, 59'b0, tc};
  end

  // ------------------------------------------------------------------ sequencer
  typedef enum logic [2:0] { IDLE, WAIT, CLEAN, EXEC, OUT } st_e;
  st_e         st;
  ruop_t       u;
  logic [11:0] ca;
  xlen_t       rv, src, wv, base;
  logic        rok, we, ill;
  assign ca     = u.d.imm[31:20];
  assign sys_ps = u.ps1;
  assign o_pd   = u.pd; assign o_pd_v = u.d.ird_v; assign o_id = u.id;
  assign o_v    = st == OUT;

  logic [63:0] mst;
  always_comb begin
    mst = '0;
    mst[1] = sie; mst[3] = mie_; mst[5] = spie; mst[7] = mpie; mst[8] = spp; mst[12:11] = mpp; mst[14:13] = fs;
    mst[17] = mprv; mst[18] = sum_r; mst[19] = mxr_r; mst[20] = tvm; mst[21] = tw; mst[22] = tsr;
    mst[33:32] = 2'd2; mst[35:34] = 2'd2; mst[63] = fs == 2'd3;
  end

  always_comb begin
    logic ce;
    rv = '0; rok = 1'b1; ce = 1'b0;
    unique casez (ca)
      12'h001: begin rv = {59'b0, ff}; rok = !fs_off; end
      12'h002: begin rv = {61'b0, frm}; rok = !fs_off; end
      12'h003: begin rv = {56'b0, frm, ff}; rok = !fs_off; end
      12'hC00, 12'hC01, 12'hC02: begin
        ce = (priv == 2'd3 || mcen[ca[1:0]]) && (priv != 2'd0 || scen[ca[1:0]]);
        rok = ce; rv = ca[1:0] == 2'd0 ? mcycle : ca[1:0] == 2'd1 ? mtime : minstret;
      end
      12'h100: begin rv = mst & 64'h8000_0003_000C_6122; end
      12'h104: rv = mie & mideleg;
      12'h105: rv = stvec;
      12'h106: rv = {61'b0, scen};
      12'h10A: rv = '0;
      12'h140: rv = sscratch;
      12'h141: rv = sepc;
      12'h142: rv = scause;
      12'h143: rv = stval;
      12'h144: rv = {52'b0, mip} & mideleg;
      12'h14D: begin rv = stimecmp; rok = priv == 2'd3 || (stce && mcen[1]); end
      12'h180: begin rv = {satp_m, 19'b0, ppn}; rok = !(priv == 2'd1 && tvm); end
      12'hF11, 12'hF12, 12'hF14, 12'hF15: rv = '0;
      12'hF13: rv = 64'd1;
      12'h300: rv = mst;
      12'h301: rv = {2'd2, 41'b0, 21'h14112F};
      12'h302: rv = medeleg;
      12'h303: rv = mideleg;
      12'h304: rv = mie;
      12'h305: rv = mtvec;
      12'h306: rv = {61'b0, mcen};
      12'h30A: rv = {stce, 63'b0};
      12'h320: rv = '0;
      12'h340: rv = mscratch;
      12'h341: rv = mepc;
      12'h342: rv = mcause;
      12'h343: rv = mtval;
      12'h344: rv = {52'b0, mip};
      12'hB00: rv = mcycle;
      12'hB02: rv = minstret;
      12'h7A0, 12'h7A1, 12'h7A2, 12'h7A3: rv = '0;
      12'h3A0, 12'h3A2: for (int i = 0; i < 8; i++) rv[i*8 +: 8] = pcfg[{ca[1], 3'(i)}];
      12'h3B?: rv = {26'b0, pcfg[ca[3:0]][4] ? paddr[ca[3:0]] | 38'h1FF : paddr[ca[3:0]] & ~38'h3FF};
      default: begin
        rok = (ca >= 12'h3A0 && ca <= 12'h3EF && !(ca < 12'h3B0 && ca[0])) ||
              (ca >= 12'hB03 && ca <= 12'hB1F) || (ca >= 12'h323 && ca <= 12'h33F) ||
              (ca >= 12'hC03 && ca <= 12'hC1F && priv == 2'd3);
      end
    endcase
    if (ca[9:8] > priv) rok = 1'b0;
    we = u.d.op == S_CSRRW || u.d.imm[4:0] != 5'd0;
    if (we && ca[11:10] == 2'b11) rok = 1'b0;
    src = u.d.use_imm ? {59'b0, u.d.imm[4:0]} : sys_a;
    base = ca == 12'h344 ? {54'b0, seip_s, 3'b0, stip, 3'b0, ssip, 1'b0} : rv;
    wv = u.d.op == S_CSRRW ? src : u.d.op == S_CSRRS ? base | src : base & ~src;
    // privilege checks of the non-CSR instructions
    ill = 1'b0;
    unique case (u.d.op)
      S_CSRRW, S_CSRRS, S_CSRRC: ill = !rok;
      S_MRET:   ill = priv != 2'd3;
      S_SRET:   ill = priv == 2'd0 || (priv == 2'd1 && tsr);
      S_WFI:    ill = priv == 2'd0 || (priv == 2'd1 && tw);
      S_SFENCE: ill = priv == 2'd0 || (priv == 2'd1 && tvm);
      default:  ill = 1'b0;
    endcase
  end

  logic is_csr, need_st;
  assign is_csr  = u.d.op == S_CSRRW || u.d.op == S_CSRRS || u.d.op == S_CSRRC;
  assign need_st = u.d.op == S_FENCE || u.d.op == S_FENCEI || u.d.op == S_SFENCE || (is_csr && ca == 12'h180);
  assign dc_clean = st == CLEAN;
  assign sys_rdy  = st == IDLE;
  logic at_head; assign at_head = rob_head_v && rob_head == u.id;
  // interrupt-enable toggles, scratch and trap-bookkeeping registers have no effect on instructions already in flight
  always_ff @(posedge clk) begin
    for (int i = 0; i < NPMP; i++) begin
      logic [37:0] t, k; logic [27:0] prev;
      t = paddr[i] | 38'h1FF; k = t ^ (t + 38'd1); prev = i == 0 ? '0 : paddr[(i == 0) ? 0 : i-1][37:10];
      pmp.e[i] <= '{l: pcfg[i][7], x: pcfg[i][2], w: pcfg[i][1], r: pcfg[i][0], tor: pcfg[i][4:3] == 2'd1, nap: pcfg[i][4:3] == 2'd3,
                    lo: pcfg[i][4:3] == 2'd1 ? prev : k[37:10], hi: paddr[i][37:10]};
    end
    pmp.anyl <= 1'b0;
    for (int i = 0; i < NPMP; i++) if (pcfg[i][7]) pmp.anyl <= 1'b1;
  end
  logic harmless;
  always_comb begin
    unique case (ca)
      12'h100, 12'h300: harmless = ((wv ^ rv) & ~64'h1AA & (ca == 12'h100 ? 64'h0000_0000_000C_6122 : 64'h0000_0000_007E_79AA)) == '0;
      12'h140, 12'h141, 12'h142, 12'h143, 12'h340, 12'h341, 12'h342, 12'h343, 12'h104, 12'h304: harmless = 1'b1;
      default: harmless = 1'b0;
    endcase
    if (!we) harmless = 1'b1;
  end

  always_ff @(posedge clk) begin
    o_x <= '0; inv_ic <= 1'b0; inv_tlb <= 1'b0; o_nofl <= '0;
    mcycle <= mcycle + 64'd1;
    if (cm_n != 4'd0) begin
      if (skip_inc) skip_inc <= 1'b0; else minstret <= minstret + {60'b0, cm_n};
    end
    ff <= ff | cm_ff;
    if (cm_fpd) fs <= 2'd3;
    stip_t <= mtime >= stimecmp;

    unique case (st)
      IDLE: if (sys_v) begin u <= sys_u; st <= WAIT; end
      WAIT: if (at_head) begin                       // older instructions have all retired: state and operands are final
        if (ill) begin
          o_x.v <= 1'b1; o_x.id <= u.id; o_x.cause <= 4'd2;
          o_x.tval <= {32'b0, is_csr ? ca : u.d.imm[11:0], u.d.rs1, is_csr ? u.d.rm : 3'b0, is_csr ? u.d.rd : 5'b0, 7'h73};
          st <= IDLE;
        end else if (u.d.op == S_WFI) begin
          if (|pend) st <= EXEC;
        end else if (!need_st || st_idle) st <= u.d.op == S_FENCEI ? CLEAN : EXEC;
      end
      CLEAN: if (dc_clean_done) begin inv_ic <= 1'b1; st <= EXEC; end
      EXEC: begin
        st <= OUT; o_r <= rv;
        if (is_csr && harmless) begin o_nofl.v <= 1'b1; o_nofl.id <= u.id; end
        if (u.d.op == S_SFENCE) inv_tlb <= 1'b1;
        if (u.d.op == S_MRET) begin
          npc_v <= 1'b1; npc <= mepc; mie_ <= mpie; mpie <= 1'b1; mpp <= 2'd0; priv <= mpp; if (mpp != 2'd3) mprv <= 1'b0;
        end
        if (u.d.op == S_SRET) begin
          npc_v <= 1'b1; npc <= sepc; sie <= spie; spie <= 1'b1; spp <= 1'b0; priv <= {1'b0, spp}; mprv <= 1'b0;
        end
        if (is_csr && we) unique casez (ca)
          12'h001: begin ff <= wv[4:0]; fs <= 2'd3; end
          12'h002: begin frm <= wv[2:0]; fs <= 2'd3; end
          12'h003: begin ff <= wv[4:0]; frm <= wv[7:5]; fs <= 2'd3; end
          12'h100: begin sie <= wv[1]; spie <= wv[5]; spp <= wv[8]; fs <= wv[14:13]; sum_r <= wv[18]; mxr_r <= wv[19]; end
          12'h104: mie <= (mie & ~mideleg) | (wv & mideleg);
          12'h105: stvec <= {wv[63:2], 1'b0, wv[0]};
          12'h106: scen <= wv[2:0];
          12'h140: sscratch <= wv;
          12'h141: sepc <= {wv[63:1], 1'b0};
          12'h142: scause <= wv;
          12'h143: stval <= wv;
          12'h144: if (mideleg[1]) ssip <= wv[1];
          12'h14D: stimecmp <= wv;
          12'h180: if (wv[62:60] == 3'd0) begin satp_m <= wv[63]; ppn <= wv[43:0]; inv_tlb <= 1'b1; end
          12'h300: begin
            sie <= wv[1]; mie_ <= wv[3]; spie <= wv[5]; mpie <= wv[7]; spp <= wv[8]; mpp <= wv[12:11] == 2'd2 ? 2'd0 : wv[12:11];
            fs <= wv[14:13]; mprv <= wv[17]; sum_r <= wv[18]; mxr_r <= wv[19]; tvm <= wv[20]; tw <= wv[21]; tsr <= wv[22];
          end
          12'h302: medeleg <= wv & 64'hB3FF;
          12'h303: mideleg <= wv & 64'h222;
          12'h304: mie <= wv & 64'hAAA;
          12'h305: mtvec <= {wv[63:2], 1'b0, wv[0]};
          12'h306: mcen <= wv[2:0];
          12'h30A: stce <= wv[63];
          12'h340: mscratch <= wv;
          12'h341: mepc <= {wv[63:1], 1'b0};
          12'h342: mcause <= wv;
          12'h343: mtval <= wv;
          12'h344: begin ssip <= wv[1]; stip <= wv[5]; seip_s <= wv[9]; end
          12'h3A0, 12'h3A2: begin
            inv_tlb <= 1'b1;
            for (int i = 0; i < 8; i++) if (!pcfg[{ca[1], 3'(i)}][7]) begin
              logic [7:0] b; b = wv[i*8 +: 8] & 8'h9F;
              if (!b[0]) b[1] = 1'b0;                          // write without read is reserved
              if (b[4:3] == 2'd2) b[3] = 1'b1;                 // four-byte regions are below the grain
              pcfg[{ca[1], 3'(i)}] <= b;
            end
          end
          12'h3B?: begin
            inv_tlb <= 1'b1;
            if (!pcfg[ca[3:0]][7] && !(ca[3:0] != 4'd15 && pcfg[ca[3:0] + 4'd1][7] && pcfg[ca[3:0] + 4'd1][4:3] == 2'd1)) paddr[ca[3:0]] <= wv[37:0];
          end
          12'hB00: mcycle <= wv;
          12'hB02: begin minstret <= wv; skip_inc <= 1'b1; end
          default: ;
        endcase
      end
      default: if (o_ack) st <= IDLE;
    endcase
    if (flush) begin npc_v <= 1'b0; st <= IDLE; end
    else if (st != IDLE && killed(kill, u.id)) st <= IDLE;

    if (trap_v) begin
      if (to_s) begin
        scause <= {trap_irq, 59'b0, tc}; sepc <= trap_pc; stval <= trap_tval;
        spie <= sie; sie <= 1'b0; spp <= priv[0]; priv <= 2'd1;
      end else begin
        mcause <= {trap_irq, 59'b0, tc}; mepc <= trap_pc; mtval <= trap_tval;
        mpie <= mie_; mie_ <= 1'b0; mpp <= priv; priv <= 2'd3;
      end
    end

    if (rst) begin
      st <= IDLE; priv <= 2'd3; npc_v <= 1'b0; skip_inc <= 1'b0;
      for (int i = 0; i < NPMP; i++) begin pcfg[i] <= '0; paddr[i] <= '0; end
      {sie, mie_, spie, mpie, spp, mprv, sum_r, mxr_r, tvm, tw, tsr} <= '0; mpp <= '0; fs <= '0;
      medeleg <= '0; mideleg <= '0; mie <= '0; mtvec <= '0; mscratch <= '0; mepc <= '0; mcause <= '0; mtval <= '0;
      stvec <= '0; sscratch <= '0; sepc <= '0; scause <= '0; stval <= '0; stimecmp <= '1; mcycle <= '0; minstret <= '0;
      mcen <= '0; scen <= '0; satp_m <= 1'b0; ppn <= '0; stce <= 1'b0; ssip <= 1'b0; stip <= 1'b0; seip_s <= 1'b0; ff <= '0; frm <= '0;
    end
  end
endmodule
