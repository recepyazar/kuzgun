// Reorder buffer: 2 allocations / cycle, completion from all WB ports,
// commit decisions are made by the commit unit (kz_core) from head entries.
module kz_rob
  import kz_pkg::*;
#(
  parameter int NCMPL = 5
) (
  input  logic               clk,
  input  logic               rst_n,
  input  logic               flush,
  // allocate
  input  logic [1:0]         al_valid,
  input  uop_t               al_uop [2],
  output logic [ROB_W-1:0]   tail,
  output logic [ROB_W:0]     free_cnt,
  // completion
  input  cmpl_t              cm [NCMPL],
  // head
  output logic [ROB_W-1:0]   head,
  output logic [1:0]         hd_valid,
  output uop_t               hd_uop [2],
  output logic               hd_done [2],
  output logic               hd_exc [2],
  output logic [5:0]         hd_cause [2],
  output logic [63:0]        hd_tval [2],
  output logic               hd_mispred [2],
  output logic               hd_taken [2],
  output logic [63:0]        hd_target [2],
  output logic [4:0]         hd_fflags [2],
  input  logic [1:0]         commit_cnt,
  output logic [ROB_W:0]     count
);
  uop_t          e_uop    [ROB_SIZE];
  logic          e_done   [ROB_SIZE];
  logic          e_exc    [ROB_SIZE];
  logic [5:0]    e_cause  [ROB_SIZE];
  logic [63:0]   e_tval   [ROB_SIZE];
  logic          e_misp   [ROB_SIZE];
  logic          e_taken  [ROB_SIZE];
  logic [63:0]   e_tgt    [ROB_SIZE];
  logic [4:0]    e_ff     [ROB_SIZE];

  logic [ROB_W-1:0] hd, tl;
  logic [ROB_W:0]   cnt;
  assign head = hd;
  assign tail = tl;
  assign count = cnt;
  assign free_cnt = (ROB_W+1)'(ROB_SIZE) - cnt;

  for (genvar i = 0; i < 2; i++) begin : g_hd
    logic [ROB_W-1:0] x;
    assign x = hd + ROB_W'(i);
    assign hd_valid[i]   = (cnt > i);
    assign hd_uop[i]     = e_uop[x];
    assign hd_done[i]    = e_done[x];
    assign hd_exc[i]     = e_exc[x];
    assign hd_cause[i]   = e_cause[x];
    assign hd_tval[i]    = e_tval[x];
    assign hd_mispred[i] = e_misp[x];
    assign hd_taken[i]   = e_taken[x];
    assign hd_target[i]  = e_tgt[x];
    assign hd_fflags[i]  = e_ff[x];
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      hd <= '0; tl <= '0; cnt <= '0;
      for (int i = 0; i < ROB_SIZE; i++) begin
        e_uop[i] <= '0; e_done[i] <= 1'b0; e_exc[i] <= 1'b0; e_cause[i] <= '0; e_tval[i] <= '0;
        e_misp[i] <= 1'b0; e_taken[i] <= 1'b0; e_tgt[i] <= '0; e_ff[i] <= '0;
      end
    end else if (flush) begin
      hd <= '0; tl <= '0; cnt <= '0;
    end else begin
      logic [ROB_W-1:0] t;
      logic [1:0] na;
      t = tl;
      na = '0;
      for (int i = 0; i < 2; i++) begin
        if (al_valid[i]) begin
          e_uop[t]   <= al_uop[i];
          // decode-time exceptions and NOP-class uops complete immediately
          e_done[t]  <= (al_uop[i].fu == FU_NOP);
          e_exc[t]   <= al_uop[i].exc;
          e_cause[t] <= al_uop[i].exc_cause;
          e_tval[t]  <= al_uop[i].exc_tval;
          e_misp[t]  <= 1'b0;
          e_taken[t] <= 1'b0;
          e_tgt[t]   <= '0;
          e_ff[t]    <= '0;
          t = t + 1'b1;
          na = na + 1'b1;
        end
      end
      tl <= t;
      for (int k = 0; k < NCMPL; k++) begin
        if (cm[k].valid) begin
          e_done[cm[k].rob_idx]  <= 1'b1;
          if (cm[k].exc) begin
            e_exc[cm[k].rob_idx]   <= 1'b1;
            e_cause[cm[k].rob_idx] <= cm[k].cause;
            e_tval[cm[k].rob_idx]  <= cm[k].tval;
          end
          e_misp[cm[k].rob_idx]  <= cm[k].mispredict;
          e_taken[cm[k].rob_idx] <= cm[k].taken;
          e_tgt[cm[k].rob_idx]   <= cm[k].target;
          e_ff[cm[k].rob_idx]    <= cm[k].fflags;
        end
      end
      hd  <= hd + ROB_W'(commit_cnt);
      cnt <= cnt + (ROB_W+1)'(na) - (ROB_W+1)'(commit_cnt);
    end
  end
endmodule
