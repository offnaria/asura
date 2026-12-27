// ============================================================================
//  Shared second-level TLB (1024 x 4 KiB pages) and Sv39 page-table walker
//  with small caches for the two upper levels.  Accessed/dirty bits are managed
//  by software (Svade): A=0, or D=0 on a store, is a page fault.
// ============================================================================
module mmu import asura_pkg::*; (
  input  pmp_t        pmp,
  input  logic            clk, rst,
  input  logic            inv,
  input  logic [43:0]     root,
  input  logic            it_req_v,
  input  logic [26:0]     it_req_vpn,
  output logic            it_req_rdy,
  output logic            it_fill_v,
  input  logic            dt_req_v,
  input  logic [26:0]     dt_req_vpn,
  output logic            dt_req_rdy,
  output logic            dt_fill_v,
  output tlbe_t           fill,
  output logic            pt_req_v,
  output logic [PLEN-1:0] pt_req_pa,
  input  logic            pt_rsp_v,
  input  logic [63:0]     pt_rsp_d
);
  typedef struct packed { logic [18:0] tag; logic [27:0] ppn; logic r, w, x, u, d; } l2e_t;
  l2e_t        l2 [256][4];
  logic [3:0]  l2v [256];
  logic [1:0]  l2rr [256];
  // upper-level page-table caches
  logic [7:0]  p1v; logic [17:0] p1t [8]; logic [27:0] p1p [8]; logic [2:0] p1r;
  logic [3:0]  p2v; logic [8:0]  p2t [4]; logic [27:0] p2p [4]; logic [1:0] p2r;

  typedef enum logic [2:0] { IDLE, LOOK, PDE, REQ, RESP, DONE } st_e;
  st_e         st;
  logic        side;                        // 0: data, 1: instruction
  logic [26:0] vpn;
  logic [1:0]  lv;
  logic [43:0] base;
  logic        dead;                        // invalidated while walking
  l2e_t        rd_e [4]; logic [3:0] rd_v;

  assign dt_req_rdy = st == IDLE;
  assign it_req_rdy = st == IDLE && !dt_req_v;
  assign it_fill_v  = st == DONE && side;
  assign dt_fill_v  = st == DONE && !side;
  assign pt_req_v   = st == RESP;
  assign pt_req_pa  = {base[27:0], lv == 2'd2 ? vpn[26:18] : lv == 2'd1 ? vpn[17:9] : vpn[8:0], 3'b0};

  logic pte_bad, pte_leaf;
  always_comb begin
    pte_leaf = pt_rsp_d[1] || pt_rsp_d[3];
    pte_bad  = !pt_rsp_d[0] || (!pt_rsp_d[1] && pt_rsp_d[2]) || pt_rsp_d[63:54] != '0;
    if (pte_leaf) begin
      if (!pt_rsp_d[6]) pte_bad = 1'b1;
      if (lv != 2'd0 && pt_rsp_d[18:10] != '0) pte_bad = 1'b1;
      if (lv == 2'd2 && pt_rsp_d[27:19] != '0) pte_bad = 1'b1;
    end else if (lv == 2'd0 || pt_rsp_d[4] || pt_rsp_d[6] || pt_rsp_d[7]) pte_bad = 1'b1;
  end

  always_ff @(posedge clk) begin
    if (inv) begin dead <= 1'b1; for (int i = 0; i < 256; i++) l2v[i] <= '0; p1v <= '0; p2v <= '0; end
    unique case (st)
      IDLE: if (dt_req_v || it_req_v) begin
        side <= !dt_req_v; vpn <= dt_req_v ? dt_req_vpn : it_req_vpn; dead <= inv; st <= LOOK;
        for (int w = 0; w < 4; w++) rd_e[w] <= l2[dt_req_v ? dt_req_vpn[7:0] : it_req_vpn[7:0]][w];
        rd_v <= l2v[dt_req_v ? dt_req_vpn[7:0] : it_req_vpn[7:0]];
      end
      LOOK: begin
        st <= PDE; fill <= '0; fill.vpn <= vpn;
        for (int w = 0; w < 4; w++) if (rd_v[w] && rd_e[w].tag == vpn[26:8] && !inv && !dead) begin
          fill.v <= 1'b1; fill.ppn <= rd_e[w].ppn; fill.r <= rd_e[w].r; fill.w <= rd_e[w].w; fill.x <= rd_e[w].x; fill.u <= rd_e[w].u; fill.d <= rd_e[w].d;
          st <= DONE;
        end
      end
      PDE: begin
        lv <= 2'd2; base <= root; st <= REQ;
        for (int i = 0; i < 4; i++) if (p2v[i] && p2t[i] == vpn[26:18]) begin lv <= 2'd1; base <= {16'b0, p2p[i]}; end
        for (int i = 0; i < 8; i++) if (p1v[i] && p1t[i] == vpn[26:9])  begin lv <= 2'd0; base <= {16'b0, p1p[i]}; end
      end
      REQ: if (base[43:28] != '0 || !pa_is_ram({base[27:0], 12'b0}) || !pmp_ok(pmp, base[27:0], 2'd1, 1'b1, 1'b0, 1'b0)) begin
        fill.v <= 1'b1; fill.af <= 1'b1; st <= DONE;
      end else st <= RESP;
      RESP: if (pt_rsp_v) begin
        if (pte_bad) begin fill.v <= 1'b1; fill.pf <= 1'b1; st <= DONE; end
        else if (pte_leaf) begin
          fill.v <= 1'b1; fill.lvl <= lv; fill.ppn <= pt_rsp_d[37:10]; fill.af <= pt_rsp_d[53:38] != '0;
          fill.r <= pt_rsp_d[1]; fill.w <= pt_rsp_d[2]; fill.x <= pt_rsp_d[3]; fill.u <= pt_rsp_d[4]; fill.d <= pt_rsp_d[7];
          st <= DONE;
          if (lv == 2'd0 && !dead && !inv && pt_rsp_d[53:38] == '0) begin
            l2[vpn[7:0]][l2rr[vpn[7:0]]] <= '{tag: vpn[26:8], ppn: pt_rsp_d[37:10], r: pt_rsp_d[1], w: pt_rsp_d[2], x: pt_rsp_d[3], u: pt_rsp_d[4], d: pt_rsp_d[7]};
            l2v[vpn[7:0]][l2rr[vpn[7:0]]] <= 1'b1; l2rr[vpn[7:0]] <= l2rr[vpn[7:0]] + 2'd1;
          end
        end else begin
          base <= pt_rsp_d[53:10]; lv <= lv - 2'd1; st <= REQ;
          if (!dead && !inv && pt_rsp_d[53:38] == '0) begin
            if (lv == 2'd2) begin p2v[p2r] <= 1'b1; p2t[p2r] <= vpn[26:18]; p2p[p2r] <= pt_rsp_d[37:10]; p2r <= p2r + 2'd1; end
            else begin p1v[p1r] <= 1'b1; p1t[p1r] <= vpn[26:9]; p1p[p1r] <= pt_rsp_d[37:10]; p1r <= p1r + 3'd1; end
          end
        end
      end
      default: st <= IDLE;
    endcase
    if ((inv || dead) && st != IDLE) fill.v <= 1'b0;
    if (rst) begin
      st <= IDLE; dead <= 1'b0; p1v <= '0; p2v <= '0; p1r <= '0; p2r <= '0; fill <= '0;
      for (int i = 0; i < 256; i++) begin l2v[i] <= '0; l2rr[i] <= '0; end
    end
  end
endmodule
