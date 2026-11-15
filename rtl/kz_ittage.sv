// ============================================================================
// ITTAGE-style indirect branch target predictor (after Seznec, "A 64-Kbytes
// ITTAGE indirect branch predictor", JWAC-2 2011), compact version.
//  * NTI tagged tables indexed by pc ^ folded path/target history
//  * entries: tag, full target, 2-bit confidence (SRAM, one read + one write
//    port per table, cleared by a sweep after reset); 1-bit useful (flops)
//  * if no table hits, the BTB target (last target) is used by the caller
// Operation model as in kz_tage_sc_l: the arrays are read one cycle ahead for
// the jump decode expects next (r_pc, next-cycle speculative history) and the
// words are held; at commit the indices are computed from the committed
// history and queued, and the queue head is re-read and updated through the
// same ports.  Flush = copy of the committed history.
// ============================================================================
module kz_ittage #(
  parameter int NTI  = 4,
  parameter int LOGI = 8,
  parameter int UQN  = 4
) (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        shared_rd,   // 1: updates re-read through the prediction read port
  // array read for the next cycle's prediction
  input  logic        r_valid,
  input  logic [63:0] r_pc,
  // prediction (decode)
  input  logic [63:0] p_pc,
  output logic        p_ok,
  output logic        p_hit,
  output logic [63:0] p_target,
  // speculative history update (every control-flow instruction that fires)
  input  logic        s_valid,
  input  logic [63:0] s_pc,
  input  logic        s_taken,
  input  logic [63:0] s_target,
  // commit (every control-flow instruction); train on indirect jumps
  input  logic        c_valid,
  input  logic        c_train,
  input  logic [63:0] c_pc,
  input  logic        c_taken,
  input  logic [63:0] c_target,
  output logic        c_ready,
  input  logic        flush
);
  function automatic int IHL(input int i);
    case (i) 0: return 8; 1: return 16; 2: return 32; default: return 64; endcase
  endfunction
  localparam int IE  = 1 << LOGI;
  localparam int ITW = 11;
  localparam int EW  = ITW + 64 + 2;          // {tag, target, ctr}
  localparam int UQW = $clog2(UQN);

  logic           t_u [NTI][IE];
  logic [63:0]    ih [2];      // [0] speculative, [1] committed
  logic           flush_d;
  logic [7:0]     lfsr;
  // Array init sweep while reset is held (as in kz_tage_sc_l): one row per
  // cycle, a free-running row counter, so every row is written within IE
  // reset cycles whatever the counter starts from.
  logic           init_v;
  logic [LOGI-1:0] init_i;
  assign init_v = !rst_n;
  always_ff @(posedge clk) init_i <= init_i + 1'b1;

  function automatic logic [63:0] fold(input logic [63:0] h, input int len, input int w);
    logic [63:0] r, x;
    r = '0;
    x = (len >= 64) ? h : (h & ((64'd1 << len) - 64'd1));
    for (int b = 0; b < 64; b += w) r ^= (x >> b);
    return r & ((64'd1 << w) - 64'd1);
  endfunction

  function automatic logic [63:0] hist_next(input logic [63:0] h, input logic [63:0] pc,
                                            input logic taken, input logic [63:0] tgt);
    logic [2:0] x;
    x = 3'(pc >> 1) ^ (taken ? 3'(tgt >> 1) ^ 3'(tgt >> 4) : 3'd0);
    return {h[60:0], x};
  endfunction
  function automatic logic [LOGI-1:0] i_idx(input logic [63:0] pc, input logic [63:0] h, input int i);
    logic [63:0] pch;
    pch = pc >> 1;
    return LOGI'(pch ^ (pch >> LOGI) ^ fold(h, IHL(i), LOGI) ^ 64'(i << 3));
  endfunction
  function automatic logic [ITW-1:0] i_tag(input logic [63:0] pc, input logic [63:0] h, input int i);
    logic [63:0] pch;
    pch = pc >> 1;
    return ITW'(pch ^ (pch >> 7) ^ fold(h, IHL(i), ITW - 1) ^ (fold(h, IHL(i), ITW) << 1));
  endfunction

  // ---------------------------------------------------------------- update queue
  typedef struct packed {
    logic [63:0]               target;
    logic [NTI-1:0][LOGI-1:0]  idx;
    logic [NTI-1:0][ITW-1:0]   tag;
  } uq_t;
  uq_t            uq [UQN];
  logic [UQW-1:0] uq_head, uq_tail;
  logic [UQW:0]   uq_cnt;
  logic           u_v;
  uq_t            u_e;
  logic           c_push;
  uq_t            c_e;
  assign c_push  = c_valid && c_train;
  assign c_ready = (uq_cnt != (UQW+1)'(UQN));
  always_comb begin
    c_e.target = c_target;
    for (int i = 0; i < NTI; i++) begin c_e.idx[i] = i_idx(c_pc, ih[1], i); c_e.tag[i] = i_tag(c_pc, ih[1], i); end
  end

  // ---------------------------------------------------------------- read port arbitration
  logic        rd_v;
  logic [63:0] rd_pc;
  logic        hist_keep, pr_need, pr_rd, uq_rd;
  logic [63:0] hr;                              // speculative history of the next cycle
  assign hist_keep = !s_valid && !flush && !flush_d;
  always_comb begin
    hr = flush_d ? ih[1] : (s_valid ? hist_next(ih[0], s_pc, s_taken, s_target) : ih[0]);
    pr_need = r_valid && !flush && !(rd_v && rd_pc == r_pc && hist_keep);
    uq_rd   = uq_cnt != 0 && (!shared_rd || !pr_need || uq_cnt >= (UQW+1)'(UQN / 2));
    pr_rd   = pr_need && (!shared_rd || !uq_rd);
  end
  assign p_ok = rd_v && rd_pc == p_pc;

  // ---------------------------------------------------------------- arrays
  logic           w_we [NTI];
  logic [EW-1:0]  w_d  [NTI];
  logic [EW-1:0]  a_q  [NTI];
  logic           pd_src;
  logic [EW-1:0]  h_q  [NTI];
  logic           f_we [NTI];
  logic [LOGI-1:0] f_a [NTI];
  logic [EW-1:0]  f_d  [NTI];
  logic [EW-1:0]  b_q  [NTI];
  logic           ra_uq;
  assign ra_uq = shared_rd && uq_rd;
  for (genvar i = 0; i < NTI; i++) begin : g_t
    kz_sram_2r1w #(.DEPTH(IE), .WIDTH(EW)) u_arr (
      .clk, .rea(pr_rd || ra_uq), .raddra(ra_uq ? uq[uq_head].idx[i] : i_idx(r_pc, hr, i)), .rdataa(a_q[i]),
      .reb(uq_rd && !shared_rd), .raddrb(uq[uq_head].idx[i]), .rdatab(b_q[i]),
      .we(init_v || w_we[i]), .waddr(init_v ? init_i : u_e.idx[i]), .wdata(init_v ? '0 : w_d[i])
    );
  end

  // words per port: [0] prediction (held), [1] update (forwarded)
  logic [EW-1:0] q0 [NTI], q1 [NTI];
  always_comb
    for (int i = 0; i < NTI; i++) begin
      q0[i] = pd_src ? a_q[i] : h_q[i];
      q1[i] = (f_we[i] && f_a[i] == u_e.idx[i]) ? f_d[i] : (shared_rd ? a_q[i] : b_q[i]);
    end

  // ---------------------------------------------------------------- prediction lookup
  always_comb begin
    p_hit = 1'b0; p_target = '0;
    for (int i = 0; i < NTI; i++)
      if (q0[i][EW-1 -: ITW] == i_tag(p_pc, ih[0], i) && q0[i][1:0] != 2'd0) begin
        p_hit = 1'b1; p_target = q0[i][65:2];
      end
  end

  // ---------------------------------------------------------------- update (U stage)
  int          u_prov;
  logic [63:0] u_tgt;
  logic        u_correct;
  always_comb begin
    u_prov = -1; u_tgt = '0;
    for (int i = 0; i < NTI; i++)
      if (q1[i][EW-1 -: ITW] == u_e.tag[i] && q1[i][1:0] != 2'd0) begin u_prov = i; u_tgt = q1[i][65:2]; end
    u_correct = (u_prov >= 0) && (u_tgt == u_e.target);
  end
  logic [NTI-1:0] u_alloc;             // table that gets a new entry
  logic           u_alloc_done;
  always_comb begin
    u_alloc = '0; u_alloc_done = 1'b0;
    if (u_v && !u_correct)
      for (int i = 0; i < NTI; i++)
        if (!u_alloc_done && i > u_prov && !t_u[i][u_e.idx[i]] && (lfsr[0] || i == NTI - 1 || i == u_prov + 1)) begin
          u_alloc_done = 1'b1; u_alloc[i] = 1'b1;
        end
  end
  always_comb begin
    for (int i = 0; i < NTI; i++) begin
      logic [ITW-1:0] tg;
      logic [63:0]    tt;
      logic [1:0]     c;
      tg = q1[i][EW-1 -: ITW]; tt = q1[i][65:2]; c = q1[i][1:0];
      w_we[i] = 1'b0;
      if (u_v && i == u_prov) begin
        w_we[i] = 1'b1;
        if (u_correct) begin
          if (c != 2'd3) c = c + 2'd1;
        end else if (c == 2'd1) tt = u_e.target;         // replace the target, keep the entry
        else c = c - 2'd1;
      end
      if (u_alloc[i]) begin
        w_we[i] = 1'b1; tg = u_e.tag[i]; tt = u_e.target; c = 2'd1;
      end
      if (init_v) w_we[i] = 1'b0;
      w_d[i] = {tg, tt, c};
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < NTI; i++) for (int j = 0; j < IE; j++) t_u[i][j] <= 1'b0;
      ih[0] <= '0; ih[1] <= '0; flush_d <= 1'b0; lfsr <= 8'h5A;
      uq_head <= '0; uq_tail <= '0; uq_cnt <= '0; u_v <= 1'b0; u_e <= '0;
      rd_v <= 1'b0; rd_pc <= '0; pd_src <= 1'b0;
      for (int i = 0; i < NTI; i++) begin h_q[i] <= '0; f_we[i] <= 1'b0; f_a[i] <= '0; f_d[i] <= '0; end
    end else begin
      flush_d <= flush;
      lfsr <= {lfsr[6:0], lfsr[7] ^ lfsr[5] ^ lfsr[4] ^ lfsr[3]};
      if (flush_d)      ih[0] <= ih[1];
      else if (s_valid) ih[0] <= hist_next(ih[0], s_pc, s_taken, s_target);
      if (c_valid)      ih[1] <= hist_next(ih[1], c_pc, c_taken, c_target);

      // prediction words
      pd_src <= pr_rd;
      for (int i = 0; i < NTI; i++) h_q[i] <= q0[i];
      if (pr_rd) begin rd_v <= 1'b1; rd_pc <= r_pc; end
      else if (!hist_keep) rd_v <= 1'b0;

      // update queue
      begin
        logic [UQW:0] cnt;
        cnt = uq_cnt;
        if (uq_rd) begin u_e <= uq[uq_head]; uq_head <= uq_head + 1'b1; cnt = cnt - 1'b1; end
        if (c_push) begin uq[uq_tail] <= c_e; uq_tail <= uq_tail + 1'b1; cnt = cnt + 1'b1; end
        uq_cnt <= cnt;
      end
      u_v <= uq_rd;
      for (int i = 0; i < NTI; i++) begin f_we[i] <= w_we[i]; f_a[i] <= u_e.idx[i]; f_d[i] <= w_d[i]; end

      // useful bits
      if (u_v) begin
        if (u_prov >= 0) t_u[u_prov][u_e.idx[u_prov]] <= u_correct;
        if (u_alloc_done) begin
          for (int i = 0; i < NTI; i++) if (u_alloc[i]) t_u[i][u_e.idx[i]] <= 1'b0;
        end else if (!u_correct) begin
          for (int i = 0; i < NTI; i++) if (i > u_prov) t_u[i][u_e.idx[i]] <= 1'b0;
        end
      end
    end
  end
endmodule
