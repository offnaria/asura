// ============================================================================
//  Front end: next-PC selection, 64 KiB I-cache, ITLB, instruction alignment,
//  branch checking of the fetched bytes, fetch-target queue, instruction buffer
//
//  Each cycle fetches up to two windows ("lanes") of 32 bytes, each starting at any halfword (two banked
//  half-lines per lane), so the machine follows two taken branches per cycle.  Lane 1 follows lane 0.
//
//   F0  select next PCs, launch SRAM reads      F1  SRAM access, ITLB, uBTB (names the next two windows)
//   F2  way select, final branch prediction     F3  find instruction boundaries, fix up
//                                                   direct jumps, write the instruction buffer
// ============================================================================

// ---------------------------------------------------------------------------- one lane of F3
module predecode import asura_pkg::*; (
  input  logic [255:0] data,
  input  logic [3:0]   lim,                // last fetched halfword
  input  logic         lo_v,               // the window starts in the middle of an instruction ...
  input  logic [15:0]  lo_hw,              // ... whose first half is this
  input  logic [63:0]  pc, seq,
  input  hist_t        hist,
  input  nxp_t         np,                 // prediction
  input  logic [15:0]  known,              // positions the BTB knew about
  input  logic [39:0]  top,                // return-stack top
  input  logic         exc,
  output logic [31:0]  ins [FHW],
  output logic [15:0]  wd, val,            // 32-bit encoding / instruction ends here and is on the path
  output cft_e         ty  [FHW],
  output logic         cut_v,              // the window is left through a taken control transfer
  output logic [3:0]   cut,
  output cft_e         cut_ty,
  output logic [63:0]  npc,
  output hist_t        nhist,
  output logic         redir,              // the prediction was impossible or incomplete
  output logic [4:0]   n,
  output logic         hi_v,               // an instruction continues in the next window
  output logic [15:0]  hi_hw
);
  logic [15:0] hw [FHW];
  logic [15:0] en, back;                   // instruction ends here / conditional branch jumping backwards
  logic        pend;
  logic [63:0] cut_pc, cut_tgt;
  always_comb begin
    logic link_rd, link_rs; logic [31:0] x; logic direct; logic [31:0] cx; logic [20:0] off;
    for (int i = 0; i < FHW; i++) hw[i] = data[i*16 +: 16];
    pend = lo_v; en = '0; wd = '0; back = '0; link_rd = 1'b0; link_rs = 1'b0; x = '0;
    for (int i = 0; i < FHW; i++) begin
      ins[i] = '0; ty[i] = CF_NONE;
      if (4'(i) <= lim) begin
        if (pend) begin en[i] = 1'b1; wd[i] = 1'b1; pend = 1'b0; ins[i] = {hw[i], i == 0 ? lo_hw : hw[(i == 0) ? 0 : i-1]}; end
        else if (hw[i][1:0] == 2'b11) pend = 1'b1;
        else begin en[i] = 1'b1; ins[i] = {16'b0, hw[i]}; end
      end
      x = ins[i];
      if (en[i]) begin
        if (wd[i]) begin
          link_rd = x[11:7] == 5'd1 || x[11:7] == 5'd5; link_rs = x[19:15] == 5'd1 || x[19:15] == 5'd5;
          if (x[6:0] == 7'h6F) ty[i] = link_rd ? CF_CALL : CF_JAL;
          else if (x[6:0] == 7'h67 && x[14:12] == 3'd0) ty[i] = link_rd ? CF_ICALL : link_rs ? CF_RET : CF_IJ;
          else if (x[6:0] == 7'h63 && x[14:13] != 2'b01) begin ty[i] = CF_COND; back[i] = x[31]; end
        end else begin
          link_rs = x[11:7] == 5'd1 || x[11:7] == 5'd5;
          if (x[1:0] == 2'b01) begin
            if (x[15:13] == 3'b101) ty[i] = CF_JAL;
            else if (x[15:14] == 2'b11) begin ty[i] = CF_COND; back[i] = x[12]; end
          end else if (x[1:0] == 2'b10 && x[15:13] == 3'b100 && x[6:2] == 5'd0 && x[11:7] != 5'd0)
            ty[i] = x[12] ? CF_ICALL : link_rs ? CF_RET : CF_IJ;
        end
      end
    end
    // the first control transfer that is (or must be) taken ends the window
    cut_v = 1'b0; cut = 4'd15; cut_ty = CF_NONE;
    for (int i = FHW-1; i >= 0; i--)
      if (en[i] && (ty[i] == CF_JAL || ty[i] == CF_CALL || (np.tk && np.eo == 4'(i) && ty[i] != CF_NONE) ||
                    (!known[i] && (ty[i] == CF_RET || (ty[i] == CF_COND && back[i]))))) begin
        cut_v = 1'b1; cut = 4'(i); cut_ty = ty[i];
      end
    // its target
    cx = ins[cut]; cut_pc = pc + {59'b0, cut, 1'b0} - (wd[cut] ? 64'd2 : 64'd0);
    off = '0;
    if (cut_ty == CF_COND) off = wd[cut] ? {{9{cx[31]}}, cx[7], cx[30:25], cx[11:8], 1'b0}
                                         : {{13{cx[12]}}, cx[6:5], cx[2], cx[11:10], cx[4:3], 1'b0};
    else                   off = wd[cut] ? {cx[31], cx[19:12], cx[20], cx[30:21], 1'b0}
                                         : {{10{cx[12]}}, cx[8], cx[10:9], cx[6], cx[7], cx[2], cx[11], cx[5:3], 1'b0};
    direct = cut_ty == CF_COND || cut_ty == CF_JAL || cut_ty == CF_CALL;
    if (direct) cut_tgt = cut_pc + {{43{off[20]}}, off};
    else if (np.tk && np.eo == cut) cut_tgt = np.npc;
    else cut_tgt = {{24{top[39]}}, top};
    npc   = cut_v ? cut_tgt : seq;
    nhist = cut_v ? hist_push(hist, pc + {59'b0, cut, 1'b0}, cut_tgt) : hist;
    redir = !exc && (cut_v != np.tk || (cut_v && (cut != np.eo || cut_tgt != np.npc || cut_ty != np.ty)));
    val = '0; n = '0;
    for (int i = 0; i < FHW; i++) begin val[i] = en[i] && (!cut_v || 4'(i) <= cut); n = n + 5'(val[i]); end
    hi_v = pend && !cut_v && !exc; hi_hw = hw[lim];
  end
endmodule

module frontend import asura_pkg::*; (
  input  logic         clk, rst,
  input  redirect_t    rd,
  input  logic [1:0]   priv,
  input  logic         vm,                 // Sv39 active for instruction fetch
  input  pmp_t         pmp,
  input  logic         inv_ic,             // FENCE.I
  input  logic         inv_tlb,            // SFENCE.VMA / satp write
  // decode side
  output logic [DW-1:0] ib_v,
  output ibe_t         ib_d [DW],
  input  logic         ib_rdy,
  // fetch-target queue read ports
  input  ftqid_t       fq_ra [NBR+1],
  output logic [63:0]  fq_pc [NBR+1],
  output logic [63:0]  fq_npc [NBR+1],
  // commit: youngest committed block, branches to learn from
  input  logic         cm_v,
  input  ftqid_t       cm_ftq,
  input  logic [CW-1:0] cb_v,
  input  ftqid_t       cb_ftq [CW],
  input  logic [3:0]   cb_eo [CW],
  input  cft_e         cb_ty [CW],
  // ITLB refill
  output logic         it_req_v,
  output logic [26:0]  it_req_vpn,
  input  logic         it_req_rdy,
  input  logic         it_fill_v,
  input  tlbe_t        it_fill,
  // I-cache refill
  output logic         ic_req_v,
  output logic [PLEN-1:6] ic_req_la,
  output logic         ic_req_id,
  input  logic         ic_req_rdy,
  input  logic         ic_rsp_v,
  input  logic         ic_rsp_id,
  input  logic [511:0] ic_rsp_data
);
  // ------------------------------------------------------------------ shared state
  localparam int NIT = 32;                 // ITLB entries
  localparam int ICS = 8;                  // log2 sets
  localparam int ICW = 4;
  localparam int NRAS = 32;

  logic [NLN-1:0] f0_v2, f1_v, f2_v, f3_v; // lane 1 is only ever valid together with lane 0
  logic [63:0]  f1_pc [NLN], f2_pc [NLN], f3_pc [NLN];
  hist_t        f1_hist [NLN], f2_hist [NLN], f3_hist [NLN];
  nxp_t         f1_np [NLN], f2_np [NLN], f3_np [NLN];          // how each window is believed to end
  logic         halt, wait_ic, wait_tlb;

  // ------------------------------------------------------------------ FTQ
  typedef struct packed { logic tk; logic mis; logic [3:0] eo; cft_e ty; } fqi_t;
  logic [63:0]  fq_pc_m   [NFTQ];
  logic [63:0]  fq_npc_m  [NFTQ];
  hist_t        fq_hist_m [NFTQ];
  logic [4:0]   fq_tos_m  [NFTQ];
  logic [39:0]  fq_top_m  [NFTQ];
  fqi_t         fq_inf_m  [NFTQ];
  logic [FQW:0] fq_tail, fq_cm, fq_head;
  for (genvar i = 0; i <= NBR; i++) begin : g_fqr
    assign fq_pc[i]  = fq_pc_m[fq_ra[i]];
    assign fq_npc[i] = fq_npc_m[fq_ra[i]];
  end

  // redirect recovery values
  logic [63:0] rd_bpc, rd_link;
  hist_t       rd_hist;
  assign rd_bpc  = fq_pc_m[rd.ftq] + {59'b0, rd.eoff, 1'b0};
  assign rd_link = rd_bpc + 64'd2;
  assign rd_hist = rd.br && rd.taken ? hist_push(fq_hist_m[rd.ftq], rd_bpc, rd.pc) : fq_hist_m[rd.ftq];

  // next windows to launch: lane 0, optionally lane 1, and how lane 0 is believed to end
  typedef struct packed { logic v1; logic [NLN-1:0][63:0] pc; hist_t [NLN-1:0] h; nxp_t np0; } nx_t;
  nx_t         nx, f0_r, f1_nx;
  function automatic nx_t single(input logic [63:0] pc, input hist_t h);
    nx_t r; r = '0; r.pc[0] = pc; r.h[0] = h; return r;
  endfunction
  function automatic logic [63:0] seq_of(input logic [63:0] pc);     // window after pc if no branch is taken and all of it is there
    return pc[4:1] != 4'd0 && pc[11:5] != 7'h7F ? pc + 64'd32 : {pc[63:5] + 59'd1, 5'b0};
  endfunction
  function automatic logic [63:0] sx39(input logic [38:0] t); return {{24{t[38]}}, t, 1'b0}; endfunction

  // ------------------------------------------------------------------ BPU
  logic        launch, f1_fire, f2_fire, f3_fire, f2_replay, f2_redir, f3_redir;
  logic [NLN-1:0] f2_gov, f3_go;                                  // lanes that really move on
  logic [63:0] f0_pcs [NLN]; hist_t f0_hs [NLN];
  logic        k_l, k_hit, k_p2v; ubp_t k_p1, k_p2;
  logic        bp_tk [NLN]; logic [3:0] bp_end [NLN]; logic [38:0] bp_tgt [NLN]; cft_e bp_ty [NLN]; logic [15:0] bp_known [NLN], bp_sure [NLN];
  logic [3:0]  f2_lim [NLN];
  logic [NLN-1:0] f2_trunc, f2_exc;
  ubp_t        f2_tp [NLN];
  logic        u_v; logic [63:0] u_pc; hist_t u_hist; logic [3:0] u_end; cft_e u_ty; logic u_tk, u_mis; logic [63:0] u_tgt;
  always_comb for (int l = 0; l < NLN; l++) begin f0_pcs[l] = nx.pc[l]; f0_hs[l] = nx.h[l]; end
  assign k_l = f1_v[NLN-1];                                       // the youngest window in F1

  bpu u_bpu (.clk, .rst, .f0_go(launch), .f0_pc(f0_pcs), .f0_hist(f0_hs), .f1_go(f1_fire), .f1_pc,
             .k_pc(f1_pc[k_l]), .k_hist(f1_hist[k_l]), .k_hit, .k_p1, .k_p2, .k_p2v,
             .f2_lim, .f2_tk(bp_tk), .f2_end(bp_end), .f2_tgt(bp_tgt), .f2_ty(bp_ty), .f2_known(bp_known), .f2_sure(bp_sure),
             .t_v(f2_gov), .t_ok(~f2_exc & ~f2_trunc), .t_cut(rd.v || f3_redir), .t_pc(f2_pc), .t_hist(f2_hist), .t_p(f2_tp),
             .u_v, .u_pc, .u_hist, .u_end, .u_ty, .u_tk, .u_mis, .u_tgt);

  // ------------------------------------------------------------------ return-address stack
  // The stack proper is updated when windows leave F2; younger stages look at its top entries with the pending
  // pushes and pops applied.
  logic [39:0] ras [NRAS];
  logic [4:0]  tos;
  typedef logic [5:0][39:0] rtop_t;
  function automatic logic is_call(input logic tk, input cft_e t); return tk && (t == CF_CALL || t == CF_ICALL); endfunction
  function automatic logic is_ret(input logic tk, input cft_e t);  return tk && t == CF_RET; endfunction
  function automatic rtop_t rstep(input rtop_t r, input logic call, input logic ret, input logic [63:0] link);
    return call ? {r[4:0], link[39:0]} : ret ? {40'b0, r[5:1]} : r;
  endfunction
  rtop_t       rv0, f2_rv [NLN+1];                                // view of each lane in F2, [NLN]: after F2
  logic [4:0]  f2_tos [NLN+1];
  logic [63:0] f2_lnk [NLN];
  always_comb for (int i = 0; i < 6; i++) rv0[i] = ras[tos - 5'(i)];
  assign f2_rv[0] = rv0; assign f2_tos[0] = tos;
  for (genvar l = 0; l < NLN; l++) begin : g_rv
    assign f2_lnk[l]   = f2_pc[l] + {59'b0, bp_end[l], 1'b0} + 64'd2;
    assign f2_rv[l+1]  = f2_v[l] ? rstep(f2_rv[l], is_call(bp_tk[l], bp_ty[l]), is_ret(bp_tk[l], bp_ty[l]), f2_lnk[l]) : f2_rv[l];
    assign f2_tos[l+1] = !f2_v[l] ? f2_tos[l] : is_call(bp_tk[l], bp_ty[l]) ? f2_tos[l] + 5'd1 : is_ret(bp_tk[l], bp_ty[l]) ? f2_tos[l] - 5'd1 : f2_tos[l];
  end

  // ------------------------------------------------------------------ F1: what comes after the youngest window
  nxp_t        f1_n1;
  always_comb begin
    rtop_t r; nxp_t a, b; logic [63:0] pc; hist_t h;
    r = f2_rv[NLN]; pc = f1_pc[k_l]; h = f1_hist[k_l];
    if (k_l) r = rstep(r, is_call(f1_np[0].tk, f1_np[0].ty), is_ret(f1_np[0].tk, f1_np[0].ty), f1_pc[0] + {59'b0, f1_np[0].eo, 1'b0} + 64'd2);
    // end of this window
    a = '{tk: k_hit && k_p1.tk, eo: k_p1.eo, ty: k_p1.ty, npc: '0};
    a.npc = !a.tk ? seq_of(pc) : a.ty == CF_RET ? {{24{r[0][39]}}, r[0]} : sx39(k_p1.tgt);
    f1_nx = '0;
    f1_nx.pc[0] = a.npc; f1_nx.h[0] = a.tk ? hist_push(h, pc + {59'b0, a.eo, 1'b0}, a.npc) : h;
    r = rstep(r, is_call(a.tk, a.ty), is_ret(a.tk, a.ty), pc + {59'b0, a.eo, 1'b0} + 64'd2);
    // end of the next one
    b = '{tk: k_hit && k_p2.tk, eo: k_p2.eo, ty: k_p2.ty, npc: '0};
    b.npc = !b.tk ? seq_of(a.npc) : b.ty == CF_RET ? {{24{r[0][39]}}, r[0]} : sx39(k_p2.tgt);
    f1_nx.np0 = b;
    f1_nx.v1 = NLN > 1 && (!k_hit || k_p2v);
    f1_nx.pc[NLN-1] = NLN > 1 ? b.npc : a.npc;
    f1_nx.h[NLN-1]  = NLN > 1 && b.tk ? hist_push(f1_nx.h[0], a.npc + {59'b0, b.eo, 1'b0}, b.npc) : f1_nx.h[0];
    f1_n1 = a;
  end

  // ------------------------------------------------------------------ F1: I-cache arrays, ITLB
  logic [255:0]         ic_data [2][1 << (ICS + 2)];            // [half-line bank][{set, way}]
  logic [PLEN-13:0]     ic_tag  [1 << ICS][ICW];
  logic [ICW-1:0]       ic_vld  [1 << ICS];
  logic [1:0]           ic_rr   [1 << ICS];
  logic [255:0]         d1 [NLN][2][ICW], d2 [NLN][2][ICW];
  logic [PLEN-13:0]     t1 [NLN][2][ICW], t2 [NLN][2][ICW];
  logic [ICW-1:0]       v1 [NLN][2], v2 [NLN][2];

  tlbe_t                itlb [NIT];
  logic [4:0]           itlb_rr;
  logic [NLN-1:0]       f1_pf, f1_af, f1_miss; logic [PLEN-1:12] f1_ppn [NLN];
  always_comb for (int l = 0; l < NLN; l++) begin
    logic tl_hit; tlbe_t tl_e; logic [27:0] tl_ppn; logic [63:0] pc;
    tl_hit = 1'b0; tl_e = '0; pc = f1_pc[l];
    if (vm) for (int i = 0; i < NIT; i++)
      if (itlb[i].v && itlb[i].vpn[26:18] == pc[38:30] && (itlb[i].lvl == 2'd2 || itlb[i].vpn[17:9] == pc[29:21])
          && (itlb[i].lvl != 2'd0 || itlb[i].vpn[8:0] == pc[20:12])) begin tl_hit = 1'b1; tl_e = itlb[i]; end
    tl_ppn = tl_e.ppn;
    if (tl_e.lvl != 2'd0) tl_ppn[8:0]  = pc[20:12];
    if (tl_e.lvl == 2'd2) tl_ppn[17:9] = pc[29:21];
    f1_pf[l] = 1'b0; f1_af[l] = 1'b0; f1_miss[l] = 1'b0;
    f1_ppn[l] = pc[PLEN-1:12];
    if (vm) begin
      f1_ppn[l] = tl_ppn;
      if (pc[63:39] != {25{pc[38]}}) f1_pf[l] = 1'b1;
      else if (!tl_hit) f1_miss[l] = 1'b1;
      else if (tl_e.af) f1_af[l] = 1'b1;
      else if (tl_e.pf || !tl_e.x || (priv == 2'd0 && !tl_e.u) || (priv == 2'd1 && tl_e.u)) f1_pf[l] = 1'b1;
      else if (!pa_is_ram({f1_ppn[l], 12'b0})) f1_af[l] = 1'b1;
    end else if (pc[63:PLEN] != '0 || !pa_is_ram({f1_ppn[l], 12'b0})) f1_af[l] = 1'b1;
    if (!f1_pf[l] && !f1_miss[l] && !pmp_ok(pmp, f1_ppn[l], priv, 1'b0, 1'b0, 1'b1)) f1_af[l] = 1'b1;
  end
  always_ff @(posedge clk) begin
    if (rst || inv_tlb) begin for (int i = 0; i < NIT; i++) itlb[i].v <= 1'b0; itlb_rr <= '0; end
    else begin
      if (rd.v) for (int i = 0; i < NIT; i++) if (itlb[i].pf || itlb[i].af) itlb[i].v <= 1'b0;     // never keep failed walks
      if (it_fill_v) begin itlb[itlb_rr] <= it_fill; itlb_rr <= itlb_rr + 5'd1; end
    end
  end

  // ------------------------------------------------------------------ F2: hit detection, final prediction
  logic [PLEN-1:12] f2_ppn [NLN];
  logic [NLN-1:0]   f2_pf, f2_af, f2_tmiss, f2_ok, f2_ovr;
  logic [ICW-1:0]   f2_way [NLN][2];
  logic [255:0]     f2_data [NLN];
  logic [63:0]      f2_seq [NLN];
  nxp_t             p2 [NLN];
  hist_t            p2_h [NLN];
  always_comb for (int l = 0; l < NLN; l++) begin
    logic [511:0] two; logic [255:0] bd [2]; logic need, bok;
    for (int k = 0; k < 2; k++) begin
      bd[k] = '0;
      for (int w = 0; w < ICW; w++) begin f2_way[l][k][w] = v2[l][k][w] && t2[l][k][w] == f2_ppn[l]; if (f2_way[l][k][w]) bd[k] = d2[l][k][w]; end
    end
    // window: from the start offset to the end of its block, continued in the next block unless that leaves the page or misses
    need        = f2_pc[l][4:1] != 4'd0 && f2_pc[l][11:5] != 7'h7F;
    bok         = |f2_way[l][!f2_pc[l][5]];
    two         = f2_pc[l][5] ? {bd[0], bd[1]} : {bd[1], bd[0]};
    f2_data[l]  = 256'(two >> {f2_pc[l][4:1], 4'b0});
    f2_lim[l]   = need && bok ? 4'd15 : 4'd15 - f2_pc[l][4:1];
    f2_trunc[l] = need && !bok;
    f2_seq[l]   = need && bok ? f2_pc[l] + 64'd32 : {f2_pc[l][63:5] + 59'd1, 5'b0};
    f2_exc[l]   = f2_pf[l] || f2_af[l];
    f2_ok[l]    = f2_exc[l] || (!f2_tmiss[l] && |f2_way[l][f2_pc[l][5]]);
  end
  always_comb for (int l = 0; l < NLN; l++) begin
    p2[l]  = '{tk: bp_tk[l], eo: bp_end[l], ty: bp_ty[l], npc: '0};
    p2[l].npc = !bp_tk[l] ? f2_seq[l] : bp_ty[l] == CF_RET ? {{24{f2_rv[l][0][39]}}, f2_rv[l][0]} : sx39(bp_tgt[l]);
    p2_h[l] = bp_tk[l] ? hist_push(f2_hist[l], f2_pc[l] + {59'b0, bp_end[l], 1'b0}, p2[l].npc) : f2_hist[l];
    f2_ovr[l] = f2_exc[l] || p2[l].tk != f2_np[l].tk || (p2[l].tk && p2[l].eo != f2_np[l].eo) || p2[l].npc != f2_np[l].npc;
    f2_tp[l] = bp_tk[l] ? '{tk: 1'b1, eo: bp_end[l], ty: bp_ty[l], tgt: bp_ty[l] == CF_RET ? 39'd0 : bp_tgt[l]} : '0;
  end

  // ------------------------------------------------------------------ F3: alignment and checking
  logic [255:0] f3_data [NLN]; logic [3:0] f3_lim [NLN]; logic [63:0] f3_seq [NLN]; logic [15:0] f3_known [NLN], f3_sure [NLN];
  logic [NLN-1:0] f3_pf, f3_af, f3_exc;
  logic [4:0]   f3_tos [NLN]; logic [39:0] f3_top [NLN];
  logic         lo_v; logic [15:0] lo_hw;
  assign f3_exc = f3_pf | f3_af;

  logic [31:0]  ins [NLN][FHW]; logic [15:0] wd [NLN], val [NLN]; cft_e ty [NLN][FHW];
  logic [NLN-1:0] cut_v, pd_redir; logic [3:0] cut [NLN]; cft_e cut_ty [NLN]; logic [63:0] f3_npc [NLN]; hist_t f3_nh [NLN];
  logic [4:0]   ncnt [NLN]; logic hi_v [NLN+1]; logic [15:0] hi_hw [NLN+1];
  assign hi_v[0] = lo_v; assign hi_hw[0] = lo_hw;
  for (genvar l = 0; l < NLN; l++) begin : g_pd
    predecode u_pd (.data(f3_data[l]), .lim(f3_lim[l]), .lo_v(hi_v[l]), .lo_hw(hi_hw[l]), .pc(f3_pc[l]), .seq(f3_seq[l]), .hist(f3_hist[l]), .np(f3_np[l]),
      .known(f3_known[l]), .top(f3_top[l]), .exc(f3_exc[l]), .ins(ins[l]), .wd(wd[l]), .val(val[l]), .ty(ty[l]), .cut_v(cut_v[l]), .cut(cut[l]), .cut_ty(cut_ty[l]),
      .npc(f3_npc[l]), .nhist(f3_nh[l]), .redir(pd_redir[l]), .n(ncnt[l]), .hi_v(hi_v[l+1]), .hi_hw(hi_hw[l+1]));
  end

  // ------------------------------------------------------------------ instruction buffer
  localparam int IBW = $clog2(NIB);
  ibe_t           ib [NIB];
  logic [IBW:0]   ib_cnt;
  logic [IBW-1:0] ib_hd;
  logic [IBW:0]   ib_pop, ib_push, ib_new;
  logic [1:0]     al_n;                                           // FTQ entries needed
  logic [NLN-1:0] fq_alloc;
  logic [FQW-1:0] fq_ix [NLN];
  function automatic logic [IBW-1:0] ibadd(input logic [IBW-1:0] a, input logic [IBW:0] b);
    logic [IBW+1:0] r; r = {2'b0, a} + {1'b0, b};
    return IBW'(r >= (IBW+2)'(NIB) ? r - (IBW+2)'(NIB) : r);
  endfunction
  for (genvar i = 0; i < DW; i++) begin : g_ibr
    assign ib_v[i] = ib_cnt > (IBW+1)'(i);
    assign ib_d[i] = ib[ibadd(ib_hd, (IBW+1)'(i))];
  end
  always_comb begin
    logic go; logic [FQW-1:0] q;
    ib_new = '0; go = 1'b1;
    // the whole group moves or nothing does; a lane behind a fix-up or a fetch fault is dropped
    for (int l = 0; l < NLN; l++) begin
      f3_go[l] = f3_v[l] && go;
      if (f3_go[l]) ib_new = ib_new + (f3_exc[l] ? (IBW+1)'(1) : (IBW+1)'(ncnt[l]));
      go = go && !f3_exc[l] && !pd_redir[l];
    end
    f3_fire = f3_v[0] && !rd.v && ib_cnt + ib_new <= (IBW+1)'(NIB) && (fq_tail - fq_head) <= (FQW+1)'(NFTQ - NLN);
    q = fq_tail[FQW-1:0]; al_n = '0;
    for (int l = 0; l < NLN; l++) begin
      f3_go[l] = f3_go[l] && f3_fire;
      fq_ix[l] = q;
      fq_alloc[l] = f3_go[l] && (f3_exc[l] || ncnt[l] != 5'd0);
      q = q + FQW'(fq_alloc[l]); al_n = al_n + 2'(fq_alloc[l]);
    end
    ib_push = f3_fire ? ib_new : '0;
    ib_pop  = !ib_rdy ? '0 : ib_cnt > (IBW+1)'(DW) ? (IBW+1)'(DW) : ib_cnt;
  end
  // F3 fix-up: the first lane whose prediction could not be right
  logic f3_rl;                                                    // lane that redirects
  assign f3_rl    = !pd_redir[0];
  assign f3_redir = f3_fire && (pd_redir[0] || (NLN > 1 && f3_go[NLN-1] && pd_redir[NLN-1]));

  always_ff @(posedge clk) begin
    logic [IBW-1:0] wp;
    wp = ibadd(ib_hd, ib_cnt);
    for (int l = 0; l < NLN; l++) if (f3_go[l]) begin
      if (f3_exc[l]) begin
        ib[wp] <= '{ins: 32'h0, wide: 1'b1, pcoff: hi_v[l] ? 5'd31 : 5'd0, ftq: fq_ix[l], ptk: 1'b0, known: 1'b0, sure: 1'b0,
                    cft: CF_NONE, exc: f3_pf[l] ? 2'd1 : 2'd2, exc_hi: hi_v[l], pch: '0, pcm: '0};
        wp = ibadd(wp, (IBW+1)'(1));
      end else for (int i = 0; i < FHW; i++) if (val[l][i]) begin
        ib[wp] <= '{ins: ins[l][i], wide: wd[l][i], pcoff: 5'(i) - 5'(wd[l][i]), ftq: fq_ix[l], ptk: cut_v[l] && cut[l] == 4'(i),
                    known: f3_known[l][i], sure: f3_sure[l][i] && !(pd_redir[l] && cut[l] == 4'(i)), cft: ty[l][i], exc: 2'd0, exc_hi: 1'b0,
                    pch: (f3_pc[l][10:1] + 10'(i)) ^ f3_pc[l][20:11],
                    pcm: MRW'((f3_pc[l][MRW:1] + MRW'(i)) ^ f3_pc[l][20:11] ^ {f3_hist[l][MRH-1:0], 2'b0})};
        wp = ibadd(wp, (IBW+1)'(1));
      end
    end
    if (rst || rd.v) begin ib_cnt <= '0; ib_hd <= '0; end
    else begin ib_cnt <= ib_cnt + ib_push - ib_pop; ib_hd <= ibadd(ib_hd, ib_pop); end
  end

  // ------------------------------------------------------------------ pipeline control
  logic kill_f1, f1_free, f3_rdy, f2_rl;                          // f2_rl: lane that replays or overrides
  always_comb begin
    f3_rdy    = f3_v == '0 || f3_fire;
    f2_gov = '0; f2_replay = 1'b0; f2_redir = 1'b0; f2_rl = 1'b0;
    if (f2_v[0] && !f3_redir && !rd.v) begin
      if (!f2_ok[0]) f2_replay = 1'b1;
      else if (f3_rdy) begin
        f2_gov[0] = 1'b1;
        if (f2_ovr[0]) f2_redir = 1'b1;
        else if (NLN > 1 && f2_v[NLN-1]) begin
          f2_rl = 1'b1;
          if (!f2_ok[NLN-1]) f2_replay = 1'b1;
          else begin f2_gov[NLN-1] = 1'b1; f2_redir = f2_ovr[NLN-1]; end
        end
      end
    end
    f2_fire   = f2_gov[0];
    kill_f1   = rd.v || f3_redir || f2_replay || f2_redir;
    f1_fire   = f1_v[0] && !kill_f1 && (f2_v == '0 || f2_fire);
    f1_free   = f1_v == '0 || f1_fire || kill_f1;
    if (rd.v)           nx = single(rd.pc, rd_hist);
    else if (f3_redir)  nx = single(f3_npc[f3_rl], f3_nh[f3_rl]);
    else if (f2_replay) nx = single(f2_pc[f2_rl], f2_hist[f2_rl]);
    else if (f2_redir)  nx = single(p2[f2_rl].npc, p2_h[f2_rl]);
    else if (f1_v[0])   nx = f1_nx;
    else                nx = f0_r;
    launch = !rst && f1_free && (rd.v || f3_redir || (!f2_replay && !halt && !wait_ic && !wait_tlb));
    f0_v2  = NLN'({nx.v1, 1'b1});
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      f1_v <= '0; f2_v <= '0; f3_v <= '0; halt <= 1'b0; lo_v <= 1'b0;
      f0_r <= '0; f0_r.pc[0] <= {24'b0, RAM_BASE};
    end else begin
      if (launch) f1_v <= f0_v2; else if (f1_free) f1_v <= '0;
      if (!launch && f1_free) f0_r <= nx;
      if (f1_fire) f2_v <= f1_v; else if (f2_fire || f2_replay || f3_redir || rd.v) f2_v <= '0;
      if (f2_fire) f3_v <= f2_gov; else if (f3_fire || rd.v) f3_v <= '0;
      if (rd.v) begin halt <= 1'b0; lo_v <= 1'b0; end
      else for (int l = 0; l < NLN; l++) if (f3_go[l]) begin lo_v <= hi_v[l+1]; if (f3_exc[l]) halt <= 1'b1; end
    end
    if (launch) begin
      f1_np[0] <= nx.np0;
      for (int l = 0; l < NLN; l++) begin
        f1_pc[l] <= nx.pc[l]; f1_hist[l] <= nx.h[l];
        for (int k = 0; k < 2; k++) begin
          logic [ICS-1:0] st;                  // bank 0 holds the second block when the window starts in the upper half-line
          st = nx.pc[l][6 +: ICS] + ICS'(k == 0 && nx.pc[l][5]);
          for (int w = 0; w < ICW; w++) begin d1[l][k][w] <= ic_data[k][{st, 2'(w)}]; t1[l][k][w] <= ic_tag[st][w]; end
          v1[l][k] <= ic_vld[st];
        end
      end
    end
    if (f1_fire) begin
      f2_pc <= f1_pc; f2_hist <= f1_hist; d2 <= d1; t2 <= t1; v2 <= v1;
      f2_ppn <= f1_ppn; f2_pf <= f1_pf; f2_af <= f1_af; f2_tmiss <= f1_miss;
      f2_np[0] <= f1_np[0]; f2_np[k_l] <= f1_n1;
    end
    if (f2_fire) begin
      f3_pc <= f2_pc; f3_hist <= f2_hist; f3_data <= f2_data; f3_lim <= f2_lim; f3_seq <= f2_seq; f3_np <= p2; f3_known <= bp_known; f3_sure <= bp_sure;
      f3_pf <= f2_pf; f3_af <= f2_af;
      for (int l = 0; l < NLN; l++) begin f3_tos[l] <= f2_tos[l]; f3_top[l] <= f2_rv[l][0]; end
    end
    for (int l = 0; l < NLN; l++) if (f3_go[l]) lo_hw <= hi_hw[l+1];
  end

  // return-address stack update: back-end redirect > F3 fix-up > F2 prediction
  logic [39:0] rd_top; logic [4:0] rd_tos; logic f3_push, f3_popr, rd_push, rd_pop;
  assign rd_top  = fq_top_m[rd.ftq];
  assign rd_tos  = fq_tos_m[rd.ftq];
  assign rd_push = rd.br && is_call(rd.taken, rd.cft);
  assign rd_pop  = rd.br && is_ret(rd.taken, rd.cft);
  assign f3_push = is_call(cut_v[f3_rl], cut_ty[f3_rl]);
  assign f3_popr = is_ret(cut_v[f3_rl], cut_ty[f3_rl]);
  always_ff @(posedge clk) begin
    logic [63:0] f3_ret;
    f3_ret = f3_pc[f3_rl] + {59'b0, cut[f3_rl], 1'b0} + 64'd2;
    if (rst) tos <= '0;
    else if (rd.v) begin
      ras[rd_tos] <= rd_top;
      tos <= rd_push ? rd_tos + 5'd1 : rd_pop ? rd_tos - 5'd1 : rd_tos;
      if (rd_push) ras[rd_tos + 5'd1] <= rd_link[39:0];
    end else if (f3_redir) begin
      ras[f3_tos[f3_rl]] <= f3_top[f3_rl];
      tos <= f3_push ? f3_tos[f3_rl] + 5'd1 : f3_popr ? f3_tos[f3_rl] - 5'd1 : f3_tos[f3_rl];
      if (f3_push) ras[f3_tos[f3_rl] + 5'd1] <= f3_ret[39:0];
    end else for (int l = 0; l < NLN; l++) if (f2_gov[l] && !f2_exc[l]) begin
      if (is_call(bp_tk[l], bp_ty[l])) ras[f2_tos[l] + 5'd1] <= f2_lnk[l][39:0];
      tos <= f2_tos[l+1];
    end
  end

  // ------------------------------------------------------------------ FTQ management and predictor training
  localparam int NUQ = 32;
  typedef struct packed { logic [FQW:0] ftq; logic [3:0] eo; cft_e ty; } uq_t;
  uq_t          uq [NUQ];
  logic [5:0]   uq_cnt; logic [4:0] uq_hd;
  uq_t          uq_o;
  logic [FQW:0] rd_ptr;
  assign uq_o     = uq[uq_hd];
  assign fq_head  = uq_cnt != 6'd0 ? uq_o.ftq : fq_cm;
  assign rd_ptr   = fq_cm + {1'b0, FQW'(rd.ftq - fq_cm[FQW-1:0])};
  assign u_v      = uq_cnt != 6'd0;
  logic [63:0] u_bea;                      // address of the branch's last halfword
  assign u_bea    = fq_pc_m[uq_o.ftq[FQW-1:0]] + {59'b0, uq_o.eo, 1'b0};
  assign u_pc     = {u_bea[63:5], 5'b0};
  assign u_hist   = fq_hist_m[uq_o.ftq[FQW-1:0]];
  assign u_end    = u_bea[4:1];
  assign u_ty     = uq_o.ty;
  assign u_tk     = fq_inf_m[uq_o.ftq[FQW-1:0]].tk && fq_inf_m[uq_o.ftq[FQW-1:0]].eo == uq_o.eo;
  assign u_mis    = fq_inf_m[uq_o.ftq[FQW-1:0]].mis && fq_inf_m[uq_o.ftq[FQW-1:0]].eo == uq_o.eo;
  assign u_tgt    = fq_npc_m[uq_o.ftq[FQW-1:0]];

  always_ff @(posedge clk) begin
    logic [4:0] wp; logic [5:0] n;
    if (rst) begin fq_tail <= '0; fq_cm <= '0; uq_cnt <= '0; uq_hd <= '0; end
    else begin
      if (rd.v) fq_tail <= rd_ptr + (FQW+1)'(1);
      else fq_tail <= fq_tail + (FQW+1)'(al_n);
      if (cm_v) fq_cm <= fq_cm + {1'b0, FQW'(cm_ftq - fq_cm[FQW-1:0])};
      wp = uq_hd + uq_cnt[4:0]; n = '0;
      if (uq_cnt <= 6'(NUQ - CW)) for (int i = 0; i < CW; i++) if (cb_v[i]) begin
        uq[wp] <= '{ftq: fq_cm + {1'b0, FQW'(cb_ftq[i] - fq_cm[FQW-1:0])}, eo: cb_eo[i], ty: cb_ty[i]};
        wp = wp + 5'd1; n = n + 6'd1;
      end
      uq_cnt <= uq_cnt + n - 6'(u_v); uq_hd <= uq_hd + 5'(u_v);
    end
    for (int l = 0; l < NLN; l++) if (fq_alloc[l]) begin
      fq_pc_m[fq_ix[l]]   <= f3_pc[l];
      fq_npc_m[fq_ix[l]]  <= f3_npc[l];
      fq_hist_m[fq_ix[l]] <= f3_hist[l];
      fq_tos_m[fq_ix[l]]  <= f3_tos[l];
      fq_top_m[fq_ix[l]]  <= f3_top[l];
      fq_inf_m[fq_ix[l]]  <= '{tk: cut_v[l], mis: 1'b0, eo: cut[l], ty: cut_ty[l]};
    end
    if (rd.v && rd.br) begin
      fq_npc_m[rd.ftq] <= rd.pc;
      fq_inf_m[rd.ftq] <= '{tk: rd.taken, mis: 1'b1, eo: rd.eoff, ty: rd.cft};
    end
  end

  // ------------------------------------------------------------------ ITLB and I-cache misses
  // miss registers: [0] demand, [1] next-line prefetch
  logic [1:0]       ms_v, ms_sent, ms_kill;
  logic [PLEN-1:6]  ms_la [2];
  logic [1:0]       ms_vi [2];             // virtual index bits above the page offset
  logic             it_busy;
  logic [PLEN-1:6]  f2_la, pf_la;           // line of the window that replays (or of the last one that leaves)
  logic [63:0]      f2_lpc; logic f2_ll;
  logic             pf_chk, pf_hit;
  logic [1:0]       pf_vi;
  assign f2_ll  = f2_replay ? f2_rl : f2_gov[NLN-1] && NLN > 1;
  assign f2_lpc = f2_pc[f2_ll];
  assign f2_la  = {f2_ppn[f2_ll], f2_lpc[11:6]};
  assign ic_req_v  = |(ms_v & ~ms_sent);
  assign ic_req_id = !(ms_v[0] && !ms_sent[0]);
  assign ic_req_la = ms_la[ic_req_id];
  always_comb begin
    pf_hit = 1'b0;
    for (int w = 0; w < ICW; w++) if (ic_vld[{pf_vi, pf_la[11:6]}][w] && ic_tag[{pf_vi, pf_la[11:6]}][w] == pf_la[PLEN-1:12]) pf_hit = 1'b1;
  end
  logic [ICS-1:0] rs_set; logic [1:0] rs_way; logic rs_ok; logic [PLEN-1:6] rs_la;
  assign rs_la  = ms_la[ic_rsp_id];
  assign rs_set = {ms_vi[ic_rsp_id], rs_la[11:6]};
  assign rs_ok  = ic_rsp_v && ms_v[ic_rsp_id] && !ms_kill[ic_rsp_id] && !inv_ic;
  always_comb begin
    rs_way = ic_rr[rs_set];
    for (int w = ICW-1; w >= 0; w--) if (!ic_vld[rs_set][w]) rs_way = 2'(w);
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      ms_v <= '0; ms_sent <= '0; ms_kill <= '0; it_busy <= 1'b0; it_req_v <= 1'b0; wait_ic <= 1'b0; wait_tlb <= 1'b0; pf_chk <= 1'b0;
      for (int i = 0; i < (1 << ICS); i++) begin ic_vld[i] <= '0; ic_rr[i] <= '0; end
    end else begin
      if (rd.v || f3_redir) begin wait_ic <= 1'b0; wait_tlb <= 1'b0; end
      if (ic_rsp_v) wait_ic <= 1'b0;
      if (it_fill_v) wait_tlb <= 1'b0;
      pf_chk <= 1'b0;
      if (ic_req_v && ic_req_rdy) ms_sent[ic_req_id] <= 1'b1;
      if (f2_replay) begin
        if (f2_tmiss[f2_ll]) begin
          wait_tlb <= !it_fill_v;
          if (!it_busy && !it_req_v) begin it_req_v <= 1'b1; it_req_vpn <= f2_lpc[38:12]; end
        end else begin
          wait_ic <= !ic_rsp_v;
          if (ms_v[1] && ms_la[1] == f2_la && ms_vi[1] == f2_lpc[13:12] && !ms_kill[1]) begin end          // already on its way
          else if (!ms_v[0]) begin
            ms_v[0] <= 1'b1; ms_sent[0] <= 1'b0; ms_kill[0] <= 1'b0; ms_la[0] <= f2_la; ms_vi[0] <= f2_lpc[13:12];
          end
          if (f2_la[11:6] != 6'h3F) begin pf_la <= f2_la + 1; pf_vi <= f2_lpc[13:12]; pf_chk <= 1'b1; end
        end
      end else if (f2_fire && !f2_exc[f2_ll] && f2_la == ms_la[1] && !ms_v[1] && f2_la[11:6] != 6'h3F) begin
        pf_la <= f2_la + 1; pf_vi <= f2_lpc[13:12]; pf_chk <= 1'b1;             // streaming: keep one line ahead
      end
      if (pf_chk && !pf_hit && !ms_v[1] && !(ms_v[0] && ms_la[0] == pf_la)) begin
        ms_v[1] <= 1'b1; ms_sent[1] <= 1'b0; ms_kill[1] <= 1'b0; ms_la[1] <= pf_la; ms_vi[1] <= pf_vi;
      end
      if (ic_rsp_v) begin
        ms_v[ic_rsp_id] <= 1'b0;
        if (rs_ok) begin ic_vld[rs_set][rs_way] <= 1'b1; ic_rr[rs_set] <= rs_way + 2'd1; end
      end
      if (it_req_v && it_req_rdy) begin it_req_v <= 1'b0; it_busy <= 1'b1; end
      if (it_fill_v) it_busy <= 1'b0;
      if (inv_ic) begin
        for (int i = 0; i < (1 << ICS); i++) ic_vld[i] <= '0;
        ms_kill <= '1;
      end
    end
    if (rs_ok) begin
      ic_tag[rs_set][rs_way] <= rs_la[PLEN-1:12];
      ic_data[0][{rs_set, rs_way}] <= ic_rsp_data[255:0];
      ic_data[1][{rs_set, rs_way}] <= ic_rsp_data[511:256];
    end
  end
endmodule
