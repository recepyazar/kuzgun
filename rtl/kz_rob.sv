// Reorder buffer: DEC_W allocations / cycle, completion from all ports,
// COMMIT_W-entry head view; commit decisions are made in kz_core.
module kz_rob
  import kz_pkg::*;
(
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic                 flush,
  // allocate
  input  logic                 al_valid [DEC_W],
  input  uop_t                 al_uop   [DEC_W],
  output logic [ROB_W-1:0]     tail,
  output logic [ROB_W:0]       free_cnt,
  // completion
  input  cmpl_t                cm [NCMPL],
  // head
  output logic [ROB_W-1:0]     head,
  output logic                 hd_valid [COMMIT_W],
  output rob_entry_t           hd       [COMMIT_W],
  input  logic [COMMIT_CW-1:0] commit_cnt,
  output logic [ROB_W:0]       count
);
  // separate arrays (instead of an array of rob_entry_t) so that completion
  // writes are whole-element writes
  rob_uop_t      e_uop   [ROB_SIZE];
  logic          e_done  [ROB_SIZE];
  logic          e_exc   [ROB_SIZE];
  logic [5:0]    e_cause [ROB_SIZE];
  // tval (exception) and target (control flow) share one field: an entry
  // with an exception never needs its target, one without never its tval
  // (decode-time exceptions are FU_NOP and get no completion)
  logic [63:0]   e_info  [ROB_SIZE];
  logic          e_misp  [ROB_SIZE];
  logic          e_taken [ROB_SIZE];
  logic [4:0]    e_ff    [ROB_SIZE];
  logic [ROB_W-1:0] hd_q, tl_q;
  logic [ROB_W:0]   cnt;
  assign head     = hd_q;
  assign tail     = tl_q;
  assign count    = cnt;
  assign free_cnt = (ROB_W+1)'(ROB_SIZE) - cnt;

  for (genvar i = 0; i < COMMIT_W; i++) begin : g_hd
    assign hd_valid[i] = (cnt > i);
    logic [ROB_W-1:0] x;
    assign x = ROB_W'(hd_q + i);
    assign hd[i] = '{uop: e_uop[x], done: e_done[x], exc: e_exc[x], cause: e_cause[x], tval: e_info[x],
                     mispred: e_misp[x], taken: e_taken[x], target: e_info[x], fflags: e_ff[x]};
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      hd_q <= '0; tl_q <= '0; cnt <= '0;
      for (int i = 0; i < ROB_SIZE; i++) begin
        e_uop[i] <= '0; e_done[i] <= 1'b0; e_exc[i] <= 1'b0; e_cause[i] <= '0; e_info[i] <= '0;
        e_misp[i] <= 1'b0; e_taken[i] <= 1'b0; e_ff[i] <= '0;
      end
    end else if (flush) begin
      hd_q <= '0; tl_q <= '0; cnt <= '0;
    end else begin
      logic [ROB_W-1:0] t;
      int na;
      t = tl_q;
      na = 0;
      for (int i = 0; i < DEC_W; i++) begin
        if (al_valid[i]) begin
          e_uop[t]   <= to_rob_uop(al_uop[i]);
          // decode-time exceptions and NOP-class uops complete immediately
          e_done[t]  <= (al_uop[i].fu == FU_NOP);
          e_exc[t]   <= al_uop[i].exc;
          e_cause[t] <= al_uop[i].exc_cause;
          e_info[t]  <= al_uop[i].exc_tval;
          e_misp[t]  <= 1'b0;
          e_taken[t] <= 1'b0;
          e_ff[t]    <= '0;
          t = t + 1'b1;
          na++;
        end
      end
      tl_q <= t;
      for (int k = 0; k < NCMPL; k++) begin
        if (cm[k].valid) begin
          e_done[cm[k].rob_idx] <= 1'b1;
          if (cm[k].exc) begin
            e_exc[cm[k].rob_idx]   <= 1'b1;
            e_cause[cm[k].rob_idx] <= cm[k].cause;
          end
          // a later completion without an exception (e.g. a load's M stage
          // after an A-stage fault) must not overwrite the tval
          if (cm[k].exc)                   e_info[cm[k].rob_idx] <= cm[k].tval;
          else if (!e_exc[cm[k].rob_idx])  e_info[cm[k].rob_idx] <= cm[k].target;
          e_misp[cm[k].rob_idx]  <= cm[k].mispredict;
          e_taken[cm[k].rob_idx] <= cm[k].taken;
          e_ff[cm[k].rob_idx]    <= cm[k].fflags;
        end
      end
      hd_q <= hd_q + ROB_W'(commit_cnt);
      cnt  <= cnt + (ROB_W+1)'(na) - (ROB_W+1)'(commit_cnt);
    end
  end
`ifdef KZ_ASSERT
  always_ff @(posedge clk) if (rst_n)
    assert (cnt <= (ROB_W+1)'(ROB_SIZE)) else $error("rob: count %0d > %0d", cnt, ROB_SIZE);
`endif
endmodule
