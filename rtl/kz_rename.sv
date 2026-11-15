// ============================================================================
// Rename: speculative RAT + retirement RAT for 32 int + 32 FP architectural
// registers mapped onto one unified PRF; freelist FIFO with committed head
// (flush = rewind); busy table (issue readiness).
// ============================================================================
module kz_rename
  import kz_pkg::*;
(
  input  logic               clk,
  input  logic               rst_n,
  input  logic               flush,
  // input uops (from decode register)
  input  logic               in_valid [DEC_W],
  input  uop_t               in_uop   [DEC_W],
  input  logic [DEC_CW-1:0]  acc,            // number accepted this cycle (in order)
  output logic [PREG_W:0]    free_cnt,
  // renamed outputs (combinational, valid when accepted)
  output uop_t               out_uop  [DEC_W],
  output logic [2:0]         out_rdy  [DEC_W],   // src1/src2/src3 ready
  // wakeup (clears busy)
  input  logic [NUM_WAKE-1:0] wk_valid,
  input  logic [PREG_W-1:0]  wk_tag [NUM_WAKE],
  // commit
  input  commit_t            cm [COMMIT_W]
);
  logic [PREG_W-1:0] rat  [64];   // 0..31 int, 32..63 fp
  logic [PREG_W-1:0] crat [64];
  // freelist FIFO: power-of-two capacity so that pointer wrap is natural
  localparam int FL_SIZE = 1 << PREG_W;
  logic [PREG_W-1:0] fl   [FL_SIZE];
  logic [PREG_W:0]   fl_head, fl_chead, fl_tail;  // extra bit for wrap
  logic [NUM_PREG-1:0] busy;

  assign free_cnt = fl_tail - fl_head;

  function automatic logic [5:0] aidx(input logic fp, input logic [4:0] r);
    return {fp, r};
  endfunction

  function automatic logic woken(input logic [PREG_W-1:0] p, input logic [NUM_WAKE-1:0] v,
                                 input logic [PREG_W-1:0] t [NUM_WAKE]);
    logic r;
    r = 1'b0;
    for (int i = 0; i < NUM_WAKE; i++) if (v[i] && t[i] == p) r = 1'b1;
    return r;
  endfunction

  // ---------------------------------------------------------------- rename
  // new physical register for each slot (allocation in slot order)
  logic [PREG_W-1:0] newp [DEC_W];
  always_comb begin
    int k;
    k = 0;
    for (int i = 0; i < DEC_W; i++) begin
      newp[i] = fl[PREG_W'(fl_head[PREG_W-1:0] + k)];
      if (in_uop[i].rd_en) k++;
    end
  end

  always_comb begin
    for (int i = 0; i < DEC_W; i++) begin
      uop_t u;
      logic [PREG_W-1:0] p1, p2, p3;
      u  = in_uop[i];
      p1 = u.rs1_en ? rat[aidx(u.rs1_fp, u.rs1)] : '0;
      p2 = u.rs2_en ? rat[aidx(u.rs2_fp, u.rs2)] : '0;
      p3 = u.rs3_en ? rat[aidx(u.rs3_fp, u.rs3)] : '0;
      u.old_pdst = rat[aidx(u.rd_fp, u.rd)];
      out_rdy[i][0] = !u.rs1_en || !busy[p1] || woken(p1, wk_valid, wk_tag);
      out_rdy[i][1] = !u.rs2_en || !busy[p2] || woken(p2, wk_valid, wk_tag);
      out_rdy[i][2] = !u.rs3_en || !busy[p3] || woken(p3, wk_valid, wk_tag);
      // intra-group dependencies: the youngest older producer wins
      for (int j = 0; j < i; j++) begin
        if (in_uop[j].rd_en) begin
          if (u.rs1_en && u.rs1_fp == in_uop[j].rd_fp && u.rs1 == in_uop[j].rd) begin p1 = newp[j]; out_rdy[i][0] = 1'b0; end
          if (u.rs2_en && u.rs2_fp == in_uop[j].rd_fp && u.rs2 == in_uop[j].rd) begin p2 = newp[j]; out_rdy[i][1] = 1'b0; end
          if (u.rs3_en && u.rs3_fp == in_uop[j].rd_fp && u.rs3 == in_uop[j].rd) begin p3 = newp[j]; out_rdy[i][2] = 1'b0; end
          if (u.rd_fp == in_uop[j].rd_fp && u.rd == in_uop[j].rd) u.old_pdst = newp[j];
        end
      end
      u.prs1 = p1; u.prs2 = p2; u.prs3 = p3;
      u.pdst = u.rd_en ? newp[i] : '0;
      if (!u.rd_en) u.old_pdst = '0;
      out_uop[i] = u;
    end
  end

  // ---------------------------------------------------------------- state
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < 64; i++) begin rat[i] <= PREG_W'(i); crat[i] <= PREG_W'(i); end
      for (int i = 0; i < FL_SIZE; i++) fl[i] <= PREG_W'(i < NUM_PREG - 64 ? i + 64 : 0);
      fl_head  <= '0;
      fl_chead <= '0;
      fl_tail  <= (PREG_W+1)'(NUM_PREG - 64);
      busy     <= '0;
    end else begin
      logic [PREG_W-1:0] crat_n [64];
      logic [PREG_W:0]   chead_n, tail_n;
      crat_n  = crat;
      chead_n = fl_chead;
      tail_n  = fl_tail;
      for (int i = 0; i < COMMIT_W; i++) begin
        if (cm[i].valid && cm[i].rd_en) begin
          crat_n[aidx(cm[i].rd_fp, cm[i].rd)] = cm[i].pdst;
          chead_n = chead_n + 1'b1;
          fl[tail_n[PREG_W-1:0]] <= cm[i].old_pdst;
          tail_n = tail_n + 1'b1;
        end
      end
      crat     <= crat_n;
      fl_chead <= chead_n;
      fl_tail  <= tail_n;

      if (flush) begin
        rat     <= crat_n;
        fl_head <= chead_n;
        busy    <= '0;
      end else begin
        logic [NUM_PREG-1:0] b;
        logic [PREG_W:0] h;
        logic [PREG_W-1:0] rat_n [64];
        b = busy;
        rat_n = rat;
        for (int i = 0; i < NUM_WAKE; i++) if (wk_valid[i]) b[wk_tag[i]] = 1'b0;
        h = fl_head;
        for (int i = 0; i < DEC_W; i++) begin
          if (i < int'(acc) && in_uop[i].rd_en) begin
            rat_n[aidx(in_uop[i].rd_fp, in_uop[i].rd)] = out_uop[i].pdst;
            b[out_uop[i].pdst] = 1'b1;
            h = h + 1'b1;
          end
        end
        rat     <= rat_n;
        fl_head <= h;
        busy    <= b;
      end
      busy[0] <= 1'b0;
    end
  end
`ifdef KZ_ASSERT
  // free list conservation: the committed state maps 64 architectural
  // registers onto distinct physical registers, all others are free
  always_ff @(posedge clk) if (rst_n) begin
    assert ((PREG_W+1)'(fl_tail - fl_chead) == (PREG_W+1)'(NUM_PREG - 64))
      else $error("rename: committed free list holds %0d, expected %0d", fl_tail - fl_chead, NUM_PREG - 64);
    assert (fl_tail - fl_head <= (PREG_W+1)'(NUM_PREG - 64))
      else $error("rename: speculative free count %0d too large", fl_tail - fl_head);
    begin
      logic [NUM_PREG-1:0] seen;
      seen = '0;
      for (int i = 0; i < 64; i++) begin
        assert (!seen[crat[i]]) else $error("rename: committed RAT maps two registers to p%0d", crat[i]);
        seen[crat[i]] = 1'b1;
      end
    end
  end
`endif
endmodule
