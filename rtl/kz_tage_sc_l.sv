// ============================================================================
// TAGE-SC-L conditional branch direction predictor
// ----------------------------------------------------------------------------
//  * TAGE : bimodal base + NT partially-tagged tables, geometric histories
//           (4 .. 640 bits), use-alt-on-newly-allocated, graceful u reset
//  * L    : loop predictor (set-assoc), speculative iteration counters
//  * SC   : statistical corrector (bias, global GEHL, local GEHL tables)
//           with an adaptive update threshold
//
// Operation model
//  * Port P (predict) is looked up at DECODE using the speculative state.
//  * When the decode slot fires, the speculative state is advanced with the
//    predicted outcome (spec_*).
//  * At COMMIT, the branch is looked up again (port C) using the committed
//    state -- which is exactly the state the branch saw at prediction time,
//    because both equal "history of all older branches".  The re-read result
//    drives the classic TAGE / SC / loop update with the actual outcome.
//  * On any pipeline flush, speculative state := committed state.  This makes
//    checkpoints unnecessary.
// ============================================================================
module kz_tage_sc_l #(
  parameter int NT   = 12,     // tagged tables
  parameter int LOGT = 10,     // log2 entries per tagged table
  parameter int LOGB = 13,     // log2 bimodal entries
  parameter int GHR_LEN = 640
) (
  input  logic        clk,
  input  logic        rst_n,
  // ---- prediction (decode) ----
  input  logic [63:0] p_pc,
  output logic        p_taken,
  output logic [2:0]  p_src,      // 0 bim, 1 tage, 2 alt, 3 loop, 4 sc (debug/stats)
  // ---- speculative history update (decode fire) ----
  input  logic        s_valid,
  input  logic [63:0] s_pc,
  input  logic        s_cond,
  input  logic        s_taken,
  // ---- commit update ----
  input  logic        c_valid,
  input  logic [63:0] c_pc,
  input  logic        c_cond,
  input  logic        c_taken,
  // ---- flush ----
  input  logic        flush,
  output logic        ready       // low for one cycle after a flush (state copy)
);
  // --------------------------------------------------------------------------
  // Configuration
  // --------------------------------------------------------------------------
  function automatic int HL(input int i);
    case (i)
      0: return 4;    1: return 6;    2: return 10;   3: return 16;
      4: return 25;   5: return 40;   6: return 64;   7: return 101;
      8: return 160;  9: return 254;  10: return 404; default: return 640;
    endcase
  endfunction
  function automatic int TW(input int i);
    case (i)
      0: return 8;  1: return 9;  2: return 9;  3: return 10;
      4: return 10; 5: return 11; 6: return 11; 7: return 12;
      8: return 12; 9: return 13; 10: return 13; default: return 14;
    endcase
  endfunction

  localparam int TE = 1 << LOGT;
  localparam int BE = 1 << LOGB;

  // SC configuration
  localparam int SCW    = 6;            // SC counter width
  localparam int LOGSC  = 9;            // SC table size
  localparam int NSCG   = 4;            // global GEHL tables
  localparam int NSCL   = 3;            // local GEHL tables
  localparam int LHLEN  = 11;           // local history length
  localparam int LOGLH  = 8;            // local history table entries
  function automatic int SCGL(input int i);
    case (i) 0: return 40; 1: return 24; 2: return 16; default: return 8; endcase
  endfunction
  function automatic int SCLL(input int i);
    case (i) 0: return 11; 1: return 6; default: return 3; endcase
  endfunction

  // Loop predictor configuration
  localparam int LSETS = 16;
  localparam int LWAYS = 4;
  localparam int LITW  = 10;
  localparam int LTAGW = 14;

  // --------------------------------------------------------------------------
  // Storage
  // --------------------------------------------------------------------------
  logic [2:0]  tctr [NT][TE];
  logic [13:0] ttag [NT][TE];
  logic [1:0]  tu   [NT][TE];
  logic [1:0]  bim  [BE];
  logic signed [3:0] use_alt;

  logic signed [SCW-1:0] sc_bias  [1<<LOGSC];
  logic signed [SCW-1:0] sc_biask [1<<LOGSC];
  logic signed [SCW-1:0] sc_g     [NSCG][1<<LOGSC];
  logic signed [SCW-1:0] sc_l     [NSCL][1<<LOGSC];
  logic [9:0]  sc_thres;
  logic signed [5:0] sc_tc;

  // loop predictor
  logic [LTAGW-1:0] l_tag   [LSETS][LWAYS];
  logic [LITW-1:0]  l_past  [LSETS][LWAYS];
  logic [LITW-1:0]  l_cur_c [LSETS][LWAYS];
  logic [LITW-1:0]  l_cur_s [LSETS][LWAYS];
  logic [1:0]       l_conf  [LSETS][LWAYS];
  logic [7:0]       l_age   [LSETS][LWAYS];
  logic             l_dir   [LSETS][LWAYS];
  logic signed [6:0] with_loop;

  // histories: [0] = speculative, [1] = committed
  logic [GHR_LEN-1:0] ghr   [2];
  logic [15:0]        phist [2];
  logic [15:0]        fidx  [2][NT];
  logic [15:0]        ft1   [2][NT];
  logic [15:0]        ft2   [2][NT];
  logic [LHLEN-1:0]   lhist [2][1<<LOGLH];

  logic [15:0] lfsr;
  logic [17:0] tick;
  logic        flush_d;
  assign ready = !flush_d;

  // --------------------------------------------------------------------------
  // Helpers
  // --------------------------------------------------------------------------
  function automatic logic [15:0] fold_upd(input logic [15:0] comp, input int w, input int l,
                                           input logic nb, input logic ob);
    logic [16:0] t;
    t = {comp, nb};
    t = t ^ (17'(ob) << (l % w));
    t = t ^ (t >> w);
    t = t & ((17'd1 << w) - 17'd1);
    return t[15:0];
  endfunction

  function automatic logic [LOGT-1:0] rotl(input logic [LOGT-1:0] x, input int r);
    logic [2*LOGT-1:0] d;
    int rr;
    rr = r % LOGT;
    d = {x, x} << rr;
    return d[2*LOGT-1:LOGT];
  endfunction

  function automatic logic [LOGSC-1:0] xfold_sc(input logic [63:0] v, input int len);
    logic [LOGSC-1:0] r;
    r = '0;
    for (int b = 0; b < 64; b++) if (b < len) r[b % LOGSC] ^= v[b];
    return r;
  endfunction

  function automatic logic [2:0] ctr_upd3(input logic [2:0] c, input logic t);
    if (t) return (c == 3'd7) ? c : c + 3'd1;
    else   return (c == 3'd0) ? c : c - 3'd1;
  endfunction
  function automatic logic [1:0] ctr_upd2(input logic [1:0] c, input logic t);
    if (t) return (c == 2'd3) ? c : c + 2'd1;
    else   return (c == 2'd0) ? c : c - 2'd1;
  endfunction
  function automatic logic signed [SCW-1:0] sc_upd(input logic signed [SCW-1:0] c, input logic t);
    if (t) return (c == {1'b0, {(SCW-1){1'b1}}}) ? c : c + 1;
    else   return (c == {1'b1, {(SCW-1){1'b0}}}) ? c : c - 1;
  endfunction

  // --------------------------------------------------------------------------
  // Lookup (two ports: 0 = predict/speculative, 1 = commit/committed)
  // --------------------------------------------------------------------------
  logic [63:0]        lk_pc   [2];
  logic [LOGT-1:0]    lk_idx  [2][NT];
  logic [13:0]        lk_tag  [2][NT];
  logic [NT-1:0]      lk_hit  [2];
  logic [LOGB-1:0]    lk_bidx [2];
  int                 lk_prov [2];     // -1 = none
  int                 lk_alt  [2];
  logic               lk_provpred [2], lk_altpred [2], lk_tagepred [2], lk_weak [2];
  logic               lk_usedalt [2];
  logic [1:0]         lk_conf [2];     // 0 low, 1 med, 2 high
  // loop
  logic [$clog2(LSETS)-1:0] lk_lset [2];
  logic [LTAGW-1:0]   lk_ltag [2];
  logic               lk_lhit [2];
  int                 lk_lway [2];
  logic               lk_lvalid [2], lk_lpred [2];
  logic               lk_inter [2];    // TAGE or loop
  logic               lk_useloop [2];
  // SC
  logic [LOGSC-1:0]   lk_sbi  [2], lk_sbk [2];
  logic [LOGSC-1:0]   lk_sgi  [2][NSCG];
  logic [LOGSC-1:0]   lk_sli  [2][NSCL];
  logic signed [12:0] lk_sum  [2];
  logic               lk_scpred [2];
  logic               lk_final [2];
  logic [2:0]         lk_src [2];

  assign lk_pc[0] = p_pc;
  assign lk_pc[1] = c_pc;

  for (genvar p = 0; p < 2; p++) begin : g_port
    always_comb begin
      logic [63:0] pch;
      logic [15:0] pm;
      logic [LHLEN-1:0] lh;
      logic [12:0] absum;
      pch = lk_pc[p] >> 1;
      // ---------------- TAGE ----------------
      for (int i = 0; i < NT; i++) begin
        int pl;
        logic [LOGT-1:0] pmix;
        logic [15:0] pbits;
        pl = (HL(i) < 16) ? HL(i) : 16;
        pbits = phist[p] & ((16'd1 << pl) - 16'd1);
        pmix  = rotl(LOGT'(pbits) ^ LOGT'(pbits >> LOGT), i);
        lk_idx[p][i] = LOGT'(pch) ^ LOGT'(pch >> (LOGT - (i % 4))) ^ LOGT'(fidx[p][i]) ^ pmix;
        lk_tag[p][i] = (14'(pch) ^ 14'(ft1[p][i]) ^ 14'(ft2[p][i] << 1)) & ((14'd1 << TW(i)) - 14'd1);
        lk_hit[p][i] = (ttag[i][lk_idx[p][i]] == lk_tag[p][i]);
      end
      lk_bidx[p] = LOGB'(pch);
      lk_prov[p] = -1;
      lk_alt[p]  = -1;
      for (int i = 0; i < NT; i++) begin
        if (lk_hit[p][i]) begin
          lk_alt[p]  = lk_prov[p];
          lk_prov[p] = i;
        end
      end
      lk_altpred[p] = (lk_alt[p] >= 0) ? tctr[lk_alt[p]][lk_idx[p][lk_alt[p]]][2] : bim[lk_bidx[p]][1];
      if (lk_prov[p] >= 0) begin
        logic [2:0] c;
        c = tctr[lk_prov[p]][lk_idx[p][lk_prov[p]]];
        lk_provpred[p] = c[2];
        lk_weak[p]     = (c == 3'd3) || (c == 3'd4);
        lk_usedalt[p]  = lk_weak[p] && (use_alt >= 0);
        lk_tagepred[p] = lk_usedalt[p] ? lk_altpred[p] : lk_provpred[p];
        lk_conf[p]     = (c == 3'd0 || c == 3'd7) ? 2'd2 : (lk_weak[p] ? 2'd0 : 2'd1);
        if (lk_usedalt[p]) lk_conf[p] = 2'd0;
      end else begin
        logic [1:0] b;
        b = bim[lk_bidx[p]];
        lk_provpred[p] = b[1];
        lk_weak[p]     = 1'b0;
        lk_usedalt[p]  = 1'b0;
        lk_tagepred[p] = b[1];
        lk_conf[p]     = (b == 2'd0 || b == 2'd3) ? 2'd1 : 2'd0;
      end
      // ---------------- Loop ----------------
      lk_lset[p] = $clog2(LSETS)'(pch) ^ $clog2(LSETS)'(pch >> 4);
      lk_ltag[p] = LTAGW'(pch >> 4) ^ LTAGW'(pch >> 18);
      lk_lhit[p] = 1'b0;
      lk_lway[p] = 0;
      for (int w = 0; w < LWAYS; w++) begin
        if (l_tag[lk_lset[p]][w] == lk_ltag[p] && l_age[lk_lset[p]][w] != 8'd0) begin
          lk_lhit[p] = 1'b1;
          lk_lway[p] = w;
        end
      end
      begin
        logic [LITW-1:0] cur;
        cur = (p == 0) ? l_cur_s[lk_lset[p]][lk_lway[p]] : l_cur_c[lk_lset[p]][lk_lway[p]];
        lk_lvalid[p] = lk_lhit[p] && (l_conf[lk_lset[p]][lk_lway[p]] == 2'd3);
        lk_lpred[p]  = ((cur + 1'b1) == l_past[lk_lset[p]][lk_lway[p]]) ? !l_dir[lk_lset[p]][lk_lway[p]]
                                                                        :  l_dir[lk_lset[p]][lk_lway[p]];
      end
      lk_useloop[p] = lk_lvalid[p] && (with_loop >= 0);
      lk_inter[p]   = lk_useloop[p] ? lk_lpred[p] : lk_tagepred[p];
      // ---------------- SC ----------------
      lh = lhist[p][LOGLH'(pch)];
      lk_sbi[p] = {(LOGSC-2)'(pch ^ (pch >> 7)), lk_conf[p] == 2'd0, lk_inter[p]};
      lk_sbk[p] = {(LOGSC-2)'((pch >> 2) ^ {57'd0, ghr[p][6:0]}), lk_conf[p] == 2'd2, lk_inter[p]};
      for (int g = 0; g < NSCG; g++) begin
        lk_sgi[p][g] = LOGSC'(pch) ^ LOGSC'(pch >> (LOGSC - g)) ^ xfold_sc(ghr[p][63:0], SCGL(g))
                       ^ LOGSC'(phist[p] >> g);
      end
      for (int l = 0; l < NSCL; l++) begin
        lk_sli[p][l] = LOGSC'(pch) ^ LOGSC'(pch >> (LOGSC - 2*l)) ^
                       xfold_sc({{(64-LHLEN){1'b0}}, lh}, SCLL(l)) ^ LOGSC'(l << 5);
      end
      lk_sum[p] = 13'sd0;
      lk_sum[p] += 13'(2 * sc_bias[lk_sbi[p]] + 1);
      lk_sum[p] += 13'(2 * sc_biask[lk_sbk[p]] + 1);
      for (int g = 0; g < NSCG; g++) lk_sum[p] += 13'(2 * sc_g[g][lk_sgi[p][g]] + 1);
      for (int l = 0; l < NSCL; l++) lk_sum[p] += 13'(2 * sc_l[l][lk_sli[p][l]] + 1);
      lk_scpred[p] = (lk_sum[p] >= 0);
      absum = lk_sum[p][12] ? -lk_sum[p] : lk_sum[p];
      // chooser
      lk_final[p] = lk_inter[p];
      lk_src[p]   = lk_useloop[p] ? 3'd3 : (lk_prov[p] < 0 ? 3'd0 : (lk_usedalt[p] ? 3'd2 : 3'd1));
      if (!lk_useloop[p] && (lk_scpred[p] != lk_inter[p])) begin
        logic use_sc;
        case (lk_conf[p])
          2'd2:    use_sc = (absum >= 13'(sc_thres));
          2'd1:    use_sc = (absum >= 13'(sc_thres >> 1));
          default: use_sc = 1'b1;
        endcase
        if (use_sc) begin
          lk_final[p] = lk_scpred[p];
          lk_src[p]   = 3'd4;
        end
      end
    end
  end

  assign p_taken = lk_final[0];
  assign p_src   = lk_src[0];

  // --------------------------------------------------------------------------
  // History update helper (applied to spec state at decode, commit state at
  // commit).
  // --------------------------------------------------------------------------
  function automatic logic pbit_of(input logic [63:0] pc);
    return pc[1] ^ pc[2] ^ pc[5];
  endfunction

  // --------------------------------------------------------------------------
  // Commit-side update decisions (combinational)
  // --------------------------------------------------------------------------
  logic        cu_alloc;
  int          cu_a1, cu_a2;         // allocation candidates
  logic        cu_sc_upd;
  logic [12:0] cu_absum;
  assign cu_absum = lk_sum[1][12] ? -lk_sum[1] : lk_sum[1];
  assign cu_sc_upd = c_valid && c_cond && ((lk_scpred[1] != c_taken) || (cu_absum < 13'(sc_thres)));

  always_comb begin
    cu_alloc = c_valid && c_cond && (lk_tagepred[1] != c_taken) && (lk_prov[1] < NT - 1);
    if (lk_prov[1] >= 0 && lk_weak[1] && (lk_provpred[1] == c_taken)) cu_alloc = 1'b0;
    cu_a1 = -1; cu_a2 = -1;
    for (int i = NT - 1; i >= 0; i--) begin
      if (i > lk_prov[1] && tu[i][lk_idx[1][i]] == 2'd0) begin
        cu_a2 = cu_a1;
        cu_a1 = i;
      end
    end
  end

  // --------------------------------------------------------------------------
  // Sequential
  // --------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < NT; i++) for (int j = 0; j < TE; j++) begin
        tctr[i][j] <= 3'd4; ttag[i][j] <= '0; tu[i][j] <= '0;
      end
      for (int j = 0; j < BE; j++) bim[j] <= 2'd1;
      use_alt <= '0;
      for (int j = 0; j < (1<<LOGSC); j++) begin
        sc_bias[j] <= '0; sc_biask[j] <= '0;
        for (int g = 0; g < NSCG; g++) sc_g[g][j] <= '0;
        for (int l = 0; l < NSCL; l++) sc_l[l][j] <= '0;
      end
      sc_thres <= 10'd35;
      sc_tc    <= '0;
      for (int s = 0; s < LSETS; s++) for (int w = 0; w < LWAYS; w++) begin
        l_tag[s][w] <= '0; l_past[s][w] <= '0; l_cur_c[s][w] <= '0; l_cur_s[s][w] <= '0;
        l_conf[s][w] <= '0; l_age[s][w] <= '0; l_dir[s][w] <= '0;
      end
      with_loop <= -7'sd1;
      for (int p = 0; p < 2; p++) begin
        ghr[p] <= '0; phist[p] <= '0;
        for (int i = 0; i < NT; i++) begin fidx[p][i] <= '0; ft1[p][i] <= '0; ft2[p][i] <= '0; end
        for (int j = 0; j < (1<<LOGLH); j++) lhist[p][j] <= '0;
      end
      lfsr <= 16'hACE1;
      tick <= '0;
      flush_d <= 1'b0;
    end else begin
      flush_d <= flush;
      lfsr <= {lfsr[14:0], lfsr[15] ^ lfsr[13] ^ lfsr[12] ^ lfsr[10]};

      // ================= speculative history update =================
      // The copy happens one cycle after the flush so that the committed
      // state already contains the update of the instruction that flushed.
      if (flush_d) begin
        ghr[0]   <= ghr[1];
        phist[0] <= phist[1];
        fidx[0]  <= fidx[1];
        ft1[0]   <= ft1[1];
        ft2[0]   <= ft2[1];
        lhist[0] <= lhist[1];
        l_cur_s  <= l_cur_c;
      end else if (s_valid) begin
        logic nb;
        nb = s_taken;
        ghr[0]   <= {ghr[0][GHR_LEN-2:0], nb};
        phist[0] <= {phist[0][14:0], pbit_of(s_pc)};
        for (int i = 0; i < NT; i++) begin
          fidx[0][i] <= fold_upd(fidx[0][i], LOGT,      HL(i), nb, ghr[0][HL(i)-1]);
          ft1[0][i]  <= fold_upd(ft1[0][i],  TW(i),     HL(i), nb, ghr[0][HL(i)-1]);
          ft2[0][i]  <= fold_upd(ft2[0][i],  TW(i) - 1, HL(i), nb, ghr[0][HL(i)-1]);
        end
        if (s_cond) begin
          logic [63:0] sh;
          sh = s_pc >> 1;
          lhist[0][LOGLH'(sh)] <= {lhist[0][LOGLH'(sh)][LHLEN-2:0], nb};
          // loop speculative iteration (uses port-0 lookup, which is for s_pc)
          if (lk_lhit[0]) begin
            if (nb != l_dir[lk_lset[0]][lk_lway[0]]) l_cur_s[lk_lset[0]][lk_lway[0]] <= '0;
            else l_cur_s[lk_lset[0]][lk_lway[0]] <= l_cur_s[lk_lset[0]][lk_lway[0]] + 1'b1;
          end
        end
      end

      // ================= committed history + table update =================
      if (c_valid) begin
        logic nb;
        nb = c_taken;
        ghr[1]   <= {ghr[1][GHR_LEN-2:0], nb};
        phist[1] <= {phist[1][14:0], pbit_of(c_pc)};
        for (int i = 0; i < NT; i++) begin
          fidx[1][i] <= fold_upd(fidx[1][i], LOGT,      HL(i), nb, ghr[1][HL(i)-1]);
          ft1[1][i]  <= fold_upd(ft1[1][i],  TW(i),     HL(i), nb, ghr[1][HL(i)-1]);
          ft2[1][i]  <= fold_upd(ft2[1][i],  TW(i) - 1, HL(i), nb, ghr[1][HL(i)-1]);
        end
      end

      if (c_valid && c_cond) begin
        logic [63:0] ch;
        ch = c_pc >> 1;
        lhist[1][LOGLH'(ch)] <= {lhist[1][LOGLH'(ch)][LHLEN-2:0], c_taken};

        // ---------------- TAGE update ----------------
        if (lk_prov[1] >= 0) begin
          int pv; logic [LOGT-1:0] pi;
          pv = lk_prov[1]; pi = lk_idx[1][pv];
          if (lk_weak[1] && (lk_provpred[1] != lk_altpred[1])) begin
            if (lk_altpred[1] == c_taken) use_alt <= (use_alt == 4'sd7) ? use_alt : use_alt + 4'sd1;
            else                          use_alt <= (use_alt == -4'sd8) ? use_alt : use_alt - 4'sd1;
          end
          tctr[pv][pi] <= ctr_upd3(tctr[pv][pi], c_taken);
          if (tu[pv][pi] == 2'd0) begin
            if (lk_alt[1] >= 0)
              tctr[lk_alt[1]][lk_idx[1][lk_alt[1]]] <= ctr_upd3(tctr[lk_alt[1]][lk_idx[1][lk_alt[1]]], c_taken);
            else
              bim[lk_bidx[1]] <= ctr_upd2(bim[lk_bidx[1]], c_taken);
          end
          if (lk_provpred[1] != lk_altpred[1]) begin
            if (lk_provpred[1] == c_taken) tu[pv][pi] <= (tu[pv][pi] == 2'd3) ? 2'd3 : tu[pv][pi] + 2'd1;
            else                           tu[pv][pi] <= (tu[pv][pi] == 2'd0) ? 2'd0 : tu[pv][pi] - 2'd1;
          end
        end else begin
          bim[lk_bidx[1]] <= ctr_upd2(bim[lk_bidx[1]], c_taken);
        end

        if (cu_alloc) begin
          if (cu_a1 >= 0) begin
            int a;
            a = (cu_a2 >= 0 && lfsr[0]) ? cu_a2 : cu_a1;
            ttag[a][lk_idx[1][a]] <= lk_tag[1][a];
            tctr[a][lk_idx[1][a]] <= c_taken ? 3'd4 : 3'd3;
            tu[a][lk_idx[1][a]]   <= 2'd0;
          end else begin
            for (int i = 0; i < NT; i++)
              if (i > lk_prov[1] && tu[i][lk_idx[1][i]] != 2'd0)
                tu[i][lk_idx[1][i]] <= tu[i][lk_idx[1][i]] - 2'd1;
          end
        end

        tick <= tick + 1'b1;
        if (tick == '1) begin
          for (int i = 0; i < NT; i++) for (int j = 0; j < TE; j++) tu[i][j] <= tu[i][j] >> 1;
        end

        // ---------------- Loop update ----------------
        if (lk_lhit[1]) begin
          int s, w;
          s = lk_lset[1]; w = lk_lway[1];
          if (lk_lvalid[1]) begin
            if (lk_lpred[1] != c_taken) begin
              // wrong: free the entry
              l_age[s][w] <= 8'd0; l_conf[s][w] <= 2'd0; l_past[s][w] <= '0;
            end else if (lk_tagepred[1] != c_taken) begin
              l_age[s][w] <= (l_age[s][w] == 8'hff) ? 8'hff : l_age[s][w] + 8'd1;
            end
            if (lk_lpred[1] != lk_tagepred[1]) begin
              if (lk_lpred[1] == c_taken) with_loop <= (with_loop == 7'sd63) ? with_loop : with_loop + 7'sd1;
              else                        with_loop <= (with_loop == -7'sd64) ? with_loop : with_loop - 7'sd1;
            end
          end
          if (!(lk_lvalid[1] && lk_lpred[1] != c_taken)) begin
            if (c_taken == l_dir[s][w]) begin
              if (l_cur_c[s][w] == '1) begin
                l_age[s][w] <= 8'd0; l_conf[s][w] <= 2'd0; l_past[s][w] <= '0; l_cur_c[s][w] <= '0;
              end else begin
                l_cur_c[s][w] <= l_cur_c[s][w] + 1'b1;
              end
            end else begin
              // loop exit
              if (l_past[s][w] == '0) begin
                l_past[s][w] <= l_cur_c[s][w] + 1'b1;
                l_conf[s][w] <= 2'd0;
              end else if (l_past[s][w] == l_cur_c[s][w] + 1'b1) begin
                if (l_conf[s][w] != 2'd3) l_conf[s][w] <= l_conf[s][w] + 2'd1;
              end else begin
                l_age[s][w] <= 8'd0; l_conf[s][w] <= 2'd0; l_past[s][w] <= '0;
              end
              l_cur_c[s][w] <= '0;
            end
          end else begin
            l_cur_c[s][w] <= '0;
          end
        end else if (lk_tagepred[1] != c_taken) begin
          // allocate on TAGE mispredict (assume this is a loop exit)
          int s;
          logic done;
          s = lk_lset[1];
          done = 1'b0;
          for (int w = 0; w < LWAYS; w++) begin
            if (!done && l_age[s][w] == 8'd0) begin
              done = 1'b1;
              l_tag[s][w]   <= lk_ltag[1];
              l_dir[s][w]   <= !c_taken;
              l_past[s][w]  <= '0;
              l_cur_c[s][w] <= '0;
              l_cur_s[s][w] <= '0;
              l_conf[s][w]  <= '0;
              l_age[s][w]   <= 8'd255;
            end
          end
          if (!done) begin
            for (int w = 0; w < LWAYS; w++) if (l_age[s][w] != 0) l_age[s][w] <= l_age[s][w] - 8'd1;
          end
        end

        // ---------------- SC update ----------------
        if (cu_sc_upd) begin
          sc_bias[lk_sbi[1]]  <= sc_upd(sc_bias[lk_sbi[1]],  c_taken);
          sc_biask[lk_sbk[1]] <= sc_upd(sc_biask[lk_sbk[1]], c_taken);
          for (int g = 0; g < NSCG; g++) sc_g[g][lk_sgi[1][g]] <= sc_upd(sc_g[g][lk_sgi[1][g]], c_taken);
          for (int l = 0; l < NSCL; l++) sc_l[l][lk_sli[1][l]] <= sc_upd(sc_l[l][lk_sli[1][l]], c_taken);
          if (lk_scpred[1] != c_taken) begin
            if (sc_tc == 6'sd31) begin sc_tc <= '0; if (sc_thres < 10'd1000) sc_thres <= sc_thres + 10'd1; end
            else sc_tc <= sc_tc + 6'sd1;
          end else begin
            if (sc_tc == -6'sd32) begin sc_tc <= '0; if (sc_thres > 10'd6) sc_thres <= sc_thres - 10'd1; end
            else sc_tc <= sc_tc - 6'sd1;
          end
        end
      end
    end
  end

endmodule
