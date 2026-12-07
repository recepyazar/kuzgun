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
  // The uop payload is written once at allocation and read only at the head,
  // so it lives in SRAM: DEC_W banks (entry x in bank x % DEC_W, row
  // x / DEC_W), each 1R1W. Allocations and the COMMIT_W head entries are
  // consecutive, so every bank sees at most one write and one read a cycle.
  // The read is synchronous: the banks are addressed with the NEXT head
  // (head + commit_cnt) and a write to the row being read is bypassed.
  // Fields written at completion stay in flops (separate arrays, so that
  // completion writes are whole-element writes).
  localparam int NB  = DEC_W;
  localparam int RWS = ROB_SIZE / NB;              // rows per bank
  localparam int RW  = $clog2(RWS);
  localparam int UW  = $bits(rob_uop_t);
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

  // ---- uop payload banks
  function automatic int bank_of(logic [ROB_W-1:0] x);
    return (NB > 1) ? int'(x) % NB : 0;
  endfunction
  function automatic logic [RW-1:0] row_of(logic [ROB_W-1:0] x);
    return RW'(int'(x) / NB);
  endfunction
  logic [ROB_W-1:0] hd_n;                          // head of the next cycle
  assign hd_n = flush ? '0 : hd_q + ROB_W'(commit_cnt);
  logic          b_we    [NB];
  logic [RW-1:0] b_waddr [NB];
  logic [UW-1:0] b_wdata [NB];
  logic [RW-1:0] b_raddr [NB];
  logic [UW-1:0] b_rdata [NB];
  logic          b_byp   [NB];                     // last cycle's read hit that cycle's write
  logic [UW-1:0] b_bypd  [NB];
  always_comb begin
    logic [ROB_W-1:0] t;
    t = tl_q;
    for (int b = 0; b < NB; b++) begin
      b_we[b] = 1'b0; b_waddr[b] = '0; b_wdata[b] = '0;
    end
    for (int i = 0; i < DEC_W; i++)
      if (al_valid[i]) begin
        b_we[bank_of(t)]    = !flush && rst_n;
        b_waddr[bank_of(t)] = row_of(t);
        b_wdata[bank_of(t)] = UW'(to_rob_uop(al_uop[i]));
        t = t + 1'b1;
      end
    for (int i = 0; i < NB; i++) begin
      logic [ROB_W-1:0] x;
      x = ROB_W'(hd_n + ROB_W'(i));
      b_raddr[bank_of(x)] = row_of(x);
    end
  end
  for (genvar b = 0; b < NB; b++) begin : g_bank
    kz_sram_dp #(.DEPTH(RWS), .WIDTH(UW)) u_uop (
      .clk, .re(1'b1), .raddr(b_raddr[b]), .rdata(b_rdata[b]),
      .we(b_we[b]), .waddr(b_waddr[b]), .wdata(b_wdata[b]), .wmask(1'b1));
    always_ff @(posedge clk) begin
      b_byp[b]  <= b_we[b] && b_waddr[b] == b_raddr[b];
      b_bypd[b] <= b_wdata[b];
    end
  end

  for (genvar i = 0; i < COMMIT_W; i++) begin : g_hd
    assign hd_valid[i] = (cnt > i);
    logic [ROB_W-1:0] x;
    rob_uop_t         u;
    assign x = ROB_W'(hd_q + i);
    always_comb begin
      int b;
      b = bank_of(x);
      u = rob_uop_t'(b_byp[b] ? b_bypd[b] : b_rdata[b]);
    end
    assign hd[i] = '{uop: u, done: e_done[x], exc: e_exc[x], cause: e_cause[x], tval: e_info[x],
                     mispred: e_misp[x], taken: e_taken[x], target: e_info[x], fflags: e_ff[x]};
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      hd_q <= '0; tl_q <= '0; cnt <= '0;
      for (int i = 0; i < ROB_SIZE; i++) begin
        e_done[i] <= 1'b0; e_exc[i] <= 1'b0; e_cause[i] <= '0; e_info[i] <= '0;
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
  initial assert (NB * RWS == ROB_SIZE && (NB & (NB - 1)) == 0 && COMMIT_W <= NB)
    else $fatal(1, "rob: ROB_SIZE must be a multiple of DEC_W (a power of two) and COMMIT_W <= DEC_W");
`ifdef KZ_ASSERT
  always_ff @(posedge clk) if (rst_n)
    assert (cnt <= (ROB_W+1)'(ROB_SIZE)) else $error("rob: count %0d > %0d", cnt, ROB_SIZE);
`endif
endmodule
