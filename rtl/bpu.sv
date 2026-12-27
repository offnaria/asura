// ============================================================================
//  Branch prediction unit
//   * uBTB     : zero-bubble, two windows ahead (3 x 512 entries, geometric path history), looked up in F1
//   * BTB      : 4K entries, up to four branches per 32-byte block
//   * TAGE     : 7 tagged tables + bimodal base, eight interleaved branch slots per row
//  A fetch window is 32 bytes from an arbitrary start address, so it can touch two consecutive blocks.
//  Those always differ in address bit 5: every table is split into an even and an odd bank and both
//  blocks are looked up at once without extra ports.  (No taken branch lies between them: same history.)
//   * ITTAGE   : path-indexed targets for indirect jumps
//  Two windows (lanes) are predicted per cycle; lane 1 sees the history after the taken branch of lane 0.
//  Prediction : F0 launch -> F1 SRAM out / uBTB -> F2 final decision.
//  Training   : one committed branch per cycle, tables are re-read (U0) and written back (U1).  Branches that were
//               predicted rightly by saturated counters have nothing to teach and are skipped.
// ============================================================================
module tage_hash import asura_pkg::*; #(parameter int L = 8, parameter int T = 0, parameter int IW = 9) (
  input  logic [63:0] pc,
  input  hist_t       h,
  output logic [IW-1:0] idx,
  output logic [10:0]   tag,
  output logic [2:0]    slh                 // history hash that spreads one branch over all eight slots of a row
);
  // The history advances by two bits per taken branch, so all folds have odd widths:
  // an even width would make repeated loop iterations cancel out.
  localparam int LP = L + 16;
  localparam int FW = IW | 1;
  logic [LP-1:0] m;
  logic [FW-1:0] fi;
  logic [10:0]   f1;
  logic [8:0]    f2;
  logic [6:0]    f3;
  always_comb begin
    m = '0; m[L-1:0] = h[L-1:0];
    fi = '0; f1 = '0; f2 = '0; f3 = '0;
    for (int k = 0; k * 7 < L; k++)  f3 ^= m[k*7 +: 7];
    for (int k = 0; k * FW < L; k++) fi ^= m[k*FW +: FW];
    for (int k = 0; k * 11 < L; k++) f1 ^= m[k*11 +: 11];
    for (int k = 0; k * 9 < L; k++)  f2 ^= m[k*9 +: 9];
    idx = pc[5 +: IW] ^ pc[(5+IW-T) +: IW] ^ fi[IW-1:0] ^ (FW > IW ? {fi[FW-1], {(IW-1){1'b0}}} : '0);
    tag = pc[15:5] ^ {pc[20:16], pc[26:21]} ^ f1 ^ {f2, 2'b0};
    slh = f3[2:0] ^ f3[5:3] ^ {2'b0, f3[6]} ^ pc[7:5];
  end
endmodule

module bpu import asura_pkg::*; (
  input  logic        clk, rst,
  // F0: windows launched into the SRAMs
  input  logic        f0_go,
  input  logic [63:0] f0_pc   [NLN],
  input  hist_t       f0_hist [NLN],
  // F1
  input  logic        f1_go,
  input  logic [63:0] f1_pc   [NLN],
  // F1: zero-bubble guess for the two windows that follow the youngest one
  input  logic [63:0] k_pc,
  input  hist_t       k_hist,
  output logic        k_hit,
  output ubp_t        k_p1, k_p2,          // how this window ends / how the next one ends
  output logic        k_p2v,
  // F2: final prediction (targets of returns come from the return stack outside)
  input  logic [3:0]  f2_lim  [NLN],       // last window position that was really fetched
  output logic        f2_tk   [NLN],
  output logic [3:0]  f2_end  [NLN],
  output logic [38:0] f2_tgt  [NLN],
  output cft_e        f2_ty   [NLN],
  output logic [15:0] f2_known [NLN],
  output logic [15:0] f2_sure  [NLN],      // saturated prediction, needs no training unless it turns out wrong
  // F2 teaches the zero-bubble predictor: consecutive final predictions
  input  logic [NLN-1:0] t_v,              // window leaves F2
  input  logic [NLN-1:0] t_ok,             // ... and its prediction is worth remembering
  input  logic        t_cut,               // the stream was redirected from outside
  input  logic [63:0] t_pc    [NLN],
  input  hist_t       t_hist  [NLN],
  input  ubp_t        t_p     [NLN],
  // training
  input  logic        u_v,
  input  logic [63:0] u_pc,
  input  hist_t       u_hist,
  input  logic [3:0]  u_end,
  input  cft_e        u_ty,
  input  logic        u_tk,
  input  logic        u_mis,           // was mispredicted
  input  logic [63:0] u_tgt
);
  localparam int NT = 7;
  localparam int IW = 8;                                         // 2 banks x 256 rows x 8 slots per tagged table
  localparam int HL [NT] = '{6, 12, 22, 40, 74, 134, 240};
  localparam int NIT = 3;
  localparam int ITW = 8;
  localparam int IHL [NIT] = '{8, 26, 90};
  localparam int BSW = 9;                                        // 2 banks x 512 BTB sets
  localparam int BW  = 4;
  localparam int EW  = 59;                                       // {v, tag12, eo4, ty3, tgt39}

  // ------------------------------------------------------------------ bank addressing: block address without its bank bit
  logic [63:0]           bk_pc [NLN][2];                         // per bank: block address >> 1, scaled back to byte units
  always_comb for (int l = 0; l < NLN; l++) begin
    logic [58:0] a, b;
    a = f0_pc[l][63:5]; b = a + 59'd1;
    bk_pc[l][0] = {1'b0, a[0] ? b[58:1] : a[58:1], 5'b0};
    bk_pc[l][1] = {1'b0, a[0] ? a[58:1] : b[58:1], 5'b0};
  end
  logic [63:0]           uk_pc; logic ubk;
  assign uk_pc = {1'b0, u_pc[63:6], 5'b0}; assign ubk = u_pc[5];

  // ------------------------------------------------------------------ hashes
  logic [NT-1:0][IW-1:0] p_ix [NLN][2], u_ix;
  logic [NT-1:0][10:0]   p_tg [NLN][2], u_tg;
  logic [NT-1:0][2:0]    p_sh [NLN][2], u_sh;
  for (genvar t = 0; t < NT; t++) begin : g_h
    for (genvar l = 0; l < NLN; l++) begin : g_l for (genvar k = 0; k < 2; k++) begin : g_k
      tage_hash #(.L(HL[t]), .T(t), .IW(IW)) hp (.pc(bk_pc[l][k]), .h(f0_hist[l]), .idx(p_ix[l][k][t]), .tag(p_tg[l][k][t]), .slh(p_sh[l][k][t]));
    end end
    tage_hash #(.L(HL[t]), .T(t), .IW(IW)) hu (.pc(uk_pc),  .h(u_hist),  .idx(u_ix[t]), .tag(u_tg[t]), .slh(u_sh[t]));
  end
  logic [NIT-1:0][ITW-1:0] pi_ix [NLN][2], ui_ix;
  logic [NIT-1:0][10:0]    pi_tg [NLN][2], ui_tg;
  for (genvar t = 0; t < NIT; t++) begin : g_ih
    for (genvar l = 0; l < NLN; l++) begin : g_l for (genvar k = 0; k < 2; k++) begin : g_k
      tage_hash #(.L(IHL[t]), .T(t), .IW(ITW)) hp (.pc(bk_pc[l][k]), .h(f0_hist[l]), .idx(pi_ix[l][k][t]), .tag(pi_tg[l][k][t]), .slh());
    end end
    tage_hash #(.L(IHL[t]), .T(t), .IW(ITW)) hu (.pc(uk_pc),  .h(u_hist),  .idx(ui_ix[t]), .tag(ui_tg[t]), .slh());
  end
  function automatic logic [11:0] btb_tag(input logic [63:0] pc);          // argument in bank-address form
    return pc[25:14] ^ pc[37:26];
  endfunction

  // ------------------------------------------------------------------ storage: [bank]
  logic [127:0]     tmem [2][NT][1 << IW];
  logic [15:0]      bim  [2][1024];
  logic [BW*EW-1:0] btb  [2][1 << BSW];
  typedef struct packed { logic v; logic [10:0] tag; logic [1:0] ctr; logic u; logic [38:0] tgt; } ite_t;
  ite_t             imem [2][NIT][1 << ITW];

  // ------------------------------------------------------------------ F0 -> F1 -> F2 reads, one set of ports per lane
  logic [NT-1:0][127:0]  r1_t [NLN][2], r2_t [NLN][2];
  logic [NT-1:0][10:0]   r1_tg [NLN][2], r2_tg [NLN][2];
  logic [NT-1:0][2:0]    r1_sh [NLN][2], r2_sh [NLN][2];
  logic [15:0]           r1_b [NLN][2], r2_b [NLN][2];
  logic [BW*EW-1:0]      r1_btb [NLN][2];
  ite_t                  r1_i [NLN][2][NIT], r2_i [NLN][2][NIT];
  logic [NIT-1:0][10:0]  r1_itg [NLN][2], r2_itg [NLN][2];
  logic [11:0]           r1_bt [NLN][2];
  logic [BW-1:0]         r2_hit [NLN][2];
  logic [3:0]            r2_eo [NLN][2][BW], r2_ps [NLN][2][BW];  // offset in the block / position in the window
  cft_e                  r2_ty [NLN][2][BW];
  logic [38:0]           r2_tgt [NLN][2][BW];

  always_ff @(posedge clk) begin
    for (int l = 0; l < NLN; l++) for (int k = 0; k < 2; k++) begin
      if (f0_go) begin
        for (int t = 0; t < NT; t++) r1_t[l][k][t] <= tmem[k][t][p_ix[l][k][t]];
        r1_tg[l][k] <= p_tg[l][k]; r1_sh[l][k] <= p_sh[l][k];
        r1_b[l][k]  <= bim[k][bk_pc[l][k][14:5]];
        r1_btb[l][k] <= btb[k][bk_pc[l][k][5 +: BSW]];
        r1_bt[l][k] <= btb_tag(bk_pc[l][k]);
        for (int t = 0; t < NIT; t++) r1_i[l][k][t] <= imem[k][t][pi_ix[l][k][t]];
        r1_itg[l][k] <= pi_tg[l][k];
      end
      if (f1_go) begin
        logic first;
        first = f1_pc[l][5] == 1'(k);                            // this bank holds the block with the start address
        r2_sh[l][k] <= r1_sh[l][k];
        r2_t[l][k] <= r1_t[l][k]; r2_tg[l][k] <= r1_tg[l][k]; r2_b[l][k] <= r1_b[l][k]; r2_i[l][k] <= r1_i[l][k]; r2_itg[l][k] <= r1_itg[l][k];
        for (int w = 0; w < BW; w++) begin
          r2_hit[l][k][w] <= r1_btb[l][k][w*EW + 58] && r1_btb[l][k][w*EW + 46 +: 12] == r1_bt[l][k]
                             && (first ? r1_btb[l][k][w*EW + 42 +: 4] >= f1_pc[l][4:1] : r1_btb[l][k][w*EW + 42 +: 4] < f1_pc[l][4:1]);
          r2_eo[l][k][w]  <= r1_btb[l][k][w*EW + 42 +: 4];
          r2_ps[l][k][w]  <= r1_btb[l][k][w*EW + 42 +: 4] - f1_pc[l][4:1];   // modulo 16: right for both blocks
          r2_ty[l][k][w]  <= cft_e'(r1_btb[l][k][w*EW + 39 +: 3]);
          r2_tgt[l][k][w] <= r1_btb[l][k][w*EW +: 39];
        end
      end
    end
  end

  // ------------------------------------------------------------------ TAGE decision
  typedef struct packed {
    logic       tk;            // final direction
    logic       pv, av;        // provider / alternate valid
    logic [2:0] pi, ai;
    logic       ptk, atk;      // their directions
    logic       fresh;         // provider entry looks newly allocated
    logic       sure;          // saturated, and the usefulness bits have nothing to learn either
  } sel_t;
  function automatic sel_t tage_sel(input logic [NT-1:0][127:0] rows, input logic [NT-1:0][10:0] tags, input logic [15:0] b,
                                    input logic [3:0] eo, input logic [NT-1:0][2:0] sh, input logic use_alt);
    sel_t s; logic [2:0] sl; logic [15:0] e; logic base; logic [2:0] pc3; logic pu, pu3;
    s = '0; sl = '0; pc3 = '0; pu = 1'b0; pu3 = 1'b0;
    base = b[{eo[3:1], 1'b1}];
    s.atk = base;
    for (int t = 0; t < NT; t++) begin
      sl = eo[3:1] ^ sh[t];
      e = rows[t][sl*16 +: 16];
      if (e[15:5] == (tags[t] ^ {10'b0, eo[0]})) begin
        s.av = s.pv; s.ai = s.pi; s.atk = s.pv ? s.ptk : base;
        s.pv = 1'b1; s.pi = 3'(t); s.ptk = e[4]; pc3 = e[4:2]; pu = |e[1:0]; pu3 = &e[1:0];
      end
    end
    s.fresh = s.pv && !pu && (pc3 == 3'd3 || pc3 == 3'd4);
    s.sure = s.pv ? (pc3 == 3'd0 || pc3 == 3'd7) && (s.ptk == s.atk || pu3) : b[{eo[3:1], 1'b0}] == base;
    s.tk = !s.pv ? base : (s.fresh && use_alt) ? s.atk : s.ptk;
    return s;
  endfunction

  logic signed [3:0] ualt;                    // >= 0: trust the alternate for fresh entries
  always_comb for (int l = 0; l < NLN; l++) begin
    sel_t ps; logic [38:0] it [2]; logic [1:0] ih; logic bk;
    f2_tk[l] = 1'b0; f2_end[l] = 4'd15; f2_ty[l] = CF_NONE; f2_known[l] = '0; f2_sure[l] = '0; f2_tgt[l] = '0; bk = 1'b0; ps = '0;
    for (int k = 0; k < 2; k++) begin
      ih[k] = 1'b0; it[k] = '0;
      for (int t = 0; t < NIT; t++)
        if (r2_i[l][k][t].v && r2_i[l][k][t].tag == r2_itg[l][k][t] && (r2_i[l][k][t].ctr != 2'd0 || !ih[k])) begin ih[k] = 1'b1; it[k] = r2_i[l][k][t].tgt; end
      for (int w = 0; w < BW; w++) if (r2_hit[l][k][w] && r2_ps[l][k][w] <= f2_lim[l]) begin
        f2_known[l][r2_ps[l][k][w]] = 1'b1;
        ps = tage_sel(r2_t[l][k], r2_tg[l][k], r2_b[l][k], r2_eo[l][k][w], r2_sh[l][k], !ualt[3]);
        f2_sure[l][r2_ps[l][k][w]] = r2_ty[l][k][w] == CF_COND ? ps.sure : r2_ty[l][k][w] != CF_IJ && r2_ty[l][k][w] != CF_ICALL;
        if ((r2_ty[l][k][w] != CF_COND || ps.tk) && (!f2_tk[l] || r2_ps[l][k][w] < f2_end[l])) begin
          f2_tk[l] = 1'b1; f2_end[l] = r2_ps[l][k][w]; f2_ty[l] = r2_ty[l][k][w]; bk = 1'(k); f2_tgt[l] = r2_tgt[l][k][w];
        end
      end
    end
    if (f2_tk[l] && (f2_ty[l] == CF_IJ || f2_ty[l] == CF_ICALL) && ih[bk]) f2_tgt[l] = it[bk];
  end

  // ------------------------------------------------------------------ uBTB: three small tables with 0 / short / long path history.
  // One look-up with the youngest window in F1 names the next two windows without any bubble: how this window ends and how
  // the following one ends.  F2 teaches it with every pair of consecutive final predictions.
  localparam int NU = 3;
  localparam int UBW = 9;                                        // 512 entries each
  localparam int UHL [NU] = '{0, 12, 36};
  typedef struct packed { logic v; logic [13:0] tag; logic [1:0] ctr; ubp_t p1; logic p2v; ubp_t p2; } ube_t;
  ube_t                    ub  [NU][1 << UBW];
  function automatic logic [UBW-1:0] ub_ix(input logic [63:0] pc, input hist_t h, input int t);
    localparam int F = UBW | 1;
    logic [F-1:0] x; logic [HLEN+31:0] m;
    m = '0; x = '0;
    for (int i = 0; i < 36; i++) m[i] = h[i] && i < UHL[t];
    for (int k = 0; k * F < 36; k++) x ^= m[k*F +: F];
    return pc[5 +: UBW] ^ x[UBW-1:0] ^ UBW'(t) ^ {pc[4:1], {(UBW-4){1'b0}}} ^ (F > UBW ? UBW'({x[F-1], {(UBW-1){1'b0}}}) : '0);
  endfunction
  function automatic logic [13:0] ub_tg(input logic [63:0] pc, input hist_t h, input int t);
    logic [13:0] y; logic [HLEN+31:0] m;
    m = '0; y = '0;
    for (int i = 0; i < 36; i++) m[i] = h[i] && i < UHL[t];
    for (int k = 0; k * 13 < 36; k++) y ^= {m[k*13 +: 13], 1'b0};
    return pc[18:5] ^ {pc[25:19], pc[32:26]} ^ y ^ {pc[4:1], 10'b0};
  endfunction
  always_comb begin
    ube_t e;
    k_hit = 1'b0; k_p1 = '0; k_p2 = '0; k_p2v = 1'b1; e = '0;
    for (int t = 0; t < NU; t++) begin
      e = ub[t][ub_ix(k_pc, k_hist, t)];
      if (e.v && e.tag == ub_tg(k_pc, k_hist, t)) begin k_hit = 1'b1; k_p1 = e.p1; k_p2 = e.p2; k_p2v = e.p2v; end
    end
  end
  // teacher: pairs (window, next window) of the final prediction stream, one cycle behind F2
  typedef struct packed { logic v; logic [63:0] pc; hist_t h; ubp_t p1, p2; } utq_t;
  logic  pv_v; logic [63:0] pv_pc; hist_t pv_h; ubp_t pv_p;      // youngest window that has left F2
  utq_t  tq [NLN];
  always_ff @(posedge clk) begin
    logic v; logic [63:0] pc; hist_t h; ubp_t p;
    v = pv_v; pc = pv_pc; h = pv_h; p = pv_p;
    for (int l = 0; l < NLN; l++) begin
      tq[l].v <= 1'b0;
      if (t_v[l]) begin
        tq[l] <= '{v: v && t_ok[l], pc: pc, h: h, p1: p, p2: t_p[l]};
        v = t_ok[l]; pc = t_pc[l]; h = t_hist[l]; p = t_p[l];
      end
    end
    pv_v <= v && !t_cut && !rst; pv_pc <= pc; pv_h <= h; pv_p <= p;
    if (rst) for (int l = 0; l < NLN; l++) tq[l].v <= 1'b0;
  end
  always_ff @(posedge clk) begin
    for (int l = 0; l < NLN; l++) if (tq[l].v) begin
      logic hit, al, g1, g2; logic [1:0] w; ube_t e [NU]; ube_t n; logic [UBW-1:0] x [NU]; logic [13:0] y [NU];
      hit = 1'b0; w = '0; al = 1'b0;
      for (int t = 0; t < NU; t++) begin
        x[t] = ub_ix(tq[l].pc, tq[l].h, t); y[t] = ub_tg(tq[l].pc, tq[l].h, t); e[t] = ub[t][x[t]];
        if (e[t].v && e[t].tag == y[t]) begin hit = 1'b1; w = 2'(t); end
      end
      g1 = hit ? e[w].p1 == tq[l].p1 : !tq[l].p1.tk;             // nothing stored: straight on is assumed
      g2 = hit ? e[w].p2 == tq[l].p2 : !tq[l].p2.tk;
      n = '{v: 1'b1, tag: '0, ctr: 2'd1, p1: tq[l].p1, p2v: 1'b1, p2: tq[l].p2};
      if (g1 && g2) begin if (hit && e[w].ctr != 2'd3) ub[w][x[w]].ctr <= e[w].ctr + 2'd1; end
      else begin
        if (hit) begin
          if (e[w].ctr != 2'd0) ub[w][x[w]].ctr <= e[w].ctr - 2'd1;
          else begin n.tag = y[w]; ub[w][x[w]] <= n; end
        end
        // remember the right answer under a longer history (or in the first table if nothing matched)
        for (int t = 0; t < NU; t++) if (!al && (hit ? 2'(t) > w : 1'b1)) begin
          if (!e[t].v || e[t].ctr == 2'd0) begin n.tag = y[t]; ub[t][x[t]] <= n; al = 1'b1; end
          else ub[t][x[t]].ctr <= e[t].ctr - 2'd1;
        end
      end
    end
    if (rst) for (int t = 0; t < NU; t++) for (int i = 0; i < (1 << UBW); i++) ub[t][i].v <= 1'b0;
  end

  // ------------------------------------------------------------------ training
  logic                  v1, k1;
  logic [63:0]           pc1;
  logic [3:0]            eo1;
  cft_e                  ty1;
  logic                  tk1, mis1;
  logic [38:0]           tgt1;
  logic [NT-1:0][127:0]  w_t;
  logic [NT-1:0][10:0]   w_tg;
  logic [NT-1:0][2:0]    w_sh;
  logic [NT-1:0][IW-1:0] w_ix;
  logic [15:0]           w_b;
  logic [BW*EW-1:0]      w_btb;
  ite_t                  w_i [NIT];
  logic [NIT-1:0][10:0]  w_itg;
  logic [NIT-1:0][ITW-1:0] w_iix;
  logic [15:0]           lfsr;

  always_ff @(posedge clk) begin
    v1 <= u_v && !rst;
    if (u_v) begin
      pc1 <= uk_pc; k1 <= ubk; eo1 <= u_end; ty1 <= u_ty; tk1 <= u_tk; mis1 <= u_mis; tgt1 <= u_tgt[39:1];
      for (int t = 0; t < NT; t++) w_t[t] <= tmem[ubk][t][u_ix[t]];
      w_tg <= u_tg; w_ix <= u_ix; w_sh <= u_sh;
      w_b <= bim[ubk][uk_pc[14:5]];
      w_btb <= btb[ubk][uk_pc[5 +: BSW]];
      for (int t = 0; t < NIT; t++) w_i[t] <= imem[ubk][t][ui_ix[t]];
      w_itg <= ui_tg; w_iix <= ui_ix;
    end
  end

  function automatic logic [2:0] sat3(input logic [2:0] c, input logic up);
    return up ? (c == 3'd7 ? 3'd7 : c + 3'd1) : (c == 3'd0 ? 3'd0 : c - 3'd1);
  endfunction
  function automatic logic [1:0] sat2(input logic [1:0] c, input logic up);
    return up ? (c == 2'd3 ? 2'd3 : c + 2'd1) : (c == 2'd0 ? 2'd0 : c - 2'd1);
  endfunction

  sel_t         us;
  logic [NT-1:0][2:0] usl;
  logic [NT-1:0] twe;
  logic [NT-1:0][15:0] twd;
  logic         bwe; logic [1:0] bwd;
  logic         ual_up, ual_dn;
  logic [2:0]   a_from;
  logic         a_done;
  always_comb begin
    logic [15:0] e;
    us = tage_sel(w_t, w_tg, w_b, eo1, w_sh, !ualt[3]);
    for (int t = 0; t < NT; t++) usl[t] = eo1[3:1] ^ w_sh[t];
    twe = '0; twd = '0; bwe = 1'b0; ual_up = 1'b0; ual_dn = 1'b0; a_from = '0; a_done = 1'b0; e = '0;
    bwd = sat2(w_b[{eo1[3:1], 1'b0} +: 2], tk1);
    for (int t = 0; t < NT; t++) twd[t] = w_t[t][usl[t]*16 +: 16];
    if (v1 && ty1 == CF_COND) begin
      if (us.pv) begin
        e = twd[us.pi];
        twe[us.pi] = 1'b1;
        twd[us.pi][4:2] = sat3(e[4:2], tk1);
        if (us.ptk != us.atk) twd[us.pi][1:0] = sat2(e[1:0], us.ptk == tk1);
        if (us.fresh) begin
          if (us.av) begin twe[us.ai] = 1'b1; twd[us.ai][4:2] = sat3(twd[us.ai][4:2], tk1); end
          else bwe = 1'b1;
          if (us.ptk != us.atk) begin ual_up = us.atk == tk1; ual_dn = us.atk != tk1; end
        end
      end else bwe = 1'b1;
      // allocate a longer-history entry after a wrong prediction
      if (us.tk != tk1 && !(us.pv && us.pi == 3'(NT-1))) begin
        a_from = us.pv ? us.pi + 3'd1 : 3'd0;
        if (lfsr[0] && a_from < 3'(NT-1)) a_from = a_from + 3'd1;
        for (int t = 0; t < NT; t++) if (3'(t) >= a_from && !a_done && w_t[t][usl[t]*16 +: 2] == 2'd0) begin
          a_done = 1'b1; twe[t] = 1'b1; twd[t] = {w_tg[t] ^ {10'b0, eo1[0]}, tk1 ? 3'd4 : 3'd3, 2'd0};
        end
        if (!a_done) for (int t = 0; t < NT; t++) if (3'(t) >= a_from) begin
          twe[t] = 1'b1; twd[t][1:0] = sat2(w_t[t][usl[t]*16 +: 2], 1'b0);
        end
      end
    end
  end

  logic [1:0] bway; logic bhit, bfree, bwe_btb;
  always_comb begin
    bhit = 1'b0; bfree = 1'b0; bway = lfsr[5:4];
    for (int w = BW-1; w >= 0; w--) if (!w_btb[w*EW + 58]) begin bfree = 1'b1; bway = 2'(w); end
    for (int w = 0; w < BW; w++)
      if (w_btb[w*EW + 58] && w_btb[w*EW + 46 +: 12] == btb_tag(pc1) && w_btb[w*EW + 42 +: 4] == eo1) begin bhit = 1'b1; bway = 2'(w); end
    bwe_btb = v1 && (tk1 || (mis1 && !bhit));         // also remember never-taken branches that static prediction gets wrong
  end

  // indirect target tables
  logic [NIT-1:0] iwe; ite_t iwd [NIT];
  always_comb begin
    logic hitv, right, alloc; logic [1:0] prov;
    iwe = '0; hitv = 1'b0; prov = '0; right = 1'b0; alloc = 1'b0;
    for (int t = 0; t < NIT; t++) begin
      iwd[t] = w_i[t];
      if (w_i[t].v && w_i[t].tag == w_itg[t] && (w_i[t].ctr != 2'd0 || !hitv)) begin hitv = 1'b1; prov = 2'(t); end
    end
    if (v1 && (ty1 == CF_IJ || ty1 == CF_ICALL)) begin
      if (hitv) begin
        right = w_i[prov].tgt == tgt1;
        iwe[prov] = 1'b1;
        iwd[prov].ctr = sat2(w_i[prov].ctr, right);
        if (right) iwd[prov].u = 1'b1;
        else if (w_i[prov].ctr == 2'd0) begin iwd[prov].tgt = tgt1; iwd[prov].ctr = 2'd1; iwd[prov].u = 1'b0; end
      end else begin
        for (int w = 0; w < BW; w++)
          if (w_btb[w*EW + 58] && w_btb[w*EW + 46 +: 12] == btb_tag(pc1) && w_btb[w*EW + 42 +: 4] == eo1 && w_btb[w*EW +: 39] == tgt1) right = 1'b1;
      end
      if (!right) for (int t = 0; t < NIT; t++) if (!alloc && (!hitv || 2'(t) > prov)) begin
        if (!w_i[t].v || !w_i[t].u) begin
          alloc = 1'b1; iwe[t] = 1'b1; iwd[t] = '{v: 1'b1, tag: w_itg[t], ctr: 2'd1, u: 1'b0, tgt: tgt1};
        end else begin iwe[t] = 1'b1; iwd[t].u = 1'b0; end
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      lfsr <= 16'hACE1; ualt <= 4'sd0;
    end else begin
      lfsr <= {lfsr[14:0], lfsr[15] ^ lfsr[13] ^ lfsr[12] ^ lfsr[10]};
      if (ual_up && ualt != 4'sd7) ualt <= ualt + 4'sd1;
      if (ual_dn && ualt != -4'sd8) ualt <= ualt - 4'sd1;
    end
    for (int t = 0; t < NT; t++) if (twe[t]) tmem[k1][t][w_ix[t]][usl[t]*16 +: 16] <= twd[t];
    if (bwe) bim[k1][pc1[14:5]][{eo1[3:1], 1'b0} +: 2] <= bwd;
    if (bwe_btb) btb[k1][pc1[5 +: BSW]][bway*EW +: EW] <= {1'b1, btb_tag(pc1), eo1, ty1, tgt1};
    for (int t = 0; t < NIT; t++) if (iwe[t]) imem[k1][t][w_iix[t]] <= iwd[t];
  end

  // power-on contents (SRAM initialisation is done by a reset walker in a physical implementation)
  initial for (int k = 0; k < 2; k++) begin
    for (int t = 0; t < NT; t++) for (int i = 0; i < (1 << IW); i++) tmem[k][t][i] = '0;
    for (int i = 0; i < 1024; i++) bim[k][i] = 16'h5555;
    for (int i = 0; i < (1 << BSW); i++) btb[k][i] = '0;
    for (int t = 0; t < NIT; t++) for (int i = 0; i < (1 << ITW); i++) imem[k][t][i] = '0;
  end
endmodule
