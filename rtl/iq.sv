// ============================================================================
//  Issue queue: N entries, NP oldest-first issues per cycle, tag-match wake-up.
//  Loads wake their consumers speculatively; a consumer keeps its entry until
//  the load is known to have hit (ldm shift bits + ld_cancel).
// ============================================================================
module iq import asura_pkg::*; #(
  parameter int  N  = 16,
  parameter int  NS = 2,                   // sources per entry
  parameter int  NE = 2,                   // enqueues per cycle
  parameter int  NP = 1,                   // issue ports; with two ports every class may be tied to one of them (cls_ok)
  parameter int  NW = NIWB,                // wake-up buses
  parameter type T  = logic
) (
  input  logic          clk, rst,
  input  kill_t         kill,
  // enqueue (port 0 older than port 1)
  input  logic [NE-1:0] enq_v,
  input  T              enq_d  [NE],
  input  robid_t        enq_id [NE],
  input  ptag_t         enq_ps [NE][NS],
  input  logic [NS-1:0] enq_rd [NE],
  input  ldm_t          enq_lm [NE][NS],
  input  logic [1:0]    enq_cls [NE],
  input  logic [NE-1:0] enq_wv,            // wait until store enq_wi has its address
  input  logic [SQW-1:0] enq_wi [NE],
  input  logic [NSTQ-1:0] st_av,
  output logic [$clog2(N+1)-1:0] free,
  // wake-up
  input  wk_t           wk [NW],
  input  logic [NLD-1:0] ld_cancel,
  // issue
  input  logic [3:0]    cls_ok [NP],
  output logic [NP-1:0] iss_v,
  output T              iss_d  [NP],
  output robid_t        iss_id [NP],
  output ptag_t         iss_ps [NP][NS],
  output ldm_t          iss_lm [NP]
);
  localparam int NB = $clog2(N);
  localparam int LB = 3*NLD;
  localparam logic [LB-1:0] LO = {NLD{3'b011}};       // ldm bits that are still unresolved after this cycle

  // state (indexed [source][entry] so that whole columns can be handled as vectors)
  logic [N-1:0]  v, held, wv;
  logic [N-1:0]  rd  [NS];
  logic [LB-1:0] lm [NS][N];
  ptag_t         ps  [NS][N];
  robid_t        id  [N];
  T              d   [N];
  logic [1:0]    cls [N];
  logic [SQW-1:0] wi [N];
  logic [N-1:0]  older [N];                // older[i][j]: j entered before i

  // ------------------------------------------------------------------ select
  logic [LB-1:0] cmask;                 // loads that turned out to miss
  logic [N-1:0]  rde [NS];                 // ready after applying this cycle's load cancels
  logic [N-1:0]  rall, req, open_;            // open_: some load dependence stays unresolved after this cycle
  logic [NB-1:0] gi [NP];
  function automatic logic [NB-1:0] oldest(input logic [N-1:0] r, input logic [N-1:0] o [N]);
    logic [NB-1:0] g; g = '0;
    for (int i = 0; i < N; i++) if (r[i] && (r & o[i]) == '0) g = NB'(i);
    return g;
  endfunction
  always_comb begin
    logic [N-1:0] c [NP]; logic [N-1:0] rest; logic [NB-1:0] x, y; logic xv;
    for (int p = 0; p < NLD; p++) cmask[3*p +: 3] = {ld_cancel[p], 2'b00};
    rall = '1;
    for (int s = 0; s < NS; s++) begin
      rde[s] = rd[s];
      if (cmask != '0) for (int i = 0; i < N; i++) if ((lm[s][i] & cmask) != '0) rde[s][i] = 1'b0;
      rall &= rde[s];
    end
    open_ = '0;
    if (held != '0) for (int s = 0; s < NS; s++) for (int i = 0; i < N; i++) if ((lm[s][i] & LO) != '0) open_[i] = 1'b1;
    req = v & ~held & ~wv & rall;
    for (int k = 0; k < NP; k++) begin
      c[k] = req; gi[k] = '0; iss_v[k] = 1'b0;
      if (cls_ok[k] != 4'hF) for (int i = 0; i < N; i++) if (!cls_ok[k][cls[i]]) c[k][i] = 1'b0;
    end
    rest = '0; x = '0; y = '0; xv = 1'b0;
    if (NP == 2) begin
      // the oldest ready instruction always goes; the second one is the oldest that fits the other port (they may swap)
      rest = c[0] | c[NP-1]; xv = rest != '0; x = oldest(rest, older);
      if (xv) begin
        if (!c[NP-1][x]) begin rest = c[NP-1]; end else if (!c[0][x]) begin rest = c[0]; end
        rest[x] = 1'b0; y = oldest(rest, older);
        if (!c[NP-1][x] || (c[0][x] && (rest == '0 || c[NP-1][y]))) begin gi[0] = x; iss_v[0] = 1'b1; gi[NP-1] = y; iss_v[NP-1] = rest != '0; end
        else begin gi[NP-1] = x; iss_v[NP-1] = 1'b1; gi[0] = y; iss_v[0] = rest != '0; end
      end
    end else begin
      rest = '1;
      for (int k = 0; k < NP; k++) begin
        c[k] &= rest; iss_v[k] = c[k] != '0; gi[k] = oldest(c[k], older);
        if (iss_v[k]) rest[gi[k]] = 1'b0;
      end
    end
    for (int k = 0; k < NP; k++) begin
      iss_d[k] = d[gi[k]]; iss_id[k] = id[gi[k]]; iss_lm[k] = '0;
      for (int s = 0; s < NS; s++) begin iss_ps[k][s] = ps[s][gi[k]]; iss_lm[k] |= (lm[s][gi[k]] & LO) << 1; end
    end
  end

  // ------------------------------------------------------------------ free entries
  logic [NB-1:0] slot [NE];
  always_comb begin
    logic [N-1:0] f;
    f = ~v;
    free = ($clog2(N+1))'($countones(f));
    for (int e = 0; e < NE; e++) begin
      slot[e] = '0;
      for (int i = N-1; i >= 0; i--) if (f[i]) slot[e] = NB'(i);
      f[slot[e]] = 1'b0;
    end
  end

  // ------------------------------------------------------------------ wake-up and next state
  logic [PW+1:0]    wkey [NW];
  logic [LB-1:0] wldm [NW];
  logic [N-1:0]     v_n, held_n, wv_n, newm;
  logic [N-1:0]     rd_n [NS];
  logic [LB-1:0] lm_n [NS][N];
  for (genvar w = 0; w < NW; w++) begin : g_w
    assign wkey[w] = {wk[w].v, wk[w].tag};
    assign wldm[w] = wk[w].ldm;
  end
  always_comb begin
    logic [PW+1:0] k;
    k = '0;
    for (int s = 0; s < NS; s++) begin
      rd_n[s] = rde[s];
      for (int i = 0; i < N; i++) begin
        lm_n[s][i] = (lm[s][i] & LO) << 1;
        if (v[i]) begin
          k = {1'b1, ps[s][i]};
          for (int w = 0; w < NW; w++) if (wkey[w] == k) begin rd_n[s][i] = 1'b1; lm_n[s][i] = wldm[w]; end
        end
      end
    end
  end
  always_comb begin
    logic [N-1:0] cf;
    // a held entry leaves when its load dependencies are confirmed, otherwise it waits for the next wake-up
    cf = held & rall & ~open_;
    v_n = v & ~cf; held_n = held & rall & open_; wv_n = wv;
    for (int k = 0; k < NP; k++) if (iss_v[k]) begin if (iss_lm[k] != '0) held_n[gi[k]] = 1'b1; else v_n[gi[k]] = 1'b0; end
    if (kill.flush) v_n = '0;
    else if (kill.mis) for (int i = 0; i < N; i++) if (rob_older(kill.id, id[i])) v_n[i] = 1'b0;
    held_n &= v_n;
    for (int i = 0; i < N; i++) if (wv[i] && st_av[wi[i]]) wv_n[i] = 1'b0;
    newm = '0;
    for (int e = 0; e < NE; e++) if (enq_v[e]) newm[slot[e]] = 1'b1;
  end

  always_ff @(posedge clk) begin
    logic [N-1:0] prev, vv, wvv;
    vv = v_n; wvv = wv_n; prev = v;
    for (int s = 0; s < NS; s++) begin rd[s] <= rd_n[s]; lm[s] <= lm_n[s]; end
    if (newm != '0) for (int i = 0; i < N; i++) older[i] <= older[i] & ~newm;
    for (int e = 0; e < NE; e++) if (enq_v[e]) begin
      vv[slot[e]] = 1'b1; wvv[slot[e]] = enq_wv[e] && !st_av[enq_wi[e]];
      d[slot[e]] <= enq_d[e]; id[slot[e]] <= enq_id[e]; cls[slot[e]] <= enq_cls[e]; wi[slot[e]] <= enq_wi[e];
      for (int s = 0; s < NS; s++) begin
        logic r; logic [LB-1:0] l;
        r = enq_rd[e][s]; l = enq_lm[e][s];
        for (int w = 0; w < NW; w++) if (wkey[w] == {1'b1, enq_ps[e][s]}) begin r = 1'b1; l = wldm[w]; end
        ps[s][slot[e]] <= enq_ps[e][s]; rd[s][slot[e]] <= r; lm[s][slot[e]] <= l;
      end
      older[slot[e]] <= prev;
      prev[slot[e]] = 1'b1;
    end
    v <= rst ? '0 : vv; held <= rst ? '0 : held_n; wv <= rst ? '0 : wvv;
  end
endmodule
