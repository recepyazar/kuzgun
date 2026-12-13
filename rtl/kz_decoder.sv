// RV64GC decoder: turns one (already RVC-expanded) instruction into a uop.
module kz_decoder
  import kz_pkg::*;
(
  input  logic [63:0] pc,
  input  logic [31:0] instr,
  input  logic [31:0] raw,
  input  logic        rvc,
  input  logic        rvc_illegal,
  input  logic        fetch_exc,
  input  logic [5:0]  fetch_cause,
  input  logic [63:0] fetch_tval,
  input  logic        fs_off,       // mstatus.FS == Off -> FP illegal
  input  ext_en_t     ext_en,       // extensions present and enabled (misa)
  output uop_t        uop
);
  logic [6:0] opc;
  logic [2:0] f3;
  logic [6:0] f7;
  logic [4:0] rd, rs1, rs2, rs3;
  assign opc = instr[6:0];
  assign f3  = instr[14:12];
  assign f7  = instr[31:25];
  assign rd  = instr[11:7];
  assign rs1 = instr[19:15];
  assign rs2 = instr[24:20];
  assign rs3 = instr[31:27];

  logic [63:0] imm_i, imm_s, imm_b, imm_u, imm_j;
  assign imm_i = {{52{instr[31]}}, instr[31:20]};
  assign imm_s = {{52{instr[31]}}, instr[31:25], instr[11:7]};
  assign imm_b = {{51{instr[31]}}, instr[31], instr[7], instr[30:25], instr[11:8], 1'b0};
  assign imm_u = {{32{instr[31]}}, instr[31:12], 12'b0};
  assign imm_j = {{43{instr[31]}}, instr[31], instr[19:12], instr[20], instr[30:21], 1'b0};

  function automatic logic is_link(input logic [4:0] r);
    return (r == 5'd1) || (r == 5'd5);
  endfunction

  logic illegal, is_fp;

  // fpnew encodings
  localparam logic [3:0] FOP_FMADD = 4'd0, FOP_FNMSUB = 4'd1, FOP_ADD = 4'd2, FOP_MUL = 4'd3,
                         FOP_DIV = 4'd4, FOP_SQRT = 4'd5, FOP_SGNJ = 4'd6, FOP_MINMAX = 4'd7,
                         FOP_CMP = 4'd8, FOP_CLASS = 4'd9, FOP_F2F = 4'd10, FOP_F2I = 4'd11,
                         FOP_I2F = 4'd12;
  localparam logic [2:0] FMT_S = 3'd0, FMT_D = 3'd1;
  localparam logic [1:0] IFMT_W = 2'd2, IFMT_L = 2'd3;

  logic [2:0] ffmt;       // format from instr[26:25]
  logic       fmt_ok;
  assign ffmt   = instr[25] ? FMT_D : FMT_S;
  assign fmt_ok = (instr[26] == 1'b0);
  logic       rm_ok;      // static rounding modes 5,6 reserved
  assign rm_ok  = (f3 != 3'b101) && (f3 != 3'b110);

  always_comb begin
    logic op32, is_d;
    op32 = 1'b0; is_d = 1'b0;         // (defaults: no synthesis loop through them)
    uop = '0;
    uop.pc    = pc;
    uop.instr = instr;
    uop.raw   = raw;
    uop.rvc   = rvc;
    uop.fu    = FU_ALU;
    uop.rs1   = rs1;
    uop.rs2   = rs2;
    uop.rs3   = rs3;
    uop.rd    = rd;
    uop.fp_rm = f3;
    illegal   = 1'b0;
    is_fp     = 1'b0;

    unique case (opc)
      7'b0110111: begin // LUI
        uop.fu = FU_ALU; uop.op = ALU_LUI; uop.imm = imm_u; uop.src2_imm = 1'b1;
        uop.rd_en = (rd != 0);
      end
      7'b0010111: begin // AUIPC
        uop.fu = FU_ALU; uop.op = ALU_ADD; uop.imm = imm_u; uop.src1_pc = 1'b1; uop.src2_imm = 1'b1;
        uop.rd_en = (rd != 0);
      end
      7'b1101111: begin // JAL
        uop.fu = FU_BRU; uop.op = BR_JAL; uop.imm = imm_j; uop.rd_en = (rd != 0);
        uop.cf = is_link(rd) ? CF_CALL : CF_JAL;
      end
      7'b1100111: begin // JALR
        uop.fu = FU_BRU; uop.op = BR_JALR; uop.imm = imm_i; uop.rd_en = (rd != 0);
        uop.rs1_en = 1'b1;
        if (is_link(rd))                         uop.cf = CF_CALL;
        else if (is_link(rs1) && rd == 5'd0)     uop.cf = CF_RET;
        else                                     uop.cf = CF_JALR;
        illegal = (f3 != 3'b000);
      end
      7'b1100011: begin // BRANCH
        uop.fu = FU_BRU; uop.op = {2'b00, f3}; uop.imm = imm_b; uop.cf = CF_BR;
        uop.rs1_en = 1'b1; uop.rs2_en = 1'b1;
        illegal = (f3 == 3'b010) || (f3 == 3'b011);
      end
      7'b0000011: begin // LOAD
        uop.fu = FU_MEM; uop.op = MEM_LOAD; uop.imm = imm_i; uop.rs1_en = 1'b1;
        uop.rd_en = (rd != 0); uop.msize = f3[1:0]; uop.munsigned = f3[2];
        illegal = (f3 == 3'b111);
      end
      7'b0100011: begin // STORE
        uop.fu = FU_MEM; uop.op = MEM_STORE; uop.imm = imm_s; uop.rs1_en = 1'b1; uop.rs2_en = 1'b1;
        uop.msize = f3[1:0];
        illegal = f3[2];
      end
      7'b0010011: begin // OP-IMM (+ Zbb/Zbs immediate forms)
        uop.fu = FU_ALU; uop.imm = imm_i; uop.src2_imm = 1'b1; uop.rs1_en = 1'b1; uop.rd_en = (rd != 0);
        unique case (f3)
          3'b000: uop.op = ALU_ADD;
          3'b010: uop.op = ALU_SLT;
          3'b011: uop.op = ALU_SLTU;
          3'b100: uop.op = ALU_XOR;
          3'b110: uop.op = ALU_OR;
          3'b111: uop.op = ALU_AND;
          3'b001: begin
            unique casez (instr[31:20])
              12'b000000_??????: uop.op = ALU_SLL;
              12'b001010_??????: uop.op = ALU_BSET;    // bseti
              12'b010010_??????: uop.op = ALU_BCLR;    // bclri
              12'b011010_??????: uop.op = ALU_BINV;    // binvi
              12'h600:           uop.op = ALU_CLZ;
              12'h601:           uop.op = ALU_CTZ;
              12'h602:           uop.op = ALU_CPOP;
              12'h604:           uop.op = ALU_SEXTB;
              12'h605:           uop.op = ALU_SEXTH;
              default:           illegal = 1'b1;
            endcase
          end
          3'b101: begin
            unique casez (instr[31:20])
              12'b000000_??????: uop.op = ALU_SRL;
              12'b010000_??????: uop.op = ALU_SRA;
              12'b011000_??????: uop.op = ALU_ROR;     // rori
              12'b010010_??????: uop.op = ALU_BEXT;    // bexti
              12'h287:           uop.op = ALU_ORCB;
              12'h6B8:           uop.op = ALU_REV8;
              default:           illegal = 1'b1;
            endcase
          end
          default: ;
        endcase
      end
      7'b0011011: begin // OP-IMM-32 (+ slli.uw, clzw/ctzw/cpopw, roriw)
        uop.fu = FU_ALU; uop.imm = imm_i; uop.src2_imm = 1'b1; uop.rs1_en = 1'b1; uop.rd_en = (rd != 0);
        uop.word = 1'b1;
        unique case (f3)
          3'b000: uop.op = ALU_ADD;
          3'b001: begin
            unique casez (instr[31:20])
              12'b0000000_?????: uop.op = ALU_SLL;
              12'b000010_??????: begin uop.op = ALU_SLL; uop.word = 1'b0; uop.zext_a = 1'b1; end  // slli.uw
              12'h600:           uop.op = ALU_CLZ;     // clzw
              12'h601:           uop.op = ALU_CTZ;     // ctzw
              12'h602:           uop.op = ALU_CPOP;    // cpopw
              default:           illegal = 1'b1;
            endcase
          end
          3'b101: begin
            unique case (f7)
              7'b0000000: uop.op = ALU_SRL;
              7'b0100000: uop.op = ALU_SRA;
              7'b0110000: uop.op = ALU_ROR;            // roriw
              default:    illegal = 1'b1;
            endcase
          end
          default: illegal = 1'b1;
        endcase
      end
      7'b0110011, 7'b0111011: begin // OP / OP-32 (+ M, Zba, Zbb, Zbs)
        op32 = opc[3];
        uop.rs1_en = 1'b1; uop.rs2_en = 1'b1; uop.rd_en = (rd != 0);
        uop.word = op32;
        uop.fu = FU_ALU;
        unique case (f7)
          7'b0000001: begin                              // M
            uop.fu = f3[2] ? FU_DIV : FU_MUL;
            uop.op = {3'b000, f3};
            if (op32 && (f3 == 3'b001 || f3 == 3'b010 || f3 == 3'b011)) illegal = 1'b1;
          end
          7'b0000000: begin
            unique case (f3)
              3'b000: uop.op = ALU_ADD;
              3'b001: uop.op = ALU_SLL;
              3'b010: begin uop.op = ALU_SLT;  illegal = op32; end
              3'b011: begin uop.op = ALU_SLTU; illegal = op32; end
              3'b100: begin uop.op = ALU_XOR;  illegal = op32; end
              3'b101: uop.op = ALU_SRL;
              3'b110: begin uop.op = ALU_OR;   illegal = op32; end
              3'b111: begin uop.op = ALU_AND;  illegal = op32; end
              default: ;
            endcase
          end
          7'b0100000: begin
            unique case (f3)
              3'b000: uop.op = ALU_SUB;
              3'b101: uop.op = ALU_SRA;
              3'b111: begin uop.op = ALU_ANDN; illegal = op32; end
              3'b110: begin uop.op = ALU_ORN;  illegal = op32; end
              3'b100: begin uop.op = ALU_XNOR; illegal = op32; end
              default: illegal = 1'b1;
            endcase
          end
          7'b0000101: begin                              // Zbb min/max
            illegal = op32;
            unique case (f3)
              3'b110: uop.op = ALU_MAX;
              3'b111: uop.op = ALU_MAXU;
              3'b100: uop.op = ALU_MIN;
              3'b101: uop.op = ALU_MINU;
              default: illegal = 1'b1;
            endcase
          end
          7'b0010000: begin                              // Zba shNadd[.uw]
            uop.word = 1'b0; uop.zext_a = op32;
            unique case (f3)
              3'b010: uop.op = ALU_SH1ADD;
              3'b100: uop.op = ALU_SH2ADD;
              3'b110: uop.op = ALU_SH3ADD;
              default: illegal = 1'b1;
            endcase
          end
          7'b0000100: begin                              // add.uw, zext.h (OP-32 only)
            uop.word = 1'b0;
            if (op32 && f3 == 3'b000) begin uop.op = ALU_ADD; uop.zext_a = 1'b1; end
            else if (op32 && f3 == 3'b100 && rs2 == 5'd0) begin uop.op = ALU_ZEXTH; uop.rs2_en = 1'b0; end
            else illegal = 1'b1;
          end
          7'b0110000: begin                              // rol/ror[w]
            unique case (f3)
              3'b001: uop.op = ALU_ROL;
              3'b101: uop.op = ALU_ROR;
              default: illegal = 1'b1;
            endcase
          end
          7'b0100100: begin                              // Zbs bclr/bext
            illegal = op32;
            unique case (f3)
              3'b001: uop.op = ALU_BCLR;
              3'b101: uop.op = ALU_BEXT;
              default: illegal = 1'b1;
            endcase
          end
          7'b0110100: begin uop.op = ALU_BINV; illegal = op32 || (f3 != 3'b001); end
          7'b0010100: begin uop.op = ALU_BSET; illegal = op32 || (f3 != 3'b001); end
          default: illegal = 1'b1;
        endcase
      end
      7'b0001111: begin // MISC-MEM
        uop.fu = FU_SYS;
        if (f3 == 3'b000)      uop.op = SYS_FENCE;
        else if (f3 == 3'b001) uop.op = SYS_FENCEI;
        else                   illegal = 1'b1;
      end
      7'b1110011: begin // SYSTEM
        uop.fu = FU_SYS;
        if (f3 == 3'b000) begin
          if (instr == 32'h0000_0073)       uop.op = SYS_ECALL;
          else if (instr == 32'h0010_0073)  uop.op = SYS_EBREAK;
          else if (instr == 32'h3020_0073)  uop.op = SYS_MRET;
          else if (instr == 32'h1020_0073)  uop.op = SYS_SRET;
          else if (instr == 32'h1050_0073)  uop.op = SYS_WFI;
          else if (f7 == 7'b0001001 && rd == 5'd0 && f3 == 3'b000) begin
            uop.op = SYS_SFENCE; uop.rs1_en = 1'b1; uop.rs2_en = 1'b1;
          end else illegal = 1'b1;
        end else if (f3 == 3'b100) begin
          illegal = 1'b1;
        end else begin
          uop.op = {3'b000, f3[1:0]};
          uop.rs1_en = !f3[2];
          uop.imm = {59'd0, rs1};
          uop.rd_en = (rd != 0);
        end
      end
      7'b0101111: begin // AMO
        uop.fu = FU_MEM; uop.rs1_en = 1'b1; uop.rd_en = (rd != 0);
        uop.msize = f3[1:0]; uop.amo_op = instr[31:27];
        if (f3 != 3'b010 && f3 != 3'b011) illegal = 1'b1;
        unique case (instr[31:27])
          5'b00010: begin uop.op = MEM_LR; illegal |= (rs2 != 5'd0); end
          5'b00011: begin uop.op = MEM_SC; uop.rs2_en = 1'b1; end
          AMO_ADD, AMO_SWAP, AMO_XOR, AMO_OR, AMO_AND, AMO_MIN, AMO_MAX, AMO_MINU, AMO_MAXU: begin
            uop.op = MEM_AMO; uop.rs2_en = 1'b1;
          end
          default: illegal = 1'b1;
        endcase
      end
      7'b0000111: begin // LOAD-FP
        is_fp = 1'b1;
        uop.fu = FU_MEM; uop.op = MEM_LOAD; uop.imm = imm_i; uop.rs1_en = 1'b1;
        uop.rd_en = 1'b1; uop.rd_fp = 1'b1; uop.msize = f3[1:0]; uop.munsigned = 1'b1;
        illegal = (f3 != 3'b010) && (f3 != 3'b011);
      end
      7'b0100111: begin // STORE-FP
        is_fp = 1'b1;
        uop.fu = FU_MEM; uop.op = MEM_STORE; uop.imm = imm_s; uop.rs1_en = 1'b1;
        uop.rs2_en = 1'b1; uop.rs2_fp = 1'b1; uop.msize = f3[1:0];
        illegal = (f3 != 3'b010) && (f3 != 3'b011);
      end
      7'b1000011, 7'b1000111, 7'b1001011, 7'b1001111: begin // FMADD/FMSUB/FNMSUB/FNMADD
        is_fp = 1'b1;
        uop.fu = FU_FPU; uop.op = FPX_FPNEW;
        uop.rs1_en = 1'b1; uop.rs2_en = 1'b1; uop.rs3_en = 1'b1;
        uop.rs1_fp = 1'b1; uop.rs2_fp = 1'b1; uop.rs3_fp = 1'b1;
        uop.rd_en = 1'b1; uop.rd_fp = 1'b1;
        uop.fp_srcfmt = ffmt; uop.fp_dstfmt = ffmt;
        uop.fp_op  = opc[3] ? FOP_FNMSUB : FOP_FMADD;
        uop.fp_mod = opc[2];
        illegal = !fmt_ok || !rm_ok;
      end
      7'b1010011: begin // OP-FP
        is_fp = 1'b1;
        uop.fu = FU_FPU; uop.op = FPX_FPNEW;
        uop.fp_srcfmt = ffmt; uop.fp_dstfmt = ffmt;
        uop.rs1_en = 1'b1; uop.rs1_fp = 1'b1;
        uop.rd_en = 1'b1; uop.rd_fp = 1'b1;
        if (!fmt_ok) illegal = 1'b1;
        unique case (f7[6:2])
          5'b00000: begin uop.fp_op = FOP_ADD; uop.rs2_en = 1'b1; uop.rs2_fp = 1'b1; illegal |= !rm_ok; end
          5'b00001: begin uop.fp_op = FOP_ADD; uop.fp_mod = 1'b1; uop.rs2_en = 1'b1; uop.rs2_fp = 1'b1; illegal |= !rm_ok; end
          5'b00010: begin uop.fp_op = FOP_MUL; uop.rs2_en = 1'b1; uop.rs2_fp = 1'b1; illegal |= !rm_ok; end
          5'b00011: begin uop.fp_op = FOP_DIV; uop.rs2_en = 1'b1; uop.rs2_fp = 1'b1; illegal |= !rm_ok; end
          5'b01011: begin uop.fp_op = FOP_SQRT; illegal |= !rm_ok || (rs2 != 5'd0); end
          5'b00100: begin
            uop.fp_op = FOP_SGNJ; uop.rs2_en = 1'b1; uop.rs2_fp = 1'b1;
            illegal |= (f3 > 3'b010);
          end
          5'b00101: begin
            uop.fp_op = FOP_MINMAX; uop.rs2_en = 1'b1; uop.rs2_fp = 1'b1;
            illegal |= (f3 > 3'b001);
          end
          5'b10100: begin
            uop.fp_op = FOP_CMP; uop.rs2_en = 1'b1; uop.rs2_fp = 1'b1;
            uop.rd_fp = 1'b0; uop.rd_en = (rd != 0);
            illegal |= (f3 > 3'b010);
          end
          5'b11100: begin
            uop.rd_fp = 1'b0; uop.rd_en = (rd != 0);
            if (f3 == 3'b000 && rs2 == 5'd0) begin
              uop.op = instr[25] ? FPX_MV_X_D : FPX_MV_X_W;
            end else if (f3 == 3'b001 && rs2 == 5'd0) begin
              uop.fp_op = FOP_CLASS;
            end else illegal = 1'b1;
          end
          5'b11110: begin
            uop.rs1_fp = 1'b0;
            uop.op = instr[25] ? FPX_MV_D_X : FPX_MV_W_X;
            illegal |= (f3 != 3'b000) || (rs2 != 5'd0);
          end
          5'b11000: begin // FCVT.int.fp
            uop.fp_op = FOP_F2I; uop.rd_fp = 1'b0; uop.rd_en = (rd != 0);
            uop.fp_intfmt = rs2[1] ? IFMT_L : IFMT_W;
            uop.fp_mod = rs2[0];
            illegal |= !rm_ok || (rs2[4:2] != 3'b000);
          end
          5'b11010: begin // FCVT.fp.int
            uop.fp_op = FOP_I2F; uop.rs1_fp = 1'b0;
            uop.fp_intfmt = rs2[1] ? IFMT_L : IFMT_W;
            uop.fp_mod = rs2[0];
            illegal |= !rm_ok || (rs2[4:2] != 3'b000);
          end
          5'b01000: begin // FCVT.S.D / FCVT.D.S
            uop.fp_op = FOP_F2F;
            uop.fp_srcfmt = rs2[0] ? FMT_D : FMT_S;
            illegal |= !rm_ok || (rs2[4:1] != 4'd0) || (rs2[0] == instr[25]);
          end
          default: illegal = 1'b1;
        endcase
      end
      default: illegal = 1'b1;
    endcase

    if (is_fp && fs_off) illegal = 1'b1;
    // extensions that are not built or are disabled in misa
    if (!illegal) begin
      is_d = is_fp && (uop.fp_srcfmt == FMT_D || uop.fp_dstfmt == FMT_D ||
                       (uop.fu == FU_MEM && uop.msize == 2'd3));
      if ((uop.fu == FU_MUL || uop.fu == FU_DIV) && !ext_en.m) illegal = 1'b1;
      if (uop.fu == FU_MEM && (uop.op == MEM_LR || uop.op == MEM_SC || uop.op == MEM_AMO) && !ext_en.a)
        illegal = 1'b1;
      if (is_fp && !ext_en.f) illegal = 1'b1;
      if (is_d && !ext_en.d) illegal = 1'b1;
      if (uop.fu == FU_ALU) begin
        if ((uop.op inside {ALU_SH1ADD, ALU_SH2ADD, ALU_SH3ADD} || uop.zext_a) && !ext_en.zba) illegal = 1'b1;
        if (uop.op >= ALU_ANDN && uop.op <= ALU_REV8 && !ext_en.zbb) illegal = 1'b1;
        if (uop.op >= ALU_BCLR && uop.op <= ALU_BSET && !ext_en.zbs) illegal = 1'b1;
      end
      if (rvc && !ext_en.c) illegal = 1'b1;
      if (uop.fu == FU_SYS && (uop.op == SYS_SRET || uop.op == SYS_SFENCE) && !HAS_S) illegal = 1'b1;
    end
    if (rvc_illegal)     illegal = 1'b1;
    // x0 never a real source
    if (!uop.rs1_fp && uop.rs1 == 5'd0) uop.rs1_en = 1'b0;
    if (!uop.rs2_fp && uop.rs2 == 5'd0) uop.rs2_en = 1'b0;

    if (fetch_exc) begin
      uop.exc = 1'b1; uop.exc_cause = fetch_cause; uop.exc_tval = fetch_tval;
    end else if (illegal) begin
      uop.exc = 1'b1; uop.exc_cause = EXC_ILLEGAL; uop.exc_tval = {32'd0, raw};
    end
    if (uop.exc) begin
      uop.fu = FU_NOP; uop.rd_en = 1'b0; uop.cf = CF_NONE;
      uop.rs1_en = 1'b0; uop.rs2_en = 1'b0; uop.rs3_en = 1'b0;
    end
  end
endmodule
