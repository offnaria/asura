// ============================================================================
//  Floating-point units (IEEE 754 single and double, all rounding modes,
//  subnormals and exception flags in hardware)
//    fp_fma    4-cycle fused multiply-add, also ADD/SUB/MUL
//    fp_misc   2-cycle compare / min / max / sign / classify / conversions
//    fp_i2f    3-cycle integer -> FP conversion and moves
//    fp_divsqrt iterative, four result bits per cycle
// ============================================================================
package fpu_pkg;
  import asura_pkg::*;
  typedef struct packed {
    logic               s, z, inf, nan, snan;
    logic signed [12:0] e;              // unbiased exponent of the leading one
    logic [52:0]        m;              // normalised: m[52] = 1 unless zero
  } fp_t;
  localparam logic [63:0] QNAN_D = 64'h7FF8_0000_0000_0000;
  localparam logic [63:0] QNAN_S = 64'hFFFF_FFFF_7FC0_0000;

  function automatic logic [5:0] lzc53(input logic [52:0] v);
    logic [5:0] n; n = 6'd53;
    for (int i = 0; i < 53; i++) if (v[i]) n = 6'(52 - i);
    return n;
  endfunction
  function automatic logic [6:0] lzc64(input logic [63:0] v);
    logic [6:0] n; n = 7'd64;
    for (int i = 0; i < 64; i++) if (v[i]) n = 7'(63 - i);
    return n;
  endfunction

  function automatic fp_t unpack(input logic [63:0] x, input logic d);
    fp_t r; logic [5:0] lz; logic [10:0] ex; logic [51:0] fr; logic box;
    r = '0; box = d || x[63:32] == '1;
    if (d) begin r.s = x[63]; ex = x[62:52]; fr = x[51:0]; end
    else   begin r.s = x[31]; ex = {3'b0, x[30:23]}; fr = {x[22:0], 29'b0}; end
    if (!box) begin r.s = 1'b0; r.nan = 1'b1; end
    else if (ex == (d ? 11'd2047 : 11'd255)) begin
      r.inf = fr == '0; r.nan = fr != '0; r.snan = fr != '0 && !fr[51];
    end else if (ex == '0) begin
      r.z = fr == '0;
      lz = lzc53({1'b0, fr});
      r.m = {1'b0, fr} << lz;
      r.e = (d ? -13'sd1022 : -13'sd126) - $signed({7'b0, lz});
    end else begin
      r.m = {1'b1, fr};
      r.e = $signed({2'b0, ex}) - (d ? 13'sd1023 : 13'sd127);
    end
    return r;
  endfunction

  function automatic logic rnd_up(input logic [2:0] rm, input logic s, input logic lsb, input logic r, input logic k);
    unique case (rm)
      3'd0:    return r && (k || lsb);
      3'd1:    return 1'b0;
      3'd2:    return s && (r || k);
      3'd3:    return !s && (r || k);
      default: return r;
    endcase
  endfunction

  // round a normalised magnitude (n[63] = 1) with leading-one exponent e; returns {flags, value}
  function automatic logic [68:0] round_pack(input logic s, input logic signed [13:0] e, input logic [63:0] n, input logic k0,
                                             input logic d, input logic [2:0] rm);
    logic signed [13:0] emin, dsh; logic [63:0] m; logic k, up, upu, r, st, tiny, nx, of; logic [12:0] be; logic [64:0] pk; logic [63:0] v; logic [4:0] f;
    logic [52:0] md; logic [23:0] ms; logic [12:0] sh;
    emin = d ? -14'sd1022 : -14'sd126;
    m = n; k = k0;
    // rounding as if the exponent were unbounded, only to decide tininess
    if (d) upu = rnd_up(rm, s, n[11], n[10], |n[9:0] | k0) && (&n[63:11]);
    else   upu = rnd_up(rm, s, n[40], n[39], |n[38:0] | k0) && (&n[63:40]);
    tiny = e < emin && !(e == emin - 14'sd1 && upu);
    dsh = emin - e; sh = 13'(dsh);
    if (e < emin) begin
      if (dsh > 14'sd63) begin m = '0; k = 1'b1; end
      else begin k = k0 || ((n & ((64'd1 << sh[5:0]) - 64'd1)) != '0); m = n >> sh[5:0]; end
      be = '0;
    end else be = 13'(e + (d ? 14'sd1023 : 14'sd127));
    f = '0; of = 1'b0;
    if (d) begin
      md = m[63:11]; r = m[10]; st = |m[9:0] | k; up = rnd_up(rm, s, md[0], r, st);
      pk = {1'b0, 1'b0, be[10:0], md[51:0]} + 65'(up);
      nx = r | st;
      if (e < emin) pk = {12'b0, md} + 65'(up);
      of = !(e < emin) && (be >= 13'd2047 || pk[62:52] == 11'd2047);
      v = {s, pk[62:0]};
      if (of) v = (rm == 3'd1 || (rm == 3'd2 && !s) || (rm == 3'd3 && s)) ? {s, 63'h7FEF_FFFF_FFFF_FFFF} : {s, 63'h7FF0_0000_0000_0000};
    end else begin
      ms = m[63:40]; r = m[39]; st = |m[38:0] | k; up = rnd_up(rm, s, ms[0], r, st);
      pk = {33'b0, 1'b0, be[7:0], ms[22:0]} + 65'(up);
      nx = r | st;
      if (e < emin) pk = {41'b0, ms} + 65'(up);
      of = !(e < emin) && (be >= 13'd255 || pk[30:23] == 8'd255);
      v = {32'hFFFF_FFFF, s, pk[30:0]};
      if (of) v = (rm == 3'd1 || (rm == 3'd2 && !s) || (rm == 3'd3 && s)) ? {32'hFFFF_FFFF, s, 31'h7F7F_FFFF} : {32'hFFFF_FFFF, s, 31'h7F80_0000};
    end
    f[0] = nx || of; f[1] = tiny && nx; f[2] = of;
    return {f, v};
  endfunction
endpackage

module fp_fma import asura_pkg::*, fpu_pkg::*; (
  input  logic        clk,
  input  logic        v,
  input  logic [5:0]  op,
  input  logic        fmt,
  input  logic [2:0]  rm,
  input  xlen_t       a, b, c,
  output xlen_t       r,                   // valid three cycles after v (combinational end of the fourth stage)
  output logic [4:0]  fl
);
  logic        v1, v2, v3;
  // stage 1 -> 2
  fp_t         xa, xb, xc;
  logic        ps1, cs1, fmt1, fmt2, fmt3; logic [2:0] rm1, rm2, rm3;
  // stage 2 -> 3
  logic [105:0] p2; logic [161:0] al2; logic sub2, ps2, cs2, sp2, sp3; logic [68:0] sv2, sv3;
  logic signed [13:0] e2, e3;
  // stage 3 -> 4
  logic [162:0] n3; logic z3, s3;
  always_ff @(posedge clk) begin
    v1 <= v; v2 <= v1; v3 <= v2;
    if (v) begin
      fp_t ta, tb, tc;
      ta = unpack(a, fmt); tb = unpack(b, fmt); tc = unpack(c, fmt);
      if (op == F_ADD || op == F_SUB) begin tc = tb; tb = '0; tb.m = 53'h10_0000_0000_0000; end
      xa <= ta; xb <= tb;
      ps1 <= ta.s ^ tb.s ^ (op == F_NMSUB || op == F_NMADD);
      cs1 <= tc.s ^ (op == F_MSUB || op == F_NMADD || op == F_SUB);
      if (op == F_MUL) begin tc = '0; tc.z = 1'b1; cs1 <= ta.s ^ tb.s; end
      xc <= tc; fmt1 <= fmt; rm1 <= rm;
    end
    if (v1) begin
      logic signed [13:0] ep, ec, d; logic pz, bad, anynan; logic [215:0] w; logic [7:0] ds;
      pz = xa.z || xb.z;
      p2 <= xa.m * xb.m;
      ep = 14'(xa.e) + 14'(xb.e) - 14'sd104; ec = 14'(xc.e) - 14'sd52;
      d = ep + 14'sd108 - ec;
      if (pz || d < 0) begin d = '0; e2 <= ec - 14'sd109; end else e2 <= ep - 14'sd1;
      if (xc.z && !pz) begin d = 14'sd162; e2 <= ep - 14'sd1; end
      ds = d > 14'sd162 ? 8'd162 : d[7:0];
      w = {xc.m, 163'b0} >> ds;                                       // [215:55] aligned addend, below: shifted out
      al2 <= {w[215:55], |w[54:0]};
      sub2 <= ps1 ^ cs1; ps2 <= ps1; cs2 <= cs1; fmt2 <= fmt1; rm2 <= rm1;
      // special operands
      anynan = xa.nan || xb.nan || xc.nan;
      bad = xa.snan || xb.snan || xc.snan || (xa.inf && xb.z) || (xb.inf && xa.z) ||
            ((xa.inf || xb.inf) && !anynan && xc.inf && (ps1 ^ cs1));
      sp2 <= anynan || bad || xa.inf || xb.inf || xc.inf;
      if (anynan || bad) sv2 <= {bad, 4'b0, fmt1 ? QNAN_D : QNAN_S};
      else begin
        logic s; s = (xa.inf || xb.inf) ? ps1 : cs1;
        sv2 <= {5'b0, fmt1 ? {s, 63'h7FF0_0000_0000_0000} : {32'hFFFF_FFFF, s, 31'h7F80_0000}};
      end
    end
    if (v2) begin
      logic [163:0] x, y, t; logic neg; logic [162:0] mag; logic [7:0] lz;
      x = {57'b0, p2, 1'b0}; y = {2'b0, al2};
      t = sub2 ? x - y : x + y;
      neg = sub2 && t[163];
      if (neg) t = -t;
      mag = t[162:0];
      lz = 8'd163; for (int i = 0; i < 163; i++) if (mag[i]) lz = 8'(162 - i);
      n3 <= mag << lz; z3 <= mag == '0;
      s3 <= mag == '0 ? (sub2 ? rm2 == 3'd2 : ps2) : neg ? cs2 : ps2;
      e3 <= e2 + 14'sd162 - $signed({6'b0, lz});
      sp3 <= sp2; sv3 <= sv2; fmt3 <= fmt2; rm3 <= rm2;
    end
  end
  always_comb begin
    r = '0; fl = '0;
    if (v3) begin
      if (sp3) {fl, r} = sv3;
      else if (z3) r = fmt3 ? {s3, 63'b0} : {32'hFFFF_FFFF, s3, 31'b0};
      else {fl, r} = round_pack(s3, e3, n3[162:99], |n3[98:0], fmt3, rm3);
    end
  end
endmodule

module fp_misc import asura_pkg::*, fpu_pkg::*; (
  input  logic        clk,
  input  logic        v,
  input  logic [5:0]  op,
  input  logic        fmt, w, uns,
  input  logic [2:0]  rm,
  input  xlen_t       a, b,
  output xlen_t       r,                   // valid one cycle after v (second stage)
  output logic [4:0]  fl
);
  function automatic logic lt(input fp_t x, input fp_t y, input logic [63:0] ra, input logic [63:0] rb);  // both numeric
    if (x.z && y.z) return 1'b0;
    if (x.s != y.s) return x.s;
    return x.s ? ra > rb : ra < rb;
  endfunction
  always_ff @(posedge clk) if (v) begin
    fp_t x, y; logic [63:0] ra, rb, i; logic [127:0] g; logic [4:0] f; logic l, eq, k, rd, up, nv; logic [64:0] q; logic signed [12:0] sh;
    logic [9:0] cl; logic [68:0] rp; logic subn;
    x = unpack(a, fmt); y = unpack(b, fmt); f = '0; r <= '0;
    ra = fmt ? a : {32'b0, a[31:0]}; rb = fmt ? b : {32'b0, b[31:0]};
    ra = fmt ? {1'b0, a[62:0]} : {33'b0, a[30:0]}; rb = fmt ? {1'b0, b[62:0]} : {33'b0, b[30:0]};
    l = lt(x, y, ra, rb); eq = (x.z && y.z) || (x.s == y.s && ra == rb);
    subn = !x.z && !x.inf && !x.nan && (fmt ? a[62:52] == '0 : a[30:23] == '0);
    unique case (op)
      F_SGNJ, F_SGNJN, F_SGNJX: begin
        logic [63:0] p, s; logic sg;
        p = fmt || a[63:32] == '1 ? a : QNAN_S; s = fmt || b[63:32] == '1 ? b : QNAN_S;
        sg = fmt ? s[63] : s[31];
        if (op == F_SGNJN) sg = !sg;
        if (op == F_SGNJX) sg = sg ^ (fmt ? p[63] : p[31]);
        r <= fmt ? {sg, p[62:0]} : {32'hFFFF_FFFF, sg, p[30:0]};
      end
      F_MIN, F_MAX: begin
        logic pick;                                         // 1: take a
        f[4] = x.snan || y.snan;
        l = lt(x, y, ra, rb) || (x.z && y.z && x.s && !y.s);
        pick = y.nan || (!x.nan && (l ^ (op == F_MAX)));
        if (x.nan && y.nan) r <= fmt ? QNAN_D : QNAN_S;
        else r <= pick ? a : b;
      end
      F_EQ: begin f[4] = x.snan || y.snan; r <= {63'b0, eq && !x.nan && !y.nan}; end
      F_LT: begin f[4] = x.nan || y.nan; r <= {63'b0, l && !x.nan && !y.nan}; end
      F_LE: begin f[4] = x.nan || y.nan; r <= {63'b0, (l || eq) && !x.nan && !y.nan}; end
      F_CLASS: begin
        cl = '0;
        if (x.nan) begin cl[8] = x.snan; cl[9] = !x.snan; end
        else if (x.inf) begin cl[0] = x.s; cl[7] = !x.s; end
        else if (x.z) begin cl[3] = x.s; cl[4] = !x.s; end
        else if (subn) begin cl[2] = x.s; cl[5] = !x.s; end
        else begin cl[1] = x.s; cl[6] = !x.s; end
        r <= {54'b0, cl};
      end
      F_MVXF: r <= fmt ? a : {{32{a[31]}}, a[31:0]};
      F_F2F: begin                                          // fmt = destination format
        x = unpack(a, !fmt);
        if (x.nan) begin f[4] = x.snan; r <= fmt ? QNAN_D : QNAN_S; end
        else if (x.inf) r <= fmt ? {x.s, 63'h7FF0_0000_0000_0000} : {32'hFFFF_FFFF, x.s, 31'h7F80_0000};
        else if (x.z) r <= fmt ? {x.s, 63'b0} : {32'hFFFF_FFFF, x.s, 31'b0};
        else begin rp = round_pack(x.s, 14'(x.e), {x.m, 11'b0}, 1'b0, fmt, rm); f = rp[68:64]; r <= rp[63:0]; end
      end
      default: begin                                        // F_F2I
        g = {64'b0, x.m, 11'b0}; sh = x.e + 13'sd1; k = 1'b0; nv = 1'b0;
        if (x.z) g = '0;
        else if (sh >= 0) g = sh > 13'sd64 ? '0 : g << sh[6:0];
        else if (sh < -13'sd64) begin g = '0; k = 1'b1; end
        else begin k = (g & ((128'd1 << 7'(-sh)) - 128'd1)) != '0; g = g >> 7'(-sh); end
        rd = g[63]; k = k || g[62:0] != '0;
        up = rnd_up(rm, x.s, g[64], rd, k);
        q = {1'b0, g[127:64]} + 65'(up);
        i = x.s ? -q[63:0] : q[63:0];
        if (x.nan || x.inf || (!x.z && x.e > 13'sd63)) nv = 1'b1;
        else if (w) nv = uns ? (x.s ? q != '0 : q > 65'hFFFF_FFFF) : (x.s ? q > 65'h8000_0000 : q > 65'h7FFF_FFFF);
        else        nv = uns ? (x.s ? q != '0 : q[64]) : (x.s ? q > 65'h0_8000_0000_0000_0000 : q > 65'h0_7FFF_FFFF_FFFF_FFFF);
        if (nv) begin
          f[4] = 1'b1;
          if (x.s && !x.nan) i = uns ? '0 : w ? 64'hFFFF_FFFF_8000_0000 : 64'h8000_0000_0000_0000;
          else               i = uns ? '1 : w ? 64'h0000_0000_7FFF_FFFF : 64'h7FFF_FFFF_FFFF_FFFF;
        end else f[0] = rd || k;
        r <= w ? {{32{i[31]}}, i[31:0]} : i;
      end
    endcase
    fl <= f;
  end
endmodule

module fp_i2f import asura_pkg::*, fpu_pkg::*; (
  input  logic        clk,
  input  logic        v,
  input  logic [5:0]  op,
  input  logic        fmt, w, uns,
  input  logic [2:0]  rm,
  input  xlen_t       a,
  output xlen_t       r,                   // valid two cycles after v
  output logic [4:0]  fl
);
  logic v1, mv1, s1, z1, f1; logic [63:0] n1, a1; logic [6:0] lz1; logic [2:0] rm1;
  always_ff @(posedge clk) begin
    v1 <= v;
    if (v) begin
      logic [63:0] x; logic s;
      x = w ? (uns ? {32'b0, a[31:0]} : {{32{a[31]}}, a[31:0]}) : a;
      s = !uns && x[63];
      if (s) x = -x;
      mv1 <= op == F_MVFX; a1 <= a; s1 <= s; z1 <= x == '0; f1 <= fmt; rm1 <= rm;
      lz1 <= lzc64(x); n1 <= x << 6'(lzc64(x));
    end
    if (v1) begin
      if (mv1) begin r <= f1 ? a1 : {32'hFFFF_FFFF, a1[31:0]}; fl <= '0; end
      else if (z1) begin r <= f1 ? '0 : 64'hFFFF_FFFF_0000_0000; fl <= '0; end
      else {fl, r} <= round_pack(s1, 14'sd63 - $signed({7'b0, lz1}), n1, 1'b0, f1, rm1);
    end
  end
endmodule

module fp_divsqrt import asura_pkg::*, fpu_pkg::*; (
  input  logic        clk, rst,
  input  kill_t       kill,
  input  logic        v,
  input  logic        sqrt, fmt,
  input  logic [2:0]  rm,
  input  xlen_t       a, b,
  input  robid_t      id,
  input  preg_t       pd,
  output logic        ready,
  output logic        o_v,
  output xlen_t       o_r,
  output logic [4:0]  o_f,
  output robid_t      o_id,
  output preg_t       o_pd,
  input  logic        o_ack
);
  typedef enum logic [1:0] { IDLE, RUN, RND, OUT } st_e;
  st_e         st;
  logic        sq, f, s; logic [2:0] m;
  logic signed [13:0] e;
  logic [4:0]  n;                          // iterations left (four digits each)
  logic [59:0] rem; logic [55:0] q; logic [52:0] d; logic [111:0] rad;
  assign ready = st == IDLE;
  assign o_v   = st == OUT;
  always_ff @(posedge clk) begin
    unique case (st)
      IDLE: if (v) begin
        fp_t x, y; logic nv, dz; logic [63:0] sp; logic isp; logic sg; logic signed [12:0] eh;
        x = unpack(a, fmt); y = unpack(b, fmt); nv = 1'b0; dz = 1'b0; isp = 1'b0; sp = '0; eh = '0;
        o_id <= id; o_pd <= pd; sq <= sqrt; f <= fmt; m <= rm; sg = sqrt ? x.s : x.s ^ y.s; s <= sg;
        n <= fmt ? 5'd14 : 5'd7; q <= '0;
        if (sqrt) begin
          nv = x.snan || (x.s && !x.z && !x.nan);
          if (x.nan || nv)       begin isp = 1'b1; sp = fmt ? QNAN_D : QNAN_S; end
          else if (x.inf || x.z) begin isp = 1'b1; sp = a; end
          eh = x.e >>> 1;
          e <= 14'(eh);
          rad <= x.e[0] ? {x.m, 59'b0} : {1'b0, x.m, 58'b0};
          rem <= '0;
        end else begin
          nv = x.snan || y.snan || (x.inf && y.inf) || (x.z && y.z);
          dz = y.z && !x.z && !x.nan && !x.inf;
          if (x.nan || y.nan || nv) begin isp = 1'b1; sp = fmt ? QNAN_D : QNAN_S; end
          else if (x.inf || y.z)    begin isp = 1'b1; sp = fmt ? {sg, 63'h7FF0_0000_0000_0000} : {32'hFFFF_FFFF, sg, 31'h7F80_0000}; end
          else if (x.z || y.inf)    begin isp = 1'b1; sp = fmt ? {sg, 63'b0} : {32'hFFFF_FFFF, sg, 31'b0}; end
          e <= 14'(x.e) - 14'(y.e);
          rem <= {7'b0, x.m}; d <= y.m;
        end
        o_r <= sp; o_f <= {nv, dz, 3'b0};
        st <= isp ? OUT : RUN;
      end
      RUN: begin
        logic [59:0] r, t; logic [55:0] qq; logic [111:0] ra;
        r = rem; qq = q; ra = rad; t = '0;
        for (int i = 0; i < 4; i++) begin
          if (sq) begin
            r = {r[57:0], ra[111:110]}; ra = ra << 2;
            t = {2'b0, qq, 2'b01};
            if (r >= t) begin r = r - t; qq = {qq[54:0], 1'b1}; end else qq = {qq[54:0], 1'b0};
          end else begin
            if (r >= {7'b0, d}) begin r = r - {7'b0, d}; qq = {qq[54:0], 1'b1}; end else qq = {qq[54:0], 1'b0};
            r = r << 1;
          end
        end
        rem <= r; q <= qq; rad <= ra; n <= n - 5'd1;
        if (n == 5'd1) st <= RND;
      end
      RND: begin
        logic [63:0] x; logic signed [13:0] ee;
        x = f ? {q, 8'b0} : {q[27:0], 36'b0}; ee = e;
        if (!x[63]) begin x = x << 1; ee = ee - 14'sd1; end
        {o_f, o_r} <= round_pack(s && !sq, ee, x, rem != '0, f, m);
        st <= OUT;
      end
      default: if (o_ack) st <= IDLE;
    endcase
    if (st != IDLE && killed(kill, o_id)) st <= IDLE;
    if (st == IDLE && v && killed(kill, id)) st <= IDLE;
    if (rst) st <= IDLE;
  end
endmodule
