// ============================================================================
// Bimodal direction predictor (BP_DIR = 1): 2^LOGB two-bit counters indexed
// by pc, trained at commit.  A small alternative to kz_tage_sc_l with the
// same ports (decode does not care which one it gets).  The table is read
// asynchronously (LUT RAM on an FPGA), so a prediction is always available
// (p_ok = 1) and there is no update queue (c_ready = 1).
// ============================================================================
module kz_bimodal
  import kz_pkg::*;
#(
  parameter int LOGB = 10
) (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        shared_rd,
  input  logic        r_valid,
  input  logic [63:0] r_pc,
  input  logic [63:0] p_pc,
  output logic        p_ok,
  output logic        p_taken,
  output logic [2:0]  p_src,
  input  logic        s_valid,
  input  logic [63:0] s_pc,
  input  logic [1:0]  s_type,
  input  logic        s_taken,
  input  logic [63:0] s_target,
  input  logic        c_valid,
  input  logic [63:0] c_pc,
  input  logic [1:0]  c_type,
  input  logic        c_taken,
  input  logic [63:0] c_target,
  output logic        c_ready,
  input  logic        flush,
  output logic        ready
);
  localparam int N = 1 << LOGB;
  logic [1:0] ctr [N];

  function automatic logic [LOGB-1:0] idx(input logic [63:0] pc); return pc[LOGB:1]; endfunction

  assign p_ok    = 1'b1;
  assign p_taken = ctr[idx(p_pc)][1];
  assign p_src   = 3'd0;
  assign c_ready = 1'b1;
  assign ready   = 1'b1;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < N; i++) ctr[i] <= 2'd1;        // weakly not taken
    end else if (c_valid && c_type == 2'd1) begin          // conditional branch
      logic [1:0] c;
      c = ctr[idx(c_pc)];
      if (c_taken && c != 2'd3) ctr[idx(c_pc)] <= c + 2'd1;
      else if (!c_taken && c != 2'd0) ctr[idx(c_pc)] <= c - 2'd1;
    end
  end
endmodule
