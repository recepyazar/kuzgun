// ============================================================================
// TAGE-SC-L conditional branch direction predictor
// ----------------------------------------------------------------------------
// Algorithm follows A. Seznec, "TAGE-SC-L Branch Predictors Again" (CBP-5,
// 2016), adapted for RISC-V (pc>>1 is used as the branch address):
//  * TAGE : bimodal base + NT partially-tagged tables with geometric history
//           lengths; the global history receives 2 bits per branch
//           (3 for indirect jumps) that mix direction and PC bits, plus a
//           27-bit path history; use-alt-on-newly-allocated; u-bit aging
//  * L    : loop predictor (4-way), speculative iteration counters
//  * SC   : statistical corrector: 3 bias tables, global (backward-taken)
//           GEHL, path GEHL, local GEHL; per-PC adaptive threshold;
//           FirstH/SecondH chooser counters
//
// Operation model (hardware specific)
//  * Port P is looked up at DECODE using the speculative state; when the
//    decode slot fires the speculative histories advance with the predicted
//    outcome.
//  * At COMMIT the branch is looked up again (port C) using the committed
//    state, which equals the state it saw at prediction time; the re-read
//    drives the classic update with the actual outcome.
//  * On a flush, speculative state := committed state (no checkpoints).
// ============================================================================
module kz_tage_sc_l #(
  parameter int NT      = 12,     // tagged tables
  parameter int LOGT    = 11,     // log2 entries per tagged table
  parameter int LOGB    = 13,     // log2 bimodal entries
  parameter int GHR_LEN = 2048
) (
  input  logic        clk,
  input  logic        rst_n,
  // ---- prediction (decode) ----
  input  logic [63:0] p_pc,
  output logic        p_taken,
  output logic [2:0]  p_src,      // 0 bim, 1 tage, 2 alt, 3 loop, 4 sc (stats)
  // ---- speculative history update (decode fire) ----
  input  logic        s_valid,
  input  logic [63:0] s_pc,       // must equal p_pc
  input  logic [1:0]  s_type,     // 0 direct uncond, 1 conditional, 2 indirect
  input  logic        s_taken,
  input  logic [63:0] s_target,
  // ---- commit update ----
  input  logic        c_valid,
  input  logic [63:0] c_pc,
  input  logic [1:0]  c_type,
  input  logic        c_taken,
  input  logic [63:0] c_target,
  // ---- flush ----
  input  logic        flush,
  output logic        ready       // low for one cycle after a flush (state copy)
);
  // --------------------------------------------------------------------------
  // Configuration
  // --------------------------------------------------------------------------
  function automatic int HL(input int i);   // history lengths (bits)
    case (i)
      0: return 6;     1: return 10;    2: return 17;    3: return 29;
      4: return 50;    5: return 84;    6: return 143;   7: return 242;
      8: return 411;   9: return 697;   10: return 1182; default: return 2000;
    endcase
  endfunction
  function automatic int TW(input int i);   // tag widths
    case (i)
      0: return 9;  1: return 9;  2: return 10; 3: return 10;
      4: return 11; 5: return 11; 6: return 12; 7: return 12;
      8: return 13; 9: return 13; 10: return 14; default: return 14;
    endcase
  endfunction

  localparam int TE = 1 << LOGT;
  localparam int BE = 1 << LOGB;
  localparam int PHW = 27;              // path history width

  // SC
  localparam int PW       = 6;          // SC counter width
  localparam int LOGBIAS  = 8;
  localparam int NG = 3, LOGG_SC = 10;  // global GEHL (backward-taken history)
  localparam int NP = 3, LOGP_SC = 9;   // path GEHL
  localparam int NL = 3, LOGL_SC = 10;  // local GEHL
  localparam int LHLEN    = 11;
  localparam int LOGLOCAL = 8;
  localparam int LOGUPD   = 6;          // per-PC threshold table
  function automatic int GML(input int i); case (i) 0: return 40; 1: return 24; default: return 10; endcase endfunction
  function automatic int PML(input int i); case (i) 0: return 25; 1: return 16; default: return 9;  endcase endfunction
  function automatic int LML(input int i); case (i) 0: return 11; 1: return 6;  default: return 3;  endcase endfunction

  // Loop predictor
  localparam int LSETS = 8;
  localparam int LWAYS = 4;
  localparam int LITW  = 10;
  localparam int LTAGW = 10;
  localparam int CONFLOOP = 15;

  // --------------------------------------------------------------------------
  // Storage
  // --------------------------------------------------------------------------
  logic [2:0]  tctr [NT][TE];
  logic [13:0] ttag [NT][TE];
  logic [1:0]  tu   [NT][TE];
  logic [1:0]  bim  [BE];
  // use-alt-on-newly-allocated counters, indexed by provider group and the
  // confidence of the alternate prediction (as in the reference)
  logic signed [4:0] use_alt [8];

  logic signed [PW-1:0] sc_b   [1<<LOGBIAS];
  logic signed [PW-1:0] sc_bsk [1<<LOGBIAS];
  logic signed [PW-1:0] sc_bb  [1<<LOGBIAS];
  logic signed [PW-1:0] sc_g   [NG][1<<LOGG_SC];
  logic signed [PW-1:0] sc_p   [NP][1<<LOGP_SC];
  logic signed [PW-1:0] sc_l   [NL][1<<LOGL_SC];
  logic signed [11:0]   upd_thr;                 // updatethreshold (x8)
  logic signed [7:0]    pupd_thr [1<<LOGUPD];
  logic signed [6:0]    first_h, second_h;

  logic [LTAGW-1:0] l_tag   [LSETS][LWAYS];
  logic [LITW-1:0]  l_nb    [LSETS][LWAYS];    // NbIter
  logic [LITW-1:0]  l_cur_c [LSETS][LWAYS];    // CurrentIter (committed)
  logic [LITW-1:0]  l_cur_s [LSETS][LWAYS];    // CurrentIter (speculative)
  logic [3:0]       l_conf  [LSETS][LWAYS];
  logic [2:0]       l_age   [LSETS][LWAYS];
  logic             l_dir   [LSETS][LWAYS];
  logic signed [6:0] with_loop;

  // histories: [0] = speculative, [1] = committed
  logic [GHR_LEN-1:0] ghr   [2];
  logic [PHW-1:0]     phist [2];
  logic [63:0]        sgh   [2];               // SC global (backward taken) history
  logic [15:0]        fidx  [2][NT];
  logic [15:0]        ft1   [2][NT];
  logic [15:0]        ft2   [2][NT];
  logic [LHLEN-1:0]   lhist [2][1<<LOGLOCAL];

  logic [15:0] lfsr;
  logic [10:0] tick;          // u-reset pressure counter (reference TICK)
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

  // Seznec's F(): path history hash for table 'bank'
  function automatic logic [LOGT-1:0] fpath(input logic [PHW-1:0] ph, input int size, input int bank);
    logic [31:0] a, a1, a2;
    int b;
    b = bank % LOGT;
    a  = 32'(ph) & ((32'd1 << size) - 32'd1);
    a1 = a & ((32'd1 << LOGT) - 32'd1);
    a2 = a >> LOGT;
    a2 = ((a2 << b) & ((32'd1 << LOGT) - 32'd1)) + (a2 >> (LOGT - b));
    a  = a1 ^ a2;
    a  = ((a << b) & ((32'd1 << LOGT) - 32'd1)) + (a >> (LOGT - b));
    return a[LOGT-1:0];
  endfunction

  // GEHL index (GINDEX)
  function automatic logic [15:0] gehl_idx(input logic [63:0] pc, input logic [63:0] bh, input int len,
                                           input int i, input int nbr, input int logs);
    logic [63:0] h, x;
    int sz;
    h = (len >= 64) ? bh : (bh & ((64'd1 << len) - 64'd1));
    x = pc ^ h ^ (h >> (8 - i)) ^ (h >> (16 - 2*i)) ^ (h >> (24 - 3*i)) ^ (h >> (32 - 3*i)) ^ (h >> (40 - 4*i));
    sz = logs - ((i >= nbr - 2) ? 1 : 0);
    return 16'(x & ((64'd1 << sz) - 64'd1));
  endfunction

  function automatic logic [2:0] ctr_upd3(input logic [2:0] c, input logic t);
    if (t) return (c == 3'd7) ? c : c + 3'd1;
    else   return (c == 3'd0) ? c : c - 3'd1;
  endfunction
  function automatic logic [1:0] ctr_upd2(input logic [1:0] c, input logic t);
    if (t) return (c == 2'd3) ? c : c + 2'd1;
    else   return (c == 2'd0) ? c : c - 2'd1;
  endfunction
  function automatic logic signed [PW-1:0] sc_upd(input logic signed [PW-1:0] c, input logic t);
    if (t) return (c == {1'b0, {(PW-1){1'b1}}}) ? c : c + 1;
    else   return (c == {1'b1, {(PW-1){1'b0}}}) ? c : c - 1;
  endfunction
  function automatic logic signed [6:0] s7_upd(input logic signed [6:0] c, input logic t);
    if (t) return (c == 7'sd63) ? c : c + 7'sd1;
    else   return (c == -7'sd64) ? c : c - 7'sd1;
  endfunction

  // --------------------------------------------------------------------------
  // Lookup (two ports: 0 = predict/speculative, 1 = commit/committed)
  // --------------------------------------------------------------------------
  logic [63:0]        lk_pc   [2];
  logic [LOGT-1:0]    lk_idx  [2][NT];
  logic [13:0]        lk_tag  [2][NT];
  logic [NT-1:0]      lk_hit  [2];
  logic [LOGB-1:0]    lk_bidx [2];
  int                 lk_prov [2];     // -1 = none (bimodal)
  int                 lk_alt  [2];
  logic               lk_provpred [2], lk_altpred [2], lk_tagepred [2], lk_weak [2];
  logic               lk_hconf [2], lk_mconf [2], lk_lconf [2];
  logic [2:0]         lk_uai [2];      // use_alt index
  // loop
  logic [$clog2(LSETS)-1:0] lk_lset [2];
  logic [LTAGW-1:0]   lk_ltag [2];
  logic               lk_lhit [2];
  int                 lk_lway [2];
  logic               lk_lvalid [2], lk_lpred [2];
  logic               lk_inter [2];
  logic               lk_useloop [2];
  // SC
  logic [LOGBIAS-1:0] lk_bi [2], lk_bsk [2], lk_bb [2];
  logic [15:0]        lk_gi [2][NG], lk_pi [2][NP], lk_li [2][NL];
  logic [LOGUPD-1:0]  lk_ui [2];
  logic signed [12:0] lk_sum [2];
  logic signed [12:0] lk_thr [2];
  logic               lk_scpred [2];
  logic               lk_final [2];
  logic [2:0]         lk_src [2];

  assign lk_pc[0] = p_pc;
  assign lk_pc[1] = c_pc;

  for (genvar p = 0; p < 2; p++) begin : g_port
    always_comb begin
      logic [63:0] pch;
      logic [LHLEN-1:0] lh;
      logic [12:0] absum;
      pch = lk_pc[p] >> 1;
      // ---------------- TAGE ----------------
      for (int i = 0; i < NT; i++) begin
        int pl;
        pl = (HL(i) < PHW) ? HL(i) : PHW;
        lk_idx[p][i] = LOGT'(pch) ^ LOGT'(pch >> ((LOGT > i ? LOGT - i : i - LOGT) + 1)) ^
                       LOGT'(fidx[p][i]) ^ fpath(phist[p], pl, i);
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
      begin
        logic altconf;
        if (lk_alt[p] >= 0) begin
          logic [2:0] ac;
          ac = tctr[lk_alt[p]][lk_idx[p][lk_alt[p]]];
          lk_altpred[p] = ac[2];
          altconf = !((ac == 3'd3) || (ac == 3'd4));
        end else begin
          lk_altpred[p] = bim[lk_bidx[p]][1];
          altconf = (bim[lk_bidx[p]] == 2'd0) || (bim[lk_bidx[p]] == 2'd3);
        end
        lk_uai[p] = {2'((lk_prov[p] < 0 ? 0 : lk_prov[p]) / 4), altconf};
      end
      if (lk_prov[p] >= 0) begin
        logic [2:0] c;
        c = tctr[lk_prov[p]][lk_idx[p][lk_prov[p]]];
        lk_provpred[p] = c[2];
        lk_weak[p]     = (c == 3'd3) || (c == 3'd4);
        lk_tagepred[p] = (lk_weak[p] && use_alt[lk_uai[p]] >= 0) ? lk_altpred[p] : lk_provpred[p];
        lk_hconf[p]    = (c == 3'd0) || (c == 3'd7);
        lk_mconf[p]    = (c == 3'd1) || (c == 3'd6);
        lk_lconf[p]    = lk_weak[p];
      end else begin
        logic [1:0] b;
        b = bim[lk_bidx[p]];
        lk_provpred[p] = b[1];
        lk_weak[p]     = 1'b0;
        lk_tagepred[p] = b[1];
        lk_hconf[p]    = (b == 2'd0) || (b == 2'd3);
        lk_mconf[p]    = 1'b0;
        lk_lconf[p]    = !lk_hconf[p];
      end
      // ---------------- Loop ----------------
      lk_lset[p] = $clog2(LSETS)'(pch);
      lk_ltag[p] = LTAGW'(pch >> $clog2(LSETS)) ^ LTAGW'(pch >> ($clog2(LSETS) + LTAGW));
      lk_lhit[p] = 1'b0;
      lk_lway[p] = 0;
      for (int w = 0; w < LWAYS; w++)
        if (l_tag[lk_lset[p]][w] == lk_ltag[p] && l_age[lk_lset[p]][w] != 3'd0) begin
          lk_lhit[p] = 1'b1; lk_lway[p] = w;
        end
      begin
        logic [LITW-1:0] cur, nb;
        logic [3:0] cf;
        cur = (p == 0) ? l_cur_s[lk_lset[p]][lk_lway[p]] : l_cur_c[lk_lset[p]][lk_lway[p]];
        nb  = l_nb[lk_lset[p]][lk_lway[p]];
        cf  = l_conf[lk_lset[p]][lk_lway[p]];
        lk_lvalid[p] = lk_lhit[p] && ((cf == 4'(CONFLOOP)) || (int'(cf) * int'(nb) > 128));
        lk_lpred[p]  = ((cur + 1'b1) == nb) ? !l_dir[lk_lset[p]][lk_lway[p]] : l_dir[lk_lset[p]][lk_lway[p]];
      end
      lk_useloop[p] = lk_lvalid[p] && (with_loop >= 0);
      lk_inter[p]   = lk_useloop[p] ? lk_lpred[p] : lk_tagepred[p];
      // ---------------- SC ----------------
      lh = lhist[p][LOGLOCAL'(pch ^ (pch >> 2))];
      lk_bi[p]  = LOGBIAS'(((((pch ^ (pch >> 2)) << 1) ^ 64'(lk_lconf[p] & (lk_provpred[p] != lk_altpred[p]))) << 1)
                           + 64'(lk_inter[p]));
      lk_bsk[p] = LOGBIAS'(((((pch ^ (pch >> (LOGBIAS - 2))) << 1) ^ 64'(lk_hconf[p])) << 1) + 64'(lk_inter[p]));
      lk_bb[p]  = LOGBIAS'(64'(lk_inter[p]) + (64'((lk_prov[p] + 2) / 4) << 4) + (64'(lk_hconf[p]) << 1) +
                           (64'(lk_lconf[p]) << 2) + (64'(lk_alt[p] >= 0) << 3) + ((pch ^ (pch >> 2)) << 7));
      for (int i = 0; i < NG; i++) lk_gi[p][i] = gehl_idx((pch << 1) + 64'(lk_inter[p]), sgh[p], GML(i), i, NG, LOGG_SC);
      for (int i = 0; i < NP; i++) lk_pi[p][i] = gehl_idx(pch, 64'(phist[p]), PML(i), i, NP, LOGP_SC);
      for (int i = 0; i < NL; i++) lk_li[p][i] = gehl_idx(pch, 64'(lh), LML(i), i, NL, LOGL_SC);
      lk_ui[p] = LOGUPD'(pch ^ (pch >> 2));

      lk_sum[p] = 13'sd0;
      lk_sum[p] += 13'(2 * sc_b[lk_bi[p]] + 1);
      lk_sum[p] += 13'(2 * sc_bsk[lk_bsk[p]] + 1);
      lk_sum[p] += 13'(2 * sc_bb[lk_bb[p]] + 1);
      for (int i = 0; i < NG; i++) lk_sum[p] += 13'(2 * sc_g[i][lk_gi[p][i]] + 1);
      for (int i = 0; i < NP; i++) lk_sum[p] += 13'(2 * sc_p[i][lk_pi[p][i]] + 1);
      for (int i = 0; i < NL; i++) lk_sum[p] += 13'(2 * sc_l[i][lk_li[p][i]] + 1);
      lk_scpred[p] = (lk_sum[p] >= 0);
      lk_thr[p] = 13'(upd_thr >>> 3) + 13'(pupd_thr[lk_ui[p]]);
      absum = lk_sum[p][12] ? -lk_sum[p] : lk_sum[p];

      // chooser (identical to the reference)
      lk_final[p] = lk_inter[p];
      lk_src[p]   = lk_useloop[p] ? 3'd3 : (lk_prov[p] < 0 ? 3'd0 :
                    ((lk_weak[p] && use_alt[lk_uai[p]] >= 0) ? 3'd2 : 3'd1));
      if (lk_inter[p] != lk_scpred[p]) begin
        logic use_sc;
        use_sc = 1'b1;
        if (lk_hconf[p]) begin
          if ($signed(absum) < (lk_thr[p] >>> 2)) use_sc = 1'b0;
          else if ($signed(absum) < (lk_thr[p] >>> 1)) use_sc = (second_h < 0);
        end
        if (lk_mconf[p] && ($signed(absum) < (lk_thr[p] >>> 2))) use_sc = (first_h < 0);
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
  // History update (shared by the speculative and the committed copies)
  // --------------------------------------------------------------------------
  typedef struct {
    logic [GHR_LEN-1:0] ghr;
    logic [PHW-1:0]     phist;
    logic [15:0]        fidx [NT];
    logic [15:0]        ft1  [NT];
    logic [15:0]        ft2  [NT];
  } ghist_t;

  function automatic ghist_t hist_next(input ghist_t h, input logic [63:0] pc, input logic [1:0] typ,
                                       input logic taken);
    ghist_t n;
    logic [63:0] pch;
    logic [63:0] t, path;
    int maxt;
    n = h;
    pch  = pc >> 1;
    t    = (pch ^ (pch >> 2)) ^ 64'(taken);
    path = pch ^ (pch >> 2) ^ (pch >> 4);
    maxt = (typ == 2'd2) ? 3 : 2;
    for (int k = 0; k < 3; k++) begin
      if (k < maxt) begin
        logic dir;
        dir = t[0];
        t = t >> 1;
        for (int i = 0; i < NT; i++) begin
          n.fidx[i] = fold_upd(n.fidx[i], LOGT,      HL(i), dir, n.ghr[HL(i)-1]);
          n.ft1[i]  = fold_upd(n.ft1[i],  TW(i),     HL(i), dir, n.ghr[HL(i)-1]);
          n.ft2[i]  = fold_upd(n.ft2[i],  TW(i) - 1, HL(i), dir, n.ghr[HL(i)-1]);
        end
        n.ghr   = {n.ghr[GHR_LEN-2:0], dir};
        n.phist = (n.phist << 1) ^ PHW'(path & 64'd127);
        path = path >> 1;
      end
    end
    return n;
  endfunction

  ghist_t hs_cur, hs_nxt, hc_cur, hc_nxt;
  always_comb begin
    hs_cur.ghr = ghr[0]; hs_cur.phist = phist[0];
    hc_cur.ghr = ghr[1]; hc_cur.phist = phist[1];
    for (int i = 0; i < NT; i++) begin
      hs_cur.fidx[i] = fidx[0][i]; hs_cur.ft1[i] = ft1[0][i]; hs_cur.ft2[i] = ft2[0][i];
      hc_cur.fidx[i] = fidx[1][i]; hc_cur.ft1[i] = ft1[1][i]; hc_cur.ft2[i] = ft2[1][i];
    end
    hs_nxt = hist_next(hs_cur, s_pc, s_type, s_taken);
    hc_nxt = hist_next(hc_cur, c_pc, c_type, c_taken);
  end

  // --------------------------------------------------------------------------
  // Commit-side update decisions (combinational)
  // --------------------------------------------------------------------------
  logic        c_cond;
  assign c_cond = c_valid && (c_type == 2'd1);

  logic        cu_alloc;
  logic [12:0] cu_absum;
  logic        cu_sc_upd;
  assign cu_absum  = lk_sum[1][12] ? -lk_sum[1] : lk_sum[1];
  assign cu_sc_upd = c_cond && ((lk_scpred[1] != c_taken) || ($signed(cu_absum) < lk_thr[1]));

  always_comb begin
    cu_alloc = c_cond && (lk_tagepred[1] != c_taken) && (lk_prov[1] < NT - 1);
    if (lk_prov[1] >= 0 && lk_weak[1] && (lk_provpred[1] == c_taken)) cu_alloc = 1'b0;
    // final prediction correct: allocate only rarely
    if (lk_final[1] == c_taken && lfsr[4:0] != 5'd0) cu_alloc = 1'b0;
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
      for (int j = 0; j < 8; j++) use_alt[j] <= '0;
      // Initial SC state as in the reference: the bias tables start out
      // agreeing with the TAGE/loop prediction (index bit 0), so the SC only
      // overrides once it has learnt something.
      for (int j = 0; j < (1<<LOGBIAS); j++) begin
        case (j & 3)
          0: begin sc_b[j] <= -6'sd32; sc_bsk[j] <= -6'sd8;  sc_bb[j] <= -6'sd32; end
          1: begin sc_b[j] <=  6'sd31; sc_bsk[j] <=  6'sd7;  sc_bb[j] <=  6'sd31; end
          2: begin sc_b[j] <= -6'sd1;  sc_bsk[j] <= -6'sd32; sc_bb[j] <= -6'sd1;  end
          default: begin sc_b[j] <= 6'sd0; sc_bsk[j] <= 6'sd31; sc_bb[j] <= 6'sd0; end
        endcase
      end
      for (int i = 0; i < NG; i++) for (int j = 0; j < (1<<LOGG_SC); j++) sc_g[i][j] <= (j & 1) ? 6'sd0 : -6'sd1;
      for (int i = 0; i < NP; i++) for (int j = 0; j < (1<<LOGP_SC); j++) sc_p[i][j] <= '0;
      for (int i = 0; i < NL; i++) for (int j = 0; j < (1<<LOGL_SC); j++) sc_l[i][j] <= (j & 1) ? 6'sd0 : -6'sd1;
      upd_thr <= 12'sd280;
      for (int j = 0; j < (1<<LOGUPD); j++) pupd_thr[j] <= '0;
      first_h <= '0; second_h <= '0;
      for (int s = 0; s < LSETS; s++) for (int w = 0; w < LWAYS; w++) begin
        l_tag[s][w] <= '0; l_nb[s][w] <= '0; l_cur_c[s][w] <= '0; l_cur_s[s][w] <= '0;
        l_conf[s][w] <= '0; l_age[s][w] <= '0; l_dir[s][w] <= '0;
      end
      with_loop <= -7'sd1;
      for (int p = 0; p < 2; p++) begin
        ghr[p] <= '0; phist[p] <= '0; sgh[p] <= '0;
        for (int i = 0; i < NT; i++) begin fidx[p][i] <= '0; ft1[p][i] <= '0; ft2[p][i] <= '0; end
        for (int j = 0; j < (1<<LOGLOCAL); j++) lhist[p][j] <= '0;
      end
      lfsr <= 16'hACE1;
      tick <= '0;
      flush_d <= 1'b0;
    end else begin
      flush_d <= flush;
      lfsr <= {lfsr[14:0], lfsr[15] ^ lfsr[13] ^ lfsr[12] ^ lfsr[10]};

      // ================= speculative history =================
      // The copy happens one cycle after the flush so that the committed
      // state already contains the update of the instruction that flushed.
      if (flush_d) begin
        ghr[0] <= ghr[1]; phist[0] <= phist[1]; sgh[0] <= sgh[1];
        fidx[0] <= fidx[1]; ft1[0] <= ft1[1]; ft2[0] <= ft2[1];
        lhist[0] <= lhist[1];
        l_cur_s <= l_cur_c;
      end else if (s_valid) begin
        ghr[0] <= hs_nxt.ghr; phist[0] <= hs_nxt.phist;
        for (int i = 0; i < NT; i++) begin
          fidx[0][i] <= hs_nxt.fidx[i]; ft1[0][i] <= hs_nxt.ft1[i]; ft2[0][i] <= hs_nxt.ft2[i];
        end
        if (s_type == 2'd1) begin
          logic [63:0] sh;
          sh = s_pc >> 1;
          sgh[0] <= {sgh[0][62:0], s_taken & (s_target < s_pc)};
          lhist[0][LOGLOCAL'(sh ^ (sh >> 2))] <= {lhist[0][LOGLOCAL'(sh ^ (sh >> 2))][LHLEN-2:0], s_taken};
          // loop speculative iteration count (port 0 looks up s_pc)
          if (lk_lhit[0]) begin
            if (s_taken != l_dir[lk_lset[0]][lk_lway[0]]) l_cur_s[lk_lset[0]][lk_lway[0]] <= '0;
            else l_cur_s[lk_lset[0]][lk_lway[0]] <= l_cur_s[lk_lset[0]][lk_lway[0]] + 1'b1;
          end
        end
      end

      // ================= committed history =================
      if (c_valid) begin
        ghr[1] <= hc_nxt.ghr; phist[1] <= hc_nxt.phist;
        for (int i = 0; i < NT; i++) begin
          fidx[1][i] <= hc_nxt.fidx[i]; ft1[1][i] <= hc_nxt.ft1[i]; ft2[1][i] <= hc_nxt.ft2[i];
        end
      end

      if (c_cond) begin
        logic [63:0] ch;
        ch = c_pc >> 1;
        sgh[1] <= {sgh[1][62:0], c_taken & (c_target < c_pc)};
        lhist[1][LOGLOCAL'(ch ^ (ch >> 2))] <= {lhist[1][LOGLOCAL'(ch ^ (ch >> 2))][LHLEN-2:0], c_taken};

        // ---------------- SC chooser & tables ----------------
        if (lk_inter[1] != lk_scpred[1]) begin
          if ($signed(cu_absum) < lk_thr[1] && lk_hconf[1] &&
              $signed(cu_absum) < (lk_thr[1] >>> 1) && $signed(cu_absum) >= (lk_thr[1] >>> 2))
            second_h <= s7_upd(second_h, lk_inter[1] == c_taken);
          if (lk_mconf[1] && $signed(cu_absum) < (lk_thr[1] >>> 2))
            first_h <= s7_upd(first_h, lk_inter[1] == c_taken);
        end
        if (cu_sc_upd) begin
          if (lk_scpred[1] != c_taken) begin
            if (upd_thr != 12'sd2047) upd_thr <= upd_thr + 12'sd1;
            if (pupd_thr[lk_ui[1]] != 8'sd127) pupd_thr[lk_ui[1]] <= pupd_thr[lk_ui[1]] + 8'sd1;
          end else begin
            if (upd_thr != -12'sd2048) upd_thr <= upd_thr - 12'sd1;
            if (pupd_thr[lk_ui[1]] != -8'sd128) pupd_thr[lk_ui[1]] <= pupd_thr[lk_ui[1]] - 8'sd1;
          end
          sc_b[lk_bi[1]]   <= sc_upd(sc_b[lk_bi[1]],   c_taken);
          sc_bsk[lk_bsk[1]] <= sc_upd(sc_bsk[lk_bsk[1]], c_taken);
          sc_bb[lk_bb[1]]  <= sc_upd(sc_bb[lk_bb[1]],  c_taken);
          for (int i = 0; i < NG; i++) sc_g[i][lk_gi[1][i]] <= sc_upd(sc_g[i][lk_gi[1][i]], c_taken);
          for (int i = 0; i < NP; i++) sc_p[i][lk_pi[1][i]] <= sc_upd(sc_p[i][lk_pi[1][i]], c_taken);
          for (int i = 0; i < NL; i++) sc_l[i][lk_li[1][i]] <= sc_upd(sc_l[i][lk_li[1][i]], c_taken);
        end

        // ---------------- TAGE ----------------
        if (lk_prov[1] >= 0) begin
          int pv; logic [LOGT-1:0] pi;
          pv = lk_prov[1]; pi = lk_idx[1][pv];
          if (lk_weak[1] && (lk_provpred[1] != lk_altpred[1])) begin
            if (lk_altpred[1] == c_taken) use_alt[lk_uai[1]] <= (use_alt[lk_uai[1]] == 5'sd15)  ? use_alt[lk_uai[1]] : use_alt[lk_uai[1]] + 5'sd1;
            else                          use_alt[lk_uai[1]] <= (use_alt[lk_uai[1]] == -5'sd16) ? use_alt[lk_uai[1]] : use_alt[lk_uai[1]] - 5'sd1;
          end
          tctr[pv][pi] <= ctr_upd3(tctr[pv][pi], c_taken);
          if (tu[pv][pi] == 2'd0) begin
            if (lk_alt[1] >= 0)
              tctr[lk_alt[1]][lk_idx[1][lk_alt[1]]] <= ctr_upd3(tctr[lk_alt[1]][lk_idx[1][lk_alt[1]]], c_taken);
            else
              bim[lk_bidx[1]] <= ctr_upd2(bim[lk_bidx[1]], c_taken);
          end
          if (lk_provpred[1] != lk_altpred[1]) begin
            tu[pv][pi] <= (lk_provpred[1] == c_taken) ? 2'd1 : 2'd0;   // 1-bit useful
          end
        end else begin
          bim[lk_bidx[1]] <= ctr_upd2(bim[lk_bidx[1]], c_taken);
        end

        // allocation (reference policy): start one or two tables above the
        // provider, allocate at most two entries (skipping one table after
        // each), only replace entries with u == 0 and a weak counter (decay
        // the counter otherwise); TICK tracks failed attempts and triggers a
        // global u reset.
        if (cu_alloc) begin
          int  i0, na, pen;
          logic skip;
          i0 = lk_prov[1] + 1 + ((lfsr[6:5] == 2'd0) ? 1 : 0);
          na = 0; pen = 0; skip = 1'b0;
          for (int i = 0; i < NT; i++) begin
            if (i >= i0 && na < 2) begin
              if (skip) skip = 1'b0;
              else if (tu[i][lk_idx[1][i]] == 2'd0) begin
                logic [2:0] oc;
                oc = tctr[i][lk_idx[1][i]];
                if (oc >= 3'd2 && oc <= 3'd5) begin
                  ttag[i][lk_idx[1][i]] <= lk_tag[1][i];
                  tctr[i][lk_idx[1][i]] <= c_taken ? 3'd4 : 3'd3;
                  na++;
                  skip = 1'b1;
                end else begin
                  tctr[i][lk_idx[1][i]] <= oc[2] ? oc - 3'd1 : oc + 3'd1;
                end
              end else begin
                pen++;
              end
            end
          end
          begin
            int t;
            t = int'(tick) + pen - 2 * na;
            if (t < 0) t = 0;
            if (t >= 1024) begin
              t = 0;
              for (int i = 0; i < NT; i++) for (int j = 0; j < TE; j++) tu[i][j] <= 2'd0;
            end
            tick <= 11'(t);
          end
        end

        // ---------------- Loop ----------------
        if (lk_lhit[1]) begin
          int s, w;
          logic [LITW-1:0] cur;
          logic freed;
          s = lk_lset[1]; w = lk_lway[1];
          freed = 1'b0;
          if (lk_lvalid[1]) begin
            if (lk_lpred[1] != c_taken) begin
              l_nb[s][w] <= '0; l_age[s][w] <= '0; l_conf[s][w] <= '0; l_cur_c[s][w] <= '0;
              freed = 1'b1;
            end
            if (lk_lpred[1] != lk_tagepred[1])
              with_loop <= s7_upd(with_loop, lk_lpred[1] == c_taken);
          end
          if (!freed) begin
            logic [LITW-1:0] nb;
            logic [3:0]      cf;
            logic [2:0]      ag;
            logic            dr;
            nb = l_nb[s][w]; cf = l_conf[s][w]; ag = l_age[s][w]; dr = l_dir[s][w];
            if (lk_lvalid[1] && ((lk_lpred[1] != lk_tagepred[1]) || lfsr[2:0] == 3'd0) && ag != 3'd7) ag = ag + 3'd1;
            cur = l_cur_c[s][w] + 1'b1;
            if (cur > nb) begin
              cf = '0; nb = '0;          // treat like the first encounter
            end
            if (c_taken != dr) begin
              if (cur == nb) begin
                if (cf != 4'(CONFLOOP)) cf = cf + 4'd1;
                if (nb < 3) begin        // do not predict 1- or 2-iteration loops
                  dr = c_taken; nb = '0; ag = '0; cf = '0;
                end
              end else if (nb == '0) begin
                cf = '0; nb = cur;        // first complete nest
              end else begin
                nb = '0; cf = '0;         // different trip count: forget
              end
              cur = '0;
            end
            l_cur_c[s][w] <= cur;
            l_nb[s][w]    <= nb;
            l_conf[s][w]  <= cf;
            l_age[s][w]   <= ag;
            l_dir[s][w]   <= dr;
          end
        end else if (lk_final[1] != c_taken && lfsr[9:8] == 2'd0) begin
          // allocate on a misprediction (assume a loop exit)
          int s;
          logic done;
          s = lk_lset[1];
          done = 1'b0;
          for (int k = 0; k < LWAYS; k++) begin
            int w;
            w = (k + int'(lfsr[1:0])) % LWAYS;
            if (!done && l_age[s][w] == 3'd0) begin
              done = 1'b1;
              l_tag[s][w] <= lk_ltag[1]; l_dir[s][w] <= !c_taken; l_nb[s][w] <= '0;
              l_cur_c[s][w] <= '0; l_cur_s[s][w] <= '0; l_conf[s][w] <= '0; l_age[s][w] <= 3'd7;
            end
          end
          if (!done)
            for (int w = 0; w < LWAYS; w++) if (l_age[s][w] != 3'd0) l_age[s][w] <= l_age[s][w] - 3'd1;
        end
      end
    end
  end

endmodule
