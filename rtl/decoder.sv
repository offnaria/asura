// Instruction decoder: RV64GC + Zba/Zbb/Zbc/Zbs/Zcb/Zicond + privileged instructions
module decoder import asura_pkg::*; (
  input  logic [31:0] raw,
  input  logic        wide,
  input  logic        fs_off,      // mstatus.FS == 0: FP instructions are illegal
  input  logic [2:0]  frm,         // dynamic rounding mode (used only to detect reserved values)
  output dec_t        d
);
  logic [32:0] ex;
  logic [31:0] i;
  logic [6:0]  op, f7;
  logic [2:0]  f3;
  logic [5:0]  f6;
  logic [31:0] immI, immS, immB, immU, immJ;
  logic        fpill, rmill;

  always_comb begin
    ex   = wide ? {1'b0, raw} : rvc_expand(raw[15:0]);
    i    = ex[31:0];
    op   = i[6:0]; f3 = i[14:12]; f7 = i[31:25]; f6 = i[31:26];
    immI = {{20{i[31]}}, i[31:20]};
    immS = {{20{i[31]}}, i[31:25], i[11:7]};
    immB = {{20{i[31]}}, i[7], i[30:25], i[11:8], 1'b0};
    immU = {i[31:12], 12'b0};
    immJ = {{12{i[31]}}, i[19:12], i[20], i[30:21], 1'b0};

    d = '0;
    d.fu  = FU_NONE;
    d.rs1 = i[19:15]; d.rs2 = i[24:20]; d.rs3 = i[31:27]; d.rd = i[11:7];
    d.rm  = f3;
    d.fmt = i[25];
    d.imm = immI;
    d.ill = ex[32];
    rmill = f3 == 3'd5 || f3 == 3'd6 || (f3 == 3'd7 && frm > 3'd4);
    fpill = fs_off || i[26:25] > 2'd1;

    unique case (op)
      7'h37: begin d.fu = FU_ALU; d.op = A_LUI; d.use_imm = 1'b1; d.imm = immU; d.ird_v = 1'b1; end
      7'h17: begin d.fu = FU_ALU; d.op = A_ADD; d.use_imm = 1'b1; d.use_pc = 1'b1; d.imm = immU; d.ird_v = 1'b1; end
      7'h6F: begin   // JAL: resolved in the front end, only the link value remains
        d.fu = i[11:7] == 5'd0 ? FU_NONE : FU_ALU; d.op = A_LINK; d.use_pc = 1'b1; d.imm = immJ; d.ird_v = 1'b1;
      end
      7'h67: begin d.fu = FU_BR; d.op = 6'd8; d.i1_v = 1'b1; d.ird_v = 1'b1; d.use_imm = 1'b1; if (f3 != 3'd0) d.ill = 1'b1; end
      7'h63: begin d.fu = FU_BR; d.op = {3'b0, f3}; d.i1_v = 1'b1; d.i2_v = 1'b1; d.imm = immB; if (f3[2:1] == 2'b01) d.ill = 1'b1; end
      7'h03: begin d.fu = FU_LD; d.i1_v = 1'b1; d.ird_v = 1'b1; d.sz = f3[1:0]; d.uns = f3[2]; if (f3 == 3'd7) d.ill = 1'b1; end
      7'h23: begin d.fu = FU_ST; d.i1_v = 1'b1; d.i2_v = 1'b1; d.sz = f3[1:0]; d.imm = immS; if (f3[2]) d.ill = 1'b1; end
      7'h13: begin
        d.fu = FU_ALU; d.i1_v = 1'b1; d.ird_v = 1'b1; d.use_imm = 1'b1;
        unique case (f3)
          3'd0: begin d.op = A_ADD; d.mv = i[31:20] == 12'd0; end
          3'd2: d.op = A_SLT;
          3'd3: d.op = A_SLTU;
          3'd4: d.op = A_XOR;
          3'd6: d.op = A_OR;
          3'd7: d.op = A_AND;
          3'd1: begin
            unique case (f6)
              6'h00: d.op = A_SLL;
              6'h0A: d.op = A_BSET;
              6'h12: d.op = A_BCLR;
              6'h1A: d.op = A_BINV;
              6'h18: unique case (i[25:20])
                       6'h00: d.op = A_CLZ;
                       6'h01: d.op = A_CTZ;
                       6'h02: d.op = A_CPOP;
                       6'h04: d.op = A_SEXTB;
                       6'h05: d.op = A_SEXTH;
                       default: d.ill = 1'b1;
                     endcase
              default: d.ill = 1'b1;
            endcase
          end
          default: begin
            unique case (f6)
              6'h00: d.op = A_SRL;
              6'h10: d.op = A_SRA;
              6'h12: d.op = A_BEXT;
              6'h18: d.op = A_ROR;
              6'h0A: begin d.op = A_ORCB; if (i[25:20] != 6'h07) d.ill = 1'b1; end
              6'h1A: begin d.op = A_REV8; if (i[25:20] != 6'h38) d.ill = 1'b1; end
              default: d.ill = 1'b1;
            endcase
          end
        endcase
      end
      7'h1B: begin
        d.fu = FU_ALU; d.i1_v = 1'b1; d.ird_v = 1'b1; d.use_imm = 1'b1; d.w = 1'b1;
        unique case (f3)
          3'd0: d.op = A_ADD;
          3'd1: if (f7 == 7'h00) d.op = A_SLL;
                else if (f6 == 6'h02) begin d.op = A_SLLUW; d.w = 1'b0; end
                else if (f7 == 7'h30) begin
                  unique case (i[24:20])
                    5'd0: d.op = A_CLZ;
                    5'd1: d.op = A_CTZ;
                    5'd2: d.op = A_CPOP;
                    default: d.ill = 1'b1;
                  endcase
                end else d.ill = 1'b1;
          3'd5: unique case (f7)
                  7'h00: d.op = A_SRL;
                  7'h20: d.op = A_SRA;
                  7'h30: d.op = A_ROR;
                  default: d.ill = 1'b1;
                endcase
          default: d.ill = 1'b1;
        endcase
      end
      7'h33: begin
        d.fu = FU_ALU; d.i1_v = 1'b1; d.i2_v = 1'b1; d.ird_v = 1'b1;
        unique case ({f7, f3})
          {7'h00, 3'd0}: begin d.op = A_ADD; if (i[19:15] == 5'd0) begin d.mv = 1'b1; d.rs1 = i[24:20]; d.rs2 = 5'd0; end else if (i[24:20] == 5'd0) d.mv = 1'b1; end
          {7'h20, 3'd0}: d.op = A_SUB;
          {7'h00, 3'd1}: d.op = A_SLL;
          {7'h00, 3'd2}: d.op = A_SLT;
          {7'h00, 3'd3}: d.op = A_SLTU;
          {7'h00, 3'd4}: d.op = A_XOR;
          {7'h00, 3'd5}: d.op = A_SRL;
          {7'h20, 3'd5}: d.op = A_SRA;
          {7'h00, 3'd6}: d.op = A_OR;
          {7'h00, 3'd7}: d.op = A_AND;
          {7'h20, 3'd7}: d.op = A_ANDN;
          {7'h20, 3'd6}: d.op = A_ORN;
          {7'h20, 3'd4}: d.op = A_XNOR;
          {7'h01, 3'd0}, {7'h01, 3'd1}, {7'h01, 3'd2}, {7'h01, 3'd3}: begin d.fu = FU_MUL; d.op = {4'b0, f3[1:0]}; end
          {7'h01, 3'd4}, {7'h01, 3'd5}, {7'h01, 3'd6}, {7'h01, 3'd7}: begin d.fu = FU_DIV; d.op = {4'b0, f3[1:0]}; end
          {7'h05, 3'd1}: begin d.fu = FU_MUL; d.op = 6'd4; end
          {7'h05, 3'd2}: begin d.fu = FU_MUL; d.op = 6'd5; end
          {7'h05, 3'd3}: begin d.fu = FU_MUL; d.op = 6'd6; end
          {7'h05, 3'd4}: d.op = A_MIN;
          {7'h05, 3'd5}: d.op = A_MINU;
          {7'h05, 3'd6}: d.op = A_MAX;
          {7'h05, 3'd7}: d.op = A_MAXU;
          {7'h07, 3'd5}: d.op = A_CZEQ;
          {7'h07, 3'd7}: d.op = A_CZNE;
          {7'h10, 3'd2}: d.op = A_SH1ADD;
          {7'h10, 3'd4}: d.op = A_SH2ADD;
          {7'h10, 3'd6}: d.op = A_SH3ADD;
          {7'h30, 3'd1}: d.op = A_ROL;
          {7'h30, 3'd5}: d.op = A_ROR;
          {7'h24, 3'd1}: d.op = A_BCLR;
          {7'h24, 3'd5}: d.op = A_BEXT;
          {7'h34, 3'd1}: d.op = A_BINV;
          {7'h14, 3'd1}: d.op = A_BSET;
          default: d.ill = 1'b1;
        endcase
      end
      7'h3B: begin
        d.fu = FU_ALU; d.i1_v = 1'b1; d.i2_v = 1'b1; d.ird_v = 1'b1; d.w = 1'b1;
        unique case ({f7, f3})
          {7'h00, 3'd0}: d.op = A_ADD;
          {7'h20, 3'd0}: d.op = A_SUB;
          {7'h00, 3'd1}: d.op = A_SLL;
          {7'h00, 3'd5}: d.op = A_SRL;
          {7'h20, 3'd5}: d.op = A_SRA;
          {7'h01, 3'd0}: begin d.fu = FU_MUL; d.op = 6'd0; end
          {7'h01, 3'd4}, {7'h01, 3'd5}, {7'h01, 3'd6}, {7'h01, 3'd7}: begin d.fu = FU_DIV; d.op = {4'b0, f3[1:0]}; end
          {7'h04, 3'd0}: begin d.op = A_ADDUW; d.w = 1'b0; if (i[24:20] == 5'd0) begin d.use_imm = 1'b1; d.imm = '0; end end
          {7'h04, 3'd4}: begin d.op = A_ZEXTH; d.w = 1'b0; d.use_imm = 1'b1; d.imm = '0; if (i[24:20] != 5'd0) d.ill = 1'b1; end
          {7'h10, 3'd2}: begin d.op = A_SH1ADDUW; d.w = 1'b0; end
          {7'h10, 3'd4}: begin d.op = A_SH2ADDUW; d.w = 1'b0; end
          {7'h10, 3'd6}: begin d.op = A_SH3ADDUW; d.w = 1'b0; end
          {7'h30, 3'd1}: d.op = A_ROL;
          {7'h30, 3'd5}: d.op = A_ROR;
          default: d.ill = 1'b1;
        endcase
      end
      7'h0F: begin
        d.serial = 1'b1; d.fu = FU_SYS;
        if (f3 == 3'd0) begin
          d.op = S_FENCE;
          // ordering between ordinary memory accesses is implied on a single hart; only fences that name device I/O drain the machine
          if (!(i[27] || i[26] || i[23] || i[22])) begin d.serial = 1'b0; d.fu = FU_NONE; end
        end else if (f3 == 3'd1) d.op = S_FENCEI; else d.ill = 1'b1;
      end
      7'h2F: begin
        d.fu = FU_AMO; d.op = {1'b0, i[31:27]}; d.sz = f3[1:0]; d.i1_v = 1'b1; d.i2_v = 1'b1; d.ird_v = 1'b1; d.imm = 32'd0;
        if (f3 != 3'd2 && f3 != 3'd3) d.ill = 1'b1;
        unique case (i[31:27])
          5'h02: begin if (i[24:20] != 5'd0) d.ill = 1'b1; d.i2_v = 1'b0; end
          5'h03, 5'h00, 5'h01, 5'h04, 5'h08, 5'h0C, 5'h10, 5'h14, 5'h18, 5'h1C: ;
          default: d.ill = 1'b1;
        endcase
      end
      7'h73: begin
        d.fu = FU_SYS; d.serial = 1'b1;
        if (f3 == 3'd0) begin
          if (i[11:7] != 5'd0) d.ill = 1'b1;
          if (f7 == 7'h09) d.op = S_SFENCE;
          else begin
            if (i[19:15] != 5'd0) d.ill = 1'b1;
            unique case (i[31:20])
              12'h000: begin d.ecall = 1'b1; d.fu = FU_NONE; d.serial = 1'b0; end
              12'h001: begin d.ebreak = 1'b1; d.fu = FU_NONE; d.serial = 1'b0; end
              12'h102: d.op = S_SRET;
              12'h302: d.op = S_MRET;
              12'h105: d.op = S_WFI;
              default: d.ill = 1'b1;
            endcase
          end
        end else begin
          d.serial = 1'b0; d.csr = 1'b1;
          d.ird_v = 1'b1; d.i1_v = !f3[2]; d.use_imm = f3[2]; d.imm = {i[31:20], 15'b0, i[19:15]};
          unique case (f3[1:0])
            2'd1: d.op = S_CSRRW;
            2'd2: d.op = S_CSRRS;
            2'd3: d.op = S_CSRRC;
            default: d.ill = 1'b1;
          endcase
        end
      end
      7'h07: begin
        d.fu = FU_LD; d.i1_v = 1'b1; d.frd_v = 1'b1; d.sz = f3[1:0]; d.uns = 1'b1;
        if ((f3 != 3'd2 && f3 != 3'd3) || fs_off) d.ill = 1'b1;
      end
      7'h27: begin
        d.fu = FU_ST; d.i1_v = 1'b1; d.f2_v = 1'b1; d.sz = f3[1:0]; d.imm = immS;
        if ((f3 != 3'd2 && f3 != 3'd3) || fs_off) d.ill = 1'b1;
      end
      7'h43, 7'h47, 7'h4B, 7'h4F: begin
        d.fu = FU_FMA; d.f1_v = 1'b1; d.f2_v = 1'b1; d.f3_v = 1'b1; d.frd_v = 1'b1;
        d.op = op[3:2] == 2'b00 ? F_MADD : op[3:2] == 2'b01 ? F_MSUB : op[3:2] == 2'b10 ? F_NMSUB : F_NMADD;
        if (fpill || rmill) d.ill = 1'b1;
      end
      7'h53: begin
        d.f1_v = 1'b1; d.frd_v = 1'b1; d.fu = FU_FMISC;
        if (fpill) d.ill = 1'b1;
        unique case (f7[6:2])
          5'h00: begin d.fu = FU_FMA; d.op = F_ADD; d.f2_v = 1'b1; if (rmill) d.ill = 1'b1; end
          5'h01: begin d.fu = FU_FMA; d.op = F_SUB; d.f2_v = 1'b1; if (rmill) d.ill = 1'b1; end
          5'h02: begin d.fu = FU_FMA; d.op = F_MUL; d.f2_v = 1'b1; if (rmill) d.ill = 1'b1; end
          5'h03: begin d.fu = FU_FDIV; d.op = F_DIV; d.f2_v = 1'b1; if (rmill) d.ill = 1'b1; end
          5'h0B: begin d.fu = FU_FDIV; d.op = F_SQRT; if (rmill || i[24:20] != 5'd0) d.ill = 1'b1; end
          5'h04: begin
            d.f2_v = 1'b1; d.op = f3[1] ? F_SGNJX : f3[0] ? F_SGNJN : F_SGNJ;
            d.mv = f3 == 3'd0 && i[19:15] == i[24:20] && i[25];
            if (f3 > 3'd2) d.ill = 1'b1;
          end
          5'h05: begin d.f2_v = 1'b1; d.op = f3[0] ? F_MAX : F_MIN; if (f3 > 3'd1) d.ill = 1'b1; end
          5'h08: begin d.op = F_F2F; if (rmill || i[24:20] != {4'b0, ~i[25]}) d.ill = 1'b1; end
          5'h14: begin
            d.f2_v = 1'b1; d.frd_v = 1'b0; d.ird_v = 1'b1; d.op = f3[1] ? F_EQ : f3[0] ? F_LT : F_LE;
            if (f3 > 3'd2) d.ill = 1'b1;
          end
          5'h18: begin d.frd_v = 1'b0; d.ird_v = 1'b1; d.op = F_F2I; d.w = !i[21]; d.uns = i[20]; if (rmill || i[24:22] != 3'd0) d.ill = 1'b1; end
          5'h1A: begin d.fu = FU_I2F; d.f1_v = 1'b0; d.i1_v = 1'b1; d.op = F_I2F; d.w = !i[21]; d.uns = i[20]; if (rmill || i[24:22] != 3'd0) d.ill = 1'b1; end
          5'h1C: begin
            d.frd_v = 1'b0; d.ird_v = 1'b1; d.op = f3[0] ? F_CLASS : F_MVXF;
            if (f3 > 3'd1 || i[24:20] != 5'd0) d.ill = 1'b1;
          end
          5'h1E: begin d.fu = FU_I2F; d.f1_v = 1'b0; d.i1_v = 1'b1; d.op = F_MVFX; if (f3 != 3'd0 || i[24:20] != 5'd0) d.ill = 1'b1; end
          default: d.ill = 1'b1;
        endcase
      end
      default: d.ill = 1'b1;
    endcase

    if (d.ill) begin
      d.fu = FU_NONE; d.serial = 1'b0; d.csr = 1'b0; d.ird_v = 1'b0; d.frd_v = 1'b0; d.mv = 1'b0; d.ecall = 1'b0; d.ebreak = 1'b0;
      d.i1_v = 1'b0; d.i2_v = 1'b0; d.f1_v = 1'b0; d.f2_v = 1'b0; d.f3_v = 1'b0;
    end
    if (d.rs1 == 5'd0) d.i1_v = 1'b0;
    if (d.rs2 == 5'd0) d.i2_v = 1'b0;
    if (d.rd == 5'd0) begin d.ird_v = 1'b0; if (d.fu == FU_ALU) d.fu = FU_NONE; end
  end
endmodule
