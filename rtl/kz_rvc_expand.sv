// RV64C -> RV64G instruction expander (combinational)
module kz_rvc_expand (
  input  logic [15:0] ci,
  output logic [31:0] instr,
  output logic        illegal
);
  localparam logic [6:0] OP_LOAD   = 7'b0000011;
  localparam logic [6:0] OP_LOADFP = 7'b0000111;
  localparam logic [6:0] OP_OPIMM  = 7'b0010011;
  localparam logic [6:0] OP_OPIMM32= 7'b0011011;
  localparam logic [6:0] OP_STORE  = 7'b0100011;
  localparam logic [6:0] OP_STOREFP= 7'b0100111;
  localparam logic [6:0] OP_OP     = 7'b0110011;
  localparam logic [6:0] OP_OP32   = 7'b0111011;
  localparam logic [6:0] OP_LUI    = 7'b0110111;
  localparam logic [6:0] OP_BRANCH = 7'b1100011;
  localparam logic [6:0] OP_JALR   = 7'b1100111;
  localparam logic [6:0] OP_JAL    = 7'b1101111;
  localparam logic [6:0] OP_SYSTEM = 7'b1110011;

  function automatic logic [31:0] itype(input logic [11:0] imm, input logic [4:0] rs1,
                                        input logic [2:0] f3, input logic [4:0] rd, input logic [6:0] op);
    return {imm, rs1, f3, rd, op};
  endfunction
  function automatic logic [31:0] stype(input logic [11:0] imm, input logic [4:0] rs2, input logic [4:0] rs1,
                                        input logic [2:0] f3, input logic [6:0] op);
    return {imm[11:5], rs2, rs1, f3, imm[4:0], op};
  endfunction
  function automatic logic [31:0] rtype(input logic [6:0] f7, input logic [4:0] rs2, input logic [4:0] rs1,
                                        input logic [2:0] f3, input logic [4:0] rd, input logic [6:0] op);
    return {f7, rs2, rs1, f3, rd, op};
  endfunction
  function automatic logic [31:0] btype(input logic [12:0] imm, input logic [4:0] rs2, input logic [4:0] rs1,
                                        input logic [2:0] f3);
    return {imm[12], imm[10:5], rs2, rs1, f3, imm[4:1], imm[11], OP_BRANCH};
  endfunction
  function automatic logic [31:0] jtype(input logic [20:0] imm, input logic [4:0] rd);
    return {imm[20], imm[10:1], imm[11], imm[19:12], rd, OP_JAL};
  endfunction

  logic [4:0] rd, rs1, rs2, rdp, rs1p, rs2p;
  assign rd   = ci[11:7];
  assign rs1  = ci[11:7];
  assign rs2  = ci[6:2];
  assign rdp  = {2'b01, ci[4:2]};
  assign rs1p = {2'b01, ci[9:7]};
  assign rs2p = {2'b01, ci[4:2]};

  logic [11:0] imm6;      // sign-extended 6-bit immediate
  assign imm6 = {{6{ci[12]}}, ci[12], ci[6:2]};

  always_comb begin
    instr   = 32'h0000_0013;
    illegal = 1'b0;
    unique case (ci[1:0])
      // ---------------------------------------------------------------- Q0
      2'b00: begin
        unique case (ci[15:13])
          3'b000: begin // C.ADDI4SPN
            instr = itype({2'b0, ci[10:7], ci[12:11], ci[5], ci[6], 2'b00}, 5'd2, 3'b000, rdp, OP_OPIMM);
            illegal = (ci[12:5] == 8'd0);
          end
          3'b001: instr = itype({4'b0, ci[6:5], ci[12:10], 3'b000}, rs1p, 3'b011, rdp, OP_LOADFP); // C.FLD
          3'b010: instr = itype({5'b0, ci[5], ci[12:10], ci[6], 2'b00}, rs1p, 3'b010, rdp, OP_LOAD); // C.LW
          3'b011: instr = itype({4'b0, ci[6:5], ci[12:10], 3'b000}, rs1p, 3'b011, rdp, OP_LOAD);  // C.LD
          3'b100: illegal = 1'b1;
          3'b101: instr = stype({4'b0, ci[6:5], ci[12:10], 3'b000}, rs2p, rs1p, 3'b011, OP_STOREFP); // C.FSD
          3'b110: instr = stype({5'b0, ci[5], ci[12:10], ci[6], 2'b00}, rs2p, rs1p, 3'b010, OP_STORE); // C.SW
          3'b111: instr = stype({4'b0, ci[6:5], ci[12:10], 3'b000}, rs2p, rs1p, 3'b011, OP_STORE);  // C.SD
          default: illegal = 1'b1;
        endcase
      end
      // ---------------------------------------------------------------- Q1
      2'b01: begin
        unique case (ci[15:13])
          3'b000: instr = itype(imm6, rd, 3'b000, rd, OP_OPIMM);            // C.ADDI / C.NOP
          3'b001: begin                                                   // C.ADDIW
            instr = itype(imm6, rd, 3'b000, rd, OP_OPIMM32);
            illegal = (rd == 5'd0);
          end
          3'b010: instr = itype(imm6, 5'd0, 3'b000, rd, OP_OPIMM);          // C.LI
          3'b011: begin
            if (rd == 5'd2) begin // C.ADDI16SP
              instr = itype({{3{ci[12]}}, ci[4:3], ci[5], ci[2], ci[6], 4'b0000}, 5'd2, 3'b000, 5'd2, OP_OPIMM);
            end else begin        // C.LUI
              instr = {{15{ci[12]}}, ci[6:2], rd, OP_LUI};
            end
            illegal = ({ci[12], ci[6:2]} == 6'd0);
          end
          3'b100: begin
            unique case (ci[11:10])
              2'b00: instr = itype({6'b000000, ci[12], ci[6:2]}, rs1p, 3'b101, rs1p, OP_OPIMM); // C.SRLI
              2'b01: instr = itype({6'b010000, ci[12], ci[6:2]}, rs1p, 3'b101, rs1p, OP_OPIMM); // C.SRAI
              2'b10: instr = itype(imm6, rs1p, 3'b111, rs1p, OP_OPIMM);                         // C.ANDI
              2'b11: begin
                if (!ci[12]) begin
                  unique case (ci[6:5])
                    2'b00: instr = rtype(7'b0100000, rs2p, rs1p, 3'b000, rs1p, OP_OP); // C.SUB
                    2'b01: instr = rtype(7'b0000000, rs2p, rs1p, 3'b100, rs1p, OP_OP); // C.XOR
                    2'b10: instr = rtype(7'b0000000, rs2p, rs1p, 3'b110, rs1p, OP_OP); // C.OR
                    2'b11: instr = rtype(7'b0000000, rs2p, rs1p, 3'b111, rs1p, OP_OP); // C.AND
                    default: ;
                  endcase
                end else begin
                  unique case (ci[6:5])
                    2'b00: instr = rtype(7'b0100000, rs2p, rs1p, 3'b000, rs1p, OP_OP32); // C.SUBW
                    2'b01: instr = rtype(7'b0000000, rs2p, rs1p, 3'b000, rs1p, OP_OP32); // C.ADDW
                    default: illegal = 1'b1;
                  endcase
                end
              end
              default: ;
            endcase
          end
          3'b101: instr = jtype({{10{ci[12]}}, ci[8], ci[10:9], ci[6], ci[7], ci[2], ci[11], ci[5:3], 1'b0}, 5'd0); // C.J
          3'b110: instr = btype({{5{ci[12]}}, ci[6:5], ci[2], ci[11:10], ci[4:3], 1'b0}, 5'd0, rs1p, 3'b000); // C.BEQZ
          3'b111: instr = btype({{5{ci[12]}}, ci[6:5], ci[2], ci[11:10], ci[4:3], 1'b0}, 5'd0, rs1p, 3'b001); // C.BNEZ
          default: ;
        endcase
      end
      // ---------------------------------------------------------------- Q2
      2'b10: begin
        unique case (ci[15:13])
          3'b000: instr = itype({6'b000000, ci[12], ci[6:2]}, rd, 3'b001, rd, OP_OPIMM);            // C.SLLI
          3'b001: instr = itype({3'b0, ci[4:2], ci[12], ci[6:5], 3'b000}, 5'd2, 3'b011, rd, OP_LOADFP); // C.FLDSP
          3'b010: begin                                                                             // C.LWSP
            instr = itype({4'b0, ci[3:2], ci[12], ci[6:4], 2'b00}, 5'd2, 3'b010, rd, OP_LOAD);
            illegal = (rd == 5'd0);
          end
          3'b011: begin                                                                             // C.LDSP
            instr = itype({3'b0, ci[4:2], ci[12], ci[6:5], 3'b000}, 5'd2, 3'b011, rd, OP_LOAD);
            illegal = (rd == 5'd0);
          end
          3'b100: begin
            if (!ci[12]) begin
              if (rs2 == 5'd0) begin // C.JR
                instr = itype(12'd0, rs1, 3'b000, 5'd0, OP_JALR);
                illegal = (rs1 == 5'd0);
              end else begin         // C.MV
                instr = rtype(7'b0, rs2, 5'd0, 3'b000, rd, OP_OP);
              end
            end else begin
              if (rs1 == 5'd0 && rs2 == 5'd0) begin // C.EBREAK
                instr = 32'h0010_0073;
              end else if (rs2 == 5'd0) begin       // C.JALR
                instr = itype(12'd0, rs1, 3'b000, 5'd1, OP_JALR);
              end else begin                        // C.ADD
                instr = rtype(7'b0, rs2, rd, 3'b000, rd, OP_OP);
              end
            end
          end
          3'b101: instr = stype({3'b0, ci[9:7], ci[12:10], 3'b000}, rs2, 5'd2, 3'b011, OP_STOREFP); // C.FSDSP
          3'b110: instr = stype({4'b0, ci[8:7], ci[12:9], 2'b00}, rs2, 5'd2, 3'b010, OP_STORE);    // C.SWSP
          3'b111: instr = stype({3'b0, ci[9:7], ci[12:10], 3'b000}, rs2, 5'd2, 3'b011, OP_STORE);  // C.SDSP
          default: ;
        endcase
      end
      default: illegal = 1'b1;
    endcase
  end
endmodule
