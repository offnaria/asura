// Single-cycle integer unit: RV64I + Zba + Zbb + Zbs + Zicond
module alu import asura_pkg::*; (
  input  logic [5:0]  op,
  input  logic        w,
  input  xlen_t       a, b, link,
  output xlen_t       r
);
  logic [5:0]  sh;
  xlen_t       uw, x, z, sum;
  logic [31:0] a32;
  function automatic logic [6:0] ctz64(input xlen_t v);
    logic [6:0] n; n = 7'd64;
    for (int i = 63; i >= 0; i--) if (v[i]) n = 7'(i);
    return n;
  endfunction
  function automatic xlen_t rev64(input xlen_t v);
    xlen_t o; for (int i = 0; i < 64; i++) o[i] = v[63-i]; return o;
  endfunction
  always_comb begin
    sh  = w ? {1'b0, b[4:0]} : b[5:0];
    uw  = {32'b0, a[31:0]};
    a32 = a[31:0];
    sum = a + b;
    z   = '0;
    unique case (op)
      A_ADD:     x = sum;
      A_SUB:     x = a - b;
      A_SLL:     x = a << sh;
      A_SLT:     x = {63'b0, $signed(a) < $signed(b)};
      A_SLTU:    x = {63'b0, a < b};
      A_XOR:     x = a ^ b;
      A_SRL:     x = w ? uw >> sh : a >> sh;
      A_SRA:     x = w ? {32'b0, $unsigned($signed(a32) >>> sh[4:0])} : $unsigned($signed(a) >>> sh);
      A_OR:      x = a | b;
      A_AND:     x = a & b;
      A_ANDN:    x = a & ~b;
      A_ORN:     x = a | ~b;
      A_XNOR:    x = ~(a ^ b);
      A_MIN:     x = $signed(a) < $signed(b) ? a : b;
      A_MAX:     x = $signed(a) < $signed(b) ? b : a;
      A_MINU:    x = a < b ? a : b;
      A_MAXU:    x = a < b ? b : a;
      A_ROL:     x = w ? {32'b0, (a32 << sh[4:0]) | (a32 >> (5'd0 - sh[4:0]))} : (a << sh) | (a >> (6'd0 - sh));
      A_ROR:     x = w ? {32'b0, (a32 >> sh[4:0]) | (a32 << (5'd0 - sh[4:0]))} : (a >> sh) | (a << (6'd0 - sh));
      A_BCLR:    x = a & ~(64'd1 << b[5:0]);
      A_BEXT:    x = {63'b0, a[b[5:0]]};
      A_BINV:    x = a ^ (64'd1 << b[5:0]);
      A_BSET:    x = a | (64'd1 << b[5:0]);
      A_SH1ADD:  x = {a[62:0], 1'b0} + b;
      A_SH2ADD:  x = {a[61:0], 2'b0} + b;
      A_SH3ADD:  x = {a[60:0], 3'b0} + b;
      A_ADDUW:   x = uw + b;
      A_SH1ADDUW: x = {uw[62:0], 1'b0} + b;
      A_SH2ADDUW: x = {uw[61:0], 2'b0} + b;
      A_SH3ADDUW: x = {uw[60:0], 3'b0} + b;
      A_SLLUW:   x = uw << b[5:0];
      A_CLZ:     begin z = w ? rev64({a[31:0], 32'hFFFF_FFFF}) : rev64(a); x = {57'b0, ctz64(z)}; end
      A_CTZ:     begin z = w ? {32'hFFFF_FFFF, a[31:0]} : a; x = {57'b0, ctz64(z)}; end
      A_CPOP:    x = {57'b0, 7'($countones(w ? uw : a))};
      A_SEXTB:   x = {{56{a[7]}}, a[7:0]};
      A_SEXTH:   x = {{48{a[15]}}, a[15:0]};
      A_ZEXTH:   x = {48'b0, a[15:0]};
      A_ORCB:    for (int i = 0; i < 8; i++) x[i*8 +: 8] = {8{|a[i*8 +: 8]}};
      A_REV8:    for (int i = 0; i < 8; i++) x[i*8 +: 8] = a[(7-i)*8 +: 8];
      A_CZEQ:    x = b == '0 ? '0 : a;
      A_CZNE:    x = b == '0 ? a : '0;
      A_LUI:     x = b;
      A_LINK:    x = link;
      default:   x = '0;
    endcase
    r = w ? {{32{x[31]}}, x[31:0]} : x;
  end
endmodule

// Three-stage pipelined multiplier (integer and carry-less)
module mul import asura_pkg::*; (
  input  logic        clk,
  input  logic        v,
  input  logic [2:0]  op,        // 0 MUL 1 MULH 2 MULHSU 3 MULHU 4 CLMUL 5 CLMULR 6 CLMULH
  input  logic        w,
  input  xlen_t       a, b,
  output xlen_t       r          // valid two cycles after v (in the third stage)
);
  logic         v1;
  logic [2:0]   o1, o2;
  logic         w1, w2;
  xlen_t        a1, b1;
  logic [127:0] p2;
  always_ff @(posedge clk) begin
    v1 <= v;
    if (v) begin o1 <= op; w1 <= w; a1 <= a; b1 <= b; end
    if (v1) begin
      logic [127:0] c;
      c = '0;
      o2 <= o1; w2 <= w1;
      if (o1[2]) begin
        for (int i = 0; i < 64; i++) if (b1[i]) c ^= {64'b0, a1} << i;
        p2 <= c;
      end else
        p2 <= $signed({{64{a1[63] && (o1 == 3'd1 || o1 == 3'd2)}}, a1}) * $signed({{64{b1[63] && o1 == 3'd1}}, b1});
    end
  end
  always_comb unique case (o2)
    3'd0:    r = w2 ? {{32{p2[31]}}, p2[31:0]} : p2[63:0];
    3'd4:    r = p2[63:0];
    3'd5:    r = p2[126:63];
    default: r = p2[127:64];
  endcase
endmodule

// Iterative divider, four quotient bits per cycle with leading-zero skipping
module div import asura_pkg::*; (
  input  logic        clk, rst,
  input  kill_t       kill,
  input  logic        v,
  input  logic [1:0]  op,        // {rem, unsigned}
  input  logic        w,
  input  xlen_t       a, b,
  input  robid_t      id,
  input  preg_t       pd,
  input  logic        pd_v,
  output logic        ready,
  output logic        o_v,
  output xlen_t       o_r,
  output robid_t      o_id,
  output preg_t       o_pd,
  output logic        o_pd_v,
  input  logic        o_ack
);
  typedef enum logic [1:0] { IDLE, NORM, RUN, OUT } st_e;
  st_e         st;
  logic        rem, neg_q, neg_r, ww, bz;
  xlen_t       n, d, q;
  logic [6:0]  cnt;
  // operands of the last finished division: quotient and remainder of the same pair are computed once
  logic        lv, lu, lw; xlen_t la, lb;
  function automatic logic [6:0] clz64(input xlen_t v);
    logic [6:0] c; c = 7'd64;
    for (int i = 0; i < 64; i++) if (v[i]) c = 7'(63 - i);
    return c;
  endfunction
  xlen_t sa, sb;
  always_comb begin
    sa = w ? (op[0] ? {32'b0, a[31:0]} : {{32{a[31]}}, a[31:0]}) : a;
    sb = w ? (op[0] ? {32'b0, b[31:0]} : {{32{b[31]}}, b[31:0]}) : b;
  end
  assign ready = st == IDLE;
  assign o_v   = st == OUT;
  always_comb begin
    xlen_t t;
    t = rem ? (neg_r ? -n : n) : (neg_q ? -q : q);
    o_r = ww ? {{32{t[31]}}, t[31:0]} : t;
  end
  always_ff @(posedge clk) begin
    unique case (st)
      IDLE: if (v) begin
        st <= NORM; rem <= op[1]; ww <= w; o_id <= id; o_pd <= pd; o_pd_v <= pd_v;
        bz <= sb == '0;
        neg_q <= !op[0] && (sa[63] ^ sb[63]) && sb != '0;
        neg_r <= !op[0] && sa[63];
        n <= !op[0] && sa[63] ? -sa : sa;
        d <= !op[0] && sb[63] ? -sb : sb;
        q <= sb == '0 ? '1 : '0;
        la <= sa; lb <= sb; lu <= op[0]; lw <= w; lv <= 1'b0;
        if (lv && la == sa && lb == sb && lu == op[0] && lw == w) begin
          st <= OUT; lv <= 1'b1; n <= n; q <= q; neg_q <= neg_q; neg_r <= neg_r;
        end
      end
      NORM: begin
        // align the divisor under the dividend; cnt = quotient bits to produce
        if (bz || d > n) begin st <= OUT; lv <= 1'b1; end
        else begin
          d <= d << (clz64(d) - clz64(n));
          cnt <= clz64(d) - clz64(n) + 7'd1;
          st <= RUN;
        end
      end
      RUN: begin
        xlen_t nn, dd, qq; logic [6:0] c;
        nn = n; dd = d; qq = q; c = cnt;
        for (int i = 0; i < 4; i++) if (c != 7'd0) begin
          if (nn >= dd) begin nn = nn - dd; qq = {qq[62:0], 1'b1}; end else qq = {qq[62:0], 1'b0};
          dd = dd >> 1; c = c - 7'd1;
        end
        n <= nn; d <= dd; q <= qq; cnt <= c;
        if (c == 7'd0) begin st <= OUT; lv <= 1'b1; end
      end
      OUT: if (o_ack) st <= IDLE;
    endcase
    if (st != IDLE && killed(kill, o_id)) st <= IDLE;
    if (st == IDLE && v && killed(kill, id)) st <= IDLE;
    if (rst) begin st <= IDLE; lv <= 1'b0; end
  end
endmodule
