// ============================================================================
//  Unified, non-blocking, write-back L2 cache (default 2 MiB, 8 ways, 64-byte lines)
//   T0 arbitrate + tag read | T1 tag compare | T2 data array | ... response after XL cycles
//  Order of acceptance = order of effect, so an L1 write-back followed by a read of the
//  same line always returns the new data.
// ============================================================================
module l2 import asura_pkg::*; #(
  parameter int SETB = 12,                 // log2 sets
  parameter int WAYS = 8,
  parameter int NMS  = 24,                 // outstanding memory reads
  parameter int XL   = 5                   // extra data-array latency
) (
  input  logic            clk, rst,
  // L1D miss / prefetch
  input  logic            d_v,
  input  logic [PLEN-1:6] d_la,
  input  logic [MSW-1:0]  d_id,
  output logic            d_rdy,
  output logic            ey_v,            // data for ey_id will be offered in two cycles
  output logic [MSW-1:0]  ey_id,
  output logic            dr_v,
  output logic [MSW-1:0]  dr_id,
  output logic [511:0]    dr_d,
  input  logic            dr_rdy,
  // L1D write-back
  input  logic            wb_v,
  input  logic [PLEN-1:6] wb_la,
  input  logic [511:0]    wb_d,
  output logic            wb_rdy,
  // L1I miss
  input  logic            i_v,
  input  logic [PLEN-1:6] i_la,
  input  logic            i_id,
  output logic            i_rdy,
  output logic            ir_v,
  output logic            ir_id,
  output logic [511:0]    ir_d,
  // memory
  output logic            mq_v, mq_we,
  output logic [PLEN-1:6] mq_la,
  output logic [4:0]      mq_id,
  output logic [511:0]    mq_d,
  input  logic            mq_rdy,
  input  logic            mr_v,
  input  logic [4:0]      mr_id,
  input  logic [511:0]    mr_d
);
  localparam int WB = $clog2(WAYS);
  localparam int TB = PLEN - 6 - SETB;
  logic [511:0]        data [WAYS << SETB];
  logic [WAYS*TB-1:0]  tags [1 << SETB];
  logic [WAYS-1:0]     vld  [1 << SETB];
  logic [WAYS-1:0]     dty  [1 << SETB];
  logic [WAYS-1:0]     mru  [1 << SETB];

  // outstanding reads
  logic [NMS-1:0]      ms_v, ms_i;
  logic [PLEN-1:6]     ms_la [NMS];
  logic [MSW-1:0]      ms_id [NMS];
  // returned lines waiting to be written
  logic [511:0]        fb_d [NMS];
  logic [NMS-1:0]      fb_v;
  // memory request queue (reads and evictions, in order)
  typedef struct packed { logic we; logic [PLEN-1:6] la; logic [4:0] id; logic [511:0] d; } mq_t;
  mq_t                 mq [16];
  logic [3:0]          mq_h, mq_t_; logic [4:0] mq_n;

  // ------------------------------------------------------------------ T0
  typedef enum logic [1:0] { K_RD, K_WB, K_FILL } k_e;
  logic                t0_v, t1_v; k_e t0_k, t1_k;
  logic [PLEN-1:6]     t0_la, t1_la;
  logic                t0_i, t1_i;                  // instruction side
  logic [MSW-1:0]      t0_id, t1_id;
  logic [4:0]          t0_ms, t1_ms;
  logic [511:0]        t1_d;
  logic [WAYS*TB-1:0]  t1_tags; logic [WAYS-1:0] t1_vld;
  logic                ms_full, room, hz_d, hz_i, hz_w, hz_f, fb_any;
  logic [4:0]          fb_ix;
  always_comb begin
    int fr;
    fb_any = |fb_v; fb_ix = '0;
    for (int i = NMS-1; i >= 0; i--) if (fb_v[i]) fb_ix = 5'(i);
    fr = 0; for (int i = 0; i < NMS; i++) if (!ms_v[i]) fr = fr + 1;
    ms_full = fr < 3;
    room = mq_n <= 5'd11;
    // a request must wait while its line is being fetched, or its set is being modified
    hz_d = t1_v && t1_la[6 +: SETB] == d_la[6 +: SETB];
    hz_i = t1_v && t1_la[6 +: SETB] == i_la[6 +: SETB];
    hz_w = t1_v && t1_la[6 +: SETB] == wb_la[6 +: SETB];
    hz_f = t1_v && t1_la[6 +: SETB] == ms_la[fb_ix][6 +: SETB];
    for (int i = 0; i < NMS; i++) if (ms_v[i]) begin
      if (ms_la[i] == d_la) hz_d = 1'b1;
      if (ms_la[i] == i_la) hz_i = 1'b1;
      if (ms_la[i] == wb_la) hz_w = 1'b1;
    end
    t0_v = 1'b0; t0_k = K_RD; t0_la = '0; t0_i = 1'b0; t0_id = '0; t0_ms = fb_ix;
    d_rdy = 1'b0; i_rdy = 1'b0; wb_rdy = 1'b0;
    if (fb_any && !hz_f && room)                begin t0_v = 1'b1; t0_k = K_FILL; t0_la = ms_la[fb_ix]; end
    else if (d_v && !hz_d && !ms_full && room)  begin t0_v = 1'b1; t0_la = d_la; t0_id = d_id; d_rdy = 1'b1; end
    else if (i_v && !hz_i && !ms_full && room)  begin t0_v = 1'b1; t0_la = i_la; t0_i = 1'b1; t0_id = MSW'(i_id); i_rdy = 1'b1; end
    else if (wb_v && !hz_w && room)             begin t0_v = 1'b1; t0_k = K_WB; t0_la = wb_la; wb_rdy = 1'b1; end
  end

  // ------------------------------------------------------------------ T1: compare, choose way
  logic [WAYS-1:0]     t1_hw, t1_wm; logic t1_hit; logic [WB-1:0] t1_way, t1_vic;
  logic [SETB-1:0]     t1_s;
  logic                t1_wr, t1_ev, t1_ms_v; logic [4:0] t1_fr;
  assign t1_s = t1_la[6 +: SETB];
  always_comb begin
    for (int w = 0; w < WAYS; w++) t1_hw[w] = t1_vld[w] && t1_tags[w*TB +: TB] == t1_la[PLEN-1 -: TB];
    t1_hit = |t1_hw; t1_vic = '0;
    for (int w = WAYS-1; w >= 0; w--) if (!mru[t1_s][w]) t1_vic = WB'(w);
    for (int w = WAYS-1; w >= 0; w--) if (!t1_vld[w]) t1_vic = WB'(w);
    t1_way = t1_vic;
    for (int w = 0; w < WAYS; w++) if (t1_hw[w]) t1_way = WB'(w);
    t1_wm = '0; t1_wm[t1_way] = 1'b1;
    t1_wr = t1_v && t1_k != K_RD;
    t1_ev = t1_wr && !t1_hit && t1_vld[t1_vic] && dty[t1_s][t1_vic];
    t1_fr = '0; for (int i = NMS-1; i >= 0; i--) if (!ms_v[i]) t1_fr = 5'(i);
    t1_ms_v = t1_v && t1_k == K_RD && !t1_hit;
  end

  // ------------------------------------------------------------------ T2 and response pipeline
  localparam int RL = XL + 1;
  logic [RL-1:0]       rp_v; logic [RL-1:0] rp_i; logic [MSW-1:0] rp_id [RL]; logic [511:0] rp_d [RL];
  // responses to the data side wait in a small queue if the L1 cannot take them
  logic [511:0]        oq_d [16]; logic [MSW-1:0] oq_id [16]; logic [3:0] oq_h, oq_t; logic [4:0] oq_n;
  assign dr_v  = oq_n != 5'd0;
  assign dr_id = oq_id[oq_h];
  assign dr_d  = oq_d[oq_h];
  assign ey_v  = rp_v[RL-2] && !rp_i[RL-2];
  assign ey_id = rp_id[RL-2];
  assign mq_v  = mq_n != 5'd0;
  assign mq_we = mq[mq_h].we; assign mq_la = mq[mq_h].la; assign mq_id = mq[mq_h].id; assign mq_d = mq[mq_h].d;

  always_ff @(posedge clk) begin
    logic [3:0] wp; logic [4:0] n;
    // T0 -> T1
    t1_v <= t0_v; t1_k <= t0_k; t1_la <= t0_la; t1_i <= t0_i; t1_id <= t0_id; t1_ms <= t0_ms;
    if (t0_v) begin
      t1_tags <= tags[t0_la[6 +: SETB]]; t1_vld <= vld[t0_la[6 +: SETB]];
      if (t0_k == K_FILL) begin
        t1_d <= fb_d[t0_ms]; fb_v[t0_ms] <= 1'b0; t1_i <= ms_i[t0_ms]; t1_id <= ms_id[t0_ms];
      end else t1_d <= wb_d;
    end
    // T1: tag/state update, eviction, data access
    wp = mq_t_; n = mq_n;
    if (mq_v && mq_rdy) begin mq_h <= mq_h + 4'd1; n = n - 5'd1; end
    rp_v <= {rp_v[RL-2:0], 1'b0}; rp_i <= {rp_i[RL-2:0], 1'b0};
    for (int k = 1; k < RL; k++) begin rp_id[k] <= rp_id[k-1]; rp_d[k] <= rp_d[k-1]; end
    if (t1_v) begin
      rp_id[0] <= t1_id; rp_i[0] <= t1_i;
      if (t1_hit || t1_wr) mru[t1_s] <= (mru[t1_s] | t1_wm) == '1 ? t1_wm : mru[t1_s] | t1_wm;
      if (t1_k == K_RD) begin
        rp_v[0] <= t1_hit; rp_d[0] <= data[{t1_s, t1_way}];
        if (t1_ms_v) begin
          ms_v[t1_fr] <= 1'b1; ms_i[t1_fr] <= t1_i; ms_la[t1_fr] <= t1_la; ms_id[t1_fr] <= t1_id;
          mq[wp] <= '{we: 1'b0, la: t1_la, id: t1_fr, d: '0}; wp = wp + 4'd1; n = n + 5'd1;
        end
      end else begin
        if (t1_ev) begin mq[wp] <= '{we: 1'b1, la: {t1_tags[t1_vic*TB +: TB], t1_s}, id: '0, d: data[{t1_s, t1_vic}]}; wp = wp + 4'd1; n = n + 5'd1; end
        data[{t1_s, t1_way}] <= t1_d;
        tags[t1_s][t1_way*TB +: TB] <= t1_la[PLEN-1 -: TB]; vld[t1_s][t1_way] <= 1'b1; dty[t1_s][t1_way] <= t1_k == K_WB;
        if (t1_k == K_FILL) begin
          rp_v[0] <= 1'b1; rp_d[0] <= t1_d; ms_v[t1_ms] <= 1'b0;
        end
      end
    end
    mq_t_ <= wp; mq_n <= n;
    // memory return
    if (mr_v) begin fb_v[mr_id] <= 1'b1; fb_d[mr_id] <= mr_d; end
    // responses
    ir_v <= rp_v[RL-1] && rp_i[RL-1]; ir_id <= rp_id[RL-1][0]; ir_d <= rp_d[RL-1];
    if (rp_v[RL-1] && !rp_i[RL-1]) begin oq_d[oq_t] <= rp_d[RL-1]; oq_id[oq_t] <= rp_id[RL-1]; oq_t <= oq_t + 4'd1; end
    if (dr_v && dr_rdy) oq_h <= oq_h + 4'd1;
    oq_n <= oq_n + 5'(rp_v[RL-1] && !rp_i[RL-1]) - 5'(dr_v && dr_rdy);
    if (rst) begin
      t1_v <= 1'b0; ms_v <= '0; fb_v <= '0; mq_h <= '0; mq_t_ <= '0; mq_n <= '0; rp_v <= '0; oq_h <= '0; oq_t <= '0; oq_n <= '0; ir_v <= 1'b0;
      for (int i = 0; i < (1 << SETB); i++) begin vld[i] <= '0; dty[i] <= '0; mru[i] <= '0; end
    end
  end
endmodule
