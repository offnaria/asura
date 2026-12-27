// The four floating-point units side by side, for comparison with Berkeley TestFloat
module fpu_top import asura_pkg::*; (
  input  logic clk, rst,
  input  logic v_fma, v_misc, v_i2f, v_ds,
  input  logic [5:0] op, input logic fmt, w, uns, sqrt, input logic [2:0] rm,
  input  logic [63:0] a, b, c,
  output logic [63:0] r_fma, r_misc, r_i2f, r_ds,
  output logic [4:0]  f_fma, f_misc, f_i2f, f_ds,
  output logic ds_ready, ds_v
);
  fp_fma  u0 (.clk, .v(v_fma), .op, .fmt, .rm, .a, .b, .c, .r(r_fma), .fl(f_fma));
  fp_misc u1 (.clk, .v(v_misc), .op, .fmt, .w, .uns, .rm, .a, .b, .r(r_misc), .fl(f_misc));
  fp_i2f  u2 (.clk, .v(v_i2f), .op, .fmt, .w, .uns, .rm, .a, .r(r_i2f), .fl(f_i2f));
  fp_divsqrt u3 (.clk, .rst, .kill('0), .v(v_ds), .sqrt, .fmt, .rm, .a, .b, .id('0), .pd('0), .ready(ds_ready), .o_v(ds_v), .o_r(r_ds), .o_f(f_ds), .o_id(), .o_pd(), .o_ack(ds_v));
endmodule
