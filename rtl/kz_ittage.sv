// ============================================================================
// ITTAGE-style indirect branch target predictor (after Seznec, "A 64-Kbytes
// ITTAGE indirect branch predictor", JWAC-2 2011), compact version.
//  * NTI tagged tables indexed by pc ^ folded path/target history
//  * entries: tag, full target, 2-bit confidence, 1-bit useful
//  * if no table hits, the BTB target (last target) is used by the caller
// Operation model identical to kz_tage_sc_l: speculative history at decode,
// re-read + update with committed history at commit, flush = copy.
// ============================================================================
module kz_ittage #(
  parameter int NTI  = 4,
  parameter int LOGI = 8
) (
  input  logic        clk,
  input  logic        rst_n,
  // prediction (decode)
  input  logic [63:0] p_pc,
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
  input  logic        flush
);
  function automatic int IHL(input int i);
    case (i) 0: return 8; 1: return 16; 2: return 32; default: return 64; endcase
  endfunction
  localparam int IE = 1 << LOGI;
  localparam int ITW = 11;

  logic [ITW-1:0] t_tag [NTI][IE];
  logic [63:0]    t_tgt [NTI][IE];
  logic [1:0]     t_ctr [NTI][IE];
  logic           t_u   [NTI][IE];

  logic [63:0] ih [2];      // [0] speculative, [1] committed
  logic        flush_d;
  logic [7:0]  lfsr;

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

  // ---------------------------------------------------------------- lookup
  logic [63:0]     lk_pc   [2];
  logic [LOGI-1:0] lk_idx  [2][NTI];
  logic [ITW-1:0]  lk_tag  [2][NTI];
  int              lk_prov [2];
  logic [63:0]     lk_tgt  [2];
  assign lk_pc[0] = p_pc;
  assign lk_pc[1] = c_pc;

  for (genvar p = 0; p < 2; p++) begin : g_lk
    always_comb begin
      logic [63:0] pch;
      pch = lk_pc[p] >> 1;
      lk_prov[p] = -1;
      lk_tgt[p]  = '0;
      for (int i = 0; i < NTI; i++) begin
        lk_idx[p][i] = LOGI'(pch ^ (pch >> LOGI) ^ fold(ih[p], IHL(i), LOGI) ^ 64'(i << 3));
        lk_tag[p][i] = ITW'(pch ^ (pch >> 7) ^ fold(ih[p], IHL(i), ITW - 1) ^ (fold(ih[p], IHL(i), ITW) << 1));
        if (t_tag[i][lk_idx[p][i]] == lk_tag[p][i] && t_ctr[i][lk_idx[p][i]] != 2'd0) begin
          lk_prov[p] = i;
          lk_tgt[p]  = t_tgt[i][lk_idx[p][i]];
        end
      end
    end
  end

  assign p_hit    = (lk_prov[0] >= 0);
  assign p_target = lk_tgt[0];

  // ---------------------------------------------------------------- update
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < NTI; i++) for (int j = 0; j < IE; j++) begin
        t_tag[i][j] <= '0; t_tgt[i][j] <= '0; t_ctr[i][j] <= '0; t_u[i][j] <= 1'b0;
      end
      ih[0] <= '0; ih[1] <= '0; flush_d <= 1'b0; lfsr <= 8'h5A;
    end else begin
      flush_d <= flush;
      lfsr <= {lfsr[6:0], lfsr[7] ^ lfsr[5] ^ lfsr[4] ^ lfsr[3]};
      if (flush_d)      ih[0] <= ih[1];
      else if (s_valid) ih[0] <= hist_next(ih[0], s_pc, s_taken, s_target);
      if (c_valid)      ih[1] <= hist_next(ih[1], c_pc, c_taken, c_target);

      if (c_valid && c_train) begin
        int pv;
        logic correct;
        pv = lk_prov[1];
        correct = (pv >= 0) && (lk_tgt[1] == c_target);
        if (pv >= 0) begin
          if (correct) begin
            if (t_ctr[pv][lk_idx[1][pv]] != 2'd3) t_ctr[pv][lk_idx[1][pv]] <= t_ctr[pv][lk_idx[1][pv]] + 2'd1;
            t_u[pv][lk_idx[1][pv]] <= 1'b1;
          end else begin
            if (t_ctr[pv][lk_idx[1][pv]] == 2'd1) begin
              // replace the target, keep the entry
              t_tgt[pv][lk_idx[1][pv]] <= c_target;
            end else begin
              t_ctr[pv][lk_idx[1][pv]] <= t_ctr[pv][lk_idx[1][pv]] - 2'd1;
            end
            t_u[pv][lk_idx[1][pv]] <= 1'b0;
          end
        end
        if (!correct) begin
          // allocate in a longer-history table
          logic done;
          done = 1'b0;
          for (int i = 0; i < NTI; i++) begin
            if (!done && i > pv && !t_u[i][lk_idx[1][i]] && (lfsr[0] || i == NTI - 1 || i == pv + 1)) begin
              done = 1'b1;
              t_tag[i][lk_idx[1][i]] <= lk_tag[1][i];
              t_tgt[i][lk_idx[1][i]] <= c_target;
              t_ctr[i][lk_idx[1][i]] <= 2'd1;
              t_u[i][lk_idx[1][i]]   <= 1'b0;
            end
          end
          if (!done)
            for (int i = 0; i < NTI; i++) if (i > pv) t_u[i][lk_idx[1][i]] <= 1'b0;
        end
      end
    end
  end
endmodule
