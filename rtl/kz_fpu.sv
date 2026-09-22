// ============================================================================
// FPU wrapper around OpenHW/PULP fpnew (CVFPU).
//   FP IQ -> R stage (operands read by the core) -> fpnew / FMV path -> WB
// fmv.x.* / fmv.*.x are handled locally (bit moves).  fpnew results and local
// results share the FP writeback port (fpnew has priority).
// ============================================================================
module kz_fpu
  import kz_pkg::*;
(
  input  logic               clk,
  input  logic               rst_n,
  input  logic               flush,
  // issue into R stage
  input  logic               iss_valid,
  input  uop_t               iss_uop,
  output logic               r_free,         // R stage can accept a new op this cycle
  // R stage operand read (core)
  output logic               r_valid,
  output uop_t               r_uop,
  input  logic [63:0]        r_a,
  input  logic [63:0]        r_b,
  input  logic [63:0]        r_c,
  input  logic [2:0]         frm,
  // results
  output wb_t                wb,
  output cmpl_t              cmpl
);
  localparam fpnew_pkg::fpu_features_t FEAT = fpnew_pkg::RV64D;
  localparam fpnew_pkg::fpu_implementation_t IMPL = '{
    PipeRegs:   '{'{default: 3},    // ADDMUL
                  '{default: 0},    // DIVSQRT (iterative)
                  '{default: 1},    // NONCOMP
                  '{default: 2}},   // CONV
    UnitTypes:  '{'{default: fpnew_pkg::PARALLEL},
                  '{default: fpnew_pkg::MERGED},
                  '{default: fpnew_pkg::PARALLEL},
                  '{default: fpnew_pkg::MERGED}},
    PipeConfig: fpnew_pkg::DISTRIBUTED
  };

  typedef struct packed {
    logic [PREG_W-1:0] pdst;
    logic              wen;
    logic [ROB_W-1:0]  rob;
  } tag_t;

  logic rv;
  uop_t ru;
  assign r_valid = rv;
  assign r_uop   = ru;

  // decode R-stage op
  logic        own_op;
  logic [2:0]  rm;
  logic        rm_bad;
  logic [2:0][63:0] ops;
  assign own_op = (ru.op != FPX_FPNEW);
  always_comb begin
    logic static_fn;   // f3 is a function selector, not a rounding mode
    static_fn = (ru.fp_op == 4'd6) || (ru.fp_op == 4'd7) || (ru.fp_op == 4'd8) || (ru.fp_op == 4'd9);
    rm = (ru.fp_rm == 3'b111 && !static_fn) ? frm : ru.fp_rm;
    rm_bad = !own_op && !static_fn && (rm > 3'd4);
    ops[0] = r_a; ops[1] = r_b; ops[2] = r_c;
    if (ru.fp_op == 4'd2) begin           // ADD: op[1] + op[2]
      ops[0] = '0; ops[1] = r_a; ops[2] = r_b;
    end
  end

  logic        fp_in_valid, fp_in_ready, fp_out_valid;
  logic [63:0] fp_res;
  fpnew_pkg::status_t fp_st;
  tag_t        fp_tag_in, fp_tag_out;
  assign fp_tag_in = '{pdst: ru.pdst, wen: ru.rd_en, rob: ru.rob_idx};
  assign fp_in_valid = rv && !own_op && !rm_bad && !flush;

  fpnew_top #(
    .Features(FEAT),
    .Implementation(IMPL),
    .DivSqrtSel(fpnew_pkg::THMULTI),
    .TagType(tag_t)
  ) u_fpnew (
    .clk_i(clk), .rst_ni(rst_n),
    .operands_i(ops),
    .rnd_mode_i(fpnew_pkg::roundmode_e'(rm)),
    .op_i(fpnew_pkg::operation_e'(ru.fp_op)),
    .op_mod_i(ru.fp_mod),
    .src_fmt_i(fpnew_pkg::fp_format_e'(ru.fp_srcfmt)),
    .dst_fmt_i(fpnew_pkg::fp_format_e'(ru.fp_dstfmt)),
    .int_fmt_i(fpnew_pkg::int_format_e'(ru.fp_intfmt)),
    .vectorial_op_i(1'b0),
    .tag_i(fp_tag_in),
    .simd_mask_i('1),
    .in_valid_i(fp_in_valid),
    .in_ready_o(fp_in_ready),
    .flush_i(flush),
    .result_o(fp_res),
    .status_o(fp_st),
    .tag_o(fp_tag_out),
    .out_valid_o(fp_out_valid),
    .out_ready_i(1'b1),
    .busy_o(),
    .early_valid_o()
  );

  // local op result
  logic [63:0] own_res;
  always_comb begin
    unique case (ru.op)
      FPX_MV_X_W: own_res = sext32(r_a[31:0]);
      FPX_MV_X_D: own_res = r_a;
      FPX_MV_W_X: own_res = {32'hFFFF_FFFF, r_a[31:0]};
      default:    own_res = r_a;
    endcase
  end

  // R stage completes when:
  //  - fpnew op accepted, or
  //  - own op / illegal-rm op and the WB port is free (no fpnew output)
  logic r_done;
  assign r_done = rv && ((!own_op && !rm_bad && fp_in_ready) || ((own_op || rm_bad) && !fp_out_valid));
  assign r_free = !rv || r_done;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rv <= 1'b0; ru <= '0;
    end else if (flush) begin
      rv <= 1'b0;
    end else begin
      if (iss_valid && r_free) begin
        rv <= 1'b1; ru <= iss_uop;
      end else if (r_done) begin
        rv <= 1'b0;
      end
    end
  end

  always_comb begin
    wb   = '0;
    cmpl = '0;
    if (fp_out_valid && !flush) begin
      wb.valid = 1'b1; wb.pdst = fp_tag_out.pdst; wb.wen = fp_tag_out.wen; wb.data = fp_res;
      wb.rob_idx = fp_tag_out.rob;
      cmpl.valid = 1'b1; cmpl.rob_idx = fp_tag_out.rob; cmpl.fflags = fp_st;
    end else if (rv && (own_op || rm_bad) && !flush) begin
      cmpl.valid = 1'b1; cmpl.rob_idx = ru.rob_idx;
      if (rm_bad) begin
        cmpl.exc = 1'b1; cmpl.cause = EXC_ILLEGAL; cmpl.tval = {32'd0, ru.raw};
      end else begin
        wb.valid = 1'b1; wb.pdst = ru.pdst; wb.wen = ru.rd_en; wb.data = own_res; wb.rob_idx = ru.rob_idx;
      end
    end
  end
endmodule
