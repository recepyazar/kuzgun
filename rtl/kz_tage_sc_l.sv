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
// Storage
//  * SRAM (kz_sram_2r1w: two read ports, one write port; port A serves
//    predictions, port B the commit-time re-read): the NT tagged tables
//    ({tag, ctr}), the bimodal table (4 counters per word) and the nine SC
//    GEHL tables (the global GEHL keeps the two counters that differ only in
//    the TAGE-prediction index bit in one word, so it can be read before the
//    TAGE result is known).  The arrays are initialised one row per cycle
//    while reset is held.  shared_rd (+bp-1rd) makes both reads use port A,
//    arbitrated (a single-copy 1R1W array).
//  * flops: useful bits (flash-cleared by the u reset), the small SC bias /
//    threshold tables, the loop predictor, the histories.
//
// Operation model
//  * Prediction: decode names (r_pc) the branch it expects to look up in the
//    next cycle; the arrays are read with that pc and the speculative history
//    of the next cycle, and the words are held until decode uses them
//    (p_ok = the held words belong to p_pc).  When the guess was wrong decode
//    waits one cycle while the right words are read.
//  * When the decode slot fires the speculative histories advance with the
//    predicted outcome.
//  * At COMMIT the table indices are computed from the committed history
//    (which equals the history the branch saw at prediction) and the tables
//    are re-read (port B); the update happens in the following cycle (U
//    stage, read data forwarded from the previous cycle's writes).  With a
//    shared read port the committed branches wait in a queue for a free
//    read cycle; the queue applies back-pressure to commit (c_ready).
//  * On a flush, speculative state := committed state (no checkpoints) one
//    cycle later; updates still in the queue or the U stage at that point
//    also update the speculative loop iteration counters, and conditional
//    branches wait until they are done.
// ============================================================================
module kz_tage_sc_l #(
  parameter int NT      = 12,     // tagged tables
  parameter int LOGT    = 11,     // log2 entries per tagged table
  parameter int LOGB    = 13,     // log2 bimodal entries
  parameter int GHR_LEN = 2048,
  parameter int UQN     = 8       // commit update queue
) (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        shared_rd,  // 1: updates re-read through the prediction read port (arbitrated)
  // ---- array read for the next cycle's prediction ----
  input  logic        r_valid,
  input  logic [63:0] r_pc,
  // ---- prediction (decode) ----
  input  logic [63:0] p_pc,
  output logic        p_ok,       // the words for p_pc are available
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
  output logic        c_ready,    // a conditional branch may commit this cycle
  // ---- flush ----
  input  logic        flush,
  output logic        ready       // speculative state valid (low after a flush until restored)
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
  localparam int TEW = 17;              // tagged entry word: {tag[13:0], ctr[2:0]}
  localparam int BROWS = BE / 4;        // bimodal words (4 counters each)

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

  localparam int INIT_N = TE;           // init sweep length (largest array depth)
  localparam int UQW = $clog2(UQN);

  // --------------------------------------------------------------------------
  // Flop storage
  // --------------------------------------------------------------------------
  // (the useful bits are SRAM arrays, see g_u below)
  // use-alt-on-newly-allocated counters, indexed by provider group and the
  // confidence of the alternate prediction (as in the reference)
  logic signed [4:0] use_alt [8];

  logic signed [PW-1:0] sc_b   [1<<LOGBIAS];
  logic signed [PW-1:0] sc_bsk [1<<LOGBIAS];
  logic signed [PW-1:0] sc_bb  [1<<LOGBIAS];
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
  logic        flush_d;       // restore the speculative state this cycle
  logic [UQW:0] pre_n;        // queued updates older than the last restore (loop sync)
  // SRAM initialisation: while reset is held, a free-running counter writes
  // the reset value to every row (reset must be held for >= INIT_N cycles)
  logic        init_v;
  logic [$clog2(INIT_N)-1:0] init_i;
  assign init_v = !rst_n;
  always_ff @(posedge clk) init_i <= init_i + 1'b1;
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

  function automatic logic [LOGT-1:0] t_index(input logic [63:0] pch, input logic [15:0] fi,
                                              input logic [PHW-1:0] ph, input int i);
    int pl;
    pl = (HL(i) < PHW) ? HL(i) : PHW;
    return LOGT'(pch) ^ LOGT'(pch >> ((LOGT > i ? LOGT - i : i - LOGT) + 1)) ^ LOGT'(fi) ^ fpath(ph, pl, i);
  endfunction
  function automatic logic [13:0] t_tagf(input logic [63:0] pch, input logic [15:0] f1, input logic [15:0] f2,
                                         input int i);
    return (14'(pch) ^ 14'(f1) ^ 14'(f2 << 1)) & ((14'd1 << TW(i)) - 14'd1);
  endfunction
  function automatic logic [LOGLOCAL-1:0] lh_idx(input logic [63:0] pch);
    return LOGLOCAL'(pch ^ (pch >> 2));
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
  // Update queue (committed conditional branches, indices precomputed)
  // --------------------------------------------------------------------------
  typedef struct packed {
    logic [63:0]                 pc;
    logic                        taken;
    logic [NT-1:0][LOGT-1:0]     idx;
    logic [NT-1:0][13:0]         tag;
    logic [LOGB-1:0]             bidx;
    logic [NG-1:0][15:0]         gi;     // with the TAGE-prediction bit = 0
    logic [NP-1:0][15:0]         pi;
    logic [NL-1:0][15:0]         li;
  } uq_t;
  uq_t          uq [UQN];
  logic [UQW-1:0] uq_head, uq_tail;
  logic [UQW:0]   uq_cnt;
  logic         u_v;                  // U stage: queue head read last cycle, update now
  uq_t          u_e;

  logic c_cond;
  assign c_cond  = c_valid && (c_type == 2'd1);
  assign c_ready = (uq_cnt != (UQW+1)'(UQN));

  uq_t c_e;                           // commit-time entry (committed history, before its own update)
  always_comb begin
    logic [63:0] ch;
    ch = c_pc >> 1;
    c_e.pc = c_pc; c_e.taken = c_taken;
    for (int i = 0; i < NT; i++) begin
      c_e.idx[i] = t_index(ch, fidx[1][i], phist[1], i);
      c_e.tag[i] = t_tagf(ch, ft1[1][i], ft2[1][i], i);
    end
    c_e.bidx = LOGB'(ch);
    for (int i = 0; i < NG; i++) c_e.gi[i] = gehl_idx(ch << 1, sgh[1], GML(i), i, NG, LOGG_SC);
    for (int i = 0; i < NP; i++) c_e.pi[i] = gehl_idx(ch, 64'(phist[1]), PML(i), i, NP, LOGP_SC);
    for (int i = 0; i < NL; i++) c_e.li[i] = gehl_idx(ch, 64'(lhist[1][lh_idx(ch)]), LML(i), i, NL, LOGL_SC);
  end

  // --------------------------------------------------------------------------
  // Read port arbitration: prediction read for next cycle vs. queue head
  // --------------------------------------------------------------------------
  logic        rd_v;                  // held prediction words are valid for rd_pc + current spec history
  logic [63:0] rd_pc;
  logic        copy_now;              // restore speculative state this cycle
  logic        hist_keep;             // speculative history unchanged at the next edge
  logic        pr_need, pr_rd, uq_rd;
  assign copy_now  = flush_d;
  assign hist_keep = !s_valid && !flush && !copy_now;
  logic        ra_uq;                 // the update read uses port A (shared mode)
  logic        u_byp;                 // empty queue: the committing branch is read right away
  logic        u_rd;                  // update read this cycle (queue head or bypass)
  uq_t         ue_n;                  // ... of this entry
  always_comb begin
    pr_need = r_valid && !flush && !(rd_v && rd_pc == r_pc && hist_keep);
    uq_rd   = uq_cnt != 0 && (!shared_rd || !pr_need || uq_cnt >= (UQW+1)'(UQN / 2));
    u_byp   = c_cond && uq_cnt == 0 && (!shared_rd || !pr_need);
    u_rd    = uq_rd || u_byp;
    ue_n    = u_byp ? c_e : uq[uq_head];
    pr_rd   = pr_need && (!shared_rd || !u_rd);
    ra_uq   = shared_rd && u_rd;
  end
  // (while queued updates from before a restore still have to reach the
  // speculative loop counters, conditional branches wait)
  assign p_ok = rd_v && rd_pc == p_pc && pre_n == 0;

  // prediction read address: r_pc with the speculative history of the next cycle
  logic [LOGT-1:0]  r_idx  [NT];
  logic [LOGB-1:0]  r_bidx;
  logic [15:0]      r_gi [NG], r_pi [NP], r_li [NL];
  always_comb begin
    ghist_t hr;
    logic [63:0] sg, rh;
    logic [LHLEN-1:0] lh;
    rh = r_pc >> 1;
    if (copy_now) begin
      hr = hc_cur; sg = sgh[1]; lh = lhist[1][lh_idx(rh)];
    end else begin
      hr = s_valid ? hs_nxt : hs_cur;
      sg = sgh[0]; lh = lhist[0][lh_idx(rh)];
      if (s_valid && s_type == 2'd1) begin
        sg = {sgh[0][62:0], s_taken & (s_target < s_pc)};
        if (lh_idx(s_pc >> 1) == lh_idx(rh)) lh = {lh[LHLEN-2:0], s_taken};
      end
    end
    for (int i = 0; i < NT; i++) r_idx[i] = t_index(rh, hr.fidx[i], hr.phist, i);
    r_bidx = LOGB'(rh);
    for (int i = 0; i < NG; i++) r_gi[i] = gehl_idx(rh << 1, sg, GML(i), i, NG, LOGG_SC);
    for (int i = 0; i < NP; i++) r_pi[i] = gehl_idx(rh, 64'(hr.phist), PML(i), i, NP, LOGP_SC);
    for (int i = 0; i < NL; i++) r_li[i] = gehl_idx(rh, 64'(lh), LML(i), i, NL, LOGL_SC);
  end

  // --------------------------------------------------------------------------
  // SRAM arrays
  // --------------------------------------------------------------------------
  // write side (U stage or init sweep)
  logic               tw_we [NT];
  logic [TEW-1:0]     tw_d  [NT];
  logic               bw_we;
  logic [7:0]         bw_d;
  logic               gw_we [NG];
  logic [2*PW-1:0]    gw_d  [NG];
  logic               pw_we [NP];
  logic [PW-1:0]      pw_d  [NP];
  logic               lw_we [NL];
  logic [PW-1:0]      lw_d  [NL];
  // read data
  logic [TEW-1:0]     t_q [NT];
  logic [7:0]         b_q;
  logic [2*PW-1:0]    g_q [NG];
  logic [PW-1:0]      p_q [NP];
  logic [PW-1:0]      l_q [NL];

  logic [15:0] iw;                     // init sweep address
  assign iw = 16'(init_i);
  // port A: prediction reads (and, in shared mode, the queue head); port B: queue head
  logic [TEW-1:0]  t_qb [NT];
  logic [7:0]      b_qb;
  logic [2*PW-1:0] g_qb [NG];
  logic [PW-1:0]   p_qb [NP];
  logic [PW-1:0]   l_qb [NL];
  logic            rea, reb;
  assign rea = pr_rd || ra_uq;
  assign reb = u_rd && !shared_rd;
  for (genvar i = 0; i < NT; i++) begin : g_t
    kz_sram_2r1w #(.DEPTH(TE), .WIDTH(TEW)) u_arr (
      .clk, .rea, .raddra(ra_uq ? ue_n.idx[i] : r_idx[i]), .rdataa(t_q[i]),
      .reb, .raddrb(ue_n.idx[i]), .rdatab(t_qb[i]),
      .we(init_v || tw_we[i]), .waddr(init_v ? LOGT'(iw) : u_e.idx[i]),
      .wdata(init_v ? TEW'(3'd4) : tw_d[i])
    );
  end
  // Useful bits: one 1-bit array per table, read only for updates (same
  // cycle and address as the update re-read, data in the U stage).  The
  // global u reset is a sweep that clears one row of every table per cycle
  // (paused while a U-stage write uses the port); during the sweep the rows
  // not yet cleared read as 0, so the reset takes effect at once.
  logic            uw_we [NT];        // U-stage useful-bit write (provider only)
  logic            uw_d;
  logic            u_q   [NT];        // array data, U stage
  logic            ucl_v;             // reset sweep in progress
  logic [LOGT-1:0] ucl_a;             // next row to clear
  logic            ucl_go;            // the sweep clears row ucl_a this cycle
  logic            uw_any;
  always_comb begin
    uw_any = 1'b0;
    for (int i = 0; i < NT; i++) uw_any |= uw_we[i];
  end
  assign ucl_go = ucl_v && !uw_any && !init_v;
  for (genvar i = 0; i < NT; i++) begin : g_u
    kz_sram_dp #(.DEPTH(TE), .WIDTH(1)) u_arr (
      .clk, .re(u_rd), .raddr(ue_n.idx[i]), .rdata(u_q[i]),
      .we(init_v || uw_we[i] || ucl_go),
      .waddr(init_v ? LOGT'(iw) : (uw_we[i] ? u_e.idx[i] : ucl_a)),
      .wdata(!init_v && uw_we[i] && uw_d), .wmask(1'b1)
    );
  end
  kz_sram_2r1w #(.DEPTH(BROWS), .WIDTH(8)) u_bim (
    .clk, .rea, .raddra(ra_uq ? ue_n.bidx[LOGB-1:2] : r_bidx[LOGB-1:2]), .rdataa(b_q),
    .reb, .raddrb(ue_n.bidx[LOGB-1:2]), .rdatab(b_qb),
    .we(init_v || bw_we), .waddr(init_v ? ($clog2(BROWS))'(iw) : u_e.bidx[LOGB-1:2]),
    .wdata(init_v ? 8'b01_01_01_01 : bw_d)
  );
  for (genvar i = 0; i < NG; i++) begin : g_g
    kz_sram_2r1w #(.DEPTH(1 << (LOGG_SC - 1)), .WIDTH(2*PW)) u_arr (
      .clk, .rea, .raddra(ra_uq ? ue_n.gi[i][LOGG_SC-1:1] : r_gi[i][LOGG_SC-1:1]), .rdataa(g_q[i]),
      .reb, .raddrb(ue_n.gi[i][LOGG_SC-1:1]), .rdatab(g_qb[i]),
      .we(init_v || gw_we[i]), .waddr(init_v ? (LOGG_SC-1)'(iw) : u_e.gi[i][LOGG_SC-1:1]),
      .wdata(init_v ? {6'sd0, -6'sd1} : gw_d[i])
    );
  end
  for (genvar i = 0; i < NP; i++) begin : g_p
    kz_sram_2r1w #(.DEPTH(1 << LOGP_SC), .WIDTH(PW)) u_arr (
      .clk, .rea, .raddra(ra_uq ? ue_n.pi[i][LOGP_SC-1:0] : r_pi[i][LOGP_SC-1:0]), .rdataa(p_q[i]),
      .reb, .raddrb(ue_n.pi[i][LOGP_SC-1:0]), .rdatab(p_qb[i]),
      .we(init_v || pw_we[i]), .waddr(init_v ? LOGP_SC'(iw) : u_e.pi[i][LOGP_SC-1:0]),
      .wdata(init_v ? '0 : pw_d[i])
    );
  end
  for (genvar i = 0; i < NL; i++) begin : g_l
    kz_sram_2r1w #(.DEPTH(1 << LOGL_SC), .WIDTH(PW)) u_arr (
      .clk, .rea, .raddra(ra_uq ? ue_n.li[i][LOGL_SC-1:0] : r_li[i][LOGL_SC-1:0]), .rdataa(l_q[i]),
      .reb, .raddrb(ue_n.li[i][LOGL_SC-1:0]), .rdatab(l_qb[i]),
      .we(init_v || lw_we[i]), .waddr(init_v ? LOGL_SC'(iw) : u_e.li[i][LOGL_SC-1:0]),
      .wdata(init_v ? (iw[0] ? PW'(0) : PW'(-1)) : lw_d[i])
    );
  end

  // prediction words: straight from the arrays the cycle after the read, then held
  logic               pd_src;          // last cycle's read was a prediction read
  logic [TEW-1:0]     th_q [NT];
  logic [7:0]         bh_q;
  logic [2*PW-1:0]    gh_q [NG];
  logic [PW-1:0]      ph_q [NP];
  logic [PW-1:0]      lh_q [NL];
  // forwarding of the previous cycle's U-stage writes into the U-stage read data
  logic               ft_we [NT];
  logic [LOGT-1:0]    ft_a  [NT];
  logic [TEW-1:0]     ft_d  [NT];
  logic               fb_we;
  logic [LOGB-3:0]    fb_a;
  logic [7:0]         fb_d;
  logic               fg_we [NG];
  logic [LOGG_SC-2:0] fg_a  [NG];
  logic [2*PW-1:0]    fg_d  [NG];
  logic               fp_we [NP];
  logic [LOGP_SC-1:0] fp_a  [NP];
  logic [PW-1:0]      fp_d  [NP];
  logic               fl_we [NL];
  logic [LOGL_SC-1:0] fl_a  [NL];
  logic [PW-1:0]      fl_d  [NL];
  logic               fu_we [NT];
  logic [LOGT-1:0]    fu_a  [NT];
  logic               fu_d;
  logic [NT-1:0]      tu_e;            // useful bits of the U-stage entry
  always_comb
    for (int i = 0; i < NT; i++)
      tu_e[i] = (fu_we[i] && fu_a[i] == u_e.idx[i]) ? fu_d :
                (ucl_v && u_e.idx[i] >= ucl_a)        ? 1'b0 : u_q[i];

  // per-port table words: [0] prediction, [1] update
  logic [TEW-1:0]     tq [2][NT];
  logic [7:0]         bq [2];
  logic [2*PW-1:0]    gq [2][NG];
  logic [PW-1:0]      pq [2][NP];
  logic [PW-1:0]      lq [2][NL];
  always_comb begin
    for (int i = 0; i < NT; i++) begin
      tq[0][i] = pd_src ? t_q[i] : th_q[i];
      tq[1][i] = (ft_we[i] && ft_a[i] == u_e.idx[i]) ? ft_d[i] : (shared_rd ? t_q[i] : t_qb[i]);
    end
    bq[0] = pd_src ? b_q : bh_q;
    bq[1] = (fb_we && fb_a == u_e.bidx[LOGB-1:2]) ? fb_d : (shared_rd ? b_q : b_qb);
    for (int i = 0; i < NG; i++) begin
      gq[0][i] = pd_src ? g_q[i] : gh_q[i];
      gq[1][i] = (fg_we[i] && fg_a[i] == u_e.gi[i][LOGG_SC-1:1]) ? fg_d[i] : (shared_rd ? g_q[i] : g_qb[i]);
    end
    for (int i = 0; i < NP; i++) begin
      pq[0][i] = pd_src ? p_q[i] : ph_q[i];
      pq[1][i] = (fp_we[i] && fp_a[i] == u_e.pi[i][LOGP_SC-1:0]) ? fp_d[i] : (shared_rd ? p_q[i] : p_qb[i]);
    end
    for (int i = 0; i < NL; i++) begin
      lq[0][i] = pd_src ? l_q[i] : lh_q[i];
      lq[1][i] = (fl_we[i] && fl_a[i] == u_e.li[i][LOGL_SC-1:0]) ? fl_d[i] : (shared_rd ? l_q[i] : l_qb[i]);
    end
  end

  // --------------------------------------------------------------------------
  // Lookup (two ports: 0 = predict/speculative, 1 = update/committed)
  // --------------------------------------------------------------------------
  logic [63:0]        lk_pc   [2];
  logic [LOGT-1:0]    lk_idx  [2][NT];
  logic [13:0]        lk_tag  [2][NT];
  logic [NT-1:0]      lk_hit  [2];
  logic [LOGB-1:0]    lk_bidx [2];
  logic [1:0]         lk_bim  [2];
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
  assign lk_pc[1] = u_e.pc;

  // indices: port 0 from the current speculative state, port 1 from the queue entry
  always_comb begin
    logic [63:0] ph;
    ph = p_pc >> 1;
    for (int i = 0; i < NT; i++) begin
      lk_idx[0][i] = t_index(ph, fidx[0][i], phist[0], i);
      lk_tag[0][i] = t_tagf(ph, ft1[0][i], ft2[0][i], i);
      lk_idx[1][i] = u_e.idx[i];
      lk_tag[1][i] = u_e.tag[i];
    end
    lk_bidx[0] = LOGB'(ph);
    lk_bidx[1] = u_e.bidx;
    for (int i = 0; i < NP; i++) begin
      lk_pi[0][i] = gehl_idx(ph, 64'(phist[0]), PML(i), i, NP, LOGP_SC);
      lk_pi[1][i] = u_e.pi[i];
    end
    for (int i = 0; i < NL; i++) begin
      lk_li[0][i] = gehl_idx(ph, 64'(lhist[0][lh_idx(ph)]), LML(i), i, NL, LOGL_SC);
      lk_li[1][i] = u_e.li[i];
    end
  end

  for (genvar p = 0; p < 2; p++) begin : g_port
    always_comb begin
      logic [63:0] pch;
      logic [12:0] absum;
      logic [2:0]  tctr [NT];
      pch = lk_pc[p] >> 1;
      // ---------------- TAGE ----------------
      for (int i = 0; i < NT; i++) begin
        tctr[i] = tq[p][i][2:0];
        lk_hit[p][i] = (tq[p][i][TEW-1:3] == lk_tag[p][i]);
      end
      lk_bim[p] = bq[p][2*lk_bidx[p][1:0] +: 2];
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
          ac = tctr[lk_alt[p]];
          lk_altpred[p] = ac[2];
          altconf = !((ac == 3'd3) || (ac == 3'd4));
        end else begin
          lk_altpred[p] = lk_bim[p][1];
          altconf = (lk_bim[p] == 2'd0) || (lk_bim[p] == 2'd3);
        end
        lk_uai[p] = {2'((lk_prov[p] < 0 ? 0 : lk_prov[p]) / 4), altconf};
      end
      if (lk_prov[p] >= 0) begin
        logic [2:0] c;
        c = tctr[lk_prov[p]];
        lk_provpred[p] = c[2];
        lk_weak[p]     = (c == 3'd3) || (c == 3'd4);
        lk_tagepred[p] = (lk_weak[p] && use_alt[lk_uai[p]] >= 0) ? lk_altpred[p] : lk_provpred[p];
        lk_hconf[p]    = (c == 3'd0) || (c == 3'd7);
        lk_mconf[p]    = (c == 3'd1) || (c == 3'd6);
        lk_lconf[p]    = lk_weak[p];
      end else begin
        logic [1:0] b;
        b = lk_bim[p];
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
      lk_bi[p]  = LOGBIAS'(((((pch ^ (pch >> 2)) << 1) ^ 64'(lk_lconf[p] & (lk_provpred[p] != lk_altpred[p]))) << 1)
                           + 64'(lk_inter[p]));
      lk_bsk[p] = LOGBIAS'(((((pch ^ (pch >> (LOGBIAS - 2))) << 1) ^ 64'(lk_hconf[p])) << 1) + 64'(lk_inter[p]));
      lk_bb[p]  = LOGBIAS'(64'(lk_inter[p]) + (64'((lk_prov[p] + 2) / 4) << 4) + (64'(lk_hconf[p]) << 1) +
                           (64'(lk_lconf[p]) << 2) + (64'(lk_alt[p] >= 0) << 3) + ((pch ^ (pch >> 2)) << 7));
      // the global GEHL index is the one without the TAGE bit, xor that bit
      for (int i = 0; i < NG; i++)
        lk_gi[p][i] = ((p == 0) ? gehl_idx(pch << 1, sgh[0], GML(i), i, NG, LOGG_SC) : u_e.gi[i]) ^ 16'(lk_inter[p]);
      lk_ui[p] = LOGUPD'(pch ^ (pch >> 2));

      lk_sum[p] = 13'sd0;
      lk_sum[p] += 13'(2 * sc_b[lk_bi[p]] + 1);
      lk_sum[p] += 13'(2 * sc_bsk[lk_bsk[p]] + 1);
      lk_sum[p] += 13'(2 * sc_bb[lk_bb[p]] + 1);
      for (int i = 0; i < NG; i++) begin
        logic signed [PW-1:0] g;
        g = lk_gi[p][i][0] ? gq[p][i][2*PW-1:PW] : gq[p][i][PW-1:0];
        lk_sum[p] += 13'(2 * g + 1);
      end
      for (int i = 0; i < NP; i++) lk_sum[p] += 13'(2 * $signed(pq[p][i]) + 1);
      for (int i = 0; i < NL; i++) lk_sum[p] += 13'(2 * $signed(lq[p][i]) + 1);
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
  // U stage: update decisions and new array words
  // --------------------------------------------------------------------------
  logic        u_taken;
  logic        u_sync;                // this update predates the last restore: mirror into l_cur_s
  assign u_taken = u_e.taken;
  assign u_sync  = copy_now || pre_n != 0;
  logic        cu_alloc;
  logic [12:0] cu_absum;
  logic        cu_sc_upd;
  assign cu_absum  = lk_sum[1][12] ? -lk_sum[1] : lk_sum[1];
  assign cu_sc_upd = u_v && ((lk_scpred[1] != u_taken) || ($signed(cu_absum) < lk_thr[1]));

  always_comb begin
    cu_alloc = u_v && (lk_tagepred[1] != u_taken) && (lk_prov[1] < NT - 1);
    if (lk_prov[1] >= 0 && lk_weak[1] && (lk_provpred[1] == u_taken)) cu_alloc = 1'b0;
    // final prediction correct: allocate only rarely
    if (lk_final[1] == u_taken && lfsr[4:0] != 5'd0) cu_alloc = 1'b0;
  end

  // allocation plan (reference policy): start one or two tables above the
  // provider, allocate at most two entries (skipping one table after each),
  // only replace entries with u == 0 and a weak counter (decay the counter
  // otherwise); TICK tracks failed attempts and triggers a global u reset.
  logic [NT-1:0] al_new;              // entry (re)allocated
  logic [NT-1:0] al_dec;              // counter decayed
  int            al_pen, al_na;
  always_comb begin
    int  i0;
    logic skip;
    al_new = '0; al_dec = '0; al_pen = 0; al_na = 0;
    i0 = lk_prov[1] + 1 + ((lfsr[6:5] == 2'd0) ? 1 : 0);
    skip = 1'b0;
    if (cu_alloc) begin
      for (int i = 0; i < NT; i++) begin
        if (i >= i0 && al_na < 2) begin
          if (skip) skip = 1'b0;
          else if (!tu_e[i]) begin
            logic [2:0] oc;
            oc = tq[1][i][2:0];
            if (oc >= 3'd2 && oc <= 3'd5) begin
              al_new[i] = 1'b1; al_na++; skip = 1'b1;
            end else begin
              al_dec[i] = 1'b1;
            end
          end else begin
            al_pen++;
          end
        end
      end
    end
  end

  always_comb begin
    int pv, av;
    pv = lk_prov[1]; av = lk_alt[1];
    bw_we = 1'b0; bw_d = bq[1];
    for (int i = 0; i < NT; i++) begin
      logic [2:0]  c;
      logic [13:0] tg;
      c  = tq[1][i][2:0];
      tg = tq[1][i][TEW-1:3];
      tw_we[i] = 1'b0;
      if (u_v) begin
        if (i == pv) begin
          c = ctr_upd3(c, u_taken); tw_we[i] = 1'b1;
        end else if (i == av && pv >= 0 && !tu_e[4'(pv)]) begin
          c = ctr_upd3(c, u_taken); tw_we[i] = 1'b1;
        end
        if (al_new[i]) begin
          tg = u_e.tag[i]; c = u_taken ? 3'd4 : 3'd3; tw_we[i] = 1'b1;
        end else if (al_dec[i]) begin
          c = c[2] ? c - 3'd1 : c + 3'd1; tw_we[i] = 1'b1;
        end
      end
      tw_d[i] = {tg, c};
    end
    // bimodal: no provider, or the provider's u bit is clear and there is no alt
    if (u_v && (pv < 0 || (!tu_e[4'(pv)] && av < 0))) begin
      bw_we = 1'b1;
      bw_d[2*u_e.bidx[1:0] +: 2] = ctr_upd2(lk_bim[1], u_taken);
    end
    // SC GEHL tables
    for (int i = 0; i < NG; i++) begin
      logic signed [PW-1:0] g;
      gw_d[i] = gq[1][i];
      g = lk_gi[1][i][0] ? gq[1][i][2*PW-1:PW] : gq[1][i][PW-1:0];
      g = sc_upd(g, u_taken);
      if (lk_gi[1][i][0]) gw_d[i][2*PW-1:PW] = g; else gw_d[i][PW-1:0] = g;
      gw_we[i] = cu_sc_upd;
    end
    for (int i = 0; i < NP; i++) begin pw_d[i] = sc_upd(pq[1][i], u_taken); pw_we[i] = cu_sc_upd; end
    for (int i = 0; i < NL; i++) begin lw_d[i] = sc_upd(lq[1][i], u_taken); lw_we[i] = cu_sc_upd; end
    // useful bit of the provider (alternate disagreed)
    uw_d = (lk_provpred[1] == u_taken);
    for (int i = 0; i < NT; i++) uw_we[i] = u_v && pv >= 0 && i == pv && (lk_provpred[1] != lk_altpred[1]);
    if (init_v) begin
      for (int i = 0; i < NT; i++) uw_we[i] = 1'b0;
      for (int i = 0; i < NT; i++) tw_we[i] = 1'b0;
      bw_we = 1'b0;
      for (int i = 0; i < NG; i++) gw_we[i] = 1'b0;
      for (int i = 0; i < NP; i++) pw_we[i] = 1'b0;
      for (int i = 0; i < NL; i++) lw_we[i] = 1'b0;
    end
  end

  // --------------------------------------------------------------------------
  // Sequential
  // --------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int j = 0; j < 8; j++) use_alt[j] <= '0;
      ucl_v <= 1'b0; ucl_a <= '0; fu_d <= 1'b0;
      for (int i = 0; i < NT; i++) begin fu_we[i] <= 1'b0; fu_a[i] <= '0; end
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
      flush_d <= 1'b0; pre_n <= '0;
      uq_head <= '0; uq_tail <= '0; uq_cnt <= '0;
      u_v <= 1'b0; u_e <= '0;
      rd_v <= 1'b0; rd_pc <= '0; pd_src <= 1'b0;
      for (int i = 0; i < NT; i++) begin th_q[i] <= '0; ft_we[i] <= 1'b0; ft_a[i] <= '0; ft_d[i] <= '0; end
      bh_q <= '0; fb_we <= 1'b0; fb_a <= '0; fb_d <= '0;
      for (int i = 0; i < NG; i++) begin gh_q[i] <= '0; fg_we[i] <= 1'b0; fg_a[i] <= '0; fg_d[i] <= '0; end
      for (int i = 0; i < NP; i++) begin ph_q[i] <= '0; fp_we[i] <= 1'b0; fp_a[i] <= '0; fp_d[i] <= '0; end
      for (int i = 0; i < NL; i++) begin lh_q[i] <= '0; fl_we[i] <= 1'b0; fl_a[i] <= '0; fl_d[i] <= '0; end
    end else begin
      lfsr <= {lfsr[14:0], lfsr[15] ^ lfsr[13] ^ lfsr[12] ^ lfsr[10]};

      // ================= prediction read bookkeeping =================
      pd_src <= pr_rd;
      for (int i = 0; i < NT; i++) th_q[i] <= tq[0][i];
      bh_q <= bq[0];
      for (int i = 0; i < NG; i++) gh_q[i] <= gq[0][i];
      for (int i = 0; i < NP; i++) ph_q[i] <= pq[0][i];
      for (int i = 0; i < NL; i++) lh_q[i] <= lq[0][i];
      if (pr_rd) begin rd_v <= 1'b1; rd_pc <= r_pc; end
      else if (!hist_keep) rd_v <= 1'b0;

      // ================= update queue =================
      begin
        logic [UQW:0] cnt;
        cnt = uq_cnt;
        if (u_rd) u_e <= ue_n;
        if (uq_rd) begin
          uq_head <= uq_head + 1'b1;
          cnt = cnt - 1'b1;
        end
        if (c_cond && !u_byp) begin
          uq[uq_tail] <= c_e;
          uq_tail <= uq_tail + 1'b1;
          cnt = cnt + 1'b1;
        end
        uq_cnt <= cnt;
      end
      u_v <= u_rd;
      for (int i = 0; i < NT; i++) begin ft_we[i] <= tw_we[i]; ft_a[i] <= u_e.idx[i]; ft_d[i] <= tw_d[i]; end
      fb_we <= bw_we; fb_a <= u_e.bidx[LOGB-1:2]; fb_d <= bw_d;
      for (int i = 0; i < NG; i++) begin fg_we[i] <= gw_we[i]; fg_a[i] <= u_e.gi[i][LOGG_SC-1:1]; fg_d[i] <= gw_d[i]; end
      for (int i = 0; i < NP; i++) begin fp_we[i] <= pw_we[i]; fp_a[i] <= u_e.pi[i][LOGP_SC-1:0]; fp_d[i] <= pw_d[i]; end
      for (int i = 0; i < NL; i++) begin fl_we[i] <= lw_we[i]; fl_a[i] <= u_e.li[i][LOGL_SC-1:0]; fl_d[i] <= lw_d[i]; end
      for (int i = 0; i < NT; i++) begin fu_we[i] <= uw_we[i]; fu_a[i] <= u_e.idx[i]; end
      fu_d <= uw_d;
      if (ucl_go) begin
        ucl_a <= ucl_a + 1'b1;
        if (ucl_a == LOGT'(TE - 1)) ucl_v <= 1'b0;
      end

      // ================= speculative history =================
      flush_d <= flush;
      if (copy_now) pre_n <= uq_cnt;
      else if (u_v && pre_n != 0) pre_n <= pre_n - 1'b1;
      if (copy_now) begin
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
          lhist[0][lh_idx(sh)] <= {lhist[0][lh_idx(sh)][LHLEN-2:0], s_taken};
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
        lhist[1][lh_idx(ch)] <= {lhist[1][lh_idx(ch)][LHLEN-2:0], c_taken};
      end

      // ================= U stage: flop-side training =================
      if (u_v) begin
        // ---------------- SC chooser & bias / thresholds ----------------
        if (lk_inter[1] != lk_scpred[1]) begin
          if ($signed(cu_absum) < lk_thr[1] && lk_hconf[1] &&
              $signed(cu_absum) < (lk_thr[1] >>> 1) && $signed(cu_absum) >= (lk_thr[1] >>> 2))
            second_h <= s7_upd(second_h, lk_inter[1] == u_taken);
          if (lk_mconf[1] && $signed(cu_absum) < (lk_thr[1] >>> 2))
            first_h <= s7_upd(first_h, lk_inter[1] == u_taken);
        end
        if (cu_sc_upd) begin
          if (lk_scpred[1] != u_taken) begin
            if (upd_thr != 12'sd2047) upd_thr <= upd_thr + 12'sd1;
            if (pupd_thr[lk_ui[1]] != 8'sd127) pupd_thr[lk_ui[1]] <= pupd_thr[lk_ui[1]] + 8'sd1;
          end else begin
            if (upd_thr != -12'sd2048) upd_thr <= upd_thr - 12'sd1;
            if (pupd_thr[lk_ui[1]] != -8'sd128) pupd_thr[lk_ui[1]] <= pupd_thr[lk_ui[1]] - 8'sd1;
          end
          sc_b[lk_bi[1]]    <= sc_upd(sc_b[lk_bi[1]],   u_taken);
          sc_bsk[lk_bsk[1]] <= sc_upd(sc_bsk[lk_bsk[1]], u_taken);
          sc_bb[lk_bb[1]]   <= sc_upd(sc_bb[lk_bb[1]],  u_taken);
        end

        // ---------------- TAGE: use-alt, useful bits, allocation pressure ----------------
        if (lk_prov[1] >= 0) begin
          int pv;
          pv = lk_prov[1];
          if (lk_weak[1] && (lk_provpred[1] != lk_altpred[1])) begin
            if (lk_altpred[1] == u_taken) use_alt[lk_uai[1]] <= (use_alt[lk_uai[1]] == 5'sd15)  ? use_alt[lk_uai[1]] : use_alt[lk_uai[1]] + 5'sd1;
            else                          use_alt[lk_uai[1]] <= (use_alt[lk_uai[1]] == -5'sd16) ? use_alt[lk_uai[1]] : use_alt[lk_uai[1]] - 5'sd1;
          end
          // (1-bit useful: written through uw_we / uw_d)
        end
        if (cu_alloc) begin
          int t;
          t = int'(tick) + al_pen - 2 * al_na;
          if (t < 0) t = 0;
          if (t >= 1024) begin
            t = 0;
            ucl_v <= 1'b1; ucl_a <= '0;           // global u reset (sweep)
            for (int i = 0; i < NT; i++) fu_we[i] <= 1'b0;
          end
          tick <= 11'(t);
        end

        // ---------------- Loop ----------------
        if (lk_lhit[1]) begin
          int s, w;
          logic [LITW-1:0] cur;
          logic freed;
          s = lk_lset[1]; w = lk_lway[1];
          freed = 1'b0;
          if (lk_lvalid[1]) begin
            if (lk_lpred[1] != u_taken) begin
              l_nb[s][w] <= '0; l_age[s][w] <= '0; l_conf[s][w] <= '0; l_cur_c[s][w] <= '0;
              if (u_sync) l_cur_s[s][w] <= '0;
              freed = 1'b1;
            end
            if (lk_lpred[1] != lk_tagepred[1])
              with_loop <= s7_upd(with_loop, lk_lpred[1] == u_taken);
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
            if (u_taken != dr) begin
              if (cur == nb) begin
                if (cf != 4'(CONFLOOP)) cf = cf + 4'd1;
                if (nb < 3) begin        // do not predict 1- or 2-iteration loops
                  dr = u_taken; nb = '0; ag = '0; cf = '0;
                end
              end else if (nb == '0) begin
                cf = '0; nb = cur;        // first complete nest
              end else begin
                nb = '0; cf = '0;         // different trip count: forget
              end
              cur = '0;
            end
            l_cur_c[s][w] <= cur;
            if (u_sync) l_cur_s[s][w] <= cur;
            l_nb[s][w]    <= nb;
            l_conf[s][w]  <= cf;
            l_age[s][w]   <= ag;
            l_dir[s][w]   <= dr;
          end
        end else if (lk_final[1] != u_taken && lfsr[9:8] == 2'd0) begin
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
              l_tag[s][w] <= lk_ltag[1]; l_dir[s][w] <= !u_taken; l_nb[s][w] <= '0;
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
